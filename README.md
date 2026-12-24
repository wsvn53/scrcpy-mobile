# Scrcpy Remote Cam (`scrcpy-mobile`)

基于 [wsvn53/scrcpy-mobile](https://github.com/wsvn53/scrcpy-mobile)（上游 [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy)）深度定制的 **iOS ↔ Android 双端远程控制、远程虚拟摄像头与触觉同步套件**。

> 原项目提供基础的 iOS 端 ADB/VNC 投屏能力；本仓库在此基础上完成了 **iOS 端 UI/连接/配对重构**，并新增了 **Android 伴生端（`android-cam`）**，实现双端协同的远程虚拟相机推流与实时震动回传。

---

## 核心改动与新增特性

### 1. iOS 端（`Scrcpy Remote Cam` · `scrcpy-app/`）
- **Android 11+ 无线调试二维码配对 & 自动发现**
  - iPhone 端展示兼容 AOSP `AdbQrCode.java` 的高清高对比度配对二维码（`WIFI:T:ADB;S:studio-...;P:...;;`，深色模式下强制纯白静区，无需请求相机权限）；安卓手机「开发者选项 → 无线调试 → 使用二维码配对设备」扫码后，iPhone 通过独立 `NWBrowser` + 纯 mDNS 解析自动执行 `adb pair` 并发现连接端口。
  - 同时支持 **6 位配对码配对**、三类 mDNS（`_adb-tls-connect._tcp` / `_adb-tls-pairing._tcp` / `_adb._tcp`）实时监听、私有 Wi-Fi 5555 端口兜底扫描、自动添加设备及随机无线端口无感刷新。
- **Liquid Glass UI 与自动设备识别**
  - 全新 Liquid Glass 风格界面、重设计的主页设备卡片与不透明连接状态页。
  - 自动探测并展示 Android 设备的厂商、营销机型名、设备名与系统版本，内置**离线厂商矢量 Logo**。
- **远程虚拟摄像头推流（iPhone → Android）**
  - 基于 SCAM v1 / SCMC v1 协议将 iPhone 实时画面推送至 Android 虚拟相机，支持 **HEVC All-Intra**、**H.264 All-Intra**、**HD 低延迟**与 **RAW NV12** 模式。
  - 支持 SCMC 相机状态自动跟随启停、迷你胶囊画中画（PiP）、水平镜像与画面旋转。
- **实时触觉震动同步（Android → iPhone）**
  - 解析 Android 端回传的 SCMC `EVT_HAPTIC (0x11)` 事件并通过 CoreHaptics 实时还原震感，提供独立的震动同步开关与参数设置。
- **交互与本土化增强**
  - 新增 Android 经典三大金刚键（返回 / 主页 / 多任务）、SDL3 音频混音模式（不打断后台音频）、边缘手势防误触开关与全量简体中文（`zh-Hans`）本地化。
  - 独立 Bundle ID（`com.mobile.scrcpy-ios.remotecam`）与 URL Scheme（`scrcpy2cam://`），可与原版 App 并存安装。

### 2. Android 端（`Scrcpy Cam` · `android-cam/`）
- **Material 3 界面与自动设备识别**
  - 全新 Material 3 主页与已连接设备卡片，自动解析本机及对端设备身份信息，全量简体中文界面。
- **系统级虚拟相机引擎（ReCam + LSPosed）**
  - 集成系统级 ReCam 引擎与 Camera1 / Camera2 / CameraX（含 `ImageReader` YUV 注入）LSPosed Hook，兼容微信/支付宝扫码等应用，支持传感器方向自动对齐。
  - 内置低延迟本地回环中继（`127.0.0.1:19528`），无 iPhone 推流时毫秒级旁路并自动恢复物理摄像头。
- **低延迟视频解码与 SCMC 控制/震动同步**
  - SCAM v1 TCP 接收服务（默认端口 `19527`），支持 MediaCodec 低延迟解码（H.265 All-Intra / H.264 / RAW NV12）与 ARM64 NEON 缩放转换。
  - SCMC 控制通道自动通知 iPhone 启停推流，并实时采集并回传设备震动事件（`EVT_HAPTIC 0x11`）；适配 Android 15 `dataSync` 省电与唤醒节流策略。

---

## 快速安装与使用

从 [GitHub Releases](https://github.com/fengkaobanli/scrcpy-mobile/releases) 下载对应安装包：

| 平台 | 安装包 | 说明 |
| --- | --- | --- |
| **iOS** | `Scrcpy-Remote-Cam-SideStore.ipa` | 无签名 SideStore / AltStore 友好包（已移除 Extension，免占额外 App ID） |
| **Android** | `scrcpy-cam-release.apk` / `scrcpy-cam-debug.apk` | 伴生接收端 + LSPosed 虚拟相机模块（需 Root + LSPosed） |

### 1. 无线 ADB 配对与投屏
1. 确认 iPhone 与 Android 处于同一 Wi-Fi，在 Android 开启「设置 → 开发者选项 → 无线调试」。
2. 在 iOS 端点击 **扫码配对**，用 Android 的「使用二维码配对设备」扫描 iPhone 屏幕上的二维码（或切换到 **配对码** 模式输入 6 位码）。
3. 配对完成后设备会自动出现在主页并识别品牌与机型，点击卡片即可连接投屏。

### 2. 远程虚拟摄像头推流
1. 在已 Root 的 Android 手机安装 `scrcpy-cam-release.apk`，在 **LSPosed** 中启用模块并勾选 `Scrcpy Cam` 及目标扫码/拍照应用，重启目标应用。
2. 打开 **Scrcpy Cam** 启动接收服务（默认监听 `19527` 端口，支持局域网 Wi-Fi 或 Tailscale / EasyTier 组网）。
3. 在 iOS 端选择远程摄像头推流并填入 Android 的 `IP:19527` 即可使用（开启 SCMC 自动跟随后，目标应用打开相机即自动推流）。

---

## 本地构建

- **iOS 端**：先编译依赖 `make libs && make -C porting scrcpy-server`，再使用 Xcode 打开 `scrcpy-app/Scrcpy Remote.xcodeproj` 构建 `Scrcpy Remote`。
- **Android 端**：
  ```sh
  cd android-cam
  ./gradlew testDebugUnitTest assembleDebug assembleRelease
  ```
- 协议细节见 [docs/remote-camera-protocol.md](docs/remote-camera-protocol.md)。

---

## 致谢与许可

- 原项目：[wsvn53/scrcpy-mobile](https://github.com/wsvn53/scrcpy-mobile) · 上游核心：[Genymobile/scrcpy](https://github.com/Genymobile/scrcpy)
- 本项目沿用 [MIT License](LICENSE)。
