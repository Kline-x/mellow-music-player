import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/design_system/mellow_toast.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/design_system/tokens.dart';
import 'package:mellow_music/navigation/mobile_scaffold.dart';
import 'package:mellow_music/views/common/modals.dart';
import 'package:mellow_music/views/mobile/mobile_pages.dart';
import 'package:mellow_music/views/mobile/mobile_sheets.dart';
import 'package:mellow_music/views/mobile/mobile_tabs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NeteaseMusicService prevNetease;
  late ItunesMusicService prevItunes;
  late bool prevKuwo;

  setUpAll(() {
    MellowImage.isInTest = true;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    await MellowDynamicIslandController.setEnabled(true);
    MellowDynamicIslandController.resetExpandedQuietly();
    EqualizerManager.instance.reset();
    EqualizerManager.instance.setEnabled(true);
    EqualizerManager.instance.setActiveDspEngineName(null);

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;

    OnlineMusicService.enableKuwoSearch = false;
    OnlineMusicService.clearUrlCache();
    OnlineMusicService.neteaseService = NeteaseMusicService(
      client: MockClient((_) async {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 200,
              'result': {'songs': [], 'playlists': [], 'artists': []},
              'data': [],
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    OnlineMusicService.itunesService = ItunesMusicService(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'results': []}), 200),
      ),
    );
  });

  tearDown(() async {
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.clearUrlCache();

    EqualizerManager.instance.reset();
    EqualizerManager.instance.setEnabled(true);
    EqualizerManager.instance.setActiveDspEngineName(null);
    await MellowDynamicIslandController.setEnabled(true);
    MellowDynamicIslandController.resetExpandedQuietly();
  });

  Track buildTrack({
    required String id,
    required String title,
    String artist = '测试歌手',
    String source = 'netease-online',
    List<LyricLine> lyrics = const [],
    Duration duration = const Duration(minutes: 4),
  }) {
    return Track(
      id: id,
      title: title,
      artist: artist,
      album: 'Wave B 专辑',
      coverUrl: '',
      duration: duration,
      source: source,
      lyrics: lyrics,
    );
  }

  List<LyricLine> buildLongLyrics({
    required String prefix,
    int count = 28,
    int stepSeconds = 30,
  }) {
    return List<LyricLine>.generate(
      count,
      (i) => LyricLine(
        time: Duration(seconds: i * stepSeconds),
        text: '$prefix 第 ${i + 1} 行测试歌词',
      ),
    );
  }

  Widget buildHarness({
    required Widget child,
    required AudioPlayerService player,
    required ThemeProvider theme,
    EdgeInsets padding = EdgeInsets.zero,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ThemeProvider>.value(value: theme),
        ChangeNotifierProvider<AudioPlayerService>.value(value: player),
        ChangeNotifierProvider<EqualizerManager>.value(
          value: EqualizerManager.instance,
        ),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: theme.isDarkMode ? Brightness.dark : Brightness.light,
          scaffoldBackgroundColor: theme.canvasColor,
        ),
        builder: (context, widget) {
          if (padding == EdgeInsets.zero) return widget!;
          return MediaQuery(
            data: MediaQuery.of(context).copyWith(
              padding: padding,
              viewPadding: padding,
            ),
            child: widget!,
          );
        },
        home: child,
      ),
    );
  }

  void configureMobileViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
  }

  void expectSecondaryTextButtonColors(
    WidgetTester tester,
    String label,
    Color expectedColor,
    Color unexpectedAccentColor,
  ) {
    expect(expectedColor, isNot(unexpectedAccentColor));
    final textFinder = find.text(label);
    expect(textFinder, findsOneWidget);

    final textWidget = tester.widget<Text>(textFinder);
    expect(
      textWidget.style?.color,
      expectedColor,
      reason: '未激活辅助按钮「$label」文本颜色应绑定次要文本色而非主题高亮色',
    );

    final buttonFinder = find.ancestor(
      of: textFinder,
      matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
    );
    expect(buttonFinder, findsOneWidget);
    final buttonWidget = tester.widget<ButtonStyleButton>(buttonFinder);
    expect(
      buttonWidget.style?.foregroundColor?.resolve(<WidgetState>{}),
      expectedColor,
      reason: '未激活辅助按钮「$label」foregroundColor 应为次要文本色',
    );

    final iconFinder = find.descendant(
      of: buttonFinder,
      matching: find.byType(Icon),
    );
    expect(iconFinder, findsOneWidget);
    expect(tester.widget<Icon>(iconFinder).color, expectedColor);
  }

  group('1. 黑胶全屏页单音量改造、辅助栏配色、加载指示与 10Hz 防重建', () {
    testWidgets('黑胶全屏页移除旧音量百分比按钮、存在音质/换源弹窗且未激活辅助按钮为次要文本色',
        (tester) async {
      configureMobileViewport(tester);

      final theme = ThemeProvider()..setDarkMode(false);
      addTearDown(theme.dispose);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      final track = buildTrack(
        id: 'vinyl_test_1',
        title: '温润白瓷测试曲',
        lyrics: buildLongLyrics(prefix: '白瓷', count: 6),
      );
      player.playPlaylist([track], startIndex: 0);
      player.pause();

      await tester.pumpWidget(
        buildHarness(
          player: player,
          theme: theme,
          child: MobilePlayerBottomSheet(onClose: () {}),
        ),
      );
      await tester.pump();

      // 1. 验证已彻底移除旧的「音量 xx%」按钮
      expect(find.textContaining('音量'), findsNothing);

      // 2. 验证底部辅助栏未激活 TextButton.icon 均使用次要文本色（浅色/深色双态均不越界全染高亮色）
      for (final label in ['歌词', 'EQ', '音质/换源', '定时']) {
        expectSecondaryTextButtonColors(
          tester,
          label,
          theme.textSecondary,
          theme.accentColor,
        );
      }

      theme.setDarkMode(true);
      await tester.pump();
      for (final label in ['歌词', 'EQ', '音质/换源', '定时']) {
        expectSecondaryTextButtonColors(
          tester,
          label,
          theme.textSecondary,
          theme.accentColor,
        );
      }
      theme.setDarkMode(false);
      await tester.pump();

      // 3. 验证存在 Key('mobile_vinyl_quality_button') 且点击弹出音质/换源弹窗
      final qualityBtn = find.byKey(const Key('mobile_vinyl_quality_button'));
      expect(qualityBtn, findsOneWidget);

      await tester.tap(qualityBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(SourceSwitcherModal), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 关闭弹窗并验证清理干净
      await tester.tap(find.byIcon(Icons.close_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(SourceSwitcherModal), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('isLoadingTrack = true 时 MiniPlayer 与黑胶主控按钮展现加载环指示',
        (tester) async {
      configureMobileViewport(tester);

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

      final theme = ThemeProvider()..setDarkMode(false);
      addTearDown(theme.dispose);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(() {
        player.pause();
        player.dispose();
      });

      final asyncTrack = buildTrack(
        id: 'netease_99912345',
        title: '异步缓冲加载曲',
        source: 'test-fail',
        lyrics: const [LyricLine(time: Duration.zero, text: '加载中测试歌词')],
      );

      await tester.pumpWidget(
        buildHarness(
          player: player,
          theme: theme,
          child: const MobileScaffold(),
        ),
      );
      await tester.pump();

      // 触发异步音源解析，使 isLoadingTrack 保持为 true
      player.playTrack(asyncTrack);
      await tester.pump();
      expect(player.isLoadingTrack, isTrue);

      // 1. MiniPlayer 主控按钮展现加载环指示
      final miniPlayBtn = find.byKey(const Key('mini_player_play_button'));
      expect(miniPlayBtn, findsOneWidget);
      expect(
        find.descendant(
          of: miniPlayBtn,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: miniPlayBtn,
          matching: find.byIcon(Icons.play_arrow_rounded),
        ),
        findsNothing,
      );

      // 2. 展开黑胶全屏页，验证主控按钮同步展现加载环指示
      await tester.tap(find.byKey(const Key('mini_player_pill')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final sheetFinder = find.byType(MobilePlayerBottomSheet);
      expect(sheetFinder, findsOneWidget);
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byIcon(Icons.pause_rounded),
        ),
        findsNothing,
      );

      // 3. 完成音源解析后加载环自动消失，恢复播停控制图标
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
      await tester.pump(const Duration(milliseconds: 100));
      player.pause();
      await tester.pump();

      expect(player.isLoadingTrack, isFalse);
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: sheetFinder,
          matching: find.byIcon(Icons.play_arrow_rounded),
        ),
        findsOneWidget,
      );

      // 收起全屏页并再次确认 MiniPlayer 加载环已消退
      await tester.tap(find.byIcon(Icons.keyboard_arrow_down_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.descendant(
          of: miniPlayBtn,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('持续更新 positionListenable 不触发歌词外层整页重建且切歌时歌词 ScrollController 自动归零',
        (tester) async {
      configureMobileViewport(tester);

      final theme = ThemeProvider()..setDarkMode(false);
      addTearDown(theme.dispose);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(() {
        player.pause();
        player.dispose();
      });

      final trackA = buildTrack(
        id: 'track_lyric_a',
        title: '曲目 Alpha',
        lyrics: buildLongLyrics(prefix: 'Alpha', count: 28, stepSeconds: 30),
        duration: const Duration(minutes: 14),
      );
      final trackB = buildTrack(
        id: 'track_lyric_b',
        title: '曲目 Beta',
        lyrics: buildLongLyrics(prefix: 'Beta', count: 24, stepSeconds: 30),
        duration: const Duration(minutes: 12),
      );

      player.playPlaylist([trackA, trackB], startIndex: 0);
      player.pause();

      await tester.pumpWidget(
        buildHarness(
          player: player,
          theme: theme,
          child: MobilePlayerBottomSheet(onClose: () {}),
        ),
      );
      await tester.pump();

      // 切换到全屏歌词页（第 1 页），逐帧推进以确保 PageView 切页与 ensureVisible 对齐动画彻底收敛静止
      await tester.tap(find.text('歌词'));
      await tester.pump();
      for (int i = 0; i < 24; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final lyricScrollFinder = find.ancestor(
        of: find.text('Alpha 第 1 行测试歌词'),
        matching: find.byType(SingleChildScrollView),
      );
      expect(lyricScrollFinder, findsOneWidget);

      // 手动下拉滚动歌词（同时进入 4 秒手动浏览冷却区，固定测试偏移）
      await tester.drag(find.text('Alpha 第 4 行测试歌词'), const Offset(0, -320));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final controllerBefore =
          tester.widget<SingleChildScrollView>(lyricScrollFinder).controller!;
      expect(controllerBefore.offset, greaterThan(80.0));

      final pageViewSnapshot = tester.widget<PageView>(find.byType(PageView));
      final lyricScrollSnapshot =
          tester.widget<SingleChildScrollView>(lyricScrollFinder);

      // 模拟 10Hz 局部进度刷新（同歌词行内推进时间 1s -> 2s -> 8s）
      for (final sec in [1, 2, 8]) {
        player.positionListenable.value = Duration(seconds: sec);
        await tester.pump();
        final expectedLabel = '00:${sec.toString().padLeft(2, '0')}';
        expect(find.text(expectedLabel), findsOneWidget);
        expect(
          identical(tester.widget<PageView>(find.byType(PageView)), pageViewSnapshot),
          isTrue,
          reason: 'positionListenable 更新仅刷新局部进度条，不应触发 PageView 外层重建',
        );
        expect(
          identical(
            tester.widget<SingleChildScrollView>(lyricScrollFinder),
            lyricScrollSnapshot,
          ),
          isTrue,
          reason: 'positionListenable 更新不应触发歌词页 SingleChildScrollView 重建',
        );
      }

      // 切歌切换 track.id 到 trackB，校验歌词 ScrollController 自动归零
      player.next();
      player.pause();
      await tester.pump();
      await tester.pump();

      final lyricScrollFinderB = find.ancestor(
        of: find.text('Beta 第 1 行测试歌词'),
        matching: find.byType(SingleChildScrollView),
      );
      expect(lyricScrollFinderB, findsOneWidget);
      final controllerAfterSwitch =
          tester.widget<SingleChildScrollView>(lyricScrollFinderB).controller!;
      expect(
        controllerAfterSwitch.offset,
        0.0,
        reason: '切歌切换 track.id 时歌词 ScrollController 必须自动归零',
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('2. 发现页私人 FM 入口与页内功能对等', () {
    testWidgets('发现页存在 mobile_discover_fm_entry，点击可入私人 FM 页并具备实时进度及换源/收藏菜单',
        (tester) async {
      configureMobileViewport(tester);

      final theme = ThemeProvider()..setDarkMode(false);
      addTearDown(theme.dispose);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(() {
        player.pause();
        player.dispose();
      });

      final track = buildTrack(
        id: 'fm_track_1',
        title: '漫游电波单曲',
        artist: 'FM 艺术家',
        duration: const Duration(minutes: 3, seconds: 45),
      );
      player.playPlaylist([track], startIndex: 0);
      player.pause();

      await tester.pumpWidget(
        buildHarness(
          player: player,
          theme: theme,
          child: const MobileScaffold(),
        ),
      );
      await tester.pump();

      // 1. 验证发现页存在 Key('mobile_discover_fm_entry')
      final fmEntry = find.byKey(const Key('mobile_discover_fm_entry'));
      await tester.ensureVisible(fmEntry);
      expect(fmEntry, findsOneWidget);

      // 2. 点击导航进入 MobilePersonalFMPage
      await tester.tap(fmEntry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final fmPageFinder = find.byType(MobilePersonalFMPage);
      expect(fmPageFinder, findsOneWidget);
      expect(find.text('私人漫游 FM'), findsOneWidget);
      expect(
        find.descendant(
          of: fmPageFinder,
          matching: find.text('漫游电波单曲'),
        ),
        findsOneWidget,
      );

      // 3. 验证基于 positionListenable 的进度条与实时时间展示
      expect(find.byKey(const Key('fm_progress_slider')), findsOneWidget);
      player.positionListenable.value = const Duration(seconds: 83);
      await tester.pump();
      expect(find.text('01:23'), findsOneWidget);

      // 4. 验证顶栏换源按钮与收藏至歌单菜单
      final switchSourceBtn = find.byKey(const Key('fm_switch_source_button'));
      expect(switchSourceBtn, findsOneWidget);
      await tester.tap(switchSourceBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(SourceSwitcherModal), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      final addToPlaylistBtn = find.byKey(const Key('fm_add_to_playlist_button'));
      expect(addToPlaylistBtn, findsOneWidget);
      await tester.tap(addToPlaylistBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(AddToPlaylistModal), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // 5. 核心四维播控键齐全且零溢出
      expect(find.byKey(const Key('fm_block_button')), findsOneWidget);
      expect(find.byKey(const Key('fm_fav_button')), findsOneWidget);
      expect(find.byKey(const Key('fm_play_pause_button')), findsOneWidget);
      expect(find.byKey(const Key('fm_next_button')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('3. 移动端搜索三分类与空态校验', () {
    testWidgets('MobileSearchPage 展示单曲/歌手/歌单三分类切换 Tab（无播客假词），空结果展示 mobile_search_empty_state',
        (tester) async {
      configureMobileViewport(tester);

      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((request) async {
          final rawQuery =
              request.url.queryParameters['s'] ?? Uri.decodeQueryComponent(request.body);
          final isMatched = rawQuery.contains('周杰伦');

          if (request.url.path.contains('/api/cloudsearch/pc') ||
              (request.url.queryParameters['type'] == '1000')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'code': 200,
                  'result': {
                    'playlists': isMatched
                        ? [
                            {
                              'id': 9001,
                              'name': '周杰伦精选歌单',
                              'trackCount': 50,
                              'description': '青春经典收藏',
                            }
                          ]
                        : [],
                  },
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }

          if (request.url.queryParameters['type'] == '100') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'code': 200,
                  'result': {
                    'artists': isMatched
                        ? [
                            {
                              'id': 6452,
                              'name': '周杰伦',
                              'musicSize': 200,
                              'albumSize': 15,
                            }
                          ]
                        : [],
                  },
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }

          if (request.url.path.contains('/api/search/get/web')) {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'code': 200,
                  'result': {
                    'songs': isMatched
                        ? [
                            {
                              'id': 1001,
                              'name': '晴天',
                              'artists': [
                                {'name': '周杰伦'}
                              ],
                              'album': {'name': '叶惠美', 'picUrl': ''},
                              'duration': 269000,
                            }
                          ]
                        : [],
                  },
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }

          return http.Response(jsonEncode({'code': 200, 'songs': []}), 200);
        }),
      );

      final theme = ThemeProvider()..setDarkMode(false);
      addTearDown(theme.dispose);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildHarness(
          player: player,
          theme: theme,
          child: MobileSearchPage(onBack: () {}),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      // 搜索框占位符与页面全局均无「播客」假词
      expect(find.text('搜索歌曲、歌手、专辑...'), findsOneWidget);
      expect(find.textContaining('播客'), findsNothing);

      // 提交命中搜索
      await tester.enterText(
        find.byKey(const Key('mobile_search_input')),
        '周杰伦',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('mobile_search_submit_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      // 验证「单曲」「歌手」「歌单」三分类切换 Tab
      expect(find.byKey(const Key('mobile_search_tab_songs')), findsOneWidget);
      expect(find.byKey(const Key('mobile_search_tab_artists')), findsOneWidget);
      expect(
        find.byKey(const Key('mobile_search_tab_playlists')),
        findsOneWidget,
      );
      expect(find.text('单曲'), findsOneWidget);
      expect(find.text('歌手'), findsOneWidget);
      expect(find.text('歌单'), findsOneWidget);
      expect(find.textContaining('播客'), findsNothing);
      expect(find.text('晴天'), findsOneWidget);

      // 切换至「歌手」分类
      await tester.tap(find.byKey(const Key('mobile_search_tab_artists')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('200 首单曲 · 15 张专辑'), findsOneWidget);

      // 切换至「歌单」分类
      await tester.tap(find.byKey(const Key('mobile_search_tab_playlists')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('周杰伦精选歌单'), findsOneWidget);

      // 提交空结果搜索词，验证展示 Key('mobile_search_empty_state')
      await tester.enterText(
        find.byKey(const Key('mobile_search_input')),
        '绝对不存在冷门关键词xyz',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('mobile_search_submit_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();

      expect(find.byKey(const Key('mobile_search_empty_state')), findsOneWidget);
      expect(find.text('未找到与「绝对不存在冷门关键词xyz」相关的歌曲'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('4. 温润白瓷灵动岛、底栏真毛玻璃与 MellowToast 安全边距避让', () {
    testWidgets('浅色模式下二段展开灵动岛呈现温润白瓷（0 溢出）、底栏真毛玻璃及 MellowToast 避让 MiniPlayer',
        (tester) async {
      configureMobileViewport(tester);

      final theme = ThemeProvider()..setDarkMode(false);
      addTearDown(theme.dispose);
      expect(theme.isDarkMode, isFalse);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(() {
        player.pause();
        player.dispose();
      });

      final track = buildTrack(
        id: 'porcelain_1',
        title: '温润白瓷圆舞曲',
        artist: '声学室内乐团',
      );
      player.playPlaylist([track], startIndex: 0);
      player.pause();

      await tester.pumpWidget(
        buildHarness(
          player: player,
          theme: theme,
          padding: const EdgeInsets.only(top: 36, bottom: 20),
          child: const MobileScaffold(),
        ),
      );
      await tester.pump();

      // 1. 验证底栏真毛玻璃（BackdropFilter + 半透明温润白瓷底色）
      final navBackdropFinder = find.ancestor(
        of: find.text('发现'),
        matching: find.byType(BackdropFilter),
      );
      expect(navBackdropFinder, findsOneWidget);
      final navBackdrop = tester.widget<BackdropFilter>(navBackdropFinder);
      expect(navBackdrop.filter, ImageFilter.blur(sigmaX: 18, sigmaY: 18));

      final navDecoratedContainer = tester
          .widgetList<Container>(
            find.descendant(
              of: navBackdropFinder,
              matching: find.byType(Container),
            ),
          )
          .firstWhere(
            (c) =>
                c.decoration is BoxDecoration &&
                (c.decoration as BoxDecoration).color != null,
          );
      final navBg = (navDecoratedContainer.decoration as BoxDecoration).color!;
      expect(navBg.a, lessThan(1.0));
      expect(navBg.computeLuminance(), greaterThan(0.7));

      // 2. 验证浅色模式下 MellowDynamicIslandOverlay 二段展开卡（非暗黑死黑硬块、0 RenderFlex overflow）
      await tester.tap(find.byKey(const Key('dynamic_island_capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      final expandedCardFinder =
          find.byKey(const Key('dynamic_island_expanded_card'));
      expect(expandedCardFinder, findsOneWidget);

      final islandContainers = tester
          .widgetList<Container>(
            find.ancestor(
              of: expandedCardFinder,
              matching: find.byType(Container),
            ),
          )
          .where(
            (c) =>
                c.decoration is BoxDecoration &&
                (c.decoration as BoxDecoration).color != null,
          )
          .toList();
      expect(islandContainers, isNotEmpty);
      final expandedBgColor =
          (islandContainers.first.decoration as BoxDecoration).color!;
      expect(
        expandedBgColor.computeLuminance(),
        greaterThan(0.7),
        reason: '浅色模式下二段展开卡必须为温润白瓷亮色调，严禁渲染成暗黑硬块',
      );
      expect(expandedBgColor, isNot(const Color(0xEA090A0F)));

      // 展开卡文本应为浅色模式深色可读字色
      final titleText = tester.widget<Text>(
        find.descendant(
          of: expandedCardFinder,
          matching: find.text('温润白瓷圆舞曲'),
        ),
      );
      expect(titleText.style?.color, MellowColors.textPrimaryLight);

      // 收起灵动岛
      await tester.tap(find.byKey(const Key('dynamic_island_collapse_button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const Key('dynamic_island_expanded_card')), findsNothing);

      // 3. 验证 showMellowToast 动态避让 MiniPlayer 与底部导航栏安全边距
      final discoverCtx = tester.element(find.byType(MobileDiscoverTab));
      showMellowToast(discoverCtx, '已精准避让底部播放条');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      final toastTextFinder = find.text('已精准避让底部播放条');
      expect(toastTextFinder, findsOneWidget);

      final toastCardFinder = find
          .ancestor(
            of: toastTextFinder,
            matching: find.byType(Container),
          )
          .first;
      final toastBox = tester
          .widgetList<Container>(
            find.ancestor(
              of: toastTextFinder,
              matching: find.byType(Container),
            ),
          )
          .firstWhere(
            (c) =>
                c.decoration is BoxDecoration &&
                (c.decoration as BoxDecoration).color != null,
          );
      final toastBg = (toastBox.decoration as BoxDecoration).color!;
      expect(toastBg.computeLuminance(), greaterThan(0.7));

      final toastRect = tester.getRect(toastCardFinder);
      final miniRect =
          tester.getRect(find.byKey(const Key('mini_player_pill')));
      expect(
        toastRect.bottom,
        lessThanOrEqualTo(miniRect.top),
        reason: 'Toast 胶囊底部必须严格位于 MiniPlayer 之上，绝不遮挡播控交互',
      );

      // 等待 Toast 停留期计时触发后再推进退场动画，确保 OverlayEntry 与 Timer 完全清理
      await tester.pump(const Duration(seconds: 2, milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('已精准避让底部播放条'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
