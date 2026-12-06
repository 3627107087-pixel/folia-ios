# Folia iOS 移植说明

把 `Folia-v1.0.0-普通版release-20261118-1159.apk` 移植为 iOS 15.4.1 可用的 IPA。

---

## 一、这个 App 到底是什么

拆包结论（`assets/capacitor.config.json` + `classes.dex` + 1.9MB 主 bundle）：

| 项目 | 结论 |
|---|---|
| 框架 | Capacitor 6（Android WebView 壳） |
| 包名 | `folia.geely` |
| 前端 | 完整 React + PixiJS + Three.js 离线 Web 应用（约 7.5MB） |
| 原生插件 | 只有 `@capacitor/splash-screen`、`@capacitor/status-bar` |
| 运行时外部请求 | **0 个**（69 个请求全部本地，完全离线） |

**关键发现：Folia 本质是一个「音乐播放状态读取器 + WebGL 视觉引擎」，不是一个播放器。**
它自己不存歌、不解码，而是读「别的 App 正在放什么」，然后把可视化铺满屏幕：

```
其他音乐 App ──(MediaSession)──> Android 原生层 ──JS──> WebGL 可视化
```

这决定了移植的核心难点：iOS 没有 `NotificationListenerService`，也没有车机 MediaCenter，
**Android 版的数据源在 iOS 上完全不存在**。

---

## 二、原生层逆向结果

从 `classes.dex` 提取出的真实接口（这是移植要填的洞）：

### 2.1 原有 Android 原生插件

| 插件类 | 负责 |
|---|---|
| `folia/geely/FoliaCorePlugin` | 频谱采集（AudioRecord，FFT=512 bins）、屏幕常亮、退出 |
| `folia/geely/FoliaBridgePlugin` | 通用 HTTP 请求代理、文件选择 |
| `folia/geely/MaterialsPlugin` | 素材库、字体目录（`/storage/.../Folia/Fonts`） |
| `folia/geely/companion/FoliaCompanionPlugin` | 播放状态、歌词获取（QQ/酷狗/网易云/咪咕） |
| `folia/geely/coloros/FoliaColorOsLyricsPlugin` | ColorOS 灵动歌词 |
| Geely OneOS MediaCenter | 车机媒体中心对接 |

### 2.2 前端真正依赖的接口契约（逆向自 bundle）

```js
// 频谱：32 段，每段 0..255
FoliaNative.startAudioSpectrum()
FoliaNative.stopAudioSpectrum()
FoliaNative.addListener('audioSpectrum', cb)
//   cb 收到: { bands: Uint8Array(32), power, bass, lowMid, mid, vocal, treble }  全部 0..255

FoliaNative.setKeepScreenOn({ enabled })     // 屏幕常亮
FoliaNative.getPlaybackState()               // 播放状态
FoliaCompanion.fetchLyrics({ title, artist, duration, mediaId })
FoliaCompanion.getPlaybackState()
```

**前端检测到插件不存在时会自动降级到 Web API**（`showOpenFilePicker` 已有 `<input type="file">` 兜底），
但会弹一条 `当前不在 Android 容器内，无法读取播放信息` 的提示条，且**频谱与可视化完全不会动**。

---

## 三、移植方案

### 3.1 架构

```
┌─────────────────────────────────────────┐
│  Folia.app (iOS 15.4+)                  │
│  ┌───────────────────────────────────┐  │
│  │ ViewController (WKWebView 容器)   │  │
│  │   └─ http://127.0.0.1:8731/       │  │
│  └───────────────────────────────────┘  │
│  ┌───────────────────────────────────┐  │
│  │ LocalHTTPServer (Swift, 300 行)   │  │  ← 必须，见 3.2
│  └───────────────────────────────────┘  │
│  ┌───────────────────────────────────┐  │
│  │ www/  (原封不动的 Folia 前端)     │  │
│  │   + ios-folia-shim.js  ← 适配层   │  │
│  └───────────────────────────────────┘  │
└─────────────────────────────────────────┘
```

### 3.2 为什么必须内置 HTTP 服务器

WKWebView 用 `file://` 加载时，以下全部失效：

- `<script type="module">` —— 跨源限制，主 bundle 直接不执行
- ES module 类型的 Worker —— Pixi 的 `monetBackground.worker` 会挂
- `fetch()` 本地资源 —— 封面、歌词加载失败

Folia 三者全用。所以给它一个真实的 `http://` 源是唯一干净解法。

