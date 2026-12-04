import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import '../services/version_check_service.dart';
import '../storage/storage_service.dart';
import 'sync_data_model.dart';

/// 请求体大小超限异常 (HTTP 413 Payload Too Large)
class _PayloadTooLargeException implements Exception {
  const _PayloadTooLargeException();
}

/// 外部设备未配对直连推送的确认请求上下文
class LanPushRequestInfo {
  final String remoteIp;
  final String deviceId;
  final String deviceName;
  final int payloadBytes;
  final bool isLxSyncFormat;

  const LanPushRequestInfo({
    required this.remoteIp,
    required this.deviceId,
    required this.deviceName,
    required this.payloadBytes,
    this.isLxSyncFormat = false,
  });
}

/// 局域网在线设备信息
class LanDevice {
  final String id;
  final String name;
  final String ip;
  final int port;
  final String version;
  final String? authKey;
  final String? os;
  final String? deviceType;
  final bool requiresPairing;
  final DateTime lastSeen;

  const LanDevice({
    required this.id,
    required this.name,
    required this.ip,
    this.port = 23332,
    this.version = '1.0.0',
    this.authKey,
    this.os,
    this.deviceType,
    this.requiresPairing = true,
    required this.lastSeen,
  });

  LanDevice copyWith({
    String? id,
    String? name,
    String? ip,
    int? port,
    String? version,
    String? authKey,
    String? os,
    String? deviceType,
    bool? requiresPairing,
    DateTime? lastSeen,
  }) {
    return LanDevice(
      id: id ?? this.id,
      name: name ?? this.name,
      ip: ip ?? this.ip,
      port: port ?? this.port,
      version: version ?? this.version,
      authKey: authKey ?? this.authKey,
      os: os ?? this.os,
      deviceType: deviceType ?? this.deviceType,
      requiresPairing: requiresPairing ?? this.requiresPairing,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'ip': ip,
        'port': port,
        'version': version,
        if (authKey != null) 'authKey': authKey,
        if (os != null) 'os': os,
        if (deviceType != null) 'deviceType': deviceType,
        'requiresPairing': requiresPairing,
        'lastSeen': lastSeen.toIso8601String(),
      };

  factory LanDevice.fromJson(Map<String, dynamic> json, {String? fallbackIp}) {
    final rawOs = json['os'] as String?;
    final rawType = json['deviceType'] as String?;
    final name =
        json['deviceName'] as String? ?? json['name'] as String? ?? '未知设备';
    final id =
        json['deviceId'] as String? ?? json['id'] as String? ?? 'unknown';

    // 智能启发式推断 OS
    String resolvedOs = rawOs ?? '';
    if (resolvedOs.isEmpty) {
      final lower = '${name.toLowerCase()} ${id.toLowerCase()}';
      if (lower.contains('windows') || lower.contains('win')) {
        resolvedOs = 'windows';
      } else if (lower.contains('mac') ||
          lower.contains('darwin') ||
          lower.contains('apple')) {
        resolvedOs = 'macos';
      } else if (lower.contains('android')) {
        resolvedOs = 'android';
      } else if (lower.contains('iphone') ||
          lower.contains('ios') ||
          lower.contains('ipad')) {
        resolvedOs = 'ios';
      } else if (lower.contains('linux')) {
        resolvedOs = 'linux';
      } else if (lower.contains('desktop')) {
        resolvedOs = 'desktop';
      }
    }

    // 智能启发式推断 DeviceType
    String resolvedType = rawType ?? '';
    if (resolvedType.isEmpty) {
      final lower = '${name.toLowerCase()} ${id.toLowerCase()}';
      if (lower.contains('phone') ||
          lower.contains('android') ||
          lower.contains('iphone')) {
        resolvedType = 'mobile';
      } else if (lower.contains('ipad') ||
          lower.contains('tablet') ||
          lower.contains('pad')) {
        resolvedType = 'tablet';
      } else {
        resolvedType = 'desktop';
      }
    }

    final allowDirectPush = json['allowDirectPush'] as bool? ?? false;
    final requiresPairing =
        json['requiresPairing'] as bool? ?? !allowDirectPush;

    return LanDevice(
      id: id,
      name: name,
      ip: json['ip'] as String? ?? fallbackIp ?? '127.0.0.1',
      port: (json['port'] as num?)?.toInt() ?? 23332,
      version: json['version'] as String? ?? '1.0.0',
      authKey: json['authKey'] as String?,
      os: resolvedOs.isNotEmpty ? resolvedOs : null,
      deviceType: resolvedType.isNotEmpty ? resolvedType : null,
      requiresPairing: requiresPairing,
      lastSeen: DateTime.now(),
    );
  }

  /// 友好的操作系统显示名称
  String get displayOsName {
    final o = (os ?? '').toLowerCase();
    if (o.contains('win')) return 'Windows';
    if (o.contains('mac') || o.contains('darwin')) return 'macOS';
    if (o.contains('android')) return 'Android';
    if (o.contains('ios') || o.contains('iphone')) return 'iOS';
    if (o.contains('linux')) return 'Linux';
    if (name.toLowerCase().contains('windows') ||
        name.toLowerCase().contains('win')) {
      return 'Windows';
    }
    if (name.toLowerCase().contains('mac') ||
        name.toLowerCase().contains('darwin')) {
      return 'macOS';
    }
    return '通用设备';
  }

  /// 友好的设备形态类型名称
  String get displayDeviceTypeName {
    final t = (deviceType ?? '').toLowerCase();
    if (t.contains('mobile') || t.contains('phone')) return '智能手机';
    if (t.contains('tablet') || t.contains('pad')) return '平板电脑';
    return '桌面 PC / 工作站';
  }

  /// 系统专属品牌强调色
  Color get osBrandColor {
    final o = displayOsName;
    switch (o) {
      case 'Windows':
        return const Color(0xFF0078D4);
      case 'macOS':
        return const Color(0xFF0A84FF);
      case 'Android':
        return const Color(0xFF34A853);
      case 'iOS':
        return const Color(0xFF5856D6);
      case 'Linux':
        return const Color(0xFFE95420);
      default:
        return const Color(0xFF3B82F6);
    }
  }

  /// 设备主卡片大图标
  IconData get deviceIcon {
    final t = displayDeviceTypeName;
    if (t.contains('手机')) return Icons.phone_iphone_rounded;
    if (t.contains('平板')) return Icons.tablet_mac_rounded;
    if (displayOsName == 'macOS') return Icons.laptop_mac_rounded;
    return Icons.desktop_windows_rounded;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LanDevice &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          ip == other.ip &&
          port == other.port;

  @override
  int get hashCode => id.hashCode ^ ip.hashCode ^ port.hashCode;
}

/// 局域网配对协议信息 (兼容 SPEC 7.2 lxsync:// 协议)
class LanPairingInfo {
  final String ip;
  final int port;
  final String authKey;
  final String? deviceName;

  const LanPairingInfo({
    required this.ip,
    this.port = 23332,
    required this.authKey,
    this.deviceName,
  });

  /// 解析二维码或直连字符串：lxsync://192.168.x.x:23332?key=AUTH_KEY&name=...
  static LanPairingInfo? fromUri(String uriString) {
    try {
      final uri = Uri.parse(uriString.trim());
      if (uri.scheme != 'lxsync') return null;

      final ip = uri.host;
      if (ip.isEmpty) return null;

      final port = uri.port != 0 ? uri.port : 23332;
      final key = uri.queryParameters['key'] ?? '';
      final name =
          uri.queryParameters['name'] ?? uri.queryParameters['deviceName'];

      return LanPairingInfo(
        ip: ip,
        port: port,
        authKey: key,
        deviceName: name,
      );
    } catch (_) {
      return null;
    }
  }

  /// 转换为标准配对 URI
  String toUri() {
    final queryParams = <String, String>{'key': authKey};
    if (deviceName != null && deviceName!.isNotEmpty) {
      queryParams['name'] = deviceName!;
    }
    final query = queryParams.entries
        .map((e) => '${e.key}=${Uri.encodeComponent(e.value)}')
        .join('&');
    return 'lxsync://$ip:$port?$query';
  }
}

/// 局域网直连同步服务端 (监听端口并处理握手、配对与强制鉴权快照投送)
class LanSyncServer {
  /// 单次请求最大字节限制 (10MB)，防止恶意超大报文导致 OOM
  static const int maxRequestBodyBytes = 10 * 1024 * 1024;

  static String resolveDefaultDeviceName() {
    if (kIsWeb) return 'Mellow Web';
    if (Platform.isAndroid) return 'Mellow Android';
    if (Platform.isIOS) return 'Mellow iOS';
    if (Platform.isMacOS) return 'Mellow macOS';
    if (Platform.isWindows) return 'Mellow Windows';
    if (Platform.isLinux) return 'Mellow Linux';
    return 'Mellow Device';
  }

  static String _generateDefaultDeviceId() {
    final rng = Random.secure();
    final suffix = 100000 + rng.nextInt(900000);
    return 'mellow-$suffix';
  }

  /// 优先从 StorageService 读取长期持久化的稳定本机 deviceId；未初始化测试环境自动安全降级
  static String _resolveStableDeviceId() {
    try {
      return StorageService.instance.getDeviceId();
    } catch (_) {
      return _generateDefaultDeviceId();
    }
  }

  HttpServer? _server;
  StreamSubscription<HttpRequest>? _serverSub;
  int _port = 23332;
  String _authKey = '';
  bool _requireExplicitAuth = true;
  String _deviceName = resolveDefaultDeviceName();
  String _deviceId = '';
  bool _isDisposed = false;

  /// 已通过用户确认或配对认证的外部信任设备集合 (`ip|deviceId`)
  final Set<String> _trustedDeviceKeys = {};

  /// 外部未信任设备首次无密钥推送的确认回调（仅在 allowLanDirectPush=true 时触发）
  Future<bool> Function(LanPushRequestInfo info)? onConfirmUntrustedPush;

  final StreamController<SyncSnapshot> _incomingSnapshotController =
      StreamController<SyncSnapshot>.broadcast();

  Stream<SyncSnapshot> get onSnapshotReceived =>
      _incomingSnapshotController.stream;

  bool get isRunning => _server != null;
  int get port => _port;
  String get authKey => _authKey;
  String get deviceId =>
      _deviceId.isNotEmpty ? _deviceId : (_deviceId = _resolveStableDeviceId());
  String get deviceName => _deviceName;
  Set<String> get trustedDeviceKeys => Set.unmodifiable(_trustedDeviceKeys);

  /// 安全默认关闭免密直推，强制要求配对密钥鉴权
  bool allowLanDirectPush = false;

  void clearTrustedDevices() => _trustedDeviceKeys.clear();

  /// 启动内置 HTTP 同步服务端
  Future<int> start({
    dynamic address,
    int port = 23332,
    String? authKey,
    bool allowLanDirectPush = false,
    String? deviceName,
    String? deviceId,
    Future<bool> Function(LanPushRequestInfo info)? onConfirmUntrustedPush,
  }) async {
    await stop();
    _port = port;
    this.allowLanDirectPush = allowLanDirectPush;
    if (onConfirmUntrustedPush != null) {
      this.onConfirmUntrustedPush = onConfirmUntrustedPush;
    }

    final cleanAuth = authKey?.trim() ?? '';
    _authKey = cleanAuth.isNotEmpty ? cleanAuth : _generateRandomKey();
    _requireExplicitAuth = !allowLanDirectPush || cleanAuth.isNotEmpty;

    _deviceName = (deviceName != null && deviceName.trim().isNotEmpty)
        ? deviceName.trim()
        : resolveDefaultDeviceName();
    if (deviceId != null && deviceId.trim().isNotEmpty) {
      _deviceId = deviceId.trim();
    } else {
      _deviceId = _resolveStableDeviceId();
    }
    _trustedDeviceKeys.clear();

    final bindAddress = address ?? InternetAddress.anyIPv4;
    _server = await HttpServer.bind(bindAddress, _port);
    _port = _server!.port;
    _serverSub = _server!.listen(_handleRequest);
    return _port;
  }

  /// 恒定时间字符串比对，防止密钥逐字符时序侧信道探测
  static bool _constantTimeEquals(String a, String b) {
    final bytesA = utf8.encode(a);
    final bytesB = utf8.encode(b);
    if (bytesA.length != bytesB.length) return false;
    var diff = 0;
    for (var i = 0; i < bytesA.length; i++) {
      diff |= bytesA[i] ^ bytesB[i];
    }
    return diff == 0;
  }

  /// 受上限保护的流式请求体读取，超出 maxRequestBodyBytes 立即拒绝 (413)
  Future<Uint8List> _readRequestBodyBounded(HttpRequest request) async {
    if (request.contentLength > maxRequestBodyBytes) {
      throw const _PayloadTooLargeException();
    }
    final builder = BytesBuilder(copy: false);
    int totalBytes = 0;
    await for (final chunk in request) {
      totalBytes += chunk.length;
      if (totalBytes > maxRequestBodyBytes) {
        throw const _PayloadTooLargeException();
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// 请求分发处理（严禁响应 Access-Control-Allow-Origin: * 跨域头）
  Future<void> _handleRequest(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method.toUpperCase();

    // 安全防线：拒绝一切浏览器跨域探测与 CORS 预检，防止恶意网页通过局域网 CSRF 攻击本机
    final originHeader = request.headers.value('origin');
    if (originHeader != null && originHeader.isNotEmpty) {
      request.response.statusCode = HttpStatus.forbidden;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': '禁止跨域访问局域网同步接口'}));
      await request.response.close();
      return;
    }

    if (method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }

    try {
      if (path == '/sync/hello' && method == 'GET') {
        // 1. SPEC 7.2 握手探针（绝不泄露 _authKey，准确上报宿主平台名与真实版本号）
        final payload = {
          'status': 'ok',
          'action': 'hello',
          'version': VersionCheckService().currentVersionName,
          'deviceId': deviceId,
          'deviceName': _deviceName,
          'os': kIsWeb ? 'web' : Platform.operatingSystem,
          'deviceType': !kIsWeb && (Platform.isAndroid || Platform.isIOS)
              ? 'mobile'
              : 'desktop',
          'port': _port,
          'allowDirectPush': allowLanDirectPush && !_requireExplicitAuth,
          'requiresPairing': !allowLanDirectPush,
        };
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(payload));
      } else if (path == '/sync/pair' && method == 'POST') {
        // 2. 配对校验
        final bodyBytes = await _readRequestBodyBounded(request);
        final data = jsonDecode(utf8.decode(bodyBytes));
        if (data is! Map<String, dynamic>) {
          request.response.statusCode = HttpStatus.badRequest;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'error': '请求格式错误'}));
          return;
        }
        final reqKey = data['key'] as String? ?? '';
        if (reqKey.isNotEmpty && _constantTimeEquals(reqKey, _authKey)) {
          final remoteIp =
              request.connectionInfo?.remoteAddress.address ?? 'unknown';
          final peerDeviceId = data['deviceId'] as String?;
          if (peerDeviceId != null && peerDeviceId.isNotEmpty) {
            _trustedDeviceKeys.add('$remoteIp|$peerDeviceId');
          }
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({
            'status': 'paired',
            'deviceId': _deviceId,
            'deviceName': _deviceName,
          }));
        } else {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'error': '配对密钥错误'}));
        }
      } else if (path == '/sync/push' && method == 'POST') {
        // 3. 接收快照数据投送（强制鉴权与未信任设备首次确认）
        final reqKey = request.headers.value('x-auth-key') ??
            request.uri.queryParameters['key'];
        final hasKeyProvided = reqKey != null && reqKey.isNotEmpty;
        final isKeyMatched =
            hasKeyProvided && _constantTimeEquals(reqKey, _authKey);

        // 若携带了错误密钥，或处于默认非直连模式且未通过密钥校验，立即 401 拒绝（先鉴权后读体防爆内存）
        if ((hasKeyProvided && !isKeyMatched) ||
            (!allowLanDirectPush && !isKeyMatched)) {
          request.response.statusCode = HttpStatus.unauthorized;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'error': '未授权的投送请求，需要有效的配对密钥'}));
          return;
        }

        final bodyBytes = await _readRequestBodyBounded(request);
        final decoded = jsonDecode(utf8.decode(bodyBytes));
        if (decoded is! Map<String, dynamic>) {
          request.response.statusCode = HttpStatus.badRequest;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'error': '无效的 JSON 快照负载'}));
          return;
        }

        final isLxSync = decoded['action'] == 'sync_list';
        final senderDeviceId =
            decoded['deviceId']?.toString() ?? (isLxSync ? 'lx-peer' : 'unknown');
        final senderDeviceName = decoded['deviceName']?.toString() ??
            (isLxSync ? 'LX-Client' : '未知外部设备');
        final remoteIp =
            request.connectionInfo?.remoteAddress.address ?? 'unknown';
        final trustKey = '$remoteIp|$senderDeviceId';

        // 若密钥已匹配，记录信任设备；若为显式开启直连且无密钥的外部设备，检查信任列表与首次确认回调
        if (isKeyMatched) {
          _trustedDeviceKeys.add(trustKey);
        } else if (!_trustedDeviceKeys.contains(trustKey)) {
          if (onConfirmUntrustedPush != null) {
            final approved = await onConfirmUntrustedPush!(
              LanPushRequestInfo(
                remoteIp: remoteIp,
                deviceId: senderDeviceId,
                deviceName: senderDeviceName,
                payloadBytes: bodyBytes.length,
                isLxSyncFormat: isLxSync,
              ),
            );
            if (!approved) {
              request.response.statusCode = HttpStatus.forbidden;
              request.response.headers.contentType = ContentType.json;
              request.response.write(jsonEncode({'error': '外部未信任设备推送已被拒绝'}));
              return;
            }
            _trustedDeviceKeys.add(trustKey);
          } else if (_requireExplicitAuth) {
            request.response.statusCode = HttpStatus.unauthorized;
            request.response.headers.contentType = ContentType.json;
            request.response.write(jsonEncode({'error': '未授权的外部推送请求'}));
            return;
          }
        }

        final SyncSnapshot snapshot = isLxSync
            ? SyncSnapshot.fromLxSyncPayload(
                decoded,
                deviceId: senderDeviceId,
                deviceName: senderDeviceName,
              )
            : SyncSnapshot.fromJson(decoded);

        if (!_incomingSnapshotController.isClosed) {
          _incomingSnapshotController.add(snapshot);
        }

        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'status': 'received'}));
      } else {
        request.response.statusCode = HttpStatus.notFound;
        request.response.write('Not Found');
      }
    } on _PayloadTooLargeException {
      request.response.statusCode = HttpStatus.requestEntityTooLarge;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': '请求体大小超过 10MB 限制'}));
    } on FormatException catch (e) {
      request.response.statusCode = HttpStatus.badRequest;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': 'JSON 解析失败: ${e.message}'}));
    } catch (e) {
      request.response.statusCode = HttpStatus.internalServerError;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': e.toString()}));
    } finally {
      await request.response.close();
    }
  }

  /// 停止服务端
  Future<void> stop() async {
    if (_serverSub != null) {
      await _serverSub!.cancel();
      _serverSub = null;
    }
    if (_server != null) {
      await _server!.close(force: true);
      _server = null;
    }
  }

  /// 使用密码学安全随机数生成器 Random.secure() 生成 8 位强配对密钥
  String _generateRandomKey() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rng = Random.secure();
    final buffer = StringBuffer();
    for (int i = 0; i < 8; i++) {
      buffer.write(chars[rng.nextInt(chars.length)]);
    }
    return buffer.toString();
  }

  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    stop();
    if (!_incomingSnapshotController.isClosed) {
      _incomingSnapshotController.close();
    }
  }
}

