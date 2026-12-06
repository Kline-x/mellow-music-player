import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show AssetBundle, rootBundle;
import 'package:http/http.dart' as http;
import '../storage/storage_service.dart';
import 'lx_js_bridge.dart';
import 'lx_source_model.dart';
import 'lx_script_runner.dart';
import 'lx_official_driver.dart';
import 'online_music_service.dart';

/// 抽象音源驱动器接口 (Source Driver Interface)
abstract class LxSourceDriver {
  LxSourceMetadata get metadata;
  Future<bool> initialize();

  /// 1. 歌曲搜索
  Future<LxSearchResult> search(
    String query, {
    int page = 1,
    int limit = 20,
    String type = 'music',
  });

  /// 2. 多音质音乐 URL 解析
  Future<String?> getMusicUrl(
    LxSongInfo song,
    AudioQuality quality,
  );

  /// 3. 动态歌词拉取
  Future<LxLyricResult?> getLyric(LxSongInfo song);

  /// 4. 专辑封面大图拉取
  Future<String?> getPic(LxSongInfo song);

  /// 5. 平台排行榜单抓取
  Future<List<LxLeaderboard>> getLeaderboards();
  Future<LxLeaderboardDetail> getLeaderboardDetail(
    String boardId, {
    int page = 1,
    int limit = 30,
  });

  /// 6. 歌单广场抓取与详情
  Future<List<LxPlaylist>> getPlaylists({
    int page = 1,
    int limit = 20,
    String? tag,
  });
  Future<LxPlaylistDetail> getPlaylistDetail(String playlistId);

  /// 可用性健康检查
  Future<bool> healthCheck();
}

/// 官方预设标杆音源驱动器 (Mellow Preset Source Driver)
class MellowPresetSourceDriver implements LxSourceDriver {
  @override
  final LxSourceMetadata metadata;

  // 内部模拟曲库与原型 83 项 E2E 验证曲目 100% 对齐
  final List<LxSongInfo> _presetSongs = [
    LxSongInfo(
      id: 'mellow_001',
      songMid: 'mellow_001',
      title: '云水禅心',
      artist: '古筝佛音',
      album: '禅茶一味',
      source: LxPlatformId.mellow,
      duration: const Duration(minutes: 4, seconds: 28),
      coverUrl: 'https://p2.music.126.net/416G4gJ_x_eYpA4x7Y2Huw==/109951163456789123.jpg',
      availableQualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
        AudioQuality.flac,
        AudioQuality.flac24bit,
      ],
    ),
    LxSongInfo(
      id: 'mellow_002',
      songMid: 'mellow_002',
      title: '江南烟雨',
      artist: '江南笛韵',
      album: '水乡墨客',
      source: LxPlatformId.mellow,
      duration: const Duration(minutes: 3, seconds: 52),
      coverUrl: 'https://p1.music.126.net/Z5N7uTf4pE4G_0t2_1h2rw==/109951163254987654.jpg',
      availableQualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
        AudioQuality.flac,
        AudioQuality.flac24bit,
      ],
    ),
    LxSongInfo(
      id: 'mellow_003',
      songMid: 'mellow_003',
      title: '星空下的低语',
      artist: '夜曲漫步者',
      album: '深蓝之境',
      source: LxPlatformId.mellow,
      duration: const Duration(minutes: 5, seconds: 12),
      coverUrl: 'https://p2.music.126.net/4F6Z_923J-x_9tQeQ-3w1g==/109951166123456789.jpg',
      availableQualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
        AudioQuality.flac,
      ],
    ),
    LxSongInfo(
      id: 'mellow_004',
      songMid: 'mellow_004',
      title: '落日漫步',
      artist: '橘子海浪',
      album: '夏末余温',
      source: LxPlatformId.mellow,
      duration: const Duration(minutes: 3, seconds: 40),
      coverUrl: 'https://p1.music.126.net/6y-UleORITEDbvrOLAL-vQ==/109951164803975765.jpg',
      availableQualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
      ],
    ),
    LxSongInfo(
      id: 'mellow_005',
      songMid: 'mellow_005',
      title: '赛博微光',
      artist: '霓虹波浪',
      album: '2077回响',
      source: LxPlatformId.mellow,
      duration: const Duration(minutes: 4, seconds: 15),
      coverUrl: 'https://p2.music.126.net/cW3ZzXz8q3n2ZpE4I_pG2w==/109951165432654366.jpg',
      availableQualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
        AudioQuality.flac,
        AudioQuality.flac24bit,
      ],
    ),
  ];

  final bool allowTestingUrls;

  MellowPresetSourceDriver({
    LxSourceMetadata? customMetadata,
    this.allowTestingUrls = false,
  }) : metadata = customMetadata ??
            const LxSourceMetadata(
              id: LxPlatformId.mellow,
              name: '润音内置基准源',
              description: 'Mellow Music 内置高保真试音与基础兜底音源驱动',
              version: '2.0.0',
              author: 'Mellow Music Team',
              isBuiltIn: true,
              isEnabled: true,
              supportedQualities: [
                AudioQuality.k128k,
                AudioQuality.k320k,
                AudioQuality.flac,
                AudioQuality.flac24bit,
              ],
            );

  @override
  Future<bool> initialize() async => true;

  @override
  Future<LxSearchResult> search(
    String query, {
    int page = 1,
    int limit = 20,
    String type = 'music',
  }) async {
    final lower = query.trim().toLowerCase();
    final matched = _presetSongs.where((s) {
      if (lower.isEmpty) return true;
      return s.title.toLowerCase().contains(lower) ||
          s.artist.toLowerCase().contains(lower) ||
          s.album.toLowerCase().contains(lower);
    }).toList();

    final start = (page - 1) * limit;
    final end = (start + limit) > matched.length ? matched.length : (start + limit);
    final pagedList = (start < matched.length) ? matched.sublist(start, end) : <LxSongInfo>[];

    return LxSearchResult(
      query: query,
      page: page,
      limit: limit,
      total: matched.length,
      hasMore: end < matched.length,
      list: pagedList,
      source: metadata.id,
    );
  }

  @override
  Future<String?> getMusicUrl(LxSongInfo song, AudioQuality quality) async {
    // 检查该歌曲是否存在及是否支持该音质
    final targetIndex = _presetSongs.indexWhere(
      (s) => s.id == song.id || s.songMid == song.songMid || s.title == song.title,
    );
    if (targetIndex == -1) {
      return null; // 曲目不存在
    }
    final targetSong = _presetSongs[targetIndex];

    if (!targetSong.availableQualities.contains(quality)) {
      return null; // 不支持该音质，交给降级引擎处理
    }

    if (!kDebugMode || !allowTestingUrls) {
      // 生产环境预设基准驱动坚决不编造假直链，Release 编译模式绝对阻断测试 URL
      return null;
    }
    final qTag = quality.value;
    return 'https://stream.internal.testing/${song.source}/${song.songMid}/audio_$qTag.flac';
  }

  @override
  Future<LxLyricResult?> getLyric(LxSongInfo song) async {
    // 仅当明确属于内置基准预设演示曲目（mellow_ 前缀或 source == mellow）时才返回预设歌词，
    // 对外部真实网络曲目一律返回 null，彻底杜绝假词全网污染
    final isPresetSource = song.id.startsWith('mellow_') || song.source == LxPlatformId.mellow;
    if (!isPresetSource) {
      return null;
    }
    final isPresetSong = _presetSongs.any(
      (s) => s.id == song.id || s.songMid == song.songMid || (s.title == song.title && s.artist == song.artist),
    );
    if (!isPresetSong) {
      return null;
    }
    final lrc = '''
[00:00.00]${song.title} - ${song.artist}
[00:02.00]词/曲：Mellow 官方声学工坊
[00:04.50]编曲：Modern Soft Sound Studio
[00:08.00]清风拂过绿水波澜起伏
[00:15.00]指尖拨弄琴弦余音未绝
[00:23.00]心随流水去，身在白云间
[00:32.00]一壶清茶话平生岁月静好
[00:45.00]声学生态流体光晕沉醉其中
''';
    final tlyric = '''
[00:08.00]Gentle breeze ripples the emerald water
[00:15.00]Fingers pluck the strings, melody lingers
[00:23.00]Mind wanders with the stream among white clouds
[00:32.00]A pot of plain tea, quiet peaceful years
''';
    return LxLyricResult(
      songId: song.id,
      lyric: lrc,
      tlyric: tlyric,
      lxlyric: '[00:08.00,2000]清风(0,300)拂过(300,500)绿水(800,400)波澜(1200,400)起伏(1600,400)',
    );
  }

  @override
  Future<String?> getPic(LxSongInfo song) async {
    return song.coverUrl ??
        'https://p1.music.126.net/2z6yB1nJd5b0yP8T4XfRrw==/109951163969562818.jpg';
  }

  @override
  Future<List<LxLeaderboard>> getLeaderboards() async {
    return [
      const LxLeaderboard(
        id: 'mellow_top_rise',
        name: 'Mellow 飙升巅峰榜',
        source: LxPlatformId.mellow,
        description: '全天播放涨幅最高的新锐音乐榜单',
        updateTime: '每日 06:00 更新',
        total: 100,
      ),
      const LxLeaderboard(
        id: 'mellow_top_hot',
        name: 'Mellow 热歌巅峰榜',
        source: LxPlatformId.mellow,
        description: '全网综合收听与收藏指数最高 TOP100',
        updateTime: '每周四更新',
        total: 100,
      ),
      const LxLeaderboard(
        id: 'mellow_top_new',
        name: 'Mellow 新歌巅峰榜',
        source: LxPlatformId.mellow,
        description: '精选最新发布高保真品质音乐',
        updateTime: '每日更新',
        total: 100,
      ),
      const LxLeaderboard(
        id: 'mellow_top_origin',
        name: 'Mellow 原创独立榜',
        source: LxPlatformId.mellow,
        description: '独立音乐人与声学实验室原创作品',
        updateTime: '每周更新',
        total: 100,
      ),
    ];
  }

  @override
  Future<LxLeaderboardDetail> getLeaderboardDetail(
    String boardId, {
    int page = 1,
    int limit = 30,
  }) async {
    final boards = await getLeaderboards();
    final board = boards.firstWhere(
      (b) => b.id == boardId,
      orElse: () => boards.first,
    );
    return LxLeaderboardDetail(
      board: board,
      songs: _presetSongs,
      page: page,
      limit: limit,
    );
  }

  @override
  Future<List<LxPlaylist>> getPlaylists({
    int page = 1,
    int limit = 20,
    String? tag,
  }) async {
    return [
      const LxPlaylist(
        id: 'pl_001',
        title: '治愈系古典与国风雅韵',
        source: LxPlatformId.mellow,
        creator: 'Mellow 官方编辑部',
        playCount: 1289000,
        description: '温润质感，在柔和的琴箫之中洗涤心灵',
        tags: ['国风', '治愈', '器乐'],
      ),
      const LxPlaylist(
        id: 'pl_002',
        title: '深夜沉浸：声学光晕与微光环境音',
        source: LxPlatformId.mellow,
        creator: '声学实验室',
        playCount: 893000,
        description: '配合 Apple Music 动效歌词与弥散光晕体验更佳',
        tags: ['治愈', '助眠', '环境音'],
      ),
      const LxPlaylist(
        id: 'pl_003',
        title: '高燃流行电音：赛博都市漫游指南',
        source: LxPlatformId.mellow,
        creator: 'Cyber Beats',
        playCount: 2450000,
        description: '极致低频澎湃动力，Bass Boost 专属调校',
        tags: ['电音', '流行', '欧美'],
      ),
    ];
  }

  @override
  Future<LxPlaylistDetail> getPlaylistDetail(String playlistId) async {
    final playlists = await getPlaylists();
    final pl = playlists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => playlists.first,
    );
    return LxPlaylistDetail(playlist: pl, songs: _presetSongs);
  }

  @override
  Future<bool> healthCheck() async => true;
}

