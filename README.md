<p align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="bthq icon" />
</p>

<h1 align="center">bthq</h1>

<p align="center">
  Keep macOS Bluetooth headphones in high-quality A2DP stereo mode with one command.
</p>

<p align="center">
  <strong>English</strong> | <a href="README.zh-CN.md">简体中文</a>
</p>

---

## Why?

On macOS, when an app activates a Bluetooth headset's microphone (or when system default input switches to the headset), CoreAudio drops the output profile from **A2DP (44.1 kHz stereo)** to **HFP/eSCO (16 kHz mono)**. Even after switching input back to the built-in Mac mic, `BTAudioHALPlugin` often stays latched in HFP while output audio is streaming.

`bthq` watches CoreAudio events and does two things:
1. **Locks input away from Bluetooth**: whenever Default Input switches to a Bluetooth device, it immediately restores the Mac built-in (or non-Bluetooth) microphone.
2. **Restores A2DP stereo**: if Bluetooth output stays stuck below `44.1 kHz` / 2ch while the Bluetooth mic is idle, it restores full sample rate directly or briefly bounces output through a silent virtual audio device so `BTAudioHALPlugin` drops eSCO and returns to A2DP.

## Install

### Homebrew

```sh
brew install nkanf-dev/tap/bthq
```

### Build from source

```sh
git clone https://github.com/nkanf-dev/bthq.git
cd bthq
make install PREFIX="$HOME/.local"
```

## Usage

```sh
bthq             # Toggle background guard on / off
bthq on          # Start LaunchAgent guard and restore A2DP immediately
bthq off         # Stop LaunchAgent guard
bthq status      # Show guard status and audio profiles (A2DP / HFP)
bthq fix         # Run one immediate check & restore without starting daemon
bthq log         # Show recent guard logs
```

CLI output follows your system language (`en` / `zh`), and can be overridden with `BTHQ_LANG=en` or `BTHQ_LANG=zh`.

## Notes

- Zero third-party dependencies (pure Swift + CoreAudio).
- If an app explicitly overrides system settings to open the Bluetooth microphone directly inside its own audio preferences, keep its in-app microphone set to **System Default** or **MacBook Microphone**.

## License

[MIT](LICENSE)