/// 局域网直连同步客户端 (支持握手探测、扫码直连、快照投送)
class LanSyncClient {
  final http.Client _client;
  final bool _isCustomClient;

  LanSyncClient({http.Client? client})
      : _client = client ?? http.Client(),
        _isCustomClient = client != null;

  /// 向对端发送握手探针 (/sync/hello)
  Future<LanDevice?> pingDevice(
    String host, {
    int port = 23332,
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    try {
      final uri = Uri.parse('http://$host:$port/sync/hello');
      final res = await _client.get(uri).timeout(timeout);
      if (res.statusCode == 200) {
        final json =
            jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
        return LanDevice.fromJson(json, fallbackIp: host);
      }
    } catch (_) {}
    return null;
  }

  /// 设备配对验证
  Future<bool> pair(
    String host, {
    int port = 23332,
    required String authKey,
    String? deviceId,
  }) async {
    try {
      String? localId = deviceId;
      if (localId == null || localId.trim().isEmpty) {
        try {
          localId = StorageService.instance.getDeviceId();
        } catch (_) {}
      }
      final uri = Uri.parse('http://$host:$port/sync/pair');
      final res = await _client
          .post(
            uri,
            headers: {'Content-Type': 'application/json; charset=utf-8'},
            body: jsonEncode({
              'key': authKey,
              if (localId != null && localId.isNotEmpty) 'deviceId': localId,
            }),
          )
          .timeout(const Duration(seconds: 3));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// 投送数据快照至目标对端 (/sync/push)
  Future<bool> pushSnapshot(
    String host,
    SyncSnapshot snapshot, {
    int port = 23332,
    String? authKey,
  }) async {
    try {
      final uri = Uri.parse('http://$host:$port/sync/push');
      final headers = <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
      };
      if (authKey != null && authKey.isNotEmpty) {
        headers['x-auth-key'] = authKey;
      }

      final res = await _client
          .post(
            uri,
            headers: headers,
            body: utf8.encode(snapshot.toRawJson()),
          )
          .timeout(const Duration(seconds: 15));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// 投送 LX-Sync 格式报文至目标对端 (与现有 LX-Music 客户端双向互通)
  Future<bool> pushLxSyncPayload(
    String host,
    Map<String, dynamic> lxPayload, {
    int port = 23332,
    String? authKey,
  }) async {
    try {
      final uri = Uri.parse('http://$host:$port/sync/push');
      final headers = <String, String>{
        'Content-Type': 'application/json; charset=utf-8',
      };
      if (authKey != null && authKey.isNotEmpty) {
        headers['x-auth-key'] = authKey;
      }

      final res = await _client
          .post(
            uri,
            headers: headers,
            body: utf8.encode(jsonEncode(lxPayload)),
          )
          .timeout(const Duration(seconds: 15));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// 快速扫描指定网段内开启同步服务的设备 (严格透传 timeout 与受控并发)
  Future<List<LanDevice>> scanSubnet(
    String subnetPrefix, {
    int port = 23332,
    int start = 1,
    int end = 254,
    Duration timeout = const Duration(milliseconds: 400),
  }) async {
    final safeStart = start.clamp(1, 254);
    final safeEnd = end.clamp(safeStart, 254);
    final List<LanDevice> discovered = [];
    const batchSize = 36;

    for (int i = safeStart; i <= safeEnd; i += batchSize) {
      final currentEnd = (i + batchSize - 1).clamp(safeStart, safeEnd);
      final futures = <Future<void>>[];

      for (int j = i; j <= currentEnd; j++) {
        final ip = '$subnetPrefix.$j';
        futures.add(
          pingDevice(ip, port: port, timeout: timeout).then((dev) {
            if (dev != null) {
              discovered.add(dev);
            }
          }),
        );
      }

      await Future.wait(futures);
    }

    return discovered;
  }

  void dispose() {
    if (!_isCustomClient) {
      _client.close();
    }
  }
}

/// 局域网协同服务门面 (Facade: 服务端、客户端与配对管理统一中心)
class LanSyncService extends ChangeNotifier {
  static final LanSyncService instance = LanSyncService();

  final LanSyncServer server;
  final LanSyncClient client;

  final List<LanDevice> _discoveredDevices = [];
  bool _isScanning = false;
  String? _currentLocalIp;

  LanSyncService({
    LanSyncServer? server,
    LanSyncClient? client,
  })  : server = server ?? LanSyncServer(),
        client = client ?? LanSyncClient();

  List<LanDevice> get discoveredDevices =>
      List.unmodifiable(_discoveredDevices);
  bool get isScanning => _isScanning;
  bool get isServerRunning => server.isRunning;
  String get serverAuthKey => server.authKey;
  int get serverPort => server.port;
  String get deviceId => server.deviceId;
  String get currentLocalIp => _currentLocalIp ?? '127.0.0.1';
  Stream<SyncSnapshot> get onSnapshotReceived => server.onSnapshotReceived;

  /// 安全读取本地已持久化的局域网配对设备密钥表
  Map<String, String> get pairedDeviceKeys {
    try {
      return StorageService.instance.getPairedDeviceKeys();
    } catch (_) {
      return const {};
    }
  }

  /// 安全持久化指定局域网设备的配对密钥
  Future<bool> savePairedDeviceKey(String deviceId, String authKey) async {
    try {
      return await StorageService.instance.savePairedDeviceKey(deviceId, authKey);
    } catch (_) {
      return false;
    }
  }

  /// 向目标设备发起配对校验并在成功后持久化保存其密钥
  Future<bool> pairWithDevice(LanDevice device, String authKey) async {
    final ok = await client.pair(
      device.ip,
      port: device.port,
      authKey: authKey,
      deviceId: deviceId,
    );
    if (ok && device.id.isNotEmpty) {
      await savePairedDeviceKey(device.id, authKey);
    }
    return ok;
  }

  String get localOsName {
    if (kIsWeb) return 'Web';
    if (Platform.isWindows) return 'Windows';
    if (Platform.isMacOS) return 'macOS';
    if (Platform.isAndroid) return 'Android';
    if (Platform.isIOS) return 'iOS';
    if (Platform.isLinux) return 'Linux';
    return Platform.operatingSystem;
  }

  String get localDeviceTypeName {
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) return '移动手机';
    return '桌面 PC / 工作站';
  }

  /// 精确校验 IPv4 是否属于 RFC1918 私网地址段：
  /// - 10.0.0.0 ~ 10.255.255.255 (10.0.0.0/8)
  /// - 172.16.0.0 ~ 172.31.255.255 (172.16.0.0/12)
  /// - 192.168.0.0 ~ 192.168.255.255 (192.168.0.0/16)
  static bool isPrivateRfc1918Ipv4(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return false;
    final a = int.tryParse(parts[0]);
    final b = int.tryParse(parts[1]);
    final c = int.tryParse(parts[2]);
    final d = int.tryParse(parts[3]);
    if (a == null || b == null || c == null || d == null) return false;
    if (a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255) {
      return false;
    }
    if (a == 10) return true;
    if (a == 172 && b >= 16 && b <= 31) return true;
    if (a == 192 && b == 168) return true;
    return false;
  }

  /// 获取本机主物理局域网 IPv4 地址 (严格匹配 RFC1918 私网段，移动端优先识别 Wi-Fi 物理网卡)
  static Future<String> getLocalIPv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      // 1. 优先从 Wi-Fi / 有线网卡 (wlan, eth, en) 提取 RFC1918 私网 IP
      for (final interface in interfaces) {
        final name = interface.name.toLowerCase();
        if (name.startsWith('wlan') ||
            name.startsWith('en') ||
            name.startsWith('eth')) {
          for (final addr in interface.addresses) {
            final ip = addr.address;
            if (!addr.isLoopback && isPrivateRfc1918Ipv4(ip)) {
              return ip;
            }
          }
        }
      }
      // 2. 通用 RFC1918 私网网卡匹配
      for (final interface in interfaces) {
        for (final addr in interface.addresses) {
          final ip = addr.address;
          if (!addr.isLoopback && isPrivateRfc1918Ipv4(ip)) {
            return ip;
          }
        }
      }
      if (interfaces.isNotEmpty && interfaces.first.addresses.isNotEmpty) {
        return interfaces.first.addresses.first.address;
      }
    } catch (_) {}
    return '127.0.0.1';
  }

  /// 获取本机所有活动的本地 IPv4 地址集合（含 loopback 与 0.0.0.0）
  static Future<Set<String>> getAllLocalIPv4s() async {
    final ips = <String>{'127.0.0.1', 'localhost', '0.0.0.0'};
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: true,
        type: InternetAddressType.IPv4,
      );
      for (final interface in interfaces) {
        for (final addr in interface.addresses) {
          ips.add(addr.address);
        }
      }
    } catch (_) {}
    return ips;
  }

  /// 提取子网前缀 (例如 192.168.1.10 -> 192.168.1)
  static String getSubnetPrefix(String ip) {
    final parts = ip.split('.');
    if (parts.length == 4) {
      return '${parts[0]}.${parts[1]}.${parts[2]}';
    }
    return '192.168.1';
  }

  /// 确保本机局域网接收服务已按安全配置启动
  Future<int> ensureServerRunning({
    bool allowLanDirectPush = false,
    Future<bool> Function(LanPushRequestInfo info)? onConfirmUntrustedPush,
  }) async {
    _currentLocalIp = await getLocalIPv4();
    if (server.isRunning) {
      return server.port;
    }
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return 23332;
    }
    try {
      return await startServer(
        port: 23332,
        allowLanDirectPush: allowLanDirectPush,
        onConfirmUntrustedPush: onConfirmUntrustedPush,
      );
    } catch (_) {
      return await startServer(
        port: 0,
        allowLanDirectPush: allowLanDirectPush,
        onConfirmUntrustedPush: onConfirmUntrustedPush,
      );
    }
  }