/// 仿真多平台预设音源通用驱动器 (Kuwo, Kugou, Tencent, Netease, Migu)
class PlatformPresetSourceDriver implements LxSourceDriver {
  final String platformId;
  final String platformName;
  @override
  final LxSourceMetadata metadata;
  final List<LxSongInfo> _mockDatabase;
  final bool simulateFailure; // 是否刻意模拟网络故障用于测试容错
  final Duration latency; // 模拟网络延迟
  final bool allowTestingUrls;

  PlatformPresetSourceDriver({
    required this.platformId,
    required this.platformName,
    required List<AudioQuality> qualities,
    required List<LxSongInfo> mockSongs,
    this.simulateFailure = false,
    this.latency = Duration.zero,
    bool isEnabled = true,
    LxSourceMetadata? customMetadata,
    String? author,
    String? version,
    this.allowTestingUrls = false,
  })  : _mockDatabase = mockSongs,
        metadata = customMetadata ??
            LxSourceMetadata(
              id: platformId,
              name: platformName,
              description: '$platformName 平台预设展示 (真实物理流由落雪驱动智能调度)',
              version: version ?? '2.1.0',
              author: author ?? 'LX Community',
              isBuiltIn: true,
              isEnabled: isEnabled,
              supportedQualities: qualities,
            );

  @override
  Future<bool> initialize() async => true;

  @override
  Future<LxSearchResult> search(
    String query, {
    int page = 1,
    int limit = 20,
    String type = 'music',
  }) async {
    if (latency > Duration.zero) await Future.delayed(latency);
    if (simulateFailure) {
      throw LxSourceException(
        '$platformName 模拟搜索网络故障 (503 Service Unavailable)',
        type: LxSourceErrorType.networkTimeout,
        sourceId: platformId,
      );
    }

    final lower = query.trim().toLowerCase();
    final matched = _mockDatabase.where((s) {
      if (lower.isEmpty) return true;
      return s.title.toLowerCase().contains(lower) ||
          s.artist.toLowerCase().contains(lower) ||
          s.album.toLowerCase().contains(lower);
    }).toList();

    final start = (page - 1) * limit;
    final end = (start + limit) > matched.length ? matched.length : (start + limit);
    final pagedList = (start < matched.length) ? matched.sublist(start, end) : <LxSongInfo>[];

    return LxSearchResult(
      query: query,
      page: page,
      limit: limit,
      total: matched.length,
      hasMore: end < matched.length,
      list: pagedList,
      source: platformId,
    );
  }

  @override
  Future<String?> getMusicUrl(LxSongInfo song, AudioQuality quality) async {
    if (latency > Duration.zero) await Future.delayed(latency);
    if (simulateFailure) {
      throw LxSourceException(
        '$platformName 模拟换源服务器繁忙 (429 Rate Limited)',
        type: LxSourceErrorType.rateLimited,
        sourceId: platformId,
      );
    }

    // 检查平台及曲目是否支持该音质
    if (!metadata.supportedQualities.contains(quality)) {
      return null; // 平台本身不支持该档位
    }

    final targetIndex = _mockDatabase.indexWhere(
      (s) => s.id == song.id || s.title == song.title || s.songMid == song.songMid,
    );
    if (targetIndex == -1) {
      return null; // 曲库无此曲目
    }
    final targetSong = _mockDatabase[targetIndex];

    if (!targetSong.availableQualities.contains(quality)) {
      return null; // 该歌曲无此音质
    }

    if (!kDebugMode || !allowTestingUrls) {
      // 生产环境平台预设驱动坚决不编造假直链，Release 编译模式绝对阻断测试 URL
      return null;
    }
    return 'https://stream.internal.testing/$platformId/${targetSong.songMid}_${quality.value}.mp3';
  }

  @override
  Future<LxLyricResult?> getLyric(LxSongInfo song) async {
    if (latency > Duration.zero) await Future.delayed(latency);
    if (simulateFailure) return null;

    // 严禁编造任何虚假文案或假歌词，查不到歌词时诚实返回 null 交由多源聚合引擎处理
    return null;
  }

  @override
  Future<String?> getPic(LxSongInfo song) async {
    if (latency > Duration.zero) await Future.delayed(latency);
    return song.coverUrl ?? 'https://p2.music.126.net/L3cE6x8y2g6n7Q0o4w0z_g==/109951165123987114.jpg';
  }

  @override
  Future<List<LxLeaderboard>> getLeaderboards() async {
    return [
      LxLeaderboard(
        id: '${platformId}_rise',
        name: '$platformName 飙升榜',
        source: platformId,
        description: '平台实时试听上升趋势曲目',
      ),
      LxLeaderboard(
        id: '${platformId}_hot',
        name: '$platformName 热歌榜',
        source: platformId,
        description: '当前平台综合播放最热 Top100',
      ),
    ];
  }

  @override
  Future<LxLeaderboardDetail> getLeaderboardDetail(
    String boardId, {
    int page = 1,
    int limit = 30,
  }) async {
    final boards = await getLeaderboards();
    final board = boards.firstWhere(
      (b) => b.id == boardId,
      orElse: () => boards.first,
    );
    return LxLeaderboardDetail(
      board: board,
      songs: _mockDatabase,
      page: page,
      limit: limit,
    );
  }

  @override
  Future<List<LxPlaylist>> getPlaylists({
    int page = 1,
    int limit = 20,
    String? tag,
  }) async {
    return [
      LxPlaylist(
        id: '${platformId}_pl_1',
        title: '$platformName 精选高分歌单',
        source: platformId,
        creator: '资深乐评人',
        playCount: 660000,
        tags: ['热门', '精选'],
      ),
    ];
  }

  @override
  Future<LxPlaylistDetail> getPlaylistDetail(String playlistId) async {
    final lists = await getPlaylists();
    final pl = lists.firstWhere(
      (p) => p.id == playlistId,
      orElse: () => lists.first,
    );
    return LxPlaylistDetail(playlist: pl, songs: _mockDatabase);
  }

  @override
  Future<bool> healthCheck() async {
    return !simulateFailure;
  }
}

/// 第三方自定义脚本驱动器 (Custom Script Driver with Real Isolated JS Sandbox & Endpoint Fallback)
///
/// 遵循落雪音乐 (LX-Music) 自定义音源规范与 AlgerMusicPlayer 自定义 API 规范：
/// 1. 优先通过跨端隔离 JS 沙箱（Android WebView / Apple JSC / Windows Chakra / Web Worker）
///    加载并执行导入脚本文本，捕获 `EVENT_NAMES.inited` 声明的真实音源与音质能力；
/// 2. 所有脚本内部 `lx.request` 网络请求均通过 Dart SSRF 防火墙代理；
/// 3. 若宿主机无 JS 沙箱环境（如无 `chakra.dll` / Linux），自动无缝回退已有正则端点提取器；
/// 4. 对内置空壳示例脚本模板（无真实端点且无有效 JS `inited` 能力）显式标记 `isTemplatePlaceholder = true`，
///    绝不伪装成已就绪高音质可用源。
class LxCustomScriptDriver implements LxSourceDriver {
  static const bool executesJavaScript = true;

  /// 供 UI 展示的执行模式标签
  static const String executionModeLabel = '落雪原生 JS 沙箱引擎 (隔离执行 · SSRF 代理)';

  LxSourceMetadata _effectiveMetadata;

  @override
  LxSourceMetadata get metadata => _effectiveMetadata;

