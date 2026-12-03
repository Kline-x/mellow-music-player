import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'track_model.dart';
import '../storage/storage_service.dart';

/// 本地音频文件基础元数据解析结果
class _AudioHeaderMetadata {
  final Duration duration;
  final String? title;
  final String? artist;
  final String? album;

  const _AudioHeaderMetadata({
    this.duration = Duration.zero,
    this.title,
    this.artist,
    this.album,
  });
}

/// 本地音频文件扫描与曲库管理引擎
class LocalMusicService {
  static final LocalMusicService instance = LocalMusicService._internal();

  LocalMusicService._internal() {
    loadFromStorage();
  }

  static const List<String> supportedExtensions = [
    '.flac',
    '.mp3',
    '.wav',
    '.ogg',
    '.m4a',
    '.aac',
  ];

  final List<Track> _localTracks = [];
  final List<String> _scannedDirectories = [];

  List<Track> get localTracks => List.unmodifiable(_localTracks);
  List<String> get scannedDirectories => List.unmodifiable(_scannedDirectories);

  /// 规范化路径（消除 `..` / 冗余斜杠，Windows 下小写归一化）
  static String normalizeTrackPath(String rawPath) {
    final normalized = p.normalize(rawPath);
    if (!kIsWeb && Platform.isWindows) {
      return normalized.toLowerCase();
    }
    return normalized;
  }

  /// 基于规范化路径生成跨重启、跨进程 100% 稳定的 SHA1 ID
  static String buildStableTrackId(String rawPath) {
    final canonical = normalizeTrackPath(rawPath);
    final digest = sha1.convert(utf8.encode(canonical)).toString();
    return 'local_$digest';
  }

  /// 从持久化中读取本地曲库
  void loadFromStorage() {
    final savedTracks = StorageService.instance.getLocalTracks();
    if (savedTracks != null) {
      _localTracks.clear();
      _localTracks.addAll(savedTracks);
    }

    final savedDirs = StorageService.instance.getLocalDirectories();
    if (savedDirs != null) {
      _scannedDirectories.clear();
      _scannedDirectories.addAll(savedDirs);
    }
  }

