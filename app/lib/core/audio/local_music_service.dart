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

  static const int minValidAudioFileBytes = 64 * 1024;
  static const Duration minValidAudioDuration = Duration(seconds: 5);

  /// 异步流式扫描指定本地目录（避免同步 listSync 阻塞主线程；真机默认过滤 <64KB 或 <5s 提示音碎片）
  Future<int> scanDirectory(
    String dirPath, {
    bool recursive = true,
    bool? filterFragments,
  }) async {
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      debugPrint('[LocalMusicService] 目录不存在: $dirPath');
      return 0;
    }

    if (!_scannedDirectories.contains(dirPath)) {
      _scannedDirectories.add(dirPath);
      await StorageService.instance.saveLocalDirectories(_scannedDirectories);
    }

    final shouldFilter =
        filterFragments ?? !Platform.environment.containsKey('FLUTTER_TEST');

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
            if (shouldFilter) {
              try {
                if (await entity.length() < minValidAudioFileBytes) {
                  continue;
                }
              } catch (_) {
                continue;
              }
            }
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
        if (shouldFilter &&
            track.duration > Duration.zero &&
            track.duration < minValidAudioDuration) {
          continue;
        }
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

  /// 轻量读取常见音频格式头部（WAV / FLAC / MP3 CBR+VBR / M4A）计算真实时长与基础标签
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

      if (ext == '.m4a' ||
          (headBytes[4] == 0x66 &&
              headBytes[5] == 0x74 &&
              headBytes[6] == 0x79 &&
              headBytes[7] == 0x70)) {
        return await _parseM4aHeader(raf, fileLen);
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

  static int _readUint32BE(List<int> b, int o) =>
      ((b[o] & 0xFF) << 24) |
      ((b[o + 1] & 0xFF) << 16) |
      ((b[o + 2] & 0xFF) << 8) |
      (b[o + 3] & 0xFF);

  Future<_AudioHeaderMetadata> _parseM4aHeader(
    RandomAccessFile raf,
    int fileLen,
  ) async {
    int offset = 0;
    int steps = 0;
    while (offset + 8 <= fileLen && steps < 64) {
      steps++;
      await raf.setPosition(offset);
      final header = await raf.read(16);
      if (header.length < 8) break;
      final rawSize = _readUint32BE(header, 0);
      final boxType = String.fromCharCodes(header.sublist(4, 8));
      int boxSize = rawSize;
      int headerLen = 8;
      if (rawSize == 1) {
        if (header.length < 16) break;
        boxSize = (_readUint32BE(header, 8) << 32) | _readUint32BE(header, 12);
        headerLen = 16;
      } else if (rawSize == 0) {
        boxSize = fileLen - offset;
      }
      if (boxSize < headerLen || offset + boxSize > fileLen) break;

      if (boxType == 'moov') {
        var cur = offset + headerLen;
        final childEnd = offset + boxSize;
        int innerSteps = 0;
        while (cur + 8 <= childEnd && innerSteps < 32) {
          innerSteps++;
          await raf.setPosition(cur);
          final ch = await raf.read(16);
          if (ch.length < 8) break;
          final cRawSize = _readUint32BE(ch, 0);
          final cType = String.fromCharCodes(ch.sublist(4, 8));
          int cSize = cRawSize;
          int cHeaderLen = 8;
          if (cRawSize == 1) {
            if (ch.length < 16) break;
            cSize = (_readUint32BE(ch, 8) << 32) | _readUint32BE(ch, 12);
            cHeaderLen = 16;
          } else if (cRawSize == 0) {
            cSize = childEnd - cur;
          }
          if (cSize < cHeaderLen || cur + cSize > childEnd) break;

          if (cType == 'mvhd') {
            await raf.setPosition(cur + cHeaderLen);
            final mvhdBody = await raf.read(32);
            if (mvhdBody.isNotEmpty) {
              final version = mvhdBody[0];
              int timescale = 0;
              int durationUnits = 0;
              if (version == 0 && mvhdBody.length >= 20) {
                timescale = _readUint32BE(mvhdBody, 12);
                durationUnits = _readUint32BE(mvhdBody, 16);
              } else if (version == 1 && mvhdBody.length >= 32) {
                timescale = _readUint32BE(mvhdBody, 20);
                durationUnits =
                    (_readUint32BE(mvhdBody, 24) << 32) | _readUint32BE(mvhdBody, 28);
              }
              if (timescale > 0 && durationUnits > 0) {
                final durationMs = (durationUnits * 1000) ~/ timescale;
                return _AudioHeaderMetadata(
                  duration: Duration(milliseconds: durationMs),
                );
              }
            }
            return const _AudioHeaderMetadata();
          }
          cur += cSize;
        }
        break;
      }
      offset += boxSize;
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

    // 定位第一个 MPEG 帧：优先解析 VBR Xing / Info / VBRI 总帧数精确计算时长，无头则降级 CBR 估算
    Duration duration = Duration.zero;
    if (audioOffset < fileLen - 4) {
      await raf.setPosition(audioOffset);
      final mpegWindow = await raf.read(
        (fileLen - audioOffset) < 8192 ? (fileLen - audioOffset) : 8192,
      );
      duration = _parseMp3DurationFromMpegWindow(mpegWindow, fileLen - audioOffset);
    }

    return _AudioHeaderMetadata(
      duration: duration,
      title: title,
      artist: artist,
      album: album,
    );
  }

  Duration _parseMp3DurationFromMpegWindow(List<int> bytes, int audioBytes) {
    const sampleRatesV1 = [44100, 48000, 32000];
    const sampleRatesV2 = [22050, 24000, 16000];
    const sampleRatesV25 = [11025, 12000, 8000];
    const bitratesV1L3 = [
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
    ];
    const bitratesV2L3 = [
      0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0,
    ];

    for (int i = 0; i + 4 <= bytes.length; i++) {
      if (bytes[i] != 0xFF || (bytes[i + 1] & 0xE0) != 0xE0) continue;
      final versionBits = (bytes[i + 1] >> 3) & 0x03;
      final layerBits = (bytes[i + 1] >> 1) & 0x03;
      final bitrateIdx = (bytes[i + 2] >> 4) & 0x0F;
      final sampleRateIdx = (bytes[i + 2] >> 2) & 0x03;
      final channelMode = (bytes[i + 3] >> 6) & 0x03;

      // 必须是有效的 MPEG 版本 (0/2/3)、Layer III (1)、采样率索引 (0..2)
      if (versionBits == 1 || layerBits != 1 || sampleRateIdx > 2 || bitrateIdx == 15) {
        continue;
      }

      final int sampleRate;
      final int samplesPerFrame;
      final int sideInfoSize;
      if (versionBits == 3) {
        sampleRate = sampleRatesV1[sampleRateIdx];
        samplesPerFrame = 1152;
        sideInfoSize = (channelMode == 3) ? 17 : 32;
      } else if (versionBits == 2) {
        sampleRate = sampleRatesV2[sampleRateIdx];
        samplesPerFrame = 576;
        sideInfoSize = (channelMode == 3) ? 9 : 17;
      } else {
        sampleRate = sampleRatesV25[sampleRateIdx];
        samplesPerFrame = 576;
        sideInfoSize = (channelMode == 3) ? 9 : 17;
      }

      // 1. 检测 Xing / Info VBR 帧头（标准位置在 frameHeader(4B) + sideInfo 之后；兼容带 2B CRC 的编码器）
      final candidates = [i + 4 + sideInfoSize, i + 4 + sideInfoSize + 2];
      for (final xPos in candidates) {
        if (xPos + 12 <= bytes.length) {
          final tag = String.fromCharCodes(bytes.sublist(xPos, xPos + 4));
          if (tag == 'Xing' || tag == 'Info') {
            final flags = _readUint32BE(bytes, xPos + 4);
            if ((flags & 0x01) != 0) {
              final totalFrames = _readUint32BE(bytes, xPos + 8);
              if (totalFrames > 0) {
                final durationMs =
                    (totalFrames * samplesPerFrame * 1000) ~/ sampleRate;
                return Duration(milliseconds: durationMs);
              }
            }
          }
        }
      }

      // 2. 检测 Fraunhofer VBRI VBR 帧头（固定在帧头 + 4 + 32 偏移）
      final vbriPos = i + 4 + 32;
      if (vbriPos + 18 <= bytes.length) {
        final vTag = String.fromCharCodes(bytes.sublist(vbriPos, vbriPos + 4));
        if (vTag == 'VBRI') {
          final totalFrames = _readUint32BE(bytes, vbriPos + 14);
          if (totalFrames > 0) {
            final durationMs =
                (totalFrames * samplesPerFrame * 1000) ~/ sampleRate;
            return Duration(milliseconds: durationMs);
          }
        }
      }

      // 3. 回退 CBR 比特率估算
      final bitrateKbps = versionBits == 3
          ? bitratesV1L3[bitrateIdx]
          : bitratesV2L3[bitrateIdx];
      if (bitrateKbps > 0) {
        final durationMs = (audioBytes * 8) ~/ bitrateKbps;
        return Duration(milliseconds: durationMs);
      }
    }
    return Duration.zero;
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