  /// 启动本机服务（默认强制鉴权并生成基于 Random.secure() 的强配对密钥）
  Future<int> startServer({
    dynamic address,
    int port = 23332,
    String? authKey,
    bool allowLanDirectPush = false,
    String? deviceName,
    String? deviceId,
    Future<bool> Function(LanPushRequestInfo info)? onConfirmUntrustedPush,
  }) async {
    final assignedPort = await server.start(
      address: address,
      port: port,
      authKey: authKey,
      allowLanDirectPush: allowLanDirectPush,
      deviceName: deviceName,
      deviceId: deviceId,
      onConfirmUntrustedPush: onConfirmUntrustedPush,
    );
    notifyListeners();
    return assignedPort;
  }

  /// 停止本机服务
  Future<void> stopServer() async {
    await server.stop();
    notifyListeners();
  }

  /// 生成供扫码的配对 URI
  String generatePairingUri(String localIp) {
    final info = LanPairingInfo(
      ip: localIp,
      port: server.port,
      authKey: server.authKey,
      deviceName: server.deviceName,
    );
    return info.toUri();
  }

  /// 发现与扫描设备（自动剔除本机自身）
  Future<List<LanDevice>> scanNetwork(
    String subnetPrefix, {
    int port = 23332,
    int start = 1,
    int end = 254,
    Duration timeout = const Duration(milliseconds: 400),
  }) async {
    _isScanning = true;
    notifyListeners();
    try {
      final localIps = await getAllLocalIPv4s();
      if (_currentLocalIp != null) localIps.add(_currentLocalIp!);

      final devices = await client.scanSubnet(
        subnetPrefix,
        port: port,
        start: start,
        end: end,
        timeout: timeout,
      );

      // 严格双重过滤：剔除所有属于本机自身的节点，并自动回填已持久化配对密钥
      final savedKeys = pairedDeviceKeys;
      final remoteDevices = devices.where((dev) {
        final isLocalIpAndPort =
            localIps.contains(dev.ip) && dev.port == server.port;
        final isSelfDeviceId = server.isRunning && dev.id == server.deviceId;
        return !isLocalIpAndPort && !isSelfDeviceId;
      }).map((dev) {
        final savedKey = savedKeys[dev.id];
        if ((dev.authKey == null || dev.authKey!.isEmpty) &&
            savedKey != null &&
            savedKey.isNotEmpty) {
          return dev.copyWith(authKey: savedKey);
        }
        return dev;
      }).toList();

      _discoveredDevices.clear();
      _discoveredDevices.addAll(remoteDevices);
      return _discoveredDevices;
    } finally {
      _isScanning = false;
      notifyListeners();
    }
  }

  /// 向目标设备投送快照（自动复用或回写持久化配对密钥）
  Future<bool> pushToDevice(
    LanDevice device,
    SyncSnapshot snapshot, {
    String? authKey,
  }) async {
    final effectiveKey = (authKey != null && authKey.isNotEmpty)
        ? authKey
        : ((device.authKey != null && device.authKey!.isNotEmpty)
            ? device.authKey
            : pairedDeviceKeys[device.id]);
    final ok = await client.pushSnapshot(
      device.ip,
      snapshot,
      port: device.port,
      authKey: effectiveKey,
    );
    if (ok &&
        effectiveKey != null &&
        effectiveKey.isNotEmpty &&
        device.id.isNotEmpty) {
      await savePairedDeviceKey(device.id, effectiveKey);
    }
    return ok;
  }

  /// 向指定 IP/端口直接投送快照 (支持手动直连模式)
  Future<bool> pushToTarget(
    String host,
    SyncSnapshot snapshot, {
    int port = 23332,
    String? authKey,
  }) async {
    return client.pushSnapshot(
      host,
      snapshot,
      port: port,
      authKey: authKey,
    );
  }

  @override
  void dispose() {
    server.dispose();
    client.dispose();
    super.dispose();
  }
}