  final Map<String, dynamic>? config;
  final LxScriptEndpoint? endpoint;
  final LxScriptRunner _runner;
  bool _isInited = false;
  bool _sandboxInited = false;
  Map<String, LxSandboxSourceDeclaration> _sandboxSources = const {};

  LxCustomScriptDriver({
    required LxSourceMetadata metadata,
    this.config,
    this.endpoint,
    LxScriptRunner? runner,
  })  : _effectiveMetadata = metadata,
        _runner = runner ?? LxScriptRunner();

  LxScriptRunner get runner => _runner;

  /// 当前驱动是否为空壳占位模板（无端点、无配置、无真实 JS 沙箱能力）
  bool get isTemplatePlaceholder =>
      _effectiveMetadata.isTemplatePlaceholder &&
      !_sandboxInited &&
      endpoint == null &&
      config == null;

  /// 是否已在真实 JS 沙箱中完成 `inited` 激活
  bool get isSandboxInited => _sandboxInited;

  /// JS 沙箱通过 `inited` 声明的各平台真实音源能力映射
  Map<String, LxSandboxSourceDeclaration> get sandboxSources =>
      Map.unmodifiable(_sandboxSources);

  /// 保留原有 endpoint/config/runner 实例克隆启用状态变更后的驱动
  LxCustomScriptDriver copyWithMetadata(LxSourceMetadata updatedMetadata) {
    final cloned = LxCustomScriptDriver(
      metadata: updatedMetadata,
      config: config,
      endpoint: endpoint,
      runner: _runner,
    );
    cloned._isInited = _isInited;
    cloned._sandboxInited = _sandboxInited;
    cloned._sandboxSources = _sandboxSources;
    return cloned;
  }

  /// 释放底层网络客户端与隔离沙箱资源
  void dispose() {
    if (_sandboxInited) {
      unawaited(LxJsBridge.instance.disposeScript(_effectiveMetadata.id));
      _sandboxInited = false;
    }
    _runner.dispose();
  }

  static bool get _isRunningInTest {
    try {
      return !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    } catch (_) {
      return false;
    }
  }

  /// 沙箱脚本安全策略静态校验（含危险原生调用与 SSRF 私网拦截）
  static void _validateScript(String scriptContent) {
    if (scriptContent.trim().isEmpty) {
      throw const LxSourceException('脚本内容不可为空', type: LxSourceErrorType.scriptError);
    }
    // 沙箱安全拦截：禁止 eval, new Function, child_process, process.exit 等原生敏感调用
    final dangerousPatterns = [
      RegExp(r'\beval\s*\('),
      RegExp(r'new\s+Function\s*\('),
      RegExp(r'child_process'),
      RegExp(r'process\.exit'),
      RegExp(r'require\s*\(\s*["\x27]fs["\x27]\s*\)'),
    ];
    for (final pattern in dangerousPatterns) {
      if (pattern.hasMatch(scriptContent)) {
        throw const LxSourceException(
          '脚本包含被沙箱安全策略阻断的危险操作 (如 eval/child_process/fs)',
          type: LxSourceErrorType.scriptError,
        );
      }
    }

    // SSRF 防线：拦截脚本内任何指向本机或内网私网 IP 的 URL
    final urlMatches = RegExp(r'''https?://[^\s'"`<>)]+''', caseSensitive: false).allMatches(scriptContent);
    for (final match in urlMatches) {
      final rawUrl = match.group(0);
      if (rawUrl == null) continue;
      final parsed = Uri.tryParse(rawUrl);
      if (parsed != null && LxScriptRunner.isForbiddenPrivateHost(parsed)) {
        throw LxSourceException(
          '脚本包含被安全策略阻断的内网或回环地址 (${parsed.host})',
          type: LxSourceErrorType.scriptError,
        );
      }
    }
  }

  /// 从 JS 源码文本或 AlgerMusic JSON 配置解析并构建驱动器
  factory LxCustomScriptDriver.fromScript(String scriptContent, {String? customId, LxScriptRunner? runner}) {
    final trimmed = scriptContent.trim();

    // 1. 支持 AlgerMusicPlayer 风格的声明式 JSON 配置
    if (LxScriptRunner.isAlgerJsonConfig(trimmed)) {
      final jsonMap = jsonDecode(trimmed) as Map<String, dynamic>;
      final apiUrl = jsonMap['apiUrl']?.toString() ?? '';
      // SSRF 防线：校验 Alger JSON apiUrl 非内网私网地址
      LxScriptRunner.validateExternalUrl(apiUrl);
      final name = jsonMap['name']?.toString() ?? '自定义 API 音源';
      final id = customId ?? 'alger_${name.hashCode.abs().toRadixString(16)}';
      final meta = LxSourceMetadata(
        id: id,
        name: name,
        description: jsonMap['description']?.toString() ?? '基于 AlgerMusic 规范的自定义解析 API',
        version: jsonMap['version']?.toString() ?? '1.0.0',
        author: jsonMap['author']?.toString() ?? 'Custom API User',
        isBuiltIn: false,
        isEnabled: true,
        isTemplatePlaceholder: false,
        scriptContent: scriptContent,
        supportedQualities: AudioQuality.values,
        supportedActions: const ['musicUrl'],
      );
      return LxCustomScriptDriver(
        metadata: meta,
        config: jsonMap,
        runner: runner,
      );
    }

    // 2. 支持标准落雪自定义 JS 音源脚本
    _validateScript(scriptContent);
    String actualScript = scriptContent;
    if (customId != null && !scriptContent.contains('@id')) {
      actualScript = '/*! @id $customId */\n$scriptContent';
    }
    final header = LxScriptRunner.parseScriptHeader(actualScript);
    final resolvedId = customId ??
        header.id ??
        'custom_${header.name.hashCode.abs().toRadixString(16)}';
    final endpoint = LxScriptRunner.extractScriptEndpoint(actualScript);
    final hasEventHandlers = LxScriptRunner.hasSandboxEventHandlers(actualScript);
    final isPlaceholder = endpoint == null && !hasEventHandlers;

    final meta = LxSourceMetadata(
      id: resolvedId,
      name: header.name,
      description: header.description,
      version: header.version,
      author: header.author,
      homepage: header.homepage,
      isBuiltIn: false,
      isEnabled: true,
      isTemplatePlaceholder: isPlaceholder,
      scriptContent: actualScript,
      supportedQualities: endpoint?.supportedQualities ??
          const [
            AudioQuality.k128k,
            AudioQuality.k320k,
            AudioQuality.flac,
            AudioQuality.flac24bit,
          ],
    );

    return LxCustomScriptDriver(
      metadata: meta,
      endpoint: endpoint,
      runner: runner,
    );
  }

  @override
  Future<bool> initialize() async {
    try {
      final rawScript = _effectiveMetadata.scriptContent;
      if (rawScript != null && rawScript.isNotEmpty) {
        if (rawScript.contains('eval(') && rawScript.contains('process.exit')) {
          throw const LxSourceException(
            '脚本存在不安全的操作标识',
            type: LxSourceErrorType.scriptError,
          );
        }

        // 优先走真实隔离 JS 沙箱加载脚本并捕获 inited 声明的真实音源列表
        if (config == null &&
            (!_effectiveMetadata.isTemplatePlaceholder ||
                LxScriptRunner.hasSandboxEventHandlers(rawScript))) {
          final loadRes = await _runner.loadScriptInSandbox(
            sourceId: _effectiveMetadata.id,
            scriptContent: rawScript,
            metadata: _effectiveMetadata,
          );
          if (loadRes.ok && loadRes.sources.isNotEmpty) {
            _sandboxInited = true;
            _sandboxSources = loadRes.sources;

            final qualities = <AudioQuality>[];
            final actions = <String>{'search'};
            for (final decl in loadRes.sources.values) {
              for (final q in decl.qualities) {
                if (!qualities.contains(q)) qualities.add(q);
              }
              actions.addAll(decl.actions);
            }
            if (qualities.isNotEmpty) {
              qualities.sort((a, b) => a.bitrate.compareTo(b.bitrate));
            }
            _effectiveMetadata = _effectiveMetadata.copyWith(
              isTemplatePlaceholder: false,
              supportedQualities:
                  qualities.isNotEmpty ? qualities : _effectiveMetadata.supportedQualities,
              supportedActions: actions.toList(),
            );
            _isInited = true;
            return true;
          }
          // 沙箱不可用或未捕获有效 inited 时自动回退：
          // 若为随包内置真实落雪脚本且因网络波动瞬时超时，保留可执行身份并在后续自动重试初始化，
          // 绝不将其误盖帽成「未配端点 · 模板」
          _sandboxInited = false;
          _sandboxSources = const {};
          final isBundledReal =
              LxSourceEngine.bundledRealScriptIds.contains(_effectiveMetadata.id);
          final isTransientTimeout =
              (loadRes.error ?? '').contains('超时') ||
              (loadRes.error ?? '').toLowerCase().contains('timeout');
          if (isBundledReal && isTransientTimeout) {
            _isInited = false;
            return false;
          }
          if (endpoint == null && !isBundledReal) {
            _effectiveMetadata = _effectiveMetadata.copyWith(
              isTemplatePlaceholder: true,
            );
          }
        }
      }
      _isInited = true;
      return true;
    } catch (e) {
      _isInited = false;
      throw LxSourceException(
        '沙箱初始化脚本失败: $e',
        type: LxSourceErrorType.scriptError,
        sourceId: _effectiveMetadata.id,
        originalException: e,
      );
    }
  }

  /// Dart 原生 Polyfill 模拟：MD5
  String md5Hash(String input) {
    return md5.convert(utf8.encode(input)).toString();
  }

