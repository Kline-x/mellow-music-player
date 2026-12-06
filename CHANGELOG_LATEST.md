### 🏝️ vivo / iQOO 全局悬浮原子岛与实时歌词胶囊 (Global Floating Atomic Island & Live Capsule Lyrics)
- **免 Root 跨应用全局悬浮原子岛引擎 (`MellowGlobalIslandOverlay`)**：无需 Root 与包名伪装，基于 `TYPE_APPLICATION_OVERLAY` 精准锚定在 `max(statusBarInsetTop, cutoutSafeTop) + 4dp` 状态栏正下方居中区域（完全避让系统 `StatusBar` 触摸拦截与打孔区域），在 vivo / iQOO（OriginOS 7 / Android 17 等）退回桌面或切入其他应用时自动显现；
- **收起态 `256×36dp` 胶囊实时歌词**：收起态胶囊内置专有单行歌词展示区（`120ms` 平滑淡入切换、无逐字时间轴时优雅回退歌名），轻触胶囊阻尼平滑展开毛玻璃播控大卡（专辑封面、歌名、歌手、实时歌词、可拖拽进度条、上一首/播停/下一首、打开润音/收起），支持 OriginOS 7 Android 17 零 BAL 拦截秒速唤回前台；
- **默认防双岛冲突保护**：在小米、OPPO、荣耀等已具备系统原生流体云/超级岛的机型上默认严格关闭桌面悬浮岛，彻底避免上下双岛重叠，并支持用户在设置页随时自定义微调。

### ⚡ 4 路并发分片极速 OTA 在线更新引擎 (4-Part Range Multipart & High-Speed Mirror Pool)
- **高速镜像池升级与真实带宽测速**：升级 `edgeone.gh-proxy.org` 等实测可用高速镜像池并剔除证书异常及首包假快限速源；多端点版本清单并发竞速（约 `1.3s` 完成），通过 `256KB` 真实吞吐流采样动态优选下载主通道；
- **4 路 HTTP Range 并发分片与断点续传**：`>= 2MB` 安装包默认开启 **4 路并发 HTTP Range 分片下载**，配合 `.part` / `.part.meta` 持久化分片断点续传、协议降级校验与慢分片动态漂移换源（Windows 11 / macOS 15 / Android 15 实测峰值 `8~15 MB/s`，全流程 `4~12s`）；
- **流式强校验与安装授权闭环**：全端落地 `64` 位流式 SHA256 强校验（0 整包入内存防 OOM），升级 `UpdateDialog` `80ms` 节流实时网速/进度渲染及 Android「未知来源安装权限」授予后自动续装闭环。

### 🛡️ Android 准备期播停双向死锁根治与单实例任务栈加固 (Playback Deadlock Fix & SingleTask Hardening)
- **双重破锁彻底消除准备期卡死**：重构 `MellowAndroidPcmEngine.waitPauseAndConsumeSeek()` 在首帧未送达前（`!hasDeliveredAudio`）不因 `paused == true` 阻塞于解码前，先完成首帧解码与 `onPrepared` 上报，再由 `!isReleasedOrPaused()` 守卫在写入 `AudioTrack` 前安静挂起（暂停态切换音质绝不偷跑半帧声音）；同步修正 `MellowPlaybackService.resume()` 在准备期窗口立即释放 `engine` 暂停锁与申请音频焦点，彻底根治「暂停态切音质后点播放卡死」与「切歌 `150ms` 内极速暂停再续播无响应」；
- **`singleTask` 全局唯一任务栈与回调身份守卫**：将 `.MainActivity` 升级为 `android:launchMode="singleTask"` 并移除空 `taskAffinity`，配合 `clearCallback(callback)` 身份比对，从通知栏、桌面或悬浮原子岛唤回时始终复用全局唯一 `MainActivity` 与唯一 `FlutterEngine` 渲染线程组。

### ✅ 四端物理真机压测与 Carbon 零缺陷闭环 (Multi-Device E2E & Carbon Quality Gate)
- **四台物理真机实测零缺陷**：在 **vivo V2520A（OriginOS 7 / Android 17）**、**Redmi K60（Android 15）**、**Windows 11** 与 **macOS 15** 四台物理设备上完成实机全链路验收；
- **旗舰独立审查与全绿门禁**：通过 `Gemini 4 Carbon (High)` 多轮独立显微镜级逐行终审并签发 **`ZERO_ISSUES`**，`flutter analyze` **0 issues**，全量 **428** 项自动化测试 `100%` 通过。
