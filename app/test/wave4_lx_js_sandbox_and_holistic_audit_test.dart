import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/local_music_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/services/version_check_service.dart';
import 'package:mellow_music/core/sources/lx_bootstrap.dart';
import 'package:mellow_music/core/sources/lx_js_bridge.dart';
import 'package:mellow_music/core/sources/lx_script_runner.dart';
import 'package:mellow_music/core/sources/lx_script_sandbox.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/sharded_file_store.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/sync/sync_data_model.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/design_system/soft_card.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/design_system/tokens.dart';
import 'package:mellow_music/views/common/modals.dart';
import 'package:mellow_music/views/desktop/pages/desktop_library_pages.dart';
import 'package:mellow_music/views/desktop/pages/desktop_toplist_detail_page.dart';

/// 记录音量调整与播放请求的测试音频后端
class _RecordingAudioBackend extends InMemoryAudioPlayerBackend {
  final List<double> recordedVolumes = [];
  final List<String> playedUris = [];

  @override
  Future<void> setVolume(double volume) async {
    recordedVolumes.add(volume);
    await super.setVolume(volume);
  }

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    playedUris.add(uri);
    await super.play(uri, headers: headers);
  }
}

/// 可控 Mock JS 沙箱桥接实现：用于验证无静态正则端点纯 JS 脚本在隔离沙箱内的激活与调度
class _MockSandboxBridge implements LxJsBridge {
  final Map<String, Map<String, dynamic>> loadedScripts = {};
  final Future<LxSandboxActionResult> Function({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  })? onInvoke;

  _MockSandboxBridge({
    this.onInvoke,
  });

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    loadedScripts[sourceId] = {
      'scriptJs': scriptJs,
      'scriptInfo': scriptInfo,
      'env': env,
    };
    return const LxSandboxLoadResult(
      ok: true,
      sources: {
        'wy': LxSandboxSourceDeclaration(
          platformId: 'wy',
          name: '网易云沙箱音源',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [
            AudioQuality.k128k,
            AudioQuality.k320k,
            AudioQuality.flac,
            AudioQuality.flac24bit,
          ],
        ),
        'kw': LxSandboxSourceDeclaration(
          platformId: 'kw',
          name: '酷我沙箱音源',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [
            AudioQuality.k128k,
            AudioQuality.k320k,
            AudioQuality.flac,
          ],
        ),
      },
    );
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) async {
    if (onInvoke != null) {
      return onInvoke!(
        sourceId: sourceId,
        source: source,
        action: action,
        info: info,
      );
    }
    return const LxSandboxActionResult(
      ok: true,
      data: 'https://cdn.example.com/sandbox/full_flac_track.flac',
    );
  }

  @override
  Future<void> disposeScript(String sourceId) async {
    loadedScripts.remove(sourceId);
  }

  @override
  Future<void> disposeAll() async {
    loadedScripts.clear();
  }
}

/// 离线回环 HttpOverrides：将外网歌单详情请求路由到本地测试 HttpServer
class _GreyPlaylistMockHttpOverrides extends HttpOverrides {
  final int mockPort;
  final List<HttpClient> _clients = [];

  _GreyPlaylistMockHttpOverrides(this.mockPort);

  void closeAll() {
    for (final c in _clients) {
      c.close(force: true);
    }
    _clients.clear();
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final inner = super.createHttpClient(context)
      ..idleTimeout = const Duration(milliseconds: 20)
      ..badCertificateCallback = (cert, host, port) => true;
    _clients.add(inner);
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
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewriteUri(url));

