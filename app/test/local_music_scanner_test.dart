import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/local_music_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/storage/storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    LocalMusicService.instance.clearLocalTracks();
  });

  group('LocalMusicService (本地音乐扫描与曲库引擎) 测试', () {
    test('音频文件名智能解析与基于 SHA1 规范化路径稳定 ID 生成', () {
      final service = LocalMusicService.instance;

      // 1. 标准 "歌手 - 歌曲名.flac"
      final file1 = File('/tmp/music/周杰伦 - 晴天.flac');
      final track1 = service.parseAudioFile(file1);
      expect(track1.artist, '周杰伦');
      expect(track1.title, '晴天');
      expect(track1.album, contains('FLAC'));
      expect(track1.localPath, file1.path);
      expect(track1.audioUrl, isNull);
      expect(track1.source, 'local');
      expect(track1.coverUrl, isEmpty);

      // 校验冗余 ./.. 路径经过规范化后生成 100% 相同的 SHA1 稳定 ID
      final track1Alias =
          service.parseAudioFile(File('/tmp/music/sub/../周杰伦 - 晴天.flac'));
      expect(track1Alias.id, track1.id);
      expect(track1.id, startsWith('local_'));
      expect(track1.id.length, greaterThan(40));

      // 2. 下划线分隔 "歌手_歌曲名.wav"
      final file2 = File('/tmp/music/Beyond_海阔天空.wav');
      final track2 = service.parseAudioFile(file2);
      expect(track2.artist, 'Beyond');
      expect(track2.title, '海阔天空');
      expect(track2.album, contains('WAV'));

      // 3. 仅歌曲名 "七里香.mp3"
      final file3 = File('/tmp/music/七里香.mp3');
      final track3 = service.parseAudioFile(file3);
      expect(track3.title, '七里香');
      expect(track3.artist, '本地音乐');
      expect(track3.album, contains('MP3'));
    });

    test('本地目录异步流扫描、WAV/FLAC 真实头部时长解析与同名 .lrc 歌词自动加载', () async {
      final service = LocalMusicService.instance;

      final tempDir = Directory.systemTemp.createTempSync('mellow_music_scan_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      // 构造带合法 WAV 头 (44.1kHz, 16-bit, stereo -> byteRate = 176400, 10s -> dataSize = 1764000) 的测试文件
      final wavHeader = ByteData(44);
      // "RIFF"
      wavHeader.setUint8(0, 0x52);
      wavHeader.setUint8(1, 0x49);
      wavHeader.setUint8(2, 0x46);
      wavHeader.setUint8(3, 0x46);
      wavHeader.setUint32(4, 1764036, Endian.little);
      // "WAVE"
      wavHeader.setUint8(8, 0x57);
      wavHeader.setUint8(9, 0x41);
      wavHeader.setUint8(10, 0x56);
      wavHeader.setUint8(11, 0x45);
      // "fmt "
      wavHeader.setUint8(12, 0x66);
      wavHeader.setUint8(13, 0x6D);
      wavHeader.setUint8(14, 0x74);
      wavHeader.setUint8(15, 0x20);
      wavHeader.setUint32(16, 16, Endian.little);
      wavHeader.setUint16(20, 1, Endian.little);
      wavHeader.setUint16(22, 2, Endian.little);
      wavHeader.setUint32(24, 44100, Endian.little);
      wavHeader.setUint32(28, 176400, Endian.little); // byteRate
      wavHeader.setUint16(32, 4, Endian.little);
      wavHeader.setUint16(34, 16, Endian.little);
      // "data"
      wavHeader.setUint8(36, 0x64);
      wavHeader.setUint8(37, 0x61);
      wavHeader.setUint8(38, 0x74);
      wavHeader.setUint8(39, 0x61);
      wavHeader.setUint32(40, 1764000, Endian.little);

      File(p.join(tempDir.path, '无损试音 - 渡口.wav'))
          .writeAsBytesSync(wavHeader.buffer.asUint8List());

      // 同名 .lrc 歌词文件
      File(p.join(tempDir.path, '林俊杰 - 江南.flac')).createSync();
      File(p.join(tempDir.path, '林俊杰 - 江南.lrc')).writeAsStringSync(
        '[00:01.00]风到这里就是粘\n[00:05.50]粘住过客的思念\n',
      );
      File(p.join(tempDir.path, '陈奕迅 - 十年.mp3')).createSync();
      // 非音频文件应被完全过滤
      File(p.join(tempDir.path, 'album_info.txt')).createSync();
      File(p.join(tempDir.path, 'cover.jpg')).createSync();

      final addedCount = await service.scanDirectory(tempDir.path);
      expect(addedCount, 3);
      expect(service.localTracks.length, 3);
      expect(service.scannedDirectories, contains(tempDir.path));

      final wavTrack = service.localTracks.firstWhere((t) => t.title == '渡口');
      expect(wavTrack.duration.inSeconds, 10, reason: 'WAV 头部时长应精确解析为 10 秒');

      final lrcTrack = service.localTracks.firstWhere((t) => t.title == '江南');
      expect(lrcTrack.lyrics.length, 2);
      expect(lrcTrack.lyrics.first.text, '风到这里就是粘');

      final titles = service.localTracks.map((t) => t.title).toList();
      expect(titles, containsAll(['江南', '十年', '渡口']));
      expect(titles.contains('album_info'), isFalse);
    });

    test('本地曲库持久化落盘与冷重启恢复', () async {
      final service = LocalMusicService.instance;

      final tempDir = Directory.systemTemp.createTempSync('mellow_persist_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      File(p.join(tempDir.path, '王菲 - 红豆.flac')).createSync();
      await service.scanDirectory(tempDir.path);

      expect(service.localTracks.length, 1);
      expect(service.localTracks.first.title, '红豆');

      service.loadFromStorage();
      expect(service.localTracks.length, 1);
      expect(service.localTracks.first.title, '红豆');
      expect(service.localTracks.first.artist, '王菲');
    });

    test('AudioPlayerService 与本地曲库播放闭环集成', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);

      final tempDir = Directory.systemTemp.createTempSync('mellow_player_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      File(p.join(tempDir.path, '周杰伦 - 枫.flac')).createSync();
      File(p.join(tempDir.path, '陶喆 - 爱很简单.mp3')).createSync();

      await player.scanLocalDirectory(tempDir.path);
      expect(player.localTracks.length, 2);

      player.playLocalMusic();
      expect(player.isPlaying, isTrue);
      expect(player.playlist.length, 2);
      expect(player.currentTrack?.title, '枫');

      final trackToRemove = player.localTracks.first.id;
      player.removeLocalTrack(trackToRemove);
      expect(player.localTracks.length, 1);
      expect(player.localTracks.first.title, '爱很简单');

      player.clearLocalTracks();
      expect(player.localTracks.isEmpty, isTrue);

      player.dispose();
    });
  });
}
