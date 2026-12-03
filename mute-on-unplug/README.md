# MuteOnUnplug（耳机拔出自动静音）

一个只做一件事的 macOS 极简守护程序：监听耳机拔出或断开瞬间，立即将当前音频输出设备静音，彻底防止在工位或公共场合外放社死。

## 支持设备

- 3.5 mm 有线耳机
- AirPods 和其他蓝牙耳机
- 名称中包含 `Headphone`、`Headset`、`Earbuds`、`耳机` 等字样的 USB 耳机

## 环境要求

- macOS 12.0+
- 已安装 Apple Command Line Tools（系统带 `clang` 即可）
- 零第三方依赖、不联网、不占用菜单栏或 Dock

## 一键编译安装

```zsh
cd mute-on-unplug
chmod +x build.sh install.sh uninstall.sh
./install.sh
```

安装脚本会自动编译通用二进制（同时支持 Apple Silicon 与 Intel），安装到 `~/Library/Application Support/MuteOnUnplug/`，并注册 `~/Library/LaunchAgents/com.local.MuteOnUnplug.plist` 开机自动运行。

如果只想单独编译和跑内置自检：

```zsh
./build.sh
```

## 验证效果

插入或连上耳机，确认声音正从耳机输出，然后拔出或断开蓝牙耳机——Mac 的当前扬声器输出应立即变为静音。

> [!TIP]
> 如果遇到少数外接音频设备驱动不支持标准 CoreAudio 静音接口，程序会自动降级调用 macOS 原生系统音量控制命令完成静音。

查看运行日志：

```zsh
tail -n 30 ~/Library/Logs/MuteOnUnplug.log
```

## 彻底卸载

```zsh
./uninstall.sh
```