  /// 异步流式扫描指定本地目录（避免同步 listSync 阻塞主线程）
  Future<int> scanDirectory(String dirPath, {bool recursive = true}) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      debugPrint('[LocalMusicService] 目录不存在: $dirPath');
      return 0;
    }

    if (!_scannedDirectories.contains(dirPath)) {
      _scannedDirectories.add(dirPath);
      await StorageService.instance.saveLocalDirectories(_scannedDirectories);
    }

    final existingNormalizedPaths = <String>{
      for (final t in _localTracks)
        if (t.localPath != null && t.localPath!.isNotEmpty)
          normalizeTrackPath(t.localPath!),
    };

    final candidateFiles = <File>[];
    try {
      await for (final entity in dir
          .list(recursive: recursive, followLinks: false)
          .handleError((Object error) {
        debugPrint('[LocalMusicService] 扫描子目录受限跳过: $error');
      })) {
        if (entity is File) {
          final ext = p.extension(entity.path).toLowerCase();
          if (supportedExtensions.contains(ext)) {
            final norm = normalizeTrackPath(entity.path);
            if (existingNormalizedPaths.add(norm)) {
              candidateFiles.add(entity);
            }
          }
        }
      }
    } catch (e) {
      debugPrint('[LocalMusicService] 目录扫描异常: $e');
    }

    // 排序保障不同文件系统下的扫描结果顺序确定一致
    candidateFiles.sort((a, b) => a.path.compareTo(b.path));

    int addedCount = 0;
    for (final file in candidateFiles) {
      try {
        final track = await parseAudioFileAsync(file);
        _localTracks.add(track);
        addedCount++;
      } catch (e) {
        debugPrint('[LocalMusicService] 解析本地音频失败(${file.path}): $e');
      }
    }

    if (addedCount > 0) {
      await StorageService.instance.saveLocalTracks(_localTracks);
    }
    return addedCount;
  }

  /// 同步解析音频文件名并生成 Track 实体（兼容同步调用与轻量场景）
  Track parseAudioFile(File file) {
    final parsed = _parseFileNameAndAlbum(file.path);
    final id = buildStableTrackId(file.path);

    return Track(
      id: id,
      title: parsed.title,
      artist: parsed.artist,
      album: parsed.album,
      duration: Duration.zero,
      coverUrl: '',
      source: 'local',
      localPath: file.path,
      audioUrl: null,
      lyrics: _defaultLocalLyrics(parsed.title, parsed.artist),
    );
  }

  /// 异步解析音频基础头信息（时长 / ID3 / FLAC STREAMINFO）与同级 `.lrc` 歌词文件
  Future<Track> parseAudioFileAsync(File file) async {
    final parsed = _parseFileNameAndAlbum(file.path);
    final id = buildStableTrackId(file.path);
    final headerMeta = await _readAudioHeaderMetadata(file);
    final lrcLyrics = await _readSiblingLrcFile(file);

    final title = (headerMeta.title != null && headerMeta.title!.isNotEmpty)
        ? headerMeta.title!
        : parsed.title;
    final artist = (headerMeta.artist != null && headerMeta.artist!.isNotEmpty)
        ? headerMeta.artist!
        : parsed.artist;
    final album = (headerMeta.album != null && headerMeta.album!.isNotEmpty)
        ? headerMeta.album!
        : parsed.album;

    return Track(
      id: id,
      title: title,
      artist: artist,
      album: album,
      duration: headerMeta.duration,
      coverUrl: '',
      source: 'local',
      localPath: file.path,
      audioUrl: null,
      lyrics: lrcLyrics.isNotEmpty
          ? lrcLyrics
          : _defaultLocalLyrics(title, artist),
    );
  }

  ({String title, String artist, String album}) _parseFileNameAndAlbum(
    String filePath,
  ) {
    final filenameWithoutExt = p.basenameWithoutExtension(filePath);
    final ext = p.extension(filePath).replaceAll('.', '').toUpperCase();

    String artist = '本地音乐';
    String title = filenameWithoutExt;

    // 智能切分 "歌手 - 歌曲名" 或 "歌手_歌曲名"
    if (filenameWithoutExt.contains(' - ')) {
      final parts = filenameWithoutExt.split(' - ');
      if (parts.length >= 2) {
        artist = parts[0].trim();
        title = parts.sublist(1).join(' - ').trim();
      }
    } else if (filenameWithoutExt.contains('_')) {
      final parts = filenameWithoutExt.split('_');
      if (parts.length >= 2) {
        artist = parts[0].trim();
        title = parts.sublist(1).join('_').trim();
      }
    }

    return (
      title: title.isNotEmpty ? title : '未知音频',
      artist: artist.isNotEmpty ? artist : '本地音乐人',
      album: ext.isNotEmpty ? '本地 $ext 离线曲库' : '本地离线曲库',
    );
  }

  List<LyricLine> _defaultLocalLyrics(String title, String artist) => [
        LyricLine(time: Duration.zero, text: '♪ $title - $artist ♪'),
        const LyricLine(
          time: Duration(seconds: 4),
          text: '本地音频文件，支持同目录同名 .lrc 歌词自动加载',
        ),
      ];

  /// 异步读取同目录同名 `.lrc` 歌词文件
  Future<List<LyricLine>> _readSiblingLrcFile(File audioFile) async {
    try {
      final baseName = p.basenameWithoutExtension(audioFile.path);
      final lrcFile = File(p.join(p.dirname(audioFile.path), '$baseName.lrc'));
      if (!await lrcFile.exists()) return const [];
      final len = await lrcFile.length();
      // 防止异常超大文件误命名 .lrc 占满内存（上限 1MB）
      if (len <= 0 || len > 1024 * 1024) return const [];
      final bytes = await lrcFile.readAsBytes();
      String content;
      try {
        content = utf8.decode(bytes);
      } catch (_) {
        content = latin1.decode(bytes);
      }
      return LyricLine.parseLrc(content);
    } catch (_) {
      return const [];
    }
  }

  /// 轻量读取常见音频格式头部（WAV / FLAC / MP3）计算真实时长与基础标签
  Future<_AudioHeaderMetadata> _readAudioHeaderMetadata(File file) async {
    RandomAccessFile? raf;
    try {
      final fileLen = await file.length();
      if (fileLen < 12) return const _AudioHeaderMetadata();

      raf = await file.open(mode: FileMode.read);
      final headBytes = await raf.read(fileLen < 4096 ? fileLen : 4096);
      if (headBytes.length < 12) return const _AudioHeaderMetadata();

      final ext = p.extension(file.path).toLowerCase();
      if (ext == '.flac' ||
          (headBytes[0] == 0x66 &&
              headBytes[1] == 0x4C &&
              headBytes[2] == 0x61 &&
              headBytes[3] == 0x43)) {
        return _parseFlacHeader(headBytes);
      }

      if (ext == '.wav' ||
          (headBytes[0] == 0x52 &&
              headBytes[1] == 0x49 &&
              headBytes[2] == 0x46 &&
              headBytes[3] == 0x46)) {
        return await _parseWavHeader(raf, fileLen, headBytes);
      }

      if (ext == '.mp3' ||
          (headBytes[0] == 0x49 &&
              headBytes[1] == 0x44 &&
              headBytes[2] == 0x33)) {
        return await _parseMp3Header(raf, fileLen, headBytes);
      }
    } catch (_) {
      // 损坏或非标准测试占位文件静默降级
    } finally {
      await raf?.close();
    }
    return const _AudioHeaderMetadata();
  }

  _AudioHeaderMetadata _parseFlacHeader(List<int> bytes) {
    // fLaC (4B) + BlockHeader (4B) + STREAMINFO (34B) = 至少 42 字节
    if (bytes.length < 42) return const _AudioHeaderMetadata();
    if (bytes[0] != 0x66 ||
        bytes[1] != 0x4C ||
        bytes[2] != 0x61 ||
        bytes[3] != 0x43) {
      return const _AudioHeaderMetadata();
    }
    final blockType = bytes[4] & 0x7F;
    if (blockType != 0) return const _AudioHeaderMetadata();

    // STREAMINFO 从第 8 字节起；偏移 +10..+17 共 8 字节包含：
    // 20-bit sampleRate | 3-bit channels | 5-bit bps | 36-bit totalSamples
    const s = 8 + 10;
    final sampleRate =
        (bytes[s] << 12) | (bytes[s + 1] << 4) | ((bytes[s + 2] >> 4) & 0x0F);
    final totalSamples = ((bytes[s + 3] & 0x0F) << 32) |
        (bytes[s + 4] << 24) |
        (bytes[s + 5] << 16) |
        (bytes[s + 6] << 8) |
        bytes[s + 7];

    if (sampleRate <= 0 || totalSamples <= 0) {
      return const _AudioHeaderMetadata();
    }
    final durationMs = (totalSamples * 1000) ~/ sampleRate;
    return _AudioHeaderMetadata(duration: Duration(milliseconds: durationMs));
  }

  Future<_AudioHeaderMetadata> _parseWavHeader(
    RandomAccessFile raf,
    int fileLen,
    List<int> headBytes,
  ) async {
    if (headBytes.length < 44) return const _AudioHeaderMetadata();
    if (headBytes[8] != 0x57 ||
        headBytes[9] != 0x41 ||
        headBytes[10] != 0x56 ||
        headBytes[11] != 0x45) {
      return const _AudioHeaderMetadata();
    }

    int offset = 12;
    int byteRate = 0;
    int dataSize = 0;
    final scanBytes = fileLen < 8192 ? headBytes : await () async {
      await raf.setPosition(0);
      return await raf.read(8192);
    }();

    int readUint32LE(List<int> b, int o) =>
        b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);

    while (offset + 8 <= scanBytes.length) {
      final chunkId = String.fromCharCodes(scanBytes.sublist(offset, offset + 4));
      final chunkSize = readUint32LE(scanBytes, offset + 4);
      final dataStart = offset + 8;

      if (chunkId == 'fmt ' && dataStart + 12 <= scanBytes.length) {
        byteRate = readUint32LE(scanBytes, dataStart + 8);
      } else if (chunkId == 'data') {
        dataSize = chunkSize;
        break;
      }

      final paddedSize = chunkSize + (chunkSize.isOdd ? 1 : 0);
      offset = dataStart + paddedSize;
    }

    if (byteRate > 0 && dataSize > 0) {
      final durationMs = (dataSize * 1000) ~/ byteRate;
      return _AudioHeaderMetadata(duration: Duration(milliseconds: durationMs));
    }
    return const _AudioHeaderMetadata();
  }

  Future<_AudioHeaderMetadata> _parseMp3Header(
    RandomAccessFile raf,
    int fileLen,
    List<int> headBytes,
  ) async {
    int audioOffset = 0;
    String? title;
    String? artist;
    String? album;

    if (headBytes.length >= 10 &&
        headBytes[0] == 0x49 &&
        headBytes[1] == 0x44 &&
        headBytes[2] == 0x33) {
      final majorVer = headBytes[3];
      final tagSize = ((headBytes[6] & 0x7F) << 21) |
          ((headBytes[7] & 0x7F) << 14) |
          ((headBytes[8] & 0x7F) << 7) |
          (headBytes[9] & 0x7F);
      audioOffset = 10 + tagSize;

      // 仅读取头 64KB 内的文本标签（TIT2/TPE1/TALB），防止嵌大图导致多余 I/O
      final tagReadLen = audioOffset < 65536 ? audioOffset : 65536;
      List<int> tagBytes = headBytes;
      if (tagReadLen > headBytes.length) {
        await raf.setPosition(0);
        tagBytes = await raf.read(tagReadLen);
      }

      if (majorVer == 3 || majorVer == 4) {
        int pos = 10;
        while (pos + 10 <= tagBytes.length) {
          final frameId = String.fromCharCodes(tagBytes.sublist(pos, pos + 4));
          if (frameId.codeUnits.every((c) => c == 0)) break;
          final frameSize = majorVer == 4
              ? (((tagBytes[pos + 4] & 0x7F) << 21) |
                  ((tagBytes[pos + 5] & 0x7F) << 14) |
                  ((tagBytes[pos + 6] & 0x7F) << 7) |
                  (tagBytes[pos + 7] & 0x7F))
              : ((tagBytes[pos + 4] << 24) |
                  (tagBytes[pos + 5] << 16) |
                  (tagBytes[pos + 6] << 8) |
                  tagBytes[pos + 7]);
          if (frameSize <= 0 || pos + 10 + frameSize > tagBytes.length) break;

          if (frameId == 'TIT2' || frameId == 'TPE1' || frameId == 'TALB') {
            final text = _decodeId3TextFrame(
              tagBytes.sublist(pos + 10, pos + 10 + frameSize),
            );
            if (text != null && text.isNotEmpty) {
              if (frameId == 'TIT2') title = text;
              if (frameId == 'TPE1') artist = text;
              if (frameId == 'TALB') album = text;
            }
          }
          pos += 10 + frameSize;
        }
      }
    }

    // 定位第一个 MPEG 帧估算时长
    Duration duration = Duration.zero;
    if (audioOffset < fileLen - 4) {
      await raf.setPosition(audioOffset);
      final mpegWindow = await raf.read(
        (fileLen - audioOffset) < 4096 ? (fileLen - audioOffset) : 4096,
      );
      final bitrateKbps = _findFirstMp3BitrateKbps(mpegWindow);
      if (bitrateKbps > 0) {
        final audioBytes = fileLen - audioOffset;
        final durationMs = (audioBytes * 8) ~/ bitrateKbps;
        duration = Duration(milliseconds: durationMs);
      }
    }

    return _AudioHeaderMetadata(
      duration: duration,
      title: title,
      artist: artist,
      album: album,
    );
  }

  String? _decodeId3TextFrame(List<int> payload) {
    if (payload.isEmpty) return null;
    final encoding = payload[0];
    final body = payload.sublist(1);
    if (body.isEmpty) return null;
    try {
      String raw;
      if (encoding == 0) {
        raw = latin1.decode(body);
      } else if (encoding == 3) {
        raw = utf8.decode(body, allowMalformed: true);
      } else if (encoding == 1 || encoding == 2) {
        raw = _decodeUtf16Bytes(body, bigEndian: encoding == 2);
      } else {
        return null;
      }
      return raw.replaceAll('\x00', '').trim();
    } catch (_) {
      return null;
    }
  }

  String _decodeUtf16Bytes(List<int> bytes, {required bool bigEndian}) {
    var start = 0;
    var isBigEndian = bigEndian;
    if (bytes.length >= 2) {
      if (bytes[0] == 0xFF && bytes[1] == 0xFE) {
        isBigEndian = false;
        start = 2;
      } else if (bytes[0] == 0xFE && bytes[1] == 0xFF) {
        isBigEndian = true;
        start = 2;
      }
    }
    final units = <int>[];
    for (int i = start; i + 1 < bytes.length; i += 2) {
      final codeUnit = isBigEndian
          ? ((bytes[i] << 8) | bytes[i + 1])
          : (bytes[i] | (bytes[i + 1] << 8));
      if (codeUnit == 0) break;
      units.add(codeUnit);
    }
    return String.fromCharCodes(units);
  }

  int _findFirstMp3BitrateKbps(List<int> bytes) {
    // MPEG-1 Layer III 比特率查表 (kbps)
    const bitratesV1L3 = [
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
    ];
    for (int i = 0; i + 4 <= bytes.length; i++) {
      if (bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0) {
        final versionBits = (bytes[i + 1] >> 3) & 0x03;
        final layerBits = (bytes[i + 1] >> 1) & 0x03;
        final bitrateIdx = (bytes[i + 2] >> 4) & 0x0F;
        // 仅针对标准 MPEG-1 Layer III 精准查表估算
        if (versionBits == 3 && layerBits == 1 && bitrateIdx > 0 && bitrateIdx < 15) {
          return bitratesV1L3[bitrateIdx];
        }
      }
    }
    return 0;
  }

  /// 手动新增本地曲目
  void addLocalTrack(Track track) {
    final normPath = track.localPath != null
        ? normalizeTrackPath(track.localPath!)
        : null;
    if (!_localTracks.any((t) =>
        t.id == track.id ||
        (normPath != null &&
            t.localPath != null &&
            normalizeTrackPath(t.localPath!) == normPath))) {
      _localTracks.insert(0, track);
      StorageService.instance.saveLocalTracks(_localTracks);
    }
  }

  /// 移除单首本地曲目
  void removeLocalTrack(String trackId) {
    _localTracks.removeWhere((t) => t.id == trackId);
    StorageService.instance.saveLocalTracks(_localTracks);
  }

  /// 清空本地曲库
  void clearLocalTracks() {
    _localTracks.clear();
    _scannedDirectories.clear();
    StorageService.instance.saveLocalTracks(_localTracks);
    StorageService.instance.saveLocalDirectories(_scannedDirectories);
  }
}
