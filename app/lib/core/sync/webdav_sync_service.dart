import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'sync_data_model.dart';

/// WebDAV 本地凭据密钥衍生加密包装器
///
/// 在无额外原生密钥库插件的场景下，禁止将 WebDAV 应用密码以明文落盘，
/// 采用设备随机主密钥 + 随机 16 字节 IV + HMAC-SHA256 密钥流 XOR 与认证标签封存。
class WebDavCredentialCipher {
  static const String cipherPrefix = 'enc:v1:';
  static const String _appDomainSalt = 'mellow_music_webdav_cred_v1';

  /// 生成 32 字节安全随机主密钥（Base64Url 编码）
  static String generateMasterKey() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes);
  }

  static bool isEncrypted(String value) => value.startsWith(cipherPrefix);

  static List<int> _deriveSubKey(String masterKey, String purpose) {
    final mac = Hmac(sha256, utf8.encode('$masterKey|$_appDomainSalt'));
    return mac.convert(utf8.encode(purpose)).bytes;
  }

  static List<int> _xorWithKeyStream(
    List<int> input,
    List<int> encKey,
    List<int> iv,
  ) {
    final out = List<int>.filled(input.length, 0);
    var offset = 0;
    var counter = 0;
    final hmac = Hmac(sha256, encKey);
    while (offset < input.length) {
      final blockInput = <int>[
        ...iv,
        (counter >> 24) & 0xff,
        (counter >> 16) & 0xff,
        (counter >> 8) & 0xff,
        counter & 0xff,
      ];
      final keyBlock = hmac.convert(blockInput).bytes;
      for (var i = 0; i < keyBlock.length && offset < input.length; i++) {
        out[offset] = input[offset] ^ keyBlock[i];
        offset++;
      }
      counter++;
    }
    return out;
  }

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// 加密密码（带随机 IV 与防篡改 HMAC）
  static String encryptPassword(String plain, String masterKey) {
    if (plain.isEmpty) return '';
    if (isEncrypted(plain)) return plain;

    final rng = Random.secure();
    final iv = List<int>.generate(16, (_) => rng.nextInt(256));
    final encKey = _deriveSubKey(masterKey, 'enc');
    final macKey = _deriveSubKey(masterKey, 'mac');

    final plainBytes = utf8.encode(plain);
    final cipherBytes = _xorWithKeyStream(plainBytes, encKey, iv);
    final macBytes = Hmac(sha256, macKey).convert([...iv, ...cipherBytes]).bytes;

    return '$cipherPrefix${base64UrlEncode(iv)}:'
        '${base64UrlEncode(cipherBytes)}:'
        '${base64UrlEncode(macBytes)}';
  }

  /// 解密密码；若检测到旧版历史未加密明文，兼容返回以便无损升级迁移
  static String decryptPassword(String stored, String masterKey) {
    if (stored.isEmpty) return '';
    if (!isEncrypted(stored)) {
      return stored;
    }
    try {
      final body = stored.substring(cipherPrefix.length);
      final parts = body.split(':');
      if (parts.length != 3) return '';

      final iv = base64Url.decode(parts[0]);
      final cipherBytes = base64Url.decode(parts[1]);
      final tagBytes = base64Url.decode(parts[2]);

      final encKey = _deriveSubKey(masterKey, 'enc');
      final macKey = _deriveSubKey(masterKey, 'mac');
      final expectedTag =
          Hmac(sha256, macKey).convert([...iv, ...cipherBytes]).bytes;
      if (!_constantTimeEquals(tagBytes, expectedTag)) {
        return '';
      }

      final plainBytes = _xorWithKeyStream(cipherBytes, encKey, iv);
      return utf8.decode(plainBytes);
    } catch (_) {
      return '';
    }
  }
}

/// WebDAV 同步状态枚举
enum WebDavSyncStatus {
  idle('空闲'),
  connecting('连接服务器中...'),
  downloading('正在拉取云端快照...'),
  merging('正在合并冲突数据 (LWW)...'),
  uploading('正在上传合并快照...'),
  success('同步完成'),
  failed('同步失败');

  final String label;
  const WebDavSyncStatus(this.label);
}

/// WebDAV 配置参数
class WebDavConfig {
  final String serverUrl;
  final String username;
  final String password;
  final String remoteDirectory;
  final String backupFileName;
  final Duration autoSyncInterval;
  final bool isAutoSyncEnabled;

