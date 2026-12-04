import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/audio/windows_smtc_service.dart';
import 'package:mellow_music/core/sources/daily_recommend_service.dart';
import 'package:mellow_music/core/sources/lx_js_bridge.dart';
import 'package:mellow_music/core/sources/lx_official_driver.dart';
import 'package:mellow_music/core/sources/lx_script_sandbox.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/sources/scenario_playlist_service.dart';
import 'package:mellow_music/core/storage/sharded_file_store_io.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/window/desktop_floating_lyric_service.dart';

class _MockDioAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) onFetch;

  _MockDioAdapter(this.onFetch);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      onFetch(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _jsonBody(Object data, {int statusCode = 200}) {
  final bytes = Uint8List.fromList(utf8.encode(jsonEncode(data)));
  return ResponseBody.fromBytes(
    bytes,
    statusCode,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );
}

class _DelayableInMemoryBackend extends InMemoryAudioPlayerBackend {
  Duration? overrideNextDuration;

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    if (overrideNextDuration != null) {
      // 不立即 emit 固定 3:30 时长，便于精准测试切歌瞬间的 metadata 时长同步
      await super.setVolume(volume);
      lastPlayedUri = uri;
      lastPlayHeaders = headers != null ? Map<String, String>.from(headers) : null;
      return;
    }
    await super.play(uri, headers: headers);
  }
}

class _SilentMockJsBridge implements LxJsBridge {
  final Future<LxSandboxActionResult> Function(String sourceId, String action, Map<String, dynamic> info) onInvoke;

