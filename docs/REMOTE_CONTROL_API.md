# 润音音乐播放器（Mellow Music）局域网双轨控歌 HTTP API 协议文档

> 默认监听端口：`23333`（可在设置卡片中修改为 `1024 ~ 65535`）  
> 协议架构：**轨道 A（通用软件技能接入协议 `generic-skill-v1`）** + **轨道 B（超低延迟直连 REST）**  
> 运行平台支持：Windows / macOS / Linux / Android / iOS（Web 端受浏览器沙箱限制暂不支持启动本地监听）

---

## 一、安全模型与接入鉴权

### 1.1 局域网私网 IP 白名单防火墙（强制启用）
服务底层仅接受来自本机回环或局域网/虚拟内网网段的 TCP 连接请求，任何来自公网路由地址的请求均直接返回 `403 Forbidden`。

允许的来源网段清单：
- **IPv4 Loopback**：`127.0.0.0/8`（含 `127.0.0.1`）
- **IPv6 Loopback**：`::1`
- **RFC 1918 私网段**：
  - `10.0.0.0/8`
  - `172.16.0.0/12`（`172.16.0.0 ~ 172.31.255.255`）
  - `192.168.0.0/16`
- **CGNAT / 内网穿透组网段**：`100.64.0.0/10`（`100.64.0.0 ~ 100.127.255.255`，兼容 Tailscale / ZeroTier 等）
- **IPv6 唯一本地地址 (ULA)**：`fc00::/7`（`fc00::` / `fd00::`）
- **IPv6 链路本地地址 (Link-Local)**：`fe80::/10`
- **IPv4-mapped IPv6**：自动剥离 `::ffff:` 前缀并按上述 IPv4 白名单规则判定

非白名单来源响应示例（`403 Forbidden`）：
```json
{
  "ok": false,
  "error": "forbidden_ip",
  "message": "仅允许本机 Loopback 与局域网私网段设备访问"
}
```

### 1.2 可选访问令牌（Token）鉴权
可在设置卡片开启 **启用访问令牌 (Token) 鉴权**（默认格式 `mlw_<20位安全随机字符>`）。

- **免密白名单接口**：`GET /api/v1/health` 与预检请求 `OPTIONS *` **始终免密放行**，便于语音技能平台与中控网关零配置自动发现应用元数据与 `auth_required` 状态。
- **其余接口传递 Token 的 3 种兼容方式**：
  1. HTTP Header：`Authorization: Bearer <token>`
  2. HTTP Header：`X-Api-Token: <token>`（亦兼容 `X-Auth-Token` / `X-Token`）
  3. URL Query 参数：`?token=<token>`

Token 校验失败返回 `401 Unauthorized`：
```json
{
  "ok": false,
  "error": "unauthorized",
  "message": "缺少或无效的访问令牌，请在 Authorization: Bearer 或 X-Api-Token 中提供有效 Token"
}
```

### 1.3 跨域支持 (CORS)
所有响应默认附带 CORS 头：`Access-Control-Allow-Origin: *`、`Access-Control-Allow-Methods: GET, POST, OPTIONS`、`Access-Control-Allow-Headers: Content-Type, Authorization, X-Api-Token, X-Auth-Token, X-Token`。

---

## 二、轨道 A：通用软件技能接入协议 v1.0 (`generic-skill-v1`)

轨道 A 面向大模型 Agent、语音中枢与智能家居技能发现框架，只需探测 `/api/v1/health` 与拉取 `/api/v1/tools` 即可自动完成工具注册与调用，返回值自带自然语言播报字段 `speech` 与 `direct_speak`。

### 2.1 `GET /api/v1/health`（始终免密放行）
用于服务探活、应用标识识别以及技能协议自描述。

**响应示例 (`200 OK`)**：
```json
{
  "status": "ok",
  "protocol": "generic-skill-v1",
  "app_id": "mellow_music",
  "app_name": "润音音乐播放器",
  "app_aliases": ["润音", "音乐", "播放器"],
  "app_description": "跨平台高保真音乐播放器，支持点歌播放、场景电台与个人歌单点播、播放进度与音量控制、实时歌词查询、均衡器音效调校与语音音量闪避（Ducking）。",
  "version": "1.1.10",
  "platform": "macos",
  "auth_required": false,
  "tools_endpoint": "/api/v1/tools",
  "call_endpoint": "/api/v1/tools/call"
}
```