  const WebDavConfig({
    required this.serverUrl,
    required this.username,
    required this.password,
    this.remoteDirectory = '/mellow_music/',
    this.backupFileName = 'mellow_sync_snapshot.json',
    this.autoSyncInterval = const Duration(minutes: 30),
    this.isAutoSyncEnabled = false,
  });

  WebDavConfig copyWith({
    String? serverUrl,
    String? username,
    String? password,
    String? remoteDirectory,
    String? backupFileName,
    Duration? autoSyncInterval,
    bool? isAutoSyncEnabled,
  }) {
    return WebDavConfig(
      serverUrl: serverUrl ?? this.serverUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      remoteDirectory: remoteDirectory ?? this.remoteDirectory,
      backupFileName: backupFileName ?? this.backupFileName,
      autoSyncInterval: autoSyncInterval ?? this.autoSyncInterval,
      isAutoSyncEnabled: isAutoSyncEnabled ?? this.isAutoSyncEnabled,
    );
  }

  Map<String, dynamic> toJson() => {
        'serverUrl': serverUrl,
        'username': username,
        'password': password,
        'remoteDirectory': remoteDirectory,
        'backupFileName': backupFileName,
        'autoSyncIntervalMinutes': autoSyncInterval.inMinutes,
        'isAutoSyncEnabled': isAutoSyncEnabled,
      };

  /// 持久化专用加密序列化（落盘 JSON 中绝对不保存明文 password）
  Map<String, dynamic> toEncryptedJson(String masterKey) => {
        'serverUrl': serverUrl,
        'username': username,
        'passwordCipher':
            WebDavCredentialCipher.encryptPassword(password, masterKey),
        'remoteDirectory': remoteDirectory,
        'backupFileName': backupFileName,
        'autoSyncIntervalMinutes': autoSyncInterval.inMinutes,
        'isAutoSyncEnabled': isAutoSyncEnabled,
      };

  factory WebDavConfig.fromJson(Map<String, dynamic> json) => WebDavConfig(
        serverUrl: json['serverUrl'] as String? ?? '',
        username: json['username'] as String? ?? '',
        password: json['password'] as String? ?? '',
        remoteDirectory: json['remoteDirectory'] as String? ?? '/mellow_music/',
        backupFileName:
            json['backupFileName'] as String? ?? 'mellow_sync_snapshot.json',
        autoSyncInterval: Duration(
          minutes: (json['autoSyncIntervalMinutes'] as num?)?.toInt() ?? 30,
        ),
        isAutoSyncEnabled: json['isAutoSyncEnabled'] as bool? ?? false,
      );

  /// 从持久化存储解析，支持加密密文还原与旧版明文兼容读取
  factory WebDavConfig.fromStorageJson(
    Map<String, dynamic> json,
    String masterKey,
  ) {
    final cipher = json['passwordCipher'] as String?;
    final plainFallback = json['password'] as String? ?? '';
    final resolvedPassword = (cipher != null && cipher.isNotEmpty)
        ? WebDavCredentialCipher.decryptPassword(cipher, masterKey)
        : plainFallback;
    return WebDavConfig(
      serverUrl: json['serverUrl'] as String? ?? '',
      username: json['username'] as String? ?? '',
      password: resolvedPassword,
      remoteDirectory: json['remoteDirectory'] as String? ?? '/mellow_music/',
      backupFileName:
          json['backupFileName'] as String? ?? 'mellow_sync_snapshot.json',
      autoSyncInterval: Duration(
        minutes: (json['autoSyncIntervalMinutes'] as num?)?.toInt() ?? 30,
      ),
      isAutoSyncEnabled: json['isAutoSyncEnabled'] as bool? ?? false,
    );
  }