  _SilentMockJsBridge(this.onInvoke);

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    return const LxSandboxLoadResult(
      ok: true,
      sources: {
        'wy': LxSandboxSourceDeclaration(
          platformId: 'wy',
          name: '测试沙箱源',
          type: 'music',
          actions: ['musicUrl', 'lyric'],
          qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
        ),
        'kw': LxSandboxSourceDeclaration(
          platformId: 'kw',
          name: '酷我沙箱',
          type: 'music',
          actions: ['musicUrl', 'lyric'],
          qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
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
  }) =>
      onInvoke(sourceId, action, info);

  @override
  Future<void> disposeScript(String sourceId) async {}

  @override
  Future<void> disposeAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NeteaseMusicService prevNetease;
  late ItunesMusicService prevItunes;
  late bool prevKuwo;
  late bool prevKugou;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;
    prevKugou = OnlineMusicService.enableKugouSearch;

    OnlineMusicService.clearUrlCache();
    OnlineMusicService.customDio = null;
    OnlineMusicService.enableKuwoSearch = true;
    OnlineMusicService.enableKugouSearch = true;

    OnlineMusicService.neteaseService = NeteaseMusicService(
      client: MockClient((_) async => http.Response('{"code":200,"data":[],"result":{"songs":[]}}', 200)),
    );
    OnlineMusicService.itunesService = ItunesMusicService(
      client: MockClient((_) async => http.Response('{"results":[]}', 200)),
    );
  });

  tearDown(() async {
    OnlineMusicService.customDio = null;
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.enableKugouSearch = prevKugou;
    OnlineMusicService.clearUrlCache();
    LxJsBridge.setMockInstance(null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('1. 酷我 mobi.s 签名取流、防盗链短音频剔除与 LxOfficialSourceDriver', () {
    test('OnlineMusicService._fetchKuwoMobiStream 按 2000kflac->320kmp3->128kmp3 阶梯降级且剔除 duration<=15s 与毒链', () async {
      final requestedBrs = <String>[];
      final requestedUris = <Uri>[];

      final dio = Dio();
      dio.httpClientAdapter = _MockDioAdapter((options) async {
        requestedUris.add(options.uri);
        if (options.uri.host == 'mobi.kuwo.cn' && options.uri.path == '/mobi.s') {
          final br = options.uri.queryParameters['br'] ?? '';
          requestedBrs.add(br);
          if (br == '2000kflac') {
            // 1. 返回 duration<=15s 防盗链试听短音频 -> 必须剔除
            return _jsonBody({
              'code': 200,
              'data': {
                'bitrate': 2000,
                'duration': 15,
                'format': 'flac',
                'url': 'http://kw-er.kuwo.cn/short_trial.flac',
              },
            });
          }
          if (br == '320kmp3') {
            // 2. 命中 isPoisonedAudioUrl 黑名单 -> 必须剔除
            return _jsonBody({
              'code': 200,
              'data': {
                'bitrate': 320,
                'duration': 264,
                'format': 'mp3',
                'url': 'http://nxinxz.com/fake_320.mp3',
              },
            });
          }
          if (br == '128kmp3') {
            // 3. 返回正常完整流
            return _jsonBody({
              'code': 200,
              'data': {
                'bitrate': 128,
                'duration': 264,
                'format': 'mp3',
                'url': 'http://kw-bj.kuwo.cn/real_128_full.mp3',
              },
            });
          }
        }
        return _jsonBody({'code': 404}, statusCode: 404);
      });
      OnlineMusicService.customDio = dio;

      final stream = await OnlineMusicService.fetchKuwoMobiStreamForTest(
        '1090336',
        AudioQuality.flac,
      );

      expect(requestedBrs, equals(['2000kflac', '320kmp3', '128kmp3']));
      expect(requestedUris.first.queryParameters['source'], equals('kwplayer_ar_5.1.0.0_B_jiakong_vh.apk'));
      expect(requestedUris.first.queryParameters['type'], equals('convert_url_with_sign'));
      expect(requestedUris.first.queryParameters['f'], equals('web'));
      expect(requestedUris.first.queryParameters['user'], equals('0'));
      expect(requestedUris.first.queryParameters['rid'], equals('1090336'));

      expect(stream, isNotNull);
      expect(stream!.url, equals('http://kw-bj.kuwo.cn/real_128_full.mp3'));
      expect(stream.actualSource, equals('kuwo-sq'));
      expect(stream.actualQuality, equals(AudioQuality.k128k));
    });

    test('LxOfficialSourceDriver 替换 antiserver.kuwo.cn 为 mobi.s 签名取流并过滤短音频', () async {
      final hitPaths = <String>[];
      final mockClient = MockClient((request) async {
        hitPaths.add('${request.url.host}${request.url.path}');
        expect(request.url.host.contains('antiserver.kuwo.cn'), isFalse);

        if (request.url.host == 'mobi.kuwo.cn' && request.url.path == '/mobi.s') {
          final br = request.url.queryParameters['br'];
          if (br == '2000kflac') {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {
                  'bitrate': 2000,
                  'duration': 10,
                  'format': 'flac',
                  'url': 'http://kw-er.kuwo.cn/short_10s.flac',
                },
              }),
              200,
            );
          }
          if (br == '320kmp3') {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': {
                  'bitrate': 320,
                  'duration': 264,
                  'format': 'mp3',
                  'url': 'http://kw-er.kuwo.cn/full_320k.mp3',
                },
              }),
              200,
            );
          }
        }
        return http.Response('Not found', 404);
      });

      final driver = LxOfficialSourceDriver(client: mockClient);
      const kwSong = LxSongInfo(
        id: 'kw_1090336',
        songMid: '1090336',
        title: '天龙八部之宿敌',
        artist: '许嵩',
        album: '宿敌',
        source: 'kw',
        duration: Duration(seconds: 264),
      );

      final resolvedUrl = await driver.getMusicUrl(kwSong, AudioQuality.flac);
      expect(resolvedUrl, equals('http://kw-er.kuwo.cn/full_320k.mp3'));
      expect(hitPaths.any((p) => p.contains('antiserver.kuwo.cn')), isFalse);
      expect(hitPaths.where((p) => p == 'mobi.kuwo.cn/mobi.s').length, equals(2));
    });
  });

  group('2. resolveAudioStream 四路并发换源、酷狗精准过滤与 dedupeByTitleArtist', () {
    test('《天龙八部之宿敌》酷狗前 5 候选精确过滤 privilege==10、降调片段、伴奏与串歌歌手后命中真流，且不被试听截胡', () async {
      final requestedHashes = <String>[];

      // 网易云只返回 30s 试听流
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/song/enhance/player/url')) {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': [
                  {
                    'id': 167691,
                    'url': 'https://m701.music.126.net/trial_30s.mp3',
                    'br': 128000,
                    'code': 200,
                    'fee': 1,
                    'freeTrialInfo': {'start': 0, 'end': 30},
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('{"code":200}', 200);
        }),
      );

      final dio = Dio();
      dio.httpClientAdapter = _MockDioAdapter((options) async {
        final host = options.uri.host;
        // 酷我返回无结果，交由酷狗通道精准竞速
        if (host == 'search.kuwo.cn') {
          return _jsonBody({'abslist': []});
        }
        if (host == 'mobilecdn.kugou.com') {
          return _jsonBody({
            'data': {
              'info': [
                // 1. privilege==10 空链
                {
                  'songname': '天龙八部之宿敌',
                  'singername': '许嵩',
                  'duration': 264,
                  'privilege': 10,
                  'hash': 'hash_priv10',
                },
                // 2. 降调短片段
                {
                  'songname': '天龙八部之宿敌 (35秒降调版片段)',
                  'singername': '许嵩',
                  'duration': 35,
                  'privilege': 0,
                  'hash': 'hash_pitch_35s',
                },
                // 3. 伴奏
                {
                  'songname': '天龙八部之宿敌 (伴奏)',
                  'singername': '许嵩',
                  'duration': 264,
                  'privilege': 0,
                  'hash': 'hash_inst',
                },
                // 4. 歌手不匹配串歌
                {
                  'songname': '天龙八部之宿敌',
                  'singername': '翻唱歌手乙',
                  'duration': 264,
                  'privilege': 0,
                  'hash': 'hash_wrong_artist',
                },
                // 5. 第5候选：歌手与时长均一致的真正可用曲目
                {
                  'songname': '天龙八部之宿敌',
                  'singername': '许嵩',
                  'duration': 264,
                  'privilege': 0,
                  'hash': 'hash_real_xusong',
                },
              ],
            },
          });
        }
        if (host == 'm.kugou.com') {
          final hash = options.uri.queryParameters['hash'] ?? '';
          requestedHashes.add(hash);
          if (hash == 'hash_real_xusong') {
            return _jsonBody({
              'status': 1,
              'privilege': 0,
              'bitRate': 320,
              'extName': 'mp3',
              'timeLength': 264,
              'url': 'https://sharefs.kugou.com/real_xusong_320.mp3',
            });
          }
        }
        return _jsonBody({'code': 404}, statusCode: 404);
      });
      OnlineMusicService.customDio = dio;

      const track = Track(
        id: 'netease_167691',
        title: '天龙八部之宿敌',
        artist: '许嵩',
        album: '苏格拉没有底',
        coverUrl: 'https://p1.music.126.net/hd_167691.jpg',
        duration: Duration(milliseconds: 263340),
        source: 'netease-unlicensed',
      );

      final resolved = await OnlineMusicService.resolveAudioStream(
        track,
        forceRefresh: true,
      );

      expect(requestedHashes, equals(['hash_real_xusong']));
      expect(resolved, isNotNull);
      expect(resolved!.isPreview, isFalse);
      expect(resolved.actualSource, equals('kugou-online'));
      expect(resolved.actualQuality, equals(AudioQuality.k320k));
      expect(resolved.url, equals('https://sharefs.kugou.com/real_xusong_320.mp3'));
    });

    test('dedupeByTitleArtist：酷我高可用条目替换 netease-unlicensed 灰歌时保留原网易云高清 coverUrl 与精确 duration', () {
      const grayNetease = Track(
        id: 'netease_167691',
        title: '天龙八部之宿敌',
        artist: '许嵩',
        album: '苏格拉没有底',
        coverUrl: 'https://p1.music.126.net/real_hd_167691.jpg',
        duration: Duration(milliseconds: 263340),
        source: 'netease-unlicensed',
      );
      final kuwoHighAvail = Track(
        id: 'kw_1090336',
        title: '天龙八部之宿敌-《天龙八部3》网游主题曲',
        artist: '许嵩',
        album: '单曲',
        coverUrl: NeteaseMusicService.fallbackCovers.first,
        duration: const Duration(seconds: 264),
        source: 'kuwo-sq',
      );

      final deduped = OnlineMusicService.dedupeByTitleArtist([
        grayNetease,
        kuwoHighAvail,
      ]);

      expect(deduped, hasLength(1));
      expect(deduped.single.id, equals('kw_1090336'));
      expect(deduped.single.source, equals('kuwo-sq'));
      expect(
        deduped.single.coverUrl,
        equals('https://p1.music.126.net/real_hd_167691.jpg'),
      );
      expect(
        deduped.single.duration,
        equals(const Duration(milliseconds: 263340)),
      );
    });
  });

  group('3. 切歌丢歌词双重竞态根治、isLoadingLyrics、reloadCurrentTrackLyrics 与多源歌词 LRU', () {
    test('切歌时歌词先于慢速音频流到达，_playResolvedStream 与 switchSource 强制保留歌词并同步行', () async {
      final dio = Dio();
      dio.httpClientAdapter = _MockDioAdapter((options) async {
        if (options.uri.host == 'm.kuwo.cn') {
          return _jsonBody({
            'data': {
              'lrclist': [
                {'time': '0.0', 'lineLyric': '第一句：风起江湖'},
                {'time': '12.5', 'lineLyric': '第二句：宿敌难逢'},
                {'time': '25.0', 'lineLyric': '第三句：天涯再会'},
              ],
            },
          });
        }
        if (options.uri.host == 'mobi.kuwo.cn') {
          // 刻意延迟音频流返回，确保歌词先于 _playResolvedStream 写回 _playlist
          await Future<void>.delayed(const Duration(milliseconds: 80));
          return _jsonBody({
            'code': 200,
            'data': {
              'bitrate': 320,
              'duration': 264,
              'format': 'mp3',
              'url': 'http://kw-er.kuwo.cn/race_slow_audio.mp3',
            },
          });
        }
        return _jsonBody({'code': 200, 'data': {}});
      });
      OnlineMusicService.customDio = dio;
      OnlineMusicService.enableKugouSearch = false;

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      // 使用 test-fail 使测试环境跳过 memory:// 快捷键，真实走 resolveAudioStream 竞速路径
      const raceTrack = Track(
        id: 'kw_1090336',
        title: '天龙八部之宿敌',
        artist: '许嵩',
        album: '宿敌',
        coverUrl: '',
        duration: Duration(seconds: 264),
        source: 'test-fail',
        lyrics: [],
      );

      player.playTrack(raceTrack);

      // 等待异步歌词与音频流先后落地
      for (int i = 0; i < 40; i++) {
        if ((player.currentTrack?.lyrics.length ?? 0) >= 3 &&
            backend.lastPlayedUri == 'http://kw-er.kuwo.cn/race_slow_audio.mp3') {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }

      expect(backend.lastPlayedUri, equals('http://kw-er.kuwo.cn/race_slow_audio.mp3'));
      expect(player.currentTrack?.lyrics, hasLength(3));
      expect(
        player.currentLyricLineListenable.value,
        equals('第一句：风起江湖'),
      );

      // 注入测试沙箱用于 switchSource，验证切源保留已有完整歌词且不被旧 snapshot 清空
      LxJsBridge.setMockInstance(
        _SilentMockJsBridge((sourceId, action, info) async {
          if (action == 'musicUrl') {
            return const LxSandboxActionResult(
              ok: true,
              data: 'https://cdn.example.com/switched_source.flac',
            );
          }
          return const LxSandboxActionResult(ok: false, error: 'no');
        }),
      );
      const customScript = '''/*!
 * @id race_test_lx
 * @name 竞态切源测试脚本
 * @version 1.0.0
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/switched_source.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { kw: { type: 'music', actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      final drv = LxCustomScriptDriver.fromScript(
        customScript,
        customId: 'race_test_lx',
      );
      await drv.initialize();
      LxSourceEngine.instance.registerDriver(drv);
      addTearDown(() => LxSourceEngine.instance.unregisterDriver('race_test_lx'));

      final switched = await player.switchSource(raceTrack, 'lx-race_test_lx');
      expect(switched, isTrue);
      expect(player.currentTrack?.lyrics, hasLength(3));
      expect(
        player.currentLyricLineListenable.value,
        equals('第一句：风起江湖'),
      );
    });

    test('isLoadingLyrics 状态机变更、reloadCurrentTrackLyrics 强制重刷以及冷启动 play() 补调歌词加载', () async {
      var lyricFetchCount = 0;
      var blockLyric = true;
      final gate = Completer<void>();

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/lyric')) {
            lyricFetchCount++;
            if (blockLyric && !gate.isCompleted) {
              await gate.future;
            }
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'lrc': {
                    'lyric': '[00:00.00]第$lyricFetchCount次加载第一句\n[00:10.00]第$lyricFetchCount次加载第二句',
                  },
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (request.url.path.contains('/song/enhance/player/url')) {
            return http.Response(
              jsonEncode({
                'code': 200,
                'data': [
                  {
                    'id': 555666,
                    'url': 'https://m801.music.126.net/cold_start.mp3',
                    'br': 320000,
                    'code': 200,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('{"code":200}', 200);
        }),
      );
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;

      // 预先保存一份队列，模拟冷启动恢复（无歌词）
      const coldTrack = Track(
        id: 'netease_555666',
        title: '冷启动补词曲',
        artist: '测试歌手',
        album: '冷启动专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'netease-online',
      );
      await StorageService.instance.savePlaybackQueue([coldTrack], currentIndex: 0);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final loadingStates = <bool>[];
      player.addListener(() {
        if (loadingStates.isEmpty || loadingStates.last != player.isLoadingLyrics) {
          loadingStates.add(player.isLoadingLyrics);
        }
      });

      expect(player.currentTrack?.id, equals('netease_555666'));
      expect(player.currentTrack?.lyrics, isEmpty);

      // 1. 冷启动首次点播 play() 必须补调 _loadLyricIfNeed
      player.play();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(player.isLoadingLyrics, isTrue);

      gate.complete();
      for (int i = 0; i < 30 && player.isLoadingLyrics; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(player.isLoadingLyrics, isFalse);
      expect(loadingStates, containsAllInOrder([true, false]));
      expect(player.currentTrack?.lyrics, hasLength(2));
      expect(player.currentTrack?.lyrics.first.text, equals('第1次加载第一句'));

      // 2. reloadCurrentTrackLyrics() 强制绕过缓存重新抓取并覆盖更新
      blockLyric = false;
      await player.reloadCurrentTrackLyrics();
      expect(lyricFetchCount, equals(2));
      expect(player.currentTrack?.lyrics.first.text, equals('第2次加载第一句'));
    });

    test('OnlineMusicService.fetchTrackLyric：歌名括号清洗 + 三源并发（酷狗 Base64）+ 120条 LRU 缓存淘汰', () async {
      var kugouCalls = 0;
      String? capturedKugouKeyword;

      final dio = Dio();
      dio.httpClientAdapter = _MockDioAdapter((options) async {
        final host = options.uri.host;
        if (host == 'lyrics.kugou.com' && options.uri.path == '/search') {
          kugouCalls++;
          final kw = options.uri.queryParameters['keyword'] ?? '';
          capturedKugouKeyword ??= kw;
          return _jsonBody({
            'candidates': [
              {
                'song': '晴天',
                'singer': '周杰伦',
                'duration': 269000,
                'id': 'kg_lrc_1',
                'accesskey': 'key_1',
              },
            ],
          });
        }
        if (host == 'lyrics.kugou.com' && options.uri.path == '/download') {
          final rawLrc = '[00:01.00]故事的小黄花 ($kugouCalls)\n[00:08.00]从出生那年就飘着';
          return _jsonBody({
            'content': base64Encode(utf8.encode(rawLrc)),
          });
        }
        if (host == 'search.kuwo.cn') {
          return _jsonBody({'abslist': []});
        }
        return _jsonBody({'code': 200});
      });
      OnlineMusicService.customDio = dio;
      OnlineMusicService.enableKuwoSearch = false;

      // 1. 验证括号与 OST 后缀清洗提高命中，以及酷狗 Base64 LRC 解码
      final firstRes = await OnlineMusicService.fetchTrackLyric(
        'custom_qt_1',
        title: '晴天 (Live现场版) - 《青春剧》主题曲',
        artist: '周杰伦',
      );
      expect(capturedKugouKeyword, equals('晴天 周杰伦'));
      expect(firstRes, hasLength(2));
      expect(firstRes.first.text, equals('故事的小黄花 (1)'));
      final firstCount = kugouCalls;

      // 2. 同曲再次请求命中 LRU 缓存，0 次网络请求
      final cachedRes = await OnlineMusicService.fetchTrackLyric(
        'other_id_qt_2',
        title: '晴天',
        artist: '周杰伦',
      );
      expect(kugouCalls, equals(firstCount));
      expect(cachedRes.first.text, equals('故事的小黄花 (1)'));

      // 3. 插入另外 120 首不同歌将 LRU 容量顶满并淘汰最早的 '晴天|周杰伦'
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path.contains('/lyric')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'lrc': {'lyric': '[00:01.00]批量填充歌词行一\n[00:05.00]批量填充歌词行二'},
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{"code":200}', 200);
        }),
      );

      for (int i = 0; i < 120; i++) {
        await OnlineMusicService.fetchTrackLyric(
          'netease_${800000 + i}',
          title: '批量歌_$i',
          artist: '歌手_$i',
        );
      }
      expect(OnlineMusicService.lyricCacheSize, equals(120));

      // 最早的《晴天》已被 LRU 淘汰，重新请求应重新触发网络拉取
      final afterEvict = await OnlineMusicService.fetchTrackLyric(
        'custom_qt_1',
        title: '晴天',
        artist: '周杰伦',
      );
      expect(kugouCalls, greaterThan(firstCount));
      expect(afterEvict, hasLength(2));
    });
  });

  group('4. 试听防虚标、切歌瞬间时长同步与全端服务/Web守卫', () {
    test('试听曲目 actualQualityLabel 强制返回 AAC · 试听，切歌瞬间同步 _duration 为新曲 metadata 时长', () async {
      final backend = _DelayableInMemoryBackend()
        ..overrideNextDuration = const Duration(minutes: 4, seconds: 44);
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      const previewTrack = Track(
        id: 'itunes_preview_1',
        title: '试听片段',
        artist: 'Apple Artist',
        album: 'Preview Album',
        coverUrl: '',
        duration: Duration(seconds: 30),
        source: 'itunes-preview',
        audioUrl: 'https://audio-ssl.itunes.apple.com/preview_320k.mp3',
        isPreview: true,
        lyrics: [LyricLine(time: Duration.zero, text: '试听歌词')],
      );

      const fullTrack = Track(
        id: 'netease_full_2',
        title: '完整歌曲',
        artist: '正式歌手',
        album: 'Formal Album',
        coverUrl: '',
        duration: Duration(minutes: 4, seconds: 44),
        source: 'netease-online',
        audioUrl: 'https://m801.music.126.net/full_320k.mp3',
        isPreview: false,
        lyrics: [LyricLine(time: Duration.zero, text: '正式歌词')],
      );

      player.playPlaylist([previewTrack, fullTrack], startIndex: 0);
      expect(player.actualQualityLabel, equals('AAC · 试听'));
      expect(player.duration, equals(const Duration(seconds: 30)));

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.actualQualityLabel, equals('AAC · 试听'));

      // 切到第 2 首，在后端尚未返回时长事件前，切歌瞬间即校准为 4m44s
      player.next();
      expect(player.duration, equals(const Duration(minutes: 4, seconds: 44)));
    });

    test('StorageService 新增锁屏歌词开关（默认 true）与本地扫描过滤配置读写', () async {
      final storage = StorageService.instance;

      expect(storage.getLockscreenLyricEnabled(), isTrue);
      await storage.saveLockscreenLyricEnabled(false);
      expect(storage.getLockscreenLyricEnabled(), isFalse);
      await storage.saveLockscreenLyricEnabled(true);
      expect(storage.getLockscreenLyricEnabled(), isTrue);

      final defaultFilter = storage.getLocalScanFilterConfig();
      expect(defaultFilter['enabled'], isTrue);
      await storage.saveLocalScanFilterConfig({
        'enabled': true,
        'minDurationSeconds': 20,
        'minSizeKb': 256,
        'excludeKeywords': ['ringtone', 'voice'],
      });
      final loaded = storage.getLocalScanFilterConfig();
      expect(loaded['minDurationSeconds'], equals(20));
      expect(loaded['minSizeKb'], equals(256));
      expect(loaded['excludeKeywords'], equals(['ringtone', 'voice']));
    });

    test('DesktopFloatingLyricService Android 权限拦截、onOverlayAction 六指令及 SMTC 锁屏联动', () async {
      final floatingCalls = <MethodCall>[];
      final smtcCalls = <MethodCall>[];
      var allowOverlay = false;

      const floatingChannel = MethodChannel(DesktopFloatingLyricService.channelName);
      const smtcChannel = MethodChannel(WindowsSmtcService.channelName);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(floatingChannel, (call) async {
        floatingCalls.add(call);
        if (call.method == 'canDrawOverlays') return allowOverlay;
        return true;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(smtcChannel, (call) async {
        smtcCalls.add(call);
        return true;
      });

      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(floatingChannel, null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(smtcChannel, null);
      });

      final floatingService = DesktopFloatingLyricService.instance;
      floatingService.setMockMethodChannel(floatingChannel);
      WindowsSmtcService.instance.setMockMethodChannel(smtcChannel);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(floatingService.isAndroid, isTrue);
      expect(floatingService.isIOS, isFalse);
      expect(floatingService.supportsSystemOverlay, isTrue);

      await floatingService.init();
      expect(floatingService.lockscreenLyricEnabled, isTrue);

      // 1. Android 未授权悬浮窗权限时 setEnabled(true) 触发 requestOverlayPermission 并阻止启用
      await floatingService.setEnabled(true);
      expect(floatingCalls.any((c) => c.method == 'canDrawOverlays'), isTrue);
      expect(floatingCalls.any((c) => c.method == 'requestOverlayPermission'), isTrue);
      expect(floatingService.isEnabled, isFalse);

      // 2. 授权后顺利启用
      allowOverlay = true;
      await floatingService.setEnabled(true);
      expect(floatingService.isEnabled, isTrue);

      // 3. 绑定 AudioPlayerService 验证切歌词同步推送 + 锁屏歌词开关 + 6 项 onOverlayAction
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      const track1 = Track(
        id: 't_smtc_1',
        title: '曲目一',
        artist: '歌手甲',
        album: '专辑一',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'netease-online',
        audioUrl: 'https://music.126.net/mock/1.mp3',
        lyrics: [
          LyricLine(time: Duration.zero, text: '第一首第一行'),
          LyricLine(time: Duration(seconds: 15), text: '第一首第二行'),
        ],
      );
      const track2 = Track(
        id: 't_smtc_2',
        title: '曲目二',
        artist: '歌手乙',
        album: '专辑二',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'netease-online',
        audioUrl: 'https://music.126.net/mock/2.mp3',
        lyrics: [
          LyricLine(time: Duration.zero, text: '第二首第一行'),
        ],
      );

      player.playPlaylist([track1, track2], startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      player.seek(const Duration(seconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(WindowsSmtcService.instance.lastLyricLine, equals('第一首第二行'));
      expect(
        smtcCalls.any((c) =>
            c.method == 'updateLyricLine' &&
            (c.arguments as Map)['lyric'] == '第一首第二行'),
        isTrue,
      );
      expect(
        floatingCalls.any((c) =>
            c.method == 'updateLyric' &&
            (c.arguments as Map)['currentLine'] == '第一首第二行'),
        isTrue,
      );

      // 关闭锁屏歌词开关：通知 SMTC 清空恢复原曲名，持久化 false
      await floatingService.setLockscreenLyricEnabled(false);
      expect(floatingService.lockscreenLyricEnabled, isFalse);
      expect(StorageService.instance.getLockscreenLyricEnabled(), isFalse);
      expect(WindowsSmtcService.instance.lastLyricLine, equals(''));

      // 模拟原生层回传 6 个 onOverlayAction
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Future<void> sendOverlayAction(String action) async {
        final data = floatingChannel.codec.encodeMethodCall(
          MethodCall('onOverlayAction', {'action': action}),
        );
        await messenger.handlePlatformMessage(
          DesktopFloatingLyricService.channelName,
          data,
          (_) {},
        );
      }

      // 切歌 next -> 切回 prev -> togglePlay -> cycleFont -> lock -> close
      await sendOverlayAction('next');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.currentTrack?.id, equals('t_smtc_2'));

      player.seek(Duration.zero);
      await sendOverlayAction('prev');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.currentTrack?.id, equals('t_smtc_1'));

      final wasPlaying = player.isPlaying;
      await sendOverlayAction('togglePlay');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.isPlaying, equals(!wasPlaying));

      final prevFont = floatingService.fontSizeLevel;
      await sendOverlayAction('cycleFont');
      expect(floatingService.fontSizeLevel, isNot(equals(prevFont)));

      await sendOverlayAction('lock');
      expect(floatingService.isLocked, isTrue);

      await sendOverlayAction('close');
      expect(floatingService.isEnabled, isFalse);
    });

    test('Web 端 Platform.environment !kIsWeb 静态守卫巡检与相关服务测试环境运行正常', () async {
      // 1. 静态检查目标 4 个文件的所有 Platform.environment 均带有 !kIsWeb 守卫
      final targetFiles = [
        'lib/core/sources/daily_recommend_service.dart',
        'lib/core/sources/scenario_playlist_service.dart',
        'lib/core/sources/lx_script_sandbox.dart',
        'lib/core/storage/sharded_file_store_io.dart',
      ];
      for (final relPath in targetFiles) {
        final file = File(relPath);
        expect(file.existsSync(), isTrue, reason: '应存在文件 $relPath');
        final content = file.readAsStringSync();
        final matches = RegExp(r'Platform\.environment').allMatches(content).toList();
        expect(matches, isNotEmpty);
        for (final m in matches) {
          final start = (m.start - 40).clamp(0, content.length);
          final snippet = content.substring(start, m.end);
          expect(
            snippet.contains('!kIsWeb'),
            isTrue,
            reason: '$relPath 中 Platform.environment 缺少 !kIsWeb 守卫: $snippet',
          );
        }
      }

      // 2. 运行期行为验证（测试环境下仍安全走离线夹具不崩溃）
      final ioDriver = ShardedIoDriver();
      expect(await ioDriver.initDirectory(), isFalse);

      final scenarios = await ScenarioPlaylistService.instance
          .searchScenarioPlaylists('深度专注', recordHistory: false);
      expect(scenarios, isNotEmpty);

      final dailyTracks = DailyRecommendService.instance.getDailyRecommendTracks();
      expect(dailyTracks, isNotEmpty);
    });
  });
}
