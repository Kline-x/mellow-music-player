import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'lx_source_model.dart';
import 'lx_script_runner.dart';

import 'lx_js_bridge_stub.dart'
    if (dart.library.io) 'lx_js_bridge_io.dart'
    if (dart.library.js_interop) 'lx_js_bridge_web.dart' as platform;

/// 落雪 JS 沙箱脚本 `inited` 声明的单个平台能力描述
class LxSandboxSourceDeclaration {
  final String platformId;
  final String name;
  final String type;
  final List<String> actions;
  final List<AudioQuality> qualities;
  final Map<AudioQuality, String> rawQualityTokens;

  const LxSandboxSourceDeclaration({
    required this.platformId,
    required this.name,
    required this.type,
    required this.actions,
    required this.qualities,
    this.rawQualityTokens = const {},
  });

  static ({AudioQuality quality, int priority})? _parseSandboxQualityToken(
    String rawToken,
  ) {
    switch (rawToken.trim().toLowerCase()) {
      case '128k':
        return (quality: AudioQuality.k128k, priority: 100);
      case '320k':
        return (quality: AudioQuality.k320k, priority: 100);
      case '192k':
        return (quality: AudioQuality.k320k, priority: 50);
      case 'flac':
        return (quality: AudioQuality.flac, priority: 100);
      case 'lossless':
        return (quality: AudioQuality.flac, priority: 80);
      case 'sq':
        return (quality: AudioQuality.flac, priority: 60);
      case 'ape':
        return (quality: AudioQuality.flac, priority: 40);
      case 'flac24bit':
        return (quality: AudioQuality.flac24bit, priority: 100);
      case 'hires':
        return (quality: AudioQuality.flac24bit, priority: 90);
      case 'hi-res':
        return (quality: AudioQuality.flac24bit, priority: 80);
      case '24bit':
        return (quality: AudioQuality.flac24bit, priority: 70);
      case 'master':
        return (quality: AudioQuality.flac24bit, priority: 60);
      case 'jymaster':
        return (quality: AudioQuality.flac24bit, priority: 50);
      default:
        return null;
    }
  }

  factory LxSandboxSourceDeclaration.fromMap(
    String platformId,
    Map<String, dynamic> raw,
  ) {
    final rawActions = (raw['actions'] as List<dynamic>? ?? const [])
        .map((e) => e.toString().trim())
        .where((e) => e.isNotEmpty)
        .toList();
    // 兼容落雪官方拼写 `qualitys` 与常规拼写 `qualities`
    final rawQualities =
        (raw['qualitys'] as List<dynamic>? ?? raw['qualities'] as List<dynamic>? ?? const []);
    final qualities = <AudioQuality>[];
    final rawQualityTokens = <AudioQuality, String>{};
    final tokenPriorities = <AudioQuality, int>{};
    for (final q in rawQualities) {
      final token = q.toString().trim();
      if (token.isEmpty) continue;
      final match = _parseSandboxQualityToken(token);
      if (match == null) continue;
      final parsed = match.quality;
      if (!qualities.contains(parsed)) {
        qualities.add(parsed);
      }
      final prevPriority = tokenPriorities[parsed] ?? -1;
      if (match.priority > prevPriority) {
        tokenPriorities[parsed] = match.priority;
        rawQualityTokens[parsed] = token;
      }
    }
    return LxSandboxSourceDeclaration(
      platformId: platformId.trim().toLowerCase(),
      name: raw['name']?.toString() ?? platformId,
      type: raw['type']?.toString() ?? 'music',
      actions: rawActions.isNotEmpty ? rawActions : const ['musicUrl'],
      qualities: qualities.isNotEmpty
          ? qualities
          : const [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
      rawQualityTokens: rawQualityTokens.isEmpty
          ? const {}
          : Map.unmodifiable(rawQualityTokens),
    );
  }
}

/// 沙箱加载脚本（`loadScript`）返回值
class LxSandboxLoadResult {
  final bool ok;
  final Map<String, LxSandboxSourceDeclaration> sources;
  final String? error;

  const LxSandboxLoadResult({
    required this.ok,
    this.sources = const {},
    this.error,
  });

  factory LxSandboxLoadResult.fromRawMap(Map<dynamic, dynamic>? map) {
    if (map == null) {
      return const LxSandboxLoadResult(ok: false, error: '沙箱返回为空');
    }
    final ok = map['ok'] == true;
    final parsedSources = <String, LxSandboxSourceDeclaration>{};
    final rawSources = map['sources'];
    if (rawSources is Map) {
      rawSources.forEach((key, value) {
        if (key != null && value is Map) {
          final id = key.toString().trim().toLowerCase();
          if (id.isNotEmpty) {
            parsedSources[id] = LxSandboxSourceDeclaration.fromMap(
              id,
              Map<String, dynamic>.from(value),
            );
          }
        }
      });
    }
    return LxSandboxLoadResult(
      ok: ok,
      sources: parsedSources,
      error: map['error']?.toString(),
    );
  }
}

/// 沙箱执行脚本动作（`invokeAction`）返回值
class LxSandboxActionResult {
  final bool ok;
  final dynamic data;
  final String? error;

