import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/navigation/desktop_scaffold.dart';

void main() {
  setUpAll(() {
    MellowImage.isInTest = true;
  });

  testWidgets('批量验证桌面端所有关键页面的渲染布局与导航切换闭环', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    final repaintKey = GlobalKey();
    final themeProvider = ThemeProvider();
    final audioService = AudioPlayerService();
    final equalizerManager = EqualizerManager.instance;
    addTearDown(() {
      audioService.pause();
      audioService.clearPlaybackNotice();
      audioService.dispose();
    });

    // 注入模拟音轨以展示播放状态（带完整测试直链与歌词避免触发外网拉取）
    const mockTrack = Track(
      id: 'mock_1',
      title: '青花瓷 · 经典中国风',
      artist: '周杰伦',
      album: '我很忙',
      duration: Duration(seconds: 239),
      coverUrl:
          'https://images.unsplash.com/photo-1518709268805-4e9042af9f23?w=500&q=80',
      source: 'lx_aggregate',
      audioUrl: 'https://example.com/mock_qinghuaci.mp3',
      lyrics: [
        LyricLine(time: Duration(seconds: 5), text: '素胚勾勒出青花笔锋浓转淡'),
        LyricLine(time: Duration(seconds: 12), text: '瓶身描绘的牡丹一如你初妆'),
      ],
    );
    audioService.playTrack(mockTrack);

    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>.value(value: themeProvider),
          ChangeNotifierProvider<AudioPlayerService>.value(value: audioService),
          ChangeNotifierProvider<EqualizerManager>.value(
            value: equalizerManager,
          ),
        ],
        child: RepaintBoundary(
          key: repaintKey,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(
              brightness: Brightness.light,
              scaffoldBackgroundColor: themeProvider.canvasColor,
            ),
            home: const DesktopScaffold(),
          ),
        ),
      ),
    );

    await tester.pump(const Duration(milliseconds: 120));

    // 在无头环境下校验 RenderRepaintBoundary 布局尺寸与页面特征节点，严禁调用会挂死引擎的 boundary.toImage()
    void verifyPageRendered(String stepName, Finder expectedFinder) {
      expect(tester.takeException(), isNull, reason: '$stepName 不应抛出未捕获异常');
      final renderObj = repaintKey.currentContext?.findRenderObject();
      expect(
        renderObj,
        isA<RenderRepaintBoundary>(),
        reason: '$stepName 根渲染边界应存在',
      );
      final boundary = renderObj! as RenderRepaintBoundary;
      expect(boundary.hasSize, isTrue, reason: '$stepName 应已完成布局');
      expect(boundary.size.width, closeTo(1200, 0.1));
      expect(boundary.size.height, closeTo(800, 0.1));
      expect(expectedFinder, findsWidgets, reason: '$stepName 应渲染目标视图内容');
    }

    // 1. 发现音乐 (Discover)
    verifyPageRendered('发现音乐', find.text('发现音乐'));

    // 2. 点击全网搜索 (Search)
    await tester.tap(find.text('全网搜索'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyPageRendered('全网搜索', find.byType(TextField));

    // 3. 点击歌单广场 (Playlists)
    await tester.tap(find.text('歌单广场'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyPageRendered('歌单广场', find.text('歌单广场'));

    // 4. 点击巅峰榜单 (Toplist)
    await tester.tap(find.text('巅峰榜单'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyPageRendered('巅峰榜单', find.text('巅峰榜单'));

    // 5. 点击热门歌手 (Artists)
    await tester.tap(find.text('热门歌手'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyPageRendered('热门歌手', find.text('热门歌手'));

    // 6. 点击我喜欢的音乐 (Favorites)
    await tester.tap(find.text('我喜欢的音乐'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyPageRendered('我喜欢的音乐', find.text('我喜欢的音乐'));

    // 7. 点击 LX 音源管理 (Sources)
    await tester.tap(find.text('LX 音源管理'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyPageRendered('LX 音源管理', find.text('LX 音源管理'));

    // 8. 滚动侧栏并点击个性化设置 (Settings)
    final settingsFinder = find.text('个性化设置');
    if (settingsFinder.evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        settingsFinder,
        300.0,
        scrollable: find.byType(Scrollable).first,
      );
    }
    await tester.ensureVisible(settingsFinder.first);
    await tester.pump();
    await tester.tap(settingsFinder.first);
    await tester.pump(const Duration(milliseconds: 50));
    verifyPageRendered('个性化设置', find.text('个性化设置'));

    // 9. 展开巨幕全屏歌词 (Lyrics)
    await tester.tap(find.byTooltip('展开巨幕全屏歌词 (L)'));
    await tester.pump(const Duration(milliseconds: 120));
    verifyPageRendered(
      '巨幕全屏歌词',
      find.byIcon(Icons.fullscreen_exit_rounded),
    );
    expect(find.text('青花瓷 · 经典中国风'), findsWidgets);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