  /// 判断主机是否为本地回环或 RFC1918 内网地址
  static bool isPrivateOrLoopbackHost(String host) {
    final clean = host.trim().toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
    if (clean.isEmpty) return false;
    if (clean == 'localhost' ||
        clean == '127.0.0.1' ||
        clean == '::1' ||
        clean == '0.0.0.0' ||
        clean.endsWith('.local') ||
        clean.endsWith('.lan') ||
        clean.endsWith('.internal')) {
      return true;
    }

    final parts = clean.split('.');
    if (parts.length == 4) {
      final a = int.tryParse(parts[0]);
      final b = int.tryParse(parts[1]);
      final c = int.tryParse(parts[2]);
      final d = int.tryParse(parts[3]);
      if (a == null || b == null || c == null || d == null) return false;
      if (a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255) {
        return false;
      }
      if (a == 10 || a == 127) return true;
      if (a == 192 && b == 168) return true;
      if (a == 172 && b >= 16 && b <= 31) return true;
      if (a == 169 && b == 254) return true;
    }
    return false;
  }

  /// 是否使用安全的 HTTPS 或内网私网端点
  bool get isPrivateNetworkHost {
    final uri = Uri.tryParse(serverUrl.trim());
    if (uri == null || uri.host.isEmpty) return false;
    return isPrivateOrLoopbackHost(uri.host);
  }

  /// 阻断级安全告警：公网非内网地址未使用 https:// 时返回明确安全拒绝提示
  String? get securityWarning {
    final raw = serverUrl.trim();
    if (raw.isEmpty) return 'WebDAV 服务器地址不能为空';
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return 'WebDAV 服务器地址格式无效，请使用 https:// 开头的有效地址';
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'https') return null;
    if (scheme != 'http') {
      return '不支持的协议 "$scheme"，请使用 https://';
    }
    if (!isPrivateOrLoopbackHost(uri.host)) {
      return '安全告警：公网 WebDAV 地址 (${uri.host}) 禁止使用明文 http://，请升级为 https:// 以防账号密码泄露';
    }
    return null;
  }

  /// 非阻断提示（如局域网 NAS 使用 http:// 时的友好提示）
  String? get advisoryWarning {
    final uri = Uri.tryParse(serverUrl.trim());
    if (uri != null &&
        uri.scheme.toLowerCase() == 'http' &&
        isPrivateOrLoopbackHost(uri.host)) {
      return '当前使用局域网明文 HTTP 连接，建议仅在受信任家庭/办公内网环境使用';
    }
    return null;
  }

  /// 是否已配置基本端点与账号
  bool get isConfigured =>
      serverUrl.trim().isNotEmpty && username.trim().isNotEmpty;

  /// 组合生成完整的目标备份文件 URL
  Uri get fullBackupUri {
    var base = serverUrl.trim();
    if (!base.endsWith('/')) {
      base += '/';
    }
    var dir = remoteDirectory.trim();
    if (dir.startsWith('/')) {
      dir = dir.substring(1);
    }
    if (!dir.endsWith('/') && dir.isNotEmpty) {
      dir += '/';
    }
    return Uri.parse('$base$dir$backupFileName');
  }

  /// 远程目录 URI（用于 MKCOL 创建目录）
  Uri get remoteDirectoryUri {
    var base = serverUrl.trim();
    if (!base.endsWith('/')) {
      base += '/';
    }
    var dir = remoteDirectory.trim();
    if (dir.startsWith('/')) {
      dir = dir.substring(1);
    }
    if (!dir.endsWith('/') && dir.isNotEmpty) {
      dir += '/';
    }
    return Uri.parse('$base$dir');
  }

  /// HTTP Basic Auth 认证头
  Map<String, String> get authHeaders {
    final credentials = '$username:$password';
    final token = base64Encode(utf8.encode(credentials));
    return {
      'Authorization': 'Basic $token',
    };
  }
}

/// WebDAV 同步操作结果
class WebDavSyncResult {
  final bool isSuccess;
  final String message;
  final SyncSnapshot? snapshot;
  final DateTime? syncedAt;
  final int? statusCode;

  SyncSnapshot? get data => snapshot;
  String? get error => isSuccess ? null : message;

  const WebDavSyncResult({
    required this.isSuccess,
    required this.message,
    this.snapshot,
    this.syncedAt,
    this.statusCode,
  });

  factory WebDavSyncResult.success(SyncSnapshot snapshot, {String? msg}) =>
      WebDavSyncResult(
        isSuccess: true,
        message: msg ?? '同步成功',
        snapshot: snapshot,
        syncedAt: DateTime.now(),
        statusCode: 200,
      );

  factory WebDavSyncResult.failed(String message, {int? statusCode}) =>
      WebDavSyncResult(
        isSuccess: false,
        message: message,
        statusCode: statusCode,
      );
}