### 2.2 `GET /api/v1/tools`
返回 4 个高内聚聚合工具的 JSON Schema 定义，并实时将**用户当前歌单名称**与**内置 13 种场景歌单枚举**动态注入工具描述与参数说明中。

| 工具名 | 职责描述 | 核心参数 |
| --- | --- | --- |
| `music_play` | 点播单曲、个人歌单、场景氛围歌单、每日推荐、红心收藏、本地曲库、排行榜或电台 | `type`, `query`, `index`, `append`, `shuffle` |
| `music_control` | 控制播停、切歌、快进快退、音量、循环模式、收藏、播完当前停、均衡器音效、悬浮歌词 | `action`, `value`, `enabled`, `locked`, `cancel` |
| `music_query` | 查询实时状态、当前/下一句歌词、队列、歌单、红心收藏、本地曲库、场景、搜歌与解析 | `target`, `query`, `limit` |
| `music_playlist_manage` | 新建/删除/重命名歌单、增删歌单曲目、红心收藏/取消收藏、导出收藏歌单 | `action`, `playlist`, `new_name`, `track_query` |

**响应结构摘要 (`200 OK`)**：
```json
{
  "protocol": "generic-skill-v1",
  "app_id": "mellow_music",
  "app_name": "润音音乐播放器",
  "available_playlists": ["夜跑精选", "深夜歌单"],
  "preset_scenarios": ["深度专注", "深夜疗愈", "咖啡馆慢时光", "..."],
  "tools": [
    {
      "name": "music_play",
      "description": "...",
      "parameters": { "type": "object", "properties": { ... }, "required": ["type"] }
    }
  ]
}
```

### 2.3 `POST /api/v1/tools/call`
执行具体聚合工具。

**请求体示例**：
```json
{
  "name": "music_control",
  "arguments": {
    "action": "sleep_stop_after_current"
  }
}
```
> 亦兼容 `{"tool": "...", "arguments": "{...JSON字符串...}"}` 格式。

**响应格式 (`200 OK`)**：
```json
{
  "ok": true,
  "direct_speak": true,
  "speech": "好的，播完当前这首后将自动停止播放",
  "data": {
    "action": "sleep_stop_after_current",
    "pause_after_current": true,
    "sleep_timer_seconds": 59940
  }
}
```

---

## 三、轨道 B：超低延迟直连 REST 接口

轨道 B 免除 LLM 工具封装开销，适用于客户端快捷键脚本、Stream Deck、Home Assistant 自动化或本地低延迟唤醒链路。

### 3.1 `GET /api/v1/status`
获取播放器完整实时状态、均衡器状态、悬浮歌词状态与**实时当前行/下一行歌词**。

**响应示例 (`200 OK`)**：
```json
{
  "ok": true,
  "is_playing": true,
  "is_loading": false,
  "volume": 0.8,
  "volume_percent": 80,
  "is_muted": false,
  "is_ducking": false,
  "duck_original_volume": null,
  "duck_expires_at": null,
  "playback_mode": "sequence",
  "playback_mode_label": "列表循环",
  "position_ms": 45200,
  "duration_ms": 268000,
  "progress": 0.1687,
  "actual_quality": "SQ · FLAC",
  "sleep_timer_seconds": 0,
  "pause_after_current": false,
  "queue_count": 12,
  "current_index": 0,
  "current_track": {
    "id": "netease_160488",
    "title": "云水禅心",
    "artist": "巫娜",
    "album": "天禅 · 琴筝和鸣",
    "cover_url": "https://...",
    "duration_ms": 268000,
    "formatted_duration": "04:28",
    "source": "preset-flac",
    "source_display": "原生高保真",
    "is_local": false,
    "is_favorite": true,
    "is_preview": false,
    "is_current": true
  },
  "lyric_line": "空山鸟语兮，人与白云栖",
  "next_lyric_line": "潺潺清泉濯我心，潭深鱼儿戏",
  "lyric_translation": null,
  "lyric_index": 3,
  "has_lyrics": true,
  "equalizer": {
    "enabled": true,
    "preset": "flat",
    "preset_label": "原声直通 (Flat)",
    "bass_boost": 0.0,
    "spatializer": 0.0
  },
  "floating_lyric": {
    "enabled": false,
    "locked": false,
    "always_on_top": false,
    "font_size_level": "normal"
  }
}
```

