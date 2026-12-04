import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../audio/audio_player_service.dart';
import '../audio/equalizer_manager.dart';
import '../audio/track_model.dart';
import '../sources/daily_recommend_service.dart';
import '../sources/lx_source_model.dart';
import '../sources/online_music_service.dart';
import '../sources/scenario_playlist_service.dart';
import '../storage/storage_service.dart';
import '../window/desktop_floating_lyric_service.dart';
import 'remote_api_server_adapter.dart';
import 'version_check_service.dart';

/// 局域网 API 最近请求调试日志条目
class RemoteApiRequestLogEntry {
  final String id;
  final DateTime timestamp;
  final String method;
  final String path;
  final String remoteIp;
  final int statusCode;
  final int durationMs;
  final String summary;
  final bool allowed;

  const RemoteApiRequestLogEntry({
    required this.id,
    required this.timestamp,
    required this.method,
    required this.path,
    required this.remoteIp,
    required this.statusCode,
    required this.durationMs,
    required this.summary,
    required this.allowed,
  });
}

/// 可选外部曲库数据源钩子（便于测试环境注入隔离网络请求）
class RemoteApiDataAdapters {
  final Future<List<Track>> Function(String query, {int page, int limit})?
      searchTracks;
  final Future<List<ImportedPlaylist>> Function(String query,
      {int limit, int page})? searchPlaylists;
  final Future<List<ArtistProfile>> Function(String query,
      {int limit, int page})? searchArtists;
  final Future<ImportedPlaylist?> Function(String input)? importPlaylist;
  final Future<List<Track>> Function(String chartTitleOrId, {int? limit})?
      fetchToplistTracks;
  final Future<ResolvedAudioStream?> Function(
    Track track, {
    bool forceRefresh,
    AudioQuality? preferredQuality,
  })? resolveAudioStream;
  final Future<List<LyricLine>> Function(
    String trackId, {
    String? title,
    String? artist,
    Duration? expectedDuration,
  })? fetchTrackLyric;
  final Future<List<Track>> Function({int limit})? getDailyRecommendTracks;
  final Future<List<ImportedPlaylist>> Function(
    String keyword, {
    int limit,
    int page,
    bool forceRefresh,
    bool recordHistory,
  })? searchScenarioPlaylists;
  final Future<ImportedPlaylist?> Function(String playlistId)?
      getScenarioPlaylistDetail;

  const RemoteApiDataAdapters({
    this.searchTracks,
    this.searchPlaylists,
    this.searchArtists,
    this.importPlaylist,
    this.fetchToplistTracks,
    this.resolveAudioStream,
    this.fetchTrackLyric,
    this.getDailyRecommendTracks,
    this.searchScenarioPlaylists,
    this.getScenarioPlaylistDetail,
  });
}

/// 局域网双轨纯控歌 HTTP API 核心服务
///
/// - 轨道 A：通用软件技能接入协议 v1.0 (`generic-skill-v1`)，提供 `/api/v1/health`、`/api/v1/tools`、`/api/v1/tools/call`
/// - 轨道 B：超低延迟直连 REST 控制接口（状态、播控、17 种动作、语音 Ducking 自动恢复、搜索、解析、歌单/队列）
/// - 安全隔离：严格校验 Loopback 与私网段白名单，可选 Token 鉴权（health 始终免密发现）
class RemoteApiService extends ChangeNotifier {
  static final RemoteApiService instance = RemoteApiService._internal();

  static const int defaultPort = 23333;
  static const int minPort = 1024;
  static const int maxPort = 65535;
  static const int _maxRecentLogs = 50;
  static const int _defaultDuckTimeoutMs = 10000;
  static const int _minDuckTimeoutMs = 50;
  static const int _maxDuckTimeoutMs = 120000;

  static const String _prefEnabledKey = 'mellow_remote_api_enabled';
  static const String _prefPortKey = 'mellow_remote_api_port';
  static const String _prefAuthEnabledKey = 'mellow_remote_api_auth_enabled';
  static const String _prefTokenKey = 'mellow_remote_api_token';

  /// 17 种标准控歌与音效动作词条清单
  static const List<String> supportedControlActions = [
    'play',
    'pause',
    'toggle',
    'next',
    'prev',
    'seek',
    'seek_relative',
    'volume_set',
    'volume_up',
    'volume_down',
    'mute_toggle',
    'playback_mode',
    'favorite_toggle',
    'sleep_stop_after_current',
    'equalizer_toggle',
    'equalizer_preset',
    'floating_lyric',
  ];

  final RemoteApiServerDriver _driver;
  final RemoteApiDataAdapters _adapters;

  AudioPlayerService? _player;
  bool _initialized = false;
  bool _enabled = false;
  int _port = defaultPort;
  bool _authEnabled = false;
  String _token = '';
  String? _lastError;
  List<String> _localIps = const [];
  final List<RemoteApiRequestLogEntry> _recentLogs = [];

  // 语音音量压低 (Ducking) 状态与防卡死自动恢复定时器
  Timer? _duckTimer;
  bool _isDucking = false;
  double? _duckOriginalVolume;
  DateTime? _duckExpiresAt;

  RemoteApiService._internal({
    RemoteApiServerDriver? driver,
    RemoteApiDataAdapters? adapters,
  })  : _driver = driver ?? createRemoteApiServerDriver(),
        _adapters = adapters ?? const RemoteApiDataAdapters();

  /// 构建独立可控实例供单元测试隔离验证
  @visibleForTesting
  factory RemoteApiService.forTesting({
    AudioPlayerService? player,
    RemoteApiServerDriver? driver,
    RemoteApiDataAdapters? adapters,
  }) {
    final service = RemoteApiService._internal(
      driver: driver,
      adapters: adapters,
    );
    service._player = player;
    return service;
  }

  // --- 状态 Getters ---
  bool get isInitialized => _initialized;
  bool get isPlatformSupported => !kIsWeb && _driver.isSupported;
  bool get enabled => _enabled;
  bool get isRunning => _driver.isRunning;
  int get port => _port;
  int get boundPort => _driver.isRunning ? _driver.boundPort : _port;
  bool get authEnabled => _authEnabled;
  String get token => _token;
  String? get lastError => _lastError;
  List<String> get localIps => List.unmodifiable(_localIps);
  List<RemoteApiRequestLogEntry> get recentLogs =>
      List.unmodifiable(_recentLogs);
  bool get isDucking => _isDucking;
  double? get duckOriginalVolume => _duckOriginalVolume;
  AudioPlayerService? get attachedPlayer => _player;

  /// 获取便于展示与一键复制的局域网访问端点列表
  List<String> get endpointUrls {
    final activePort = boundPort;
    final list = <String>[
      for (final ip in _localIps) 'http://$ip:$activePort',
    ];
    if (!list.any((u) => u.contains('127.0.0.1'))) {
      list.add('http://127.0.0.1:$activePort');
    }
    return list;
  }

  String get currentPlatformName {
    if (kIsWeb) return 'web';
    switch (defaultTargetPlatform) {
      case TargetPlatform.windows:
        return 'windows';
      case TargetPlatform.macOS:
        return 'macos';
      case TargetPlatform.android:
        return 'android';
      case TargetPlatform.iOS:
        return 'ios';
      case TargetPlatform.linux:
        return 'linux';
      case TargetPlatform.fuchsia:
        return 'fuchsia';
    }
  }

  /// 绑定或更新当前活跃播放器实例
  void attachAudioPlayer(AudioPlayerService player) {
    if (identical(_player, player)) return;
    _player = player;
  }

  /// 初始化服务：从持久化层恢复开关、端口与 Token，并在已启用时启动监听
  Future<void> init({
    AudioPlayerService? player,
    bool autoStartIfEnabled = true,
  }) async {
    if (player != null) {
      _player = player;
    }

    final prefs = await _resolvePrefs();
    if (prefs != null) {
      _enabled = prefs.getBool(_prefEnabledKey) ?? false;
      final savedPort = prefs.getInt(_prefPortKey) ?? defaultPort;
      _port = _isValidPort(savedPort) ? savedPort : defaultPort;
      _authEnabled = prefs.getBool(_prefAuthEnabledKey) ?? false;
      _token = (prefs.getString(_prefTokenKey) ?? '').trim();
    }

    if (_token.isEmpty) {
      _token = _generateSecureToken();
      await prefs?.setString(_prefTokenKey, _token);
    }

    await refreshNetworkAddresses();
    _initialized = true;

    if (_enabled && autoStartIfEnabled && isPlatformSupported && !isRunning) {
      await start();
    } else {
      notifyListeners();
    }
  }

  /// 刷新当前设备局域网私网 IPv4 列表
  Future<List<String>> refreshNetworkAddresses() async {
    if (!isPlatformSupported) {
      _localIps = const [];
      notifyListeners();
      return _localIps;
    }
    try {
      _localIps = await _driver.enumerateLocalIPv4s();
    } catch (_) {
      _localIps = const [];
    }
    notifyListeners();
    return _localIps;
  }

  /// 开启或关闭局域网控歌 HTTP 服务并持久化
  Future<bool> setEnabled(bool value, {String? bindAddress}) async {
    _enabled = value;
    _lastError = null;
    final prefs = await _resolvePrefs();
    await prefs?.setBool(_prefEnabledKey, value);

    if (!value) {
      await stop();
      return true;
    }

    if (!isPlatformSupported) {
      _enabled = false;
      await prefs?.setBool(_prefEnabledKey, false);
      _lastError = '当前平台（如 Web 浏览器）不支持启动本地 HTTP 监听服务';
      notifyListeners();
      return false;
    }

    final started = await start(bindAddress: bindAddress);
    if (!started) {
      _enabled = false;
      await prefs?.setBool(_prefEnabledKey, false);
      notifyListeners();
      return false;
    }
    return true;
  }

  /// 启动底层 HTTP 服务监听
  Future<bool> start({int? overridePort, String? bindAddress}) async {
    if (!isPlatformSupported) {
      _lastError = 'Web 端受浏览器沙箱限制，不支持监听局域网 HTTP 端口';
      notifyListeners();
      return false;
    }

    final targetPort = overridePort ?? _port;
    if (overridePort != null && overridePort != 0 && !_isValidPort(overridePort)) {
      _lastError = '端口号必须在 $minPort ~ $maxPort 之间';
      notifyListeners();
      return false;
    }

    try {
      final actualPort = await _driver.start(
        port: targetPort,
        bindAddress: bindAddress,
        handler: handleHttpRequest,
      );
      if (actualPort > 0) {
        _port = actualPort;
      }
      _enabled = true;
      _lastError = null;
      await refreshNetworkAddresses();
      final prefs = await _resolvePrefs();
      await prefs?.setBool(_prefEnabledKey, true);
      if (overridePort != 0) {
        await prefs?.setInt(_prefPortKey, _port);
      }
      notifyListeners();
      return true;
    } catch (e) {
      _lastError = '启动局域网 API 监听失败 (端口 $targetPort): $e';
      notifyListeners();
      return false;
    }
  }

  /// 停止服务并恢复未结束的 Ducking 音量
  Future<void> stop() async {
    _restoreDuckIfActive();
    await _driver.stop();
    notifyListeners();
  }

  /// 修改服务端口（若当前正在运行则平滑重启到新端口）
  Future<bool> setPort(int newPort, {String? bindAddress}) async {
    if (!_isValidPort(newPort)) {
      _lastError = '无效端口号：$newPort（请填写 $minPort ~ $maxPort）';
      notifyListeners();
      return false;
    }

    final previousPort = _port;
    final wasRunning = isRunning;
    if (newPort == previousPort && (!wasRunning || boundPort == newPort)) {
      _lastError = null;
      notifyListeners();
      return true;
    }

    _port = newPort;
    _lastError = null;
    final prefs = await _resolvePrefs();
    await prefs?.setInt(_prefPortKey, newPort);

    if (wasRunning) {
      await _driver.stop();
      final ok = await start(overridePort: newPort, bindAddress: bindAddress);
      if (!ok) {
        // 尽量回退恢复旧端口，保障服务不意外中断
        _port = previousPort;
        await prefs?.setInt(_prefPortKey, previousPort);
        await start(overridePort: previousPort, bindAddress: bindAddress);
        _lastError = '端口 $newPort 绑定失败，已回退到端口 $previousPort';
        notifyListeners();
        return false;
      }
    } else {
      notifyListeners();
    }
    return true;
  }

  /// 开关可选访问 Token 鉴权
  Future<void> setAuthEnabled(bool value) async {
    _authEnabled = value;
    if (value && _token.isEmpty) {
      _token = _generateSecureToken();
    }
    final prefs = await _resolvePrefs();
    await prefs?.setBool(_prefAuthEnabledKey, _authEnabled);
    await prefs?.setString(_prefTokenKey, _token);
    notifyListeners();
  }

  /// 更新自定义 Token
  Future<void> setToken(String value) async {
    final cleaned = value.trim();
    _token = cleaned.isEmpty ? _generateSecureToken() : cleaned;
    final prefs = await _resolvePrefs();
    await prefs?.setString(_prefTokenKey, _token);
    notifyListeners();
  }

  /// 使用密码学安全随机数重新生成高强度访问 Token
  Future<String> regenerateToken() async {
    _token = _generateSecureToken();
    final prefs = await _resolvePrefs();
    await prefs?.setString(_prefTokenKey, _token);
    notifyListeners();
    return _token;
  }

