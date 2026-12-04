import 'dart:convert';
import 'remote_api_server_stub.dart'
    if (dart.library.io) 'remote_api_server_io.dart' as platform_driver;

/// 跨平台封装的局域网远程控制 HTTP 请求实体
class RemoteApiHttpRequest {
  final String method;
  final String path;
  final Map<String, String> queryParameters;
  final Map<String, String> headers;
  final String remoteAddress;
  final List<int> bodyBytes;

  const RemoteApiHttpRequest({
    required this.method,
    required this.path,
    this.queryParameters = const {},
    this.headers = const {},
    this.remoteAddress = '127.0.0.1',
    this.bodyBytes = const [],
  });

  /// 以 UTF-8 解码请求体文本
  String get bodyString => utf8.decode(bodyBytes, allowMalformed: true);
}

/// 跨平台封装的局域网远程控制 HTTP 响应实体
class RemoteApiHttpResponse {
  final int statusCode;
  final Map<String, String> headers;
  final List<int> bodyBytes;

  const RemoteApiHttpResponse({
    required this.statusCode,
    this.headers = const {},
    this.bodyBytes = const [],
  });

  /// 构建标准 JSON 响应
  factory RemoteApiHttpResponse.json(
    int statusCode,
    Object? data, {
    Map<String, String> extraHeaders = const {},
  }) {
    final encoded = utf8.encode(jsonEncode(data));
    return RemoteApiHttpResponse(
      statusCode: statusCode,
      headers: {
        'content-type': 'application/json; charset=utf-8',
        ...extraHeaders,
      },
      bodyBytes: encoded,
    );
  }

  /// 构建空响应体（例如 CORS 预检 204）
  factory RemoteApiHttpResponse.empty(
    int statusCode, {
    Map<String, String> extraHeaders = const {},
  }) {
    return RemoteApiHttpResponse(
      statusCode: statusCode,
      headers: extraHeaders,
    );
  }
}

/// 统一请求分发处理回调
typedef RemoteApiRequestHandler = Future<RemoteApiHttpResponse> Function(
  RemoteApiHttpRequest request,
);

/// 局域网 HTTP 服务底层平台驱动契约
abstract interface class RemoteApiServerDriver {
  bool get isSupported;
  bool get isRunning;
  int get boundPort;

  /// 启动本地 HTTP 服务并返回实际绑定的端口号
  Future<int> start({
    required int port,
    required RemoteApiRequestHandler handler,
    String? bindAddress,
  });

  /// 停止并释放底层监听端口
  Future<void> stop();

  /// 枚举当前设备可用的局域网私网 IPv4 地址
  Future<List<String>> enumerateLocalIPv4s();
}

/// 创建适配当前运行平台（Web Stub / Native IO）的 HTTP 服务驱动
RemoteApiServerDriver createRemoteApiServerDriver() =>
    platform_driver.createDriver();