**好消息**：module worker 在 iOS Safari **15.0** 就已支持（[caniuse](https://caniuse.com/wf-js-modules-workers)），
15.4.1 完全没问题，不需要 polyfill。

### 3.3 iOS 适配层做了什么

`ios-folia-shim.js`（15KB）在 main bundle 之前加载，把 Android 插件契约用 Web API 重新实现：

| Android 原生能力 | iOS 替代实现 |
|---|---|
| AudioRecord 采集频谱 | `AnalyserNode(fftSize=1024)` + 32 段对数分频 + 倾斜补偿 |
| MediaSession 读播放状态 | `<audio>` + `MediaElementAudioSourceNode` + `navigator.mediaSession` |
| 原生频谱推送 (监听器) | `requestAnimationFrame` 驱动，逐帧 emit |
| 屏幕常亮 | `navigator.wakeLock`（iOS 16.4+），Swift 侧 `isIdleTimerDisabled` 兜底 |
| 歌词（QQ/酷狗/网易云） | 本地 `.lrc` 解析（SRT/LRC 时间轴），在线部分走前端已有逻辑 |
| 文件选择 | `<input type="file" accept="audio/*">` + WKWebView `runOpenPanelWith` |

**关键改进：Android 版依赖「别的 App 在放什么」，iOS 版改成「直接放本地文件」，
所以纯 iOS 上反而可以独立工作、可视化真实音乐。**

---

## 四、实测验证结果

在 Playwright + Chromium 上对改造后的 iOS 前端做了完整验证：

```
适配层安装          ✅  Capacitor.Plugins = [FoliaNative, FoliaCompanion]
平台标识            ✅  getPlatform() = 'ios'
启动横幅            ✅  「当前不在 Android 容器内」已消失
React 挂载          ✅  #root 有子节点
WebGL canvas        ✅  400×865，有真实像素输出
模块解析            ✅  0 个 pageerror
```

端到端播放 + 频谱（用 8 秒测试音频：120BPM 鼓点 + 440Hz + 3.2kHz）：

```
播放状态    playing=true, title="流光", artist="夜幕", durationMs=8000   ✅
元数据解析  "测试歌手 - 测试曲目.wav" → 歌手/标题正确切分               ✅
频谱三帧    power: 148 → 154 → 139
            bass : 126 → 180 →  91   ← 随鼓点包络真实起伏
            sum  : 4731 → 4942 → 4439
前端消费    listeners=1，可视化已接收                                  ✅
```

**bass 段随鼓点变化这组数据，证明频谱链路是真实工作的，不是装饰。**

---

## 五、怎么编译出 IPA

> ⚠️ 本机是 Android/Ubuntu 环境，**没有 Xcode，无法编译 iOS 二进制**。
> iOS 的 arm64 Mach-O 必须在 macOS + Xcode 上编译，这是平台硬约束。

### 方案 A：自己编（有 Mac / 云 Mac）

```bash
cd Folia-iOS
bash build.sh
# 产物: build/Folia-com.folia.ios-unsigned.ipa
```

需要 Xcode 15+（iOS 15.4 部署目标）。脚本已做资源自检，缺 `ios-folia-shim.js` 会直接报错。

### 方案 B：用 GitHub Actions 免费编（不需要 Mac）

建一个仓库，把 `Folia-iOS/` 推上去，加 `.github/workflows/ios.yml`：

```yaml
name: build-ipa
on: [push, workflow_dispatch]
jobs:
  build:
    runs-on: macos-14
    steps:
      - uses: actions/checkout@v4
      - run: bash Folia-iOS/build.sh
      - uses: actions/upload-artifact@v4
        with:
          name: folia-ipa
          path: Folia-iOS/build/*.ipa
```

macOS runner 是免费的（公开仓库）。跑完直接下 artifact。

### 装到手机（你有 TrollStore）

1. 把 IPA 传到手机（AirDrop / 文件 App / `http://<手机IP>:端口` 局域网）
2. 文件 App 里点开 IPA → 分享 → **用 TrollStore 打开**
3. TrollStore → Install → 桌面出现 Folia

TrollStore 装的是**永久签名**，不需要 Apple ID，重启也不掉。

---

## 六、已知限制

| 项 | 说明 |
|---|---|
| 无法读取其他 App 的播放 | iOS 系统级限制，任何第三方 App 都做不到。已改为本地文件播放 |
| 在线歌词会少 | 原版靠 QQ/酷狗/网易云接口，iOS 版主要走本地 `.lrc` |
| 车机功能无对应 | Geely OneOS / ColorOS 歌词是 Android 车机专属，iOS 无此场景 |
| CarPlay | 未接（需要 Apple CarPlay entitlement，需向 Apple 申请） |
| 后台播放 | 已配 `UIBackgroundModes: audio`，锁屏可控 |

---

## 七、文件清单

```
Folia-iOS/
├── build.sh                          # 一键编译脚本
├── Folia.xcodeproj/
│   ├── project.pbxproj               # 工程文件（已校验：26 项引用全部匹配）
│   └── xcshareddata/xcschemes/Folia.xcscheme
├── Assets.xcassets/AppIcon.appiconset/   # 15 张 iOS 全套图标（从原 icon.webp 生成）
├── Folia/
│   ├── AppDelegate.swift             # 入口
│   ├── ViewController.swift          # WKWebView + 文件选择 + 音频会话
│   ├── LocalHTTPServer.swift         # 本地静态服务器（含路径穿越防护）
│   ├── Info.plist                    # 22 项配置，已用 plistlib 校验
│   └── www/                          # 7.5MB 原前端 + ios-folia-shim.js
└── ios_compat_layer.js               # 适配层源文件（与 www/ios-folia-shim.js 同内容）
```

---

## 八、给你的建议

按「性价比」排序：

1. **先用方案 B（GitHub Actions）编一次**，10 分钟出 IPA，装进 TrollStore 试真机
2. 真机如果可视化卡顿 → `ViewController.swift` 里把 `webView.customUserAgent` 设成桌面 UA，Pixi 会走性能更好的分支
3. 如果想要「完全不依赖 Xcode」的版本 → 我可以再做一个纯 HTML5 PWA 版本，用 Safari「添加到主屏幕」即可全屏运行，代价是没有 TrollStore 那种独立图标和后台音频

需要我继续做哪一步，说一声。
