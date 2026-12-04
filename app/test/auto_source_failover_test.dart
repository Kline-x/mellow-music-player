import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';

class _ControllableTestBackend extends InMemoryAudioPlayerBackend {
  final Set<String> failingUrlSubstrings;
  final List<String> playedUrls = [];

  _ControllableTestBackend({this.failingUrlSubstrings = const {}});

  @override
  Future<void> play(String sourceUrl, {Map<String, String>? headers}) async {
    playedUrls.add(sourceUrl);
    for (final bad in failingUrlSubstrings) {
      if (sourceUrl.contains(bad)) {
        throw Exception('模拟音频流不可播 (403/解码失败): $sourceUrl');
      }
    }
    await super.play(sourceUrl, headers: headers);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    OnlineMusicService.clearUrlCache();
  });

  group('自动防 30 秒试听与播放失败逐源故障转移测试', () {
    test('自带 30s 试听链接（isPreview / mzstatic）起播时强制优先换取完整全曲', () async {
      final backend = _ControllableTestBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      int resolverCalls = 0;
      player.streamResolverOverride = (
        track, {
        bool forceRefresh = false,
        cancelToken,
        Set<String>? excludedSources,
      }) async {
        resolverCalls++;
        return const ResolvedAudioStream(
          url: 'https://cdn.example.com/full_song_flac.flac',
          actualSource: 'lx_xinghai',
          actualQuality: AudioQuality.flac,
          isPreview: false,
        );
      };

      const previewTrack = Track(
        id: 'itunes_preview_001',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        duration: Duration(minutes: 4, seconds: 29),
        coverUrl: '',
        audioUrl: 'https://audio-ssl.itunes.apple.com/itunes-assets/preview30.m4a',
        source: 'itunes-preview',
        isPreview: true,
      );

      player.playTrack(previewTrack);
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(resolverCalls, greaterThanOrEqualTo(1));
      expect(backend.playedUrls, contains('https://cdn.example.com/full_song_flac.flac'));
      expect(backend.playedUrls.any((u) => u.contains('preview30.m4a')), isFalse);
      expect(player.currentTrack?.source, 'lx_xinghai');
      expect(player.currentTrack?.isPreview, isFalse);
    });

    test('首个解析音源底层播放抛错时，自动拉黑坏源并逐源切换至下一可用源成功起播', () async {
      final backend = _ControllableTestBackend(
        failingUrlSubstrings: {'bad-kuwo-403.mp3', 'bad-xinghai-403.mp3'},
      );
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final seenExclusions = <Set<String>>[];
      player.streamResolverOverride = (
        track, {
        bool forceRefresh = false,
        cancelToken,
        Set<String>? excludedSources,
      }) async {
        final ex = (excludedSources ?? const <String>{}).toSet();
        seenExclusions.add(ex);
        if (!ex.contains('kuwo-sq')) {
          return const ResolvedAudioStream(
            url: 'https://cdn.example.com/bad-kuwo-403.mp3',
            actualSource: 'kuwo-sq',
            actualQuality: AudioQuality.k320k,
          );
        }
        if (!ex.contains('lx_xinghai')) {
          return const ResolvedAudioStream(
            url: 'https://cdn.example.com/bad-xinghai-403.mp3',
            actualSource: 'lx_xinghai',
            actualQuality: AudioQuality.flac,
          );
        }
        return const ResolvedAudioStream(
          url: 'https://cdn.example.com/good-qq-flac.flac',
          actualSource: 'qq-online',
          actualQuality: AudioQuality.flac,
        );
      };

      const t1 = Track(
        id: 'kw_1090336',
        title: '天龙八部之宿敌',
        artist: '许嵩',
        album: '天龙八部之宿敌',
        duration: Duration(minutes: 4, seconds: 23),
        coverUrl: '',
        source: 'kuwo-sq',
      );
      const t2 = Track(
        id: 'kw_next',
        title: '庐州月',
        artist: '许嵩',
        album: '寻雾启示',
        duration: Duration(minutes: 4, seconds: 15),
        coverUrl: '',
        source: 'kuwo-sq',
      );

      player.playPlaylist([t1, t2], startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(backend.playedUrls, [
        'https://cdn.example.com/bad-kuwo-403.mp3',
        'https://cdn.example.com/bad-xinghai-403.mp3',
        'https://cdn.example.com/good-qq-flac.flac',
      ]);
      expect(seenExclusions.length, 3);
      expect(seenExclusions[1], contains('kuwo-sq'));
      expect(seenExclusions[2], containsAll(['kuwo-sq', 'lx_xinghai']));
      expect(player.currentTrack?.id, 'kw_1090336'); // 未误跳至下一首
      expect(player.currentTrack?.source, 'qq-online');
      expect(player.isPlaying, isTrue);
    });

    test('隐式 30 秒截断试听自动触发拉黑当前源并切换完整版，且不误杀正常短曲', () async {
      final backend = _ControllableTestBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      Set<String>? capturedExcluded;
      player.streamResolverOverride = (
        track, {
        bool forceRefresh = false,
        cancelToken,
        Set<String>? excludedSources,
      }) async {
        final ex = (excludedSources ?? const <String>{}).toSet();
        if (ex.isEmpty) {
          return const ResolvedAudioStream(
            url: 'https://cdn.example.com/netease_unmarked_30s.mp3',
            actualSource: 'netease-online',
            actualQuality: AudioQuality.k128k,
            isPreview: false,
          );
        }
        capturedExcluded = ex;
        return const ResolvedAudioStream(
          url: 'https://cdn.example.com/xinghai_full_4m23s.flac',
          actualSource: 'lx_xinghai',
          actualQuality: AudioQuality.flac,
          isPreview: false,
        );
      };

      const fullTrack = Track(
        id: 'ne_167876',
        title: '天龙八部之宿敌',
        artist: '许嵩',
        album: '天龙八部之宿敌',
        duration: Duration(minutes: 4, seconds: 23),
        coverUrl: '',
        source: 'netease-online',
      );

      player.playTrack(fullTrack);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(player.currentTrack?.source, 'netease-online');

      // 模拟底层解码发现该直链实际总时长只有 30 秒
      final recovered = await player.maybeRecoverTruncatedPreview(
        const Duration(seconds: 30),
      );
      expect(recovered, isTrue);
      expect(capturedExcluded, containsAll(['netease-online', 'itunes-preview']));
      expect(player.currentTrack?.source, 'lx_xinghai');
      expect(
        backend.playedUrls.last,
        'https://cdn.example.com/xinghai_full_4m23s.flac',
      );

      // 正常短曲（元数据仅 40s，实测 38s）绝不应误判为试听片段
      const shortInterlude = Track(
        id: 'ne_short_001',
        title: '序曲 Intro',
        artist: '纯音乐',
        album: '专辑',
        duration: Duration(seconds: 40),
        coverUrl: '',
        source: 'netease-online',
      );
      player.playTrack(shortInterlude);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final falseAlarm = await player.maybeRecoverTruncatedPreview(
        const Duration(seconds: 38),
      );
      expect(falseAlarm, isFalse);
    });
  });
}