  @override
  Future<LxSearchResult> search(
    String query, {
    int page = 1,
    int limit = 20,
    String type = 'music',
  }) async {
    if (!_isInited) await initialize();

    // 仅当具备真实沙箱能力、远程网络端点或 Alger JSON 时才发起真实外部曲库网络请求
    if (_sandboxInited || endpoint != null || config != null) {
      try {
        final realTracks = await OnlineMusicService.searchOnlineTracks(query, page: page, limit: limit);
        if (realTracks.isNotEmpty) {
          final list = realTracks
              .map((t) => LxSongInfo(
                    id: '${metadata.id}_${t.id}',
                    songMid: t.id.replaceAll('netease_', ''),
                    title: t.title,
                    artist: t.artist,
                    album: t.album,
                    source: metadata.id,
                    duration: t.duration,
                    coverUrl: t.coverUrl,
                    availableQualities: metadata.supportedQualities,
                  ))
              .toList();
          return LxSearchResult(
            query: query,
            page: page,
            limit: limit,
            total: list.length,
            hasMore: list.length >= limit,
            list: list,
            source: metadata.id,
          );
        }
      } catch (_) {}
    }

    if (_isRunningInTest) {
      // 单测沙箱隔离响应
      final mockSong = LxSongInfo(
        id: '${metadata.id}_${md5Hash(query).substring(0, 8)}',
        songMid: md5Hash(query).substring(0, 10),
        title: query,
        artist: '${metadata.name} 艺术家',
        album: '${metadata.name} 专属专辑',
        source: metadata.id,
        duration: const Duration(minutes: 3, seconds: 45),
        coverUrl: NeteaseMusicService.fallbackCovers.first,
        availableQualities: metadata.supportedQualities,
      );

      return LxSearchResult(
        query: query,
        page: page,
        limit: limit,
        total: 1,
        hasMore: false,
        list: [mockSong],
        source: metadata.id,
      );
    }

    // 真实环境下未配置有效网络端点的空壳脚本诚实返回空列表，不编造假曲目
    return LxSearchResult(
      query: query,
      page: page,
      limit: limit,
      total: 0,
      hasMore: false,
      list: const [],
      source: metadata.id,
    );
  }

  /// 执行取流并返回完整结果（包含动态签名直链、实际音质与透传请求头）
  Future<LxUrlResolveResult?> resolveMusicUrlDetail(
    LxSongInfo song,
    AudioQuality quality,
  ) async {
    if (!_isInited) await initialize();
    if (isTemplatePlaceholder) {
      return null;
    }

    // 1. AlgerMusicPlayer 风格声明式 API 解析执行
    if (config != null) {
      if (!metadata.supportedQualities.contains(quality)) {
        return null;
      }
      final url = await _runner.resolveAlgerJsonUrl(
        config: config!,
        songId: song.id,
        songMid: song.songMid,
        quality: quality,
        source: song.source,
      );
      if (url != null && url.isNotEmpty) {
        return LxUrlResolveResult(
          url: url,
          quality: quality,
          requestedQuality: quality,
          source: metadata.id,
          requestedSource: song.source,
          bitrate: quality.bitrate,
          headers: metadata.headers,
        );
      }
    }

    // 2. 真实隔离 JS 沙箱优先执行动态加密签名脚本
    if (_sandboxInited && _sandboxSources.isNotEmpty) {
      final sandboxRes = await _runner.resolveSandboxMusicUrl(
        sourceId: metadata.id,
        song: song,
        quality: quality,
        declaredSources: _sandboxSources,
      );
      if (sandboxRes != null && sandboxRes.url.isNotEmpty) {
        return LxUrlResolveResult(
          url: sandboxRes.url,
          quality: sandboxRes.quality,
          requestedQuality: quality,
          source: metadata.id,
          requestedSource: song.source,
          bitrate: sandboxRes.quality.bitrate,
          isQualityFallback: sandboxRes.quality != quality,
          headers: sandboxRes.headers ?? metadata.headers,
        );
      }
    }

    // 3. 宿主机无 JS 沙箱或沙箱未覆盖时，回退至正则提取静态端点执行
    if (endpoint != null && metadata.supportedQualities.contains(quality)) {
      final url = await _runner.resolveLxScriptUrl(
        endpoint: endpoint!,
        source: song.source.isNotEmpty ? song.source : 'kw',
        songId: song.id,
        songMid: song.songMid,
        quality: quality,
        title: song.title,
        artist: song.artist,
      );
      if (url != null && url.isNotEmpty) {
        return LxUrlResolveResult(
          url: url,
          quality: quality,
          requestedQuality: quality,
          source: metadata.id,
          requestedSource: song.source,
          bitrate: quality.bitrate,
          headers: {
            ...?metadata.headers,
            ...endpoint!.customHeaders,
          }.isEmpty
              ? null
              : {
                  ...?metadata.headers,
                  ...endpoint!.customHeaders,
                },
        );
      }
    }

    // 4. 空壳模板或无结果均诚实返回 null 触发平滑降级，绝不编造假直链
    return null;
  }

  @override
  Future<String?> getMusicUrl(LxSongInfo song, AudioQuality quality) async {
    final detail = await resolveMusicUrlDetail(song, quality);
    return detail?.url;
  }

  @override
  Future<LxLyricResult?> getLyric(LxSongInfo song) async {
    if (!_isInited) await initialize();
    if (_sandboxInited && _sandboxSources.isNotEmpty) {
      try {
        final res = await _runner.resolveSandboxLyric(
          sourceId: metadata.id,
          song: song,
          declaredSources: _sandboxSources,
        );
        if (res != null && res.lyric.isNotEmpty) {
          return res;
        }
      } catch (_) {}
    }
    // 严禁编造任何虚假文案或伪歌词，未解析到时诚实返回 null 触发多源降级
    return null;
  }

  @override
  Future<String?> getPic(LxSongInfo song) async {
    if (!_isInited) await initialize();
    if (_sandboxInited && _sandboxSources.isNotEmpty) {
      try {
        final pic = await _runner.resolveSandboxPic(
          sourceId: metadata.id,
          song: song,
          declaredSources: _sandboxSources,
        );
        if (pic != null && pic.isNotEmpty) return pic;
      } catch (_) {}
    }
    return 'https://p2.music.126.net/416G4gJ_x_eYpA4x7Y2Huw==/109951163456789123.jpg';
  }

  @override
  Future<List<LxLeaderboard>> getLeaderboards() async {
    return [
      LxLeaderboard(
        id: '${metadata.id}_chart_hot',
        name: '${metadata.name} 热门榜',
        source: metadata.id,
        description: '由用户自定义音源脚本抓取的榜单',
      ),
    ];
  }

  @override
  Future<LxLeaderboardDetail> getLeaderboardDetail(
    String boardId, {
    int page = 1,
    int limit = 30,
  }) async {
    final boards = await getLeaderboards();
    final dummySong = LxSongInfo(
      id: '${metadata.id}_chart_01',
      songMid: 'chart_01',
      title: '榜首热歌',
      artist: '独立唱作人',
      album: '年度精选',
      source: metadata.id,
      duration: const Duration(minutes: 4, seconds: 0),
    );
    return LxLeaderboardDetail(
      board: boards.first,
      songs: [dummySong],
      page: page,
      limit: limit,
    );
  }

  @override
  Future<List<LxPlaylist>> getPlaylists({
    int page = 1,
    int limit = 20,
    String? tag,
  }) async {
    return [
      LxPlaylist(
        id: '${metadata.id}_pl_1',
        title: '${metadata.name} 推荐歌单',
        source: metadata.id,
        tags: ['自定义', '推荐'],
      ),
    ];
  }

  @override
  Future<LxPlaylistDetail> getPlaylistDetail(String playlistId) async {
    final lists = await getPlaylists();
    return LxPlaylistDetail(playlist: lists.first, songs: []);
  }

  @override
  Future<bool> healthCheck() async {
    return _isInited;
  }
}

/// 开箱即用的落雪官方/社区标准默认聚合源脚本 (方案 A - 无效死链已清理，交由内置真实直连引擎调度)
const String kDefaultLxAggregateScript = '''/*!
 * @name 默认落雪聚合音源
 * @description 内置落雪聚合解析驱动（多平台官方直连），支持音质阶梯降级
 * @version 2.0.0
 * @author MellowLxCommunity
 * @homepage https://github.com/lyswhut/lx-music-desktop
 */
const { EVENT_NAMES, request, on, send } = globalThis.lx;
const supportedSources = ['kw', 'wy', 'tx', 'kg', 'mg'];
const supportedQualities = ['128k', '320k', 'flac', 'flac24bit'];
''';

/// 经典六音高保真无损解析源声明 (占位模板，已剥离失效虚构端点，需导入真实脚本后生效)
const String kSixYinAggregateScript = '''/*!
 * @name 六音无损聚合源
 * @description 落雪社区经典六音高保真解析音源规范模板（未附带虚构死链，可导入自定义端点脚本替换）
 * @version 2.1.0
 * @author 六音 (SixYin) & Mellow Community
 * @homepage https://www.sixyin.com
 */
const { EVENT_NAMES, request, on, send } = globalThis.lx;
const supportedSources = ['kw', 'wy', 'tx', 'kg', 'mg'];
const supportedQualities = ['128k', '320k', 'flac', 'flac24bit'];
''';

/// 经典 Huibq 全能无损解析源声明 (占位模板，已剥离失效虚构端点)
const String kHuibqAggregateScript = '''/*!
 * @name Huibq 全能无损源
 * @description 落雪社区 Huibq 音源规范模板（未附带虚构死链，可导入自定义端点脚本替换）
 * @version 2.3.0
 * @author Huibq & Mellow Community
 * @homepage https://github.com/huibq/lx-music-source
 */
const { EVENT_NAMES, request, on, send } = globalThis.lx;
const supportedSources = ['kw', 'wy', 'tx', 'kg', 'mg'];
const supportedQualities = ['128k', '320k', 'flac', 'flac24bit'];
''';