  const LxSandboxActionResult({
    required this.ok,
    this.data,
    this.error,
  });

  factory LxSandboxActionResult.fromRawMap(Map<dynamic, dynamic>? map) {
    if (map == null) {
      return const LxSandboxActionResult(ok: false, error: '沙箱动作返回为空');
    }
    return LxSandboxActionResult(
      ok: map['ok'] == true,
      data: map['data'],
      error: map['error']?.toString(),
    );
  }
}

/// 落雪沙箱共享 HTTP 安全代理执行器（所有沙箱出网请求强制经过 SSRF 防火墙与重定向追踪校验）
class LxJsHttpProxy {
  LxJsHttpProxy._();

  static const int maxRedirectHops = 5;
  static const int maxBodyBytes = 4 * 1024 * 1024;
  static const String defaultUserAgent = 'lx-music-request/2.5.0';

  /// 代理执行沙箱内 `lx.request` 发起的外部 HTTP 请求
  static Future<Map<String, dynamic>> execute(
    http.Client client, {
    required String requestId,
    required String rawUrl,
    String method = 'GET',
    Map<String, String>? headers,
    String? body,
    int timeoutMs = 15000,
  }) async {
    try {
      var currentUri = LxScriptRunner.validateExternalUrl(rawUrl);
      final normalizedMethod = method.trim().toUpperCase().isEmpty
          ? 'GET'
          : method.trim().toUpperCase();
      final effectiveTimeout = Duration(milliseconds: timeoutMs.clamp(500, 20000));

      final safeHeaders = <String, String>{};
      if (headers != null) {
        headers.forEach((k, v) {
          final cleanKey = k.trim();
          if (cleanKey.isNotEmpty) {
            safeHeaders[cleanKey] = v;
          }
        });
      }
      if (!safeHeaders.keys.any((k) => k.toLowerCase() == 'user-agent')) {
        safeHeaders['User-Agent'] = defaultUserAgent;
      }

      var currentMethod = normalizedMethod;
      var currentBody = body;

      for (var hop = 0; hop <= maxRedirectHops; hop++) {
        final req = http.Request(currentMethod, currentUri)
          ..followRedirects = false;
        req.headers.addAll(safeHeaders);
        if (currentBody != null &&
            currentBody.isNotEmpty &&
            currentMethod != 'GET' &&
            currentMethod != 'HEAD') {
          req.body = currentBody;
        }

        final streamed = await client.send(req).timeout(effectiveTimeout);
        final status = streamed.statusCode;
        final location = streamed.headers['location'];

        if (status >= 300 &&
            status < 400 &&
            location != null &&
            location.isNotEmpty &&
            hop < maxRedirectHops) {
          await streamed.stream.drain<void>();
          final nextUri = currentUri.resolve(location);
          // 每一跳重定向均强制经过 SSRF 私网校验防线
          currentUri = LxScriptRunner.validateExternalUrl(nextUri.toString());
          if (status == 301 || status == 302 || status == 303) {
            currentMethod = 'GET';
            currentBody = null;
          }
          continue;
        }

        final chunks = <int>[];
        await for (final chunk in streamed.stream.timeout(effectiveTimeout)) {
          chunks.addAll(chunk);
          if (chunks.length > maxBodyBytes) {
            throw const LxSourceException(
              '代理响应体超出安全大小限制',
              type: LxSourceErrorType.networkError,
            );
          }
        }

        final respText = utf8.decode(chunks, allowMalformed: true);
        return <String, dynamic>{
          'requestId': requestId,
          'statusCode': status,
          'headers': Map<String, String>.from(streamed.headers),
          'body': respText,
          'error': null,
        };
      }

      return <String, dynamic>{
        'requestId': requestId,
        'statusCode': 0,
        'headers': const <String, String>{},
        'body': '',
        'error': 'HTTP 重定向次数过多',
      };
    } catch (e) {
      return <String, dynamic>{
        'requestId': requestId,
        'statusCode': 0,
        'headers': const <String, String>{},
        'body': '',
        'error': e.toString(),
      };
    }
  }
}

/// 跨端隔离 JS 沙箱桥抽象接口（Android WebView / Apple JSC / Windows Chakra / Web Worker）
abstract class LxJsBridge {
  static LxJsBridge? _instance;

  static LxJsBridge get instance =>
      _instance ??= platform.createPlatformLxJsBridge();

  /// 仅用于测试注入替代实现
  static void setMockInstance(LxJsBridge? mock) {
    _instance = mock;
  }

  /// 当前宿主机是否具备原生/隔离 JS 沙箱能力
  Future<bool> isAvailable();

  /// 在隔离沙箱中加载并执行脚本（包含标准 `lx_bootstrap` 引导与用户脚本）
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  });

  /// 驱动沙箱中已注册的落雪 `EVENT_NAMES.request` 处理器执行指定动作
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  });

  /// 释放单个脚本沙箱实例
  Future<void> disposeScript(String sourceId);

  /// 释放全部脚本沙箱实例
  Future<void> disposeAll();
}