  /// 清空最近请求调试日志
  void clearLogs() {
    _recentLogs.clear();
    notifyListeners();
  }

  /// 校验来源 IP 是否属于受信任的本机 Loopback 或局域网/私网网段
  ///
  /// 允许网段：
  /// - Loopback: `127.0.0.0/8` (`127.0.0.1`), `::1`
  /// - RFC1918 私网: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`
  /// - CGNAT / 内网组网: `100.64.0.0/10`
  /// - IPv6 ULA & Link-Local: `fc00::/7`, `fe80::/10`
  static bool isAllowedLanAddress(String rawIp) {
    var ip = rawIp.trim();
    if (ip.isEmpty) return false;

    if (ip.startsWith('[') && ip.endsWith(']') && ip.length > 2) {
      ip = ip.substring(1, ip.length - 1);
    }

    // 剔除 IPv6 网卡作用域后缀（如 fe80::1%en0）
    final zoneIdx = ip.indexOf('%');
    if (zoneIdx != -1) {
      ip = ip.substring(0, zoneIdx);
    }
    if (ip.isEmpty) return false;

    // 1. 尝试 IPv4 解析
    try {
      final v4 = Uri.parseIPv4Address(ip);
      return _isAllowedIpv4Bytes(v4);
    } on FormatException {
      // 继续尝试 IPv6 解析
    }

    // 2. 尝试 IPv6 解析（包含 ::ffff:x.x.x.x 映射格式）
    try {
      final v6 = Uri.parseIPv6Address(ip);
      return _isAllowedIpv6Bytes(v6);
    } on FormatException {
      return false;
    }
  }

  static bool _isAllowedIpv4Bytes(List<int> b) {
    if (b.length != 4) return false;
    final b0 = b[0];
    final b1 = b[1];

    // 127.0.0.0/8 Loopback
    if (b0 == 127) return true;
    // 10.0.0.0/8
    if (b0 == 10) return true;
    // 172.16.0.0/12 (172.16.0.0 ~ 172.31.255.255)
    if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
    // 192.168.0.0/16
    if (b0 == 192 && b1 == 168) return true;
    // 100.64.0.0/10 (100.64.0.0 ~ 100.127.255.255)
    if (b0 == 100 && b1 >= 64 && b1 <= 127) return true;

    return false;
  }

  static bool _isAllowedIpv6Bytes(List<int> b) {
    if (b.length != 16) return false;

    // 检查 ::ffff:0:0/96 (IPv4-mapped IPv6)
    bool isIpv4Mapped = true;
    for (int i = 0; i < 10; i++) {
      if (b[i] != 0) {
        isIpv4Mapped = false;
        break;
      }
    }
    if (isIpv4Mapped && b[10] == 0xff && b[11] == 0xff) {
      return _isAllowedIpv4Bytes(b.sublist(12, 16));
    }

    // ::1 Loopback
    bool isLoopback = true;
    for (int i = 0; i < 15; i++) {
      if (b[i] != 0) {
        isLoopback = false;
        break;
      }
    }
    if (isLoopback && b[15] == 1) return true;

    // fc00::/7 Unique Local IPv6 (fc00..fdff)
    if ((b[0] & 0xfe) == 0xfc) return true;

    // fe80::/10 Link-Local IPv6 (fe80..febf)
    if (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) return true;

    return false;
  }

  /// 核心 HTTP 请求处理入口（跨平台可直调测试）
  Future<RemoteApiHttpResponse> handleHttpRequest(
    RemoteApiHttpRequest request,
  ) async {
    final sw = Stopwatch()..start();
    final method = request.method.toUpperCase();
    final path = _normalizePath(request.path);
    final remoteIp = request.remoteAddress;

    if (method == 'OPTIONS') {
      return RemoteApiHttpResponse.empty(204);
    }

    late RemoteApiHttpResponse response;
    String logSummary = '';
    bool allowed = true;

    try {
      // 1. 私网 IP 白名单防火墙拦截
      if (!isAllowedLanAddress(remoteIp)) {
        allowed = false;
        logSummary = '拦截非私网来源请求 ($remoteIp)';
        response = RemoteApiHttpResponse.json(403, {
          'ok': false,
          'error': 'forbidden_ip',
          'message': '仅允许本机 Loopback 与局域网私网段设备访问',
        });
      } else if (method == 'GET' && path == '/api/v1/health') {
        // 2. /api/v1/health 始终免密放行（通用发现契约）
        response = _handleHealth();
        logSummary = '服务健康探测与技能协议自描述';
      } else if (!_isAuthorized(request)) {
        // 3. 可选 Token 鉴权校验
        allowed = false;
        logSummary = '访问令牌校验失败 (401)';
        response = RemoteApiHttpResponse.json(401, {
          'ok': false,
          'error': 'unauthorized',
          'message': '缺少或无效的访问令牌，请在 Authorization: Bearer 或 X-Api-Token 中提供有效 Token',
        });
      } else {
        // 4. 分发轨道 A / 轨道 B 业务路由
        final routed = await _routeAuthenticatedRequest(method, path, request);
        response = routed.response;
        logSummary = routed.summary;
      }
    } catch (e) {
      response = RemoteApiHttpResponse.json(500, {
        'ok': false,
        'error': 'internal_error',
        'message': '接口执行异常: $e',
      });
      logSummary = '异常: $e';
    }

    sw.stop();
    _recordRequestLog(
      method: method,
      path: path,
      remoteIp: remoteIp,
      statusCode: response.statusCode,
      durationMs: sw.elapsedMilliseconds,
      summary: logSummary,
      allowed: allowed,
    );
    return response;
  }

