import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/services/version_check_service.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/sync/lan_sync_service.dart';
import 'package:mellow_music/design_system/acoustic_mesh_glow.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/navigation/mobile_scaffold.dart';
import 'package:mellow_music/views/common/modals.dart';
import 'package:mellow_music/views/desktop/desktop_views.dart';
import 'package:mellow_music/views/mobile/mobile_pages.dart';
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

    // 重置灵动岛与 EQ 全局状态，确保各用例隔离
    await MellowDynamicIslandController.setEnabled(true);
    MellowDynamicIslandController.resetExpandedQuietly();
    EqualizerManager.instance.reset();
    EqualizerManager.instance.setEnabled(true);
    EqualizerManager.instance.setActiveDspEngineName(null);

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;

    // 全量离线化线上检索接口，避免产生真实外部网络请求阻塞测试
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
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.kline.mellow_music/android_audio'),
      null,
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('com.kline.mellow_music/window'),
      null,
    );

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

  Widget buildTestApp(
    Widget child, {
    required AudioPlayerService player,
    ThemeProvider? theme,
    EqualizerManager? eq,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ThemeProvider>(
          create: (_) => theme ?? ThemeProvider(),
        ),
        ChangeNotifierProvider<AudioPlayerService>.value(value: player),
        ChangeNotifierProvider<EqualizerManager>.value(
          value: eq ?? EqualizerManager.instance,
        ),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        home: child,
      ),
    );
  }

  List<Track> createSampleTracks({int count = 3}) {
    return List.generate(
      count,
      (i) => Track(
        id: 'reg_track_$i',
        title: '声学回归曲目 ${i + 1}',
        artist: '声学歌手 ${i + 1}',
        album: '回归测试专辑',
        coverUrl: 'https://example.com/cover_$i.jpg',
        duration: const Duration(minutes: 3, seconds: 20),
        source: 'test',
        audioUrl: 'https://example.com/audio_$i.mp3',
      ),
    );
  }

  group('1. 实时声学 DSP 与 EqualizerModal 窄屏回归', () {
    test('EqualizerManager 10 频段/重低音/3D 环绕联动预设与实时后端回调', () {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final eq = EqualizerManager.instance;
      expect(EqualizerManager.frequencyBands, const [
        '31Hz',
        '62Hz',
        '125Hz',
        '250Hz',
        '500Hz',
        '1kHz',
        '2kHz',
        '4kHz',
        '8kHz',
        '16kHz',
      ]);

      // 初始化即同步下发实时音效到后端
      expect(backend.lastAppliedEffects, isNotNull);
      expect(backend.lastAppliedEffects!['enabled'], isTrue);
      expect((backend.lastAppliedEffects!['bandGainsDb'] as List).length, 10);

      // 1. 切换至澎湃低音预设，联动重低音增益与频段曲线
      eq.applyPreset(EqualizerPreset.bassBoost);
      expect(eq.bassBoostStrength, closeTo(0.42, 1e-6));
      expect(eq.spatializerStrength, closeTo(0.0, 1e-6));
      expect(eq.bandGains[0], closeTo(3.5, 1e-6));
      expect(backend.lastAppliedEffects!['bassBoost'], closeTo(0.42, 1e-6));
      expect(backend.lastAppliedEffects!['spatializer'], closeTo(0.0, 1e-6));

      // 2. 复位后切换至全景声场 presets，验证 3D 环绕联动
      eq.reset();
      eq.applyPreset(EqualizerPreset.spatial3d);
      expect(eq.spatializerStrength, closeTo(0.65, 1e-6));
      expect(eq.bandGains[9], closeTo(3.8, 1e-6));
      expect(backend.lastAppliedEffects!['spatializer'], closeTo(0.65, 1e-6));

      // 3. 手动调节第 0 频段 (31Hz) 与重低音/环绕强度，实时下发完整 Map 字段
      eq.setBandGain(0, 6.5);
      eq.setBassBoostStrength(0.85);
      eq.setSpatializerStrength(0.45);
      expect(eq.currentPreset, EqualizerPreset.custom);
      expect(backend.lastAppliedEffects, isNotNull);
      expect(backend.lastAppliedEffects!['enabled'], isTrue);
      expect((backend.lastAppliedEffects!['bandGainsDb'] as List)[0], closeTo(6.5, 1e-6));
      expect(backend.lastAppliedEffects!['bassBoost'], closeTo(0.85, 1e-6));
      expect(backend.lastAppliedEffects!['spatializer'], closeTo(0.45, 1e-6));

      // 4. 关闭均衡器验证旁路状态同步
      eq.setEnabled(false);
      expect(backend.lastAppliedEffects!['enabled'], isFalse);
    });

    testWidgets('EqualizerModal 窄视口 (360x780) 展示 DSP 引擎徽标且拖动滑块生效、0 溢出',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);
      final eq = EqualizerManager.instance;

      await tester.pumpWidget(
        buildTestApp(
          const Scaffold(
            body: Center(child: EqualizerModal(isBottomSheet: false)),
          ),
          player: player,
          eq: eq,
        ),
      );
      await tester.pumpAndSettle();

      // 验证 DSP 引擎实时状态徽标与扩展音效卡片渲染完整
      expect(
        find.textContaining(eq.activeDspEngineName),
        findsOneWidget,
      );
      expect(find.textContaining('实时生效'), findsOneWidget);
      expect(find.text('重低音动态增强'), findsOneWidget);
      expect(find.text('3D 空间环绕声场'), findsOneWidget);
      expect(find.byType(Slider), findsNWidgets(10));

      // 拖动 10 段均衡器首个滑块
      final firstBandSlider = find.byType(Slider).first;
      await tester.ensureVisible(firstBandSlider);
      await tester.drag(firstBandSlider, const Offset(0, -35));
      await tester.pump();
      expect(eq.currentPreset, EqualizerPreset.custom);
      expect(eq.bandGains[0], isNot(0.0));

      // 拖动重低音动态增强线性推子并校验实时下发
      final bassFader = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '重低音动态增强',
      );
      expect(bassFader, findsOneWidget);
      await tester.ensureVisible(bassFader);
      await tester.drag(bassFader, const Offset(90, 0));
      await tester.pump();
      expect(eq.bassBoostStrength, greaterThan(0.0));
      expect(
        backend.lastAppliedEffects!['bassBoost'],
        closeTo(eq.bassBoostStrength, 1e-6),
      );

      // 拖动 3D 空间环绕声场线性推子并校验实时下发
      final spatialFader = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == '3D 空间环绕声场',
      );
      expect(spatialFader, findsOneWidget);
      await tester.ensureVisible(spatialFader);
      await tester.drag(spatialFader, const Offset(90, 0));
      await tester.pump();
      expect(eq.spatializerStrength, greaterThan(0.0));
      expect(
        backend.lastAppliedEffects!['spatializer'],
        closeTo(eq.spatializerStrength, 1e-6),
      );

      expect(tester.takeException(), isNull);
    });
  });

  group('2. 原生协议与 MethodChannel 通道契约回归', () {
    test('Mock 校验 com.kline.mellow_music/android_audio 五大核心方法收发参数', () async {
      final calls = <MethodCall>[];
      const channel = MethodChannel('com.kline.mellow_music/android_audio');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });

      final backend = AndroidNativeAudioBackend();
      addTearDown(backend.dispose);

      // 1. play
      await backend.play('https://music.example.com/song.mp3');
      // 2. applyAudioEffects
      final gains = [3.0, 2.0, 1.0, 0.0, 0.0, 1.5, 2.5, 3.0, 4.0, 5.0];
      await backend.applyAudioEffects(
        enabled: true,
        bandGainsDb: gains,
        bassBoost: 0.7,
        spatializer: 0.55,
      );
      // 3. updateNowPlayingMetadata -> updateNowPlaying
      await backend.updateNowPlayingMetadata(
        trackId: 'track-888',
        title: '夜晚的声波',
        artist: '声学实验室',
        album: 'Mellow 专辑',
        coverUrl: 'https://cover.example.com/888.jpg',
        durationMs: 215000,
        positionMs: 12000,
        isPlaying: true,
      );
      // 4. updateLyricLine
      await backend.updateLyricLine('风吹过霓虹灯下的街道');
      // 5. stop
      await backend.stop();

      expect(calls.map((c) => c.method).toList(), [
        'play',
        'applyAudioEffects',
        'updateNowPlaying',
        'updateLyricLine',
        'stop',
      ]);

      expect(calls[0].arguments, {'url': 'https://music.example.com/song.mp3'});

      final fxArgs = Map<String, dynamic>.from(calls[1].arguments as Map);
      expect(fxArgs['enabled'], isTrue);
      expect(fxArgs['bandGainsDb'], gains);
      expect(fxArgs['bassBoost'], closeTo(0.7, 1e-6));
      expect(fxArgs['spatializer'], closeTo(0.55, 1e-6));

      final metaArgs = Map<String, dynamic>.from(calls[2].arguments as Map);
      expect(metaArgs, {
        'trackId': 'track-888',
        'title': '夜晚的声波',
        'artist': '声学实验室',
        'album': 'Mellow 专辑',
        'coverUrl': 'https://cover.example.com/888.jpg',
        'durationMs': 215000,
        'positionMs': 12000,
        'isPlaying': true,
      });

      expect(calls[3].arguments, {'lyric': '风吹过霓虹灯下的街道'});
    });

    testWidgets(
        'Mock 校验 com.kline.mellow_music/window moveTaskToBack 在 Android 播放态返回触发',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final windowCalls = <MethodCall>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.kline.mellow_music/window'),
          (call) async {
            windowCalls.add(call);
            return true;
          },
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.kline.mellow_music/android_audio'),
          (call) async => call.method == 'hasNotificationPermission',
        );

        final backend = InMemoryAudioPlayerBackend();
        final player = AudioPlayerService(backend: backend);
        addTearDown(player.dispose);
        final tracks = createSampleTracks(count: 2);
        player.playPlaylist(tracks, startIndex: 0);

        await tester.pumpWidget(
          buildTestApp(const MobileScaffold(), player: player),
        );
        await tester.pump(const Duration(milliseconds: 300));

        // 在 Android 首页播放态触发系统返回键，应走 PopScope 拦截并调用 moveTaskToBack
        await tester.binding.handlePopRoute();
        await tester.pump(const Duration(milliseconds: 200));

        expect(
          windowCalls.any((c) => c.method == 'moveTaskToBack'),
          isTrue,
        );

        player.pause();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('3. App 内置二段声波灵动岛 & 移动端 7 大修复专项验证', () {
    testWidgets(
        '灵动岛首页与歌单详情页悬浮常驻、开关实时显隐、点击展开收起且详情页底部常驻 MiniPlayer',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);
      final tracks = createSampleTracks(count: 3);
      player.playPlaylist(tracks, startIndex: 0);

      await tester.pumpWidget(
        buildTestApp(const MobileScaffold(), player: player),
      );
      await tester.pump(const Duration(milliseconds: 350));

      // 1. 首页验证灵动岛与底部 MiniPlayer 常驻
      expect(find.byType(MellowDynamicIslandOverlay), findsOneWidget);
      expect(find.byKey(const Key('dynamic_island_capsule')), findsOneWidget);
      expect(find.byKey(const Key('mini_player_pill')), findsOneWidget);

      // 2. 点击胶囊原地二段展开，再点击收起按钮还原
      await tester.tap(find.byKey(const Key('dynamic_island_capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byKey(const Key('dynamic_island_expanded_card')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('dynamic_island_collapse_button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        find.byKey(const Key('dynamic_island_expanded_card')),
        findsNothing,
      );
      expect(find.byKey(const Key('dynamic_island_capsule')), findsOneWidget);

      // 3. 将发现页向上滚动，避开底部悬浮 MiniPlayer 后点击进入甄选歌单详情页（壳内二级页）
      await tester.drag(find.byType(ListView).first, const Offset(0, -320));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final curatedTitle = find.text('云音乐热歌榜 · 甄选精选集');
      await tester.tap(curatedTitle);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // 验证进入歌单详情后，顶部灵动岛和底部 MiniPlayer 依然常驻可见
      expect(find.byType(MobileToplistDetailPage), findsOneWidget);
      expect(find.byKey(const Key('dynamic_island_capsule')), findsOneWidget);
      expect(find.byKey(const Key('mini_player_pill')), findsOneWidget);

      // 4. 实时关闭内置灵动岛开关（持久化到 mellow_in_app_dynamic_island_enabled）
      await MellowDynamicIslandController.setEnabled(false);
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        StorageService.instance.prefs
            .getBool('mellow_in_app_dynamic_island_enabled'),
        isFalse,
      );
      expect(find.byKey(const Key('dynamic_island_capsule')), findsNothing);

      // 重新开启后即时恢复显现
      await MellowDynamicIslandController.setEnabled(true);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byKey(const Key('dynamic_island_capsule')), findsOneWidget);

      player.pause();
    });

    testWidgets('移动端搜索 0 结果展示清晰空态且绝不闪回热搜推荐遮盖', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildTestApp(
          MobileSearchPage(onBack: () {}),
          player: player,
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      // 初始态显示热搜推荐
      expect(find.text('全网热门搜索'), findsOneWidget);

      // 输入不存在于本地及 Mock 在线曲库的生僻关键字并提交搜索
      const missingQuery = 'zzzz_nonexistent_track_xyz_999';
      await tester.enterText(
        find.byKey(const Key('mobile_search_input')),
        missingQuery,
      );
      await tester.tap(find.byKey(const Key('mobile_search_submit_btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 校验 0 结果空态精准展示，热搜推荐绝不闪回
      expect(find.byKey(const Key('mobile_search_empty_state')), findsOneWidget);
      expect(find.text('未找到与「$missingQuery」相关的歌曲'), findsOneWidget);
      expect(find.byKey(const Key('mobile_search_retry_btn')), findsOneWidget);
      expect(find.text('全网热门搜索'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('「我的」页彻底无虚假 PRO 徽章并完整展示设置与系统超级岛检测入口',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        bool permissionGranted = false;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.kline.mellow_music/android_audio'),
          (call) async {
            if (call.method == 'hasNotificationPermission') {
              return permissionGranted;
            }
            if (call.method == 'requestNotificationPermission') {
              permissionGranted = true;
              return true;
            }
            return true;
          },
        );

        final backend = InMemoryAudioPlayerBackend();
        final player = AudioPlayerService(backend: backend);
        addTearDown(player.dispose);

        await tester.pumpWidget(
          buildTestApp(const Scaffold(body: MobileProfileTab()), player: player),
        );
        await tester.pumpAndSettle();

        // 1. 彻底清除虚假 PRO 徽章
        expect(find.text('PRO'), findsNothing);
        expect(find.textContaining('PRO'), findsNothing);
        expect(find.text('Mellow 音乐探索家'), findsOneWidget);

        // 2. 灵动岛应用内开关与系统超级岛检测入口
        expect(find.byKey(const Key('profile_dynamic_island_switch')), findsOneWidget);
        expect(find.byKey(const Key('profile_system_island_card')), findsOneWidget);
        expect(
          find.text('未授予系统通知权限，原子岛/流体云/超级岛无法显示，请点击授权'),
          findsOneWidget,
        );
        expect(
          find.text('缺少通知权限将无法推送系统媒体通知，请点击下方「申请权限」或「前往设置」开启'),
          findsOneWidget,
        );
        expect(find.textContaining('已就绪'), findsNothing);

        // 拨动内置灵动岛开关校验持久化同步
        await tester.tap(find.byKey(const Key('profile_dynamic_island_switch')));
        await tester.pump();
        expect(MellowDynamicIslandController.enabledNotifier.value, isFalse);
        expect(
          StorageService.instance.prefs
              .getBool('mellow_in_app_dynamic_island_enabled'),
          isFalse,
        );

        // 点击申请权限检测入口并确认状态更新为已授权
        final reqPermBtn = find.byKey(const Key('system_island_request_perm_btn'));
        await tester.ensureVisible(reqPermBtn);
        await tester.tap(reqPermBtn);
        await tester.pumpAndSettle();
        expect(find.text('系统通知与超级岛权限：已授权'), findsOneWidget);
        expect(
          find.text('已接入澎湃超级岛 / 原子岛焦点媒体通知，退后台可保活上岛'),
          findsOneWidget,
        );

        // 3. 校验音质/音源/EQ（重构后位于灵动岛分组上方）与 WebDAV/局域网同步与备份还原入口齐全
        final profileScrollable = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        final qualityTile = find.byKey(const Key('profile_quality_tile'));
        await tester.scrollUntilVisible(
          qualityTile,
          -240,
          scrollable: profileScrollable,
        );
        await tester.pumpAndSettle();
        expect(qualityTile, findsOneWidget);
        expect(find.byKey(const Key('profile_source_manager_tile')), findsOneWidget);
        expect(find.byKey(const Key('profile_eq_tile')), findsOneWidget);

        final webDavTile = find.byKey(const Key('profile_webdav_tile'));
        await tester.scrollUntilVisible(
          webDavTile,
          240,
          scrollable: profileScrollable,
        );
        await tester.pumpAndSettle();
        expect(webDavTile, findsOneWidget);

        final lanTile = find.byKey(const Key('profile_lan_sync_tile'));
        await tester.ensureVisible(lanTile);
        expect(lanTile, findsOneWidget);
        expect(find.byKey(const Key('profile_export_snapshot_btn')), findsOneWidget);
        expect(find.byKey(const Key('profile_import_snapshot_btn')), findsOneWidget);

        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('播放队列删除单曲 (removeTrackAt) 与私人 FM 屏蔽黑名单持久化 (blockTrack)',
        () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      final tracks = createSampleTracks(count: 3);
      player.playPlaylist(tracks, startIndex: 0);
      expect(player.playlist.length, 3);
      expect(player.currentTrack?.id, 'reg_track_0');

      // 删除非当前曲目 (index 1): 保持当前曲目不变
      player.removeTrackAt(1);
      expect(player.playlist.map((t) => t.id).toList(), [
        'reg_track_0',
        'reg_track_2',
      ]);
      expect(player.currentTrack?.id, 'reg_track_0');

      // 删除当前播放曲目 (index 0): 自动切入后继曲目
      player.removeTrackAt(0);
      expect(player.playlist.map((t) => t.id).toList(), ['reg_track_2']);
      expect(player.currentTrack?.id, 'reg_track_2');

      // 屏蔽仅剩曲目并验证黑名单持久化与冷重启恢复
      player.blockTrack('reg_track_2');
      expect(player.blockedTrackIds, contains('reg_track_2'));
      expect(player.isTrackBlocked('reg_track_2'), isTrue);
      expect(player.isPlaying, isFalse);
      await Future<void>.delayed(Duration.zero);

      expect(
        StorageService.instance.getBlockedTrackIds(),
        contains('reg_track_2'),
      );

      player.dispose();

      // 模拟冷重启重新创建服务实例验证黑名单持久恢复
      final restartedBackend = InMemoryAudioPlayerBackend();
      final restartedPlayer = AudioPlayerService(backend: restartedBackend);
      addTearDown(restartedPlayer.dispose);
      expect(restartedPlayer.blockedTrackIds, contains('reg_track_2'));
    });
  });

  group('4. 性能减负、图片降采样与桌面弹窗零泄漏验证', () {
    testWidgets(
        'AcousticMeshGlow 在 isPlaying=false 及 TickerMode(enabled: false) 下稳定渲染停帧',
        (tester) async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      // 1. 暂停态 (isPlaying=false) 渲染停帧
      await tester.pumpWidget(
        buildTestApp(
          const Scaffold(
            body: AcousticMeshGlow(
              child: SizedBox(width: 240, height: 240),
            ),
          ),
          player: player,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AcousticMeshGlow), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. 播放在途切为 TickerMode(enabled: false) 停帧不报错
      player.playPlaylist(createSampleTracks(count: 1), startIndex: 0);
      await tester.pumpWidget(
        buildTestApp(
          const Scaffold(
            body: TickerMode(
              enabled: false,
              child: AcousticMeshGlow(
                child: SizedBox(width: 240, height: 240),
              ),
            ),
          ),
          player: player,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
      player.pause();
    });

    testWidgets(
        'MellowImage 在 width: double.infinity, height: 120 约束下安全计算缩放尺寸且零报错',
        (tester) async {
      // 算法单测：无穷大不计算降采样像素，有限高按 DPR 精确计算，超限值受 maxMemCachePx 封顶
      expect(MellowImage.computeCacheDimension(double.infinity, 2.0), isNull);
      expect(MellowImage.computeCacheDimension(120, 2.0), equals(240));
      expect(
        MellowImage.computeCacheDimension(1000, 3.0),
        equals(MellowImage.maxMemCachePx),
      );

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildTestApp(
          const Scaffold(
            body: Column(
              children: [
                SizedBox(
                  width: 320,
                  child: MellowImage(
                    url: 'https://example.com/banner.jpg',
                    width: double.infinity,
                    height: 120,
                  ),
                ),
              ],
            ),
          ),
          player: player,
        ),
      );
      await tester.pump();

      expect(find.byType(MellowImage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'DesktopSongTableView 与文本输入弹窗打开→输入→关闭→再泵帧（零 Controller 泄漏 & 800x600 无溢出）',
        (tester) async {
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);
      final tracks = createSampleTracks(count: 30);

      await tester.pumpWidget(
        buildTestApp(
          Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  ElevatedButton(
                    key: const Key('open_create_playlist_modal_btn'),
                    onPressed: () {
                      showDialog<void>(
                        context: ctx,
                        builder: (_) => const CreatePlaylistModal(),
                      );
                    },
                    child: const Text('打开新建歌单弹窗'),
                  ),
                  Expanded(
                    child: DesktopSongTableView(tracks: tracks),
                  ),
                ],
              ),
            ),
          ),
          player: player,
        ),
      );
      await tester.pumpAndSettle();

      // 800x600 窄桌面下虚拟化歌曲列表渲染正常无溢出
      expect(find.byType(DesktopSongTableView), findsOneWidget);
      expect(find.text('声学回归曲目 1'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 打开弹窗 -> 输入文本 -> 关闭 -> 再泵多帧，确认零 TextEditingController 泄漏
      await tester.tap(find.byKey(const Key('open_create_playlist_modal_btn')));
      await tester.pumpAndSettle();
      expect(find.byType(CreatePlaylistModal), findsOneWidget);

      final inputs = find.byType(TextField);
      expect(inputs, findsNWidgets(2));
      await tester.enterText(inputs.at(0), '深夜声学高保真歌单');
      await tester.enterText(inputs.at(1), '窄屏零泄漏验证');
      await tester.pump();

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      // 销毁后额外泵多帧，若 Controller 存在未销毁或外部监听错乱此处会触发异常
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));

      expect(find.byType(CreatePlaylistModal), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('5. 真机缺陷批次 B 回归（冷启动禁23332、二级页避让灵动岛、软键盘弹窗不裁切、v1.1.10+12 对齐）', () {
    testWidgets('① MobileScaffold 冷启动后 LanSyncService.instance.isServerRunning 为 false（未自动监听 23332）',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await LanSyncService.instance.stopServer();
      expect(LanSyncService.instance.isServerRunning, isFalse);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildTestApp(const MobileScaffold(), player: player),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(LanSyncService.instance.isServerRunning, isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('② 开启悬浮灵动岛并在播放态下压入二级页，AppBar 标题与返回图标严格位于灵动岛 bottom 之下（零遮挡）',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);
      player.playPlaylist(createSampleTracks(count: 2), startIndex: 0);

      await MellowDynamicIslandController.setEnabled(true);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
            ChangeNotifierProvider<EqualizerManager>.value(
              value: EqualizerManager.instance,
            ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            builder: (context, child) {
              return MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  padding: const EdgeInsets.only(top: 36),
                  viewPadding: const EdgeInsets.only(top: 36),
                ),
                child: child!,
              );
            },
            home: const MobileScaffold(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 350));

      // 1. 进入壳内全网搜索二级页
      await tester.tap(find.text('搜索歌曲、歌手、专辑...'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byType(MobileSearchPage), findsOneWidget);
      final islandRectSearch =
          tester.getRect(find.byKey(const Key('dynamic_island_capsule')));
      final searchBackIconRect =
          tester.getRect(find.byIcon(Icons.arrow_back_ios_new_rounded).first);
      final searchTitleRect = tester.getRect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('全网搜索'),
        ),
      );

      expect(searchBackIconRect.top, greaterThan(islandRectSearch.bottom));
      expect(searchTitleRect.top, greaterThan(islandRectSearch.bottom));

      // 2. 返回首页后进入声音电台二级页
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.tap(find.text('声音电台'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byType(MobileRadioPage), findsOneWidget);
      final islandRectRadio =
          tester.getRect(find.byKey(const Key('dynamic_island_capsule')));
      final radioBackIconRect =
          tester.getRect(find.byIcon(Icons.arrow_back_ios_new_rounded).first);
      final radioTitleRect = tester.getRect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.text('声音电台'),
        ),
      );
      expect(radioBackIconRect.top, greaterThan(islandRectRadio.bottom));
      expect(radioTitleRect.top, greaterThan(islandRectRadio.bottom));

      // 3. 返回首页后再进入歌单详情二级页
      await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      await tester.drag(find.byType(ListView).first, const Offset(0, -320));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('云音乐热歌榜 · 甄选精选集'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byType(MobileToplistDetailPage), findsOneWidget);
      final islandRectDetail =
          tester.getRect(find.byKey(const Key('dynamic_island_capsule')));
      final detailAppBar = find.descendant(
        of: find.byType(MobileToplistDetailPage),
        matching: find.byType(AppBar),
      );
      final detailBackIconRect = tester.getRect(
        find.descendant(
          of: detailAppBar,
          matching: find.byIcon(Icons.arrow_back_ios_new_rounded),
        ),
      );
      final detailTitleRect = tester.getRect(
        find.descendant(
          of: detailAppBar,
          matching: find.byType(Text),
        ).first,
      );

      expect(detailBackIconRect.top, greaterThan(islandRectDetail.bottom));
      expect(detailTitleRect.top, greaterThan(islandRectDetail.bottom));
      expect(tester.takeException(), isNull);

      player.pause();
    });

    testWidgets('③ 软键盘弹出 (360×780, viewInsets.bottom=320) 下 CreatePlaylistModal 与 WebDavConfigModal 标题/输入框/按钮全部位于 [0, 460] 可点击',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      Widget buildKeyboardApp(Widget home) {
        return MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
            ChangeNotifierProvider<EqualizerManager>.value(
              value: EqualizerManager.instance,
            ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            builder: (_, child) => MediaQuery(
              data: const MediaQueryData(
                size: Size(360, 780),
                viewInsets: EdgeInsets.only(bottom: 320),
              ),
              child: child!,
            ),
            home: home,
          ),
        );
      }

      // 1. CreatePlaylistModal 验证（带 initialTrack 的最严苛紧凑场景）
      final sampleTrack = createSampleTracks(count: 1).first;
      await tester.pumpWidget(
        buildKeyboardApp(
          Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  key: const Key('open_create_kb_btn'),
                  onPressed: () => showDialog<void>(
                    context: ctx,
                    builder: (_) => CreatePlaylistModal(initialTrack: sampleTrack),
                  ),
                  child: const Text('打开'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open_create_kb_btn')));
      await tester.pumpAndSettle();

      expect(find.byType(CreatePlaylistModal), findsOneWidget);
      expect(tester.takeException(), isNull);

      final titleRect = tester.getRect(find.text('新建自建歌单'));
      final fields = find.byType(TextField);
      expect(fields, findsNWidgets(2));
      final nameFieldRect = tester.getRect(fields.at(0));
      final descFieldRect = tester.getRect(fields.at(1));
      final cancelBtnRect = tester.getRect(find.text('取消'));
      final createBtnRect = tester.getRect(find.text('立即创建'));

      for (final rect in [
        titleRect,
        nameFieldRect,
        descFieldRect,
        cancelBtnRect,
        createBtnRect,
      ]) {
        expect(rect.top, greaterThanOrEqualTo(0.0));
        expect(rect.bottom, lessThanOrEqualTo(460.0));
      }

      // 验证键盘开启态下可直接输入并点击“立即创建”提交成功
      await tester.enterText(fields.at(0), '软键盘可见区测试歌单');
      await tester.tap(find.text('立即创建'));
      await tester.pumpAndSettle();
      expect(find.byType(CreatePlaylistModal), findsNothing);
      expect(
        player.importedPlaylists.any((pl) => pl.title == '软键盘可见区测试歌单'),
        isTrue,
      );

      // 2. WebDavConfigModal 验证：长表单下粘性头尾确保标题与保存/取消按钮始终命中 [0, 460]
      await tester.pumpWidget(
        buildKeyboardApp(
          Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  key: const Key('open_webdav_kb_btn'),
                  onPressed: () => showDialog<void>(
                    context: ctx,
                    builder: (_) => const WebDavConfigModal(),
                  ),
                  child: const Text('打开WebDAV'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open_webdav_kb_btn')));
      await tester.pumpAndSettle();

      expect(find.byType(WebDavConfigModal), findsOneWidget);
      expect(tester.takeException(), isNull);

      for (final finder in [
        find.text('配置 WebDAV 私有云盘'),
        find.text('取消'),
        find.text('保存配置'),
      ]) {
        final rect = tester.getRect(finder);
        expect(rect.top, greaterThanOrEqualTo(0.0));
        expect(rect.bottom, lessThanOrEqualTo(460.0));
      }

      // 关闭 WebDavConfigModal 并依次校验其它输入弹窗
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      Future<void> verifyInputModal(
        Widget modal,
        List<String> expectedVisibleTexts,
        String closeLabel,
      ) async {
        await tester.pumpWidget(
          buildKeyboardApp(
            Scaffold(
              body: Builder(
                builder: (ctx) => Center(
                  child: ElevatedButton(
                    onPressed: () => showDialog<void>(
                      context: ctx,
                      builder: (_) => modal,
                    ),
                    child: const Text('弹出弹窗'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('弹出弹窗'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        for (final label in expectedVisibleTexts) {
          final rect = tester.getRect(find.text(label).first);
          expect(rect.top, greaterThanOrEqualTo(0.0), reason: '$label top < 0');
          expect(rect.bottom, lessThanOrEqualTo(460.0), reason: '$label bottom > 460');
        }
        await tester.tap(find.text(closeLabel).first);
        await tester.pumpAndSettle();
      }

      await verifyInputModal(
        RenamePlaylistModal(
          playlist: ImportedPlaylist(
            id: 'test_pl_rename',
            title: '原歌单',
            coverUrl: '',
            description: '描述',
            trackCount: 0,
            tracks: const [],
          ),
        ),
        ['编辑歌单信息', '取消', '保存修改'],
        '取消',
      );

      await verifyInputModal(
        const LocalScanDirectoryModal(),
        ['扫描本地音频目录', '取消', '开始扫描'],
        '取消',
      );

      await verifyInputModal(
        const ImportScriptSourceModal(),
        ['导入外部自定义音源脚本', '取消', '确认导入并挂载'],
        '取消',
      );

      await verifyInputModal(
        const ImportSnapshotModal(),
        ['导入离线曲库快照', '取消', '解析并合并'],
        '取消',
      );

      await verifyInputModal(
        const LanPairingModal(),
        ['局域网近场直连配对', '关闭', '立即无线投送'],
        '关闭',
      );
    });

    test('④ VersionCheckService.instance 默认版本对齐 1.1.10+12 且 EqualizerManager 无误伤', () {
      expect(identical(VersionCheckService.instance, VersionCheckService()), isTrue);
      expect(VersionCheckService.instance.currentVersionName, '1.1.10');
      expect(VersionCheckService.instance.currentVersionCode, 12);
      expect(EqualizerManager.instance.activeDspEngineName, isNotEmpty);
    });
  });
}