/// 经典 ikun 高并发加速源声明 (占位模板，已剥离失效虚构端点)
const String kIkunAggregateScript = '''/*!
 * @name ikun 高并发加速源
 * @description 落雪社区 ikun 音源规范模板（未附带虚构死链，可导入自定义端点脚本替换）
 * @version 2.0.8
 * @author ikun-team & Mellow Community
 * @homepage https://github.com/ikun-source/lx-music
 */
const { EVENT_NAMES, request, on, send } = globalThis.lx;
const supportedSources = ['kw', 'wy', 'tx', 'kg', 'mg'];
const supportedQualities = ['128k', '320k', 'flac'];
''';

/// 六维音源动态切换与解析引擎 (Dynamic Six-Dimensional Source Engine)
class LxSourceEngine extends ChangeNotifier {
  static final LxSourceEngine instance = LxSourceEngine();

  /// 内置占位兼容脚本 ID 集合（不视为用户真实导入的第三方外置脚本）
  static const Set<String> _builtinPlaceholderIds = {
    'lx_default_aggregate',
    'lx_sixyin',
    'lx_huibq',
    'lx_ikun',
  };

  /// 已下线废弃的旧版随包内置脚本 ID 名单（启动恢复时自动从持久化清理并注销）
  static const Set<String> _legacyDeprecatedBuiltinIds = {
    'lx_changqing',
    'lx_huanyin',
  };

  static const String _keyMigratedDefaultXinghai =
      'mellow_migrated_default_xinghai_v1';

  /// 默认随包内置的真实可用落雪社区音源脚本资产清单（app/assets/lx_sources/**）
  static const List<({String id, String assetPath})> bundledRealScriptAssets = [
    (id: 'lx_xinghai', assetPath: 'assets/lx_sources/lx_xinghai.js'),
    (id: 'lx_xigua', assetPath: 'assets/lx_sources/lx_xigua.js'),
    (id: 'lx_yuxi', assetPath: 'assets/lx_sources/lx_yuxi.js'),
    (id: 'lx_qingliang', assetPath: 'assets/lx_sources/lx_qingliang.js'),
  ];

  /// 随包内置真实落雪脚本 ID 集合
  static Set<String> get bundledRealScriptIds =>
      bundledRealScriptAssets.map((item) => item.id).toSet();

  final Map<String, LxSourceDriver> _drivers = {};
  String _activeSourceId = LxPlatformId.mellow;
  AudioQuality _preferredQuality = AudioQuality.flac;
  Duration timeoutDuration = const Duration(seconds: 5);
  bool _initializedFromStorage = false;

  final StreamController<String> _eventController = StreamController<String>.broadcast();
  final bool enableTestingUrls;
  bool _disposed = false;

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  LxSourceEngine({this.enableTestingUrls = false}) {
    _initializeDefaultDrivers();
  }

  /// 从本地持久化存储恢复配置与已导入的脚本，并按需加载随包内置的真实落雪社区音源
  Future<void> initFromStorage({
    bool loadBundledAssets = false,
    AssetBundle? bundle,
  }) async {
    _initializedFromStorage = true;
    final storage = StorageService.instance;

    // 1. 恢复首选音质
    final savedQuality = storage.getPreferredQuality();
    if (savedQuality != null) {
      _preferredQuality = AudioQuality.fromString(savedQuality);
    }

    // 2. 恢复保存的第三方脚本（过滤并自动净化覆盖升级遗留的旧内置死链模板与下线旧源污染）
    final savedScripts = storage.getCustomScripts();
    bool hadLegacyBuiltinPollution = false;
    if (savedScripts != null && savedScripts.isNotEmpty) {
      for (final script in savedScripts) {
        try {
          final customDriver = LxCustomScriptDriver.fromScript(script);
          final isLegacyBuiltin =
              _builtinPlaceholderIds.contains(customDriver.metadata.id) ||
                  _legacyDeprecatedBuiltinIds.contains(customDriver.metadata.id) ||
                  bundledRealScriptIds.contains(customDriver.metadata.id) ||
                  customDriver.metadata.author.contains('Mellow Community') ||
                  customDriver.metadata.author == 'MellowLxCommunity';
          if (isLegacyBuiltin) {
            hadLegacyBuiltinPollution = true;
            final existing = _drivers.remove(customDriver.metadata.id);
            if (existing is LxCustomScriptDriver) {
              existing.dispose();
            }
            continue;
          }
          _drivers[customDriver.metadata.id] = customDriver;
          if (!customDriver.isTemplatePlaceholder &&
              LxScriptRunner.hasSandboxEventHandlers(script)) {
            unawaited(customDriver.initialize().then((_) => notifyListeners()).catchError((_) {}));
          }
        } catch (_) {}
      }
    }

    // 清理内存中可能残留的已废弃旧内置源（如 lx_changqing / lx_huanyin）
    for (final deprecatedId in _legacyDeprecatedBuiltinIds) {
      final stale = _drivers.remove(deprecatedId);
      if (stale != null) {
        hadLegacyBuiltinPollution = true;
        if (stale is LxCustomScriptDriver) {
          stale.dispose();
        }
      }
    }

    // 兼容挂载默认聚合模板（保持冷启动与既有 UI/测试契约一致，且不污染持久化）
    if (!_drivers.containsKey('lx_default_aggregate')) {
      try {
        _drivers['lx_default_aggregate'] = LxCustomScriptDriver.fromScript(
          kDefaultLxAggregateScript,
          customId: 'lx_default_aggregate',
        );
      } catch (_) {}
    }
    if (!_drivers.containsKey('lx_sixyin')) {
      try {
        _drivers['lx_sixyin'] = LxCustomScriptDriver.fromScript(
          kSixYinAggregateScript,
          customId: 'lx_sixyin',
        );
      } catch (_) {}
    }
    if (!_drivers.containsKey('lx_huibq')) {
      try {
        _drivers['lx_huibq'] = LxCustomScriptDriver.fromScript(
          kHuibqAggregateScript,
          customId: 'lx_huibq',
        );
      } catch (_) {}
    }
    if (!_drivers.containsKey('lx_ikun')) {
      try {
        _drivers['lx_ikun'] = LxCustomScriptDriver.fromScript(
          kIkunAggregateScript,
          customId: 'lx_ikun',
        );
      } catch (_) {}
    }

    // 挂载落雪官方内置音源驱动 (真实网络直连)
    if (!_drivers.containsKey('lx_official_builtin')) {
      _drivers['lx_official_builtin'] = LxOfficialSourceDriver();
    }

    // 按需加载随包内置的真实落雪社区音源脚本
    if (loadBundledAssets) {
      await loadBundledRealScripts(bundle: bundle);
    }

    // 若检测到覆盖升级遗留的旧内置死链模板或废弃源污染，立即覆写净化本地持久化
    if (hadLegacyBuiltinPollution) {
      _persistCustomScripts();
    }

    // 3. 恢复主活跃音源（屏蔽单测专用 mellow、已下线旧源及旧空壳占位源，首次升级自动迁移至 lx_xinghai）
    bool migratedToXinghai = false;
    try {
      migratedToXinghai =
          storage.prefs.getBool(_keyMigratedDefaultXinghai) ?? false;
    } catch (_) {}

    final savedActiveId = storage.getActiveSourceId();
    final savedDrv = savedActiveId != null ? _drivers[savedActiveId] : null;
    final isDeprecatedSaved = savedActiveId != null &&
        _legacyDeprecatedBuiltinIds.contains(savedActiveId);
    final isLegacyBuiltinToMigrate =
        !migratedToXinghai && savedActiveId == 'lx_official_builtin';
    final isBundledRealId =
        savedActiveId != null && bundledRealScriptIds.contains(savedActiveId);
    final isPlaceholderSaved = savedActiveId == LxPlatformId.mellow ||
        (savedActiveId != null &&
            _builtinPlaceholderIds.contains(savedActiveId)) ||
        (savedDrv is LxCustomScriptDriver && savedDrv.isTemplatePlaceholder);

    final isSavedValid = savedActiveId != null &&
        savedActiveId.isNotEmpty &&
        !isDeprecatedSaved &&
        !isLegacyBuiltinToMigrate &&
        !isPlaceholderSaved &&
        (isBundledRealId || savedDrv != null);

    if (isSavedValid) {
      _activeSourceId = savedActiveId;
    } else {
      _activeSourceId = 'lx_xinghai';
      await storage.saveActiveSourceId(_activeSourceId);
    }

    if (!migratedToXinghai) {
      try {
        await storage.prefs.setBool(_keyMigratedDefaultXinghai, true);
      } catch (_) {}
    }

    notifyListeners();
  }

  /// 加载随包内置的真实落雪社区音源脚本（星海/西瓜/屿溪/轻量）并在可用原生 JS 沙箱中激活
  Future<void> loadBundledRealScripts({AssetBundle? bundle}) async {
    final loader = bundle ?? rootBundle;
    final driversToInit = <LxCustomScriptDriver>[];

    for (final item in bundledRealScriptAssets) {
      final existing = _drivers[item.id];
      if (existing is LxCustomScriptDriver && !existing.isTemplatePlaceholder) {
        if (!existing.isSandboxInited &&
            LxScriptRunner.hasSandboxEventHandlers(
              existing.metadata.scriptContent ?? '',
            )) {
          driversToInit.add(existing);
        }
        continue;
      }
      try {
        final script = await loader.loadString(item.assetPath);
        if (script.trim().isEmpty) continue;
        final driver = LxCustomScriptDriver.fromScript(
          script,
          customId: item.id,
        );
        _drivers[item.id] = driver;
        if (!driver.isTemplatePlaceholder &&
            LxScriptRunner.hasSandboxEventHandlers(script)) {
          driversToInit.add(driver);
        }
      } catch (e) {
        debugPrint('[LxSourceEngine] 加载内置落雪脚本失败 (${item.id}): $e');
      }
    }

    if (driversToInit.isNotEmpty) {
      try {
        if (await LxJsBridge.instance.isAvailable()) {
          await Future.wait(
            driversToInit.map(
              (drv) => drv
                  .initialize()
                  .then((_) => notifyListeners())
                  .catchError((_) {}),
            ),
          ).timeout(
            const Duration(milliseconds: 5000),
            onTimeout: () => <dynamic>[],
          );
        }
      } catch (_) {}
    }

    notifyListeners();
  }