  bool _isAuthorized(RemoteApiHttpRequest request) {
    if (!_authEnabled || _token.isEmpty) return true;

    final candidates = <String>[];
    final authHeader = request.headers['authorization'] ?? '';
    if (authHeader.isNotEmpty) {
      if (authHeader.toLowerCase().startsWith('bearer ')) {
        candidates.add(authHeader.substring(7).trim());
      } else {
        candidates.add(authHeader.trim());
      }
    }
    for (final key in const ['x-api-token', 'x-auth-token', 'x-token']) {
      final v = request.headers[key];
      if (v != null && v.trim().isNotEmpty) {
        candidates.add(v.trim());
      }
    }
    final queryToken = request.queryParameters['token'];
    if (queryToken != null && queryToken.trim().isNotEmpty) {
      candidates.add(queryToken.trim());
    }

    for (final candidate in candidates) {
      if (_constantTimeEquals(candidate, _token)) {
        return true;
      }
    }
    return false;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (int i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  Future<({RemoteApiHttpResponse response, String summary})>
      _routeAuthenticatedRequest(
    String method,
    String path,
    RemoteApiHttpRequest request,
  ) async {
    switch (path) {
      // --- 轨道 A：通用软件技能接入协议 v1.0 ---
      case '/api/v1/tools':
        if (method != 'GET') {
          return _methodNotAllowed('GET');
        }
        return (
          response: _handleToolsDiscovery(),
          summary: '返回 4 个高内聚技能工具定义',
        );

      case '/api/v1/tools/call':
        if (method != 'POST') {
          return _methodNotAllowed('POST');
        }
        final body = _decodeJsonMap(request);
        if (body == null) return _badJsonBody();
        return await _handleToolCall(body);

      // --- 轨道 B：超低延迟直连 REST ---
      case '/api/v1/status':
        if (method != 'GET') return _methodNotAllowed('GET');
        return await _handleStatus();

      case '/api/v1/play_query':
        if (method != 'POST') return _methodNotAllowed('POST');
        final body = _decodeJsonMap(request);
        if (body == null) return _badJsonBody();
        return await _handlePlayQuery(body);

      case '/api/v1/play_collection':
        if (method != 'POST') return _methodNotAllowed('POST');
        final body = _decodeJsonMap(request);
        if (body == null) return _badJsonBody();
        return await _handlePlayCollection(body);

      case '/api/v1/control':
        if (method != 'POST') return _methodNotAllowed('POST');
        final body = _decodeJsonMap(request);
        if (body == null) return _badJsonBody();
        return await _handleControl(body);

      case '/api/v1/duck':
        if (method != 'POST') return _methodNotAllowed('POST');
        final body = _decodeJsonMap(request);
        if (body == null) return _badJsonBody();
        return _handleDuck(body);

      case '/api/v1/playlists':
        if (method != 'GET') return _methodNotAllowed('GET');
        return _handlePlaylists(request.queryParameters);

      case '/api/v1/queue':
        if (method != 'GET') return _methodNotAllowed('GET');
        return _handleQueue(request.queryParameters);

      case '/api/v1/search':
        if (method != 'GET') return _methodNotAllowed('GET');
        return await _handleSearch(request.queryParameters);

      case '/api/v1/resolve':
        if (method != 'POST') return _methodNotAllowed('POST');
        final body = request.bodyBytes.isEmpty
            ? <String, dynamic>{}
            : _decodeJsonMap(request);
        if (body == null) return _badJsonBody();
        return await _handleResolve(body);

      default:
        return (
          response: RemoteApiHttpResponse.json(404, {
            'ok': false,
            'error': 'not_found',
            'message': '未找到接口路径: $path',
          }),
          summary: '未知路径 $path',
        );
    }
  }

  ({RemoteApiHttpResponse response, String summary}) _methodNotAllowed(
    String allowedMethod,
  ) {
    return (
      response: RemoteApiHttpResponse.json(
        405,
        {
          'ok': false,
          'error': 'method_not_allowed',
          'message': '该端点仅支持 $allowedMethod 方法',
        },
        extraHeaders: {'allow': allowedMethod},
      ),
      summary: '请求方法不支持 (期望 $allowedMethod)',
    );
  }

  ({RemoteApiHttpResponse response, String summary}) _badJsonBody() {
    return (
      response: RemoteApiHttpResponse.json(400, {
        'ok': false,
        'error': 'invalid_json',
        'message': '请求体必须是有效的 JSON 对象',
      }),
      summary: '无效 JSON 请求体',
    );
  }

  // ===========================================================================
  // 轨道 A：通用软件技能接入协议 v1.0 (generic-skill-v1)
  // ===========================================================================

  RemoteApiHttpResponse _handleHealth() {
    return RemoteApiHttpResponse.json(200, {
      'status': 'ok',
      'protocol': 'generic-skill-v1',
      'app_id': 'mellow_music',
      'app_name': '润音音乐播放器',
      'app_aliases': const ['润音', '音乐', '播放器'],
      'app_description':
          '跨平台高保真音乐播放器，支持点歌播放、场景电台与个人歌单点播、播放进度与音量控制、实时歌词查询、均衡器音效调校与语音音量闪避（Ducking）。',
      'version': VersionCheckService.instance.currentVersionName,
      'platform': currentPlatformName,
      'auth_required': _authEnabled && _token.isNotEmpty,
      'tools_endpoint': '/api/v1/tools',
      'call_endpoint': '/api/v1/tools/call',
    });
  }

  RemoteApiHttpResponse _handleToolsDiscovery() {
    final player = _player;
    final playlistNames = player == null
        ? const <String>[]
        : player.importedPlaylists
            .map((p) => p.title.trim())
            .where((t) => t.isNotEmpty)
            .toList();
    final playlistPromptHint = playlistNames.isEmpty
        ? '当前暂无自建或导入歌单'
        : '当前可用歌单：[${playlistNames.join("、")}]';

    final scenarioNames = ScenarioPlaylistService.presetScenarios
        .map((s) => s.title)
        .toList();
    final scenarioHint = '内置场景：[${scenarioNames.join("、")}]';
    final eqPresetHint =
        EqualizerPreset.values.map((e) => '${e.name}(${e.label})').join('、');

    final tools = [
      {
        'name': 'music_play',
        'description':
            '点播单曲、个人歌单、场景氛围歌单、每日推荐、我喜欢的红心歌曲、本地音乐或官方排行榜。$playlistPromptHint。$scenarioHint。',
        'parameters': {
          'type': 'object',
          'properties': {
            'type': {
              'type': 'string',
              'enum': [
                'track',
                'playlist',
                'scenario',
                'daily',
                'favorites',
                'local',
                'toplist',
                'radio',
              ],
              'description':
                  '播放目标类型：track(搜歌单曲，默认)、playlist(个人/导入歌单)、scenario(场景氛围歌单)、daily(每日推荐)、favorites(我喜欢的音乐)、local(本地曲库)、toplist(官方排行榜)、radio(助眠/电台)。',
            },
            'query': {
              'type': 'string',
              'description':
                  '检索词或目标名称（如“周杰伦 稻香”、歌单名或场景名）。$playlistPromptHint；$scenarioHint。',
            },
            'index': {
              'type': 'integer',
              'description': '从匹配列表第几首开始播放（从 0 开始，默认 0）。',
            },
            'append': {
              'type': 'boolean',
              'description': '是否仅追加到当前播放队列而不打断当前曲目（仅 type=track 时生效，默认 false）。',
            },
            'shuffle': {
              'type': 'boolean',
              'description': '是否启用随机漫游模式播放该集合（默认 false）。',
            },
          },
          'required': ['type'],
        },
      },
      {
        'name': 'music_control',
        'description':
            '控制播放器状态、切歌、进度跳转、音量调节、循环模式、红心收藏、播完当前停/睡眠定时、均衡器音效开关预设及桌面悬浮歌词。',
        'parameters': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': supportedControlActions,
              'description':
                  '控歌动作词条（共 17 种）：play(播放), pause(暂停), toggle(播停切换), next(下一首), prev(上一首), seek(跳至指定秒数或mm:ss), seek_relative(相对快进/快退秒数), volume_set(设置音量0~100或0~1), volume_up(音量升高), volume_down(音量降低), mute_toggle(静音切换), playback_mode(切换或指定sequence/singleLoop/shuffle), favorite_toggle(红心收藏切换), sleep_stop_after_current(播完当前停/取消定时), equalizer_toggle(均衡器开关), equalizer_preset(切换音效预设：$eqPresetHint), floating_lyric(桌面悬浮歌词开关/锁定/字号)。',
            },
            'value': {
              'description':
                  '动作附带值：seek 秒数、seek_relative 偏移秒数、volume_set 音量值、playback_mode 目标模式、equalizer_preset 预设名、floating_lyric 字号(normal/large/xlarge)。',
            },
            'enabled': {
              'type': 'boolean',
              'description': '显式设置开关状态（用于 equalizer_toggle、floating_lyric 等）。',
            },
            'locked': {
              'type': 'boolean',
              'description': '显式设置桌面悬浮歌词鼠标穿透锁定状态（用于 floating_lyric）。',
            },
            'cancel': {
              'type': 'boolean',
              'description': '是否取消睡眠定时/播完当前停（用于 sleep_stop_after_current）。',
            },
          },
          'required': ['action'],
        },
      },
      {
        'name': 'music_query',
        'description':
            '查询当前正在播放的歌曲与实时歌词、播放队列、所有个人歌单与内置场景、红心收藏、本地曲库，或发起全网搜歌与直链解析。$playlistPromptHint。$scenarioHint。',
        'parameters': {
          'type': 'object',
          'properties': {
            'target': {
              'type': 'string',
              'enum': [
                'status',
                'lyrics',
                'queue',
                'playlists',
                'favorites',
                'local',
                'scenarios',
                'search',
                'resolve',
              ],
              'description':
                  '查询目标：status(综合播控与当前曲目状态)、lyrics(当前及下一句歌词)、queue(待播队列)、playlists(全部个人歌单与场景列表)、favorites(我喜欢的音乐)、local(本地曲库)、scenarios(内置场景枚举)、search(搜歌)、resolve(解析音频流)。',
            },
            'query': {
              'type': 'string',
              'description': '当 target=search 或 resolve 时的歌曲名/关键词。',
            },
            'limit': {
              'type': 'integer',
              'description': '返回条目上限（默认 20）。',
            },
          },
          'required': ['target'],
        },
      },
      {
        'name': 'music_playlist_manage',
        'description':
            '管理个人自建/导入歌单与红心收藏，支持新建歌单、删除、重命名、收藏/取消收藏当前歌曲、将歌曲加入或移出指定歌单、导出我喜欢的音乐。$playlistPromptHint。',
        'parameters': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': [
                'create',
                'delete',
                'rename',
                'add_track',
                'remove_track',
                'favorite',
                'unfavorite',
                'export_favorites',
              ],
              'description': '歌单管理操作类型。',
            },
            'playlist': {
              'type': 'string',
              'description': '目标歌单名称或 ID。$playlistPromptHint。',
            },
            'new_name': {
              'type': 'string',
              'description': '创建、重命名或导出歌单的新名称。',
            },
            'track_query': {
              'type': 'string',
              'description': '目标歌曲 ID 或名称；留空默认操作当前正在播放的歌曲。',
            },
          },
          'required': ['action'],
        },
      },
    ];

    return RemoteApiHttpResponse.json(200, {
      'protocol': 'generic-skill-v1',
      'app_id': 'mellow_music',
      'app_name': '润音音乐播放器',
      'available_playlists': playlistNames,
      'preset_scenarios': scenarioNames,
      'tools': tools,
    });
  }

  Future<({RemoteApiHttpResponse response, String summary})> _handleToolCall(
    Map<String, dynamic> body,
  ) async {
    final toolName =
        (body['name'] ?? body['tool'] ?? '').toString().trim();
    if (toolName.isEmpty) {
      return (
        response: RemoteApiHttpResponse.json(400, {
          'ok': false,
          'direct_speak': true,
          'speech': '调用失败，未提供工具名称',
          'error': 'missing_tool_name',
          'data': null,
        }),
        summary: 'tools/call 缺少工具名',
      );
    }

    Map<String, dynamic> args = {};
    final rawArgs = body['arguments'] ?? body['args'] ?? body['params'];
    if (rawArgs is Map<String, dynamic>) {
      args = rawArgs;
    } else if (rawArgs is Map) {
      args = Map<String, dynamic>.from(rawArgs);
    } else if (rawArgs is String && rawArgs.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawArgs);
        if (decoded is Map) {
          args = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    switch (toolName) {
      case 'music_play':
        return await _executeToolMusicPlay(args);
      case 'music_control':
        return await _executeToolMusicControl(args);
      case 'music_query':
        return await _executeToolMusicQuery(args);
      case 'music_playlist_manage':
        return await _executeToolPlaylistManage(args);
      default:
        return (
          response: RemoteApiHttpResponse.json(404, {
            'ok': false,
            'direct_speak': true,
            'speech': '不支持的工具名称：$toolName',
            'error': 'unknown_tool',
            'data': {'tool': toolName},
          }),
          summary: 'tools/call 未知工具 $toolName',
        );
    }
  }

  Future<({RemoteApiHttpResponse response, String summary})>
      _executeToolMusicPlay(Map<String, dynamic> args) async {
    final type = (args['type'] ?? 'track').toString().trim().toLowerCase();
    final query = (args['query'] ?? '').toString().trim();

    if (type == 'track' || type == 'song') {
      final result = await _performPlayQuery({
        'query': query,
        if (args.containsKey('index')) 'index': args['index'],
        if (args.containsKey('append')) 'append': args['append'],
      });
      return (
        response: RemoteApiHttpResponse.json(200, {
          'ok': result.ok,
          'direct_speak': true,
          'speech': result.speech,
          'data': result.data,
        }),
        summary: 'tool:music_play(track) $query',
      );
    }

    final result = await _performPlayCollection({
      'type': type,
      'name': query,
      'query': query,
      if (args.containsKey('index')) 'index': args['index'],
      if (args.containsKey('shuffle')) 'shuffle': args['shuffle'],
    });
    return (
      response: RemoteApiHttpResponse.json(200, {
        'ok': result.ok,
        'direct_speak': true,
        'speech': result.speech,
        'data': result.data,
      }),
      summary: 'tool:music_play($type) $query',
    );
  }

  Future<({RemoteApiHttpResponse response, String summary})>
      _executeToolMusicControl(Map<String, dynamic> args) async {
    final result = await _performControl(args);
    return (
      response: RemoteApiHttpResponse.json(200, {
        'ok': result.ok,
        'direct_speak': true,
        'speech': result.speech,
        'data': result.data,
      }),
      summary: 'tool:music_control(${args['action'] ?? ''})',
    );
  }

  Future<({RemoteApiHttpResponse response, String summary})>
      _executeToolMusicQuery(Map<String, dynamic> args) async {
    final target = (args['target'] ?? 'status').toString().trim().toLowerCase();
    final query = (args['query'] ?? '').toString().trim();
    final limit = _asInt(args['limit']) ?? 20;

    final player = _player;
    if (player == null &&
        target != 'scenarios' &&
        target != 'search' &&
        target != 'resolve') {
      return (
        response: RemoteApiHttpResponse.json(200, {
          'ok': false,
          'direct_speak': true,
          'speech': '播放器服务尚未就绪',
          'data': null,
        }),
        summary: 'tool:music_query 播放器未绑定',
      );
    }

    switch (target) {
      case 'status':
        final status = _buildStatusPayload(player!);
        final track = player.currentTrack;
        final speech = track == null
            ? '当前播放列表为空，暂未播放歌曲'
            : '${player.isPlaying ? "正在播放" : "已暂停"}《${track.title}》，歌手 ${track.artist}';
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': speech,
            'data': status,
          }),
          summary: 'tool:music_query(status)',
        );

      case 'lyrics':
        final snap = _extractLyricSnapshot(player!);
        final track = player.currentTrack;
        final speech = track == null
            ? '当前没有正在播放的歌曲'
            : (snap.currentLine.isNotEmpty
                ? '《${track.title}》当前唱到：${snap.currentLine}'
                : '《${track.title}》暂无实时滚动歌词');
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': speech,
            'data': {
              'track': track != null ? _trackToJson(track) : null,
              'lyric_line': snap.currentLine,
              'next_lyric_line': snap.nextLine,
              'lyric_translation': snap.translation,
              'lyric_index': snap.index,
              'has_lyrics': snap.hasLyrics,
              'lyrics_count': track?.lyrics.length ?? 0,
            },
          }),
          summary: 'tool:music_query(lyrics)',
        );

      case 'queue':
        final qData = _buildQueuePayload(player!, {'limit': '$limit'});
        final speech = '当前播放队列共有 ${player.playlist.length} 首歌曲';
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': speech,
            'data': qData,
          }),
          summary: 'tool:music_query(queue)',
        );

      case 'playlists':
        final pData = _buildPlaylistsPayload(player!);
        final count = player.importedPlaylists.length;
        final names = player.importedPlaylists.map((p) => p.title).take(5).join('、');
        final speech = count == 0
            ? '当前共有 0 个个人歌单，另外内置了 ${ScenarioPlaylistService.presetScenarios.length} 个场景歌单'
            : '共有 $count 个个人歌单：$names';
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': speech,
            'data': pData,
          }),
          summary: 'tool:music_query(playlists)',
        );

      case 'favorites':
        final favs = player!.favoriteTracks.take(limit).toList();
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': '我喜欢的音乐共有 ${player.favoriteIds.length} 首歌曲',
            'data': {
              'total': player.favoriteIds.length,
              'tracks': favs
                  .map((t) => _trackToJson(t, isFavoriteOverride: true))
                  .toList(),
            },
          }),
          summary: 'tool:music_query(favorites)',
        );

      case 'local':
        final locals = player!.localTracks.take(limit).toList();
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': '本地曲库共有 ${player.localTracks.length} 首音乐',
            'data': {
              'total': player.localTracks.length,
              'tracks': locals.map((t) => _trackToJson(t)).toList(),
            },
          }),
          summary: 'tool:music_query(local)',
        );

      case 'scenarios':
        final scenarios = ScenarioPlaylistService.presetScenarios
            .map((s) => {
                  'id': s.id,
                  'title': s.title,
                  'description': s.description,
                  'keywords': s.keywords,
                })
            .toList();
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech':
                '支持 ${scenarios.length} 个内置场景：${ScenarioPlaylistService.presetScenarios.take(6).map((s) => s.title).join("、")} 等',
            'data': {'scenarios': scenarios},
          }),
          summary: 'tool:music_query(scenarios)',
        );

      case 'search':
        final searchData = await _performSearch({
          'q': query,
          'limit': '$limit',
          'type': 'track',
        });
        final tracks = (searchData['tracks'] as List?) ?? const [];
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': searchData['ok'] == true,
            'direct_speak': true,
            'speech': tracks.isEmpty
                ? '没有找到与“$query”相关的歌曲'
                : '为您找到 ${tracks.length} 首相关歌曲，首条是《${tracks.first['title']}》',
            'data': searchData,
          }),
          summary: 'tool:music_query(search) $query',
        );

      case 'resolve':
        final resolveData = await _performResolve({'query': query, 'title': query});
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': resolveData['ok'] == true,
            'direct_speak': true,
            'speech': resolveData['ok'] == true
                ? '已成功解析音频播放直链'
                : (resolveData['message'] ?? '未能解析出可用音频直链'),
            'data': resolveData,
          }),
          summary: 'tool:music_query(resolve) $query',
        );

      default:
        return (
          response: RemoteApiHttpResponse.json(400, {
            'ok': false,
            'direct_speak': true,
            'speech': '不支持的查询目标：$target',
            'data': null,
          }),
          summary: 'tool:music_query 未知目标 $target',
        );
    }
  }

  Future<({RemoteApiHttpResponse response, String summary})>
      _executeToolPlaylistManage(Map<String, dynamic> args) async {
    final player = _player;
    if (player == null) {
      return (
        response: RemoteApiHttpResponse.json(200, {
          'ok': false,
          'direct_speak': true,
          'speech': '播放器尚未初始化，暂时无法管理歌单',
          'data': null,
        }),
        summary: 'tool:music_playlist_manage 播放器未绑定',
      );
    }

    final action = (args['action'] ?? '').toString().trim().toLowerCase();
    final playlistQuery = (args['playlist'] ?? '').toString().trim();
    final newName = (args['new_name'] ?? '').toString().trim();
    final trackQuery = (args['track_query'] ?? '').toString().trim();

    switch (action) {
      case 'create':
        final title = newName.isNotEmpty
            ? newName
            : (playlistQuery.isNotEmpty ? playlistQuery : '语音新建歌单');
        final created = player.createCustomPlaylist(title);
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': '已为您创建歌单《${created.title}》',
            'data': _playlistToJson(created),
          }),
          summary: 'tool:playlist create ${created.title}',
        );

      case 'delete':
        final targetPl = _findImportedPlaylist(player, playlistQuery);
        if (targetPl == null) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': '未找到名为“$playlistQuery”的歌单',
              'data': null,
            }),
            summary: 'tool:playlist delete 未找到 $playlistQuery',
          );
        }
        final ok = player.deletePlaylist(targetPl.id);
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': ok,
            'direct_speak': true,
            'speech': ok ? '已删除歌单《${targetPl.title}》' : '删除歌单失败',
            'data': {'deleted_id': targetPl.id, 'title': targetPl.title},
          }),
          summary: 'tool:playlist delete ${targetPl.title}',
        );

      case 'rename':
        final targetPl = _findImportedPlaylist(player, playlistQuery);
        if (targetPl == null || newName.isEmpty) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': targetPl == null ? '未找到目标歌单' : '请提供新的歌单名称',
              'data': null,
            }),
            summary: 'tool:playlist rename 参数无效',
          );
        }
        final ok = player.renamePlaylist(targetPl.id, newName);
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': ok,
            'direct_speak': true,
            'speech': ok ? '已将歌单重命名为《$newName》' : '歌单重命名失败',
            'data': {'id': targetPl.id, 'title': newName},
          }),
          summary: 'tool:playlist rename ${targetPl.title} -> $newName',
        );

      case 'add_track':
        final targetPl = _findImportedPlaylist(player, playlistQuery);
        if (targetPl == null) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': '未找到歌单“$playlistQuery”',
              'data': null,
            }),
            summary: 'tool:playlist add_track 未找到歌单',
          );
        }
        final targetTrack = _resolveTargetTrackInLocalPools(player, trackQuery);
        if (targetTrack == null) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': '当前没有可添加的歌曲',
              'data': null,
            }),
            summary: 'tool:playlist add_track 无目标歌曲',
          );
        }
        final added = player.addTrackToPlaylist(targetPl.id, targetTrack);
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': added
                ? '已将《${targetTrack.title}》加入歌单《${targetPl.title}》'
                : '《${targetTrack.title}》已在歌单《${targetPl.title}》中',
            'data': {
              'added': added,
              'playlist_id': targetPl.id,
              'track': _trackToJson(targetTrack),
            },
          }),
          summary: 'tool:playlist add_track ${targetTrack.title}',
        );

      case 'remove_track':
        final targetPl = _findImportedPlaylist(player, playlistQuery);
        if (targetPl == null) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': '未找到歌单“$playlistQuery”',
              'data': null,
            }),
            summary: 'tool:playlist remove_track 未找到歌单',
          );
        }
        final targetTrack = _resolveTargetTrackInLocalPools(
          player,
          trackQuery,
          playlistFallback: targetPl,
        );
        if (targetTrack == null) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': '未找到需要移出的歌曲',
              'data': null,
            }),
            summary: 'tool:playlist remove_track 无目标歌曲',
          );
        }
        final removed =
            player.removeTrackFromPlaylist(targetPl.id, targetTrack.id);
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': removed,
            'direct_speak': true,
            'speech': removed
                ? '已将《${targetTrack.title}》从歌单《${targetPl.title}》移出'
                : '移出失败',
            'data': {
              'removed': removed,
              'playlist_id': targetPl.id,
              'track_id': targetTrack.id,
            },
          }),
          summary: 'tool:playlist remove_track ${targetTrack.title}',
        );

      case 'favorite':
      case 'unfavorite':
        final targetTrack = _resolveTargetTrackInLocalPools(player, trackQuery);
        if (targetTrack == null) {
          return (
            response: RemoteApiHttpResponse.json(200, {
              'ok': false,
              'direct_speak': true,
              'speech': '当前没有可操作的歌曲',
              'data': null,
            }),
            summary: 'tool:playlist $action 无歌曲',
          );
        }
        final wantFav = action == 'favorite';
        final curFav = player.isFavorite(targetTrack.id);
        if (curFav != wantFav) {
          player.toggleFavorite(targetTrack.id, targetTrack);
        }
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': true,
            'direct_speak': true,
            'speech': wantFav
                ? '已红心收藏《${targetTrack.title}》'
                : '已取消收藏《${targetTrack.title}》',
            'data': {
              'track': _trackToJson(targetTrack, isFavoriteOverride: wantFav),
              'is_favorite': wantFav,
            },
          }),
          summary: 'tool:playlist $action ${targetTrack.title}',
        );

      case 'export_favorites':
        final exportTitle =
            newName.isNotEmpty ? newName : (playlistQuery.isNotEmpty ? playlistQuery : '我喜欢的音乐精选');
        final exported = player.exportFavoritesToPlaylist(exportTitle);
        return (
          response: RemoteApiHttpResponse.json(200, {
            'ok': exported != null,
            'direct_speak': true,
            'speech': exported != null
                ? '已将我喜欢的音乐导出为歌单《${exported.title}》，共 ${exported.trackCount} 首'
                : '导出收藏歌单失败',
            'data': exported != null ? _playlistToJson(exported) : null,
          }),
          summary: 'tool:playlist export_favorites $exportTitle',
        );

      default:
        return (
          response: RemoteApiHttpResponse.json(400, {
            'ok': false,
            'direct_speak': true,
            'speech': '不支持的歌单管理动作：$action',
            'data': null,
          }),
          summary: 'tool:playlist 未知动作 $action',
        );
    }
  }

  // ===========================================================================
  // 轨道 B：超低延迟直连 REST 实现
  // ===========================================================================

  Future<({RemoteApiHttpResponse response, String summary})> _handleStatus() async {
    final player = _player;
    if (player == null) {
      return (
        response: RemoteApiHttpResponse.json(503, {
          'ok': false,
          'error': 'player_not_ready',
          'message': '播放器核心尚未挂载',
        }),
        summary: 'GET status 播放器未挂载',
      );
    }
    final payload = _buildStatusPayload(player);
    return (
      response: RemoteApiHttpResponse.json(200, payload),
      summary: player.currentTrack == null
          ? '状态: 空闲'
          : '状态: ${player.isPlaying ? "播放中" : "已暂停"} 《${player.currentTrack!.title}》',
    );
  }

  Map<String, dynamic> _buildStatusPayload(AudioPlayerService player) {
    final track = player.currentTrack;
    final durMs = player.duration.inMilliseconds;
    final posMs = player.position.inMilliseconds;
    final progress = durMs > 0 ? (posMs / durMs).clamp(0.0, 1.0) : 0.0;
    final lyricSnap = _extractLyricSnapshot(player);
    final eq = EqualizerManager.instance;
    final fl = DesktopFloatingLyricService.instance;

    return {
      'ok': true,
      'is_playing': player.isPlaying,
      'is_loading': player.isLoadingTrack,
      'volume': double.parse(player.volume.toStringAsFixed(4)),
      'volume_percent': (player.volume * 100).round(),
      'is_muted': player.volume <= 0.001,
      'is_ducking': _isDucking,
      'duck_original_volume': _duckOriginalVolume,
      'duck_expires_at': _duckExpiresAt?.toIso8601String(),
      'playback_mode': player.playbackMode.name,
      'playback_mode_label': player.playbackMode.label,
      'position_ms': posMs,
      'duration_ms': durMs,
      'progress': double.parse(progress.toStringAsFixed(4)),
      'actual_quality': player.actualQualityLabel,
      'sleep_timer_seconds': player.sleepTimerRemainingSeconds,
      'pause_after_current': player.pauseAfterCurrent,
      'queue_count': player.playlist.length,
      'current_index': player.currentIndex,
      'current_track': track != null
          ? _trackToJson(
              track,
              isFavoriteOverride: player.isFavorite(track.id),
              isCurrent: true,
            )
          : null,
      'lyric_line': lyricSnap.currentLine,
      'next_lyric_line': lyricSnap.nextLine,
      'lyric_translation': lyricSnap.translation,
      'lyric_index': lyricSnap.index,
      'has_lyrics': lyricSnap.hasLyrics,
      'equalizer': {
        'enabled': eq.isEnabled,
        'preset': eq.currentPreset.name,
        'preset_label': eq.currentPreset.label,
        'bass_boost': eq.bassBoostStrength,
        'spatializer': eq.spatializerStrength,
      },
      'floating_lyric': {
        'enabled': fl.isEnabled,
        'locked': fl.isLocked,
        'always_on_top': fl.isAlwaysOnTop,
        'font_size_level': fl.fontSizeLevel,
      },
    };
  }

  Future<({RemoteApiHttpResponse response, String summary})> _handlePlayQuery(
    Map<String, dynamic> body,
  ) async {
    final result = await _performPlayQuery(body);
    return (
      response: RemoteApiHttpResponse.json(
        result.ok ? 200 : 404,
        {
          'ok': result.ok,
          'speech': result.speech,
          if (!result.ok) 'error': result.error ?? 'not_found',
          ...?result.data,
        },
      ),
      summary: '点播: ${body['query'] ?? body['title'] ?? ''} (${result.ok ? "成功" : "未命中"})',
    );
  }

  Future<({bool ok, String speech, String? error, Map<String, dynamic>? data})>
      _performPlayQuery(Map<String, dynamic> body) async {
    final player = _player;
    if (player == null) {
      return (
        ok: false,
        speech: '播放器尚未就绪',
        error: 'player_not_ready',
        data: null,
      );
    }

    final rawQuery = (body['query'] ?? '').toString().trim();
    final titlePart = (body['title'] ?? '').toString().trim();
    final artistPart = (body['artist'] ?? '').toString().trim();
    final query = rawQuery.isNotEmpty
        ? rawQuery
        : '$titlePart $artistPart'.trim();
    if (query.isEmpty) {
      return (
        ok: false,
        speech: '请告诉我您想听的歌名或歌手名',
        error: 'empty_query',
        data: null,
      );
    }

    final localOnly = body['local_only'] == true;
    final append = body['append'] == true;
    final requestedIndex = _asInt(body['index']) ?? 0;

    final candidates = <Track>[];
    final seenIds = <String>{};

    void addUnique(Track t) {
      if (seenIds.add(t.id)) {
        candidates.add(t);
      }
    }

    // 1. 本地曲库与个人收藏精准前置匹配
    final localMatches = _filterTracksByQuery(player.localTracks, query);
    for (final t in localMatches) {
      addUnique(t);
    }

    // 2. 在线多源检索（非仅本地模式）
    if (!localOnly) {
      try {
        final searchFn = _adapters.searchTracks ??
            ((String q, {int page = 1, int limit = 20}) =>
                OnlineMusicService.searchOnlineTracks(q,
                    page: page, limit: limit));
        final onlineResults = await searchFn(query, page: 1, limit: 20)
            .timeout(const Duration(seconds: 6));
        for (final t in _rankOnlineQueryMatches(onlineResults, query)) {
          addUnique(t);
        }
      } catch (_) {}

      // 3. 若在线未命中，兜底匹配当前队列、红心收藏与已知曲库
      if (candidates.isEmpty) {
        for (final t in _filterTracksByQuery(player.favoriteTracks, query)) {
          addUnique(t);
        }
        for (final t in _filterTracksByQuery(player.playlist, query)) {
          addUnique(t);
        }
        for (final t in _filterTracksByQuery(getAllKnownTracks(), query)) {
          addUnique(t);
        }
      }
    }

    if (candidates.isEmpty) {
      return (
        ok: false,
        speech: '抱歉，没有找到与“$query”匹配的歌曲',
        error: 'track_not_found',
        data: {'query': query, 'matched_count': 0},
      );
    }

    final safeIdx = requestedIndex.clamp(0, candidates.length - 1);
    final chosen = candidates[safeIdx];

    if (append) {
      player.addToQueue(chosen);
      return (
        ok: true,
        speech: '已将《${chosen.title}》加入播放队列',
        error: null,
        data: {
          'action': 'appended',
          'query': query,
          'matched_count': candidates.length,
          'track': _trackToJson(chosen),
        },
      );
    }

    player.playPlaylist(candidates, startIndex: safeIdx);
    return (
      ok: true,
      speech: '正在为您播放 ${chosen.artist} 的《${chosen.title}》',
      error: null,
      data: {
        'action': 'playing',
        'query': query,
        'matched_count': candidates.length,
        'track': _trackToJson(chosen, isCurrent: true),
      },
    );
  }

  Future<({RemoteApiHttpResponse response, String summary})>
      _handlePlayCollection(Map<String, dynamic> body) async {
    final result = await _performPlayCollection(body);
    return (
      response: RemoteApiHttpResponse.json(
        result.ok ? 200 : 404,
        {
          'ok': result.ok,
          'speech': result.speech,
          if (!result.ok) 'error': result.error ?? 'collection_not_found',
          ...?result.data,
        },
      ),
      summary: '合集播放: ${body['type'] ?? 'auto'} ${body['name'] ?? body['query'] ?? ''}',
    );
  }

  Future<({bool ok, String speech, String? error, Map<String, dynamic>? data})>
      _performPlayCollection(Map<String, dynamic> body) async {
    final player = _player;
    if (player == null) {
      return (
        ok: false,
        speech: '播放器尚未就绪',
        error: 'player_not_ready',
        data: null,
      );
    }

    var type = (body['type'] ?? 'auto').toString().trim().toLowerCase();
    final name = (body['name'] ?? body['query'] ?? body['id'] ?? '')
        .toString()
        .trim();
    final startIdx = _asInt(body['index']) ?? 0;
    final shuffle = body['shuffle'] == true;

    // 当 type == auto 时根据关键词智能识别目标集合类型
    if (type == 'auto' || type.isEmpty) {
      type = _inferCollectionType(player, name);
    }

    List<Track> tracks = const [];
    String collectionTitle = name;

    switch (type) {
      case 'favorites':
      case 'favorite':
        collectionTitle = '我喜欢的音乐';
        tracks = player.favoriteTracks;
        break;

      case 'local':
        collectionTitle = '本地音乐';
        tracks = name.isEmpty
            ? player.localTracks
            : _filterTracksByQuery(player.localTracks, name);
        if (tracks.isEmpty && name.isNotEmpty) {
          tracks = player.localTracks;
        }
        break;

      case 'daily':
        collectionTitle = '每日推荐';
        final dailyFn = _adapters.getDailyRecommendTracks ??
            (({int limit = 30}) =>
                DailyRecommendService.instance.getDailyRecommendTracksAsync(
                  limit: limit,
                ));
        try {
          tracks = await dailyFn(limit: 30).timeout(const Duration(seconds: 6));
        } catch (_) {
          tracks = DailyRecommendService.instance.getDailyRecommendTracks();
        }
        break;

      case 'playlist':
        final matchedLocal = _findImportedPlaylist(player, name);
        if (matchedLocal != null && matchedLocal.tracks.isNotEmpty) {
          collectionTitle = matchedLocal.title;
          tracks = matchedLocal.tracks;
        } else if (name.isNotEmpty) {
          try {
            final searchPlFn = _adapters.searchPlaylists ??
                ((String q, {int limit = 10, int page = 1}) =>
                    OnlineMusicService.searchOnlinePlaylists(q,
                        limit: limit, page: page));
            final onlinePls = await searchPlFn(name, limit: 5, page: 1)
                .timeout(const Duration(seconds: 6));
            if (onlinePls.isNotEmpty) {
              var chosenPl = onlinePls.first;
              if (chosenPl.tracks.isEmpty && chosenPl.id.isNotEmpty) {
                final importFn = _adapters.importPlaylist ??
                    ((String id) =>
                        OnlineMusicService.importNeteasePlaylist(id));
                final detailed = await importFn(chosenPl.id)
                    .timeout(const Duration(seconds: 6));
                if (detailed != null && detailed.tracks.isNotEmpty) {
                  chosenPl = detailed;
                }
              }
              collectionTitle = chosenPl.title;
              tracks = chosenPl.tracks;
            }
          } catch (_) {}
        }
        break;

      case 'scenario':
        final matchedScenario = _matchPresetScenario(name);
        final keyword = matchedScenario?.primaryKeyword ??
            (name.isNotEmpty ? name : '深度专注');
        collectionTitle = matchedScenario?.title ?? keyword;
        final searchScenarioFn = _adapters.searchScenarioPlaylists ??
            ((String kw,
                    {int limit = 10,
                    int page = 1,
                    bool forceRefresh = false,
                    bool recordHistory = false}) =>
                ScenarioPlaylistService.instance.searchScenarioPlaylists(
                  kw,
                  limit: limit,
                  page: page,
                  forceRefresh: forceRefresh,
                  recordHistory: false,
                ));
        final scenarioPls = await searchScenarioFn(
          keyword,
          limit: 10,
          page: 1,
          forceRefresh: false,
          recordHistory: false,
        );
        if (scenarioPls.isNotEmpty) {
          var chosen = scenarioPls.first;
          if (chosen.tracks.isEmpty && chosen.id.isNotEmpty) {
            final detailFn = _adapters.getScenarioPlaylistDetail ??
                ((String pid) => ScenarioPlaylistService.instance
                    .getScenarioPlaylistDetail(pid));
            final detailed = await detailFn(chosen.id);
            if (detailed != null && detailed.tracks.isNotEmpty) {
              chosen = detailed;
            }
          }
          if (matchedScenario == null && chosen.title.isNotEmpty) {
            collectionTitle = chosen.title;
          }
          tracks = chosen.tracks;
        }
        break;

      case 'toplist':
        final chartName = name.isEmpty ? '热歌榜' : name;
        collectionTitle = chartName;
        final toplistFn = _adapters.fetchToplistTracks ??
            ((String chart, {int? limit}) =>
                OnlineMusicService.fetchToplistTracks(chart, limit: limit));
        try {
          tracks =
              await toplistFn(chartName, limit: 30).timeout(const Duration(seconds: 6));
        } catch (_) {}
        break;

      case 'radio':
        final matchedStation = _matchRadioStation(name);
        if (matchedStation != null) {
          collectionTitle = matchedStation.title;
          tracks = [matchedStation.track];
        }
        break;
    }

    if (tracks.isEmpty) {
      return (
        ok: false,
        speech: '没有找到可播放的“$collectionTitle”曲目',
        error: 'empty_collection',
        data: {'type': type, 'collection': collectionTitle},
      );
    }

    final safeIdx = startIdx.clamp(0, tracks.length - 1);
    player.playPlaylist(tracks, startIndex: safeIdx);
    if (shuffle) {
      player.setPlaybackMode(PlaybackMode.shuffle);
    }

    return (
      ok: true,
      speech: '已为您播放$collectionTitle，共 ${tracks.length} 首歌曲',
      error: null,
      data: {
        'type': type,
        'collection': collectionTitle,
        'track_count': tracks.length,
        'current_track':
            _trackToJson(tracks[safeIdx], isCurrent: true),
      },
    );
  }

  Future<({RemoteApiHttpResponse response, String summary})> _handleControl(
    Map<String, dynamic> body,
  ) async {
    final result = await _performControl(body);
    return (
      response: RemoteApiHttpResponse.json(
        result.ok ? 200 : 400,
        {
          'ok': result.ok,
          'speech': result.speech,
          if (!result.ok) 'error': result.error ?? 'control_failed',
          ...?result.data,
        },
      ),
      summary: '控歌: ${body['action'] ?? ''} -> ${result.ok ? "成功" : "失败"}',
    );
  }

  Future<({bool ok, String speech, String? error, Map<String, dynamic>? data})>
      _performControl(Map<String, dynamic> body) async {
    final player = _player;
    final rawAction = (body['action'] ?? '').toString().trim().toLowerCase();
    if (rawAction.isEmpty) {
      return (
        ok: false,
        speech: '请指定要执行的控歌动作',
        error: 'missing_action',
        data: null,
      );
    }

    final normalized = _normalizeControlAction(rawAction, body);
    final action = normalized.action;
    final params = normalized.params;

    if (player == null &&
        action != 'equalizer_toggle' &&
        action != 'equalizer_preset' &&
        action != 'floating_lyric') {
      return (
        ok: false,
        speech: '播放器尚未挂载，无法执行播控操作',
        error: 'player_not_ready',
        data: null,
      );
    }

    switch (action) {
      case 'play':
        player!.play();
        final t = player.currentTrack;
        return (
          ok: true,
          speech: t == null ? '当前队列为空' : '已继续播放《${t.title}》',
          error: null,
          data: {'action': 'play', 'is_playing': player.isPlaying},
        );

      case 'pause':
        player!.pause();
        return (
          ok: true,
          speech: '已暂停播放',
          error: null,
          data: {'action': 'pause', 'is_playing': player.isPlaying},
        );

      case 'toggle':
        player!.togglePlay();
        return (
          ok: true,
          speech: player.isPlaying ? '已恢复播放' : '已暂停播放',
          error: null,
          data: {'action': 'toggle', 'is_playing': player.isPlaying},
        );

      case 'next':
        if (player!.playlist.isEmpty) {
          return (
            ok: false,
            speech: '当前播放队列为空，无法切换下一首',
            error: 'empty_queue',
            data: null,
          );
        }
        player.next();
        final t = player.currentTrack;
        return (
          ok: true,
          speech: t != null ? '已切换到下一首《${t.title}》' : '已切换下一首',
          error: null,
          data: {
            'action': 'next',
            'current_index': player.currentIndex,
            'current_track': t != null ? _trackToJson(t, isCurrent: true) : null,
          },
        );

      case 'prev':
        if (player!.playlist.isEmpty) {
          return (
            ok: false,
            speech: '当前播放队列为空，无法切换上一首',
            error: 'empty_queue',
            data: null,
          );
        }
        if (params['force'] == true && player.position.inSeconds > 3) {
          player.seek(Duration.zero);
        }
        player.previous();
        final t = player.currentTrack;
        return (
          ok: true,
          speech: t != null ? '已切换到上一首《${t.title}》' : '已切换上一首',
          error: null,
          data: {
            'action': 'prev',
            'current_index': player.currentIndex,
            'current_track': t != null ? _trackToJson(t, isCurrent: true) : null,
          },
        );

      case 'seek':
        final target = _parseSeekTarget(params);
        if (target == null) {
          return (
            ok: false,
            speech: '请提供有效的时间位置（如秒数或 mm:ss）',
            error: 'invalid_seek_target',
            data: null,
          );
        }
        player!.seek(target);
        return (
          ok: true,
          speech: '已跳转至 ${target.inSeconds} 秒',
          error: null,
          data: {
            'action': 'seek',
            'position_ms': player.position.inMilliseconds,
          },
        );

      case 'seek_relative':
        final deltaMs = _parseRelativeSeekMs(params);
        final nextPos =
            player!.position + Duration(milliseconds: deltaMs);
        player.seek(nextPos);
        return (
          ok: true,
          speech: deltaMs >= 0
              ? '已快进 ${(deltaMs / 1000).round()} 秒'
              : '已快退 ${(-deltaMs / 1000).round()} 秒',
          error: null,
          data: {
            'action': 'seek_relative',
            'delta_ms': deltaMs,
            'position_ms': player.position.inMilliseconds,
          },
        );

      case 'volume_set':
        final targetVol = _parseVolumeValue(params);
        if (targetVol == null) {
          return (
            ok: false,
            speech: '请提供有效的音量值（0~100 或 0.0~1.0）',
            error: 'invalid_volume',
            data: null,
          );
        }
        _clearDuckStateOnly();
        player!.setVolume(targetVol, allowMobileOverride: true);
        return (
          ok: true,
          speech: '已将音量调至 ${(player.volume * 100).round()}%',
          error: null,
          data: {
            'action': 'volume_set',
            'volume': player.volume,
            'volume_percent': (player.volume * 100).round(),
          },
        );

      case 'volume_up':
        final step = _parseVolumeStep(params, defaultStep: 0.10);
        _clearDuckStateOnly();
        player!.setVolume(
          (player.volume + step).clamp(0.0, 1.0),
          allowMobileOverride: true,
        );
        return (
          ok: true,
          speech: '音量已调高至 ${(player.volume * 100).round()}%',
          error: null,
          data: {
            'action': 'volume_up',
            'volume': player.volume,
            'volume_percent': (player.volume * 100).round(),
          },
        );

      case 'volume_down':
        final step = _parseVolumeStep(params, defaultStep: 0.10);
        _clearDuckStateOnly();
        player!.setVolume(
          (player.volume - step).clamp(0.0, 1.0),
          allowMobileOverride: true,
        );
        return (
          ok: true,
          speech: '音量已调低至 ${(player.volume * 100).round()}%',
          error: null,
          data: {
            'action': 'volume_down',
            'volume': player.volume,
            'volume_percent': (player.volume * 100).round(),
          },
        );

      case 'mute_toggle':
        _clearDuckStateOnly();
        final explicitMute = params['mute'];
        if (explicitMute is bool) {
          final isCurrentlyMuted = player!.volume <= 0.001;
          if (explicitMute != isCurrentlyMuted) {
            player.toggleMute(allowMobileOverride: true);
          }
        } else {
          player!.toggleMute(allowMobileOverride: true);
        }
        final muted = player.volume <= 0.001;
        return (
          ok: true,
          speech: muted ? '已静音' : '已取消静音',
          error: null,
          data: {
            'action': 'mute_toggle',
            'is_muted': muted,
            'volume': player.volume,
          },
        );

      case 'playback_mode':
        final modeStr = (params['mode'] ?? params['value'] ?? '').toString().trim();
        if (modeStr.isEmpty) {
          player!.cyclePlaybackMode();
        } else {
          final parsedMode = _parsePlaybackMode(modeStr);
          if (parsedMode == null) {
            return (
              ok: false,
              speech: '不支持的循环模式：$modeStr',
              error: 'invalid_playback_mode',
              data: null,
            );
          }
          player!.setPlaybackMode(parsedMode);
        }
        return (
          ok: true,
          speech: '已切换为${player.playbackMode.label}',
          error: null,
          data: {
            'action': 'playback_mode',
            'playback_mode': player.playbackMode.name,
            'playback_mode_label': player.playbackMode.label,
          },
        );

      case 'favorite_toggle':
        final trackId = (params['track_id'] ?? '').toString().trim();
        final targetId = trackId.isNotEmpty ? trackId : player!.currentTrack?.id;
        if (targetId == null || targetId.isEmpty) {
          return (
            ok: false,
            speech: '当前没有正在播放的歌曲，无法收藏',
            error: 'no_current_track',
            data: null,
          );
        }
        final explicitFav = params['favorite'];
        if (explicitFav is bool) {
          if (player!.isFavorite(targetId) != explicitFav) {
            player.toggleFavorite(targetId);
          }
        } else {
          player!.toggleFavorite(targetId);
        }
        final nowFav = player.isFavorite(targetId);
        return (
          ok: true,
          speech: nowFav ? '已收藏到我喜欢的音乐' : '已取消红心收藏',
          error: null,
          data: {
            'action': 'favorite_toggle',
            'track_id': targetId,
            'is_favorite': nowFav,
          },
        );

      case 'sleep_stop_after_current':
        if (params['cancel'] == true) {
          player!.cancelSleepTimer();
          return (
            ok: true,
            speech: '已取消睡眠定时停止',
            error: null,
            data: {
              'action': 'sleep_stop_after_current',
              'cancelled': true,
              'pause_after_current': false,
            },
          );
        }
        final minutes = _asInt(params['minutes'] ?? params['sleep_minutes']);
        if (minutes != null && minutes > 0 && params['pause_after_current'] != true) {
          player!.startSleepTimer(minutes, pauseAfterCurrentSong: false);
          return (
            ok: true,
            speech: '已设置 $minutes 分钟后自动暂停播放',
            error: null,
            data: {
              'action': 'sleep_stop_after_current',
              'minutes': minutes,
              'pause_after_current': false,
            },
          );
        }
        // “播完当前停”严格调用 startSleepTimer(999, pauseAfterCurrentSong: true)
        player!.startSleepTimer(999, pauseAfterCurrentSong: true);
        return (
          ok: true,
          speech: '好的，播完当前这首后将自动停止播放',
          error: null,
          data: {
            'action': 'sleep_stop_after_current',
            'pause_after_current': player.pauseAfterCurrent,
            'sleep_timer_seconds': player.sleepTimerRemainingSeconds,
          },
        );

      case 'equalizer_toggle':
        final eq = EqualizerManager.instance;
        final enabled = params['enabled'];
        if (enabled is bool) {
          eq.setEnabled(enabled);
        } else {
          eq.toggleEnabled();
        }
        return (
          ok: true,
          speech: eq.isEnabled ? '已开启硬件声学均衡器' : '已关闭均衡器音效',
          error: null,
          data: {
            'action': 'equalizer_toggle',
            'enabled': eq.isEnabled,
            'preset': eq.currentPreset.name,
          },
        );

      case 'equalizer_preset':
        final eq = EqualizerManager.instance;
        final presetInput =
            (params['preset'] ?? params['value'] ?? '').toString().trim();
        final matched = _parseEqualizerPreset(presetInput);
        if (matched == null) {
          return (
            ok: false,
            speech: '未识别的均衡器预设：$presetInput',
            error: 'invalid_equalizer_preset',
            data: {
              'supported_presets':
                  EqualizerPreset.values.map((e) => e.name).toList(),
            },
          );
        }
        if (!eq.isEnabled) {
          eq.setEnabled(true);
        }
        eq.applyPreset(matched);
        final bassBoost = _asDouble(params['bass_boost']);
        if (bassBoost != null) {
          eq.setBassBoostStrength(bassBoost);
        }
        final spatializer = _asDouble(params['spatializer']);
        if (spatializer != null) {
          eq.setSpatializerStrength(spatializer);
        }
        return (
          ok: true,
          speech: '已将均衡器切换为 ${matched.label}',
          error: null,
          data: {
            'action': 'equalizer_preset',
            'enabled': eq.isEnabled,
            'preset': eq.currentPreset.name,
            'preset_label': eq.currentPreset.label,
            'bass_boost': eq.bassBoostStrength,
            'spatializer': eq.spatializerStrength,
          },
        );

      case 'floating_lyric':
        final fl = DesktopFloatingLyricService.instance;
        bool handledSubOption = false;

        final enabled = params['enabled'];
        if (enabled is bool) {
          await fl.setEnabled(enabled);
          handledSubOption = true;
        }
        final locked = params['locked'] ?? params['click_through'];
        if (locked is bool) {
          await fl.setLocked(locked);
          handledSubOption = true;
        }
        final fontSizeRaw =
            (params['font_size'] ?? params['font_size_level'] ?? params['level'] ?? '')
                .toString()
                .trim();
        if (fontSizeRaw.isNotEmpty) {
          final level = _normalizeFloatingLyricFontLevel(fontSizeRaw);
          await fl.setFontSizeLevel(level);
          handledSubOption = true;
        }
        final valueStr = (params['value'] ?? '').toString().trim().toLowerCase();
        if (!handledSubOption && valueStr.isNotEmpty) {
          if (valueStr == 'on' || valueStr == 'true' || valueStr == 'show') {
            await fl.setEnabled(true);
            handledSubOption = true;
          } else if (valueStr == 'off' || valueStr == 'false' || valueStr == 'hide') {
            await fl.setEnabled(false);
            handledSubOption = true;
          } else if (valueStr == 'lock') {
            await fl.setLocked(true);
            handledSubOption = true;
          } else if (valueStr == 'unlock') {
            await fl.setLocked(false);
            handledSubOption = true;
          } else if (valueStr == 'normal' ||
              valueStr == 'large' ||
              valueStr == 'xlarge') {
            await fl.setFontSizeLevel(valueStr);
            handledSubOption = true;
          }
        }
        if (!handledSubOption) {
          await fl.toggleEnabled();
        }
        return (
          ok: true,
          speech: fl.isEnabled
              ? '桌面悬浮歌词已开启${fl.isLocked ? "（已锁定穿透）" : ""}'
              : '已关闭桌面悬浮歌词',
          error: null,
          data: {
            'action': 'floating_lyric',
            'enabled': fl.isEnabled,
            'locked': fl.isLocked,
            'font_size_level': fl.fontSizeLevel,
          },
        );

      default:
        return (
          ok: false,
          speech: '不支持的控制动作：$rawAction',
          error: 'unsupported_action',
          data: {'supported_actions': supportedControlActions},
        );
    }
  }

  ({RemoteApiHttpResponse response, String summary}) _handleDuck(
    Map<String, dynamic> body,
  ) {
    final player = _player;
    if (player == null) {
      return (
        response: RemoteApiHttpResponse.json(503, {
          'ok': false,
          'error': 'player_not_ready',
          'message': '播放器尚未挂载',
        }),
        summary: 'Duck 失败：播放器未挂载',
      );
    }

    final action = (body['action'] ?? 'duck').toString().trim().toLowerCase();
    if (action == 'restore' || action == 'unduck' || action == 'stop') {
      final restored = _restoreDuckIfActive();
      return (
        response: RemoteApiHttpResponse.json(200, {
          'ok': true,
          'is_ducking': _isDucking,
          'restored': restored,
          'current_volume': player.volume,
          'original_volume': null,
          'speech': restored ? '已恢复音乐原音量' : '当前未处于压低音量状态',
        }),
        summary: 'Duck 恢复原音量 (${(player.volume * 100).round()}%)',
      );
    }

    // 首次进入 Ducking 时记录真实原音量，重复连续触发 Duck 严禁覆盖原始音量！
    final baseOriginal = _isDucking && _duckOriginalVolume != null
        ? _duckOriginalVolume!
        : player.volume;
    _duckOriginalVolume = baseOriginal;

    double? targetVol = _parseVolumeValue({
      if (body.containsKey('target_volume')) 'volume': body['target_volume'],
      if (body.containsKey('volume')) 'volume': body['volume'],
      if (body.containsKey('percent')) 'percent': body['percent'],
    });
    if (targetVol == null) {
      final factor = _asDouble(body['factor']);
      if (factor != null) {
        targetVol = (baseOriginal * factor).clamp(0.0, 1.0);
      }
    }
    targetVol ??= 0.15;
    final effectiveVol = min(targetVol, baseOriginal).clamp(0.0, 1.0);

    final rawTimeoutMs = _asInt(body['timeout_ms'] ?? body['duration_ms']);
    final timeoutMs = (rawTimeoutMs ?? _defaultDuckTimeoutMs)
        .clamp(_minDuckTimeoutMs, _maxDuckTimeoutMs);

    _duckTimer?.cancel();
    _isDucking = true;
    _duckExpiresAt = DateTime.now().add(Duration(milliseconds: timeoutMs));
    player.applyDuckVolume(effectiveVol);

    _duckTimer = Timer(Duration(milliseconds: timeoutMs), () {
      _restoreDuckIfActive();
    });
    notifyListeners();

    return (
      response: RemoteApiHttpResponse.json(200, {
        'ok': true,
        'is_ducking': _isDucking,
        'current_volume': player.volume,
        'original_volume': _duckOriginalVolume,
        'timeout_ms': timeoutMs,
        'expires_at': _duckExpiresAt?.toIso8601String(),
        'speech': '已临时压低音乐音量至 ${(player.volume * 100).round()}%',
      }),
      summary:
          'Duck 压低音量 ${(baseOriginal * 100).round()}% -> ${(player.volume * 100).round()}% (${timeoutMs}ms)',
    );
  }

  bool _restoreDuckIfActive() {
    _duckTimer?.cancel();
    _duckTimer = null;
    if (!_isDucking) return false;
    final orig = _duckOriginalVolume;
    _isDucking = false;
    _duckOriginalVolume = null;
    _duckExpiresAt = null;
    final player = _player;
    if (player != null && !player.isDisposed) {
      player.clearDuckVolume();
      if (orig != null && (player.volume - orig).abs() > 0.001) {
        player.setVolume(orig, allowMobileOverride: true);
      }
    }
    notifyListeners();
    return true;
  }

  void _clearDuckStateOnly() {
    _duckTimer?.cancel();
    _duckTimer = null;
    _isDucking = false;
    _duckOriginalVolume = null;
    _duckExpiresAt = null;
    final player = _player;
    if (player != null && !player.isDisposed) {
      player.clearDuckVolume(notify: false);
    }
  }

  ({RemoteApiHttpResponse response, String summary}) _handlePlaylists(
    Map<String, String> queryParams,
  ) {
    final player = _player;
    if (player == null) {
      return (
        response: RemoteApiHttpResponse.json(503, {
          'ok': false,
          'error': 'player_not_ready',
          'message': '播放器尚未挂载',
        }),
        summary: 'GET playlists 播放器未挂载',
      );
    }
    final includeTracks = queryParams['include_tracks'] == 'true';
    final data = _buildPlaylistsPayload(player, includeTracks: includeTracks);
    return (
      response: RemoteApiHttpResponse.json(200, data),
      summary: '返回 ${player.importedPlaylists.length} 个歌单及场景清单',
    );
  }

  Map<String, dynamic> _buildPlaylistsPayload(
    AudioPlayerService player, {
    bool includeTracks = false,
  }) {
    return {
      'ok': true,
      'favorites': {
        'id': 'favorites',
        'title': '我喜欢的音乐',
        'track_count': player.favoriteIds.length,
      },
      'local': {
        'id': 'local',
        'title': '本地音乐',
        'track_count': player.localTracks.length,
      },
      'playlists': player.importedPlaylists
          .map((pl) => _playlistToJson(pl, includeTracks: includeTracks))
          .toList(),
      'scenarios': ScenarioPlaylistService.presetScenarios
          .map((s) => {
                'id': s.id,
                'title': s.title,
                'description': s.description,
                'keywords': s.keywords,
              })
          .toList(),
    };
  }

  ({RemoteApiHttpResponse response, String summary}) _handleQueue(
    Map<String, String> queryParams,
  ) {
    final player = _player;
    if (player == null) {
      return (
        response: RemoteApiHttpResponse.json(503, {
          'ok': false,
          'error': 'player_not_ready',
          'message': '播放器尚未挂载',
        }),
        summary: 'GET queue 播放器未挂载',
      );
    }
    final payload = _buildQueuePayload(player, queryParams);
    return (
      response: RemoteApiHttpResponse.json(200, payload),
      summary: '返回播放队列 (${player.playlist.length} 首)',
    );
  }

  Map<String, dynamic> _buildQueuePayload(
    AudioPlayerService player,
    Map<String, String> queryParams,
  ) {
    final total = player.playlist.length;
    final offset = (_asInt(queryParams['offset']) ?? 0).clamp(0, total);
    final limit = (_asInt(queryParams['limit']) ?? 100).clamp(1, 500);
    final end = (offset + limit).clamp(0, total);

    final items = <Map<String, dynamic>>[];
    for (int i = offset; i < end; i++) {
      final t = player.playlist[i];
      items.add({
        'index': i,
        ..._trackToJson(
          t,
          isFavoriteOverride: player.isFavorite(t.id),
          isCurrent: i == player.currentIndex,
          isBlocked: player.isTrackBlocked(t.id),
        ),
      });
    }

    return {
      'ok': true,
      'total': total,
      'offset': offset,
      'limit': limit,
      'current_index': player.currentIndex,
      'playback_mode': player.playbackMode.name,
      'playback_mode_label': player.playbackMode.label,
      'tracks': items,
    };
  }

  Future<({RemoteApiHttpResponse response, String summary})> _handleSearch(
    Map<String, String> queryParams,
  ) async {
    final q = (queryParams['q'] ?? queryParams['query'] ?? '').trim();
    if (q.isEmpty) {
      return (
        response: RemoteApiHttpResponse.json(400, {
          'ok': false,
          'error': 'missing_query',
          'message': '缺少查询参数 q',
        }),
        summary: 'GET search 缺少关键词',
      );
    }
    final data = await _performSearch(queryParams);
    return (
      response: RemoteApiHttpResponse.json(200, data),
      summary: '搜索 "$q" (${queryParams['type'] ?? 'track'})',
    );
  }

  Future<Map<String, dynamic>> _performSearch(
    Map<String, String> queryParams,
  ) async {
    final q = (queryParams['q'] ?? queryParams['query'] ?? '').trim();
    final type = (queryParams['type'] ?? 'track').trim().toLowerCase();
    final limit = (_asInt(queryParams['limit']) ?? 20).clamp(1, 100);
    final page = (_asInt(queryParams['page']) ?? 1).clamp(1, 50);

    if (q.isEmpty) {
      return {'ok': false, 'error': 'missing_query', 'tracks': const []};
    }

    if (type == 'local') {
      final locals = _player?.localTracks ?? const <Track>[];
      final matched = _filterTracksByQuery(locals, q).take(limit).toList();
      return {
        'ok': true,
        'query': q,
        'type': 'local',
        'total': matched.length,
        'tracks': matched.map((t) => _trackToJson(t)).toList(),
      };
    }

    if (type == 'playlist') {
      final fn = _adapters.searchPlaylists ??
          ((String kw, {int limit = 20, int page = 1}) =>
              OnlineMusicService.searchOnlinePlaylists(kw,
                  limit: limit, page: page));
      final pls = await fn(q, limit: limit, page: page);
      return {
        'ok': true,
        'query': q,
        'type': 'playlist',
        'total': pls.length,
        'playlists': pls.map((p) => _playlistToJson(p)).toList(),
      };
    }

    if (type == 'artist') {
      final fn = _adapters.searchArtists ??
          ((String kw, {int limit = 20, int page = 1}) =>
              OnlineMusicService.searchOnlineArtists(kw,
                  limit: limit, page: page));
      final artists = await fn(q, limit: limit, page: page);
      return {
        'ok': true,
        'query': q,
        'type': 'artist',
        'total': artists.length,
        'artists': artists
            .map((a) => {
                  'id': a.id,
                  'name': a.name,
                  'role': a.role,
                  'avatar_url': a.avatarUrl,
                  'music_size': a.musicSize,
                  'album_size': a.albumSize,
                })
            .toList(),
      };
    }

    // 默认按 track 搜索，融合本地匹配与全网检索
    final merged = <Track>[];
    final seen = <String>{};
    if (_player != null) {
      for (final t in _filterTracksByQuery(_player!.localTracks, q)) {
        if (seen.add(t.id)) merged.add(t);
      }
    }
    try {
      final fn = _adapters.searchTracks ??
          ((String kw, {int page = 1, int limit = 20}) =>
              OnlineMusicService.searchOnlineTracks(kw,
                  page: page, limit: limit));
      final online = await fn(q, page: page, limit: limit)
          .timeout(const Duration(seconds: 6));
      for (final t in online) {
        if (seen.add(t.id)) merged.add(t);
      }
    } catch (_) {}

    final trimmed = merged.take(limit).toList();
    return {
      'ok': true,
      'query': q,
      'type': 'track',
      'total': trimmed.length,
      'tracks': trimmed.map((t) => _trackToJson(t)).toList(),
    };
  }

  Future<({RemoteApiHttpResponse response, String summary})> _handleResolve(
    Map<String, dynamic> body,
  ) async {
    final data = await _performResolve(body);
    return (
      response: RemoteApiHttpResponse.json(data['ok'] == true ? 200 : 404, data),
      summary: '直链解析: ${body['title'] ?? body['id'] ?? '当前曲目'} (${data['ok'] == true ? "成功" : "失败"})',
    );
  }

  Future<Map<String, dynamic>> _performResolve(
    Map<String, dynamic> body,
  ) async {
    final player = _player;
    final rawId = (body['id'] ?? body['track_id'] ?? '').toString().trim();
    final rawTitle = (body['title'] ?? body['query'] ?? '').toString().trim();
    final rawArtist = (body['artist'] ?? '').toString().trim();
    final rawAlbum = (body['album'] ?? '').toString().trim();
    final rawSource = (body['source'] ?? 'netease-online').toString().trim();
    final forceRefresh = body['force_refresh'] == true;
    final includeLyrics = body['include_lyrics'] == true;
    final quality = AudioQuality.tryParse(body['quality']?.toString());

    Track? target;
    if (rawId.isEmpty && rawTitle.isEmpty) {
      target = player?.currentTrack;
    } else if (rawId.isNotEmpty && player != null) {
      target = player.playlist.where((t) => t.id == rawId).firstOrNull ??
          player.localTracks.where((t) => t.id == rawId).firstOrNull ??
          player.favoriteTracks.where((t) => t.id == rawId).firstOrNull;
    }

    target ??= (rawTitle.isNotEmpty || rawId.isNotEmpty)
        ? Track(
            id: rawId.isNotEmpty ? rawId : 'remote_${rawTitle.hashCode}',
            title: rawTitle.isNotEmpty ? rawTitle : rawId,
            artist: rawArtist,
            album: rawAlbum,
            coverUrl: '',
            duration: Duration.zero,
            source: rawSource,
          )
        : null;

    if (target == null) {
      return {
        'ok': false,
        'error': 'missing_track',
        'message': '未指定要解析的曲目，且当前没有正在播放的歌曲',
      };
    }

    final isLocal = (target.localPath != null && target.localPath!.isNotEmpty) ||
        target.source == 'local';
    if (isLocal && target.localPath != null && target.localPath!.isNotEmpty) {
      return {
        'ok': true,
        'track': _trackToJson(target),
        'url': target.localPath,
        'source': 'local',
        'quality': 'flac',
        'quality_label': '本地音频',
        'is_preview': false,
        'headers': const <String, String>{},
        if (includeLyrics)
          'lyrics': target.lyrics
              .map((l) => {
                    'time_ms': l.time.inMilliseconds,
                    'text': l.text,
                    if (l.translation != null) 'translation': l.translation,
                  })
              .toList(),
      };
    }

    final resolveFn = _adapters.resolveAudioStream ??
        ((Track t, {bool forceRefresh = false, AudioQuality? preferredQuality}) =>
            OnlineMusicService.resolveAudioStream(
              t,
              forceRefresh: forceRefresh,
              preferredQuality: preferredQuality,
            ));

    final stream = await resolveFn(
      target,
      forceRefresh: forceRefresh,
      preferredQuality: quality,
    );

    if (stream == null || stream.url.isEmpty) {
      return {
        'ok': false,
        'error': 'resolve_failed',
        'message': '未能解析到《${target.title}》的可播音频直链',
        'track': _trackToJson(target),
      };
    }

    List<LyricLine>? lyrics;
    if (includeLyrics) {
      final lyricFn = _adapters.fetchTrackLyric ??
          ((String id,
                  {String? title,
                  String? artist,
                  Duration? expectedDuration}) =>
              OnlineMusicService.fetchTrackLyric(
                id,
                title: title,
                artist: artist,
                expectedDuration: expectedDuration,
              ));
      lyrics = await lyricFn(
        target.id,
        title: target.title,
        artist: target.artist,
        expectedDuration: target.duration,
      );
    }

    return {
      'ok': true,
      'track': _trackToJson(target),
      'url': stream.url,
      'source': stream.actualSource,
      'quality': stream.actualQuality.value,
      'quality_label': stream.actualQuality.displayName,
      'is_preview': stream.isPreview,
      'trial_duration_ms': stream.trialDuration?.inMilliseconds,
      'headers': stream.headers ?? const <String, String>{},
      if (lyrics != null)
        'lyrics': lyrics
            .map((l) => {
                  'time_ms': l.time.inMilliseconds,
                  'text': l.text,
                  if (l.translation != null) 'translation': l.translation,
                })
            .toList(),
    };
  }

  // ===========================================================================
  // 内部辅助工具方法
  // ===========================================================================

  Future<SharedPreferences?> _resolvePrefs() async {
    try {
      return StorageService.instance.prefs;
    } catch (_) {
      try {
        return await SharedPreferences.getInstance();
      } catch (_) {
        return null;
      }
    }
  }

  static bool _isValidPort(int p) => p >= minPort && p <= maxPort;

  static String _normalizePath(String rawPath) {
    if (rawPath.isEmpty) return '/';
    if (rawPath.length > 1 && rawPath.endsWith('/')) {
      return rawPath.substring(0, rawPath.length - 1);
    }
    return rawPath;
  }

  static String _generateSecureToken() {
    const chars =
        'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
    final rng = Random.secure();
    final buf = StringBuffer('mlw_');
    for (int i = 0; i < 20; i++) {
      buf.write(chars[rng.nextInt(chars.length)]);
    }
    return buf.toString();
  }

  static Map<String, dynamic>? _decodeJsonMap(RemoteApiHttpRequest request) {
    if (request.bodyBytes.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(request.bodyString);
      if (decoded is Map<String, dynamic>) return decoded;
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
      return null;
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic> _trackToJson(
    Track t, {
    bool? isFavoriteOverride,
    bool isCurrent = false,
    bool? isBlocked,
  }) {
    final isLocal =
        (t.localPath != null && t.localPath!.isNotEmpty) || t.source == 'local';
    return {
      'id': t.id,
      'title': t.title,
      'artist': t.artist,
      'album': t.album,
      'cover_url': t.coverUrl,
      'duration_ms': t.duration.inMilliseconds,
      'formatted_duration': t.formattedDuration,
      'source': t.source,
      'source_display': AudioPlayerService.formatSourceDisplayName(t.source),
      'is_local': isLocal,
      'is_favorite': isFavoriteOverride ?? t.isFavorite,
      'is_preview': t.isPreview,
      if (t.localPath != null && t.localPath!.isNotEmpty)
        'local_path': t.localPath,
      if (isCurrent) 'is_current': true,
      if (isBlocked != null) 'is_blocked': isBlocked,
    };
  }

  static Map<String, dynamic> _playlistToJson(
    ImportedPlaylist pl, {
    bool includeTracks = false,
  }) {
    return {
      'id': pl.id,
      'title': pl.title,
      'description': pl.description,
      'cover_url': pl.coverUrl,
      'track_count': pl.trackCount,
      'is_custom': pl.isCustom,
      'created_at': pl.createdAt,
      if (includeTracks)
        'tracks': pl.tracks.map((t) => _trackToJson(t)).toList(),
    };
  }

  ({
    String currentLine,
    String nextLine,
    String? translation,
    int index,
    bool hasLyrics,
  }) _extractLyricSnapshot(AudioPlayerService player) {
    final track = player.currentTrack;
    if (track == null || track.lyrics.isEmpty) {
      final live = player.currentLyricLineListenable.value;
      return (
        currentLine: live,
        nextLine: '',
        translation: null,
        index: -1,
        hasLyrics: live.isNotEmpty,
      );
    }

    final pos = player.position;
    int hitIndex = -1;
    for (int i = track.lyrics.length - 1; i >= 0; i--) {
      if (pos >= track.lyrics[i].time) {
        hitIndex = i;
        break;
      }
    }

    final currentLine = hitIndex >= 0 ? track.lyrics[hitIndex].text : '';
    final nextIdx = hitIndex + 1;
    final nextLine = (nextIdx >= 0 && nextIdx < track.lyrics.length)
        ? track.lyrics[nextIdx].text
        : '';
    final translation =
        hitIndex >= 0 ? track.lyrics[hitIndex].translation : null;
    return (
      currentLine: currentLine,
      nextLine: nextLine,
      translation: translation,
      index: hitIndex,
      hasLyrics: true,
    );
  }

  List<Track> _filterTracksByQuery(List<Track> pool, String query) {
    if (pool.isEmpty) return const [];
    final tokens = query
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    if (tokens.isEmpty) return const [];

    final scored = <({Track track, int score})>[];
    for (final t in pool) {
      final titleLower = t.title.toLowerCase();
      final artistLower = t.artist.toLowerCase();
      final albumLower = t.album.toLowerCase();
      final combined = '$titleLower $artistLower $albumLower';
      final allHit = tokens.every((tk) => combined.contains(tk));
      if (!allHit) continue;
      int score = 10;
      if (titleLower == query.toLowerCase()) score += 50;
      if (titleLower.contains(query.toLowerCase())) score += 20;
      if (artistLower.contains(query.toLowerCase())) score += 10;
      scored.add((track: t, score: score));
    }
    scored.sort((a, b) => b.score.compareTo(a.score));
    return scored.map((e) => e.track).toList();
  }

  /// 对在线点歌搜索结果做原唱与词条贴合度稳定重排，避免点播“歌手 歌名”时误命中翻唱/治愈版
  static String _normalizeSearchToken(String raw) {
    return raw
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll(RegExp(r'[·、,，.。!！?？()（）\[\]【】\-_/]'), '');
  }

  static const List<String> _derivativeKeywords = [
    '治愈版',
    '翻唱',
    'cover',
    '伴奏',
    'inst',
    'instrumental',
    'dj',
    'remix',
    '降调',
    '加速',
    '片段',
    'live',
    '现场',
    '童声',
    '钢琴版',
    '吉他版',
    '3d环绕',
    '女声版',
    '男声版',
  ];

  List<Track> _rankOnlineQueryMatches(List<Track> tracks, String query) {
    if (tracks.length <= 1) return tracks;
    final rawTokens = query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    if (rawTokens.isEmpty) return tracks;

    final queryLower = query.trim().toLowerCase();
    final normQuery = _normalizeSearchToken(query);
    final normTokens = rawTokens
        .map(_normalizeSearchToken)
        .where((s) => s.isNotEmpty)
        .toList();

    final indexed = <({Track track, int score, int order})>[];
    for (int i = 0; i < tracks.length; i++) {
      final t = tracks[i];
      final titleLower = t.title.trim().toLowerCase();
      final artistLower = t.artist.trim().toLowerCase();
      final albumLower = t.album.trim().toLowerCase();
      final normTitle = _normalizeSearchToken(t.title);
      final normArtist = _normalizeSearchToken(t.artist);

      int score = 0;

      // 1. 精确标题 / 歌手匹配奖励
      if (normTitle == normQuery) {
        score += 65;
      } else if (normTokens.any((tk) => normTitle == tk)) {
        score += 45;
      } else if (normTokens.any((tk) => normTitle.contains(tk))) {
        score += 18;
      }

      if (normArtist == normQuery || normTokens.any((tk) => normArtist == tk)) {
        score += 55;
      } else {
        final artistParts = artistLower
            .split(RegExp(r'[/&、,，]+'))
            .map(_normalizeSearchToken)
            .where((s) => s.isNotEmpty)
            .toList();
        if (artistParts.any((ap) => normTokens.contains(ap))) {
          score += 32;
        } else if (normTokens.any((tk) => normArtist.contains(tk))) {
          score += 10;
        }
      }

      // 2. 降权未在查询词中显式请求的翻唱/衍生/伴奏版本
      final titleAndAlbum = '$titleLower $albumLower';
      for (final kw in _derivativeKeywords) {
        if (titleAndAlbum.contains(kw) && !queryLower.contains(kw)) {
          score -= 60;
          break;
        }
      }

      // 3. 可播整曲源优先于 30s 试听片段或无版权占位
      if (t.source == 'netease-unlicensed') {
        score -= 45;
      } else if (t.source == 'itunes-preview' || t.isPreview) {
        score -= 30;
      } else {
        score += 15;
      }

      indexed.add((track: t, score: score, order: i));
    }

    indexed.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      return cmp != 0 ? cmp : a.order.compareTo(b.order);
    });
    return indexed.map((e) => e.track).toList(growable: false);
  }

  ImportedPlaylist? _findImportedPlaylist(
    AudioPlayerService player,
    String query,
  ) {
    final clean = query.trim().toLowerCase();
    if (clean.isEmpty) return null;
    for (final pl in player.importedPlaylists) {
      if (pl.id.toLowerCase() == clean || pl.title.toLowerCase() == clean) {
        return pl;
      }
    }
    for (final pl in player.importedPlaylists) {
      if (pl.title.toLowerCase().contains(clean)) {
        return pl;
      }
    }
    return null;
  }

  Track? _resolveTargetTrackInLocalPools(
    AudioPlayerService player,
    String trackQuery, {
    ImportedPlaylist? playlistFallback,
  }) {
    final clean = trackQuery.trim();
    if (clean.isEmpty) return player.currentTrack;

    final pools = <Track>[
      if (playlistFallback != null) ...playlistFallback.tracks,
      ...player.playlist,
      ...player.favoriteTracks,
      ...player.localTracks,
    ];
    for (final t in pools) {
      if (t.id == clean) return t;
    }
    final fuzzy = _filterTracksByQuery(pools, clean);
    return fuzzy.isNotEmpty ? fuzzy.first : null;
  }

  String _inferCollectionType(AudioPlayerService player, String name) {
    final lower = name.toLowerCase();
    if (lower.contains('喜欢') || lower.contains('收藏') || lower.contains('红心') || lower == 'favorites') {
      return 'favorites';
    }
    if (lower.contains('本地') || lower == 'local') {
      return 'local';
    }
    if (lower.contains('每日推荐') || lower.contains('日推') || lower == 'daily') {
      return 'daily';
    }
    if (_findImportedPlaylist(player, name) != null) {
      return 'playlist';
    }
    if (_matchPresetScenario(name) != null) {
      return 'scenario';
    }
    if (lower.contains('榜')) {
      return 'toplist';
    }
    if (_matchRadioStation(name) != null || lower.contains('电台') || lower.contains('白噪音')) {
      return 'radio';
    }
    return name.isEmpty ? 'daily' : 'playlist';
  }

  ScenarioItem? _matchPresetScenario(String name) {
    final clean = name.trim().toLowerCase();
    if (clean.isEmpty) return null;
    for (final item in ScenarioPlaylistService.presetScenarios) {
      if (item.id.toLowerCase() == clean ||
          item.title.toLowerCase() == clean) {
        return item;
      }
    }
    for (final item in ScenarioPlaylistService.presetScenarios) {
      if (item.title.toLowerCase().contains(clean) ||
          clean.contains(item.title.toLowerCase()) ||
          item.keywords.any(
            (kw) =>
                kw.toLowerCase() == clean ||
                kw.toLowerCase().contains(clean) ||
                clean.contains(kw.toLowerCase()),
          )) {
        return item;
      }
    }
    return null;
  }

  RadioStation? _matchRadioStation(String name) {
    final clean = name.trim().toLowerCase();
    if (clean.isEmpty) return presetRadioStations.firstOrNull;
    for (final st in presetRadioStations) {
      if (st.id.toLowerCase() == clean ||
          st.title.toLowerCase().contains(clean) ||
          st.category.toLowerCase().contains(clean)) {
        return st;
      }
    }
    return null;
  }

  ({String action, Map<String, dynamic> params}) _normalizeControlAction(
    String rawAction,
    Map<String, dynamic> body,
  ) {
    final params = Map<String, dynamic>.from(body);
    switch (rawAction) {
      case 'resume':
      case 'start':
        return (action: 'play', params: params);
      case 'stop':
        return (action: 'pause', params: params);
      case 'toggle_play':
      case 'play_pause':
        return (action: 'toggle', params: params);
      case 'next_track':
      case 'skip':
        return (action: 'next', params: params);
      case 'previous':
      case 'prev_track':
        return (action: 'prev', params: params);
      case 'mute':
        params['mute'] = true;
        return (action: 'mute_toggle', params: params);
      case 'unmute':
        params['mute'] = false;
        return (action: 'mute_toggle', params: params);
      case 'mode':
      case 'cycle_mode':
      case 'mode_cycle':
        return (action: 'playback_mode', params: params);
      case 'favorite':
      case 'like':
        return (action: 'favorite_toggle', params: params);
      case 'stop_after_current':
      case 'pause_after_current':
      case 'sleep_timer':
        return (action: 'sleep_stop_after_current', params: params);
      case 'cancel_sleep_timer':
        params['cancel'] = true;
        return (action: 'sleep_stop_after_current', params: params);
      case 'eq_toggle':
        return (action: 'equalizer_toggle', params: params);
      case 'eq_preset':
        return (action: 'equalizer_preset', params: params);
      case 'lyric_toggle':
      case 'desktop_lyric':
        return (action: 'floating_lyric', params: params);
      default:
        return (action: rawAction, params: params);
    }
  }

  Duration? _parseSeekTarget(Map<String, dynamic> params) {
    final ms = _asInt(params['position_ms']);
    if (ms != null) return Duration(milliseconds: max(0, ms));

    final sec = _asDouble(
      params['position_sec'] ?? params['seconds'] ?? params['position'],
    );
    if (sec != null) {
      return Duration(milliseconds: max(0, (sec * 1000).round()));
    }

    final rawValue = params['value'];
    if (rawValue is num) {
      return Duration(milliseconds: max(0, (rawValue.toDouble() * 1000).round()));
    }
    if (rawValue is String) {
      final trimmed = rawValue.trim();
      final numVal = double.tryParse(trimmed);
      if (numVal != null) {
        return Duration(milliseconds: max(0, (numVal * 1000).round()));
      }
      final parts = trimmed.split(':');
      if (parts.length == 2) {
        final m = int.tryParse(parts[0]);
        final s = double.tryParse(parts[1]);
        if (m != null && s != null) {
          return Duration(milliseconds: max(0, ((m * 60 + s) * 1000).round()));
        }
      }
    }
    return null;
  }

  int _parseRelativeSeekMs(Map<String, dynamic> params) {
    final deltaMs = _asInt(params['delta_ms']);
    if (deltaMs != null) return deltaMs;
    final deltaSec = _asDouble(
      params['delta_sec'] ?? params['offset_sec'] ?? params['value'],
    );
    if (deltaSec != null) return (deltaSec * 1000).round();
    return 15000;
  }

  double? _parseVolumeValue(Map<String, dynamic> params) {
    final percent = _asDouble(params['percent']);
    if (percent != null) return (percent / 100.0).clamp(0.0, 1.0);

    final raw = _asDouble(params['volume'] ?? params['value']);
    if (raw == null) return null;
    if (raw > 1.0) return (raw / 100.0).clamp(0.0, 1.0);
    return raw.clamp(0.0, 1.0);
  }

  double _parseVolumeStep(
    Map<String, dynamic> params, {
    required double defaultStep,
  }) {
    final raw = _asDouble(params['step'] ?? params['delta'] ?? params['value']);
    if (raw == null || raw <= 0) return defaultStep;
    if (raw > 1.0) return (raw / 100.0).clamp(0.01, 1.0);
    return raw.clamp(0.01, 1.0);
  }

  PlaybackMode? _parsePlaybackMode(String raw) {
    final lower = raw.trim().toLowerCase();
    switch (lower) {
      case 'sequence':
      case 'loop':
      case 'list':
      case '顺序':
      case '列表循环':
        return PlaybackMode.sequence;
      case 'singleloop':
      case 'single_loop':
      case 'single':
      case 'one':
      case '单曲':
      case '单曲循环':
        return PlaybackMode.singleLoop;
      case 'shuffle':
      case 'random':
      case '随机':
      case '随机播放':
      case '随机漫游':
        return PlaybackMode.shuffle;
      default:
        return null;
    }
  }

  EqualizerPreset? _parseEqualizerPreset(String raw) {
    final lower = raw.trim().toLowerCase().replaceAll('_', '').replaceAll(' ', '');
    if (lower.isEmpty) return null;
    for (final preset in EqualizerPreset.values) {
      if (preset.name.toLowerCase() == lower ||
          preset.label.toLowerCase().contains(raw.trim().toLowerCase())) {
        return preset;
      }
    }
    if (lower.contains('flat') || lower.contains('原声') || lower.contains('直通')) {
      return EqualizerPreset.flat;
    }
    if (lower.contains('bass') || lower.contains('低音')) {
      return EqualizerPreset.bassBoost;
    }
    if (lower.contains('vocal') || lower.contains('人声')) {
      return EqualizerPreset.clearVocal;
    }
    if (lower.contains('jazz') || lower.contains('爵士')) {
      return EqualizerPreset.warmJazz;
    }
    if (lower.contains('spatial') || lower.contains('3d') || lower.contains('空间') || lower.contains('环绕')) {
      return EqualizerPreset.spatial3d;
    }
    if (lower.contains('elec') || lower.contains('电音')) {
      return EqualizerPreset.electronic;
    }
    if (lower.contains('rock') || lower.contains('摇滚')) {
      return EqualizerPreset.rock;
    }
    if (lower.contains('classic') || lower.contains('古典')) {
      return EqualizerPreset.classical;
    }
    if (lower.contains('custom') || lower.contains('自定义')) {
      return EqualizerPreset.custom;
    }
    return null;
  }

  String _normalizeFloatingLyricFontLevel(String raw) {
    final lower = raw.trim().toLowerCase();
    if (lower == 'large' || lower == '放大' || lower == '大') return 'large';
    if (lower == 'xlarge' || lower == '超大' || lower == '特大') return 'xlarge';
    return 'normal';
  }

  static int? _asInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }

  static double? _asDouble(dynamic v) {
    if (v is double) return v;
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim());
    return null;
  }

  void _recordRequestLog({
    required String method,
    required String path,
    required String remoteIp,
    required int statusCode,
    required int durationMs,
    required String summary,
    required bool allowed,
  }) {
    final entry = RemoteApiRequestLogEntry(
      id: '${DateTime.now().microsecondsSinceEpoch}',
      timestamp: DateTime.now(),
      method: method,
      path: path,
      remoteIp: remoteIp.isEmpty ? 'unknown' : remoteIp,
      statusCode: statusCode,
      durationMs: durationMs,
      summary: summary,
      allowed: allowed,
    );
    _recentLogs.insert(0, entry);
    if (_recentLogs.length > _maxRecentLogs) {
      _recentLogs.removeRange(_maxRecentLogs, _recentLogs.length);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _restoreDuckIfActive();
    unawaited(_driver.stop());
    super.dispose();
  }
}
