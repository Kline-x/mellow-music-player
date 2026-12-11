import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/services/remote_api_service.dart';
import 'package:mellow_music/core/sources/daily_recommend_service.dart';
import 'package:mellow_music/core/sources/lx_js_bridge.dart';
import 'package:mellow_music/core/sources/lx_script_sandbox.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockDioAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;

  _MockDioAdapter(this.handler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _dioJson(Map<String, dynamic> data, {int statusCode = 200}) {
  return ResponseBody.fromBytes(
    Uint8List.fromList(utf8.encode(jsonEncode(data))),
    statusCode,
    headers: {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );
}

ResponseBody _dioTextBytes(String text, {int statusCode = 200}) {
  return ResponseBody.fromBytes(
    Uint8List.fromList(utf8.encode(text)),
    statusCode,
    headers: {
      Headers.contentTypeHeader: ['text/plain; charset=utf-8'],
    },
  );
}

http.Response _httpJson(Map<String, dynamic> data, {int statusCode = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(data)),
    statusCode,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );
}

class _CapturingMockLxBridge extends LxJsBridge {
  final List<({String sourceId, String source, String action, Map<String, dynamic> info})>
      capturedActions = [];
  final Future<LxSandboxActionResult> Function(
    String sourceId,
    String source,
    String action,
    Map<String, dynamic> info,
  ) onInvoke;

  _CapturingMockLxBridge(this.onInvoke);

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
        'tx': LxSandboxSourceDeclaration(
          platformId: 'tx',
          name: 'QQ测试沙箱源',
          type: 'music',
          actions: ['musicUrl'],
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
  }) async {
    capturedActions.add((
      sourceId: sourceId,
      source: source,
      action: action,
      info: Map<String, dynamic>.from(info),
    ));
    return onInvoke(sourceId, source, action, info);
  }

  @override
  Future<void> disposeScript(String sourceId) async {}

  @override
  Future<void> disposeAll() async {}
}