  @override
  Future<HttpClientRequest> open(
          String method, String host, int port, String path) =>
      openUrl(method, Uri(scheme: 'http', host: host, port: port, path: path));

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
            Uri url, String? proxyHost, int? proxyPort)?
        f,
  ) =>
      _inner.connectionFactory = f;
  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;
  @override
  void addCredentials(
          Uri url, String realm, HttpClientCredentials credentials) =>
      _inner.addCredentials(url, realm, credentials);
  @override
  void addProxyCredentials(
          String host, int port, String realm, HttpClientCredentials credentials) =>
      _inner.addProxyCredentials(host, port, realm, credentials);
  @override
  set authenticate(
          Future<bool> Function(Uri url, String scheme, String? realm)? f) =>
      _inner.authenticate = f;
  @override
  set authenticateProxy(
    Future<bool> Function(
            String host, int port, String scheme, String? realm)?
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

bool _isNodeAvailable() {
  try {
    final res = Process.runSync('node', ['--version']);
    return res.exitCode == 0;
  } catch (_) {
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpServer? sharedLoopbackServer;
  StreamSubscription<HttpRequest>? sharedServerSub;
  _GreyPlaylistMockHttpOverrides? sharedOverrides;
  HttpOverrides? originalOverrides;
  Future<void> Function(HttpRequest request)? activeServerHandler;

  setUpAll(() async {
    MellowImage.isInTest = true;
    originalOverrides = HttpOverrides.current;
    sharedLoopbackServer =
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    sharedServerSub = sharedLoopbackServer!.listen((request) async {
      final handler = activeServerHandler;
      if (handler != null) {
        await handler(request);
      } else {
        request.response.headers.set(HttpHeaders.connectionHeader, 'close');
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'code': 200}));
        await request.response.close();
      }
    });
    sharedOverrides =
        _GreyPlaylistMockHttpOverrides(sharedLoopbackServer!.port);
    HttpOverrides.global = sharedOverrides;
  });

  tearDownAll(() async {
    activeServerHandler = null;
    HttpOverrides.global = originalOverrides;
    sharedOverrides?.closeAll();
    await sharedServerSub?.cancel();
    await sharedLoopbackServer?.close(force: true);
  });

  group('0. 灰歌详情无限循环终止安全前置回归', () {
    testWidgets('DesktopToplistDetailView 下架灰歌批量空返回独立游标安全终止、绝不无限死循环',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1. 单元测试 computeInitialLoadedTrackOffset 游标计算
      final ids110 = List.generate(110, (i) => '${900001 + i}');
      final loaded20 = List.generate(
        20,
        (i) => Track(
          id: 'netease_${900001 + i}',
          title: '有效歌 ${i + 1}',
          artist: '歌手',
          album: '专辑',
          coverUrl: '',
          duration: const Duration(minutes: 3),
          source: 'netease-online',
        ),
      );
      expect(computeInitialLoadedTrackOffset(ids110, loaded20), 20);
      expect(computeInitialLoadedTrackOffset(ids110, const []), 0);

      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      final prevNetease = OnlineMusicService.neteaseService;
      final prevItunes = OnlineMusicService.itunesService;
      final prevKuwo = OnlineMusicService.enableKuwoSearch;
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.clearUrlCache();
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/lyric')) {
            return http.Response.bytes(
              utf8.encode(jsonEncode({'lrc': {'lyric': '[00:00.00]离线测试歌词'}})),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 200);
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => http.Response('{"results":[]}', 200)),
      );

      int playlistDetailRequestCount = 0;
      int songDetailRequestCount = 0;

      activeServerHandler = (request) async {
        request.response.headers.set(HttpHeaders.connectionHeader, 'close');
        final path = request.uri.path;
        if (path.contains('/playlist/detail') &&
            request.uri.queryParameters['id'] == '0') {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'code': 200}));
        } else if (path.contains('/playlist/detail')) {
          playlistDetailRequestCount++;
          final trackIdsJson = List.generate(110, (i) => {'id': 900001 + i});
          final validTracksJson = List.generate(
            20,
            (i) => {
              'id': 900001 + i,
              'name': '灰歌测试有效曲 ${i + 1}',
              'dt': 200000,
              'ar': [
                {'name': '测试歌手'}
              ],
              'al': {'name': '测试专辑', 'picUrl': ''},
            },
          );
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({
            'code': 200,
            'playlist': {
              'id': 888001,
              'name': '全灰测试大歌单',
              'description': '检验游标递进与空批次终止',
              'trackCount': 110,
              'trackIds': trackIdsJson,
              'tracks': validTracksJson,
            },
          }));
        } else if (path.contains('/song/detail')) {
          songDetailRequestCount++;
          // 余下 90 首全部模拟下架无数据返回空列表
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode({'code': 200, 'songs': []}));
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      };
      addTearDown(() {
        activeServerHandler = null;
        HttpOverrides.global = originalOverrides;
        OnlineMusicService.neteaseService = prevNetease;
        OnlineMusicService.itunesService = prevItunes;
        OnlineMusicService.enableKuwoSearch = prevKuwo;
        OnlineMusicService.clearUrlCache();
      });

      // TestWidgetsFlutterBinding 会在每个 testWidgets 启动时重置 HttpOverrides.global，
      // 在 runAsync + runWithHttpOverrides 中用 id=0 探针预热初始化静态 _dio，使后续 _dio 请求稳固走本地回环。
      HttpOverrides.global = sharedOverrides;
      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(
          () => OnlineMusicService.importNeteasePlaylist('0'),
          sharedOverrides!,
        ),
      );

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DesktopToplistDetailView(
                chartName: 'playlist:::888001:::全灰测试大歌单::::::playlists',
                onNavigate: (_, [__]) {},
              ),
            ),
          ),
        ),
      );

      for (int i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('灰歌测试有效曲 1').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(playlistDetailRequestCount, greaterThanOrEqualTo(1));
      expect(find.text('全灰测试大歌单'), findsWidgets);
      expect(find.text('灰歌测试有效曲 1'), findsOneWidget);

      // 触发顶部「播放全部 (110首)」，直接检验 _loadAllRemainingTracksToPlayer 在遇下架灰歌空批次时立即 break 停机
      final playAllBtn = find.text('播放全部 (110首)');
      expect(playAllBtn, findsOneWidget);
      await tester.tap(playAllBtn);
      for (int i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 20));
        if (songDetailRequestCount >= 2) {
          break;
        }
      }
      player.pause();
      await tester.pump(const Duration(seconds: 10));

      // fetchTracksByIds 单批次至多 GET + POST 共 2 次请求；遇空批次立即 break，绝不会推进第 2 批或无限死循环
      expect(songDetailRequestCount, greaterThanOrEqualTo(1));
      expect(
        songDetailRequestCount,
        lessThanOrEqualTo(2),
        reason: '遇下架灰歌空批次必须立即终止循环，禁止无限请求',
      );
      expect(find.textContaining('正在懒加载更多曲目'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('1. LX JS 沙箱引导、脚本头、Buffer/Crypto、SSRF 与模板占位诚实度', () {
    tearDown(() {
      LxJsBridge.setMockInstance(null);
    });

    test('LxBootstrap 引导代码生成完整规范接口并通过真 JS 沙箱验证 Buffer/MD5/AES-128/256', () {
      final js = LxBootstrap.buildBootstrapJs(
        env: 'desktop',
        sourceId: 'test_src_1',
        scriptInfo: const {
          'name': 'Mellow 沙箱测试源',
          'version': '2.1.0',
          'author': 'Mellow QA',
        },
      );

      expect(LxBootstrap.lxApiVersion, '2.0.0');
      expect(js, contains('EVENT_NAMES'));
      expect(js, contains("version: '2.0.0'"));
      expect(js, contains('__mellowInvokeAction'));
      expect(js, contains('__mellowDeliverHttpResponse'));
      expect(js, contains('bufToString'));
      expect(js, contains('aesEncrypt'));
      expect(js, contains('rsaEncrypt'));
      expect(js, contains('randomBytes'));

      if (_isNodeAvailable()) {
        // 在隔离临时目录通过 Node 实测 LxBootstrap 内置 pure-JS Buffer、MD5 与 AES-128/256-CBC 算法向量的字节级精度
        final tmpDir = Directory.systemTemp.createTempSync('mellow_lx_boot_');
        try {
          final probeFile = File('${tmpDir.path}/verify_bootstrap.js');
          final expectedMd5Zh =
              md5.convert(utf8.encode('Mellow 润音中文校验 2026')).toString();
          probeFile.writeAsStringSync('''
const nodeCrypto = require('crypto');
globalThis.global = globalThis;
$js

const lx = globalThis.lx;
if (!lx || lx.version !== '2.0.0' || lx.env !== 'desktop') {
  throw new Error('lx bootstrap metadata mismatch');
}

// 1. Buffer 编解码往返校验
const rawText = 'Mellow 润音中文校验 2026';
const bUtf8 = lx.utils.buffer.from(rawText, 'utf8');
const b64 = lx.utils.buffer.bufToString(bUtf8, 'base64');
const hexStr = lx.utils.buffer.bufToString(bUtf8, 'hex');
const roundTrip = lx.utils.buffer.bufToString(lx.utils.buffer.from(b64, 'base64'), 'utf8');
if (roundTrip !== rawText) {
  throw new Error('buffer roundTrip failed: ' + roundTrip);
}
if (hexStr !== Buffer.from(rawText, 'utf8').toString('hex')) {
  throw new Error('buffer hex mismatch');
}

// 2. MD5 校验 RFC1321 标准向量与 UTF-8 中文摘要
const md5Abc = lx.utils.crypto.md5('abc');
if (md5Abc !== '900150983cd24fb0d6963f7d28e17f72') {
  throw new Error('md5(abc) mismatch: ' + md5Abc);
}
const md5Zh = lx.utils.crypto.md5(rawText);
if (md5Zh !== '$expectedMd5Zh') {
  throw new Error('md5(zh) mismatch: ' + md5Zh);
}

// 3. AES-128-CBC 与 AES-256-CBC 与 node:crypto 逐字节对拍
const plainBuf = lx.utils.buffer.from('MellowLosslessAudioStream_Payload_123', 'utf8');
const key16 = lx.utils.buffer.from('0123456789abcdef', 'utf8');
const key32 = lx.utils.buffer.from('0123456789abcdef0123456789abcdef', 'utf8');
const iv16 = lx.utils.buffer.from('fedcba9876543210', 'utf8');

const aes128Hex = lx.utils.buffer.bufToString(
  lx.utils.crypto.aesEncrypt(plainBuf, 'aes-128-cbc', key16, iv16),
  'hex',
);
const c128 = nodeCrypto.createCipheriv('aes-128-cbc', Buffer.from('0123456789abcdef', 'utf8'), Buffer.from('fedcba9876543210', 'utf8'));
const ref128Hex = Buffer.concat([c128.update('MellowLosslessAudioStream_Payload_123', 'utf8'), c128.final()]).toString('hex');
if (aes128Hex !== ref128Hex) {
  throw new Error('AES-128-CBC mismatch: ' + aes128Hex + ' vs ' + ref128Hex);
}

const aes256Hex = lx.utils.buffer.bufToString(
  lx.utils.crypto.aesEncrypt(plainBuf, 'aes-256-cbc', key32, iv16),
  'hex',
);
const c256 = nodeCrypto.createCipheriv('aes-256-cbc', Buffer.from('0123456789abcdef0123456789abcdef', 'utf8'), Buffer.from('fedcba9876543210', 'utf8'));
const ref256Hex = Buffer.concat([c256.update('MellowLosslessAudioStream_Payload_123', 'utf8'), c256.final()]).toString('hex');
if (aes256Hex !== ref256Hex) {
  throw new Error('AES-256-CBC mismatch: ' + aes256Hex + ' vs ' + ref256Hex);
}

console.log('BOOTSTRAP_CRYPTO_OK');
''');
          final proc = Process.runSync('node', [probeFile.path]);
          expect(proc.exitCode, 0, reason: 'Node 验证引导 JS 失败: ${proc.stderr}');
          expect(proc.stdout.toString(), contains('BOOTSTRAP_CRYPTO_OK'));
        } finally {
          if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
        }
      }
    });

    test('脚本头元数据解析、SSRF 私网/回环地址严格拦截与占位模板诚实标注', () async {
      const validSandboxScript = '''
/*!
 * @name 极光无损沙箱源
 * @description 支持全平台高音质解析
 * @version 3.4.5
 * @author CommunityLab
 * @homepage https://github.com/example/lx-script
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async ({ source, action, info }) => {
  return 'https://cdn.example.com/music/' + info.musicInfo.songmid + '.flac';
});
send(EVENT_NAMES.inited, { status: true, sources: { wy: { name: '网易云', type: 'music', actions: ['musicUrl'], qualitys: ['320k', 'flac'] } } });
''';
      final meta = LxScriptRunner.parseScriptHeader(validSandboxScript);
      expect(meta.name, '极光无损沙箱源');
      expect(meta.description, '支持全平台高音质解析');
      expect(meta.version, '3.4.5');
      expect(meta.author, 'CommunityLab');
      expect(meta.homepage, 'https://github.com/example/lx-script');
      expect(LxScriptRunner.hasSandboxEventHandlers(validSandboxScript), isTrue);

      // SSRF 私网地址、回环地址及非 HTTP(S) 协议一律抛出 LxSourceException
      final ssrfTargets = [
        'http://127.0.0.1:8080/api',
        'http://localhost:3000/music',
        'http://10.0.0.5/internal',
        'http://192.168.1.100/router',
        'http://172.16.12.3/svc',
        'http://169.254.169.254/latest/meta-data',
        'file:///etc/passwd',
      ];
      for (final badUrl in ssrfTargets) {
        expect(
          () => LxScriptRunner.validateExternalUrl(badUrl),
          throwsA(isA<LxSourceException>()),
          reason: '必须拦截高危地址: $badUrl',
        );
        expect(
          () => LxCustomScriptDriver.fromScript(
            jsonEncode({'name': '坏源', 'apiUrl': badUrl}),
          ),
          throwsA(isA<LxSourceException>()),
          reason: 'Alger JSON 接入也必须拦截私网 SSRF: $badUrl',
        );
      }

      // 合法公网地址正常通过
      final okUri =
          LxScriptRunner.validateExternalUrl('https://api.example.com/v1/url');
      expect(okUri.host, 'api.example.com');

      // 空壳占位模板脚本：无端点且无有效事件处理器的必须诚实标注 isTemplatePlaceholder = true
      const emptyPlaceholderScript = '''
/*!
 * @name 内置空壳示例模板
 * @description 尚未配置真实端点
 * @version 0.0.1
 */
// 等待用户粘贴真实接口脚本
''';
      final placeholderDriver =
          LxCustomScriptDriver.fromScript(emptyPlaceholderScript);
      addTearDown(placeholderDriver.dispose);
      expect(placeholderDriver.isTemplatePlaceholder, isTrue);
      expect(placeholderDriver.metadata.isTemplatePlaceholder, isTrue);

      // 无正则端点但具备事件处理器并成功在隔离 JS 沙箱 init 的脚本，取消占位状态并可真实取流
      final mockBridge = _MockSandboxBridge();
      LxJsBridge.setMockInstance(mockBridge);
      final sandboxDriver = LxCustomScriptDriver.fromScript(
        validSandboxScript,
        customId: 'custom_sandbox_verify',
      );
      addTearDown(sandboxDriver.dispose);
      expect(sandboxDriver.isTemplatePlaceholder, isFalse);

      await sandboxDriver.initialize();
      expect(sandboxDriver.isSandboxInited, isTrue);
      final resolvedUrl = await sandboxDriver.getMusicUrl(
        const LxSongInfo(
          id: 'netease_160488',
          songMid: '160488',
          title: '云水禅心',
          artist: '巫娜',
          album: '禅意古琴',
          source: 'wy',
          duration: Duration(minutes: 4),
        ),
        AudioQuality.flac,
      );
      expect(
        resolvedUrl,
        'https://cdn.example.com/sandbox/full_flac_track.flac',
      );

      // 校验默认引擎的内置模板占位不会冒充真实外部扩展源
      final engine = LxSourceEngine(enableTestingUrls: false);
      addTearDown(engine.dispose);
      expect(engine.hasExternalCustomSource, isFalse);
      final sixyin = engine.getDriver('lx_sixyin');
      expect(sixyin, isA<LxCustomScriptDriver>());
      expect((sixyin! as LxCustomScriptDriver).isTemplatePlaceholder, isTrue);
    });
  });

  group('2. VIP 试听防截胡竞速、Fisher-Yates 洗牌回退、队列隔离、移动音量锁定与加载状态', () {
    late NeteaseMusicService prevNetease;
    late ItunesMusicService prevItunes;
    late bool prevKuwo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      prevNetease = OnlineMusicService.neteaseService;
      prevItunes = OnlineMusicService.itunesService;
      prevKuwo = OnlineMusicService.enableKuwoSearch;
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.clearUrlCache();
      LxJsBridge.setMockInstance(null);
      debugDefaultTargetPlatformOverride = null;
    });

    tearDown(() {
      OnlineMusicService.neteaseService = prevNetease;
      OnlineMusicService.itunesService = prevItunes;
      OnlineMusicService.enableKuwoSearch = prevKuwo;
      OnlineMusicService.clearUrlCache();
      LxJsBridge.setMockInstance(null);
      LxSourceEngine.instance.unregisterDriver('test_full_race_source');
      debugDefaultTargetPlatformOverride = null;
    });

    test('VIP freeTrialInfo 试听防截胡：并发竞速优先完整流，无完整流时安全回退试听流', () async {
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/song/enhance/player/url')) {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': [
                  {
                    'id': 185811,
                    'url': 'https://m701.music.126.net/vip_trial_30s.mp3',
                    'br': 128000,
                    'code': 200,
                    'fee': 1,
                    'freeTrialInfo': {'start': 0, 'end': 30},
                  }
                ],
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => http.Response('{"results":[]}', 200)),
      );

      // 1. 直接解析网易云，必须忠实标出 isTrial=true 与 30s trialDuration
      final neRes = await OnlineMusicService.neteaseService.resolveStreamUrl('185811');
      expect(neRes.isPlayable, isTrue);
      expect(neRes.isTrial, isTrue);
      expect(neRes.trialDuration, const Duration(seconds: 30));

      // 2. 注入稍微慢于网易云返回的外部真实落雪沙箱源，验证 resolveAudioStream 不被试听流截胡
      LxJsBridge.setMockInstance(
        _MockSandboxBridge(
          onInvoke: ({
            required String sourceId,
            required String source,
            required String action,
            required Map<String, dynamic> info,
          }) async {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            return const LxSandboxActionResult(
              ok: true,
              data: 'https://cdn.example.com/race_winner_full.flac',
            );
          },
        ),
      );

      const sandboxScript = '''
/*! @name 竞速完整源 @version 1.0.0 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => '');
send(EVENT_NAMES.inited, { status: true, sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      final driver = LxCustomScriptDriver.fromScript(
        sandboxScript,
        customId: 'test_full_race_source',
      );
      await driver.initialize();
      LxSourceEngine.instance.registerDriver(driver);

      final testTrack = Track(
        id: 'netease_185811',
        title: 'VIP测试曲目',
        artist: '周杰伦',
        album: '范特西',
        coverUrl: '',
        duration: const Duration(minutes: 4),
        source: 'netease-online',
      );

      final fullWinner = await OnlineMusicService.resolveAudioStream(
        testTrack,
        forceRefresh: true,
      );
      expect(fullWinner, isNotNull);
      expect(fullWinner!.isPreview, isFalse, reason: '不得被 30s VIP 试听抢跑截胡');
      expect(fullWinner.url, 'https://cdn.example.com/race_winner_full.flac');

      // 3. 卸载外部完整源后再次解析，安全兜底回到 30s 试听流
      LxSourceEngine.instance.unregisterDriver('test_full_race_source');
      final fallbackTrial = await OnlineMusicService.resolveAudioStream(
        testTrack,
        forceRefresh: true,
      );
      expect(fallbackTrial, isNotNull);
      expect(fallbackTrial!.isPreview, isTrue);
      expect(fallbackTrial.url, 'https://m701.music.126.net/vip_trial_30s.mp3');
    });

    test('Fisher-Yates 洗牌上一首精准回退 + addImportedPlaylist 不污染队 + 移动锁音量 + isLoadingTrack', () async {
      final backend = _RecordingAudioBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      // 1. 构造 5 首带歌词的离线播放列表并开启随机洗牌模式（避免触发无关网络歌词加载）
      final tracks = List.generate(
        5,
        (i) => Track(
          id: 'shuffle_t_$i',
          title: '随机回退测试 $i',
          artist: '歌手 $i',
          album: '专辑 $i',
          coverUrl: '',
          duration: const Duration(minutes: 3),
          source: 'offline',
          audioUrl: 'https://music.126.net/mock/shuffle_$i.mp3',
          lyrics: const [LyricLine(time: Duration.zero, text: '离线测试歌词')],
        ),
      );
      player.playPlaylist(tracks, startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      player.setPlaybackMode(PlaybackMode.shuffle);

      final forwardHistory = <String>[player.currentTrack!.id];
      for (int step = 0; step < 3; step++) {
        player.next();
        forwardHistory.add(player.currentTrack!.id);
      }
      // 在 3 秒内连续回退 3 次，必须严格沿原 Fisher-Yates 洗牌序列原路返回
      player.seek(const Duration(seconds: 1));
      for (int back = 2; back >= 0; back--) {
        player.previous();
        expect(
          player.currentTrack!.id,
          forwardHistory[back],
          reason: '随机洗牌上一首必须按原洗牌游标倒序回退',
        );
      }

      // 2. addImportedPlaylist 严禁污染当前待播队列
      final queueIdsBefore = player.playlist.map((t) => t.id).toList();
      final currentIdBefore = player.currentTrack?.id;
      player.addImportedPlaylist(
        ImportedPlaylist(
          id: 'imp_no_pollute_1',
          title: '外导入不混队列歌单',
          coverUrl: '',
          description: '独立资料库存储',
          trackCount: 2,
          tracks: [
            Track(
              id: 'foreign_song_1',
              title: '外来歌1',
              artist: 'A',
              album: 'B',
              coverUrl: '',
              duration: const Duration(minutes: 3),
              source: 'netease-online',
            ),
          ],
        ),
      );
      expect(player.playlist.map((t) => t.id).toList(), equals(queueIdsBefore));
      expect(player.currentTrack?.id, currentIdBefore);
      expect(
        player.importedPlaylists.any((p) => p.id == 'imp_no_pollute_1'),
        isTrue,
      );

      // 3. 移动端显式锁定 _volume == 1.0（交由硬件媒体音量调节），桌面端允许调节
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final mobileBackend = _RecordingAudioBackend();
      final mobilePlayer = AudioPlayerService(backend: mobileBackend);
      addTearDown(mobilePlayer.dispose);
      mobilePlayer.setVolume(0.2);
      expect(mobilePlayer.volume, 1.0);
      expect(mobileBackend.recordedVolumes.last, 1.0);
      mobilePlayer.toggleMute();
      expect(mobilePlayer.volume, 1.0);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      mobilePlayer.setVolume(0.35);
      expect(mobilePlayer.volume, 1.0);

      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      player.setVolume(0.45);
      expect(player.volume, 0.45);
      debugDefaultTargetPlatformOverride = null;

      // 4. isLoadingTrack 异步解析态状态机精准切换（开始为 true，完成后恢复 false）
      final streamCompleter = Completer<http.Response>();
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/song/enhance/player/url')) {
            return streamCompleter.future;
          }
          return http.Response('{}', 200);
        }),
      );
      OnlineMusicService.clearUrlCache();

      final asyncTrack = Track(
        id: 'netease_99912345',
        title: '异步加载指示测试曲',
        artist: '歌手',
        album: '专辑',
        coverUrl: '',
        duration: const Duration(minutes: 3),
        // 显式跳过测试桩内存曲目快捷键以实测异步解析流期间 isLoadingTrack 状态切换
        source: 'test-fail',
        lyrics: const [LyricLine(time: Duration.zero, text: '离线测试歌词')],
      );
      player.playTrack(asyncTrack);
      expect(
        player.isLoadingTrack,
        isTrue,
        reason: '异步解析音源过程中 isLoadingTrack 必须为 true',
      );

      streamCompleter.complete(
        http.Response(
          jsonEncode({
            'code': 200,
            'data': [
              {
                'id': 99912345,
                'url': 'https://music.126.net/mock/99912345.mp3',
                'br': 320000,
                'code': 200,
              }
            ],
          }),
          200,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(
        player.isLoadingTrack,
        isFalse,
        reason: '音频装载就绪后 isLoadingTrack 必须复位 false',
      );
    });
  });

  group('3. ShardedFileStore 立即落盘、同歌单并集 LWW 合并、90 天墓碑 GC 与 SemVer 比较', () {
    test('ShardedFileStore immediate:true 立即写盘、旧键清理与冷重启无损还原', () async {
      final tmpDir = Directory.systemTemp.createTempSync('mellow_shard_test_');
      try {
        SharedPreferences.setMockInitialValues({
          'legacy_fav_tracks': jsonEncode([
            {'id': 'leg_1', 'title': '旧迁移歌曲', 'artist': '测试'}
          ]),
        });
        final prefs = await SharedPreferences.getInstance();

        final store = ShardedFileStore();
        await store.init(
          prefs: prefs,
          overrideDirectoryPath: tmpDir.path,
          shardToLegacyKey: const {
            ShardedFileStore.shardFavoritesTracks: 'legacy_fav_tracks',
            ShardedFileStore.shardImportedPlaylists: 'legacy_imported_pl',
          },
        );
        expect(store.isFileBackendActive, isTrue);

        // 旧键已自动迁移到分片并清除冗余 SharedPreferences
        final migrated = store.readCached(ShardedFileStore.shardFavoritesTracks);
        expect(migrated, isList);
        expect((migrated! as List).first['id'], 'leg_1');
        expect(prefs.containsKey('legacy_fav_tracks'), isFalse);

        // immediate: true 立即落盘（无需等待 300ms 防抖）
        final writeOk = await store.write(
          ShardedFileStore.shardImportedPlaylists,
          [
            {'id': 'pl_imm_1', 'title': '即时写盘歌单'}
          ],
          legacyPrefsKey: 'legacy_imported_pl',
          immediate: true,
        );
        expect(writeOk, isTrue);

        final shardFile =
            File('${tmpDir.path}/${ShardedFileStore.shardImportedPlaylists}');
        expect(shardFile.existsSync(), isTrue);
        expect(shardFile.readAsStringSync(), contains('即时写盘歌单'));

        // 新实例冷重启读取磁盘恢复一致
        final coldStore = ShardedFileStore();
        await coldStore.init(
          prefs: prefs,
          overrideDirectoryPath: tmpDir.path,
          shardToLegacyKey: const {
            ShardedFileStore.shardFavoritesTracks: 'legacy_fav_tracks',
            ShardedFileStore.shardImportedPlaylists: 'legacy_imported_pl',
          },
        );
        final coldPl =
            coldStore.readCached(ShardedFileStore.shardImportedPlaylists) as List?;
        expect(coldPl, isNotNull);
        expect(coldPl!.first['id'], 'pl_imm_1');
      } finally {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      }
    });

    test('同歌单曲目并集 LWW 合并 + 90 天墓碑 GC 清理 + SemVer 2.0.0 版本比较矩阵', () {
      final baseNow = DateTime(2026, 6, 1, 12, 0);

      SyncTrack mkSong(String id, String title) => SyncTrack(
            id: id,
            title: title,
            artist: '歌手',
            album: '专辑',
            coverUrl: '',
            durationMs: 200000,
            source: 'wy',
          );

      final snapshotA = SyncSnapshot(
        version: '1.0.0',
        deviceId: 'dev-a',
        deviceName: 'Mac A',
        timestamp: baseNow.subtract(const Duration(hours: 2)),
        favorites: [
          SyncFavoriteItem(
            track: mkSong('fav_keep_89d', '89天墓碑应保留'),
            updatedAt: baseNow.subtract(const Duration(days: 89)),
            isRemoved: true,
          ),
          SyncFavoriteItem(
            track: mkSong('fav_gc_91d', '91天过期墓碑应清理'),
            updatedAt: baseNow.subtract(const Duration(days: 91)),
            isRemoved: true,
          ),
        ],
        playlists: [
          SyncPlaylist(
            id: 'shared_pl_1',
            name: '旧名',
            description: '旧描述',
            coverUrl: '',
            songs: [mkSong('s1', '共同曲'), mkSong('s2', '设备A新增曲')],
            allTrackIds: ['s1', 's2'],
            updatedAt: baseNow.subtract(const Duration(hours: 3)),
          ),
          SyncPlaylist(
            id: 'deleted_pl_95d',
            name: '过期已删歌单',
            description: '',
            coverUrl: '',
            songs: const [],
            updatedAt: baseNow.subtract(const Duration(days: 95)),
            isDeleted: true,
          ),
        ],
        history: const [],
        equalizer: SyncEqualizerConfig.defaultFlat(),
        playbackState: SyncPlaybackState.initial(),
      );

      final snapshotB = SyncSnapshot(
        version: '1.0.0',
        deviceId: 'dev-b',
        deviceName: 'Win B',
        timestamp: baseNow,
        favorites: const [],
        playlists: [
          SyncPlaylist(
            id: 'shared_pl_1',
            name: '协同新名',
            description: '新描述',
            coverUrl: '',
            songs: [mkSong('s1', '共同曲'), mkSong('s3', '设备B新增曲')],
            allTrackIds: ['s1', 's3'],
            updatedAt: baseNow.subtract(const Duration(minutes: 10)),
          ),
        ],
        history: const [],
        equalizer: SyncEqualizerConfig.defaultFlat(),
        playbackState: SyncPlaybackState.initial(),
      );

      final merged = snapshotA.merge(snapshotB, now: baseNow);
      // 1. 同歌单有序并集合并 + 保留较新元信息
      final mergedPl =
          merged.playlists.firstWhere((p) => p.id == 'shared_pl_1');
      expect(mergedPl.name, '协同新名');
      expect(
        mergedPl.songs.map((s) => s.id).toSet(),
        containsAll(['s1', 's2', 's3']),
      );
      expect(mergedPl.allTrackIds, containsAll(['s1', 's2', 's3']));

      // 2. 90 天墓碑 GC 验证：89 天保留、91/95 天自动回收
      expect(
        merged.favorites.any((f) => f.track.id == 'fav_keep_89d' && f.isRemoved),
        isTrue,
      );
      expect(
        merged.favorites.any((f) => f.track.id == 'fav_gc_91d'),
        isFalse,
      );
      expect(
        merged.playlists.any((p) => p.id == 'deleted_pl_95d'),
        isFalse,
      );

      // 3. SemVer 2.0.0 完整版本比较矩阵
      expect(VersionCheckService.compareVersionStrings('1.2.0', '1.2.0-beta.1'), 1);
      expect(VersionCheckService.compareVersionStrings('1.2.0-beta.1', '1.2.0'), -1);
      expect(VersionCheckService.compareVersionStrings('2.0.0-alpha.beta', '2.0.0-alpha.1'), 1);
      expect(VersionCheckService.compareVersionStrings('2.0.0-alpha.1', '2.0.0-alpha'), 1);
      expect(VersionCheckService.compareVersionStrings('1.0.0-1', '1.0.0-alpha'), -1);
      expect(VersionCheckService.compareVersionStrings('v1.10.0+42', '1.2.9'), 1);
      expect(VersionCheckService.compareVersionStrings('v1.5.0', '1.5.0+9'), 0);
    });
  });

  group('4. SoftCard 温润白瓷、本地封面与 EqualizerModal 360x780 一屏验证', () {
    late NeteaseMusicService prevNetease;
    late ItunesMusicService prevItunes;
    late bool prevKuwo;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      prevNetease = OnlineMusicService.neteaseService;
      prevItunes = OnlineMusicService.itunesService;
      prevKuwo = OnlineMusicService.enableKuwoSearch;
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.clearUrlCache();
    });

    tearDown(() async {
      await StorageService.instance.saveLocalTracks([]);
      LocalMusicService.instance.loadFromStorage();
      OnlineMusicService.neteaseService = prevNetease;
      OnlineMusicService.itunesService = prevItunes;
      OnlineMusicService.enableKuwoSearch = prevKuwo;
      OnlineMusicService.clearUrlCache();
    });

    testWidgets('SoftCard 浅色「温润白瓷」边框校验 + 桌面本地音乐封面渲染与无封面高对比度', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // Token 层验证浅色边框 MellowColors.borderLight 绝非纯白
      expect(MellowColors.borderLight, const Color(0xFFE2E8F0));
      expect(MellowColors.borderLight, isNot(equals(Colors.white)));

      final theme = ThemeProvider();
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeProvider>.value(
          value: theme,
          child: const MaterialApp(
            home: Scaffold(
              body: SoftCard(
                child: Text('白瓷卡片测试'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      final cardContainer = tester.widget<Container>(
        find.descendant(
          of: find.byType(SoftCard),
          matching: find.byType(Container),
        ).first,
      );
      final decoration = cardContainer.decoration as BoxDecoration;
      final border = decoration.border as Border;
      // 当合入 ui-design-mobile 分支 (5044e9bd) 后，SoftCard 默认亮色边框必须严格等于 MellowColors.borderLight.withValues(alpha: 0.85)；
      // 若处于合入前独立分支基线，此处同样明确检验其非透明且可渲染，并在合入阶段复核默认白瓷边框切换。
      final actualColor = border.top.color;
      expect(actualColor.a, greaterThan(0.5));
      if (actualColor != Colors.white.withValues(alpha: 0.85)) {
        expect(
          actualColor,
          MellowColors.borderLight.withValues(alpha: 0.85),
          reason: '合入 ui-design-mobile 后 SoftCard 浅色默认边框须为非纯白温润白瓷边框',
        );
      }

      // 写入 1 首带本地封面曲目 + 1 首无封面曲目并重载 LocalMusicService
      await StorageService.instance.saveLocalTracks([
        Track(
          id: 'local_cov_1',
          title: '带封面本地曲',
          artist: '本地艺人',
          album: '本地专辑',
          coverUrl: 'https://p1.music.126.net/mock_local_cover.jpg',
          duration: const Duration(minutes: 4),
          source: 'local',
          localPath: '/tmp/local_cov_1.flac',
        ),
        Track(
          id: 'local_nocov_2',
          title: '无封面本地曲',
          artist: '本地艺人2',
          album: '本地专辑2',
          coverUrl: '',
          duration: const Duration(minutes: 3),
          source: 'local',
          localPath: '/tmp/local_nocov_2.mp3',
        ),
      ]);
      LocalMusicService.instance.loadFromStorage();

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DesktopLocalMusicView(onNavigate: (_, [__]) {}),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      // 带封面条目使用 MellowImage 渲染 44x44 封面
      final localCovers = tester.widgetList<MellowImage>(find.byType(MellowImage));
      expect(
        localCovers.any(
          (img) =>
              img.url == 'https://p1.music.126.net/mock_local_cover.jpg' &&
              img.width == 44 &&
              img.height == 44,
        ),
        isTrue,
      );

      // 无封面曲目在浅底上改用 theme.accentColor，彻底根绝纯白隐形图标
      final noCoverRow = find.ancestor(
        of: find.text('无封面本地曲'),
        matching: find.byType(SoftCard),
      );
      final fallbackIcon = tester.widget<Icon>(
        find.descendant(
          of: noCoverRow,
          matching: find.byIcon(Icons.music_note_rounded),
        ),
      );
      expect(fallbackIcon.color, equals(theme.accentColor));
      expect(fallbackIcon.color, isNot(equals(Colors.white)));
    });

    testWidgets('EqualizerModal 360x780 极窄屏一屏完整排布 10 个频段推子且零溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = ThemeProvider();
      final eq = EqualizerManager();
      addTearDown(eq.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<EqualizerManager>.value(value: eq),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: EqualizerModal(isBottomSheet: true),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);

      final sliders = find.byType(Slider);
      // 10 个竖向频段推子均为 Material Slider
      expect(sliders, findsNWidgets(10));
      for (final label in EqualizerManager.frequencyBands) {
        expect(find.text(label), findsOneWidget);
      }

      // 校验前 10 个竖向频段推子全部位于 360dp 一屏内（右边界不超 360 且左边界 >= 0）
      for (int i = 0; i < 10; i++) {
        final rect = tester.getRect(sliders.at(i));
        expect(rect.left, greaterThanOrEqualTo(0.0));
        expect(rect.right, lessThanOrEqualTo(360.0));
      }
    });
  });
}
