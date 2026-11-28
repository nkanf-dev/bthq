<p align="center">
  <img src="assets/icon.svg" width="96" height="96" alt="bthq icon" />
</p>

<h1 align="center">bthq</h1>

<p align="center">
  一键守护 macOS 蓝牙耳机高音质（A2DP 立体声），防止通话软件自动切到低音质麦克风模式（HFP）。
</p>

<p align="center">
  <a href="README.md">English</a> | <strong>简体中文</strong>
</p>

---

## 为什么需要它？

在 macOS 上，只要系统默认输入被切到蓝牙耳机麦克风，或通信软件占用了蓝牙输出流导致驱动卡在 **HFP/eSCO（16 kHz 单声道）**，耳机音质就会断崖式下降，甚至切回系统麦克风后依然无法自愈。

`bthq` 通过 CoreAudio 事件监听实现两件事：
1. **锁定麦克风**：一旦系统默认输入切到蓝牙设备，立即切回 Mac 内置麦克风（或非蓝牙麦克风）。
2. **恢复 A2DP**：若蓝牙输出卡在 `< 44.1 kHz` / 单声道而蓝牙麦克风空闲，优先直接恢复高采样率；若持续播放导致系统拒绝切换，则通过静音虚拟输出设备瞬时释放再切回，恢复 44.1 kHz 立体声。

## 安装

### Homebrew（推荐）

```sh
brew install nkanf-dev/tap/bthq
```

### 从源码安装

```sh
git clone https://github.com/nkanf-dev/bthq.git
cd bthq
make install PREFIX="$HOME/.local"
```

## 用法

```sh
bthq             # 一键切换开启 / 关闭后台守护
bthq on          # 开启守护并立即恢复高音质（注册开机自启 LaunchAgent）
bthq off         # 关闭守护并卸载 LaunchAgent
bthq status      # 查看守护状态与当前音频设备模式（A2DP / HFP）
bthq fix         # 立即执行一次检查与恢复（不开启后台守护）
bthq log         # 查看最近日志
```

命令行输出会自动跟随系统语言（支持中文 / English），也可通过环境变量 `BTHQ_LANG=zh` 或 `BTHQ_LANG=en` 指定。

## 说明

- 零第三方依赖，纯 Swift + CoreAudio 实现。
- 如果你在特定应用（如 QQ / 浏览器）的**应用内音频设置**中手动指定了蓝牙耳机麦克风，应用会绕过系统默认输入直接打开蓝牙麦克风；请将应用内输入保持为「系统默认」或「MacBook 麦克风」。

## License

[MIT](LICENSE)