/// WebDAV 云端备份与双向同步服务
class WebDavSyncService extends ChangeNotifier {
  /// 便捷静态上传快照方法
  static Future<WebDavSyncResult> uploadSnapshotDirect(
    WebDavConfig config,
    SyncSnapshot snapshot, {
    http.Client? client,
  }) async {
    final service = WebDavSyncService(config: config, client: client);
    try {
      return await service.uploadSnapshot(snapshot);
    } finally {
      service.dispose();
    }
  }

  /// 便捷静态拉取快照方法
  static Future<WebDavSyncResult> downloadSnapshotDirect(
    WebDavConfig config, {
    http.Client? client,
  }) async {
    final service = WebDavSyncService(config: config, client: client);
    try {
      final snapshot = await service.downloadSnapshot();
      if (snapshot != null) {
        return WebDavSyncResult.success(snapshot);
      } else if (service.errorMessage != null) {
        return WebDavSyncResult.failed(service.errorMessage!);
      } else {
        return WebDavSyncResult.failed('云端暂无备份快照或已被清理');
      }
    } finally {
      service.dispose();
    }
  }

  final http.Client _client;
  final bool _isCustomClient;

  WebDavConfig config;
  WebDavSyncStatus _status = WebDavSyncStatus.idle;
  String? _errorMessage;
  DateTime? _lastSyncTime;
  Timer? _autoSyncTimer;
  bool _isSyncing = false;
  bool _isDisposed = false;
  int _autoSyncGeneration = 0;

  WebDavSyncService({
    required this.config,
    http.Client? client,
  })  : _client = client ?? http.Client(),
        _isCustomClient = client != null;

  WebDavSyncStatus get status => _status;
  String? get errorMessage => _errorMessage;
  DateTime? get lastSyncTime => _lastSyncTime;
  bool get isSyncing => _isSyncing;
  bool get isDisposed => _isDisposed;

  void updateConfig(WebDavConfig newConfig) {
    if (_isDisposed) return;
    config = newConfig;
    notifyListeners();
  }

  void _setStatus(WebDavSyncStatus newStatus, {String? error}) {
    _status = newStatus;
    _errorMessage = error;
    if (_isDisposed) return;
    notifyListeners();
  }

