// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';

/// 离线回环 HttpOverrides：将外网歌单拉取请求透明路由到本地 HttpServer，消灭外网依赖与耗时
class _PlaylistMockHttpOverrides extends HttpOverrides {
  final int mockPort;
  final List<HttpClient> _createdClients = [];

  _PlaylistMockHttpOverrides(this.mockPort);

  void closeAll() {
    for (final c in _createdClients) {
      c.close(force: true);
    }
    _createdClients.clear();
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final inner = super.createHttpClient(context)
      ..idleTimeout = const Duration(milliseconds: 20)
      ..badCertificateCallback = (cert, host, port) => true;
    _createdClients.add(inner);
    return _LoopbackClient(inner, mockPort);
  }
}

class _LoopbackClient implements HttpClient {
  final HttpClient _inner;
  final int _mockPort;

  _LoopbackClient(this._inner, this._mockPort);

  Uri _rewriteUri(Uri url) {
    if (url.host == '127.0.0.1' || url.host == 'localhost') return url;
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _mockPort,
      path: url.path,
      query: url.query.isEmpty ? null : url.query,
    );
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewriteUri(url));

  @override
  Future<HttpClientRequest> open(String method, String host, int port, String path) =>
      openUrl(method, Uri(scheme: 'http', host: host, port: port, path: path));

  @override
  Future<HttpClientRequest> get(String host, int port, String path) => open('GET', host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> post(String host, int port, String path) => open('POST', host, port, path);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);

  @override
  Future<HttpClientRequest> put(String host, int port, String path) => open('PUT', host, port, path);

  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) => open('DELETE', host, port, path);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);

  @override
  Future<HttpClientRequest> head(String host, int port, String path) => open('HEAD', host, port, path);

  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('HEAD', url);

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) => open('PATCH', host, port, path);

  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('PATCH', url);

  @override
  bool get autoUncompress => _inner.autoUncompress;
  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  Duration get idleTimeout => _inner.idleTimeout;
  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)? f,
  ) =>
      _inner.connectionFactory = f;

  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;

  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials credentials) =>
      _inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(String host, int port, String realm, HttpClientCredentials credentials) =>
      _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  set authenticate(Future<bool> Function(Uri url, String scheme, String? realm)? f) =>
      _inner.authenticate = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)? f,
  ) =>
      _inner.authenticateProxy = f;

  @override
  set badCertificateCallback(bool Function(X509Certificate cert, String host, int port)? callback) =>
      _inner.badCertificateCallback = callback;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

void main() {
  test('离线确定性回环验证场景歌单与超大歌单全量 ID 懒加载解析', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      request.response.headers.set(HttpHeaders.connectionHeader, 'close');
      final id = request.uri.queryParameters['id'] ?? '';

      if (id == '416104421') {
        final total = 81;
        final trackIds = List.generate(total, (i) => {'id': 500000 + i});
        final tracks = List.generate(
          20,
          (i) => {
            'id': 500000 + i,
            'name': '婚礼现场曲目 ${i + 1}',
            'dt': 220000,
            'ar': [
              {'name': '婚礼歌手 ${i + 1}'},
            ],
            'al': {'name': '婚礼精选', 'picUrl': 'https://p1.music.126.net/mock_w_$i.jpg'},
          },
        );
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'code': 200,
            'playlist': {
              'id': 416104421,
              'name': '「婚礼现场」新人婚礼必备歌单',
              'coverImgUrl': 'https://p1.music.126.net/mock_wedding.jpg',
              'description': '离线测试夹具：81首场景歌单',
              'trackCount': total,
              'trackIds': trackIds,
              'tracks': tracks,
            },
            'privileges': tracks.map((t) => {'id': t['id'], 'pl': 320000}).toList(),
          }),
        );
      } else if (id == '24381616') {
        final total = 1268;
        final trackIds = List.generate(total, (i) => {'id': 900000 + i});
        final tracks = List.generate(
          25,
          (i) => {
            'id': 900000 + i,
            'name': '华语精选长歌单曲目 ${i + 1}',
            'dt': 235000,
            'ar': [
              {'name': '歌手 ${i + 1}'},
            ],
            'al': {'name': '精选辑', 'picUrl': 'https://p1.music.126.net/mock_l_$i.jpg'},
          },
        );
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'code': 200,
            'playlist': {
              'id': 24381616,
              'name': '千首华语臻藏超大歌单',
              'coverImgUrl': 'https://p1.music.126.net/mock_large.jpg',
              'description': '离线测试夹具：1268首超大歌单',
              'trackCount': total,
              'trackIds': trackIds,
              'tracks': tracks,
            },
            'privileges': tracks.map((t) => {'id': t['id'], 'pl': 320000}).toList(),
          }),
        );
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
      await request.response.close();
    });

    final prevOverrides = HttpOverrides.current;
    final mockOverrides = _PlaylistMockHttpOverrides(server.port);
    HttpOverrides.global = mockOverrides;

    addTearDown(() async {
      mockOverrides.closeAll();
      HttpOverrides.global = prevOverrides;
      await serverSub.cancel();
      await server.close(force: true);
    });

    final pl81 = await OnlineMusicService.importNeteasePlaylist('416104421');
    expect(pl81, isNotNull);
    expect(pl81!.tracks.length, greaterThanOrEqualTo(10));
    expect(pl81.allTrackIds.length, equals(81));

    final plLarge = await OnlineMusicService.importNeteasePlaylist('24381616');
    expect(plLarge, isNotNull);
    expect(plLarge!.tracks.length, greaterThanOrEqualTo(1));
    expect(plLarge.allTrackIds.length, greaterThan(1000));
  });
}
