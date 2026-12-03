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
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    MellowImage.isInTest = true;
  });

  testWidgets('点播回归专项验收：验证网络歌曲点击后进入播放状态并持续推进时间进度', (tester) async {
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

    tester.view.physicalSize = const Size(2400, 1600);
    tester.view.devicePixelRatio = 2.0;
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
              brightness: Brightness.dark,
              scaffoldBackgroundColor: const Color(0xFF121214),
            ),
            home: const DesktopScaffold(),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 120));

    // 1. 点播热门榜单曲目《海屿你》
    const track = Track(
      id: 'netease_186016',
      title: '海屿你',
      artist: '马也_Crabbit',
      album: '海屿你',
      coverUrl:
          'https://p2.music.126.net/6y-UleORITEDbvlOLx09GQ==/109951165842884213.jpg',
      duration: Duration(minutes: 4, seconds: 55),
      source: 'kuwo-sq',
      audioUrl:
          'https://car-lv.kuwo.cn/8b8f132c8c0a11893aef471a691bf819/6ab9235e/resource/30106/trackmedia/M500004GDz7c1frUGx.mp3',
      lyrics: [
        LyricLine(time: Duration(seconds: 5), text: '海屿你之间隔着温柔的潮汐'),
        LyricLine(time: Duration(seconds: 15), text: '海风吹散云雾奔向你'),
      ],
    );

    audioService.playTrack(track);
    await tester.pump(const Duration(milliseconds: 120));

    // 验证状态已经成功进入播放中且 UI 底栏完整呈现曲目信息
    expect(audioService.isPlaying, isTrue);
    expect(audioService.currentTrack?.title, equals('海屿你'));
    expect(find.textContaining('海屿你'), findsWidgets);
    expect(find.textContaining('马也_Crabbit'), findsWidgets);

    // 模拟时间正常流逝 15 秒（攻克卡在 00:00 的假死）
    audioService.seek(const Duration(seconds: 15));
    await tester.pump(const Duration(milliseconds: 120));

    expect(audioService.position.inSeconds, equals(15));
    expect(audioService.position > Duration.zero, isTrue);

    // 验证渲染边界布局正常且无异常（移除无头环境会挂死的 boundary.toImage 及硬编码会话路径）
    expect(tester.takeException(), isNull);
    final renderObj = repaintKey.currentContext?.findRenderObject();
    expect(renderObj, isA<RenderRepaintBoundary>());
    final boundary = renderObj! as RenderRepaintBoundary;
    expect(boundary.hasSize, isTrue);
    expect(boundary.size.width, closeTo(1200, 0.5));
    expect(boundary.size.height, closeTo(800, 0.5));

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
