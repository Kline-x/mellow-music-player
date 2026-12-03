import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';

/// 将所有外部 HTTP/HTTPS 请求透明路由至本地回环 Mock HttpServer，保障测试 100% 离线确定性通过
class _ToplistMockHttpOverrides extends HttpOverrides {
  final int mockPort;
  final List<HttpClient> _createdClients = [];

  _ToplistMockHttpOverrides(this.mockPort);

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
    return _LoopbackHttpClient(inner, mockPort);
  }
}

class _LoopbackHttpClient implements HttpClient {
  final HttpClient _inner;
  final int _mockPort;

  _LoopbackHttpClient(this._inner, this._mockPort);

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
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final req = await _inner.openUrl(method, _rewriteUri(url));
    req.headers.set('x-original-host', url.host);
    req.headers.set('x-original-url', url.toString());
    return req;
  }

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
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    OnlineMusicService.clearUrlCache();
  });

  test('验证热歌榜中甲乙丙丁曲目正常收录且具备离线确定性直链解析能力', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      final path = request.uri.path;
      request.response.headers.set(HttpHeaders.connectionHeader, 'close');

      if (path.contains('/api/v6/playlist/detail')) {
        final tracks = <Map<String, dynamic>>[
          {
            'id': 210001,
            'name': '甲乙丙丁',
            'dt': 241000,
            'ar': [
              {'name': '张学友 / 郑中基 / 许志安'},
            ],
            'al': {
              'name': '甲乙丙丁精选辑',
              'picUrl': 'https://p1.music.126.net/mock_jiayibingding.jpg',
            },
          },
          ...List.generate(
            24,
            (i) => {
              'id': 210010 + i,
              'name': '热歌榜模拟曲目 ${i + 1}',
              'dt': 215000,
              'ar': [
                {'name': '热榜歌手 ${i + 1}'},
              ],
              'al': {
                'name': '热榜专辑 ${i + 1}',
                'picUrl': 'https://p1.music.126.net/mock_hot_$i.jpg',
              },
            },
          ),
        ];
        final trackIds = tracks.map((t) => {'id': t['id']}).toList();
        final privileges = tracks.map((t) => {'id': t['id'], 'pl': 320000}).toList();

        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'code': 200,
            'playlist': {
              'id': 3778678,
              'name': '热歌榜',
              'coverImgUrl': 'https://p1.music.126.net/mock_hot_cover.jpg',
              'description': '热歌榜离线 Mock 夹具',
              'trackCount': tracks.length,
              'trackIds': trackIds,
              'tracks': tracks,
            },
            'privileges': privileges,
          }),
        );
      } else if (path.startsWith('/audio/')) {
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.set('content-type', 'audio/mpeg');
        request.response.add(const [0x49, 0x44, 0x33]);
      } else {
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'code': 200, 'data': []}));
      }
      await request.response.close();
    });

    final prevOverrides = HttpOverrides.current;
    final prevNetease = OnlineMusicService.neteaseService;
    final prevItunes = OnlineMusicService.itunesService;
    final prevKuwo = OnlineMusicService.enableKuwoSearch;

    final mockOverrides = _ToplistMockHttpOverrides(server.port);
    HttpOverrides.global = mockOverrides;
    OnlineMusicService.enableKuwoSearch = false;
    OnlineMusicService.neteaseService = NeteaseMusicService(
      client: MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 200,
              'data': [
                {
                  'id': 210001,
                  'url': 'http://127.0.0.1:${server.port}/audio/210001.mp3',
                  'br': 320000,
                  'code': 200,
                  'type': 'mp3',
                },
              ],
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    OnlineMusicService.itunesService = ItunesMusicService(
      client: MockClient((_) async => http.Response(jsonEncode({'results': []}), 200)),
    );

    addTearDown(() async {
      mockOverrides.closeAll();
      HttpOverrides.global = prevOverrides;
      OnlineMusicService.neteaseService = prevNetease;
      OnlineMusicService.itunesService = prevItunes;
      OnlineMusicService.enableKuwoSearch = prevKuwo;
      OnlineMusicService.clearUrlCache();
      await serverSub.cancel();
      await server.close(force: true);
    });

    // 1. 离线确定性抓取热歌榜夹具曲库
    final hotTracks = await OnlineMusicService.fetchToplistTracks('热歌榜', limit: 50);
    expect(hotTracks.isNotEmpty, isTrue);

    // 2. 验证曲目池中包含《甲乙丙丁》
    final hasJiaYi = hotTracks.any((t) => t.title.contains('甲乙丙丁'));
    expect(hasJiaYi, isTrue, reason: '热歌榜中应正常包含《甲乙丙丁》歌曲');

    final jiaYiTrack = hotTracks.firstWhere((t) => t.title.contains('甲乙丙丁'));
    expect(jiaYiTrack.title, equals('甲乙丙丁'));

    // 3. 验证离线确定性音频直链调度解析能力
    final url = await OnlineMusicService.resolvePlayableAudioUrl(
      jiaYiTrack.title,
      jiaYiTrack.artist,
      trackId: jiaYiTrack.id,
    );
    expect(url, isNotNull, reason: '《甲乙丙丁》应成功解析出本地回环直链');
    expect(url!.startsWith('http://127.0.0.1:${server.port}/audio/'), isTrue);
  });
}