  /// 统一发送无需读取 body 的 WebDAV 控制请求，并强制排空流释放连接槽
  Future<int> _sendWithoutBody(
    String method,
    Uri uri, {
    Map<String, String>? extraHeaders,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (_isDisposed) {
      throw StateError('WebDavSyncService 已释放，无法发送请求');
    }
    final request = http.Request(method, uri)
      ..headers.addAll({
        ...config.authHeaders,
        ...?extraHeaders,
      });
    final response = await _client.send(request).timeout(timeout);
    try {
      return response.statusCode;
    } finally {
      await response.stream.drain<void>();
    }
  }

  /// 测试 WebDAV 连接与鉴权可用性
  Future<bool> testConnection() async {
    if (_isDisposed) return false;
    final secWarning = config.securityWarning;
    if (secWarning != null) {
      _setStatus(WebDavSyncStatus.failed, error: secWarning);
      return false;
    }

    _setStatus(WebDavSyncStatus.connecting);
    try {
      final uri = config.remoteDirectoryUri;
      int statusCode;
      try {
        statusCode = await _sendWithoutBody(
          'PROPFIND',
          uri,
          extraHeaders: const {'Depth': '0'},
        );
      } catch (_) {
        if (_isDisposed) return false;
        // 部分 WebDAV 服务器不支持根 PROPFIND，使用 HEAD 重试
        final headRes = await _client
            .head(uri, headers: config.authHeaders)
            .timeout(const Duration(seconds: 10));
        if (_isDisposed) return false;
        if (headRes.statusCode >= 200 && headRes.statusCode < 400) {
          _setStatus(WebDavSyncStatus.idle);
          return true;
        }
        _setStatus(
          WebDavSyncStatus.failed,
          error: '连接测试失败: HTTP ${headRes.statusCode}',
        );
        return false;
      }

      if (_isDisposed) return false;
      if (statusCode >= 200 && statusCode < 400) {
        _setStatus(WebDavSyncStatus.idle);
        return true;
      } else if (statusCode == 404) {
        // 目录尚不存在，但服务器连接与认证成功
        _setStatus(WebDavSyncStatus.idle);
        return true;
      } else if (statusCode == 401) {
        _setStatus(WebDavSyncStatus.failed, error: 'WebDAV 账号或应用密码错误 (401)');
        return false;
      } else {
        _setStatus(
          WebDavSyncStatus.failed,
          error: '服务器返回异常状态码: $statusCode',
        );
        return false;
      }
    } catch (e) {
      if (_isDisposed) return false;
      _setStatus(WebDavSyncStatus.failed, error: '无法连接到 WebDAV 服务器: $e');
      return false;
    }
  }

  /// 确保远程目录存在（若不存在则尝试创建 MKCOL）
  Future<bool> _ensureRemoteDirectory() async {
    if (_isDisposed) return false;
    try {
      final statusCode = await _sendWithoutBody('MKCOL', config.remoteDirectoryUri);
      // 201 Created 代表创建成功，405 Method Not Allowed 代表目录已存在
      return statusCode == 201 ||
          statusCode == 405 ||
          (statusCode >= 200 && statusCode < 300);
    } catch (_) {
      return false;
    }
  }

  /// 删除远程备份文件（供清理或测试使用，同样强制 drain 释放流）
  Future<bool> deleteRemoteBackup() async {
    if (_isDisposed) return false;
    final secWarning = config.securityWarning;
    if (secWarning != null) {
      _setStatus(WebDavSyncStatus.failed, error: secWarning);
      return false;
    }
    try {
      final statusCode = await _sendWithoutBody('DELETE', config.fullBackupUri);
      return (statusCode >= 200 && statusCode < 300) || statusCode == 404;
    } catch (_) {
      return false;
    }
  }

  /// 上传数据快照到 WebDAV
  Future<WebDavSyncResult> uploadSnapshot(SyncSnapshot snapshot) async {
    if (_isDisposed) {
      return WebDavSyncResult.failed('WebDAV 同步服务已释放');
    }
    final secWarning = config.securityWarning;
    if (secWarning != null) {
      _setStatus(WebDavSyncStatus.failed, error: secWarning);
      return WebDavSyncResult.failed(secWarning);
    }

    _setStatus(WebDavSyncStatus.uploading);
    try {
      await _ensureRemoteDirectory();
      if (_isDisposed) {
        return WebDavSyncResult.failed('WebDAV 同步服务已释放');
      }
      final targetUri = config.fullBackupUri;
      final rawData = snapshot.toRawJson();

      final res = await _client
          .put(
            targetUri,
            headers: {
              ...config.authHeaders,
              'Content-Type': 'application/json; charset=utf-8',
            },
            body: utf8.encode(rawData),
          )
          .timeout(const Duration(seconds: 25));

      if (_isDisposed) {
        return WebDavSyncResult.failed('WebDAV 同步服务已释放');
      }
      if (res.statusCode >= 200 && res.statusCode < 300) {
        _lastSyncTime = DateTime.now();
        _setStatus(WebDavSyncStatus.success);
        return WebDavSyncResult.success(snapshot, msg: '快照成功上传至云端');
      } else {
        final errMsg = '上传快照失败: HTTP ${res.statusCode} ${res.body}';
        _setStatus(WebDavSyncStatus.failed, error: errMsg);
        return WebDavSyncResult.failed(errMsg, statusCode: res.statusCode);
      }
    } catch (e) {
      final errMsg = '上传快照网络异常: $e';
      if (!_isDisposed) {
        _setStatus(WebDavSyncStatus.failed, error: errMsg);
      }
      return WebDavSyncResult.failed(errMsg);
    }
  }

  /// 从 WebDAV 拉取最新快照
  Future<SyncSnapshot?> downloadSnapshot() async {
    if (_isDisposed) return null;
    final secWarning = config.securityWarning;
    if (secWarning != null) {
      _setStatus(WebDavSyncStatus.failed, error: secWarning);
      return null;
    }

    _setStatus(WebDavSyncStatus.downloading);
    try {
      final targetUri = config.fullBackupUri;
      final res = await _client
          .get(
            targetUri,
            headers: config.authHeaders,
          )
          .timeout(const Duration(seconds: 25));

      if (_isDisposed) return null;
      if (res.statusCode == 200) {
        final bodyStr = utf8.decode(res.bodyBytes);
        final snapshot = SyncSnapshot.fromRawJson(bodyStr);
        _setStatus(WebDavSyncStatus.idle);
        return snapshot;
      } else if (res.statusCode == 404) {
        // 云端尚无快照备份
        _setStatus(WebDavSyncStatus.idle);
        return null;
      } else {
        _setStatus(
          WebDavSyncStatus.failed,
          error: '拉取快照失败: HTTP ${res.statusCode}',
        );
        return null;
      }
    } catch (e) {
      if (!_isDisposed) {
        _setStatus(WebDavSyncStatus.failed, error: '拉取快照网络异常: $e');
      }
      return null;
    }
  }

  /// 核心双向同步（拉取 -> Last-Write-Wins 冲突合并 -> 回传最新快照）
  Future<WebDavSyncResult> sync(SyncSnapshot localSnapshot) async {
    if (_isDisposed) {
      return WebDavSyncResult.failed('WebDAV 同步服务已释放');
    }
    final secWarning = config.securityWarning;
    if (secWarning != null) {
      _setStatus(WebDavSyncStatus.failed, error: secWarning);
      return WebDavSyncResult.failed(secWarning);
    }

    if (_isSyncing) {
      return WebDavSyncResult.failed('当前已有同步任务正在进行');
    }
    _isSyncing = true;
    try {
      // 1. 尝试下载云端快照
      final remoteSnapshot = await downloadSnapshot();
      if (_isDisposed) {
        return WebDavSyncResult.failed('WebDAV 同步服务已释放');
      }

      SyncSnapshot mergedSnapshot;
      if (remoteSnapshot == null) {
        if (_status == WebDavSyncStatus.failed && _errorMessage != null) {
          return WebDavSyncResult.failed(_errorMessage!);
        }
        // 云端没有快照，直接将本地数据作为基准上传
        mergedSnapshot = localSnapshot;
      } else {
        // 2. 执行 Last-Write-Wins 冲突解决与合并
        _setStatus(WebDavSyncStatus.merging);
        mergedSnapshot = localSnapshot.merge(remoteSnapshot);
      }

      // 3. 上传合并后的全量数据快照
      final uploadRes = await uploadSnapshot(mergedSnapshot);
      if (_isDisposed) {
        return WebDavSyncResult.failed('WebDAV 同步服务已释放');
      }
      if (uploadRes.isSuccess) {
        _lastSyncTime = DateTime.now();
        _setStatus(WebDavSyncStatus.success);
        return WebDavSyncResult.success(
          mergedSnapshot,
          msg: remoteSnapshot == null ? '首次备份成功' : '云端与本地双向同步合并成功',
        );
      } else {
        return uploadRes;
      }
    } catch (e) {
      final msg = '双向同步异常: $e';
      if (!_isDisposed) {
        _setStatus(WebDavSyncStatus.failed, error: msg);
      }
      return WebDavSyncResult.failed(msg);
    } finally {
      _isSyncing = false;
    }
  }

  /// 启动自动定时同步
  void startAutoSync({
    required Future<SyncSnapshot> Function() localSnapshotProvider,
    required Future<void> Function(SyncSnapshot merged) onMerged,
  }) {
    stopAutoSync();
    if (_isDisposed || !config.isAutoSyncEnabled) return;

    final generation = ++_autoSyncGeneration;
    _autoSyncTimer = Timer.periodic(config.autoSyncInterval, (timer) async {
      if (_isDisposed || _autoSyncGeneration != generation || _isSyncing) {
        return;
      }
      try {
        final local = await localSnapshotProvider();
        if (_isDisposed || _autoSyncGeneration != generation) return;
        final result = await sync(local);
        if (_isDisposed || _autoSyncGeneration != generation) return;
        if (result.isSuccess && result.snapshot != null) {
          await onMerged(result.snapshot!);
        }
      } catch (e) {
        debugPrint('[WebDAV AutoSync Error]: $e');
      }
    });
  }

  /// 停止自动定时同步（同步递增代数使在途回调立即失效）
  void stopAutoSync() {
    _autoSyncGeneration++;
    _autoSyncTimer?.cancel();
    _autoSyncTimer = null;
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    stopAutoSync();
    if (!_isCustomClient) {
      _client.close();
    }
    super.dispose();
  }
}
