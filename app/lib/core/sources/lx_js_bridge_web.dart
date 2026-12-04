import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'package:http/http.dart' as http;
import 'lx_bootstrap.dart';
import 'lx_js_bridge.dart';

class _WebWorkerInstance {
  final JSObject worker;
  final String blobUrl;
  final Map<String, Completer<LxSandboxActionResult>> pendingActions = {};
  Completer<LxSandboxLoadResult>? loadCompleter;

  _WebWorkerInstance({
    required this.worker,
    required this.blobUrl,
  });

  void terminate() {
    try {
      worker.callMethod('terminate'.toJS);
    } catch (_) {}
    try {
      final urlApi = globalContext.getProperty('URL'.toJS);
      if (urlApi != null && !urlApi.isUndefinedOrNull) {
        (urlApi as JSObject).callMethod('revokeObjectURL'.toJS, blobUrl.toJS);
      }
    } catch (_) {}
    for (final c in pendingActions.values) {
      if (!c.isCompleted) {
        c.complete(const LxSandboxActionResult(ok: false, error: 'Web Worker 沙箱已销毁'));
      }
    }
    pendingActions.clear();
    if (loadCompleter != null && !loadCompleter!.isCompleted) {
      loadCompleter!.complete(
        const LxSandboxLoadResult(ok: false, error: 'Web Worker 沙箱已销毁'),
      );
    }
  }
}

/// Web 平台基于隔离 `Blob` `Web Worker` 的落雪 JS 沙箱桥实现
///
/// Worker 内强制置空 `fetch` / `XMLHttpRequest` / `WebSocket` / `importScripts`，
/// 所有脚本出网请求经 `postMessage` 交由主线程 Dart 强制执行 SSRF 防火墙并代理执行。
class LxJsBridgeWeb implements LxJsBridge {
  final http.Client _httpClient;
  final bool _ownsClient;
  final Map<String, _WebWorkerInstance> _workers = {};
  int _callSeq = 0;

  LxJsBridgeWeb({http.Client? httpClient})
      : _httpClient = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  @override
  Future<bool> isAvailable() async {
    try {
      final workerCtor = globalContext.getProperty('Worker'.toJS);
      final blobCtor = globalContext.getProperty('Blob'.toJS);
      return workerCtor != null &&
          !workerCtor.isUndefinedOrNull &&
          blobCtor != null &&
          !blobCtor.isUndefinedOrNull;
    } catch (_) {
      return false;
    }
  }

  String _composeWorkerCode({
    required String sourceId,
    required String bootstrapJs,
    required String scriptJs,
    required Map<String, dynamic> scriptInfo,
    required String env,
  }) {
    final safeSourceId = jsonEncode(sourceId);
    final safeInfo = jsonEncode(scriptInfo);
    final safeEnv = jsonEncode(env);
    return '''
(function() {
  'use strict';
  var blockApis = ['fetch', 'XMLHttpRequest', 'WebSocket', 'EventSource', 'importScripts'];
  for (var i = 0; i < blockApis.length; i++) {
    var api = blockApis[i];
    try {
      Object.defineProperty(globalThis, api, {
        value: undefined,
        configurable: false,
        writable: false
      });
    } catch (_) {
      try { globalThis[api] = undefined; } catch (__) {}
    }
  }

  globalThis.__mellowSourceId = $safeSourceId;
  globalThis.__mellowScriptInfo = $safeInfo;
  globalThis.__mellowEnv = $safeEnv;
  globalThis.__mellowBridge = {
    onInited: function(payloadJson) {
      self.postMessage(JSON.stringify({
        type: 'inited',
        payload: String(payloadJson || '{}')
      }));
    },
    onActionResult: function(callId, resultJson) {
      self.postMessage(JSON.stringify({
        type: 'actionResult',
        callId: String(callId || ''),
        result: String(resultJson || '{}')
      }));
    },
    postHttpRequest: function(reqJson) {
      self.postMessage(JSON.stringify({
        type: 'httpRequest',
        req: String(reqJson || '{}')
      }));
    }
  };

  self.onmessage = function(evt) {
    var msg = evt ? evt.data : null;
    if (typeof msg === 'string') {
      try { msg = JSON.parse(msg); } catch (_) { return; }
    }
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'invokeAction') {
      if (typeof globalThis.__mellowInvokeAction === 'function') {
        globalThis.__mellowInvokeAction(msg.source, msg.action, msg.infoJson, msg.callId);
      }
    } else if (msg.type === 'httpResponse') {
      if (typeof globalThis.__mellowDeliverHttpResponse === 'function') {
        globalThis.__mellowDeliverHttpResponse(msg.respJson);
      }
    }
  };

  try {
$bootstrapJs
$scriptJs
  } catch (err) {
    globalThis.__mellowBridge.onInited(JSON.stringify({
      ok: false,
      error: err && err.message ? err.message : String(err)
    }));
  }
})();
''';
  }

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    if (!await isAvailable()) {
      return const LxSandboxLoadResult(ok: false, error: '当前浏览器不支持 Web Worker 沙箱');
    }

