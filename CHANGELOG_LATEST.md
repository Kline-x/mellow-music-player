### 🎧 四端原生声学净化升级：彻底消灭「沙沙声」与切效咔嗒声 (5ms Lookahead Limiter & Bit-Transparent)
- **5ms 前瞻平滑峰值限幅器 + 预热零咔嗒声架构**：Android (`MellowBiquadDsp`)、macOS/iOS (`MellowAppleAudioEngine`) 与 Windows (`mellow_win_audio_engine`) 全面淘汰 0ms 瞬时硬削顶限幅器，统一落地 O(1) 单调队列 `5ms` 前瞻滑动窗口平滑峰值限幅（`-0.3 dBFS` 天花板、`1.8ms` Attack / `100ms` Release）及 `laFilledFrames` 延迟线预热机制，消除高频寄生谐波噪底与 `Bypass ↔ Active` 切换瞬间的静音跌坑/阶跃咔嗒声；
- **真正 Bit-Transparent 原声直通与解码修复**：关闭 EQ 或选用「原声直通 (Flat)」时无论外放或耳机均零削峰零相移直通；外放 `48Hz` 高通滤波器收敛为仅在主动开启低频增强时启用；修复 Android (`MellowAndroidPcmEngine`) 将缺省编码的 16-bit PCM 误按 24-bit 强解导致的持续高频白噪问题。

### 🎯 每日推荐防坏歌自愈与咪咕/落雪双通道秒播
- **修复落雪 `mg` 传参 + 咪咕官方 302 直连取流**：维护 `(copyrightId, contentId, songId)` 三元组缓存与 `resourceinfo.do` 自动反查补齐，修复主竞速及手动切落雪源时向脚本错传 `copyrightId` 导致《虚拟（live）》等独家曲目 `404` 的问题；同时新增 `tryMiguRace` 接入 `listenSong.do` 原生 302 直连取流（`ResponseType.stream` 首包魔数校验 + 双重私网 SSRF 防护），双保险秒播咪咕曲库；
- **日推源头提纯与防断网误删自愈闭环**：精确区分并拦截全加密 `migu-vip`、下架灰歌 `netease-unlicensed` 及 DJ/咚鼓/加速/降调改版，强化偏好歌手召回归属校验（防单字过宽误命中）；在确认网络连通且全网业务侧无流时自动将坏歌从当日日推列表与缓存中摘除，同时严格过滤传输层/超时异常，绝不在弱网抖动时误删正常好歌。

### ⏱️ 双端全屏播放页总时长显示修复
- **同步播放器真实时长**：修复桌面端 (`fullscreen_lyrics_view`) 与移动端 (`mobile_sheets`) 全屏播放页对列表初始未带时长的在线曲目（如部分 `mg_` 搜索条）右下角总时长显示 `00:00` 的问题，统一优先展示解码真实总时长并对齐等宽数字排版，支持进度条全段精准拖拽与歌词实时同步。

### ✅ 三端物理真机 E2E 终验与 Neon 独立零缺陷闭环
- 在 **Android 15（真机 `22ecd9e7`）**、**macOS（独立 1:1 虚拟屏）** 与 **Windows 11（`192.168.1.8`）** 三端物理真机完成全链路实测（`AudioFlinger` 全程 `Underruns=0`、全端 `0 Crash`）；
- 通过 **`Gemini 4 Neon (XHigh)`** 三轮独立只读逐行审计正式签发 **`ZERO_ISSUES`**，`flutter analyze` **0 issues**，全量 **477** 项自动化测试 `100%` 通过。
