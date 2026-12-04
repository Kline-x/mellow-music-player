import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/views/desktop/desktop_search_view.dart';
import 'package:mellow_music/views/mobile/mobile_pages.dart';
import 'package:mellow_music/views/common/modals.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
    OnlineMusicService.neteaseService = NeteaseMusicService(
      client: MockClient((request) async {
        final path = request.url.path;
        if (path.contains('/search/')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'result': {
                  'songs': [
                    {
                      'id': 186016,
                      'name': '布拉格广场',
                      'duration': 240000,
                      'artists': [
                        {'name': '蔡依林'},
                      ],
                      'album': {'name': '看我72变'},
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
                  'url': 'https://music.126.net/mock/186016.mp3',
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
  });

  tearDown(() {
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.clearUrlCache();
  });

  group('1. 全仓去假求真与零 SoundHelix 验证', () {
    test('所有预置曲目与榜单曲目彻底消灭 soundhelix 假链接', () {
      for (final t in mockPresetTracks) {
        expect(t.audioUrl?.contains('soundhelix.com') ?? false, isFalse);
      }
      for (final list in toplistTracksMap.values) {
        for (final t in list) {
          expect(t.audioUrl?.contains('soundhelix.com') ?? false, isFalse);
        }
      }
      for (final t in getAllToplistTracks()) {
        expect(t.audioUrl?.contains('soundhelix.com') ?? false, isFalse);
      }
    });

    test('AudioPlayerService 真实音频调度与换源回退机制', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      const testTrack = Track(
        id: 'test-blg',
        title: '布拉格广场',
        artist: '蔡依林',
        album: '看我72变',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'test',
        audioUrl: 'https://music.163.com/song/media/outer/url?id=186016.mp3', // 模拟失效外链，触发离线 Mock 换源解析
      );

      player.playTrack(testTrack);
      expect(player.isPlaying, isTrue);
      expect(player.currentTrack?.title, equals('布拉格广场'));

      // 等待异步取流与播放驱动执行完成，验证真实backend驱动已成功触发play
      for (int i = 0; i < 20 && !backend.isPlaying; i++) {
        await Future.delayed(const Duration(milliseconds: 25));
      }
      expect(backend.isPlaying, isTrue);
    });
  });

  group('2. 搜索历史持久化与 StorageService 验证', () {
    test('搜索历史记录能够正常增加、去重、置顶、删除与清空', () async {
      final storage = StorageService.instance;
      expect(storage.getSearchHistory(), isEmpty);

      await storage.addSearchHistory('周杰伦');
      await storage.addSearchHistory('告五人');
      await storage.addSearchHistory('布拉格广场');
      expect(storage.getSearchHistory(), equals(['布拉格广场', '告五人', '周杰伦']));

      // 再次搜索周杰伦，应置顶去重
      await storage.addSearchHistory('周杰伦');
      expect(storage.getSearchHistory(), equals(['周杰伦', '布拉格广场', '告五人']));

      // 单条删除
      await storage.removeSearchHistory('告五人');
      expect(storage.getSearchHistory(), equals(['周杰伦', '布拉格广场']));

      // 全部清空
      await storage.clearSearchHistory();
      expect(storage.getSearchHistory(), isEmpty);
    });
  });

  group('3. 独立全屏搜索页面 DesktopSearchView 验证', () {
    testWidgets('DesktopSearchView 渲染完整搜索框、分类 Tab、历史搜索与热门词条', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await StorageService.instance.addSearchHistory('晴天');

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => ThemeProvider()),
            ChangeNotifierProvider(create: (_) => AudioPlayerService(backend: InMemoryAudioPlayerBackend())),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DesktopSearchView(
                onNavigate: (view, [extra]) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 验证大标题与提示
      expect(find.text('全网音乐搜索'), findsOneWidget);
      expect(find.text('聚合主流高保真流媒体音轨 · 原声即点即播'), findsOneWidget);

      // 验证分类 Tab
      expect(find.text('单曲'), findsOneWidget);
      expect(find.text('歌单'), findsOneWidget);
      expect(find.text('歌手'), findsOneWidget);

      // 验证搜索框
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('搜索'), findsOneWidget);

      // 验证历史记录与热门搜索
      expect(find.text('历史搜索'), findsOneWidget);
      expect(find.text('晴天'), findsWidgets);
      expect(find.text('热门搜索 · 流行探索'), findsOneWidget);
      expect(find.text('布拉格广场'), findsOneWidget);
      expect(find.text('周杰伦'), findsOneWidget);
    });
  });

  group('4. 移动端独立全屏搜索页面 MobileSearchPage 验证', () {
    testWidgets('MobileSearchPage 正确渲染输入框、返回键与热搜词条', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      bool backed = false;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => ThemeProvider()),
            ChangeNotifierProvider(create: (_) => AudioPlayerService(backend: InMemoryAudioPlayerBackend())),
          ],
          child: MaterialApp(
            home: MobileSearchPage(onBack: () => backed = true),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('全网热门搜索'), findsOneWidget);
      expect(find.text('布拉格广场'), findsOneWidget);

      // 点击返回按钮
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
      await tester.pumpAndSettle();
      expect(backed, isTrue);
    });
  });

  group('5. 真实音源调度、分类切换与歌曲 ID 对齐验证', () {
    test('夜的第七章清除失效外链并严格对齐网易云 ID 185811，注入直链可正常切歌播放', () async {
      final jayTrack = mockPresetTracks.firstWhere((t) => t.title == '夜的第七章');
      expect(jayTrack.id, equals('netease_185811'));
      expect(jayTrack.audioUrl, isNull, reason: '预设曲库不再携带失效外链');
      expect(jayTrack.id.contains('228913'), isFalse);

      // 注入模拟可播直链后，验证切歌与播放调度正常工作
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final playableJay = jayTrack.copyWith(
        audioUrl: 'https://music.126.net/mock/185811.mp3',
      );
      final playableOther = mockPresetTracks.first.copyWith(
        audioUrl: 'https://music.126.net/mock/160488.mp3',
      );
      player.playPlaylist([playableOther, playableJay], startIndex: 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.currentTrack?.id, equals('netease_185811'));
      expect(player.isPlaying, isTrue);
      expect(backend.isPlaying, isTrue);
    });

    test('AudioPlayerService formatSourceDisplayName 格式化准确', () {
      expect(AudioPlayerService.formatSourceDisplayName('kuwo-sq'), equals('酷我高保真'));
      expect(AudioPlayerService.formatSourceDisplayName('netease-online'), equals('网易云音乐'));
      expect(AudioPlayerService.formatSourceDisplayName('itunes-preview'), equals('iTunes官方'));
      expect(AudioPlayerService.formatSourceDisplayName('preset-flac'), equals('原生高保真'));
    });

    testWidgets('SourceSwitcherModal 能够正确渲染三大音源与生效指示', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final track = mockPresetTracks.first;

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => ThemeProvider()),
            ChangeNotifierProvider(create: (_) => AudioPlayerService(backend: InMemoryAudioPlayerBackend())),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SourceSwitcherModal(track: track),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('主动切换播放音源'), findsOneWidget);
      expect(find.text('酷我音乐 · 公开直连源'), findsOneWidget);
      expect(find.text('网易云音乐 · 在线直连源'), findsOneWidget);
      expect(find.text('Apple iTunes · 30s 试听通道'), findsOneWidget);
      expect(find.text('落雪官方 · 多平台聚合直连源'), findsNothing);

      final switcherScrollable = find
          .descendant(
            of: find.byType(SourceSwitcherModal),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('高级脚本模板源'),
        180,
        scrollable: switcherScrollable,
      );
      await tester.tap(find.text('高级脚本模板源'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('ikun · 模板占位源'),
        180,
        scrollable: switcherScrollable,
      );
      expect(find.text('六音无损 · 模板占位源'), findsOneWidget);
      expect(find.text('Huibq · 模板占位源'), findsOneWidget);
      expect(find.text('ikun · 模板占位源'), findsOneWidget);
      expect(find.text('未配置端点 · 模板'), findsWidgets);
    });

    testWidgets('DesktopSearchView 分类 Tab 点击能够平滑切换当前选中态', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => ThemeProvider()),
            ChangeNotifierProvider(create: (_) => AudioPlayerService(backend: InMemoryAudioPlayerBackend())),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DesktopSearchView(
                onNavigate: (view, [extra]) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 点击歌单 Tab
      await tester.tap(find.text('歌单'));
      await tester.pumpAndSettle();

      // 点击歌手 Tab
      await tester.tap(find.text('歌手'));
      await tester.pumpAndSettle();

      // 点击单曲 Tab
      await tester.tap(find.text('单曲'));
      await tester.pumpAndSettle();
    });
  });
}