    await disposeScript(sourceId);

    final effectiveEnv = env ?? 'desktop';
    final effectiveInfo = <String, dynamic>{
      ...?scriptInfo,
      'rawScript': scriptInfo?['rawScript'] ?? scriptJs,
    };
    final bootstrapJs = LxBootstrap.buildBootstrapJs(
      env: effectiveEnv,
      scriptInfo: effectiveInfo,
      sourceId: sourceId,
    );
    final workerCode = _composeWorkerCode(
      sourceId: sourceId,
      bootstrapJs: bootstrapJs,
      scriptJs: scriptJs,
      scriptInfo: effectiveInfo,
      env: effectiveEnv,
    );

    try {
      final arrayCtor = globalContext.getProperty('Array'.toJS) as JSObject;
      final parts = arrayCtor.callMethod('of'.toJS, workerCode.toJS);
      final blobOptions = JSObject();
      blobOptions.setProperty('type'.toJS, 'application/javascript'.toJS);
      final blobCtor = globalContext.getProperty('Blob'.toJS) as JSFunction;
      final blob = blobCtor.callAsConstructor<JSObject>(parts, blobOptions);

      final urlApi = globalContext.getProperty('URL'.toJS) as JSObject;
      final blobUrl =
          (urlApi.callMethod('createObjectURL'.toJS, blob) as JSString).toDart;

      final workerCtor = globalContext.getProperty('Worker'.toJS) as JSFunction;
      final worker = workerCtor.callAsConstructor<JSObject>(blobUrl.toJS);
      final instance = _WebWorkerInstance(worker: worker, blobUrl: blobUrl);
      final loadCompleter = Completer<LxSandboxLoadResult>();
      instance.loadCompleter = loadCompleter;
      _workers[sourceId] = instance;

      worker.setProperty(
        'onmessage'.toJS,
        ((JSAny? evt) {
          _handleWorkerMessage(instance, evt);
        }).toJS,
      );
      worker.setProperty(
        'onerror'.toJS,
        ((JSAny? errEvt) {
          String errMsg = 'Web Worker 脚本执行异常';
          if (errEvt != null && errEvt.typeofEquals('object')) {
            final msgProp = (errEvt as JSObject).getProperty('message'.toJS);
            if (msgProp != null && msgProp.typeofEquals('string')) {
              errMsg = (msgProp as JSString).toDart;
            }
          }
          if (!loadCompleter.isCompleted) {
            loadCompleter.complete(LxSandboxLoadResult(ok: false, error: errMsg));
          }
        }).toJS,
      );

      return await loadCompleter.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => const LxSandboxLoadResult(
          ok: false,
          error: 'Web Worker 沙箱脚本初始化超时 (未在 3 秒内触发 inited)',
        ),
      );
    } catch (e) {
      return LxSandboxLoadResult(ok: false, error: '创建 Web Worker 沙箱失败: $e');
    }
  }

  void _handleWorkerMessage(_WebWorkerInstance instance, JSAny? evt) {
    if (evt == null || !evt.typeofEquals('object')) return;
    final dataAny = (evt as JSObject).getProperty('data'.toJS);
    if (dataAny == null || !dataAny.typeofEquals('string')) return;

    try {
      final msg = jsonDecode((dataAny as JSString).toDart);
      if (msg is! Map) return;
      final type = msg['type']?.toString();

      if (type == 'inited') {
        final rawPayload = jsonDecode(msg['payload']?.toString() ?? '{}');
        final result = LxSandboxLoadResult.fromRawMap(
          rawPayload is Map ? rawPayload : null,
        );
        if (instance.loadCompleter != null &&
            !instance.loadCompleter!.isCompleted) {
          instance.loadCompleter!.complete(result);
        }
      } else if (type == 'actionResult') {
        final callId = msg['callId']?.toString() ?? '';
        final completer = instance.pendingActions.remove(callId);
        if (completer != null && !completer.isCompleted) {
          final rawResult = jsonDecode(msg['result']?.toString() ?? '{}');
          completer.complete(
            LxSandboxActionResult.fromRawMap(rawResult is Map ? rawResult : null),
          );
        }
      } else if (type == 'httpRequest') {
        final rawReq = jsonDecode(msg['req']?.toString() ?? '{}');
        if (rawReq is Map) {
          unawaited(_proxyWorkerHttpRequest(instance, rawReq));
        }
      }
    } catch (_) {}
  }

  Future<void> _proxyWorkerHttpRequest(
    _WebWorkerInstance instance,
    Map<dynamic, dynamic> req,
  ) async {
    final requestId = req['requestId']?.toString() ?? '';
    final rawUrl = req['url']?.toString() ?? '';
    final method = req['method']?.toString() ?? 'GET';
    final body = req['body']?.toString();
    final timeoutMs = (req['timeoutMs'] as num?)?.toInt() ?? 15000;
    final headers = <String, String>{};
    if (req['headers'] is Map) {
      (req['headers'] as Map).forEach((k, v) {
        if (k != null && v != null) {
          headers[k.toString()] = v.toString();
        }
      });
    }

    final respMap = await LxJsHttpProxy.execute(
      _httpClient,
      requestId: requestId,
      rawUrl: rawUrl,
      method: method,
      headers: headers,
      body: body,
      timeoutMs: timeoutMs,
    );

    try {
      instance.worker.callMethod(
        'postMessage'.toJS,
        jsonEncode({
          'type': 'httpResponse',
          'respJson': jsonEncode(respMap),
        }).toJS,
      );
    } catch (_) {}
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) async {
    final instance = _workers[sourceId];
    if (instance == null) {
      return const LxSandboxActionResult(ok: false, error: '目标脚本尚未加载至 Web 沙箱');
    }

    final callId = 'wcall_${++_callSeq}';
    final completer = Completer<LxSandboxActionResult>();
    instance.pendingActions[callId] = completer;

    try {
      instance.worker.callMethod(
        'postMessage'.toJS,
        jsonEncode({
          'type': 'invokeAction',
          'callId': callId,
          'source': source,
          'action': action,
          'infoJson': jsonEncode(info),
        }).toJS,
      );
    } catch (e) {
      instance.pendingActions.remove(callId);
      return LxSandboxActionResult(ok: false, error: '向 Web 沙箱派发动作失败: $e');
    }

    return await completer.future.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        instance.pendingActions.remove(callId);
        return const LxSandboxActionResult(ok: false, error: 'Web 沙箱执行超时 (10s)');
      },
    );
  }

  @override
  Future<void> disposeScript(String sourceId) async {
    final removed = _workers.remove(sourceId);
    removed?.terminate();
  }

  @override
  Future<void> disposeAll() async {
    final all = _workers.values.toList();
    _workers.clear();
    for (final w in all) {
      w.terminate();
    }
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

LxJsBridge createPlatformLxJsBridge() => LxJsBridgeWeb();