Future<({int statusCode, Map<String, dynamic> json})> _postLocalJson({
  required int port,
  required String path,
  required Map<String, dynamic> body,
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl('POST', Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.set('content-type', 'application/json; charset=utf-8');
    req.add(utf8.encode(jsonEncode(body)));
    final resp = await req.close();
    final bytes = await resp.fold<List<int>>(<int>[], (p, c) => p..addAll(c));
    return (
      statusCode: resp.statusCode,
      json: Map<String, dynamic>.from(jsonDecode(utf8.decode(bytes)) as Map),
    );
  } finally {
    client.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NeteaseMusicService prevNetease;
  late ItunesMusicService prevItunes;
  late bool prevKuwo;
  late bool prevKugou;
  late bool prevQq;
  late bool prevMigu;
  late bool? prevQqOverride;
  late bool? prevMiguOverride;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;
    prevKugou = OnlineMusicService.enableKugouSearch;
    prevQq = OnlineMusicService.enableQqSearch;
    prevMigu = OnlineMusicService.enableMiguSearch;
    prevQqOverride = OnlineMusicService.enableQqSearchOverride;
    prevMiguOverride = OnlineMusicService.enableMiguSearchOverride;

    OnlineMusicService.clearUrlCache();
    OnlineMusicService.customDio = null;
    OnlineMusicService.enableKuwoSearch = true;
    OnlineMusicService.enableKugouSearch = true;
    OnlineMusicService.enableQqSearch = true;
    OnlineMusicService.enableMiguSearch = true;
    OnlineMusicService.enableQqSearchOverride = null;
    OnlineMusicService.enableMiguSearchOverride = null;
    DailyRecommendService.instance.resetForTesting();
    LxJsBridge.setMockInstance(null);
  });

  tearDown(() async {
    OnlineMusicService.customDio = null;
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.enableKugouSearch = prevKugou;
    OnlineMusicService.enableQqSearch = prevQq;
    OnlineMusicService.enableMiguSearch = prevMigu;
    OnlineMusicService.enableQqSearchOverride = prevQqOverride;
    OnlineMusicService.enableMiguSearchOverride = prevMiguOverride;
    OnlineMusicService.clearUrlCache();
    DailyRecommendService.instance.resetForTesting();
    LxJsBridge.setMockInstance(null);
    debugDefaultTargetPlatformOverride = null;
  });

  group('1. 五路并发搜索、标签清洗、封面拼接与熔断隔离', () {
    test('五路并发合并去重、清洗 HTML 标签、拼接 QQ/咪咕封面并升级白名单 HTTPS', () async {
      final hitPlatforms = <String>{};

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/search/get/web') {
            hitPlatforms.add('netease');
            return _httpJson({
              'result': {
                'songs': [
                  {
                    'id': 1001,
                    'name': '晴天',
                    'duration': 269000,
                    'fee': 8,
                    'status': 0,
                    'artists': [
                      {'name': '周杰伦'},
                    ],
                    'album': {'name': '叶惠美', 'picId': 1},
                  },
                ],
              },
            });
          }
          if (request.url.path == '/api/song/detail') {
            return _httpJson({
              'songs': [
                {
                  'id': 1001,
                  'album': {'picUrl': 'https://p1.music.126.net/ne_qingtian.jpg'},
                },
              ],
            });
          }
          return _httpJson({'code': 200});
        }),
      );

      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((request) async {
          hitPlatforms.add('itunes');
          return _httpJson({
            'results': [
              {
                'trackId': 9001,
                'trackName': '晴天',
                'artistName': '周杰伦',
                'collectionName': '叶惠美',
                'trackTimeMillis': 30000,
                'previewUrl': 'https://audio-ssl.itunes.apple.com/preview_qt.m4a',
                'artworkUrl100': 'https://is1.mzstatic.com/100x100bb.jpg',
              },
              {
                'trackId': 9002,
                'trackName': '苹果独占小曲',
                'artistName': 'AppleArtist',
                'collectionName': 'Single',
                'trackTimeMillis': 30000,
                'previewUrl': 'https://audio-ssl.itunes.apple.com/preview_only.m4a',
                'artworkUrl100': 'https://is1.mzstatic.com/100x100bb.jpg',
              },
            ],
          });
        }),
      );

      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            hitPlatforms.add('qq');
            expect(options.headers['Referer'], 'https://y.qq.com/');
            return _dioJson({
              'req': {
                'data': {
                  'body': {
                    'item_song': [
                      {
                        'mid': '0039MnYb0qxYhV',
                        'file': {'media_mid': '003MediaMidTest'},
                        'name': '<em>晴天</em>',
                        'singer': [
                          {'name': '<em>周杰伦</em>'},
                        ],
                        'album': {
                          'name': '<b>叶惠美</b>',
                          'mid': '000MkMNI19ClKG',
                        },
                        'interval': 269,
                      },
                      {
                        'mid': '001QqOnlyMid',
                        'file': {'media_mid': '001QqOnlyMedia'},
                        'name': '<em>稻香</em>',
                        'singer': [
                          {'name': '周杰伦'},
                        ],
                        'album': {
                          'name': '魔杰座',
                          'mid': '002Neh8l0Tx7yE',
                        },
                        'interval': 223,
                      },
                    ],
                  },
                },
              },
            });
          }
          if (options.uri.host == 'search.kuwo.cn') {
            hitPlatforms.add('kuwo');
            return _dioJson({
              'abslist': [
                {
                  'MUSICRID': 'MUSIC_324244',
                  'SONGNAME': '<em>七里香</em>',
                  'ARTIST': '周杰伦&amp;合声',
                  'ALBUM': '七里香',
                  'DURATION': '299',
                  'web_albumpic_short': '120/11/22/33.jpg',
                },
              ],
            });
          }
          if (options.uri.host == 'pd.musicapp.migu.cn') {
            hitPlatforms.add('migu');
            expect(options.headers['channel'], '0146951');
            return _dioJson({
              'songResultData': {
                'result': [
                  {
                    'copyrightId': '60054700001',
                    'name': '<em>晴天</em>',
                    'singers': [
                      {'name': '<em>周杰伦</em>'},
                    ],
                    'albums': [
                      {'name': '叶惠美'},
                    ],
                    'imgItems': [
                      {'imgSizeType': '02', 'img': 'http://y.gtimg.cn/migu_02.jpg'},
                      {'imgSizeType': '03', 'img': 'http://y.gtimg.cn/migu_03.jpg'},
                    ],
                    'duration': 269,
                  },
                  {
                    'copyrightId': '60054700002',
                    'name': '<em>花海</em>',
                    'singers': [
                      {'name': '周杰伦'},
                    ],
                    'albums': [
                      {'name': '<em>魔杰座</em>'},
                    ],
                    'imgItems': [
                      {'imgSizeType': '02', 'img': 'http://y.gtimg.cn/huahai_02.jpg'},
                      {'imgSizeType': '03', 'img': 'http://y.gtimg.cn/huahai_03.jpg'},
                    ],
                    'duration': 264,
                  },
                ],
              },
            });
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final tracks = await OnlineMusicService.searchOnlineTracks('周杰伦');

      expect(hitPlatforms, equals({'netease', 'qq', 'kuwo', 'migu', 'itunes'}));

      // 同名同歌手「晴天 - 周杰伦」在网易云/QQ/咪咕/iTunes 中去重仅保留 1 条高可用整曲
      final qingtianMatches =
          tracks.where((t) => t.title == '晴天' && t.artist == '周杰伦').toList();
      expect(qingtianMatches, hasLength(1));
      expect(qingtianMatches.single.source, 'netease-online');

      // QQ 独占命中：HTML 清洗 + tx_ ID + T002R300x300M000 封面拼接
      final daoxiang = tracks.firstWhere((t) => t.id == 'tx_001QqOnlyMid');
      expect(daoxiang.title, '稻香');
      expect(daoxiang.artist, '周杰伦');
      expect(daoxiang.source, 'qq-online');
      expect(
        daoxiang.coverUrl,
        'https://y.gtimg.cn/music/photo_new/T002R300x300M000002Neh8l0Tx7yE.jpg',
      );

      // 酷我独占命中：kw_ ID + kuwo-sq
      final qilixiang = tracks.firstWhere((t) => t.id == 'kw_324244');
      expect(qilixiang.title, '七里香');
      expect(qilixiang.source, 'kuwo-sq');

      // 咪咕独占命中：HTML 清洗 + mg_ ID + imgItems '03' 优先且白名单 HTTP 升级为 HTTPS + duration 秒级解析
      final huahai = tracks.firstWhere((t) => t.id == 'mg_60054700002');
      expect(huahai.title, '花海');
      expect(huahai.album, '魔杰座');
      expect(huahai.source, 'migu-online');
      expect(huahai.coverUrl, 'https://y.gtimg.cn/huahai_03.jpg');
      expect(huahai.duration, const Duration(seconds: 264));

      // iTunes 独占试听保留
      expect(tracks.any((t) => t.id == 'itunes_9002'), isTrue);
    });

    test('enableKuwoSearch=false 隔离 QQ/咪咕外网请求，且 override 可独立开关', () async {
      final hitHosts = <String>[];
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'result': {'songs': []}})),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          hitHosts.add(options.uri.host);
          return _dioJson({});
        });

      // 1. 关闭 enableKuwoSearch 且无 override -> QQ / 酷我 / 咪咕均被完全隔离
      OnlineMusicService.enableKuwoSearch = false;
      await OnlineMusicService.searchOnlineTracks('测试隔离');
      expect(hitHosts, isEmpty);

      // 2. 独立打开 QQ override，仅放行 QQ
      OnlineMusicService.enableQqSearchOverride = true;
      OnlineMusicService.enableMiguSearchOverride = false;
      await OnlineMusicService.searchOnlineTracks('测试仅QQ');
      expect(hitHosts, equals(['u.y.qq.com']));

      // 3. 独立打开咪咕 override，关闭 QQ override
      hitHosts.clear();
      OnlineMusicService.enableQqSearchOverride = false;
      OnlineMusicService.enableMiguSearchOverride = true;
      await OnlineMusicService.searchOnlineTracks('测试仅咪咕');
      expect(hitHosts, equals(['pd.musicapp.migu.cn']));
    });

    test('QQ 与咪咕单源异常容错及连续 3 次失败后熔断冷却、clearUrlCache 可重置', () async {
      var qqCalls = 0;
      var miguCalls = 0;

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/song/detail') {
            return _httpJson({'songs': []});
          }
          return _httpJson({
            'result': {
              'songs': [
                {
                  'id': 2001,
                  'name': '稳定曲',
                  'duration': 200000,
                  'fee': 0,
                  'status': 0,
                  'artists': [
                    {'name': '网易歌手'},
                  ],
                  'album': {'name': '专辑', 'picUrl': 'https://p1.music.126.net/ok.jpg'},
                },
              ],
            },
          });
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            qqCalls++;
            throw DioException.connectionTimeout(
              requestOptions: options,
              timeout: const Duration(milliseconds: 100),
            );
          }
          if (options.uri.host == 'pd.musicapp.migu.cn') {
            miguCalls++;
            throw DioException.connectionTimeout(
              requestOptions: options,
              timeout: const Duration(milliseconds: 100),
            );
          }
          return _dioJson({'abslist': []});
        });

      for (var i = 0; i < 3; i++) {
        final res = await OnlineMusicService.searchOnlineTracks('稳定曲_$i');
        expect(res.single.source, 'netease-online');
      }
      expect(qqCalls, 3);
      expect(miguCalls, 3);
      expect(OnlineMusicService.isSourceCircuitOpen('qq_search'), isTrue);
      expect(OnlineMusicService.isSourceCircuitOpen('migu_search'), isTrue);

      // 第 4 次调用应被熔断器直接跳过，不再触发 QQ/咪咕请求
      await OnlineMusicService.searchOnlineTracks('稳定曲_4');
      expect(qqCalls, 3);
      expect(miguCalls, 3);

      // clearUrlCache 应重置全部熔断状态
      OnlineMusicService.clearUrlCache();
      expect(OnlineMusicService.isSourceCircuitOpen('qq_search'), isFalse);
      expect(OnlineMusicService.isSourceCircuitOpen('migu_search'), isFalse);
    });
  });

  group('2. 网易云 VIP 与灰歌精确区分及 4 级可用度去重融合', () {
    test('NeteaseMusicService.search 精确标注 netease-unlicensed、netease-vip 与 netease-online', () async {
      final service = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/song/detail') {
            return _httpJson({'songs': []});
          }
          return _httpJson({
            'result': {
              'songs': [
                {
                  'id': 1,
                  'name': '彻底下架灰歌',
                  'fee': 1,
                  'status': 0,
                  'privilege': {'st': -200, 'pl': 0},
                  'artists': [
                    {'name': 'A'},
                  ],
                  'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/1.jpg'},
                  'duration': 200000,
                },
                {
                  'id': 2,
                  'name': '状态负数灰歌',
                  'fee': 0,
                  'status': -1,
                  'privilege': {'st': 0, 'pl': 320000},
                  'artists': [
                    {'name': 'B'},
                  ],
                  'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/2.jpg'},
                  'duration': 200000,
                },
                {
                  'id': 3,
                  'name': '黑胶VIP曲目',
                  'fee': 1,
                  'status': 0,
                  'privilege': {'st': 0, 'pl': 0},
                  'artists': [
                    {'name': 'C'},
                  ],
                  'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/3.jpg'},
                  'duration': 210000,
                },
                {
                  'id': 4,
                  'name': '付费数字专辑曲目',
                  'fee': 4,
                  'status': 0,
                  'privilege': {'st': 0, 'pl': 128000},
                  'artists': [
                    {'name': 'D'},
                  ],
                  'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/4.jpg'},
                  'duration': 220000,
                },
                {
                  'id': 5,
                  'name': '免费普通高品曲',
                  'fee': 8,
                  'status': 0,
                  'privilege': {'st': 0, 'pl': 320000},
                  'artists': [
                    {'name': 'E'},
                  ],
                  'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/5.jpg'},
                  'duration': 230000,
                },
              ],
            },
          });
        }),
      );

      final tracks = await service.search('分类验证');
      final byId = {for (final t in tracks) t.id: t};
      expect(byId['netease_1']?.source, 'netease-unlicensed');
      expect(byId['netease_2']?.source, 'netease-unlicensed');
      expect(byId['netease_3']?.source, 'netease-vip');
      expect(byId['netease_4']?.source, 'netease-vip');
      expect(byId['netease_5']?.source, 'netease-online');
    });

    test('歌单导入解析精确区分 st/status 灰歌、pl<=0 或缺 fee 场景的 VIP 与普通曲目', () async {
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/detail')) {
            return _dioJson({
              'code': 200,
              'playlist': {
                'name': '权限混合歌单',
                'coverImgUrl': 'https://p1.music.126.net/pl_default.jpg',
                'trackCount': 5,
                'tracks': [
                  {
                    'id': 11,
                    'name': '下架st灰歌',
                    'st': -1,
                    'ar': [
                      {'name': 'S1'},
                    ],
                    'al': {'name': 'A1', 'picUrl': 'https://p1.music.126.net/11.jpg'},
                    'dt': 200000,
                  },
                  {
                    'id': 12,
                    'name': '下架status灰歌',
                    'status': -2,
                    'fee': 0,
                    'ar': [
                      {'name': 'S2'},
                    ],
                    'al': {'name': 'A2', 'picUrl': 'https://p1.music.126.net/12.jpg'},
                    'dt': 200000,
                  },
                  {
                    'id': 13,
                    'name': 'privilege限制VIP',
                    'ar': [
                      {'name': 'S3'},
                    ],
                    'al': {'name': 'A3', 'picUrl': 'https://p1.music.126.net/13.jpg'},
                    'dt': 200000,
                  },
                  {
                    'id': 14,
                    'name': '无privilege按fee判VIP',
                    'fee': 1,
                    'ar': [
                      {'name': 'S4'},
                    ],
                    'al': {'name': 'A4', 'picUrl': 'https://p1.music.126.net/14.jpg'},
                    'dt': 200000,
                  },
                  {
                    'id': 15,
                    'name': '无privilege且缺fee兼容普通曲目',
                    'ar': [
                      {'name': 'S5'},
                    ],
                    'al': {'name': 'A5', 'picUrl': 'https://p1.music.126.net/15.jpg'},
                    'dt': 200000,
                  },
                ],
              },
              'privileges': [
                {'id': 11, 'pl': 0},
                {'id': 12, 'pl': 320000},
                {'id': 13, 'pl': 0},
              ],
            });
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final pl = await OnlineMusicService.importNeteasePlaylist('123456');
      expect(pl, isNotNull);
      final byId = {for (final t in pl!.tracks) t.id: t};
      expect(byId['netease_11']?.source, 'netease-unlicensed');
      expect(byId['netease_12']?.source, 'netease-unlicensed');
      expect(byId['netease_13']?.source, 'netease-vip');
      expect(byId['netease_14']?.source, 'netease-vip');
      expect(byId['netease_15']?.source, 'netease-playlist');
    });

    test('dedupeByTitleArtist 遵守 4 级可用度评分并双向融合网易云 VIP 高清封面与精确时长', () {
      const hdCover = 'https://p1.music.126.net/hd_album_cover.jpg';
      final fallback = NeteaseMusicService.fallbackCovers.first;

      final vipHd = Track(
        id: 'netease_v1',
        title: '夜曲',
        artist: '周杰伦',
        album: '十一月的萧邦',
        coverUrl: hdCover,
        duration: const Duration(seconds: 226),
        source: 'netease-vip',
      );
      final unlicensedHd = Track(
        id: 'netease_u1',
        title: '夜曲',
        artist: '周杰伦',
        album: '十一月的萧邦',
        coverUrl: hdCover,
        duration: const Duration(seconds: 226),
        source: 'netease-unlicensed',
      );
      final preview = Track(
        id: 'itunes_p1',
        title: '夜曲',
        artist: '周杰伦',
        album: '十一月的萧邦',
        coverUrl: fallback,
        duration: const Duration(seconds: 30),
        source: 'itunes-preview',
        isPreview: true,
      );
      final qqWeakMeta = Track(
        id: 'tx_q1',
        title: '夜曲',
        artist: '周杰伦',
        album: '十一月的萧邦',
        coverUrl: fallback,
        duration: Duration.zero,
        source: 'qq-online',
      );

      // 1. 评分层级：netease-vip(2) > itunes-preview(1) > netease-unlicensed(0)
      final vipOverPreview =
          OnlineMusicService.dedupeByTitleArtist([preview, unlicensedHd, vipHd]);
      expect(vipOverPreview, hasLength(1));
      expect(vipOverPreview.single.source, 'netease-vip');

      // 2. 先出现 netease-vip (高清封面 + 精确时长)，后出现 qq-online (fallback封面 + 0时长) -> 换为 qq-online 且继承封面与时长
      final qqAfterVip = OnlineMusicService.dedupeByTitleArtist([vipHd, qqWeakMeta]);
      expect(qqAfterVip, hasLength(1));
      expect(qqAfterVip.single.id, 'tx_q1');
      expect(qqAfterVip.single.source, 'qq-online');
      expect(qqAfterVip.single.coverUrl, hdCover);
      expect(qqAfterVip.single.duration, const Duration(seconds: 226));

      // 3. 先出现 qq-online (fallback封面 + 0时长)，后出现 netease-vip -> 保持 qq-online 且反向吸收高清封面与时长
      final vipAfterQq = OnlineMusicService.dedupeByTitleArtist([qqWeakMeta, vipHd]);
      expect(vipAfterQq, hasLength(1));
      expect(vipAfterQq.single.id, 'tx_q1');
      expect(vipAfterQq.single.source, 'qq-online');
      expect(vipAfterQq.single.coverUrl, hdCover);
      expect(vipAfterQq.single.duration, const Duration(seconds: 226));
    });

    test('RemoteApiService 搜歌排序对 netease-vip 赋予 -10 权重（整曲 > netease-vip > itunes-preview > netease-unlicensed）', () async {
      final prevHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevHttpOverrides);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      const candidatePool = [
        Track(
          id: 'ne_unlicensed',
          title: '晴天',
          artist: '周杰伦',
          album: '叶惠美',
          coverUrl: '',
          duration: Duration(minutes: 4),
          source: 'netease-unlicensed',
        ),
        Track(
          id: 'it_preview',
          title: '晴天',
          artist: '周杰伦',
          album: '叶惠美',
          coverUrl: '',
          duration: Duration(seconds: 30),
          source: 'itunes-preview',
          isPreview: true,
        ),
        Track(
          id: 'ne_vip',
          title: '晴天',
          artist: '周杰伦',
          album: '叶惠美',
          coverUrl: '',
          duration: Duration(minutes: 4, seconds: 29),
          source: 'netease-vip',
        ),
        Track(
          id: 'tx_full',
          title: '晴天',
          artist: '周杰伦',
          album: '叶惠美',
          coverUrl: '',
          duration: Duration(minutes: 4, seconds: 29),
          source: 'qq-online',
        ),
      ];

      final apiSvc = RemoteApiService.forTesting(
        player: player,
        adapters: RemoteApiDataAdapters(
          searchTracks: (q, {int page = 1, int limit = 20}) async => candidatePool,
          resolveAudioStream: (track, {forceRefresh = false, preferredQuality}) async =>
              ResolvedAudioStream(
            url: 'memory://${track.id}.mp3',
            actualSource: track.source,
            actualQuality: preferredQuality ?? AudioQuality.k320k,
          ),
          fetchTrackLyric: (trackId, {title, artist, expectedDuration}) async => const [],
        ),
      );
      await apiSvc.init(player: player, autoStartIfEnabled: false);
      final started = await apiSvc.start(
        overridePort: 0,
        bindAddress: InternetAddress.loopbackIPv4.address,
      );
      expect(started, isTrue);
      addTearDown(() async {
        await apiSvc.stop();
        apiSvc.dispose();
      });

      final res = await _postLocalJson(
        port: apiSvc.boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_play',
          'arguments': {'type': 'track', 'query': '晴天 周杰伦'},
        },
      );
      expect(res.statusCode, 200);
      expect(res.json['ok'], isTrue);
      expect(
        player.playlist.map((t) => t.source).toList(),
        equals([
          'qq-online',
          'netease-vip',
          'itunes-preview',
          'netease-unlicensed',
        ]),
      );
    });
  });

  group('3. 跨平台官方榜单 fetchToplistTracks 与缓存预热', () {
    test('QQ热歌榜/qq_26/QQ流行指数榜 与 酷我热歌榜/kw_16 真实解析、limit 裁剪及离线守卫', () async {
      // 1. 离线守卫：使用 _defaultDio 且关闭搜索开关时必须返回空而不发真网请求
      OnlineMusicService.customDio = null;
      OnlineMusicService.enableQqSearchOverride = false;
      OnlineMusicService.enableKuwoSearch = false;
      expect(await OnlineMusicService.fetchToplistTracks('QQ热歌榜'), isEmpty);
      expect(await OnlineMusicService.fetchToplistTracks('酷我热歌榜'), isEmpty);

      // 2. 启用并注入 Mock Dio，验证 QQ 与 酷我跨平台榜单解析
      OnlineMusicService.enableQqSearchOverride = true;
      OnlineMusicService.enableKuwoSearch = true;
      final requestedTopIds = <int>[];
      final requestedKwBangIds = <String>[];

      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            final payload = jsonDecode(options.data as String) as Map<String, dynamic>;
            final detail = payload['detail'] as Map<String, dynamic>;
            expect(detail['module'], 'musicToplist.ToplistInfoServer');
            expect(detail['method'], 'GetDetail');
            final topId = (detail['param'] as Map)['topId'] as int;
            requestedTopIds.add(topId);
            return _dioJson({
              'detail': {
                'data': {
                  'songInfoList': List.generate(
                    5,
                    (i) => {
                      'mid': 'qq_top_${topId}_$i',
                      'file': {'media_mid': 'qq_media_${topId}_$i'},
                      'name': '<em>QQ榜曲_${topId}_$i</em>',
                      'singer': [
                        {'name': 'QQ歌手_$i'},
                      ],
                      'album': {'name': 'QQ专辑', 'mid': '00AlbumMid$i'},
                      'interval': 210 + i,
                    },
                  ),
                },
              },
            });
          }
          if (options.uri.host == 'kbangserver.kuwo.cn') {
            final id = options.uri.queryParameters['id'] ?? '';
            requestedKwBangIds.add(id);
            return _dioJson({
              'musiclist': List.generate(
                4,
                (i) => {
                  'id': 'MUSIC_77$i',
                  'name': '<em>酷我榜曲_${id}_$i</em>',
                  'artist': '酷我歌手_$i&amp;合唱',
                  'album': '酷我专辑',
                  'duration': '230',
                  'web_albumpic_short': 'kw/1_$i.jpg',
                },
              ),
            });
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final qqHot = await OnlineMusicService.fetchToplistTracks('QQ热歌榜', limit: 3);
      final qqById = await OnlineMusicService.fetchToplistTracks('qq_26', limit: 2);
      final qqIndex = await OnlineMusicService.fetchToplistTracks('QQ流行指数榜', limit: 2);
      final kwHot = await OnlineMusicService.fetchToplistTracks('酷我热歌榜', limit: 2);
      final kwById = await OnlineMusicService.fetchToplistTracks('kw_16', limit: 3);

      expect(requestedTopIds, equals([26, 26, 4]));
      expect(requestedKwBangIds, equals(['16', '16']));

      expect(qqHot, hasLength(3));
      expect(qqHot.first.id, 'tx_qq_top_26_0');
      expect(qqHot.first.title, 'QQ榜曲_26_0');
      expect(qqHot.first.source, 'qq-online');
      expect(qqById, hasLength(2));
      expect(qqIndex.first.id, 'tx_qq_top_4_0');

      expect(kwHot, hasLength(2));
      expect(kwHot.first.id, 'kw_770');
      expect(kwHot.first.source, 'kuwo-sq');
      expect(kwById, hasLength(3));

      // 验证 QQ 榜单解析同时预热了 _qqMediaMidByMid（resolveAudioStream 透传真实的 strMediaMid）
      final bridge = _CapturingMockLxBridge((sourceId, source, action, info) async {
        return const LxSandboxActionResult(
          ok: true,
          data: 'https://cdn.example.com/qq_hot_track.flac',
        );
      });
      LxJsBridge.setMockInstance(bridge);
      const scriptSrc = '''/*!
 * @id qq_toplist_lx_verify
 * @name QQ榜预热验证
 * @version 1.0.0
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/qq_hot_track.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { tx: { type: 'music', actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      final lxDrv = LxCustomScriptDriver.fromScript(
        scriptSrc,
        customId: 'qq_toplist_lx_verify',
      );
      await lxDrv.initialize();
      LxSourceEngine.instance.registerDriver(lxDrv);
      addTearDown(() => LxSourceEngine.instance.unregisterDriver('qq_toplist_lx_verify'));

      final resolved = await OnlineMusicService.resolveAudioStream(
        qqHot.first,
        preferredQuality: AudioQuality.flac,
      );
      expect(resolved, isNotNull);
      expect(
        bridge.capturedActions.any(
          (a) =>
              a.source == 'tx' &&
              (a.info['musicInfo'] as Map)['songmid'] == 'qq_top_26_0' &&
              (a.info['musicInfo'] as Map)['strMediaMid'] == 'qq_media_26_0',
        ),
        isTrue,
      );
    });

    test('网易云榜单在有跨源能力时保留 VIP 与灰歌；全关跨源能力时仅过滤灰歌、不误杀 VIP', () async {
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/detail')) {
            return _dioJson({
              'code': 200,
              'playlist': {
                'name': '热歌榜',
                'coverImgUrl': 'https://p1.music.126.net/hot.jpg',
                'tracks': [
                  {
                    'id': 301,
                    'name': '网易普通曲',
                    'fee': 0,
                    'ar': [
                      {'name': 'S1'},
                    ],
                    'al': {'name': 'A1', 'picUrl': 'https://p1.music.126.net/1.jpg'},
                    'dt': 200000,
                  },
                  {
                    'id': 302,
                    'name': '网易VIP热歌',
                    'fee': 1,
                    'ar': [
                      {'name': 'S2'},
                    ],
                    'al': {'name': 'A2', 'picUrl': 'https://p1.music.126.net/2.jpg'},
                    'dt': 210000,
                  },
                  {
                    'id': 303,
                    'name': '网易下架灰歌',
                    'st': -200,
                    'ar': [
                      {'name': 'S3'},
                    ],
                    'al': {'name': 'A3', 'picUrl': 'https://p1.music.126.net/3.jpg'},
                    'dt': 220000,
                  },
                ],
              },
              'privileges': [
                {'id': 301, 'pl': 320000},
                {'id': 302, 'pl': 0},
                {'id': 303, 'pl': 0},
              ],
            });
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      // 有跨源搜索通道：VIP 与灰歌均可保留进入候选池
      OnlineMusicService.enableKuwoSearch = true;
      final withCrossSource = await OnlineMusicService.fetchToplistTracks('热歌榜');
      expect(withCrossSource.map((t) => t.id), equals(['netease_301', 'netease_302', 'netease_303']));

      // 全部跨源通道关闭（含禁用自定义脚本驱动）：过滤彻底下架灰歌，但依然保留 VIP
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.enableQqSearchOverride = false;
      OnlineMusicService.enableMiguSearchOverride = false;
      final noCrossSource = await OnlineMusicService.fetchToplistTracks('热歌榜');
      expect(noCrossSource.map((t) => t.id), equals(['netease_301', 'netease_302']));
    });
  });

  group('4. DailyRecommendService 11 榜跨平台轮换、limit:20 召回与去误杀准入守卫', () {
    test('连续刷新跨平台轮换全部 11 个榜单（步进 +4）并保留网易云 VIP 曲目，歌手召回 limit 传 20', () async {
      final requestedPlaylists = <String>[];
      final requestedQqTopIds = <int>[];
      final requestedKwBangIds = <String>[];
      final neteaseArtistLimits = <String>[];

      await StorageService.instance.saveFavoriteTracks([
        const Track(
          id: 'fav_1',
          title: '私藏曲',
          artist: '偏好歌手甲',
          album: '私藏',
          coverUrl: '',
          duration: Duration(minutes: 4),
        ),
      ]);

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/search/get/web') {
            neteaseArtistLimits.add(request.url.queryParameters['limit'] ?? '');
            return _httpJson({
              'result': {
                'songs': [
                  {
                    'id': 5501,
                    'name': '偏好歌手甲VIP代表作',
                    'fee': 1,
                    'status': 0,
                    'privilege': {'st': 0, 'pl': 0},
                    'artists': [
                      {'name': '偏好歌手甲'},
                    ],
                    'album': {'name': '专辑', 'picUrl': 'https://p1.music.126.net/f.jpg'},
                    'duration': 240000,
                  },
                ],
              },
            });
          }
          if (request.url.path == '/api/song/detail') {
            return _httpJson({'songs': []});
          }
          return _httpJson({'code': 200});
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );

      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/detail')) {
            final pid = options.uri.queryParameters['id'] ?? '';
            requestedPlaylists.add(pid);
            return _dioJson({
              'code': 200,
              'playlist': {
                'name': '榜单_$pid',
                'coverImgUrl': 'https://p1.music.126.net/pl.jpg',
                'tracks': List.generate(
                  6,
                  (i) => {
                    'id': int.parse(pid) % 100000 * 10 + i,
                    'name': '网易日推_${pid}_$i',
                    'fee': i == 0 ? 1 : 0,
                    'ar': [
                      {'name': '网易歌手_${pid}_$i'},
                    ],
                    'al': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/c.jpg'},
                    'dt': 210000,
                  },
                ),
              },
              'privileges': List.generate(
                6,
                (i) => {
                  'id': int.parse(pid) % 100000 * 10 + i,
                  'pl': i == 0 ? 0 : 320000,
                },
              ),
            });
          }
          if (options.uri.host == 'u.y.qq.com') {
            final payload = jsonDecode(options.data as String) as Map<String, dynamic>;
            if (payload.containsKey('detail')) {
              final topId = ((payload['detail'] as Map)['param'] as Map)['topId'] as int;
              requestedQqTopIds.add(topId);
              return _dioJson({
                'detail': {
                  'data': {
                    'songInfoList': List.generate(
                      5,
                      (i) => {
                        'mid': 'dr_qq_${topId}_$i',
                        'file': {'media_mid': 'dr_qq_m_${topId}_$i'},
                        'name': 'QQ日推_${topId}_$i',
                        'singer': [
                          {'name': 'QQ歌手_${topId}_$i'},
                        ],
                        'album': {'name': 'Alb', 'mid': '00Alb$i'},
                        'interval': 220,
                      },
                    ),
                  },
                },
              });
            }
            return _dioJson({'req': {'data': {'body': {'item_song': []}}}});
          }
          if (options.uri.host == 'kbangserver.kuwo.cn') {
            final id = options.uri.queryParameters['id'] ?? '';
            requestedKwBangIds.add(id);
            return _dioJson({
              'musiclist': List.generate(
                5,
                (i) => {
                  'id': 'MUSIC_90${id}_$i',
                  'name': '酷我日推_${id}_$i',
                  'artist': '酷我歌手_${id}_$i',
                  'album': 'Alb',
                  'duration': '210',
                  'web_albumpic_short': '1/$i.jpg',
                },
              ),
            });
          }
          if (options.uri.host == 'search.kuwo.cn') {
            return _dioJson({'abslist': []});
          }
          if (options.uri.host == 'pd.musicapp.migu.cn') {
            return _dioJson({'songResultData': {'result': []}});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final daily = DailyRecommendService.instance;

      // 第 1 批（idx 0..3）：热歌榜(3778678), QQ热歌榜(26), 飙升榜(19723756), 酷我热歌榜(16)
      final b1 = await daily.getDailyRecommendTracksAsync(limit: 20, forceRefresh: true);
      expect(b1, isNotEmpty);
      // 第 2 批（idx 4..7）：新歌榜(3779629), QQ流行指数榜(4), 原创榜(2884035), 华语金曲榜(4395559)
      final b2 = await daily.getDailyRecommendTracksAsync(limit: 20, forceRefresh: true);
      expect(b2, isNotEmpty);
      // 第 3 批（idx 8..10, 0）：QQ飙升榜(62), 黑胶VIP爱听榜(71384707), 电音榜(1978921795), 热歌榜(3778678)
      final b3 = await daily.getDailyRecommendTracksAsync(limit: 20, forceRefresh: true);
      expect(b3, isNotEmpty);

      // 校验 11 个跨平台榜单 3 批全部覆盖且步进为 +4
      expect(
        requestedPlaylists,
        containsAllInOrder([
          '3778678',
          '19723756',
          '3779629',
          '2884035',
          '4395559',
          '71384707',
          '1978921795',
          '3778678',
        ]),
      );
      expect(requestedQqTopIds, equals([26, 4, 62]));
      expect(requestedKwBangIds, equals(['16']));

      // 校验偏好歌手召回传入 limit=20，且 VIP 曲目在推荐池不被误杀
      expect(neteaseArtistLimits, isNotEmpty);
      expect(neteaseArtistLimits.every((l) => l == '20'), isTrue);
      final combinedTitles = [...b1, ...b2, ...b3];
      expect(combinedTitles.any((t) => t.source == 'netease-vip'), isTrue);
      expect(combinedTitles.any((t) => t.source == 'qq-online'), isTrue);
      expect(combinedTitles.any((t) => t.source == 'kuwo-sq'), isTrue);
    });

    test('isRecommendableTrack 与 canAttemptCrossSourcePlayback 安全降级与落雪脚本放行边界', () async {
      const vipTrack = Track(
        id: 'netease_vip_1',
        title: 'VIP歌',
        artist: '歌手',
        album: '专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'netease-vip',
      );
      const unlicensedTrack = Track(
        id: 'netease_un_1',
        title: '灰歌',
        artist: '歌手',
        album: '专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'netease-unlicensed',
      );
      const blankTitle = Track(
        id: 'netease_blank',
        title: '   ',
        artist: '歌手',
        album: '专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'netease-online',
      );

      // 1. 全部跨源通道关闭且无落雪脚本 -> 灰歌被拦截，VIP 与普通歌放行，空标题拦截
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.enableQqSearchOverride = false;
      OnlineMusicService.enableMiguSearchOverride = false;

      expect(OnlineMusicService.canAttemptCrossSourcePlayback(), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(blankTitle), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(vipTrack), isTrue);
      expect(OnlineMusicService.isRecommendableTrack(unlicensedTrack), isFalse);

      // 2. 注册占位空壳脚本不会开启跨源资格
      final placeholderDriver = LxCustomScriptDriver(
        metadata: const LxSourceMetadata(
          id: 'placeholder_only',
          name: '占位模板',
          description: '模板占位驱动',
          version: '1.0.0',
          author: 'test',
          isEnabled: true,
          isTemplatePlaceholder: true,
        ),
      );
      LxSourceEngine.instance.registerDriver(placeholderDriver);
      addTearDown(() => LxSourceEngine.instance.unregisterDriver('placeholder_only'));
      expect(OnlineMusicService.canAttemptCrossSourcePlayback(), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(unlicensedTrack), isFalse);

      // 3. 注册非占位且已启用的落雪脚本驱动 -> 恢复跨源补盲资格并放行灰歌进候选池
      const activeScript = '''/*!
 * @id active_lx_cross
 * @name 跨源补盲脚本
 * @version 1.0.0
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/a.mp3' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['320k'] } } });
''';
      final activeDriver = LxCustomScriptDriver.fromScript(
        activeScript,
        customId: 'active_lx_cross',
      );
      LxSourceEngine.instance.registerDriver(activeDriver);
      addTearDown(() => LxSourceEngine.instance.unregisterDriver('active_lx_cross'));
      expect(OnlineMusicService.canAttemptCrossSourcePlayback(), isTrue);
      expect(OnlineMusicService.isRecommendableTrack(unlicensedTrack), isTrue);
    });
  });

  group('5. tx_ 曲目点播 resolveAudioStream 透传缓存 strMediaMid 给落雪脚本驱动', () {
    test('QQ 搜索预热 _qqMediaMidByMid 后点播透传真实 strMediaMid；clearUrlCache 清空后退回 primaryMid 且支持 120 LRU 淘汰', () async {
      final bridge = _CapturingMockLxBridge((sourceId, source, action, info) async {
        return const LxSandboxActionResult(
          ok: true,
          data: 'https://cdn.example.com/tx_stream.flac',
        );
      });
      LxJsBridge.setMockInstance(bridge);

      const scriptSrc = '''/*!
 * @id tx_mediamid_verify
 * @name QQ MediaMid 透传校验
 * @version 1.0.0
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/tx_stream.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { tx: { type: 'music', actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      final drv = LxCustomScriptDriver.fromScript(
        scriptSrc,
        customId: 'tx_mediamid_verify',
      );
      await drv.initialize();
      LxSourceEngine.instance.registerDriver(drv);
      addTearDown(() => LxSourceEngine.instance.unregisterDriver('tx_mediamid_verify'));

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'result': {'songs': []}})),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.enableMiguSearchOverride = false;
      OnlineMusicService.enableQqSearchOverride = true;

      // 构造超过 120 条的 QQ 榜单数据，顺便验证 120 条 LRU 淘汰语义
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            final payload = jsonDecode(options.data as String) as Map<String, dynamic>;
            if (payload.containsKey('detail')) {
              return _dioJson({
                'detail': {
                  'data': {
                    'songInfoList': List.generate(
                      122,
                      (i) => {
                        'mid': 'mid_lru_$i',
                        'file': {'media_mid': 'distinct_media_$i'},
                        'name': 'LRU曲_$i',
                        'singer': [
                          {'name': '歌手_$i'},
                        ],
                        'album': {'name': 'Alb', 'mid': '00Alb$i'},
                        'interval': 200,
                      },
                    ),
                  },
                },
              });
            }
            return _dioJson({
              'req': {
                'data': {
                  'body': {
                    'item_song': [
                      {
                        'mid': '001QqPrimaryMid',
                        'file': {'media_mid': '002DistinctMediaMid'},
                        'name': '测试QQ直传',
                        'singer': [
                          {'name': '测试歌手'},
                        ],
                        'album': {'name': '专辑', 'mid': '00AlbMid'},
                        'interval': 245,
                      },
                    ],
                  },
                },
              },
            });
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      // 1. 搜索返回 tx_ 曲目并写入 _qqMediaMidByMid['001QqPrimaryMid'] = '002DistinctMediaMid'
      final searched = await OnlineMusicService.searchOnlineTracks('测试QQ直传');
      final txTrack = searched.firstWhere((t) => t.id == 'tx_001QqPrimaryMid');

      final stream1 = await OnlineMusicService.resolveAudioStream(
        txTrack,
        forceRefresh: true,
        preferredQuality: AudioQuality.flac,
      );
      expect(stream1, isNotNull);
      expect(stream1!.url, 'https://cdn.example.com/tx_stream.flac');
      expect(bridge.capturedActions, hasLength(1));
      final musicInfo1 = bridge.capturedActions.last.info['musicInfo'] as Map;
      expect(musicInfo1['songmid'], '001QqPrimaryMid');
      expect(musicInfo1['strMediaMid'], '002DistinctMediaMid');

      // 2. 通过 QQ 榜单写入 122 条触发 120 容量 LRU 淘汰（第 0 条被逐出，第 121 条仍命中真实 media_mid）
      final lruTracks = await OnlineMusicService.fetchToplistTracks('QQ热歌榜', limit: 122);
      expect(lruTracks, hasLength(122));

      bridge.capturedActions.clear();
      await OnlineMusicService.resolveAudioStream(
        lruTracks.last,
        forceRefresh: true,
        preferredQuality: AudioQuality.flac,
      );
      expect(
        (bridge.capturedActions.last.info['musicInfo'] as Map)['strMediaMid'],
        'distinct_media_121',
      );

      bridge.capturedActions.clear();
      await OnlineMusicService.resolveAudioStream(
        lruTracks.first,
        forceRefresh: true,
        preferredQuality: AudioQuality.flac,
      );
      // 第 0 条已被 LRU 淘汰，回退为 primaryMid 自身
      expect(
        (bridge.capturedActions.last.info['musicInfo'] as Map)['strMediaMid'],
        'mid_lru_0',
      );

      // 3. clearUrlCache() 必须清空 _qqMediaMidByMid，清空后再解析 001QqPrimaryMid 退回 primaryMid 自身
      OnlineMusicService.clearUrlCache();
      bridge.capturedActions.clear();
      await OnlineMusicService.resolveAudioStream(
        txTrack,
        forceRefresh: true,
        preferredQuality: AudioQuality.flac,
      );
      final musicInfoAfterClear = bridge.capturedActions.last.info['musicInfo'] as Map;
      expect(musicInfoAfterClear['songmid'], '001QqPrimaryMid');
      expect(musicInfoAfterClear['strMediaMid'], '001QqPrimaryMid');
    });
  });

  group('6. #77 原生歌词直连通道（QQ/咪咕）、HTML 反转义与酷狗搜词兜底', () {
    test('tx_ 曲目经 QQ 原生歌词直连解析 JSON 与 MusicJsonCallback，精确反转义实体且支持空标题放行', () async {
      final qqLyricUris = <Uri>[];
      var callCount = 0;

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'result': {'songs': []}})),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'c.y.qq.com' &&
              options.uri.path.contains('fcg_query_lyric_new.fcg')) {
            qqLyricUris.add(options.uri);
            expect(options.headers['Referer'], 'https://y.qq.com/');
            callCount++;
            if (callCount == 1) {
              return _dioJson({
                'retcode': 0,
                'lyric':
                    '[00:01.00]故事的小黄花&#58; It&apos;s &quot;Sunny&quot;\n'
                    '[00:05.00]从出生那年就飘着 &lt;tag&gt;&amp;lt; &amp; &nbsp;End\n'
                    '[00:09.00]童年的荡秋千&#x27;随记忆一直晃到现在',
                'trans': '[00:01.00]译文&#58; &quot;Little Yellow Flower&quot;\n'
                    '[00:05.00]译文&amp;保留\n'
                    '[00:09.00]译文&apos;结尾',
              });
            }
            // 第 2 次返回 MusicJsonCallback(...) JSONP 包裹
            return _dioTextBytes(
              'MusicJsonCallback(${jsonEncode({
                'retcode': 0,
                'lyric': '[00:02.00]JSONP第一句&#58; 晴天\n'
                    '[00:06.00]JSONP第二句&amp;阳光\n'
                    '[00:10.00]JSONP第三句&apos;微风',
                'trans': '[00:02.00]Trans JSONP 1\n'
                    '[00:06.00]Trans JSONP 2\n'
                    '[00:10.00]Trans JSONP 3',
              })});',
            );
          }
          if (options.uri.host == 'lyrics.kugou.com') {
            return _dioJson({'candidates': []});
          }
          if (options.uri.host == 'search.kuwo.cn' ||
              options.uri.host == 'kbangserver.kuwo.cn') {
            return _dioJson({'abslist': [], 'musiclist': []});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      // 1. 纯 JSON + 空标题 tx_ 放行 + 实体精确反转义（含 &amp;lt; 不二次解成 <）
      final jsonLyrics = await OnlineMusicService.fetchTrackLyric(
        'tx_0039MnYb0qxYhV',
        title: '',
        artist: '',
        forceRefresh: true,
      );
      expect(qqLyricUris, hasLength(1));
      expect(qqLyricUris.first.queryParameters['songmid'], '0039MnYb0qxYhV');
      expect(qqLyricUris.first.queryParameters['nobase64'], '1');
      expect(jsonLyrics, hasLength(3));
      expect(jsonLyrics[0].text, '故事的小黄花: It\'s "Sunny"');
      expect(jsonLyrics[0].translation, '译文: "Little Yellow Flower"');
      expect(jsonLyrics[1].text, '从出生那年就飘着 <tag>&lt; &  End');
      expect(jsonLyrics[1].translation, '译文&保留');
      expect(jsonLyrics[2].text, '童年的荡秋千\'随记忆一直晃到现在');

      // 2. JSONP MusicJsonCallback(...) 剥壳解析
      final jsonpLyrics = await OnlineMusicService.fetchTrackLyric(
        'tx_0039MnYb0qxYhV',
        title: '晴天',
        artist: '周杰伦',
        forceRefresh: true,
      );
      expect(qqLyricUris, hasLength(2));
      expect(jsonpLyrics, hasLength(3));
      expect(jsonpLyrics.first.text, 'JSONP第一句: 晴天');
      expect(jsonpLyrics.first.translation, 'Trans JSONP 1');
      expect(jsonpLyrics[1].text, 'JSONP第二句&阳光');
    });

    test('mg_ 曲目经咪咕 resourceinfo.do 直连下载带 BOM UTF-8 LRC 并支持空标题放行与离线守卫', () async {
      final miguLrcPaths = <String>[];

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'result': {'songs': []}})),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'c.musicapp.migu.cn' &&
              options.uri.path.contains('resourceinfo.do')) {
            expect(options.headers['channel'], '0146951');
            expect(options.uri.queryParameters['copyrightId'], '60054700001');
            expect(options.uri.queryParameters['resourceType'], '2');
            return _dioJson({
              'resource': [
                {'lrcUrl': 'http://y.gtimg.cn/migu_test_lyric.lrc'},
              ],
            });
          }
          if (options.uri.host == 'y.gtimg.cn' &&
              options.uri.path == '/migu_test_lyric.lrc') {
            miguLrcPaths.add(options.uri.toString());
            return _dioTextBytes(
              '\uFEFF[00:01.00]咪咕第一句歌词\n[00:05.00]咪咕第二句歌词\n[00:09.00]咪咕第三句歌词',
            );
          }
          if (options.uri.host == 'lyrics.kugou.com') {
            return _dioJson({'candidates': []});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final miguLyrics = await OnlineMusicService.fetchTrackLyric(
        'mg_60054700001',
        title: '',
        artist: '',
        forceRefresh: true,
      );
      expect(miguLrcPaths, equals(['https://y.gtimg.cn/migu_test_lyric.lrc']));
      expect(miguLyrics, hasLength(3));
      expect(miguLyrics[0].text, '咪咕第一句歌词');
      expect(miguLyrics[2].text, '咪咕第三句歌词');

      // 离线测试守卫：_defaultDio + override=false 时不得访问外部网络
      OnlineMusicService.customDio = null;
      OnlineMusicService.enableQqSearchOverride = false;
      OnlineMusicService.enableMiguSearchOverride = false;
      expect(
        await OnlineMusicService.fetchTrackLyric(
          'tx_offline_guard',
          title: '',
          forceRefresh: true,
        ),
        isEmpty,
      );
      expect(
        await OnlineMusicService.fetchTrackLyric(
          'mg_offline_guard',
          title: '',
          forceRefresh: true,
        ),
        isEmpty,
      );
    });

    test('fetchTrackLyric 构造含 "歌手 - 歌名" 的 searchQueries 驱动酷狗兜底精确命中', () async {
      final kgKeywords = <String>[];

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'result': {'songs': []}})),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'lyrics.kugou.com' &&
              options.uri.path == '/search') {
            final kw = options.uri.queryParameters['keyword'] ?? '';
            kgKeywords.add(kw);
            if (kw == '周杰伦 - 晴天') {
              return _dioJson({
                'candidates': [
                  {
                    'id': '998877',
                    'accesskey': 'kg_key_ok',
                    'song': '晴天',
                    'singer': '周杰伦',
                    'duration': 269000,
                  },
                ],
              });
            }
            return _dioJson({'candidates': []});
          }
          if (options.uri.host == 'lyrics.kugou.com' &&
              options.uri.path == '/download') {
            final lrc = '[00:01.00]酷狗精准兜底句1\n[00:04.00]酷狗精准兜底句2\n[00:08.00]酷狗精准兜底句3';
            return _dioJson({'content': base64Encode(utf8.encode(lrc))});
          }
          if (options.uri.host == 'search.kuwo.cn' ||
              options.uri.host == 'music.163.com') {
            return _dioJson({'abslist': [], 'data': {}});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final lyrics = await OnlineMusicService.fetchTrackLyric(
        'custom_fallback_track',
        title: '晴天 (Live)',
        artist: '周杰伦',
        expectedDuration: const Duration(seconds: 269),
        forceRefresh: true,
      );
      expect(kgKeywords, contains('周杰伦 - 晴天'));
      expect(lyrics, hasLength(3));
      expect(lyrics.first.text, '酷狗精准兜底句1');
    });
  });

  group('7. 问题 A：rankSearchTracks 相关性/衍生降权重排与 QQ 上限钳制', () {
    test('搜 "晴天" 时跨源正版原唱排第 1，翻唱/钢琴版降权在后，无关曲 "十年" 沉底末尾', () async {
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/song/detail') {
            return _httpJson({'songs': []});
          }
          return _httpJson({
            'result': {
              'songs': [
                {
                  'id': 8001,
                  'name': '十年',
                  'fee': 0,
                  'status': 0,
                  'artists': [
                    {'name': '陈奕迅'},
                  ],
                  'album': {'name': '黑白灰', 'picUrl': 'https://p1.music.126.net/shinian.jpg'},
                  'duration': 205000,
                },
                {
                  'id': 8002,
                  'name': '晴天 (翻唱)',
                  'fee': 0,
                  'status': 0,
                  'artists': [
                    {'name': '翻唱歌手A'},
                  ],
                  'album': {'name': '热歌翻唱合集', 'picUrl': 'https://p1.music.126.net/cover.jpg'},
                  'duration': 210000,
                },
                {
                  'id': 8003,
                  'name': '晴天 (钢琴版)',
                  'fee': 0,
                  'status': 0,
                  'artists': [
                    {'name': '钢琴演奏B'},
                  ],
                  'album': {'name': '钢琴集', 'picUrl': 'https://p1.music.126.net/piano.jpg'},
                  'duration': 220000,
                },
                {
                  'id': 8004,
                  'name': '晴天',
                  'fee': 1,
                  'status': 0,
                  'privilege': {'st': 0, 'pl': 0},
                  'artists': [
                    {'name': '周杰伦'},
                  ],
                  'album': {'name': '叶惠美', 'picUrl': 'https://p1.music.126.net/vip.jpg'},
                  'duration': 269000,
                },
              ],
            },
          });
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            return _dioJson({
              'req': {
                'data': {
                  'body': {
                    'item_song': [
                      {
                        'mid': '0039MnYb0qxYhV',
                        'file': {'media_mid': '0039MnYb0qxYhV'},
                        'name': '晴天',
                        'singer': [
                          {'name': '周杰伦'},
                        ],
                        'album': {'name': '叶惠美', 'mid': '000MkMNI19ClKG'},
                        'interval': 269,
                      },
                    ],
                  },
                },
              },
            });
          }
          if (options.uri.host == 'search.kuwo.cn') {
            return _dioJson({'abslist': []});
          }
          if (options.uri.host == 'pd.musicapp.migu.cn') {
            return _dioJson({'songResultData': {'result': []}});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final ranked = await OnlineMusicService.searchOnlineTracks('晴天');
      expect(ranked, hasLength(4));
      expect(ranked.first.id, 'tx_0039MnYb0qxYhV');
      expect(ranked.first.title, '晴天');
      expect(ranked.first.artist, '周杰伦');
      expect(ranked[1].title, '晴天 (翻唱)');
      expect(ranked[2].title, '晴天 (钢琴版)');
      expect(ranked.last.title, '十年');
      expect(ranked.last.artist, '陈奕迅');
    });

    test('searchOnlineTracks 传 limit: 100 时 QQ num_per_page 钳制 <= 30，单条返回兼容 rankSearchTracks', () async {
      final capturedQqNumPerPage = <int>[];

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'result': {'songs': []}})),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.enableKuwoSearch = true;
      OnlineMusicService.enableMiguSearchOverride = false;
      OnlineMusicService.enableQqSearchOverride = true;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            final payload = jsonDecode(options.data as String) as Map<String, dynamic>;
            final numPerPage = ((payload['req'] as Map)['param'] as Map)['num_per_page'] as int;
            capturedQqNumPerPage.add(numPerPage);
            return _dioJson({
              'req': {
                'data': {
                  'body': {
                    'item_song': [
                      {
                        'mid': '00OnlyOne',
                        'file': {'media_mid': '00OnlyOne'},
                        'name': '兰亭序',
                        'singer': [
                          {'name': '周杰伦'},
                        ],
                        'album': {'name': '魔杰座', 'mid': '001Alb'},
                        'interval': 253,
                      },
                    ],
                  },
                },
              },
            });
          }
          if (options.uri.host == 'search.kuwo.cn') {
            return _dioJson({'abslist': []});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final singleResult = await OnlineMusicService.searchOnlineTracks('周杰伦', limit: 100);
      expect(capturedQqNumPerPage, equals([30]));
      expect(singleResult, hasLength(1));
      expect(singleResult.single.id, 'tx_00OnlyOne');
    });
  });

  group('8. 问题 B：日推过滤 30s 试听/伴奏/超短碎片与咪咕时长融合', () {
    test('isRecommendableTrack 拦截试听/伴奏/Inst/超短碎片，放行合法整曲、未知时长与 VIP', () {
      const itunesTrack = Track(
        id: 'it_1',
        title: '屋顶',
        artist: '周杰伦',
        album: '范特西',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'itunes-preview',
      );
      const previewFlagTrack = Track(
        id: 'prev_1',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'netease-online',
        isPreview: true,
      );
      const accompTrack = Track(
        id: 'acc_1',
        title: '别耍小聪明 (伴奏)',
        artist: '歌手A',
        album: '专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'netease-online',
      );
      const instTrack = Track(
        id: 'inst_1',
        title: 'Intro (Inst)',
        artist: '歌手B',
        album: '专辑',
        coverUrl: '',
        duration: Duration(minutes: 2),
        source: 'netease-online',
      );
      const short11sTrack = Track(
        id: 'short_11',
        title: '正常歌名',
        artist: '歌手C',
        album: '专辑',
        coverUrl: '',
        duration: Duration(seconds: 11),
        source: 'netease-online',
      );
      const short30sTrack = Track(
        id: 'short_30',
        title: '正常歌名30s',
        artist: '歌手D',
        album: '专辑',
        coverUrl: '',
        duration: Duration(seconds: 30),
        source: 'kuwo-sq',
      );
      const exact45sTrack = Track(
        id: 'ok_45',
        title: '临界整曲',
        artist: '歌手E',
        album: '专辑',
        coverUrl: '',
        duration: Duration(seconds: 45),
        source: 'netease-online',
      );
      const zeroDurTrack = Track(
        id: 'ok_0',
        title: '待融合时长咪咕歌',
        artist: '歌手F',
        album: '专辑',
        coverUrl: '',
        duration: Duration.zero,
        source: 'migu-online',
      );
      const vipTrack = Track(
        id: 'ok_vip',
        title: '黑胶VIP合法曲',
        artist: '周杰伦',
        album: '叶惠美',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'netease-vip',
      );

      expect(OnlineMusicService.isRecommendableTrack(itunesTrack), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(previewFlagTrack), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(accompTrack), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(instTrack), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(short11sTrack), isFalse);
      expect(OnlineMusicService.isRecommendableTrack(short30sTrack), isFalse);

      expect(OnlineMusicService.isRecommendableTrack(exact45sTrack), isTrue);
      expect(OnlineMusicService.isRecommendableTrack(zeroDurTrack), isTrue);
      expect(OnlineMusicService.isRecommendableTrack(vipTrack), isTrue);
    });

    test('DailyRecommendService 在线召回传 includePreview: false 跳过 iTunes，且彻底剔除混入的伴奏/试听/短碎片', () async {
      var itunesCalls = 0;

      await StorageService.instance.saveFavoriteTracks([
        const Track(
          id: 'fav_preview_check',
          title: '收藏标准曲',
          artist: '高频偏好歌手',
          album: '专辑',
          coverUrl: '',
          duration: Duration(minutes: 4),
        ),
      ]);

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/search/get/web') {
            return _httpJson({
              'result': {
                'songs': [
                  {
                    'id': 6101,
                    'name': '别耍小聪明 (伴奏)',
                    'fee': 0,
                    'status': 0,
                    'artists': [
                      {'name': '高频偏好歌手'},
                    ],
                    'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/a.jpg'},
                    'duration': 200000,
                  },
                  {
                    'id': 6102,
                    'name': '偏好歌手完整单曲',
                    'fee': 1,
                    'status': 0,
                    'privilege': {'st': 0, 'pl': 0},
                    'artists': [
                      {'name': '高频偏好歌手'},
                    ],
                    'album': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/b.jpg'},
                    'duration': 240000,
                  },
                ],
              },
            });
          }
          if (request.url.path == '/api/song/detail') {
            return _httpJson({'songs': []});
          }
          return _httpJson({'code': 200});
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async {
          itunesCalls++;
          return _httpJson({
            'results': [
              {
                'trackId': 7701,
                'trackName': '西电日记 (伴奏)',
                'artistName': '高频偏好歌手',
                'collectionName': 'Single',
                'trackTimeMillis': 30000,
                'previewUrl': 'https://audio-ssl.itunes.apple.com/xidian.m4a',
                'artworkUrl100': 'https://is1.mzstatic.com/100x100bb.jpg',
              },
            ],
          });
        }),
      );

      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/detail')) {
            return _dioJson({
              'code': 200,
              'playlist': {
                'name': '混杂榜单',
                'coverImgUrl': 'https://p1.music.126.net/pl.jpg',
                'tracks': [
                  {
                    'id': 7001,
                    'name': '榜单超短11秒碎片',
                    'fee': 0,
                    'ar': [
                      {'name': '碎片歌手'},
                    ],
                    'al': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/1.jpg'},
                    'dt': 11000,
                  },
                  {
                    'id': 7002,
                    'name': 'Intro (Inst)',
                    'fee': 0,
                    'ar': [
                      {'name': '伴奏歌手'},
                    ],
                    'al': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/2.jpg'},
                    'dt': 190000,
                  },
                  ...List.generate(
                    6,
                    (i) => {
                      'id': 7100 + i,
                      'name': '优质推荐正片_$i',
                      'fee': i == 0 ? 1 : 0,
                      'ar': [
                        {'name': '优质歌手_$i'},
                      ],
                      'al': {'name': 'Alb', 'picUrl': 'https://p1.music.126.net/ok_$i.jpg'},
                      'dt': 230000,
                    },
                  ),
                ],
              },
              'privileges': [
                {'id': 7001, 'pl': 320000},
                {'id': 7002, 'pl': 320000},
                ...List.generate(
                  6,
                  (i) => {'id': 7100 + i, 'pl': i == 0 ? 0 : 320000},
                ),
              ],
            });
          }
          if (options.uri.host == 'u.y.qq.com') {
            return _dioJson({'detail': {'data': {'songInfoList': []}}, 'req': {'data': {'body': {'item_song': []}}}});
          }
          if (options.uri.host == 'kbangserver.kuwo.cn' ||
              options.uri.host == 'search.kuwo.cn') {
            return _dioJson({'musiclist': [], 'abslist': []});
          }
          if (options.uri.host == 'pd.musicapp.migu.cn') {
            return _dioJson({'songResultData': {'result': []}});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final dailyTracks = await DailyRecommendService.instance
          .getDailyRecommendTracksAsync(limit: 20, forceRefresh: true);

      expect(itunesCalls, 0);
      expect(dailyTracks, isNotEmpty);
      expect(dailyTracks.any((t) => t.source == 'itunes-preview'), isFalse);
      expect(dailyTracks.any((t) => t.title.contains('伴奏')), isFalse);
      expect(dailyTracks.any((t) => t.title.contains('Inst')), isFalse);
      expect(dailyTracks.any((t) => t.id == 'netease_7001'), isFalse);
      expect(dailyTracks.any((t) => t.id == 'netease_6102'), isTrue);
    });

    test('_searchMiguTracks 缺失 duration 时保留 Duration.zero，并在去重时融合同曲真实时长', () async {
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          if (request.url.path == '/api/song/detail') {
            return _httpJson({'songs': []});
          }
          return _httpJson({
            'result': {
              'songs': [
                {
                  'id': 9501,
                  'name': '花海',
                  'fee': 1,
                  'status': 0,
                  'privilege': {'st': 0, 'pl': 0},
                  'artists': [
                    {'name': '周杰伦'},
                  ],
                  'album': {'name': '魔杰座', 'picUrl': 'https://p1.music.126.net/huahai_hd.jpg'},
                  'duration': 264000,
                },
              ],
            },
          });
        }),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => _httpJson({'results': []})),
      );
      OnlineMusicService.enableKuwoSearch = true;
      OnlineMusicService.enableQqSearchOverride = false;
      OnlineMusicService.enableMiguSearchOverride = true;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'pd.musicapp.migu.cn') {
            return _dioJson({
              'songResultData': {
                'result': [
                  {
                    'copyrightId': '60054700099',
                    'name': '花海',
                    'singers': [
                      {'name': '周杰伦'},
                    ],
                    'albums': [
                      {'name': '魔杰座'},
                    ],
                    'imgItems': [],
                    'duration': null,
                    'length': '04:24',
                  },
                  {
                    'copyrightId': '60054700100',
                    'name': '仅咪咕缺时长曲',
                    'singers': [
                      {'name': '独立歌手'},
                    ],
                    'albums': [
                      {'name': 'Single'},
                    ],
                    'imgItems': [],
                    'duration': null,
                    'length': '03:15',
                  },
                ],
              },
            });
          }
          if (options.uri.host == 'search.kuwo.cn') {
            return _dioJson({'abslist': []});
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final tracks = await OnlineMusicService.searchOnlineTracks('花海');
      final miguOnly = tracks.firstWhere((t) => t.id == 'mg_60054700100');
      expect(miguOnly.duration, Duration.zero);

      final huahaiMerged = tracks.firstWhere((t) => t.id == 'mg_60054700099');
      expect(huahaiMerged.source, 'migu-online');
      expect(huahaiMerged.coverUrl, 'https://p1.music.126.net/huahai_hd.jpg');
      expect(huahaiMerged.duration, const Duration(seconds: 264));
    });
  });

  group('9. 问题 C：搜歌手双通道抗 405 与 QQ 歌手跨源兜底', () {
    test('NeteaseMusicService.searchArtists 优先 cloudsearch/pc，遇 405 自动降级 search/get/web', () async {
      final hitSequence = <String>[];
      final service = NeteaseMusicService(
        client: MockClient((request) async {
          hitSequence.add('${request.method} ${request.url.path}');
          if (request.url.path == '/api/cloudsearch/pc') {
            expect(request.body, contains('type=100'));
            return _httpJson({'code': 405, 'message': 'Cheating'}, statusCode: 405);
          }
          if (request.url.path == '/api/search/get/web') {
            expect(request.url.queryParameters['type'], '100');
            expect(request.url.queryParameters['s'], '周杰伦');
            return _httpJson({
              'code': 200,
              'result': {
                'artists': [
                  {
                    'id': 6452,
                    'name': '周杰伦',
                    'picUrl': 'https://p1.music.126.net/jay_artist.jpg',
                    'musicSize': 498,
                    'albumSize': 33,
                    'fansSize': 2560000,
                  },
                ],
              },
            });
          }
          return _httpJson({'code': 404}, statusCode: 404);
        }),
      );

      final artists = await service.searchArtists('周杰伦');
      expect(
        hitSequence,
        equals(['POST /api/cloudsearch/pc', 'GET /api/search/get/web']),
      );
      expect(artists, hasLength(1));
      expect(artists.single.id, '6452');
      expect(artists.single.name, '周杰伦');
      expect(artists.single.avatarUrl, 'https://p1.music.126.net/jay_artist.jpg');
      expect(artists.single.fans, '256.0万');
    });

    test('OnlineMusicService.searchOnlineArtists 在网易云双通道均空时回退 QQ 跨源提取去重歌手档案', () async {
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => _httpJson({'code': 200, 'result': {'artists': []}})),
      );
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableQqSearchOverride = true;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.host == 'u.y.qq.com') {
            final payload = jsonDecode(options.data as String) as Map<String, dynamic>;
            final param = (payload['req'] as Map)['param'] as Map;
            expect(param['num_per_page'], 20);
            expect(param['search_type'], 0);
            return _dioJson({
              'req': {
                'data': {
                  'body': {
                    'item_song': [
                      {
                        'mid': 's1',
                        'name': '晴天',
                        'singer': [
                          {'mid': '0025NhlN2yWrP4', 'name': '周杰伦'},
                        ],
                      },
                      {
                        'mid': 's2',
                        'name': '稻香',
                        'singer': [
                          {'mid': '0025NhlN2yWrP4', 'name': '周杰伦'},
                          {'mid': '', 'name': '周杰伦合唱团'},
                        ],
                      },
                      {
                        'mid': 's3',
                        'name': '无关歌曲',
                        'singer': [
                          {'mid': '00OtherMid', 'name': '其他歌手'},
                        ],
                      },
                    ],
                  },
                },
              },
            });
          }
          return _dioJson({'code': 404}, statusCode: 404);
        });

      final artists = await OnlineMusicService.searchOnlineArtists('周杰伦');
      expect(artists, hasLength(2));
      expect(artists.first.id, 'tx_artist_0025NhlN2yWrP4');
      expect(artists.first.name, '周杰伦');
      expect(
        artists.first.avatarUrl,
        'https://y.gtimg.cn/music/photo_new/T001R300x300M0000025NhlN2yWrP4.jpg',
      );
      expect(artists.first.musicSize, 2);
      expect(artists[1].id, 'tx_artist_周杰伦合唱团');
    });
  });
}
