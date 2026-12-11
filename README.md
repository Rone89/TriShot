# TriShot

**iOS 原生真三摄同步胶片相机** — 基于 `AVCaptureMultiCamSession` 与单 Pass Metal GPU 渲染管线，在 iPhone Pro 上同时调用**超广角（0.5×）、主摄（1×）与物理长焦（3× / 4× / 5×）**三颗镜头零延迟同步抓拍，呈现所见即所得的多焦段电影感胶片成片。

![Platform](https://img.shields.io/badge/Platform-iOS%2016.0%2B-black)
![Swift](https://img.shields.io/badge/Swift-5.9-orange)
![Metal](https://img.shields.io/badge/Renderer-Metal-blue)
![Release](https://img.shields.io/badge/Release-v2.0.0-brightgreen)
![License](https://img.shields.io/badge/License-MIT-lightgrey)

---

## 核心特性

### 1. 真三摄零延迟同步抓拍 & 高画质双模式
- **三档硬件自适应**：
  - **iPhone Pro 三摄机型**：同时开启超广角 + 主摄 + 物理长焦（自动识别 2× / 3× / 4× / 5× 真实物理焦段），自动协商 `hardwareCost` 与 `systemPressureCost ≤ 1.0` 硬件预算，并在预算内优先开启低延迟标准防抖与平滑对焦。
  - **双摄 / 单摄机型**：自动平滑降级为双摄并发 + 中心裁切或单摄兜底，不黑屏、不闪退。
- **PTS 帧级同步抓拍（ZSL）**：每路维护环形帧缓存，快门瞬间配对时间差最小的三帧组合（通常同步差 `< 16ms`），抓拍运动物体三格不错帧。
- **夜景多帧防鬼影降噪**：快门瞬间自动在 Metal 中对每颗镜头连续多帧进行 ISO 自适应防鬼影时域叠加，并配合暗部保边去彩噪，大幅净化夜拍与长焦暗部噪点。
- **「抓拍 / 高画质」双模式切换**：抓拍模式追求同瞬间零延迟同步；高画质模式逐镜调用系统原生高像素与夜景算法再统一走胶片管线合成。
- **默认锁定真长焦**：始终优先物理长焦镜头，同时保留可手动开启的「防糊保护」开关（仅在极近或极暗光下辅助回退主摄等效倍率裁切）。

### 2. 6 款原创胶片预设 + 外部 `.cube` 3D LUT 自由导入
- **内置 6 档风格**：`Portra 400`（暖调人像）、`Superia`（日系清冷）、`800T`（夜景电影 + 高光红晕 Halation）、`Gold 200`（复古阳光）、`黑白 HP5`（银盐高对比）与 `原色直出`。
- **支持导入外部 `.cube` 3D LUT**：点击底部胶片栏 `+ 导入` 即可载入行业标准 `.cube` 电影调色文件（Metal 硬件 3D 纹理三线性插值），全管线实时预览与出片生效。
- **三格色温与明暗深度统一**：以主摄为基准实时平滑对齐超广角与长焦的白平衡色偏与曝光差，让三颗镜头像同一卷胶片出片。
- **光学质感增强**：支持滤镜浓淡调节（0–100%）、黑柔高光扩散（Black Pro-Mist 风格柔晕）与可选胶片随机边缘漏光。

### 3. 多版式构图 & 5 款原生分辨率边框
- **4 种多摄版式**：竖排三格、横排三联画、一大两小杂志风、前后镜头同框。
- **5 款程序化高清边框**：经典胶片黑框、极简画廊白边、2.35:1 电影宽银幕、复古拍立得留白、无边框细缝；所有边框与印字均按目标导出分辨率（轻巧 / 标准 / 超清）原生锐利绘制。
- **复古印字与电影字幕**：支持开关复古暖橙日期钢印（如 `'26 12 11`）、自动城市地点印字、真实等效焦段印字（如 `13mm · 24mm · 100mm`）以及自定义电影短字幕条。

### 4. 有声实况 Live Photo & 三格同步视频
- **原生有声 Live Photo**：开启顶部 `LIVE` 后，自动记录快门前后共 3 秒的三格同步动态与环境声音，直接写入系统相册原生实况照片，并支持在 App 预览页长按有声回放。
- **长按录三格同步视频**：长按快门即刻录制带胶片滤镜、边框与声音的三格视频，支持**上滑锁定持续录像**、一键**静音/收音**，以及在预览页**一键转为无限循环 GIF 动图**分享。

### 5. 拍后无损精修 & 内置胶片暗房作品集
- **拍后无损精修**：预览页点击「精修」，可直接在三格内**单指拖动 / 双指缩放**独立微调构图（零黑边边界夹紧）、一键翻转「近→中→远 / 远→中→近」顺序，并无损重切胶片、自定义 LUT、浓淡、边框与字幕。
- **内置极简暗房相册**：自动按拍摄日期与胶片归档作品，支持**按住瞬间对比「原色 vs 胶片成片」**、多选批量存入相册与批量分享。
- **随身相机操控与仪式感**：音量键实体快门、点击对焦 + 上下滑小太阳调曝光、长按 0.5s 锁定 AE/AF、CoreMotion 水平仪、柔和补光灯、3s / 10s 倒计时、完整 EXIF / GPS 定位写入、个人配方一键收藏以及 12 / 24 张「胶卷盲拍暗盒」模式。

---

## 下载与安装（未签名 IPA）

前往本仓库的 [**Releases 页面**](https://github.com/Rone89/TriShot/releases/latest) 下载最新的 `TriShot-v2.0.0-unsigned.ipa`。

- **巨魔商店（TrollStore）**：将未签名 IPA 传至 iPhone，使用 TrollStore 直接打开安装即可。
- **自签工具（Sideloadly / AltStore / 爱思助手 / 个人企业证书）**：使用自己的签名证书对未签名 IPA 签名并安装到真机，首次启动在「设置 → 通用 → VPN 与设备管理」中信任证书。
- **推荐设备**：iPhone 11 Pro 及以上三摄 Pro 机型（推荐 iPhone 15 / 16 / 17 / 18 Pro 系列获得最佳三摄并发与防抖体验），系统要求 **iOS 16.0+**。

---

## 从源码自行编译

环境要求：macOS + Xcode 15+ + [XcodeGen](https://github.com/yonaskolb/XcodeGen)

```bash
git clone https://github.com/Rone89/TriShot.git
cd TriShot
xcodegen generate
open TriShot.xcodeproj
```

在 Xcode 的 **Signing & Capabilities** 中选择你的开发团队（Team），连接 iPhone 真机即可编译运行。如需构建无签名 Release 包：

```bash
xcodebuild -project TriShot.xcodeproj \
  -scheme TriShot \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  build
```

---

## 开源声明

本项目全部代码、Metal 着色器、胶片色彩算法、边框纹理与图标均为独立原创实现，采用 [MIT License](LICENSE) 开源。
