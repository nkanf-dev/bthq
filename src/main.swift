import Foundation
import CoreAudio
import Darwin

private let version = "0.1.1"
private let serviceLabel = "top.kanglives.bthq"
private let plistPath = NSString(string: "~/Library/LaunchAgents/\(serviceLabel).plist").expandingTildeInPath
private let logPath = NSString(string: "~/Library/Logs/bthq.log").expandingTildeInPath
private let errLogPath = NSString(string: "~/Library/Logs/bthq.error.log").expandingTildeInPath

private let logQueue = DispatchQueue(label: serviceLabel)
private var isBouncing = false
private var lastBounceTime = Date.distantPast
private var consecutiveFailures = 0
private var lastDirectMicLogTime = Date.distantPast
private var observedDeviceIDs = Set<AudioDeviceID>()
private var pendingReconcileWork: DispatchWorkItem?

private let useChinese: Bool = {
    let env = ProcessInfo.processInfo.environment
    if let forced = env["BTHQ_LANG"]?.lowercased(), !forced.isEmpty {
        return forced.hasPrefix("zh")
    }
    for key in ["LC_ALL", "LC_MESSAGES", "LANG"] {
        if let val = env[key]?.lowercased(), !val.isEmpty {
            if val.hasPrefix("zh") { return true }
            if val.hasPrefix("en") { return false }
            if val.hasPrefix("c") || val.hasPrefix("posix") { break }
            return false
        }
    }
    return Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? false
}()

func t(_ zh: String, _ en: String) -> String {
    useChinese ? zh : en
}

func logMsg(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(msg)")
    fflush(stdout)
}

func getAllDevices() -> [AudioDeviceID] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz) == noErr, sz > 0 else {
        return []
    }
    var arr = [AudioDeviceID](repeating: 0, count: Int(sz) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &sz, &arr) == noErr else {
        return []
    }
    return arr
}

func getStringProp(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: sel,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var cf: CFString = "" as CFString
    var sz = UInt32(MemoryLayout<CFString>.size)
    let st = withUnsafeMutablePointer(to: &cf) {
        AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, $0)
    }
    return st == noErr ? (cf as String) : nil
}

func getUInt32Prop(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
    var addr = AudioObjectPropertyAddress(
        mSelector: sel,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    var val: UInt32 = 0
    var sz = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &val) == noErr ? val : nil
}

func getFloat64Prop(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Float64? {
    var addr = AudioObjectPropertyAddress(
        mSelector: sel,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var val: Float64 = 0
    var sz = UInt32(MemoryLayout<Float64>.size)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &val) == noErr ? val : nil
}

func getDefaultDevice(_ sel: AudioObjectPropertySelector) -> AudioDeviceID {
    getUInt32Prop(AudioObjectID(kAudioObjectSystemObject), sel) ?? 0
}

@discardableResult
func setDefaultDevice(_ sel: AudioObjectPropertySelector, _ devID: AudioDeviceID) -> OSStatus {
    var d = devID
    var addr = AudioObjectPropertyAddress(
        mSelector: sel,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    return AudioObjectSetPropertyData(
        AudioObjectID(kAudioObjectSystemObject),
        &addr,
        0,
        nil,
        UInt32(MemoryLayout<AudioDeviceID>.size),
        &d
    )
}

func getChannelCount(_ id: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr, sz > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, raw) == noErr else { return 0 }
    let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
}

func isBluetoothTransport(_ id: AudioDeviceID) -> Bool {
    guard let t = getUInt32Prop(id, kAudioDevicePropertyTransportType) else { return false }
    return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
}

func getMaxOutputFormat(_ id: AudioDeviceID) -> (sr: Float64, ch: UInt32)? {
    var sAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreams,
        mScope: kAudioObjectPropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain
    )
    var ssz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &sAddr, 0, nil, &ssz) == noErr, ssz > 0 else { return nil }
    var streams = [AudioStreamID](repeating: 0, count: Int(ssz) / MemoryLayout<AudioStreamID>.size)
    guard AudioObjectGetPropertyData(id, &sAddr, 0, nil, &ssz, &streams) == noErr else { return nil }

    var bestSR: Float64 = 0
    var bestCh: UInt32 = 0
    for s in streams {
        var pAddr = AudioObjectPropertyAddress(
            mSelector: kAudioStreamPropertyAvailablePhysicalFormats,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var psz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(s, &pAddr, 0, nil, &psz) == noErr, psz > 0 else { continue }
        var fmts = [AudioStreamRangedDescription](
            repeating: AudioStreamRangedDescription(),
            count: Int(psz) / MemoryLayout<AudioStreamRangedDescription>.size
        )
        guard AudioObjectGetPropertyData(s, &pAddr, 0, nil, &psz, &fmts) == noErr else { continue }
        for f in fmts {
            let sr = f.mFormat.mSampleRate
            let ch = f.mFormat.mChannelsPerFrame
            if ch > bestCh || (ch == bestCh && sr > bestSR) {
                bestCh = ch
                bestSR = sr
            }
        }
    }
    return bestSR > 0 ? (bestSR, bestCh) : nil
}