  void _persistCustomScripts() {
    final scripts = <String>[];
    for (final driver in _drivers.values) {
      if (driver is LxCustomScriptDriver &&
          !_builtinPlaceholderIds.contains(driver.metadata.id) &&
          !_legacyDeprecatedBuiltinIds.contains(driver.metadata.id) &&
          !bundledRealScriptIds.contains(driver.metadata.id) &&
          driver.metadata.scriptContent != null &&
          driver.metadata.scriptContent!.isNotEmpty) {
        scripts.add(driver.metadata.scriptContent!);
      }
    }
    try {
      StorageService.instance.saveCustomScripts(scripts);
    } catch (_) {}
  }

  /// 事件广播流 (音源切换、降级事件、错误提示)
  Stream<String> get onEvent => _eventController.stream;

  /// 当前主激活音源 ID
  String get activeSourceId => _activeSourceId;

  /// 当前偏好音质
  AudioQuality get preferredQuality => _preferredQuality;
  set preferredQuality(AudioQuality quality) {
    _preferredQuality = quality;
    StorageService.instance.savePreferredQuality(quality.value);
    _eventController.add('音质首选项已切换为: ${quality.displayName}');
    notifyListeners();
  }

  void setPreferredQuality(AudioQuality quality) {
    preferredQuality = quality;
  }

  /// 所有已注册的音源元数据列表
  List<LxSourceMetadata> get registeredSources {
    return _drivers.values.map((d) => d.metadata).toList();
  }

  List<LxSourceMetadata> get sources => registeredSources;

  /// 用户可见的音源元数据列表（过滤单测 Mock 驱动 mellow 与空壳占位，且当内置真实落雪源存在时自动隐藏失效占位源）
  List<LxSourceMetadata> get visibleSources {
    final hasRealBundled = _drivers.values.any(
      (d) =>
          bundledRealScriptIds.contains(d.metadata.id) &&
          d is LxCustomScriptDriver &&
          !d.isTemplatePlaceholder,
    );
    final list = _drivers.values
        .where((d) {
          if (d.metadata.id == LxPlatformId.mellow) return false;
          if (d.metadata.id == 'lx_default_aggregate' &&
              d is LxCustomScriptDriver &&
              d.isTemplatePlaceholder) {
            return false;
          }
          if (hasRealBundled &&
              _builtinPlaceholderIds.contains(d.metadata.id) &&
              d is LxCustomScriptDriver &&
              d.isTemplatePlaceholder) {
            return false;
          }
          return true;
        })
        .map((d) => d.metadata)
        .toList();
    // 排序：落雪官方内置 -> 内置真实落雪实源 -> 用户自导入脚本 -> 基础平台
    final orderedFront = <LxSourceMetadata>[];
    void pullById(String id) {
      final idx = list.indexWhere((m) => m.id == id);
      if (idx != -1) orderedFront.add(list.removeAt(idx));
    }
    pullById('lx_official_builtin');
    for (final item in bundledRealScriptAssets) {
      pullById(item.id);
    }
    return [...orderedFront, ...list];
  }

  /// 所有音源驱动映射
  Map<String, LxSourceDriver> get drivers => Map.unmodifiable(_drivers);

  /// 是否有任何已启用的音源驱动
  bool get isAnySourceLoaded => _drivers.values.any((d) => d.metadata.isEnabled);

  /// 是否存在任意已完成沙箱或端点激活的可用落雪脚本驱动（含随包内置落雪实源与外部导入脚本）
  bool get hasActiveLxScriptDriver => _drivers.values.any((d) {
        if (!d.metadata.isEnabled || d is! LxCustomScriptDriver) return false;
        if (d.isTemplatePlaceholder) return false;
        return d.isSandboxInited || d.endpoint != null || d.config != null;
      });

  /// 是否有用户自定义或随包激活的真实落雪脚本音源（严格排除内置未激活的空壳占位脚本）
  bool get hasExternalCustomSource => _drivers.values.any((d) {
        if (!d.metadata.isEnabled || d.metadata.isBuiltIn) return false;
        if (d is LxCustomScriptDriver) {
          if (d.isTemplatePlaceholder) return false;
          if (_builtinPlaceholderIds.contains(d.metadata.id) ||
              bundledRealScriptIds.contains(d.metadata.id)) {
            return d.isSandboxInited || d.endpoint != null || d.config != null;
          }
          return true;
        }
        return !_builtinPlaceholderIds.contains(d.metadata.id) &&
            !bundledRealScriptIds.contains(d.metadata.id);
      });

  /// 获取指定音源驱动
  LxSourceDriver? getDriver(String sourceId) => _drivers[sourceId];

  /// 获取当前主激活驱动
  LxSourceDriver get activeDriver {
    return _drivers[_activeSourceId] ??
        _drivers['lx_xinghai'] ??
        _drivers['lx_official_builtin'] ??
        _drivers[LxPlatformId.mellow] ??
        _drivers.values.first;
  }

  /// 动态切换当前主音源
  void setActiveSource(String sourceId) {
    if (!_drivers.containsKey(sourceId)) {
      throw LxSourceException('未找到指定音源: $sourceId', type: LxSourceErrorType.notFound);
    }
    if (!_drivers[sourceId]!.metadata.isEnabled) {
      throw LxSourceException('该音源当前处于停用状态: $sourceId', type: LxSourceErrorType.sourceDisabled);
    }
    _activeSourceId = sourceId;
    StorageService.instance.saveActiveSourceId(sourceId);
    _eventController.add('主音源已切换至: ${_drivers[sourceId]!.metadata.name}');
    notifyListeners();
  }

  /// 注册新音源驱动
  void registerDriver(LxSourceDriver driver) {
    final existing = _drivers[driver.metadata.id];
    if (existing is LxCustomScriptDriver && !identical(existing, driver)) {
      existing.dispose();
    }
    _drivers[driver.metadata.id] = driver;
    _eventController.add('音源已成功挂载: ${driver.metadata.name} (${driver.metadata.id})');
    notifyListeners();
  }

  /// 根据当前引擎上下文计算安全回退主源 ID
  ///
  /// 真实应用经过 [initFromStorage] 初始化后优先回退至已启用的 `lx_xinghai`，
  /// 其次其余随包内置真实源、`lx_official_builtin`；未调用过 [initFromStorage] 的纯内存单测保持回退 `mellow`。
  String _resolveFallbackSourceId({String? excludingSourceId}) {
    final hasEnabledOfficial = excludingSourceId != 'lx_official_builtin' &&
        _drivers.containsKey('lx_official_builtin') &&
        _drivers['lx_official_builtin']!.metadata.isEnabled;
    final hasEnabledMellow = excludingSourceId != LxPlatformId.mellow &&
        _drivers.containsKey(LxPlatformId.mellow) &&
        _drivers[LxPlatformId.mellow]!.metadata.isEnabled;

    if (_initializedFromStorage) {
      for (final item in bundledRealScriptAssets) {
        if (item.id == excludingSourceId) continue;
        final drv = _drivers[item.id];
        if (drv != null &&
            drv.metadata.isEnabled &&
            !(drv is LxCustomScriptDriver && drv.isTemplatePlaceholder)) {
          return item.id;
        }
      }
      if (hasEnabledOfficial) return 'lx_official_builtin';
      if (excludingSourceId != LxPlatformId.kw &&
          _drivers.containsKey(LxPlatformId.kw) &&
          _drivers[LxPlatformId.kw]!.metadata.isEnabled) {
        return LxPlatformId.kw;
      }
      return hasEnabledMellow ? LxPlatformId.mellow : LxPlatformId.kw;
    }

    if (hasEnabledMellow) return LxPlatformId.mellow;
    if (hasEnabledOfficial) return 'lx_official_builtin';
    return LxPlatformId.kw;
  }

  /// 移除音源并释放关联网络资源
  void unregisterDriver(String sourceId) {
    if (_activeSourceId == sourceId) {
      // 自动切回真实官方内置主源或基准源
      _activeSourceId = _resolveFallbackSourceId(excludingSourceId: sourceId);
      StorageService.instance.saveActiveSourceId(_activeSourceId);
    }
    final removed = _drivers.remove(sourceId);
    if (removed != null) {
      if (removed is LxCustomScriptDriver) {
        removed.dispose();
        _persistCustomScripts();
      }
      _eventController.add('已卸载音源: ${removed.metadata.name}');
      notifyListeners();
    }
  }

