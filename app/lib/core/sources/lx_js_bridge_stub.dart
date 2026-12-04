import 'lx_js_bridge.dart';

/// 默认空平台沙箱桥占位实现（当目标平台既非 `dart:io` 亦非 Web 时回退）
class _StubLxJsBridge implements LxJsBridge {
  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    return const LxSandboxLoadResult(
      ok: false,
      error: '当前平台不支持 JS 沙箱',
    );
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) async {
    return const LxSandboxActionResult(
      ok: false,
      error: '当前平台不支持 JS 沙箱',
    );
  }

  @override
  Future<void> disposeScript(String sourceId) async {}

  @override
  Future<void> disposeAll() async {}
}

LxJsBridge createPlatformLxJsBridge() => _StubLxJsBridge();
