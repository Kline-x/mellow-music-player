import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';

/// 将所有外部网络请求透明路由至本地回环 Mock HttpServer，保障测试 100% 离线确定性运行
class _OfflineMockHttpOverrides extends HttpOverrides {
  final int mockPort;
  final List<HttpClient> _createdClients = [];

  _OfflineMockHttpOverrides(this.mockPort);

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
    return _LoopbackRoutingHttpClient(inner, mockPort);
  }
}

class _LoopbackRoutingHttpClient implements HttpClient {
  final HttpClient _inner;
  final int _mockPort;

  _LoopbackRoutingHttpClient(this._inner, this._mockPort);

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
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) {
    return openUrl(
      method,
      Uri(scheme: 'http', host: host, port: port, path: path),
    );
  }

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('GET', host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      open('POST', host, port, path);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('POST', url);

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      open('PUT', host, port, path);

  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('PUT', url);

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      open('DELETE', host, port, path);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('DELETE', url);

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      open('HEAD', host, port, path);

  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('HEAD', url);

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      open('PATCH', host, port, path);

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
  set maxConnectionsPerHost(int? value) =>
      _inner.maxConnectionsPerHost = value;

  @override
  String? get userAgent => _inner.userAgent;
  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    f,
  ) =>
      _inner.connectionFactory = f;

  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;

  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) =>
      _inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) =>
      _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) =>
      _inner.authenticate = f;

  @override
  set authenticateProxy(
    Future<bool> Function(
      String host,
      int port,
      String scheme,
      String? realm,
    )?
    f,
  ) =>
      _inner.authenticateProxy = f;

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) =>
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
  });

  group('扩大半径探索排查专项验证', () {
    test('1. 连续快速切歌代数安全机制：快速连续点播5首，最终稳定播放在最后选中的曲目', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final tracks = List.generate(
        5,
        (i) => Track(
          id: 'test-track-$i',
          title: '测试曲目 $i',
          artist: '测试歌手',
          album: '测试专辑',
          coverUrl: '',
          duration: const Duration(minutes: 3),
          source: 'test',
          audioUrl: 'https://example.com/stream_$i.mp3',
          lyrics: const [LyricLine(time: Duration(seconds: 1), text: '离线测试歌词')],
        ),
      );

      // 连续快速点播
      for (final t in tracks) {
        player.playTrack(t);
      }

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.currentTrack?.id, equals('test-track-4'));
      expect(player.isPlaying, isTrue);
      expect(backend.isPlaying, isTrue);
    });

    test('2. 进度拖拽 seek 与播放状态保持', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      const track = Track(
        id: 'test-seek',
        title: '拖拽测试',
        artist: '歌手',
        album: '专辑',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'test',
        audioUrl: 'https://example.com/seek.mp3',
        lyrics: [LyricLine(time: Duration(seconds: 1), text: '离线拖拽歌词')],
      );

      player.playTrack(track);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // 执行 seek 到 60 秒
      player.seek(const Duration(seconds: 60));
      expect(backend.position.inSeconds, equals(60));
      expect(player.isPlaying, isTrue);
    });

    test('3. 音量调节与静音记忆', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      player.setVolume(0.5);
      expect(player.volume, equals(0.5));
      expect(backend.volume, equals(0.5));

      // 静音
      player.setVolume(0.0);
      expect(player.volume, equals(0.0));
      expect(backend.volume, equals(0.0));
    });

    test('4. 播放模式切换 (列表循环 -> 单曲循环 -> 随机漫游)', () {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      expect(player.playbackMode, equals(PlaybackMode.sequence));
      player.cyclePlaybackMode();
      expect(player.playbackMode, equals(PlaybackMode.singleLoop));
      player.cyclePlaybackMode();
      expect(player.playbackMode, equals(PlaybackMode.shuffle));
      player.cyclePlaybackMode();
      expect(player.playbackMode, equals(PlaybackMode.sequence));
    });

    test('5. 离线确定性 Mock 夹具验证热歌榜前列曲目多源聚合直链解析', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serverSub = server.listen((request) async {
        final origHost = request.headers.value('x-original-host') ?? '';
        final path = request.uri.path;
        request.response.headers.set(HttpHeaders.connectionHeader, 'close');

        if (origHost.contains('search.kuwo.cn') || path == '/r.s') {
          final q = request.uri.queryParameters['all'] ?? 'mock';
          final parts = q.split(' ');
          final title = parts.first;
          final artist = parts.length > 1 ? parts.sublist(1).join(' ') : '测试歌手';
          final rid = '${q.hashCode.abs()}';
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'abslist': [
                {
                  'SONGNAME': title,
                  'ARTIST': artist,
                  'DC_TARGETID': 'MUSIC_$rid',
                  'MUSICRID': 'MUSIC_$rid',
                },
              ],
            }),
          );
        } else if (origHost.contains('mobi.kuwo.cn') ||
            path == '/mobi.s') {
          final rid = request.uri.queryParameters['rid'] ?? '1001';
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({
            'code': 200,
            'data': {
              'bitrate': 320,
              'duration': 240,
              'format': 'mp3',
              'url': 'http://127.0.0.1:${server.port}/audio/$rid.mp3',
            },
          }));
        } else if (path.startsWith('/audio/')) {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.set('content-type', 'audio/mpeg');
          request.response.add(const [0x49, 0x44, 0x33]); // ID3 header bytes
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

      final mockOverrides = _OfflineMockHttpOverrides(server.port);
      HttpOverrides.global = mockOverrides;
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/search/')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'result': {
                    'songs': [
                      {
                        'id': 186016,
                        'name': '海屿你',
                        'duration': 295000,
                        'artists': [
                          {'name': '马也_Crabbit'},
                        ],
                        'album': {'name': '海屿你'},
                      },
                    ],
                  },
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 200,
                'data': [
                  {
                    'id': 186016,
                    'url': 'http://127.0.0.1:${server.port}/audio/ne_186016.mp3',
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
        client: MockClient((_) async {
          return http.Response.bytes(
            utf8.encode(jsonEncode({'results': []})),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

      addTearDown(() async {
        mockOverrides.closeAll();
        HttpOverrides.global = prevOverrides;
        OnlineMusicService.neteaseService = prevNetease;
        OnlineMusicService.itunesService = prevItunes;
        await serverSub.cancel();
        await server.close(force: true);
      });

      final hotSongs = [
        {'title': '海屿你', 'artist': '马也_Crabbit'},
        {'title': '明知故犯', 'artist': '胡鸿钧'},
        {'title': '于是', 'artist': '郑润泽'},
        {'title': '小城夏天', 'artist': 'LBI利比'},
        {'title': '从前说', 'artist': '小阿七'},
      ];

      for (final s in hotSongs) {
        final url = await OnlineMusicService.resolvePlayableAudioUrl(
          s['title']!,
          s['artist']!,
        );
        expect(
          url,
          isNotNull,
          reason: '${s['title']} 应通过离线确定性 Mock 夹具成功解析可播放直链',
        );
        expect(url!.startsWith('http'), isTrue);
      }
    });
  });
}