func pickPreferredInputDevice(from devices: [AudioDeviceID]) -> AudioDeviceID? {
    let aliveInputs = devices.filter { d in
        (getUInt32Prop(d, kAudioDevicePropertyDeviceIsAlive) ?? 0) == 1 &&
        (getUInt32Prop(d, kAudioDevicePropertyIsHidden) ?? 0) == 0 &&
        (getUInt32Prop(d, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) ?? 0) == 1 &&
        getChannelCount(d, kAudioObjectPropertyScopeInput) > 0 &&
        !isBluetoothTransport(d)
    }
    if let builtIn = aliveInputs.first(where: { getStringProp($0, kAudioDevicePropertyDeviceUID) == "BuiltInMicrophoneDevice" }) {
        return builtIn
    }
    if let builtInTransport = aliveInputs.first(where: { getUInt32Prop($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn }) {
        return builtInTransport
    }
    if let nonVirtual = aliveInputs.first(where: { getUInt32Prop($0, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeVirtual }) {
        return nonVirtual
    }
    return aliveInputs.first
}

func pickSilentVirtualOutputDevice(from devices: [AudioDeviceID]) -> AudioDeviceID? {
    devices.first { d in
        (getUInt32Prop(d, kAudioDevicePropertyDeviceIsAlive) ?? 0) == 1 &&
        (getUInt32Prop(d, kAudioDevicePropertyIsHidden) ?? 0) == 0 &&
        (getUInt32Prop(d, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) ?? 0) == 1 &&
        getChannelCount(d, kAudioObjectPropertyScopeOutput) >= 2 &&
        getUInt32Prop(d, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeVirtual
    }
}

func pickBuiltInSpeakerDevice(from devices: [AudioDeviceID]) -> AudioDeviceID? {
    devices.first { d in
        (getUInt32Prop(d, kAudioDevicePropertyDeviceIsAlive) ?? 0) == 1 &&
        (getStringProp(d, kAudioDevicePropertyDeviceUID) == "BuiltInSpeakerDevice" ||
         getUInt32Prop(d, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn) &&
        getChannelCount(d, kAudioObjectPropertyScopeOutput) > 0
    }
}

func runCmd(_ exe: String, _ args: [String]) -> (status: Int32, stdout: String, stderr: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let outPipe = Pipe()
    let errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe
    do {
        try p.run()
        p.waitUntilExit()
    } catch {
        return (-1, "", error.localizedDescription)
    }
    let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (p.terminationStatus, out, err)
}

func guiDomain() -> String {
    "gui/\(getuid())"
}

func serviceTarget() -> String {
    "\(guiDomain())/\(serviceLabel)"
}

func getDaemonPID() -> Int32? {
    let res = runCmd("/bin/launchctl", ["print", serviceTarget()])
    guard res.status == 0 else { return nil }
    for line in res.stdout.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("pid = "), let pid = Int32(trimmed.dropFirst(6)) {
            return pid
        }
    }
    return 0
}

func resolvedExecutablePath() -> String {
    let raw = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    let fm = FileManager.default
    for optBin in ["/opt/homebrew/opt/bthq/bin/bthq", "/usr/local/opt/bthq/bin/bthq"] {
        if resolved.contains("/Cellar/bthq/") && fm.isExecutableFile(atPath: optBin) {
            return optBin
        }
    }
    return resolved
}

func writeLaunchAgentPlist() throws {
    let fm = FileManager.default
    let launchDir = (plistPath as NSString).deletingLastPathComponent
    if !fm.fileExists(atPath: launchDir) {
        try fm.createDirectory(atPath: launchDir, withIntermediateDirectories: true)
    }
    let logsDir = (logPath as NSString).deletingLastPathComponent
    if !fm.fileExists(atPath: logsDir) {
        try fm.createDirectory(atPath: logsDir, withIntermediateDirectories: true)
    }
    let exePath = resolvedExecutablePath()
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
    \t<key>KeepAlive</key>
    \t<true/>
    \t<key>Label</key>
    \t<string>\(serviceLabel)</string>
    \t<key>ProcessType</key>
    \t<string>Background</string>
    \t<key>ProgramArguments</key>
    \t<array>
    \t\t<string>\(exePath)</string>
    \t\t<string>--daemon</string>
    \t</array>
    \t<key>RunAtLoad</key>
    \t<true/>
    \t<key>StandardErrorPath</key>
    \t<string>\(errLogPath)</string>
    \t<key>StandardOutPath</key>
    \t<string>\(logPath)</string>
    </dict>
    </plist>
    """
    try plist.write(toFile: plistPath, atomically: true, encoding: .utf8)
}

func startService() -> Int32 {
    let exePath = resolvedExecutablePath()
    if let existingPlist = try? String(contentsOfFile: plistPath, encoding: .utf8),
       let pid = getDaemonPID(), pid > 0,
       existingPlist.contains("<string>\(exePath)</string>") {
        logQueue.sync { reconcile(reason: "manual-start") }
        print(t("bthq 守护已在运行中 (PID \(pid))", "bthq guard is already running (PID \(pid))"))
        printAudioSummary()
        return 0
    }
    do {
        try writeLaunchAgentPlist()
    } catch {
        fputs("\(t("写入 LaunchAgent 配置失败", "Failed to write LaunchAgent plist")): \(error)\n", stderr)
        return 1
    }
    _ = runCmd("/bin/launchctl", ["bootout", serviceTarget()])
    let res = runCmd("/bin/launchctl", ["bootstrap", guiDomain(), plistPath])
    if res.status != 0 {
        let detail = res.stderr.isEmpty ? res.stdout : res.stderr
        fputs("\(t("启动失败", "Failed to start")): \(detail)\n", stderr)
        return 1
    }
    _ = runCmd("/bin/launchctl", ["kickstart", "-k", serviceTarget()])
    usleep(300_000)
    let pid = getDaemonPID() ?? 0
    let pidText = pid > 0 ? "\(pid)" : "running"
    print(t("bthq 守护已开启 (PID \(pidText))", "bthq guard started (PID \(pidText))"))
    printAudioSummary()
    return 0
}

func stopService() -> Int32 {
    if getDaemonPID() == nil {
        print(t("bthq 守护当前已关闭", "bthq guard is already stopped"))
        return 0
    }
    let res = runCmd("/bin/launchctl", ["bootout", serviceTarget()])
    if res.status != 0 && getDaemonPID() != nil {
        let detail = res.stderr.isEmpty ? res.stdout : res.stderr
        fputs("\(t("关闭失败", "Failed to stop")): \(detail)\n", stderr)
        return 1
    }
    print(t("bthq 守护已关闭", "bthq guard stopped"))
    return 0
}

func toggleService() -> Int32 {
    if getDaemonPID() != nil {
        return stopService()
    } else {
        return startService()
    }
}

func printAudioSummary() {
    let devices = getAllDevices()
    let defIn = getDefaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    let defOut = getDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
    let defSys = getDefaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)

    for d in devices {
        let name = getStringProp(d, kAudioObjectPropertyName) ?? "?"
        let uid = getStringProp(d, kAudioDevicePropertyDeviceUID) ?? "?"
        let inCh = getChannelCount(d, kAudioObjectPropertyScopeInput)
        let outCh = getChannelCount(d, kAudioObjectPropertyScopeOutput)
        let sr = getFloat64Prop(d, kAudioDevicePropertyNominalSampleRate) ?? 0
        let run = getUInt32Prop(d, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0
        let bt = isBluetoothTransport(d)
        var flags: [String] = []
        if d == defIn { flags.append("DEF_IN") }
        if d == defOut { flags.append("DEF_OUT") }
        if d == defSys { flags.append("DEF_SYS") }
        var extra = ""
        if bt && outCh > 0 {
            extra = (sr >= 44100.0 && outCh >= 2)
                ? t(" [A2DP 高音质]", " [A2DP Hi-Fi]")
                : t(" [HFP 低音质]", " [HFP Low-Quality]")
        }
        print("id=\(d) \(bt ? "BT" : "nonBT") name=\"\(name)\"\(extra) uid=\"\(uid)\" in=\(inCh) out=\(outCh) sr=\(sr) running=\(run) flags=\(flags.joined(separator: ","))")
    }
}

func printFullStatus() {
    if let pid = getDaemonPID() {
        let pidText = pid > 0 ? "\(pid)" : "loaded"
        print(t("守护状态: 开启 (PID \(pidText))", "Guard status: active (PID \(pidText))"))
    } else {
        print(t("守护状态: 关闭", "Guard status: stopped"))
    }
    printAudioSummary()
}

func printUsage() {
    print(t(
        """
        bthq v\(version) — macOS 蓝牙耳机高音质 (A2DP) 守护工具

        用法:
          bthq                   一键切换开启/关闭高音质守护
          bthq on  | start       开启守护并立即恢复高音质
          bthq off | stop        关闭守护
          bthq status            查看当前守护状态与音频模式 (A2DP/HFP)
          bthq fix               立即执行一次检测与高音质恢复
          bthq log               查看最近守护日志
          bthq version           显示版本
          bthq help              显示帮助

        环境变量:
          BTHQ_LANG=zh|en        强制切换显示语言
        """,
        """
        bthq v\(version) — Keep macOS Bluetooth headphones in high-quality A2DP stereo

        Usage:
          bthq                   Toggle the background guard on/off
          bthq on  | start       Start guard and restore A2DP immediately
          bthq off | stop        Stop guard
          bthq status            Show guard status and audio profiles (A2DP/HFP)
          bthq fix               Run one immediate check & A2DP restore
          bthq log               Show recent daemon logs
          bthq version           Show version
          bthq help              Show this help

        Environment:
          BTHQ_LANG=en|zh        Force output language
        """
    ))
}

func attachDeviceListenersIfNeeded(_ devices: [AudioDeviceID]) {
    let btOutputs = devices.filter { isBluetoothTransport($0) && getChannelCount($0, kAudioObjectPropertyScopeOutput) > 0 }
    for d in btOutputs where !observedDeviceIDs.contains(d) {
        observedDeviceIDs.insert(d)
        for sel in [kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyStreams] {
            var addr = AudioObjectPropertyAddress(
                mSelector: sel,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectAddPropertyListenerBlock(d, &addr, logQueue) { _, _ in
                scheduleReconcile(reason: "bt-device-prop(\(d))", delay: 0.25)
            }
        }
        logMsg("watching BT output id=\(d) name=\"\(getStringProp(d, kAudioObjectPropertyName) ?? "?")\"")
    }
    observedDeviceIDs = observedDeviceIDs.intersection(Set(devices))
}

func scheduleReconcile(reason: String, delay: TimeInterval = 0.05) {
    logQueue.async {
        pendingReconcileWork?.cancel()
        let work = DispatchWorkItem {
            reconcile(reason: reason)
        }
        pendingReconcileWork = work
        logQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

func reconcile(reason: String) {
    if isBouncing { return }

    let devices = getAllDevices()
    attachDeviceListenersIfNeeded(devices)

    var defIn = getDefaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    if defIn != 0 && isBluetoothTransport(defIn) {
        if let safeMic = pickPreferredInputDevice(from: devices) {
            let btName = getStringProp(defIn, kAudioObjectPropertyName) ?? "\(defIn)"
            let micName = getStringProp(safeMic, kAudioObjectPropertyName) ?? "\(safeMic)"
            let st = setDefaultDevice(kAudioHardwarePropertyDefaultInputDevice, safeMic)
            logMsg("[\(reason)] switched DEF_IN off BT \"\(btName)\" -> \"\(micName)\" (id=\(safeMic)) status=\(st)")
            defIn = getDefaultDevice(kAudioHardwarePropertyDefaultInputDevice)
            usleep(300_000)
        }
    }

    let defOut = getDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
    guard defOut != 0, isBluetoothTransport(defOut) else {
        consecutiveFailures = 0
        return
    }
    guard let maxFmt = getMaxOutputFormat(defOut), maxFmt.sr >= 44100.0, maxFmt.ch >= 2 else {
        return
    }

    let curSR = getFloat64Prop(defOut, kAudioDevicePropertyNominalSampleRate) ?? 0
    let curOutCh = getChannelCount(defOut, kAudioObjectPropertyScopeOutput)
    if curSR >= 44100.0 && curOutCh >= 2 {
        consecutiveFailures = 0
        return
    }

    let btInputsRunning = devices.filter {
        isBluetoothTransport($0) &&
        getChannelCount($0, kAudioObjectPropertyScopeInput) > 0 &&
        (getUInt32Prop($0, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) == 1
    }
    if !btInputsRunning.isEmpty {
        if Date().timeIntervalSince(lastDirectMicLogTime) > 30 {
            lastDirectMicLogTime = Date()
            let names = btInputsRunning.map { getStringProp($0, kAudioObjectPropertyName) ?? "\($0)" }.joined(separator: ",")
            logMsg("[\(reason)] BT output is at \(curSR)Hz/\(curOutCh)ch because an app is directly capturing BT mic [\(names)]")
        }
        return
    }

    var srTarget = maxFmt.sr
    var srAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let srSetStatus = AudioObjectSetPropertyData(defOut, &srAddr, 0, nil, UInt32(MemoryLayout<Float64>.size), &srTarget)
    if srSetStatus == noErr {
        usleep(150_000)
        let newSR = getFloat64Prop(defOut, kAudioDevicePropertyNominalSampleRate) ?? 0
        let newCh = getChannelCount(defOut, kAudioObjectPropertyScopeOutput)
        if newSR >= 44100.0 && newCh >= 2 {
            logMsg("[\(reason)] restored A2DP via direct sample rate set (\(newSR)Hz/\(newCh)ch)")
            consecutiveFailures = 0
            return
        }
    }

    let cooldown: TimeInterval = consecutiveFailures >= 3 ? 60.0 : 10.0
    if Date().timeIntervalSince(lastBounceTime) < cooldown {
        return
    }

    guard let virtualOut = pickSilentVirtualOutputDevice(from: devices) else {
        logMsg("[\(reason)] BT output stuck at \(curSR)Hz/\(curOutCh)ch and no silent virtual output device available for safe reset")
        lastBounceTime = Date()
        return
    }

    isBouncing = true
    lastBounceTime = Date()
    let origSys = getDefaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)
    let btName = getStringProp(defOut, kAudioObjectPropertyName) ?? "\(defOut)"
    let virtName = getStringProp(virtualOut, kAudioObjectPropertyName) ?? "\(virtualOut)"
    logMsg("[\(reason)] BT \"\(btName)\" stuck in HFP (\(curSR)Hz/\(curOutCh)ch); bouncing output briefly via \"\(virtName)\"")

    let stOut = setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, virtualOut)
    var changedSys = false
    if origSys == defOut {
        changedSys = setDefaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice, virtualOut) == noErr
    }

    var restoredA2DP = false
    for _ in 0..<12 {
        usleep(120_000)
        let srNow = getFloat64Prop(defOut, kAudioDevicePropertyNominalSampleRate) ?? 0
        let runNow = getUInt32Prop(defOut, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 1
        if srNow >= 44100.0 && runNow == 0 {
            restoredA2DP = true
            break
        }
    }

    var restoreTarget = defOut
    var stRestoreOut = setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, defOut)
    if stRestoreOut != noErr {
        if let speaker = pickBuiltInSpeakerDevice(from: getAllDevices()) {
            restoreTarget = speaker
            stRestoreOut = setDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice, speaker)
            logMsg("[\(reason)] BT device disappeared during bounce; fell back DEF_OUT to BuiltInSpeaker (id=\(speaker), status=\(stRestoreOut))")
        }
    }
    if changedSys {
        _ = setDefaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice, restoreTarget)
    }

    usleep(350_000)
    let finalSR = getFloat64Prop(defOut, kAudioDevicePropertyNominalSampleRate) ?? 0
    let finalCh = getChannelCount(defOut, kAudioObjectPropertyScopeOutput)
    isBouncing = false

    if finalSR >= 44100.0 && finalCh >= 2 {
        consecutiveFailures = 0
        logMsg("[\(reason)] A2DP restored cleanly: \(finalSR)Hz/\(finalCh)ch (bounce=\(restoredA2DP), sw=\(stOut), rs=\(stRestoreOut))")
    } else {
        consecutiveFailures += 1
        logMsg("[\(reason)] A2DP bounce finished at \(finalSR)Hz/\(finalCh)ch (failures=\(consecutiveFailures))")
    }
}

let cmd = CommandLine.arguments.dropFirst().first ?? "toggle"
switch cmd {
case "on", "start", "--start":
    exit(startService())
case "off", "stop", "--stop":
    exit(stopService())
case "toggle", "--toggle":
    exit(toggleService())
case "status", "--status":
    printFullStatus()
    exit(0)
case "fix", "--once":
    logQueue.sync { reconcile(reason: "once") }
    printFullStatus()
    exit(0)
case "log", "--log":
    let txt = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
    let lines = txt.split(separator: "\n", omittingEmptySubsequences: false).suffix(30).joined(separator: "\n")
    print(lines.isEmpty ? t("(暂无日志)", "(no logs yet)") : lines)
    exit(0)
case "version", "-v", "--version":
    print("bthq \(version)")
    exit(0)
case "help", "-h", "--help":
    printUsage()
    exit(0)
case "--daemon":
    break
default:
    fputs("\(t("未知参数", "Unknown command")): \(cmd)\n", stderr)
    printUsage()
    exit(2)
}

logMsg("bthq starting")
logQueue.sync { reconcile(reason: "startup") }

for sel in [
    kAudioHardwarePropertyDefaultInputDevice,
    kAudioHardwarePropertyDefaultOutputDevice,
    kAudioHardwarePropertyDevices
] {
    var addr = AudioObjectPropertyAddress(
        mSelector: sel,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    let st = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, logQueue) { _, _ in
        scheduleReconcile(reason: "sys-prop(\(sel))", delay: 0.08)
    }
    if st != noErr {
        logMsg("warning: failed to attach listener for \(sel) status=\(st)")
    }
}

let timer = DispatchSource.makeTimerSource(queue: logQueue)
timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
timer.setEventHandler {
    reconcile(reason: "poll")
}
timer.resume()

dispatchMain()