### 3.2 `POST /api/v1/play_query`
按关键词、歌名或歌手搜歌并立即播放（或追加至队列）。

**请求参数**：
| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `query` | `string` | 是（或传 `title`/`artist`） | 搜索关键词，如 `"周杰伦 夜的第七章"` |
| `title` / `artist` | `string` | 否 | 拆分传入歌名与歌手名 |
| `local_only` | `boolean` | 否 | 设为 `true` 时仅搜索本地已扫描曲库 |
| `append` | `boolean` | 否 | 设为 `true` 时追加到当前队列尾部 |
| `index` | `integer` | 否 | 从匹配列表的第几首开始播放（默认 `0`） |

**示例**：
```json
{
  "query": "海阔天空 Beyond",
  "append": false
}
```

### 3.3 `POST /api/v1/play_collection`
播放指定集合（歌单、场景氛围、每日推荐、红心收藏、本地曲库、排行榜或电台）。

**请求参数**：
| 字段 | 类型 | 必填 | 说明 |
| --- | --- | --- | --- |
| `type` | `string` | 否 | `auto`(默认自动识别) / `playlist` / `scenario` / `daily` / `favorites` / `local` / `toplist` / `radio` |
| `name` / `query` | `string` | 否 | 歌单名称、场景关键词（如 `"深度专注"`、`"深夜疗愈"`）或榜单名称（如 `"飙升榜"`） |
| `index` | `integer` | 否 | 起始索引（默认 `0`） |
| `shuffle` | `boolean` | 否 | 播放后是否自动切换随机漫游模式 |

### 3.4 `POST /api/v1/control`（17 种标准控歌与音效词条）
直接执行播控、音效均衡器与桌面悬浮歌词指令。

**请求参数**：
```json
{
  "action": "<见下表 17 种标准词条>",
  "value": "..."
}
```

**17 种标准动作词条完整清单**：
| 序号 | `action` 词条 | 兼容别名 | 参数说明 | 效果 |
| --- | --- | --- | --- | --- |
| 1 | `play` | `resume`, `start` | 无 | 开始或恢复播放 |
| 2 | `pause` | `stop` | 无 | 暂停播放 |
| 3 | `toggle` | `toggle_play`, `play_pause` | 无 | 播放 / 暂停切换 |
| 4 | `next` | `next_track`, `skip` | 无 | 切换下一首 |
| 5 | `prev` | `previous`, `prev_track` | `force?: bool` | 切换上一首（`force: true` 时强制切回上一首而非从头重播） |
| 6 | `seek` | — | `position_ms` / `position_sec` / `value` (秒或 `"01:30"`) | 绝对进度跳转 |
| 7 | `seek_relative` | — | `delta_sec` / `delta_ms` / `value`（默认 `+15` 秒） | 相对快进（正数）或快退（负数） |
| 8 | `volume_set` | — | `volume` (`0.0~1.0`) / `percent` (`0~100`) / `value` | 设置绝对音量 |
| 9 | `volume_up` | — | `step` / `value`（默认 `0.10`，大于 1 按百分比） | 提高音量 |
| 10 | `volume_down` | — | `step` / `value`（默认 `0.10`） | 降低音量 |
| 11 | `mute_toggle` | `mute`, `unmute` | `mute?: bool` | 静音 / 恢复音量 |
| 12 | `playback_mode` | `mode`, `cycle_mode`, `mode_cycle` | `mode` / `value`: `sequence` \| `singleLoop` \| `shuffle`（缺省则循环切换） | 切换播放模式 |
| 13 | `favorite_toggle` | `favorite`, `like` | `track_id?: string`, `favorite?: bool` | 红心收藏 / 取消收藏 |
| 14 | `sleep_stop_after_current` | `stop_after_current`, `pause_after_current`, `sleep_timer`, `cancel_sleep_timer` | `cancel?: bool`, `minutes?: int` | 默认设置**播完当前这首自动停**；可取消或按分钟定时 |
| 15 | `equalizer_toggle` | `eq_toggle` | `enabled?: bool` | 开启 / 关闭 10 频段硬件均衡器 |
| 16 | `equalizer_preset` | `eq_preset` | `preset` / `value` (`flat` \| `bassBoost` \| `clearVocal` \| `warmJazz` \| `spatial3d` \| `electronic` \| `rock` \| `classical`), `bass_boost?`, `spatializer?` | 切换均衡器音效预设并同步声场强度 |
| 17 | `floating_lyric` | `lyric_toggle`, `desktop_lyric` | `enabled?: bool`, `locked?: bool`, `font_size?: "normal"\|"large"\|"xlarge"` | 控制桌面悬浮歌词显隐、穿透锁定与字号 |

