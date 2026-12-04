import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/navigation/desktop_scaffold.dart';
import 'package:mellow_music/views/mobile/mobile_pages.dart';

void main() {
  group('批次 3 歌单广场与播客电台真实化专项验收套件', () {
    late ThemeProvider themeProvider;
    late AudioPlayerService audioPlayerService;
    late EqualizerManager equalizerManager;
    late NeteaseMusicService prevNetease;
    late ItunesMusicService prevItunes;
    late bool prevKuwo;

    setUpAll(() {
      OnlineMusicService.mockTopPlaylistsFetcher = ({cat = '全部', offset = 0, limit = 30}) async {
        if (cat == '古风雅乐') {
          return [
            SquarePlaylist(
              id: 'mock-gu-feng',
              title: '空山新雨 · 禅意清音集',
              desc: '一曲琴瑟一处禅',
              tag: '古风雅乐',
              coverUrl: '',
              playCount: '88.5万',
              tracks: [
                Track(id: 'gf-1', title: '云水禅心', artist: '禅意乐团', album: '空山新雨', duration: const Duration(minutes: 3), source: 'offline', coverUrl: ''),
                Track(id: 'gf-2', title: '高山流水', artist: '国乐大师', album: '空山新雨', duration: const Duration(minutes: 3), source: 'offline', coverUrl: ''),
                Track(id: 'gf-3', title: '渔舟唱晚', artist: '筝鸣', album: '空山新雨', duration: const Duration(minutes: 3), source: 'offline', coverUrl: ''),
              ],
            ),
          ];
        }
        return [
          SquarePlaylist(
            id: 'mock-hua-yu',
            title: '华语经典流行金曲堂',
            desc: '经典回响',
            tag: '华语流行',
            coverUrl: '',
            playCount: '184.2万',
            tracks: mockJayChouTracks,
          ),
          SquarePlaylist(
            id: 'mock-rock',
            title: '不朽摇滚 · 岁月沉思录',
            desc: '热血不熄',
            tag: '摇滚',
            coverUrl: '',
            playCount: '52.3万',
            tracks: mockBoYuanTracks,
          ),
        ];
      };
    });

    tearDownAll(() {
      OnlineMusicService.mockTopPlaylistsFetcher = null;
    });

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
          if (request.url.path.contains('/lyric')) {
            return http.Response.bytes(
              utf8.encode(jsonEncode({'lrc': {'lyric': ''}})),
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
                    'id': 1430224862,
                    'url': 'https://music.126.net/mock/radio.mp3',
                    'br': 320000,
                    'code': 200,
                    'type': 'mp3',
                  }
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

      themeProvider = ThemeProvider();
      audioPlayerService = AudioPlayerService();
      equalizerManager = EqualizerManager();
    });

    tearDown(() {
      audioPlayerService.pause();
      audioPlayerService.dispose();
      equalizerManager.dispose();
      OnlineMusicService.neteaseService = prevNetease;
      OnlineMusicService.itunesService = prevItunes;
      OnlineMusicService.enableKuwoSearch = prevKuwo;
      OnlineMusicService.clearUrlCache();
    });

    Widget buildDesktopApp() {
      return MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>.value(value: themeProvider),
          ChangeNotifierProvider<AudioPlayerService>.value(value: audioPlayerService),
          ChangeNotifierProvider<EqualizerManager>.value(value: equalizerManager),
        ],
        child: const MaterialApp(
          home: DesktopScaffold(),
        ),
      );
    }

    testWidgets('BATCH3-PLAYLIST-SQUARE: 歌单广场分类标签联动筛选与整单播放闭环', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(buildDesktopApp());
      await tester.pump(const Duration(milliseconds: 300));

      // 切换至“歌单广场”
      final playlistSquareNav = find.text('歌单广场');
      await tester.tap(playlistSquareNav);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 1. 验证默认展示精选推荐歌单（包含华语经典流行金曲堂、不朽摇滚等）
      expect(find.text('歌单广场'), findsWidgets);
      expect(find.text('华语经典流行金曲堂'), findsOneWidget);
      expect(find.text('不朽摇滚 · 岁月沉思录'), findsOneWidget);

      // 2. 点击分类标签“古风雅乐”，验证列表筛选联动生效
      final guFengTag = find.text('古风雅乐');
      await tester.tap(guFengTag);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // 验证展示古风歌单，不展示摇滚歌单
      expect(find.text('空山新雨 · 禅意清音集'), findsOneWidget);
      expect(find.text('不朽摇滚 · 岁月沉思录'), findsNothing);

      // 3. 点击该歌单卡片，验证进入全屏详情页并点击播放全部触发整单播放
      await tester.tap(find.text('空山新雨 · 禅意清音集'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('返回歌单广场'), findsOneWidget);
      final playAllBtn = find.textContaining('播放全部');
      expect(playAllBtn, findsOneWidget);
      await tester.tap(playAllBtn);
      await tester.pump(const Duration(milliseconds: 100));

      expect(audioPlayerService.isPlaying, isTrue);
      // 队列包含该歌单曲目
      expect(audioPlayerService.playlist.length, greaterThanOrEqualTo(3));

      audioPlayerService.pause();
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('BATCH3-PODCAST: 声音电台专区点击点播专属电台音频节目与真实解说歌词', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(buildDesktopApp());
      await tester.pump(const Duration(milliseconds: 300));

      // 切换至“声音电台”
      final podcastNav = find.text('声音电台');
      await tester.tap(podcastNav);
      await tester.pump(const Duration(milliseconds: 300));

      // 1. 验证真实网易云电台前 4 档节目存在
      expect(find.text('静谧夜读 · 深夜伴奏钢琴'), findsOneWidget);
      expect(find.text('助眠白噪音与纯净雨声'), findsOneWidget);
      expect(find.text('夜色钢琴 · 时光随想'), findsOneWidget);
      expect(find.text('深度专注 · 微电流合成器'), findsOneWidget);

      // 2. 点击“助眠白噪音与纯净雨声”，验证播放的是真实绑定网易云白噪音曲目
      await tester.tap(find.text('助眠白噪音与纯净雨声'));
      await tester.pump(const Duration(milliseconds: 100));

      expect(audioPlayerService.isPlaying, isTrue);
      expect(audioPlayerService.currentTrack?.title, equals('雨声（白噪音助眠）'));
      expect(audioPlayerService.currentTrack?.artist, equals('迷幻森林'));
      // 已彻底清除预设假歌词，等待在线通道真实解析而非预置伪造说明
      expect(audioPlayerService.currentTrack?.lyrics.isEmpty, isTrue);

      audioPlayerService.pause();
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('BATCH3-HONEST-TEXT: 我喜欢的音乐诚实展示本地安全持久化存储，无虚假云端宣传', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(buildDesktopApp());
      await tester.pump(const Duration(milliseconds: 300));

      // 切换至“我喜欢的音乐”
      final favNav = find.text('我喜欢的音乐');
      await tester.tap(favNav);
      await tester.pump(const Duration(milliseconds: 300));

      // 验证诚实标注本地持久化存储
      expect(find.textContaining('本地安全持久化存储'), findsOneWidget);
      // 绝不包含“实时云端同步”虚假宣传
      expect(find.textContaining('实时云端同步'), findsNothing);
    });

    testWidgets('BATCH3-MOBILE-RADIO: 移动端声音电台二级页真实音频点播验证', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: themeProvider),
            ChangeNotifierProvider<AudioPlayerService>.value(value: audioPlayerService),
          ],
          child: MaterialApp(
            home: MobileRadioPage(onBack: () {}),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // 验证移动端显示真实网易云电台节目与听众数
      expect(find.text('静谧夜读 · 深夜伴奏钢琴'), findsOneWidget);
      expect(find.text('24.8万在听'), findsOneWidget);

      // 点击播放静谧夜读 · 深夜伴奏钢琴
      await tester.tap(find.text('静谧夜读 · 深夜伴奏钢琴'));
      await tester.pump(const Duration(milliseconds: 100));

      expect(audioPlayerService.isPlaying, isTrue);
      expect(audioPlayerService.currentTrack?.title, equals('轻音乐钢琴｜夜灯'));

      audioPlayerService.pause();
      await tester.pump(const Duration(milliseconds: 100));
    });
  });
}
