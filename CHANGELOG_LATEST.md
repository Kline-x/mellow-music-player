### 🎶 内置四大真实落雪音源与全曲防 30s 自动故障转移 (Built-in LX Sources & Auto-Failover)
- **开箱即用内置 4 款实测存活落雪真源**：默认随包内置并激活 **星海音乐源 (`v3.2.22`)、长青SVIP音源 (`v1.3.0`)、轻量音源 (`v2.1.0`)、幻音音源**，同时打通 QQ 音乐与咪咕音乐真实脚本调度，实现全平台 `10 / 10` 音源就绪；
- **全端原生 JS 沙箱升级**：Android（隔离 WebView）、macOS（Apple JavaScriptCore）、Windows（独立 Chakra JSRT 运行时）统一支持 `8s` 初始化宽限与 SSRF 代理防护；
- **四重防 30 秒试听与逐源自动切换**：自动忽略曲目自带 `isPreview` / `mzstatic` 30s 试听片段并强制优先全曲解析；解码后若检测到 `15~48s` 隐式试听截断或底层音频引擎报错，自动拉黑失效源并逐源排除重试（最多 3 轮），落雪脚本原平台缺源时自动跨平台检索 QQ (`tx`) / 酷我 (`kw`) `mid` 补盲。

### 🛡️ Windows 桌面端双核心崩溃根治与原生质感升级 (Windows Stability & Native Polish)
- **彻底根治 `chakra.dll` 冷启动并发崩溃**：重构 Windows JSRT 沙箱为每脚本独立 `JsRuntimeHandle` + 禁用后台并发回收线程 + 配对 `JsAddRef`/`JsRelease` 生命周期管理；
- **彻底根治 `flutter_windows.dll` 最大化/弹窗关闭闪退**：针对上游 Flutter Engine `AccessibilityBridge` 空指针缺陷，在顶层窗口与子视图守卫 `WM_GETOBJECT`（仅开启系统屏幕阅读器时放行），4K 最大化、换源与弹窗交互零崩溃；
- **Win32 GDI+ 桌面悬浮词通透度跃升**：改用 `CreateDIBSection` 原位 `PixelFormat32bppPARGB` 零拷贝渲染消除二次变暗，大幅提升主/次行亮度与深浅壁纸对比度，悬停即现 6 键矢量微控手柄；
- **单实例互斥与 4K 居中字体统一**：全局统一 `Microsoft YaHei UI` 消除阴阳字重，首屏精准居中且防双开；统一浅/深色全局 `SwitchThemeData` 呈现温润白瓷质感，并规范 `@version` 展示消除双 `v`。

### 🎛️ 实时声学 DSP、多端灵动岛与局域网 23333 控制 (DSP, Dynamic Island & LAN API)
- **全平台真·实时 10 频段均衡器与 3D 环绕**：无缝联动 Windows（Media Foundation + XAudio2 DSP）、macOS、Android 音频管线；
- **三端系统媒体联动与局域网开放控制**：支持 Android 超级岛/原子岛与应用内灵动岛、macOS/Windows 原生桌面悬浮歌词、局域网 `23333` REST/Skill 控歌与语音闪避（Ducking）。

### 🚀 全端在线更新 (OTA) 与物理真机零缺陷闭环 (OTA & Real-Device E2E)
- **在线更新链路修复与安全加固**：打通 GitHub Release API、多镜像回退与强制 64 位 SHA256 完整性校验，修复客户端内在线检查与下载更新链路；
- **三台物理真机零缺陷 E2E 闭环**：在 **Windows 11 4K (`192.168.1.8`)、macOS arm64 原生客户端、Android 15 物理真机** 上全部完成实机回归零崩溃通过；全仓 `flutter analyze` 零告警，`398` 项自动化测试 100% 通过。