### 3.5 `POST /api/v1/duck`（语音闪避自动压低音量 + 防卡死自动恢复）
专用于语音唤醒聆听或 TTS 播报期间临时降低音乐音量，并在播报结束或超时后自动无损恢复原始音量。

- **重复调用保护**：若已处于 Duck 状态时再次收到 `duck`，**不会**覆盖初次记录的原始音量 `original_volume`，仅刷新降音目标与重置超时恢复定时器。
- **防卡死超时兜底**：默认 `timeout_ms = 10000`（支持范围 `50 ~ 120000` 毫秒）。即便语音客户端崩溃未发送 `restore`，定时器到期也会自动恢复原音量；停止 API 服务同样会自动触发恢复。

**压低音量请求**：
```json
{
  "action": "duck",
  "target_volume": 0.15,
  "timeout_ms": 8000
}
```
> 亦支持 `"percent": 15` 或 `"factor": 0.25`（压低至原音量的 25%）。

**恢复原音量请求**：
```json
{
  "action": "restore"
}
```

### 3.6 `GET /api/v1/playlists`
返回「我喜欢的音乐」统计、本地音乐统计、所有个人歌单（传 `?include_tracks=true` 可展开曲目明细）以及内置 13 大场景歌单枚举。

### 3.7 `GET /api/v1/queue`
返回当前播放队列。支持 Query 参数 `offset`（默认 `0`）与 `limit`（默认 `100`，上限 `500`）。

### 3.8 `GET /api/v1/search`
全网与本地混合检索接口。Query 参数：
- `q`（必填）：搜索关键词
- `type`：`track`（默认，融合本地与全网）\| `local` \| `playlist` \| `artist`
- `limit`（默认 `20`）、`page`（默认 `1`）

### 3.9 `POST /api/v1/resolve`
解析指定曲目或当前正在播放曲目的高保真播放直链与请求头（支持可选 `include_lyrics: true` 附带实时 LRC 歌词）。

**请求体示例**：
```json
{
  "title": "云水禅心",
  "artist": "巫娜",
  "quality": "flac",
  "include_lyrics": true
}
```
> 若请求体为空 `{}`，默认解析播放器当前正在播放的曲目。

---

## 四、快速调试示例 (`curl`)

```bash
# 1. 免密健康探测与协议发现
curl http://127.0.0.1:23333/api/v1/health

# 2. 获取动态工具清单（含当前歌单列表与场景枚举）
curl -H "Authorization: Bearer mlw_your_token" \
     http://127.0.0.1:23333/api/v1/tools

# 3. 轨道 A 调用：播完当前这首停
curl -X POST http://127.0.0.1:23333/api/v1/tools/call \
     -H "Content-Type: application/json" \
     -d '{"name":"music_control","arguments":{"action":"sleep_stop_after_current"}}'

# 4. 轨道 B 语音闪避：压低至 15% 并在 5 秒后自动恢复
curl -X POST http://127.0.0.1:23333/api/v1/duck \
     -H "Content-Type: application/json" \
     -d '{"action":"duck","target_volume":0.15,"timeout_ms":5000}'

# 5. 轨道 B 查询实时状态与当前/下一句歌词
curl http://127.0.0.1:23333/api/v1/status
```