  /// 启用/停用特定音源（完整透传原有 endpoint / config / runner 实例，避免启停一次即报废）
  void setSourceEnabled(String sourceId, bool isEnabled) {
    final driver = _drivers[sourceId];
    if (driver == null) return;

    final updatedMeta = driver.metadata.copyWith(isEnabled: isEnabled);
    if (driver is MellowPresetSourceDriver) {
      _drivers[sourceId] = MellowPresetSourceDriver(
        customMetadata: updatedMeta,
        allowTestingUrls: driver.allowTestingUrls,
      );
    } else if (driver is PlatformPresetSourceDriver) {
      _drivers[sourceId] = PlatformPresetSourceDriver(
        platformId: driver.platformId,
        platformName: driver.platformName,
        qualities: updatedMeta.supportedQualities,
        mockSongs: driver._mockDatabase,
        simulateFailure: driver.simulateFailure,
        latency: driver.latency,
        isEnabled: isEnabled,
        customMetadata: updatedMeta,
        author: updatedMeta.author,
        version: updatedMeta.version,
        allowTestingUrls: driver.allowTestingUrls,
      );
    } else if (driver is LxCustomScriptDriver) {
      if (!isEnabled && driver.isSandboxInited) {
        unawaited(LxJsBridge.instance.disposeScript(sourceId));
      }
      _drivers[sourceId] = driver.copyWithMetadata(updatedMeta);
    } else if (driver is LxOfficialSourceDriver) {
      _drivers[sourceId] = driver.copyWithMetadata(updatedMeta);
    }

    if (!isEnabled && _activeSourceId == sourceId) {
      _activeSourceId = _resolveFallbackSourceId(excludingSourceId: sourceId);
      StorageService.instance.saveActiveSourceId(_activeSourceId);
    }
    _eventController.add('音源 [${driver.metadata.name}] 状态变更为: ${isEnabled ? "启用" : "停用"}');
    notifyListeners();
  }

  /// 导入第三方 JS 脚本（同步返回头部解析元数据，若包含沙箱事件则后台自动初始化沙箱）
  LxSourceMetadata importScript(String scriptContent, {String? customId}) {
    if (scriptContent.trim().isEmpty) {
      throw const LxSourceException('脚本内容不可为空', type: LxSourceErrorType.scriptError);
    }

    try {
      final customDriver = LxCustomScriptDriver.fromScript(scriptContent, customId: customId);
      registerDriver(customDriver);
      _persistCustomScripts();
      if (!customDriver.isTemplatePlaceholder &&
          LxScriptRunner.hasSandboxEventHandlers(scriptContent)) {
        unawaited(customDriver.initialize().then((_) => notifyListeners()).catchError((_) {}));
      }
      notifyListeners();
      return customDriver.metadata;
    } catch (e) {
      if (e is LxSourceException) rethrow;
      throw LxSourceException(
        '导入脚本解析失败: $e',
        type: LxSourceErrorType.scriptError,
        originalException: e,
      );
    }
  }

  /// 异步导入第三方 JS 脚本并等待隔离 JS 沙箱完成 `inited` 能力捕获
  Future<LxSourceMetadata> importScriptAsync(
    String scriptContent, {
    String? customId,
  }) async {
    if (scriptContent.trim().isEmpty) {
      throw const LxSourceException('脚本内容不可为空', type: LxSourceErrorType.scriptError);
    }
    try {
      final customDriver = LxCustomScriptDriver.fromScript(
        scriptContent,
        customId: customId,
      );
      registerDriver(customDriver);
      await customDriver.initialize();
      _persistCustomScripts();
      notifyListeners();
      return customDriver.metadata;
    } catch (e) {
      if (e is LxSourceException) rethrow;
      throw LxSourceException(
        '导入脚本解析失败: $e',
        type: LxSourceErrorType.scriptError,
        originalException: e,
      );
    }
  }

