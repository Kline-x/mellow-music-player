import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'lx_bootstrap.dart';
import 'lx_js_bridge.dart';

/// 原生端落雪 JS 沙箱通道桥接 (`MethodChannel("com.kline.mellow_music/lx_js_sandbox")`)
///
/// 对接 Android 隔离 WebView (`blockNetworkLoads = true`)、Apple `JavaScriptCore` 与
/// Windows `Chakra` JSRT；所有内部 `lx.request` 网络请求反向通过 `onHttpRequest` 交由
/// Dart 侧执行 SSRF 防火墙校验与 HTTP 代理后调用 `deliverHttpResponse` 喂回。
class LxJsBridgeIo implements LxJsBridge {
  static const String channelName = 'com.kline.mellow_music/lx_js_sandbox';

  final MethodChannel _channel;
  final http.Client _httpClient;
  final bool _ownsClient;
  bool? _cachedAvailability;
  bool _handlerInstalled = false;

  LxJsBridgeIo({
    MethodChannel? channel,
    http.Client? httpClient,
  })  : _channel = channel ?? const MethodChannel(channelName),
        _httpClient = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  static bool get _isRunningInTest {
    if (kIsWeb) return false;
    try {
      return Platform.environment.containsKey('FLUTTER_TEST');
    } catch (_) {
      return false;
    }
  }

  String _resolveDefaultEnv() {
    if (kIsWeb) return 'mobile';
    try {
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        return 'desktop';
      }
    } catch (_) {}
    return 'mobile';
  }

  void _ensureMethodCallHandlerInstalled() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    try {
      _channel.setMethodCallHandler(_handleNativeCall);
    } catch (_) {}
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onHttpRequest') {
      final rawArgs = call.arguments;
      if (rawArgs is! Map) return null;
      final args = Map<dynamic, dynamic>.from(rawArgs);
      final requestId = args['requestId']?.toString() ?? '';
      final rawUrl = args['url']?.toString() ?? '';
      final method = args['method']?.toString() ?? 'GET';
      final body = args['body']?.toString();
      final timeoutMs = (args['timeoutMs'] as num?)?.toInt() ?? 15000;

      final headers = <String, String>{};
      final rawHeaders = args['headers'];
      if (rawHeaders is Map) {
        rawHeaders.forEach((k, v) {
          if (k != null && v != null) {
            headers[k.toString()] = v.toString();
          }
        });
      }

      // 异步执行 SSRF 防火墙与代理请求并回填给原生 JS 沙箱，不阻塞当前 MethodChannel 回调线程
      unawaited(_proxyAndDeliverHttpResponse(
        requestId: requestId,
        url: rawUrl,
        method: method,
        headers: headers,
        body: body,
        timeoutMs: timeoutMs,
      ));
      return true;
    }
    return null;
  }

  Future<void> _proxyAndDeliverHttpResponse({
    required String requestId,
    required String url,
    required String method,
    required Map<String, String> headers,
    String? body,
    required int timeoutMs,
  }) async {
    final respMap = await LxJsHttpProxy.execute(
      _httpClient,
      requestId: requestId,
      rawUrl: url,
      method: method,
      headers: headers,
      body: body,
      timeoutMs: timeoutMs,
    );
    try {
      await _channel.invokeMethod('deliverHttpResponse', respMap);
    } catch (e) {
      debugPrint('[LxJsBridgeIo] 回传 HTTP 响应至原生沙箱失败 ($requestId): $e');
    }
  }

  @override
  Future<bool> isAvailable() async {
    if (_cachedAvailability != null) return _cachedAvailability!;
    _ensureMethodCallHandlerInstalled();
    try {
      final timeout = _isRunningInTest
          ? const Duration(milliseconds: 300)
          : const Duration(seconds: 2);
      final available = await _channel
          .invokeMethod<bool>('isAvailable')
          .timeout(timeout, onTimeout: () => false);
      _cachedAvailability = available == true;
      return _cachedAvailability!;
    } on MissingPluginException {
      _cachedAvailability = false;
      return false;
    } catch (_) {
      _cachedAvailability = false;
      return false;
    }
  }

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    if (!await isAvailable()) {
      return const LxSandboxLoadResult(
        ok: false,
        error: '原生 JS 沙箱不可用',
      );
    }
    _ensureMethodCallHandlerInstalled();

    final effectiveEnv = env ?? _resolveDefaultEnv();
    final effectiveInfo = <String, dynamic>{
      ...?scriptInfo,
      'rawScript': scriptInfo?['rawScript'] ?? scriptJs,
    };
    final bootstrapJs = LxBootstrap.buildBootstrapJs(
      env: effectiveEnv,
      scriptInfo: effectiveInfo,
      sourceId: sourceId,
    );

    try {
      final raw = await _channel.invokeMethod<dynamic>('loadScript', {
        'sourceId': sourceId,
        'bootstrapJs': bootstrapJs,
        'scriptJs': scriptJs,
        'scriptInfo': effectiveInfo,
      }).timeout(const Duration(seconds: 10));

      if (raw is Map) {
        return LxSandboxLoadResult.fromRawMap(raw);
      }
      return const LxSandboxLoadResult(ok: false, error: '原生沙箱 loadScript 返回格式无效');
    } catch (e) {
      return LxSandboxLoadResult(ok: false, error: '加载脚本至原生沙箱失败: $e');
    }
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) async {
    if (!await isAvailable()) {
      return const LxSandboxActionResult(
        ok: false,
        error: '原生 JS 沙箱不可用',
      );
    }
    _ensureMethodCallHandlerInstalled();

    try {
      final raw = await _channel.invokeMethod<dynamic>('invokeAction', {
        'sourceId': sourceId,
        'source': source,
        'action': action,
        'infoJson': jsonEncode(info),
      }).timeout(const Duration(seconds: 12));

      if (raw is Map) {
        return LxSandboxActionResult.fromRawMap(raw);
      }
      return const LxSandboxActionResult(ok: false, error: '原生沙箱 invokeAction 返回格式无效');
    } catch (e) {
      return LxSandboxActionResult(ok: false, error: '沙箱执行脚本动作失败: $e');
    }
  }

  @override
  Future<void> disposeScript(String sourceId) async {
    if (_cachedAvailability == false) return;
    try {
      await _channel
          .invokeMethod('disposeScript', {'sourceId': sourceId})
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  @override
  Future<void> disposeAll() async {
    if (_cachedAvailability != false) {
      try {
        await _channel
            .invokeMethod('disposeAll')
            .timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

LxJsBridge createPlatformLxJsBridge() => LxJsBridgeIo();
