import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'remote_api_server_adapter.dart';

/// 请求体超过大小上限异常 (HTTP 413)
class _RemoteApiPayloadTooLargeException implements Exception {
  const _RemoteApiPayloadTooLargeException();
}

/// Native (dart:io) 平台局域网 HTTP 服务端驱动实现
class _IoRemoteApiServerDriver implements RemoteApiServerDriver {
  static const int _maxRequestBodyBytes = 2 * 1024 * 1024; // 2MB 上限防 OOM

  HttpServer? _server;
  StreamSubscription<HttpRequest>? _subscription;
  int _boundPort = 0;

  @override
  bool get isSupported => true;

  @override
  bool get isRunning => _server != null;

  @override
  int get boundPort => _boundPort;

  @override
  Future<int> start({
    required int port,
    required RemoteApiRequestHandler handler,
    String? bindAddress,
  }) async {
    await stop();

    final Object address = (bindAddress != null && bindAddress.trim().isNotEmpty)
        ? bindAddress.trim()
        : InternetAddress.anyIPv4;

    final server = await HttpServer.bind(address, port);
    _server = server;
    _boundPort = server.port;

    _subscription = server.listen(
      (HttpRequest rawRequest) {
        unawaited(_dispatchRequest(rawRequest, handler));
      },
      onError: (_) {},
      cancelOnError: false,
    );

    return _boundPort;
  }

  Future<void> _dispatchRequest(
    HttpRequest rawRequest,
    RemoteApiRequestHandler handler,
  ) async {
    final response = rawRequest.response;
    _applyCommonHeaders(response.headers);

    try {
      if (rawRequest.method.toUpperCase() == 'OPTIONS') {
        response.statusCode = HttpStatus.noContent;
        return;
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in rawRequest) {
        if (builder.length + chunk.length > _maxRequestBodyBytes) {
          throw const _RemoteApiPayloadTooLargeException();
        }
        builder.add(chunk);
      }

      final normalizedHeaders = <String, String>{};
      rawRequest.headers.forEach((name, values) {
        normalizedHeaders[name.toLowerCase()] = values.join(', ');
      });

      final adapterReq = RemoteApiHttpRequest(
        method: rawRequest.method.toUpperCase(),
        path: rawRequest.uri.path,
        queryParameters: rawRequest.uri.queryParameters,
        headers: normalizedHeaders,
        remoteAddress: rawRequest.connectionInfo?.remoteAddress.address ?? '',
        bodyBytes: builder.takeBytes(),
      );

      final adapterResp = await handler(adapterReq);
      response.statusCode = adapterResp.statusCode;
      adapterResp.headers.forEach((key, value) {
        response.headers.set(key, value);
      });
      if (adapterResp.bodyBytes.isNotEmpty) {
        response.add(adapterResp.bodyBytes);
      }
    } on _RemoteApiPayloadTooLargeException {
      final errResp = RemoteApiHttpResponse.json(
        HttpStatus.requestEntityTooLarge,
        {
          'ok': false,
          'error': 'payload_too_large',
          'message': '请求体大小超过 2MB 限制',
        },
      );
      response.statusCode = errResp.statusCode;
      errResp.headers.forEach((k, v) => response.headers.set(k, v));
      response.add(errResp.bodyBytes);
    } catch (e) {
      final errResp = RemoteApiHttpResponse.json(
        HttpStatus.internalServerError,
        {
          'ok': false,
          'error': 'internal_error',
          'message': '服务端处理请求失败: $e',
        },
      );
      response.statusCode = errResp.statusCode;
      errResp.headers.forEach((k, v) => response.headers.set(k, v));
      response.add(errResp.bodyBytes);
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  void _applyCommonHeaders(HttpHeaders headers) {
    headers.set('Access-Control-Allow-Origin', '*');
    headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    headers.set(
      'Access-Control-Allow-Headers',
      'Content-Type, Authorization, X-Api-Token, X-Auth-Token, X-Token',
    );
    headers.set('Cache-Control', 'no-store');
  }

  @override
  Future<void> stop() async {
    final sub = _subscription;
    _subscription = null;
    if (sub != null) {
      await sub.cancel();
    }
    final srv = _server;
    _server = null;
    _boundPort = 0;
    if (srv != null) {
      await srv.close(force: true);
    }
  }

  @override
  Future<List<String>> enumerateLocalIPv4s() async {
    final preferred = <String>[];
    final others = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      for (final nic in interfaces) {
        final nicName = nic.name.toLowerCase();
        final isPrimaryNic = nicName.startsWith('en') ||
            nicName.startsWith('wlan') ||
            nicName.startsWith('eth') ||
            nicName.contains('wi-fi') ||
            nicName.contains('wireless') ||
            nicName.contains('ethernet');
        for (final addr in nic.addresses) {
          final ip = addr.address.trim();
          if (ip.isEmpty || addr.isLoopback || ip.startsWith('169.254.')) {
            continue;
          }
          if (!_isPrivateIpv4String(ip)) {
            continue;
          }
          if (isPrimaryNic) {
            if (!preferred.contains(ip)) preferred.add(ip);
          } else {
            if (!others.contains(ip)) others.add(ip);
          }
        }
      }
    } catch (_) {}

    final merged = <String>[...preferred];
    for (final ip in others) {
      if (!merged.contains(ip)) {
        merged.add(ip);
      }
    }
    return merged;
  }

  bool _isPrivateIpv4String(String ip) {
    try {
      final bytes = Uri.parseIPv4Address(ip);
      final b0 = bytes[0];
      final b1 = bytes[1];
      if (b0 == 10) return true;
      if (b0 == 172 && b1 >= 16 && b1 <= 31) return true;
      if (b0 == 192 && b1 == 168) return true;
      if (b0 == 100 && b1 >= 64 && b1 <= 127) return true;
      return false;
    } catch (_) {
      return false;
    }
  }
}

RemoteApiServerDriver createDriver() => _IoRemoteApiServerDriver();