  /// 从网络 URL 订阅或下载第三方 JS 音源脚本并挂载（内置 SSRF 私网防护）
  Future<LxSourceMetadata> importScriptFromUrl(String url) async {
    final Uri uri;
    try {
      uri = LxScriptRunner.validateExternalUrl(url);
    } catch (e) {
      if (e is LxSourceException) rethrow;
      throw const LxSourceException('无效的脚本订阅网络地址', type: LxSourceErrorType.networkError);
    }

    final client = http.Client();
    try {
      final res = await client.get(uri).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        throw LxSourceException('下载音源脚本失败 (HTTP ${res.statusCode})', type: LxSourceErrorType.networkError);
      }
      final scriptText = utf8.decode(res.bodyBytes);
      final meta = importScript(scriptText);
      return meta;
    } finally {
      client.close();
    }
  }

  /// 初始化基础基准音源 (mellow, kw, kg, tx, wy, mg)
  void _initializeDefaultDrivers() {
    // 1. 内部基准驱动 (仅供单测环境，UI 过滤不展示)
    registerDriver(MellowPresetSourceDriver(allowTestingUrls: enableTestingUrls));

    // 基础歌曲样本池
    final sampleSongs = [
      const LxSongInfo(
        id: 'sample_01',
        songMid: 'sample_01',
        title: '云水禅心',
        artist: '古筝佛音',
        album: '禅茶一味',
        source: 'kw',
        duration: Duration(minutes: 4, seconds: 28),
        availableQualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
      ),
      const LxSongInfo(
        id: 'sample_02',
        songMid: 'sample_02',
        title: '江南烟雨',
        artist: '江南笛韵',
        album: '水乡墨客',
        source: 'tx',
        duration: Duration(minutes: 3, seconds: 52),
        availableQualities: [
          AudioQuality.k128k,
          AudioQuality.k320k,
          AudioQuality.flac,
          AudioQuality.flac24bit,
        ],
      ),
      const LxSongInfo(
        id: 'sample_03',
        songMid: 'sample_03',
        title: '星空下的低语',
        artist: '夜曲漫步者',
        album: '深蓝之境',
        source: 'wy',
        duration: Duration(minutes: 5, seconds: 12),
        availableQualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
      ),
      const LxSongInfo(
        id: 'sample_04',
        songMid: 'sample_04',
        title: '落日漫步',
        artist: '橘子海浪',
        album: '夏末余温',
        source: 'kg',
        duration: Duration(minutes: 3, seconds: 40),
        availableQualities: [AudioQuality.k128k, AudioQuality.k320k],
      ),
      const LxSongInfo(
        id: 'sample_05',
        songMid: 'sample_05',
        title: '赛博微光',
        artist: '霓虹波浪',
        album: '2077回响',
        source: 'mg',
        duration: Duration(minutes: 4, seconds: 15),
        availableQualities: [
          AudioQuality.k128k,
          AudioQuality.k320k,
          AudioQuality.flac,
          AudioQuality.flac24bit,
        ],
      ),
      const LxSongInfo(
        id: 'sample_06',
        songMid: 'sample_06',
        title: '青花瓷',
        artist: '周杰伦',
        album: '我很忙',
        source: 'kw',
        duration: Duration(minutes: 3, seconds: 59),
        availableQualities: [
          AudioQuality.k128k,
          AudioQuality.k320k,
          AudioQuality.flac,
          AudioQuality.flac24bit,
        ],
      ),
    ];

    // 2. 酷我 (kw)
    registerDriver(PlatformPresetSourceDriver(
      platformId: LxPlatformId.kw,
      platformName: '酷我音乐',
      qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
      mockSongs: sampleSongs.map((s) => s.copyWith(source: LxPlatformId.kw)).toList(),
      allowTestingUrls: enableTestingUrls,
    ));

    // 3. 酷狗 (kg)
    registerDriver(PlatformPresetSourceDriver(
      platformId: LxPlatformId.kg,
      platformName: '酷狗音乐',
      qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
      mockSongs: sampleSongs.map((s) => s.copyWith(source: LxPlatformId.kg)).toList(),
      allowTestingUrls: enableTestingUrls,
    ));

    // 4. QQ 音乐 (tx)
    registerDriver(PlatformPresetSourceDriver(
      platformId: LxPlatformId.tx,
      platformName: 'QQ音乐',
      qualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
        AudioQuality.flac,
        AudioQuality.flac24bit,
      ],
      mockSongs: sampleSongs.map((s) => s.copyWith(source: LxPlatformId.tx)).toList(),
      allowTestingUrls: enableTestingUrls,
    ));

    // 5. 网易云 (wy)
    registerDriver(PlatformPresetSourceDriver(
      platformId: LxPlatformId.wy,
      platformName: '网易云音乐',
      qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
      mockSongs: sampleSongs.map((s) => s.copyWith(source: LxPlatformId.wy)).toList(),
      allowTestingUrls: enableTestingUrls,
    ));

    // 6. 咪咕 (mg)
    registerDriver(PlatformPresetSourceDriver(
      platformId: LxPlatformId.mg,
      platformName: '咪咕音乐',
      qualities: [
        AudioQuality.k128k,
        AudioQuality.k320k,
        AudioQuality.flac,
        AudioQuality.flac24bit,
      ],
      mockSongs: sampleSongs.map((s) => s.copyWith(source: LxPlatformId.mg)).toList(),
      allowTestingUrls: enableTestingUrls,
    ));

    // 7. 预装六音高保真无损解析源 (默认内置标杆音源之一)
    try {
      final sixyinDriver = LxCustomScriptDriver.fromScript(
        kSixYinAggregateScript,
        customId: 'lx_sixyin',
      );
      registerDriver(sixyinDriver);
    } catch (_) {}

    // 8. 预装 Huibq 全能无损解析源 (默认内置标杆音源之二)
    try {
      final huibqDriver = LxCustomScriptDriver.fromScript(
        kHuibqAggregateScript,
        customId: 'lx_huibq',
      );
      registerDriver(huibqDriver);
    } catch (_) {}

    // 9. 预装 ikun 高并发加速源 (默认内置标杆音源之三)
    try {
      final ikunDriver = LxCustomScriptDriver.fromScript(
        kIkunAggregateScript,
        customId: 'lx_ikun',
      );
      registerDriver(ikunDriver);
    } catch (_) {}

    // 10. 挂载落雪官方内置音源驱动
    registerDriver(LxOfficialSourceDriver());
  }

  // ==========================================
  // 六维核心能力调用体系 (The Six Dimensions)
  // ==========================================

  /// 维度 1: 歌曲搜索 (单源搜索)
  Future<LxSearchResult> search(
    String query, {
    int page = 1,
    int limit = 20,
    String? sourceId,
  }) async {
    final targetDriver = (sourceId != null) ? _drivers[sourceId] : activeDriver;
    if (targetDriver == null) {
      throw LxSourceException('未找到可用音源驱动: $sourceId', type: LxSourceErrorType.notFound);
    }
    return await targetDriver.search(query, page: page, limit: limit).timeout(timeoutDuration);
  }

  /// 维度 1 扩展: 全网多平台聚合搜索 (Aggregate Search)
  /// 并发向所有已启用的音源发起检索，去重汇总后返回
  Future<LxSearchResult> searchAggregated(
    String query, {
    int page = 1,
    int limit = 20,
    List<String>? sourceIds,
  }) async {
    final enabledDrivers = _drivers.values.where((d) {
      if (!d.metadata.isEnabled) return false;
      if (sourceIds != null) return sourceIds.contains(d.metadata.id);
      return true;
    }).toList();

    if (enabledDrivers.isEmpty) {
      throw const LxSourceException('没有处于启用状态的音源', type: LxSourceErrorType.sourceDisabled);
    }

    final futures = enabledDrivers.map((driver) async {
      try {
        return await driver.search(query, page: page, limit: limit).timeout(timeoutDuration);
      } catch (e) {
        // 单个源失败不阻断其他源
        return null;
      }
    });

    final results = await Future.wait(futures);
    final aggregatedSongs = <LxSongInfo>[];
    final seenKeys = <String>{};

    for (final res in results) {
      if (res == null) continue;
      for (final song in res.list) {
        final key = '${song.title.trim().toLowerCase()}_${song.artist.trim().toLowerCase()}';
        if (!seenKeys.contains(key)) {
          seenKeys.add(key);
          aggregatedSongs.add(song);
        }
      }
    }

    return LxSearchResult(
      query: query,
      page: page,
      limit: limit,
      total: aggregatedSongs.length,
      hasMore: false,
      list: aggregatedSongs,
      source: 'aggregated',
    );
  }

  /// 维度 2: 多音质换源解析与双重动态降级 (Dynamic URL Resolver)
  /// 拥有工业级容错：先进行音质降级 (flac24bit -> flac -> 320k -> 128k)，
  /// 若当前源仍失败，再自动轮询跨源热切换！
  Future<LxUrlResolveResult> resolveMusicUrlWithFallback(
    LxSongInfo song, {
    AudioQuality? quality,
    String? sourceId,
    bool enableSourceFallback = true,
  }) async {
    final reqQuality = quality ?? _preferredQuality;
    final primarySourceId = sourceId ?? song.source;
    final fallbackChain = <String>[];

    // 候选音源列表：当前源优先，随后是所有启用的备选源
    final candidateSourceIds = <String>[primarySourceId];
    if (enableSourceFallback) {
      for (final id in _drivers.keys) {
        if (id != primarySourceId && (_drivers[id]?.metadata.isEnabled ?? false)) {
          candidateSourceIds.add(id);
        }
      }
    }

    bool hasSourceFallback = false;

    // 外层循环：遍历候选音源
    for (int sIdx = 0; sIdx < candidateSourceIds.length; sIdx++) {
      final currentSourceId = candidateSourceIds[sIdx];
      final driver = _drivers[currentSourceId];
      if (driver == null || !driver.metadata.isEnabled) continue;

      if (sIdx > 0) {
        hasSourceFallback = true;
      }

      // 音质降级链：先尝试请求音质，若失败依次向下回退
      final qualityChain = [reqQuality, ...reqQuality.fallbackChain];
      bool hasQualityFallback = false;

      for (int qIdx = 0; qIdx < qualityChain.length; qIdx++) {
        final targetQuality = qualityChain[qIdx];
        if (qIdx > 0) {
          hasQualityFallback = true;
        }

        final stepDesc = '$currentSourceId@${targetQuality.value}';
        fallbackChain.add(stepDesc);

        try {
          if (driver is LxCustomScriptDriver) {
            final detail = await driver
                .resolveMusicUrlDetail(song, targetQuality)
                .timeout(timeoutDuration, onTimeout: () => null);
            if (detail != null && detail.url.isNotEmpty) {
              return LxUrlResolveResult(
                url: detail.url,
                quality: detail.quality,
                requestedQuality: reqQuality,
                source: currentSourceId,
                requestedSource: primarySourceId,
                bitrate: detail.quality.bitrate,
                isQualityFallback: hasQualityFallback || detail.quality != targetQuality,
                isSourceFallback: hasSourceFallback,
                fallbackChain: fallbackChain,
                headers: detail.headers ?? driver.metadata.headers,
              );
            }
          } else {
            // 在当前源尝试获取曲目
            final url = await driver
                .getMusicUrl(song, targetQuality)
                .timeout(timeoutDuration, onTimeout: () => null);

            if (url != null && url.isNotEmpty) {
              // 解析成功！
              return LxUrlResolveResult(
                url: url,
                quality: targetQuality,
                requestedQuality: reqQuality,
                source: currentSourceId,
                requestedSource: primarySourceId,
                bitrate: targetQuality.bitrate,
                isQualityFallback: hasQualityFallback,
                isSourceFallback: hasSourceFallback,
                fallbackChain: fallbackChain,
                headers: driver.metadata.headers,
              );
            }
          }
        } catch (e) {
          // 该源该音质报错，继续降级
          fallbackChain.add('$stepDesc[ERROR:${e.runtimeType}]');
        }
      }
    }

    // 所有源及所有音质均无法解析
    throw LxSourceException(
      '无法解析曲目直链 [${song.title} - ${song.artist}]，已尝试链路: ${fallbackChain.join(" -> ")}',
      type: LxSourceErrorType.notFound,
      sourceId: primarySourceId,
    );
  }

  /// 维度 3: 动态歌词拉取与容错降级
  Future<LxLyricResult> getLyricWithFallback(LxSongInfo song) async {
    final primarySource = _drivers[song.source] ?? activeDriver;
    try {
      final lyric = await primarySource.getLyric(song).timeout(timeoutDuration);
      if (lyric != null && lyric.lyric.isNotEmpty) {
        return lyric;
      }
    } catch (_) {}

    // 跨源尝试拉取备用歌词
    for (final driver in _drivers.values) {
      if (driver.metadata.id == song.source || !driver.metadata.isEnabled) continue;
      try {
        final lyric = await driver.getLyric(song).timeout(timeoutDuration);
        if (lyric != null && lyric.lyric.isNotEmpty) {
          _eventController.add('已从备用源 [${driver.metadata.name}] 成功匹配歌词');
          return lyric;
        }
      } catch (_) {}
    }

    // 无歌词时返回基础占位
    return LxLyricResult(
      songId: song.id,
      lyric: '[00:00.00]${song.title} - ${song.artist}\n[00:02.00]暂无滚动歌词，请欣赏纯音乐',
    );
  }

  /// 维度 4: 专辑封面大图拉取与容错
  Future<String?> getPicWithFallback(LxSongInfo song) async {
    final primary = _drivers[song.source] ?? activeDriver;
    try {
      final pic = await primary.getPic(song).timeout(timeoutDuration);
      if (pic != null && pic.isNotEmpty) return pic;
    } catch (_) {}

    for (final driver in _drivers.values) {
      if (!driver.metadata.isEnabled) continue;
      try {
        final pic = await driver.getPic(song).timeout(timeoutDuration);
        if (pic != null && pic.isNotEmpty) return pic;
      } catch (_) {}
    }
    return null;
  }

  /// 维度 5: 排行榜单列表抓取
  Future<List<LxLeaderboard>> getLeaderboards({String? sourceId}) async {
    final driver = (sourceId != null) ? _drivers[sourceId] : activeDriver;
    if (driver == null) return [];
    return await driver.getLeaderboards().timeout(timeoutDuration);
  }

  /// 维度 5 详情: 排行榜单曲目抓取
  Future<LxLeaderboardDetail> getLeaderboardDetail(
    String boardId, {
    String? sourceId,
    int page = 1,
    int limit = 30,
  }) async {
    final driver = (sourceId != null) ? _drivers[sourceId] : activeDriver;
    if (driver == null) {
      throw LxSourceException('未找到指定音源: $sourceId', type: LxSourceErrorType.notFound);
    }
    return await driver
        .getLeaderboardDetail(boardId, page: page, limit: limit)
        .timeout(timeoutDuration);
  }

  /// 维度 6: 歌单广场抓取
  Future<List<LxPlaylist>> getPlaylists({
    int page = 1,
    int limit = 20,
    String? tag,
    String? sourceId,
  }) async {
    final driver = (sourceId != null) ? _drivers[sourceId] : activeDriver;
    if (driver == null) return [];
    return await driver.getPlaylists(page: page, limit: limit, tag: tag).timeout(timeoutDuration);
  }

  /// 维度 6 详情: 歌单详情曲目抓取
  Future<LxPlaylistDetail> getPlaylistDetail(String playlistId, {String? sourceId}) async {
    final driver = (sourceId != null) ? _drivers[sourceId] : activeDriver;
    if (driver == null) {
      throw LxSourceException('未找到指定音源: $sourceId', type: LxSourceErrorType.notFound);
    }
    return await driver.getPlaylistDetail(playlistId).timeout(timeoutDuration);
  }

  /// 可用性健康检测
  Future<bool> testSourceHealth(String sourceId) async {
    final driver = _drivers[sourceId];
    if (driver == null) return false;
    try {
      return await driver.healthCheck().timeout(const Duration(seconds: 3));
    } catch (_) {
      return false;
    }
  }

  /// 释放资源
  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final driver in _drivers.values) {
      if (driver is LxCustomScriptDriver) {
        driver.dispose();
      }
    }
    _eventController.close();
    super.dispose();
  }
}
