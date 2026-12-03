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
import 'package:mellow_music/navigation/mobile_scaffold.dart';
import 'package:mellow_music/core/sync/lan_sync_service.dart';

void main() {
  setUpAll(() {
    MellowImage.isInTest = true;
  });

  testWidgets('桌面端与移动端全量端到端渲染布局与交互闭环验收套件 (Desktop 1200x800 & Mobile 390x844)',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    final repaintKey = GlobalKey();
    final themeProvider = ThemeProvider();
    final audioService = AudioPlayerService();
    final equalizerManager = EqualizerManager.instance;
    addTearDown(() async {
      audioService.pause();
      audioService.clearPlaybackNotice();
      audioService.dispose();
      await LanSyncService.instance.stopServer();
      LanSyncService.instance.client.dispose();
    });

    // 注入标准播放曲目（替换在线死链与短词，确保离线测试确定性秒过）
    final currentTrack = mockPresetTracks.first.copyWith(
      audioUrl: 'https://example.com/mock_yunshuichanxin.mp3',
      lyrics: const [
        LyricLine(time: Duration(seconds: 1), text: '云水禅心 - 巫娜'),
        LyricLine(time: Duration(seconds: 12), text: '古筝幽弦，流水静淌'),
      ],
    );
    audioService.playTrack(currentTrack);
    audioService.seek(const Duration(seconds: 28));
    audioService.toggleFavorite(currentTrack.id);

    // 设定桌面视口 1200 x 800 逻辑像素 (物理像素 2400 x 1600 @2x)
    tester.view.physicalSize = const Size(2400, 1600);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Widget buildApp({required Widget home}) {
      return MultiProvider(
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
              brightness:
                  themeProvider.isDarkMode ? Brightness.dark : Brightness.light,
              scaffoldBackgroundColor: themeProvider.canvasColor,
            ),
            home: home,
          ),
        ),
      );
    }

    // 无头环境下验证布局边界与渲染状态，替代会挂死引擎的 boundary.toImage()
    void verifyViewportLayout(
      String stepName, {
      required Size expectedLogicalSize,
      Finder? expectedFinder,
    }) {
      expect(tester.takeException(), isNull, reason: '$stepName 不应发生异常');
      final renderObj = repaintKey.currentContext?.findRenderObject();
      expect(
        renderObj,
        isA<RenderRepaintBoundary>(),
        reason: '$stepName 根渲染边界应存在',
      );
      final boundary = renderObj! as RenderRepaintBoundary;
      expect(boundary.hasSize, isTrue, reason: '$stepName 应已完成布局');
      expect(boundary.size.width, closeTo(expectedLogicalSize.width, 0.5));
      expect(boundary.size.height, closeTo(expectedLogicalSize.height, 0.5));
      if (expectedFinder != null) {
        expect(expectedFinder, findsWidgets, reason: '$stepName 关键元素缺失');
      }
    }

    Future<void> clickSidebarItem(String label) async {
      final itemFinder = find.text(label);
      if (itemFinder.evaluate().isEmpty) {
        final scrollableFinder = find.byType(Scrollable).first;
        try {
          await tester.scrollUntilVisible(
            itemFinder,
            300.0,
            scrollable: scrollableFinder,
          );
        } catch (_) {
          try {
            await tester.scrollUntilVisible(
              itemFinder,
              -300.0,
              scrollable: scrollableFinder,
            );
          } catch (_) {}
        }
      }
      await tester.ensureVisible(itemFinder.first);
      await tester.pump();
      await tester.tap(itemFinder.first);
      await tester.pump(const Duration(milliseconds: 50));
    }

    // -------------------------------------------------------------------------
    // 1. 桌面端浅色全视图走查
    // -------------------------------------------------------------------------
    const desktopSize = Size(1200, 800);
    await tester.pumpWidget(buildApp(home: const DesktopScaffold()));
    await tester.pump(const Duration(milliseconds: 120));
    verifyViewportLayout(
      '桌面发现音乐',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('发现音乐'),
    );

    // 2. 全网搜索
    await clickSidebarItem('全网搜索');
    verifyViewportLayout(
      '桌面全网搜索',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.byType(TextField),
    );

    // 3. 歌单广场
    await clickSidebarItem('歌单广场');
    verifyViewportLayout(
      '桌面歌单广场',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('歌单广场'),
    );

    // 4. 巅峰榜单
    await clickSidebarItem('巅峰榜单');
    verifyViewportLayout(
      '桌面巅峰榜单',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('巅峰榜单'),
    );

    // 5. 热门歌手
    await clickSidebarItem('热门歌手');
    verifyViewportLayout(
      '桌面热门歌手',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('热门歌手'),
    );

    // 6. 声音电台
    await clickSidebarItem('声音电台');
    verifyViewportLayout(
      '桌面声音电台',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('声音电台'),
    );

    // 7. 我喜欢的音乐
    await clickSidebarItem('我喜欢的音乐');
    verifyViewportLayout(
      '桌面我喜欢的音乐',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('我喜欢的音乐'),
    );

    // 8. 本地与下载
    await clickSidebarItem('本地与下载');
    verifyViewportLayout(
      '桌面本地与下载',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('本地与下载'),
    );

    // 9. 播放历史
    await clickSidebarItem('播放历史');
    verifyViewportLayout(
      '桌面播放历史',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('播放历史'),
    );

    // 10. 多端同步中心
    await clickSidebarItem('多端同步中心');
    verifyViewportLayout(
      '桌面多端同步中心',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('多端同步中心'),
    );

    // 11. LX 音源管理
    await clickSidebarItem('LX 音源管理');
    verifyViewportLayout(
      '桌面 LX 音源管理',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('LX 音源管理'),
    );

    // 12. 个性化设置 (浅色)
    await clickSidebarItem('个性化设置');
    verifyViewportLayout(
      '桌面个性化设置浅色',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('个性化设置'),
    );

    // 13. 巨幕全屏歌词
    await tester.tap(find.byIcon(Icons.lyrics_rounded));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout(
      '桌面全屏歌词',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.byIcon(Icons.fullscreen_exit_rounded),
    );

    // 退出全屏歌词
    await tester.tap(find.byIcon(Icons.fullscreen_exit_rounded));
    await tester.pump(const Duration(milliseconds: 100));

    // 14. 弹窗与抽屉: 均衡器 EQ
    await tester.tap(find.byIcon(Icons.tune_rounded).last);
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout('桌面 EQ 弹窗', expectedLogicalSize: desktopSize);
    await tester.tapAt(const Offset(50, 50));
    await tester.pump(const Duration(milliseconds: 100));

    // 15. 弹窗: 睡眠定时器
    await tester.tap(find.byIcon(Icons.hourglass_bottom_rounded));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout('桌面睡眠定时器弹窗', expectedLogicalSize: desktopSize);
    await tester.tapAt(const Offset(50, 50));
    await tester.pump(const Duration(milliseconds: 100));

    // 16. 抽屉: 播放队列
    await tester.tap(find.byIcon(Icons.queue_music_rounded).last);
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout('桌面播放队列抽屉', expectedLogicalSize: desktopSize);
    await tester.tap(find.byIcon(Icons.queue_music_rounded).last);
    await tester.pump(const Duration(milliseconds: 100));

    // 17. 切换深色模式
    themeProvider.toggleTheme();
    await tester.pump(const Duration(milliseconds: 80));
    await clickSidebarItem('发现音乐');
    verifyViewportLayout(
      '桌面发现音乐深色',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('发现音乐'),
    );

    await clickSidebarItem('个性化设置');
    verifyViewportLayout(
      '桌面个性化设置深色',
      expectedLogicalSize: desktopSize,
      expectedFinder: find.text('个性化设置'),
    );

    // 恢复浅色
    themeProvider.toggleTheme();
    await tester.pump(const Duration(milliseconds: 80));

    // -------------------------------------------------------------------------
    // 2. 移动端原生全景走查 (逻辑尺寸 390 x 844, 物理像素 780 x 1688 @2x)
    // -------------------------------------------------------------------------
    const mobileSize = Size(390, 844);
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2.0;

    await tester.pumpWidget(buildApp(home: const MobileScaffold()));
    await tester.pump(const Duration(milliseconds: 120));
    verifyViewportLayout(
      '移动端首页发现',
      expectedLogicalSize: mobileSize,
      expectedFinder: find.text('每日推荐'),
    );

    // 移动端每日推荐二级页
    await tester.tap(find.text('每日推荐'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout(
      '移动端每日推荐',
      expectedLogicalSize: mobileSize,
      expectedFinder: find.byIcon(Icons.arrow_back_ios_new_rounded),
    );
    await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
    await tester.pump(const Duration(milliseconds: 100));

    // 移动端热门歌手
    await tester.tap(find.text('热门歌手'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout(
      '移动端热门歌手',
      expectedLogicalSize: mobileSize,
      expectedFinder: find.byIcon(Icons.arrow_back_ios_new_rounded),
    );
    await tester.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
    await tester.pump(const Duration(milliseconds: 100));

    // 移动端探索 / 搜索
    await tester.tap(find.text('探索'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout('移动端探索', expectedLogicalSize: mobileSize);

    // 移动端资料库
    await tester.tap(find.text('资料库'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout('移动端资料库', expectedLogicalSize: mobileSize);

    // 移动端深色模式
    themeProvider.toggleTheme();
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('发现'));
    await tester.pump(const Duration(milliseconds: 100));
    verifyViewportLayout('移动端深色首页', expectedLogicalSize: mobileSize);

    // 清理 widget 树（服务端及音频释放由 addTearDown 兜底执行）
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
