import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/storage/sharded_file_store.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/design_system/tokens.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('P0-02 冷重启与本地真实持久化回归套件 (Persistence Restart Test)', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
    });

    test('主题、强调色与光晕浓度在冷重启后 100% 完整留存', () async {
      final theme1 = ThemeProvider();
      expect(theme1.isDarkMode, false);
      expect(theme1.accentType, AccentColorType.blue);

      theme1.setDarkMode(true);
      theme1.setAccentType(AccentColorType.emerald);
      theme1.setGlowIntensity(0.9);

      expect(theme1.isDarkMode, true);
      expect(theme1.accentType, AccentColorType.emerald);
      expect(theme1.glowIntensity, 0.9);

      final theme2 = ThemeProvider();

      expect(theme2.isDarkMode, true, reason: '重启后应保持深色模式');
      expect(theme2.accentType, AccentColorType.emerald, reason: '重启后应保持翡翠绿强调色');
      expect(theme2.glowIntensity, 0.9, reason: '重启后应保持设置的光晕浓度');
    });

    test('红心收藏、音量、播放模式与足迹在冷重启后 100% 完整留存', () async {
      final audio1 = AudioPlayerService();
      audio1.setVolume(0.42);
      audio1.setPlaybackMode(PlaybackMode.shuffle);

      audio1.toggleFavorite('custom-stream-song-999');
      if (audio1.isFavorite('track-1')) {
        audio1.toggleFavorite('track-1');
      }

      audio1.playTrack(const Track(
        id: 'history-song-888',
        title: '测试持久化曲目',
        artist: '独立艺术家',
        album: '回归专辑',
        duration: Duration(minutes: 3),
        coverUrl: 'https://example.com/cover.png',
      ));

      expect(audio1.volume, 0.42);
      expect(audio1.playbackMode, PlaybackMode.shuffle);
      expect(audio1.isFavorite('custom-stream-song-999'), true);
      expect(audio1.isFavorite('track-1'), false);
      expect(audio1.playHistory.any((t) => t.id == 'history-song-888'), true);

      audio1.dispose();

      final audio2 = AudioPlayerService();

      expect(audio2.volume, 0.42, reason: '音量应精准恢复');
      expect(audio2.playbackMode, PlaybackMode.shuffle, reason: '播放模式应保持随机漫游');
      expect(audio2.isFavorite('custom-stream-song-999'), true, reason: '新增收藏必须存在');
      expect(audio2.isFavorite('track-1'), false, reason: '已取消的收藏不可复活');
      expect(audio2.playHistory.any((t) => t.id == 'history-song-888'), true, reason: '历史足迹必须完整留存');

      audio2.dispose();
    });

    test('ShardedFileStore 分片落盘、旧 SharedPreferences 自动无损迁移与隔离冷重启恢复', () async {
      final shardDir = Directory.systemTemp.createTempSync('mellow_shard_test_');
      addTearDown(() async {
        await StorageService.instance.flushShards();
        if (shardDir.existsSync()) {
          shardDir.deleteSync(recursive: true);
        }
      });

      // 预埋旧版 SharedPreferences 大 JSON（含 source 与 LyricLine.translation）
      final legacyFavJson = jsonEncode([
        {
          'id': 'wy_123',
          'title': '旧版收藏歌曲',
          'artist': '旧歌手',
          'album': '旧专辑',
          'durationMs': 195000,
          'coverUrl': 'https://example.com/old.jpg',
          'source': 'wy',
          'lyrics': [
            {'ms': 1000, 'text': 'Hello', 'translation': '你好'}
          ],
        }
      ]);
      SharedPreferences.setMockInitialValues({
        'mellow_audio_favorite_tracks': legacyFavJson,
      });

      await StorageService.instance.init(null, shardDir.path);
      expect(StorageService.instance.isShardedFileBackendActive, isTrue);

      // 1. 验证旧 SharedPreferences 已自动无损迁移到 favorites_tracks.json 且清除冗余大键值
      final favShardFile =
          File(p.join(shardDir.path, ShardedFileStore.shardFavoritesTracks));
      expect(favShardFile.existsSync(), isTrue);
      expect(
        StorageService.instance.prefs.containsKey('mellow_audio_favorite_tracks'),
        isFalse,
      );

      final migratedFavs = StorageService.instance.getFavoriteTracks();
      expect(migratedFavs, isNotNull);
      expect(migratedFavs!.first.source, 'wy');
      expect(migratedFavs.first.lyrics.first.translation, '你好');

      // 2. 写入自建歌单、剥离歌词的播放历史、播放队列恢复状态、黑名单与 EQ 扩展属性
      await StorageService.instance.saveImportedPlaylists([
        const ImportedPlaylist(
          id: 'pl-custom-1',
          title: '分片测试歌单',
          coverUrl: '',
          description: 'desc',
          trackCount: 1,
          tracks: [
            Track(
              id: 'kw_888',
              title: '分片歌单曲目',
              artist: '测试艺人',
              album: '专辑',
              duration: Duration(minutes: 4),
              coverUrl: '',
              source: 'kw',
            )
          ],
          isCustom: false,
          allTrackIds: ['kw_888', 'kw_889'],
          createdAt: 1700000000000,
        )
      ]);

      await StorageService.instance.savePlayHistory([
        const Track(
          id: 'hist-with-lyrics',
          title: '带歌词的历史歌曲',
          artist: '歌手',
          album: '专辑',
          duration: Duration(minutes: 3),
          coverUrl: '',
          source: 'wy',
          lyrics: [
            LyricLine(time: Duration(seconds: 1), text: '冗长歌词应该写盘剥离', translation: 'strip'),
          ],
        )
      ]);

      await StorageService.instance.savePlaybackQueue(
        [
          const Track(
            id: 'q-1',
            title: '队列恢复曲目',
            artist: '歌手',
            album: '专辑',
            duration: Duration(minutes: 3),
            coverUrl: '',
            source: 'wy',
          )
        ],
        currentIndex: 0,
        positionMs: 42500,
      );

      await StorageService.instance.addBlockedTrackId('blocked-fm-1');
      await StorageService.instance.saveEqualizerBassBoost(0.75);
      await StorageService.instance.saveEqualizerSpatializer(0.6);

      // 等待 300ms 防抖异步 Isolate 原子落盘完成
      await StorageService.instance.flushShards();

      expect(
        File(p.join(shardDir.path, ShardedFileStore.shardImportedPlaylists)).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(shardDir.path, ShardedFileStore.shardPlayHistory)).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(shardDir.path, ShardedFileStore.shardPlaybackQueue)).existsSync(),
        isTrue,
      );

      // 验证播放历史磁盘 JSON 确实剥离了长歌词数组
      final rawHistDisk =
          File(p.join(shardDir.path, ShardedFileStore.shardPlayHistory))
              .readAsStringSync();
      expect(rawHistDisk, isNot(contains('冗长歌词应该写盘剥离')));

      // 3. 模拟彻底冷重启（从磁盘 JSON 重新水合内存）
      final existingPrefs = await SharedPreferences.getInstance();
      await StorageService.instance.init(existingPrefs, shardDir.path);

      final restoredPlaylists = StorageService.instance.getImportedPlaylists();
      expect(restoredPlaylists?.length, 1);
      expect(restoredPlaylists!.first.isCustom, isFalse);
      expect(restoredPlaylists.first.allTrackIds, ['kw_888', 'kw_889']);

      final restoredQueue = StorageService.instance.getPlaybackQueue();
      expect(restoredQueue.length, 1);
      expect(restoredQueue.first.id, 'q-1');
      expect(StorageService.instance.getPlaybackQueuePositionMs(), 42500);
      expect(StorageService.instance.getBlockedTrackIds(), contains('blocked-fm-1'));
      expect(StorageService.instance.getEqualizerBassBoost(), 0.75);
      expect(StorageService.instance.getEqualizerSpatializer(), 0.6);
    });

    testWidgets('testWidgets FakeAsync 环境下未传 overridePath 自动安全回退且不发生 I/O 死锁',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      expect(StorageService.instance.isShardedFileBackendActive, isFalse);

      await StorageService.instance.saveBlockedTrackIds({'fm-fakeasync-1'});
      expect(
        StorageService.instance.getBlockedTrackIds(),
        contains('fm-fakeasync-1'),
      );
    });
  });
}
