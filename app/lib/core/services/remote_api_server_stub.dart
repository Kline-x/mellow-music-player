import 'remote_api_server_adapter.dart';

/// Web 端或非 IO 平台降级存根：安全返回不支持本地 HTTP 监听，保障 Web 编译零报错
class _StubRemoteApiServerDriver implements RemoteApiServerDriver {
  @override
  bool get isSupported => false;

  @override
  bool get isRunning => false;

  @override
  int get boundPort => 0;

  @override
  Future<int> start({
    required int port,
    required RemoteApiRequestHandler handler,
    String? bindAddress,
  }) async {
    throw UnsupportedError('Web 浏览器环境受沙箱限制，不支持启动本地局域网 HTTP 服务监听');
  }

  @override
  Future<void> stop() async {}

  @override
  Future<List<String>> enumerateLocalIPv4s() async => const [];
}

RemoteApiServerDriver createDriver() => _StubRemoteApiServerDriver();
