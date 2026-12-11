import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'track_model.dart';
import '../storage/storage_service.dart';

/// 本地音频后缀筛选模式
enum LocalExtensionFilterMode {
  /// 仅包含已选/自定义后缀
  whitelist,

  /// 排除已选/自定义后缀（从支持的音频格式中剔除）
  blacklist,
}

/// 本地音频深度扫描过滤规则配置
class LocalScanFilterConfig {
  final LocalExtensionFilterMode mode;
  final Set<String> selectedExtensions;
  final List<String> customExtensions;
  final int minBytes;
  final int minDurationSec;

  const LocalScanFilterConfig({
    this.mode = LocalExtensionFilterMode.whitelist,
    Set<String>? selectedExtensions,
    this.customExtensions = const [],
    this.minBytes = LocalMusicService.minValidAudioFileBytes,
    this.minDurationSec = 5,
  }) : selectedExtensions =
            selectedExtensions ?? LocalMusicService.defaultSelectedExtensions;

  factory LocalScanFilterConfig.defaults() => const LocalScanFilterConfig();

  /// 将任意用户输入后缀规范化为带前导点号的小写格式（如 `FLAC` -> `.flac`）
  static String normalizeExtension(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return '';
    return trimmed.startsWith('.') ? trimmed : '.$trimmed';
  }

  /// 解析逗号/空格/分号分隔的自定义后缀字符串
  static List<String> parseCustomExtensions(String rawInput) {
    final tokens = rawInput.split(RegExp(r'[\s,;，；]+'));
    final seen = <String>{};
    final result = <String>[];
    for (final token in tokens) {
      final normalized = normalizeExtension(token);
      if (normalized.length <= 1) continue;
      if (seen.add(normalized)) {
        result.add(normalized);
      }
    }
    return result;
  }

  /// 当前规则生效的后缀集合（selectedExtensions ∪ customExtensions）
  Set<String> get effectiveExtensions {
    final set = <String>{};
    for (final ext in selectedExtensions) {
      final norm = normalizeExtension(ext);
      if (norm.length > 1) set.add(norm);
    }
    for (final ext in customExtensions) {
      final norm = normalizeExtension(ext);
      if (norm.length > 1) set.add(norm);
    }
    return set;
  }

  /// 判断指定后缀是否通过当前白名单/黑名单过滤规则
  bool matchesExtension(String rawExtension) {
    final ext = normalizeExtension(rawExtension);
    if (ext.length <= 1) return false;
    final configured = effectiveExtensions;

    switch (mode) {
      case LocalExtensionFilterMode.whitelist:
        return configured.contains(ext);
      case LocalExtensionFilterMode.blacklist:
        // 黑名单模式仅针对支持的音频格式（避免非音频杂文件误入）
        if (!LocalMusicService.supportedExtensions.contains(ext)) {
          return false;
        }
        return !configured.contains(ext);
    }
  }

  /// 综合后缀、最小体积与最短时长判定文件是否满足扫描筛选条件
  bool matchesCriteria({
    required String extension,
    required int sizeBytes,
    int durationMs = 0,
  }) {
    if (!matchesExtension(extension)) return false;
    if (minBytes > 0 && sizeBytes < minBytes) return false;
    if (minDurationSec > 0 &&
        durationMs > 0 &&
        durationMs < minDurationSec * 1000) {
      return false;
    }
    return true;
  }

  /// 切换白名单/黑名单模式时保持预设集合语义直观反演
  LocalScanFilterConfig switchMode(LocalExtensionFilterMode nextMode) {
    if (nextMode == mode) return this;
    final normalizedSelected =
        selectedExtensions.map(normalizeExtension).where((e) => e.length > 1).toSet();
    final inverted = LocalMusicService.supportedExtensions
        .where((ext) => !normalizedSelected.contains(ext))
        .toSet();
    return copyWith(
      mode: nextMode,
      selectedExtensions: inverted,
    );
  }

  LocalScanFilterConfig copyWith({
    LocalExtensionFilterMode? mode,
    Set<String>? selectedExtensions,
    List<String>? customExtensions,
    int? minBytes,
    int? minDurationSec,
  }) {
    return LocalScanFilterConfig(
      mode: mode ?? this.mode,
      selectedExtensions: selectedExtensions ?? this.selectedExtensions,
      customExtensions: customExtensions ?? this.customExtensions,
      minBytes: minBytes ?? this.minBytes,
      minDurationSec: minDurationSec ?? this.minDurationSec,
    );
  }

  Map<String, dynamic> toJson() {
    final sortedSelected = selectedExtensions
        .map(normalizeExtension)
        .where((e) => e.length > 1)
        .toSet()
        .toList()
      ..sort();
    final cleanCustom = customExtensions
        .map(normalizeExtension)
        .where((e) => e.length > 1)
        .toSet()
        .toList();
    return <String, dynamic>{
      'mode': mode.name,
      'selectedExtensions': sortedSelected,
      'customExtensions': cleanCustom,
      'minBytes': minBytes,
      'minDurationSec': minDurationSec,
      // 兼容 StorageService 默认字段键名
      'enabled': minBytes > 0 || minDurationSec > 0,
      'minSizeKb': minBytes ~/ 1024,
      'minDurationSeconds': minDurationSec,
    };
  }

  factory LocalScanFilterConfig.fromJson(Map<String, dynamic> json) {
    final rawMode = json['mode']?.toString().trim().toLowerCase();
    final mode = rawMode == LocalExtensionFilterMode.blacklist.name
        ? LocalExtensionFilterMode.blacklist
        : LocalExtensionFilterMode.whitelist;

    Set<String> selectedExtensions;
    final rawSelected = json['selectedExtensions'];
    if (rawSelected is List) {
      selectedExtensions = rawSelected
          .map((e) => normalizeExtension(e.toString()))
          .where((e) => e.length > 1)
          .toSet();
    } else {
      selectedExtensions = mode == LocalExtensionFilterMode.whitelist
          ? Set<String>.from(LocalMusicService.supportedExtensions)
          : <String>{};
    }

    final customExtensions = <String>[];
    final rawCustom = json['customExtensions'];
    if (rawCustom is List) {
      final seen = <String>{};
      for (final item in rawCustom) {
        final norm = normalizeExtension(item.toString());
        if (norm.length > 1 && seen.add(norm)) {
          customExtensions.add(norm);
        }
      }
    }

    int minBytes;
    if (json['minBytes'] is num) {
      minBytes = (json['minBytes'] as num).toInt().clamp(0, 1 << 30);
    } else if (json['minSizeKb'] is num) {
      minBytes =
          ((json['minSizeKb'] as num).toInt().clamp(0, 1 << 20)) * 1024;
    } else if (json['enabled'] == false) {
      minBytes = 0;
    } else {
      minBytes = LocalMusicService.minValidAudioFileBytes;
    }

    int minDurationSec;
    if (json['minDurationSec'] is num) {
      minDurationSec = (json['minDurationSec'] as num).toInt().clamp(0, 86400);
    } else if (json['minDurationSeconds'] is num) {
      minDurationSec =
          (json['minDurationSeconds'] as num).toInt().clamp(0, 86400);
    } else if (json['enabled'] == false) {
      minDurationSec = 0;
    } else {
      minDurationSec = 5;
    }

    return LocalScanFilterConfig(
      mode: mode,
      selectedExtensions: selectedExtensions,
      customExtensions: customExtensions,
      minBytes: minBytes,
      minDurationSec: minDurationSec,
    );
  }
}

/// 扫描向导候选音频条目模型
class LocalScanCandidate {
  final Track track;
  final String filePath;
  final String folderPath;
  final String extension;
  final int sizeBytes;
  final bool isLossless;
  bool selected;
  final bool alreadyInLibrary;

  LocalScanCandidate({
    required this.track,
    required this.filePath,
    required this.folderPath,
    required this.extension,
    required this.sizeBytes,
    required this.isLossless,
    this.selected = true,
    this.alreadyInLibrary = false,
  });

  LocalScanCandidate copyWith({
    Track? track,
    String? filePath,
    String? folderPath,
    String? extension,
    int? sizeBytes,
    bool? isLossless,
    bool? selected,
    bool? alreadyInLibrary,
  }) {
    return LocalScanCandidate(
      track: track ?? this.track,
      filePath: filePath ?? this.filePath,
      folderPath: folderPath ?? this.folderPath,
      extension: extension ?? this.extension,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      isLossless: isLossless ?? this.isLossless,
      selected: selected ?? this.selected,
      alreadyInLibrary: alreadyInLibrary ?? this.alreadyInLibrary,
    );
  }
}

/// 本地音频文件基础元数据解析结果
class _AudioHeaderMetadata {
  final Duration duration;
  final String? title;
  final String? artist;
  final String? album;
  final List<LyricLine> lyrics;

  const _AudioHeaderMetadata({
    this.duration = Duration.zero,
    this.title,
    this.artist,
    this.album,
    this.lyrics = const [],
  });
}

/// 本地音频文件扫描与曲库管理引擎
class LocalMusicService extends ChangeNotifier {
  static final LocalMusicService instance = LocalMusicService._internal();

  static const MethodChannel _windowChannel =
      MethodChannel('com.kline.mellow_music/window');
  static const MethodChannel _androidAudioChannel =
      MethodChannel('com.kline.mellow_music/android_audio');

  LocalMusicService._internal() {
    loadFromStorage();
  }

  static const List<String> supportedExtensions = [
    '.mp3',
    '.flac',
    '.wav',
    '.ogg',
    '.m4a',
    '.aac',
    '.ape',
    '.opus',
    '.wma',
    '.alac',
    '.aiff',
    '.aif',
    '.dsf',
    '.dff',
    '.amr',
    '.mid',
  ];

  static const Set<String> defaultSelectedExtensions = {
    '.mp3',
    '.flac',
    '.wav',
    '.ogg',
    '.m4a',
    '.aac',
    '.ape',
    '.opus',
    '.wma',
    '.alac',
    '.aiff',
    '.aif',
    '.dsf',
    '.dff',
    '.amr',
    '.mid',
  };

  static const Set<String> losslessExtensions = {
    '.flac',
    '.wav',
    '.ape',
    '.alac',
    '.aiff',
    '.aif',
    '.dsf',
    '.dff',
  };

  static const List<String> _androidCommonDirectories = [
    '/storage/emulated/0/Music',
    '/storage/emulated/0/Download',
    '/storage/emulated/0/Downloads',
    '/storage/emulated/0/Podcasts',
    '/storage/emulated/0/Documents',
    '/storage/emulated/0/netease/cloudmusic/Music',
    '/storage/emulated/0/KuwoMusic/music',
    '/storage/emulated/0/kgmusic/download',
    '/storage/emulated/0/QQMusic/song',
  ];

  @visibleForTesting
  bool? debugForceAndroidOverride;

  @visibleForTesting
  bool? debugForceDesktopOverride;

  @visibleForTesting
  String? debugHomeOverride;

  final List<Track> _localTracks = [];
  final List<String> _scannedDirectories = [];

  List<Track> get localTracks => List.unmodifiable(_localTracks);
  List<String> get scannedDirectories => List.unmodifiable(_scannedDirectories);

  bool get _isAndroidRuntime {
    if (kIsWeb) return false;
    if (debugForceAndroidOverride != null) return debugForceAndroidOverride!;
    return Platform.isAndroid;
  }

  bool get _isDesktopRuntime {
    if (kIsWeb) return false;
    if (debugForceDesktopOverride != null) return debugForceDesktopOverride!;
    if (debugForceAndroidOverride == true) return false;
    return Platform.isMacOS || Platform.isWindows || Platform.isLinux;
  }

  /// 判断指定后缀是否为无损或高解析度音频格式
  static bool isLosslessExtension(String rawExtension) {
    return losslessExtensions.contains(
      LocalScanFilterConfig.normalizeExtension(rawExtension),
    );
  }

  /// 从曲目中提取标准化后缀名（例如 `.flac`）
  static String extractTrackExtension(Track track) {
    final path = track.localPath;
    if (path != null && path.trim().isNotEmpty) {
      final ext = p.extension(path.trim()).toLowerCase();
      if (ext.isNotEmpty) return ext;
    }
    final upperAlbum = track.album.toUpperCase();
    for (final ext in supportedExtensions) {
      final token = ext.substring(1).toUpperCase();
      if (upperAlbum.contains('本地 $token')) {
        return ext;
      }
    }
    return '.other';
  }

  /// 格式化文件大小标签（供扫描向导与曲库页共用）
  static String formatBytesLabel(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(0)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
    final gb = mb / 1024;
    return '${gb.toStringAsFixed(2)} GB';
  }

  static const List<String> _androidPrimaryStorageAliases = [
    '/sdcard',
    '/storage/self/primary',
    '/mnt/sdcard',
    '/storage/sdcard0',
  ];

  /// 规范化路径（消除 `..` / 冗余斜杠，统一 Android 主存储别名 `/sdcard` 等为 `/storage/emulated/0`，并保留原路径大小写）
  static String normalizeTrackPath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.startsWith('/')) {
      final posixNorm = p.posix.normalize(trimmed);
      for (final alias in _androidPrimaryStorageAliases) {
        if (posixNorm == alias) {
          return '/storage/emulated/0';
        }
        if (posixNorm.startsWith('$alias/')) {
          return '/storage/emulated/0${posixNorm.substring(alias.length)}';
        }
      }
      if (posixNorm == '/storage/emulated/0' ||
          posixNorm.startsWith('/storage/emulated/0/')) {
        return posixNorm;
      }
    }
    return p.normalize(trimmed);
  }

  /// 基于规范化路径生成跨重启、跨进程 100% 稳定的 SHA1 ID
  static String buildStableTrackId(String rawPath) {
    var canonical = normalizeTrackPath(rawPath);
    if (!kIsWeb &&
        Platform.isWindows &&
        !canonical.startsWith('/storage/emulated/0')) {
      canonical = canonical.toLowerCase();
    }
    final digest = sha1.convert(utf8.encode(canonical)).toString();
    return 'local_$digest';
  }

  /// 读取本地扫描过滤配置
  LocalScanFilterConfig getFilterConfig() {
    final raw = StorageService.instance.getLocalScanFilterConfig();
    return LocalScanFilterConfig.fromJson(raw);
  }

  /// 持久化本地扫描过滤配置
  Future<bool> saveFilterConfig(LocalScanFilterConfig config) async {
    final ok =
        await StorageService.instance.saveLocalScanFilterConfig(config.toJson());
    notifyListeners();
    return ok;
  }

  /// 占位歌手集合（用于过滤无效元数据并触发在线歌词仅按歌名降级检索）
  static const Set<String> _placeholderArtists = {
    '本地音乐',
    '本地音乐人',
    '未知歌手',
    '未知艺术家',
    '未知音频',
    '<unknown>',
    'unknown',
    '群星',
    'various artists',
  };

  /// 旧版默认 2 行提示假歌词特征文本
  static const String _legacyPlaceholderLyricMarker =
      '本地音频文件，支持同目录同名 .lrc 歌词自动加载';

  /// 判断歌手名是否属于无效占位文本或纯数字
  static bool isPlaceholderArtist(String? artist) {
    if (artist == null) return true;
    final normalized = artist.trim().toLowerCase();
    if (normalized.isEmpty) return true;
    if (_placeholderArtists.contains(normalized)) return true;
    if (RegExp(r'^\d+$').hasMatch(normalized)) return true;
    return false;
  }

  /// 判断歌词列表是否包含旧版 2 行默认假占位歌词
  static bool hasLegacyPlaceholderLyrics(List<LyricLine> lyrics) {
    if (lyrics.isEmpty) return false;
    return lyrics.any((l) => l.text.contains(_legacyPlaceholderLyricMarker));
  }

  /// 从持久化中读取本地曲库（自动清洗历史 2 行假占位歌词并异步回写存储）
  void loadFromStorage() {
    final savedTracks = StorageService.instance.getLocalTracks();
    bool needsPersistCleaned = false;
    if (savedTracks != null) {
      _localTracks.clear();
      for (final track in savedTracks) {
        if (hasLegacyPlaceholderLyrics(track.lyrics)) {
          _localTracks.add(track.copyWith(lyrics: const []));
          needsPersistCleaned = true;
        } else {
          _localTracks.add(track);
        }
      }
    }

    final savedDirs = StorageService.instance.getLocalDirectories();
    if (savedDirs != null) {
      _scannedDirectories.clear();
      _scannedDirectories.addAll(savedDirs);
    }
    if (needsPersistCleaned) {
      unawaited(StorageService.instance.saveLocalTracks(_localTracks));
    }
    notifyListeners();
  }

  /// 回写并持久化指定本地曲目的最新歌词
  Future<bool> updateTrackLyrics(
    String trackId,
    List<LyricLine> lyrics,
  ) async {
    if (trackId.trim().isEmpty || lyrics.isEmpty) return false;
    final idx = _localTracks.indexWhere((t) => t.id == trackId);
    if (idx == -1) return false;
    _localTracks[idx] = _localTracks[idx].copyWith(
      lyrics: List<LyricLine>.unmodifiable(lyrics),
    );
    await StorageService.instance.saveLocalTracks(_localTracks);
    notifyListeners();
    return true;
  }

  /// 从本地音频文件提取歌词：优先读取同级 `.lrc`（大小写不敏感），未命中则读取文件头内嵌歌词
  Future<List<LyricLine>> extractLocalLyricsFromFile(File audioFile) async {
    if (kIsWeb) return const [];
    try {
      if (!await audioFile.exists()) return const [];
      final siblingLrc = await _readSiblingLrcFile(audioFile);
      if (siblingLrc.isNotEmpty) {
        return List<LyricLine>.unmodifiable(siblingLrc);
      }
      final headerMeta = await _readAudioHeaderMetadata(audioFile);
      if (headerMeta.lyrics.isNotEmpty) {
        return List<LyricLine>.unmodifiable(headerMeta.lyrics);
      }
    } catch (_) {
      // 文件不可读或损坏时静默降级返回空列表
    }
    return const [];
  }

  static const int minValidAudioFileBytes = 64 * 1024;
  static const Duration minValidAudioDuration = Duration(seconds: 5);

  /// 新增用户扫描目录并持久化（按规范化路径去重）
  Future<bool> addScanDirectory(String dirPath) async {
    final clean = dirPath.trim();
    if (clean.isEmpty) return false;
    final norm = normalizeTrackPath(clean);
    if (_scannedDirectories.any((d) => normalizeTrackPath(d) == norm)) {
      return false;
    }
    _scannedDirectories.add(clean);
    await StorageService.instance.saveLocalDirectories(_scannedDirectories);
    notifyListeners();
    return true;
  }

  /// 移除用户扫描目录并持久化
  Future<bool> removeScanDirectory(String dirPath) async {
    final norm = normalizeTrackPath(dirPath.trim());
    final before = _scannedDirectories.length;
    _scannedDirectories.removeWhere((d) => normalizeTrackPath(d) == norm);
    if (_scannedDirectories.length == before) return false;
    await StorageService.instance.saveLocalDirectories(_scannedDirectories);
    notifyListeners();
    return true;
  }

  /// 调起原生系统目录选择器（macOS NSOpenPanel / Windows IFileOpenDialog / Android SAF）
  Future<String?> pickMusicDirectory() async {
    if (kIsWeb) return null;
    if (!(_isDesktopRuntime || _isAndroidRuntime)) {
      return null;
    }
    try {
      final selectedPath =
          await _windowChannel.invokeMethod<String>('pickMusicDirectory');
      if (selectedPath != null && selectedPath.trim().isNotEmpty) {
        return selectedPath.trim();
      }
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (e) {
      debugPrint('[LocalMusicService] 调起原生目录选择器异常: $e');
      return null;
    }
    return null;
  }

  /// 申请系统音频读取权限（Android 13+ READ_MEDIA_AUDIO / 旧版 READ_EXTERNAL_STORAGE）
  Future<bool> ensureAudioPermission() async {
    if (kIsWeb) return false;
    if (!_isAndroidRuntime) return true;
    try {
      final hasPerm =
          await _androidAudioChannel.invokeMethod<bool>('hasAudioPermission');
      if (hasPerm == true) return true;
      final granted = await _androidAudioChannel
          .invokeMethod<bool>('requestAudioPermission');
      return granted == true;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      debugPrint('[LocalMusicService] 音频权限申请异常: $e');
      return false;
    } catch (e) {
      debugPrint('[LocalMusicService] 音频权限检测异常: $e');
      return false;
    }
  }

  /// 收集平台自动探测的本地扫描目录列表（按规范化路径去重）
  List<String> resolveScanDirectories({
    List<String>? customDirectories,
    bool? includeSystemDirectories,
  }) {
    if (kIsWeb) return const [];
    final dirs = <String>[];
    final seenNorm = <String>{};

    void addDir(String raw) {
      final clean = raw.trim();
      if (clean.isEmpty) return;
      final norm = normalizeTrackPath(clean);
      if (seenNorm.add(norm)) {
        dirs.add(clean);
      }
    }

    for (final d in customDirectories ?? _scannedDirectories) {
      addDir(d);
    }

    final isFlutterTest = !kIsWeb && Platform.environment.containsKey('FLUTTER_TEST');
    final shouldIncludeSystem = includeSystemDirectories ??
        (debugHomeOverride != null ||
            debugForceAndroidOverride == true ||
            !isFlutterTest);

    if (!shouldIncludeSystem) {
      return dirs;
    }

    if (_isAndroidRuntime) {
      for (final d in _androidCommonDirectories) {
        addDir(d);
      }
    } else if (_isDesktopRuntime) {
      final home = debugHomeOverride ??
          Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          '';
      if (home.trim().isNotEmpty) {
        addDir(p.join(home, 'Music'));
        addDir(p.join(home, 'Downloads'));
        addDir(p.join(home, 'Desktop'));
      }
    }
    return dirs;
  }

  /// 深度扫描本地音频候选列表（Android MediaStore + 多目录扫描，严格按过滤规则筛选）
  Future<List<LocalScanCandidate>> scanCandidates({
    LocalScanFilterConfig? config,
    List<String>? directories,
    bool? includeSystemDirectories,
    void Function(int count, String currentDir)? onProgress,
  }) async {
    if (kIsWeb) return const [];

    final effectiveConfig = config ?? getFilterConfig();
    final candidateByNormPath = <String, LocalScanCandidate>{};
    final existingLibraryNorms = <String>{
      for (final t in _localTracks)
        if (t.localPath != null && t.localPath!.isNotEmpty)
          normalizeTrackPath(t.localPath!),
    };

    // 1. Android 端优先申请 READ_MEDIA_AUDIO 权限并查询 MediaStore 全机音频库
    if (_isAndroidRuntime) {
      await ensureAudioPermission();
      onProgress?.call(0, 'Android MediaStore 全机音频库');
      try {
        final rawItems = await _windowChannel
            .invokeMethod<List<dynamic>>('queryMediaStoreAudio');
        if (rawItems != null) {
          for (final rawItem in rawItems) {
            if (rawItem is! Map) continue;
            final path = rawItem['path']?.toString().trim() ?? '';
            if (path.isEmpty) continue;

            final ext = p.extension(path).toLowerCase();
            int sizeBytes = (rawItem['sizeBytes'] as num?)?.toInt() ?? 0;
            if (sizeBytes <= 0) {
              try {
                final f = File(path);
                if (await f.exists()) {
                  sizeBytes = await f.length();
                }
              } catch (_) {}
            }
            final durationMs = (rawItem['durationMs'] as num?)?.toInt() ?? 0;

            if (!effectiveConfig.matchesCriteria(
              extension: ext,
              sizeBytes: sizeBytes,
              durationMs: durationMs,
            )) {
              continue;
            }

            final normPath = normalizeTrackPath(path);
            if (candidateByNormPath.containsKey(normPath)) continue;

            final fallbackMeta = _parseFileNameAndAlbum(path);
            final rawTitle = rawItem['title']?.toString().trim() ?? '';
            final rawArtist = rawItem['artist']?.toString().trim() ?? '';
            final rawAlbum = rawItem['album']?.toString().trim() ?? '';

            final title = rawTitle.isNotEmpty ? rawTitle : fallbackMeta.title;
            final artist =
                (rawArtist.isNotEmpty && !isPlaceholderArtist(rawArtist))
                    ? rawArtist
                    : fallbackMeta.artist;
            final album = rawAlbum.isNotEmpty ? rawAlbum : fallbackMeta.album;
            final lrcLyrics = await extractLocalLyricsFromFile(File(path));

            final track = Track(
              id: buildStableTrackId(path),
              title: title,
              artist: artist,
              album: album,
              duration: Duration(milliseconds: durationMs > 0 ? durationMs : 0),
              coverUrl: '',
              source: 'local',
              localPath: path,
              audioUrl: null,
              lyrics: lrcLyrics.isNotEmpty
                  ? List<LyricLine>.unmodifiable(lrcLyrics)
                  : const [],
            );

            final folderPath = normalizeTrackPath(p.dirname(path));
            candidateByNormPath[normPath] = LocalScanCandidate(
              track: track,
              filePath: path,
              folderPath: folderPath,
              extension: ext,
              sizeBytes: sizeBytes,
              isLossless: isLosslessExtension(ext),
              selected: true,
              alreadyInLibrary: existingLibraryNorms.contains(normPath),
            );
            onProgress?.call(candidateByNormPath.length, folderPath);
          }
        }
      } on MissingPluginException {
        debugPrint('[LocalMusicService] queryMediaStoreAudio 通道未注册，回退目录扫描');
      } on PlatformException catch (e) {
        debugPrint('[LocalMusicService] queryMediaStoreAudio 调用失败: $e');
      } catch (e) {
        debugPrint('[LocalMusicService] MediaStore 扫描异常: $e');
      }
    }

    // 2. 叠加平台常见目录与用户配置目录扫描（逐目录独立 try/catch 防沙箱无权限中断）
    final scanDirs = resolveScanDirectories(
      customDirectories: directories,
      includeSystemDirectories: includeSystemDirectories,
    );

    for (final dirPath in scanDirs) {
      onProgress?.call(candidateByNormPath.length, dirPath);
      try {
        final dir = Directory(dirPath);
        if (!await dir.exists()) continue;

        await for (final entity in dir
            .list(recursive: true, followLinks: false)
            .handleError((Object error) {
          debugPrint('[LocalMusicService] 扫描子目录受限跳过($dirPath): $error');
        })) {
          if (entity is! File) continue;
          final filePath = entity.path;
          final normPath = normalizeTrackPath(filePath);
          if (candidateByNormPath.containsKey(normPath)) continue;

          final ext = p.extension(filePath).toLowerCase();
          if (!effectiveConfig.matchesExtension(ext)) continue;

          int sizeBytes = 0;
          try {
            sizeBytes = await entity.length();
          } catch (_) {
            continue;
          }
          if (effectiveConfig.minBytes > 0 &&
              sizeBytes < effectiveConfig.minBytes) {
            continue;
          }

          Track track;
          try {
            track = await parseAudioFileAsync(entity);
          } catch (e) {
            debugPrint('[LocalMusicService] 解析候选音频失败($filePath): $e');
            continue;
          }

          if (!effectiveConfig.matchesCriteria(
            extension: ext,
            sizeBytes: sizeBytes,
            durationMs: track.duration.inMilliseconds,
          )) {
            continue;
          }

          final folderPath = normalizeTrackPath(p.dirname(filePath));
          candidateByNormPath[normPath] = LocalScanCandidate(
            track: track,
            filePath: filePath,
            folderPath: folderPath,
            extension: ext,
            sizeBytes: sizeBytes,
            isLossless: isLosslessExtension(ext),
            selected: true,
            alreadyInLibrary: existingLibraryNorms.contains(normPath),
          );
          onProgress?.call(candidateByNormPath.length, dirPath);
        }
      } catch (e) {
        debugPrint('[LocalMusicService] 目录受限或扫描异常已跳过($dirPath): $e');
      }
    }

    final results = candidateByNormPath.values.toList()
      ..sort((a, b) => a.filePath.compareTo(b.filePath));
    return results;
  }

  /// 批量将勾选的扫描候选曲目去重入库并持久化
  Future<int> importCandidates(List<LocalScanCandidate> selected) async {
    final existingIds = <String>{for (final t in _localTracks) t.id};
    final existingPaths = <String>{
      for (final t in _localTracks)
        if (t.localPath != null && t.localPath!.isNotEmpty)
          normalizeTrackPath(t.localPath!),
    };

    int addedCount = 0;
    for (final candidate in selected) {
      if (!candidate.selected) continue;
      final track = candidate.track;
      final normPath = normalizeTrackPath(candidate.filePath);
      if (existingIds.contains(track.id) || existingPaths.contains(normPath)) {
        continue;
      }
      existingIds.add(track.id);
      existingPaths.add(normPath);
      _localTracks.add(track);
      addedCount++;
    }

    if (addedCount > 0) {
      await StorageService.instance.saveLocalTracks(_localTracks);
      notifyListeners();
    }
    return addedCount;
  }

  /// 批量移除指定 ID 的本地曲目并持久化
  Future<int> removeLocalTracksByIds(Set<String> trackIds) async {
    if (trackIds.isEmpty) return 0;
    final before = _localTracks.length;
    _localTracks.removeWhere((t) => trackIds.contains(t.id));
    final removedCount = before - _localTracks.length;
    if (removedCount > 0) {
      await StorageService.instance.saveLocalTracks(_localTracks);
      notifyListeners();
    }
    return removedCount;
  }

  /// 扫描全部已配置的本地目录（向后兼容接口）
  Future<int> scanAllConfiguredDirectories({
    bool recursive = true,
    bool? filterFragments,
  }) async {
    if (kIsWeb) return 0;
    int totalAdded = 0;
    for (final dirPath in List<String>.of(_scannedDirectories)) {
      totalAdded += await scanDirectory(
        dirPath,
        recursive: recursive,
        filterFragments: filterFragments,
      );
    }
    return totalAdded;
  }

  /// 异步流式扫描指定本地目录（避免同步 listSync 阻塞主线程；真机默认过滤 <64KB 或 <5s 提示音碎片）
  Future<int> scanDirectory(
    String dirPath, {
    bool recursive = true,
    bool? filterFragments,
  }) async {
    if (kIsWeb) return 0;
    final dir = Directory(dirPath);
    if (!await dir.exists()) {
      debugPrint('[LocalMusicService] 目录不存在: $dirPath');
      return 0;
    }

    if (!_scannedDirectories.contains(dirPath)) {
      _scannedDirectories.add(dirPath);
      await StorageService.instance.saveLocalDirectories(_scannedDirectories);
    }

    final shouldFilter = filterFragments ??
        (!kIsWeb && !Platform.environment.containsKey('FLUTTER_TEST'));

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
      notifyListeners();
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
      lyrics: const [],
    );
  }

  /// 异步解析音频基础头信息（时长 / ID3 / FLAC / M4A 标签与内嵌歌词）与同级 `.lrc` 歌词文件
  Future<Track> parseAudioFileAsync(File file) async {
    final parsed = _parseFileNameAndAlbum(file.path);
    final id = buildStableTrackId(file.path);
    final headerMeta = await _readAudioHeaderMetadata(file);
    final lrcLyrics = await _readSiblingLrcFile(file);

    final title = (headerMeta.title != null && headerMeta.title!.isNotEmpty)
        ? headerMeta.title!
        : parsed.title;
    final artist = (headerMeta.artist != null &&
            headerMeta.artist!.isNotEmpty &&
            !isPlaceholderArtist(headerMeta.artist))
        ? headerMeta.artist!
        : parsed.artist;
    final album = (headerMeta.album != null && headerMeta.album!.isNotEmpty)
        ? headerMeta.album!
        : parsed.album;
    final resolvedLyrics =
        lrcLyrics.isNotEmpty ? lrcLyrics : headerMeta.lyrics;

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
      lyrics: resolvedLyrics.isNotEmpty
          ? List<LyricLine>.unmodifiable(resolvedLyrics)
          : const [],
    );
  }

  static final RegExp _leadingTrackNumberPattern = RegExp(
    r'^(?:\[\d{1,3}\]\s*|\(\d{1,3}\)\s*|【\d{1,3}】\s*|\d{1,3}\s*[\.、]\s*|\d{1,3}\s+-\s+|\d{1,2}\s*[-_]\s*)',
  );
  static final RegExp _letterOrCjkPattern = RegExp(
    r'[a-zA-Z\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]',
  );
  static final RegExp _digitsOnlyPattern = RegExp(r'^\d+$');

  ({String title, String artist, String album}) _parseFileNameAndAlbum(
    String filePath,
  ) {
    final filenameWithoutExt = p.basenameWithoutExtension(filePath).trim();
    final ext = p.extension(filePath).replaceAll('.', '').toUpperCase();

    var cleanName = filenameWithoutExt;
    final numberMatch = _leadingTrackNumberPattern.firstMatch(cleanName);
    if (numberMatch != null) {
      final candidate = cleanName.substring(numberMatch.end).trim();
      // 若剥离前导曲目号后为空（如 `1997.mp3` 或 `01.mp3`），保留原文件名避免误伤
      if (candidate.isNotEmpty) {
        cleanName = candidate;
      }
    }

    String artist = '本地音乐';
    String title = cleanName;

    // 依次支持 ' - ' -> '_' -> 紧凑单个 '-'（左右均含中文或字母且左侧非纯数字）
    if (cleanName.contains(' - ')) {
      final parts = cleanName.split(' - ');
      if (parts.length >= 2) {
        artist = parts[0].trim();
        title = parts.sublist(1).join(' - ').trim();
      }
    } else if (cleanName.contains('_')) {
      final parts = cleanName.split('_');
      if (parts.length >= 2) {
        artist = parts[0].trim();
        title = parts.sublist(1).join('_').trim();
      }
    } else {
      final firstDash = cleanName.indexOf('-');
      final lastDash = cleanName.lastIndexOf('-');
      if (firstDash > 0 &&
          firstDash == lastDash &&
          firstDash < cleanName.length - 1) {
        final left = cleanName.substring(0, firstDash).trim();
        final right = cleanName.substring(firstDash + 1).trim();
        if (left.isNotEmpty &&
            right.isNotEmpty &&
            !_digitsOnlyPattern.hasMatch(left) &&
            _letterOrCjkPattern.hasMatch(left) &&
            _letterOrCjkPattern.hasMatch(right)) {
          artist = left;
          title = right;
        }
      }
    }

    return (
      title: title.isNotEmpty ? title : '未知音频',
      artist: artist.isNotEmpty ? artist : '本地音乐',
      album: ext.isNotEmpty ? '本地 $ext 离线曲库' : '本地离线曲库',
    );
  }

  static const int _maxLrcFileBytes = 1024 * 1024;
  static const int _maxEmbeddedLyricBytes = 512 * 1024;
  static const int _maxId3TextFrameBytes = 4096;
  static const int _maxId3TagScanBytes = 8 * 1024 * 1024;

  /// 解析原始歌词文本：优先尝试 LRC 时间轴解析；若无时间轴且非空行数 >= 2，按每行 4s 转为滚动行
  static List<LyricLine> _parseRawLyricText(String raw) {
    final cleaned = raw.replaceAll('\x00', '').trim();
    if (cleaned.isEmpty) return const [];
    final lrcLines = LyricLine.parseLrc(cleaned);
    if (lrcLines.isNotEmpty) {
      return List<LyricLine>.unmodifiable(lrcLines);
    }
    final nonEmptyLines = cleaned
        .split(RegExp(r'\r\n|\r|\n'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (nonEmptyLines.length < 2) return const [];
    return List<LyricLine>.unmodifiable([
      for (int i = 0; i < nonEmptyLines.length; i++)
        LyricLine(
          time: Duration(seconds: i * 4),
          text: nonEmptyLines[i],
        ),
    ]);
  }

  String _decodeUtf16TextFull(List<int> bytes, {required bool bigEndian}) {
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
      if (codeUnit != 0) {
        units.add(codeUnit);
      }
    }
    return String.fromCharCodes(units);
  }

  String _decodeLrcBytes(List<int> bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3), allowMalformed: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16TextFull(bytes.sublist(2), bigEndian: false);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16TextFull(bytes.sublist(2), bigEndian: true);
    }
    try {
      return utf8.decode(bytes, allowMalformed: false);
    } catch (_) {
      return utf8.decode(bytes, allowMalformed: true);
    }
  }

  /// 异步读取同目录 `.lrc` 歌词文件（优先 fast-path 同名检查，未命中则列目录忽略大小写与歌名/歌手名匹配）
  Future<List<LyricLine>> _readSiblingLrcFile(File audioFile) async {
    try {
      final dirPath = p.dirname(audioFile.path);
      final baseName = p.basenameWithoutExtension(audioFile.path);
      File? matchedLrc;

      final fastLower = File(p.join(dirPath, '$baseName.lrc'));
      if (await fastLower.exists()) {
        matchedLrc = fastLower;
      } else {
        final fastUpper = File(p.join(dirPath, '$baseName.LRC'));
        if (await fastUpper.exists()) {
          matchedLrc = fastUpper;
        }
      }

      if (matchedLrc == null) {
        final dir = Directory(dirPath);
        if (await dir.exists()) {
          final parsed = _parseFileNameAndAlbum(audioFile.path);
          final targetBaseLower = '${baseName.toLowerCase()}.lrc';
          final targetArtistTitleLower =
              (!isPlaceholderArtist(parsed.artist) && parsed.title.isNotEmpty)
                  ? '${parsed.artist.toLowerCase()} - ${parsed.title.toLowerCase()}.lrc'
                  : null;
          final targetTitleLower = parsed.title.isNotEmpty
              ? '${parsed.title.toLowerCase()}.lrc'
              : null;

          File? artistTitleMatch;
          File? titleMatch;
          await for (final entity in dir
              .list(followLinks: false)
              .handleError((Object _) {})) {
            if (entity is! File) continue;
            final nameLower = p.basename(entity.path).toLowerCase();
            if (!nameLower.endsWith('.lrc')) continue;
            if (nameLower == targetBaseLower) {
              matchedLrc = entity;
              break;
            }
            if (targetArtistTitleLower != null &&
                nameLower == targetArtistTitleLower &&
                artistTitleMatch == null) {
              artistTitleMatch = entity;
            } else if (targetTitleLower != null &&
                nameLower == targetTitleLower &&
                titleMatch == null) {
              titleMatch = entity;
            }
          }
          matchedLrc ??= artistTitleMatch ?? titleMatch;
        }
      }

      if (matchedLrc == null) return const [];
      final len = await matchedLrc.length();
      // 防止异常超大文件误命名 .lrc 占满内存（上限 1MB）
      if (len <= 0 || len > _maxLrcFileBytes) return const [];
      final bytes = await matchedLrc.readAsBytes();
      final content = _decodeLrcBytes(bytes);
      return LyricLine.parseLrc(content);
    } catch (_) {
      return const [];
    }
  }

  /// 轻量读取常见音频格式头部（WAV / FLAC / MP3 CBR+VBR / M4A）计算真实时长与基础标签/内嵌歌词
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
        return await _parseFlacHeader(raf, fileLen, headBytes);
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
      try {
        await raf?.close();
      } catch (_) {}
    }
    return const _AudioHeaderMetadata();
  }

  static int _readUint32BE(List<int> b, int o) =>
      ((b[o] & 0xFF) << 24) |
      ((b[o + 1] & 0xFF) << 16) |
      ((b[o + 2] & 0xFF) << 8) |
      (b[o + 3] & 0xFF);

  static int _readUint32LE(List<int> b, int o) =>
      (b[o] & 0xFF) |
      ((b[o + 1] & 0xFF) << 8) |
      ((b[o + 2] & 0xFF) << 16) |
      ((b[o + 3] & 0xFF) << 24);

  Future<({String type, int headerLen, int boxSize})?> _readIsoBoxHeader(
    RandomAccessFile raf,
    int offset,
    int parentEnd,
  ) async {
    if (offset < 0 || offset + 8 > parentEnd) return null;
    await raf.setPosition(offset);
    final toRead = math.min(16, parentEnd - offset);
    final header = await raf.read(toRead);
    if (header.length < 8) return null;
    final rawSize = _readUint32BE(header, 0);
    final boxType = String.fromCharCodes(header.sublist(4, 8));
    int boxSize = rawSize;
    int headerLen = 8;
    if (rawSize == 1) {
      if (header.length < 16) return null;
      final hi = _readUint32BE(header, 8);
      final lo = _readUint32BE(header, 12);
      if ((hi & 0x80000000) != 0) return null;
      boxSize = (hi << 32) | lo;
      headerLen = 16;
    } else if (rawSize == 0) {
      boxSize = parentEnd - offset;
    }
    if (boxSize < headerLen || boxSize > parentEnd - offset) return null;
    return (type: boxType, headerLen: headerLen, boxSize: boxSize);
  }

  Future<_AudioHeaderMetadata> _parseM4aHeader(
    RandomAccessFile raf,
    int fileLen,
  ) async {
    Duration duration = Duration.zero;
    String? title;
    String? artist;
    String? album;
    List<LyricLine> lyrics = const [];

    int offset = 0;
    int steps = 0;
    while (offset + 8 <= fileLen && steps < 64) {
      steps++;
      final box = await _readIsoBoxHeader(raf, offset, fileLen);
      if (box == null) break;

      if (box.type == 'moov') {
        var cur = offset + box.headerLen;
        final moovEnd = offset + box.boxSize;
        int innerSteps = 0;
        while (cur + 8 <= moovEnd && innerSteps < 64) {
          innerSteps++;
          final child = await _readIsoBoxHeader(raf, cur, moovEnd);
          if (child == null) break;

          if (child.type == 'mvhd' && duration == Duration.zero) {
            await raf.setPosition(cur + child.headerLen);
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
                final hi = _readUint32BE(mvhdBody, 24);
                final lo = _readUint32BE(mvhdBody, 28);
                if ((hi & 0x80000000) == 0) {
                  durationUnits = (hi << 32) | lo;
                }
              }
              if (timescale > 0 &&
                  durationUnits > 0 &&
                  durationUnits < (1 << 48)) {
                final durationMs = (durationUnits * 1000) ~/ timescale;
                duration = Duration(milliseconds: durationMs);
              }
            }
          } else if (child.type == 'udta') {
            final metaRes = await _parseM4aUdtaMetadata(
              raf,
              cur + child.headerLen,
              cur + child.boxSize,
            );
            title ??= metaRes.title;
            artist ??= metaRes.artist;
            album ??= metaRes.album;
            if (lyrics.isEmpty && metaRes.lyrics.isNotEmpty) {
              lyrics = metaRes.lyrics;
            }
          } else if (child.type == 'meta') {
            final metaRes = await _parseM4aMetaBox(
              raf,
              cur + child.headerLen,
              cur + child.boxSize,
            );
            title ??= metaRes.title;
            artist ??= metaRes.artist;
            album ??= metaRes.album;
            if (lyrics.isEmpty && metaRes.lyrics.isNotEmpty) {
              lyrics = metaRes.lyrics;
            }
          }
          cur += child.boxSize;
        }
        break;
      }
      offset += box.boxSize;
    }

    return _AudioHeaderMetadata(
      duration: duration,
      title: title,
      artist: artist,
      album: album,
      lyrics: lyrics,
    );
  }

  Future<_AudioHeaderMetadata> _parseM4aUdtaMetadata(
    RandomAccessFile raf,
    int start,
    int end,
  ) async {
    var cur = start;
    int steps = 0;
    while (cur + 8 <= end && steps < 32) {
      steps++;
      final child = await _readIsoBoxHeader(raf, cur, end);
      if (child == null) break;
      if (child.type == 'meta') {
        return await _parseM4aMetaBox(
          raf,
          cur + child.headerLen,
          cur + child.boxSize,
        );
      }
      cur += child.boxSize;
    }
    return const _AudioHeaderMetadata();
  }

  Future<_AudioHeaderMetadata> _parseM4aMetaBox(
    RandomAccessFile raf,
    int metaContentStart,
    int metaEnd,
  ) async {
    if (metaContentStart + 8 > metaEnd) return const _AudioHeaderMetadata();
    await raf.setPosition(metaContentStart);
    final probe = await raf.read(8);
    if (probe.length < 8) return const _AudioHeaderMetadata();

    // 标准 MP4 FullBox 的 meta 头含 4B version/flags，兼容极少数未写这 4B 直接放子盒的文件
    final directTag = String.fromCharCodes(probe.sublist(4, 8));
    final hasNoVersionFlags =
        directTag == 'hdlr' || directTag == 'ilst' || directTag == 'keys';
    var cur = hasNoVersionFlags ? metaContentStart : metaContentStart + 4;

    int steps = 0;
    while (cur + 8 <= metaEnd && steps < 32) {
      steps++;
      final child = await _readIsoBoxHeader(raf, cur, metaEnd);
      if (child == null) break;
      if (child.type == 'ilst') {
        return await _parseM4aIlstBox(
          raf,
          cur + child.headerLen,
          cur + child.boxSize,
        );
      }
      cur += child.boxSize;
    }
    return const _AudioHeaderMetadata();
  }

  Future<_AudioHeaderMetadata> _parseM4aIlstBox(
    RandomAccessFile raf,
    int ilstStart,
    int ilstEnd,
  ) async {
    String? title;
    String? artist;
    String? album;
    List<LyricLine> lyrics = const [];

    var cur = ilstStart;
    int steps = 0;
    while (cur + 8 <= ilstEnd && steps < 64) {
      steps++;
      final item = await _readIsoBoxHeader(raf, cur, ilstEnd);
      if (item == null) break;

      final type = item.type;
      // 跳过封面图片盒 covr 与非目标大盒，防止读取图片造成多余 I/O 与 OOM
      final isLyricAtom = type == '\u00A9lyr';
      final isTextAtom =
          type == '\u00A9nam' || type == '\u00A9ART' || type == '\u00A9alb';
      final maxItemSize =
          isLyricAtom ? _maxEmbeddedLyricBytes : _maxId3TextFrameBytes * 4;

      if (type != 'covr' &&
          (isLyricAtom || isTextAtom) &&
          item.boxSize <= maxItemSize) {
        final itemText = await _readM4aIlstItemText(
          raf,
          cur + item.headerLen,
          cur + item.boxSize,
          maxBodyBytes: maxItemSize,
        );
        if (itemText != null && itemText.isNotEmpty) {
          if (type == '\u00A9nam') {
            title ??= itemText;
          } else if (type == '\u00A9ART') {
            artist ??= itemText;
          } else if (type == '\u00A9alb') {
            album ??= itemText;
          } else if (type == '\u00A9lyr' && lyrics.isEmpty) {
            lyrics = _parseRawLyricText(itemText);
          }
        }
      }
      cur += item.boxSize;
    }

    return _AudioHeaderMetadata(
      title: title,
      artist: artist,
      album: album,
      lyrics: lyrics,
    );
  }

  Future<String?> _readM4aIlstItemText(
    RandomAccessFile raf,
    int start,
    int end, {
    required int maxBodyBytes,
  }) async {
    var cur = start;
    int steps = 0;
    while (cur + 8 <= end && steps < 16) {
      steps++;
      final dataBox = await _readIsoBoxHeader(raf, cur, end);
      if (dataBox == null) break;
      final bodyLen = dataBox.boxSize - dataBox.headerLen;
      if (dataBox.type == 'data' && bodyLen > 8 && bodyLen <= maxBodyBytes) {
        await raf.setPosition(cur + dataBox.headerLen);
        final body = await raf.read(bodyLen);
        if (body.length > 8) {
          final dataType = _readUint32BE(body, 0) & 0x00FFFFFF;
          if (dataType == 0 || dataType == 1 || dataType == 2) {
            final textBytes = body.sublist(8);
            final decoded = dataType == 2
                ? _decodeUtf16TextFull(textBytes, bigEndian: true)
                : utf8.decode(textBytes, allowMalformed: true);
            final cleaned = decoded.replaceAll('\x00', '').trim();
            if (cleaned.isNotEmpty) return cleaned;
          }
        }
      }
      cur += dataBox.boxSize;
    }
    return null;
  }

  Future<_AudioHeaderMetadata> _parseFlacHeader(
    RandomAccessFile raf,
    int fileLen,
    List<int> headBytes,
  ) async {
    if (fileLen < 42 || headBytes.length < 4) {
      return const _AudioHeaderMetadata();
    }
    if (headBytes[0] != 0x66 ||
        headBytes[1] != 0x4C ||
        headBytes[2] != 0x61 ||
        headBytes[3] != 0x43) {
      return const _AudioHeaderMetadata();
    }

    Duration duration = Duration.zero;
    String? title;
    String? artist;
    String? album;
    List<LyricLine> primaryLyrics = const [];
    List<LyricLine> fallbackLyrics = const [];

    int offset = 4;
    int blocksRead = 0;
    bool isLast = false;

    while (!isLast && blocksRead < 16 && offset + 4 <= fileLen) {
      await raf.setPosition(offset);
      final bh = await raf.read(4);
      if (bh.length < 4) break;

      isLast = (bh[0] & 0x80) != 0;
      final blockType = bh[0] & 0x7F;
      final blockLen = (bh[1] << 16) | (bh[2] << 8) | bh[3];
      final bodyStart = offset + 4;
      if (blockLen < 0 || bodyStart + blockLen > fileLen) break;
      blocksRead++;

      if (blockType == 0 && blockLen >= 18) {
        final info = await raf.read(math.min(blockLen, 34));
        if (info.length >= 18) {
          // STREAMINFO 偏移 +10..+17 共 8 字节包含：
          // 20-bit sampleRate | 3-bit channels | 5-bit bps | 36-bit totalSamples
          const s = 10;
          final sampleRate = (info[s] << 12) |
              (info[s + 1] << 4) |
              ((info[s + 2] >> 4) & 0x0F);
          final totalSamples = ((info[s + 3] & 0x0F) << 32) |
              (info[s + 4] << 24) |
              (info[s + 5] << 16) |
              (info[s + 6] << 8) |
              info[s + 7];
          if (sampleRate > 0 && totalSamples > 0) {
            duration = Duration(
              milliseconds: (totalSamples * 1000) ~/ sampleRate,
            );
          }
        }
      } else if (blockType == 4 &&
          blockLen > 0 &&
          blockLen <= _maxEmbeddedLyricBytes) {
        final commentBytes = await raf.read(blockLen);
        if (commentBytes.length == blockLen) {
          var pos = 0;
          if (pos + 4 <= commentBytes.length) {
            final vendorLen = _readUint32LE(commentBytes, pos);
            pos += 4;
            if (vendorLen >= 0 && pos + vendorLen + 4 <= commentBytes.length) {
              pos += vendorLen;
              final commentCount = _readUint32LE(commentBytes, pos);
              pos += 4;
              for (int i = 0;
                  i < commentCount && i < 512 && pos + 4 <= commentBytes.length;
                  i++) {
                final itemLen = _readUint32LE(commentBytes, pos);
                pos += 4;
                if (itemLen < 0 || pos + itemLen > commentBytes.length) break;
                final entry = utf8.decode(
                  commentBytes.sublist(pos, pos + itemLen),
                  allowMalformed: true,
                );
                pos += itemLen;

                final eqIdx = entry.indexOf('=');
                if (eqIdx <= 0) continue;
                final key = entry.substring(0, eqIdx).trim().toUpperCase();
                final val = entry.substring(eqIdx + 1).trim();
                if (val.isEmpty) continue;

                if (key == 'TITLE') {
                  title ??= val;
                } else if (key == 'ARTIST') {
                  artist ??= val;
                } else if (key == 'ALBUM') {
                  album ??= val;
                } else if (key == 'LYRICS') {
                  final parsed = _parseRawLyricText(val);
                  if (parsed.isNotEmpty) {
                    primaryLyrics = parsed;
                  }
                } else if (key == 'UNSYNCEDLYRICS') {
                  final parsed = _parseRawLyricText(val);
                  if (parsed.isNotEmpty && fallbackLyrics.isEmpty) {
                    fallbackLyrics = parsed;
                  }
                }
              }
            }
          }
        }
      }

      offset = bodyStart + blockLen;
    }

    return _AudioHeaderMetadata(
      duration: duration,
      title: title,
      artist: artist,
      album: album,
      lyrics: primaryLyrics.isNotEmpty ? primaryLyrics : fallbackLyrics,
    );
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
    final scanBytes = fileLen < 8192
        ? headBytes
        : await () async {
            await raf.setPosition(0);
            return await raf.read(8192);
          }();

    while (offset + 8 <= scanBytes.length) {
      final chunkId = String.fromCharCodes(scanBytes.sublist(offset, offset + 4));
      final chunkSize = _readUint32LE(scanBytes, offset + 4);
      final dataStart = offset + 8;

      if (chunkId == 'fmt ' && dataStart + 12 <= scanBytes.length) {
        byteRate = _readUint32LE(scanBytes, dataStart + 8);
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

  static bool _isValidId3FrameId(List<int> bytes) {
    if (bytes.length < 4) return false;
    for (int i = 0; i < 4; i++) {
      final c = bytes[i];
      final isUpper = c >= 0x41 && c <= 0x5A;
      final isLower = c >= 0x61 && c <= 0x7A;
      final isDigit = c >= 0x30 && c <= 0x39;
      if (!isUpper && !isLower && !isDigit) return false;
    }
    return true;
  }

  static List<int> _undoId3Unsynchronisation(List<int> bytes) {
    final result = <int>[];
    for (int i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      result.add(b);
      if (b == 0xFF && i + 1 < bytes.length && bytes[i + 1] == 0x00) {
        i++;
      }
    }
    return result;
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
    List<LyricLine> lyrics = const [];

    if (headBytes.length >= 10 &&
        headBytes[0] == 0x49 &&
        headBytes[1] == 0x44 &&
        headBytes[2] == 0x33) {
      final majorVer = headBytes[3];
      final headerFlags = headBytes[5];
      final tagSize = ((headBytes[6] & 0x7F) << 21) |
          ((headBytes[7] & 0x7F) << 14) |
          ((headBytes[8] & 0x7F) << 7) |
          (headBytes[9] & 0x7F);
      final tagEnd = math.min(10 + tagSize, fileLen);
      final hasFooter = (headerFlags & 0x10) != 0;
      audioOffset = 10 + tagSize + (hasFooter ? 10 : 0);

      if (majorVer == 3 || majorVer == 4) {
        int pos = 10;
        if ((headerFlags & 0x40) != 0 && pos + 4 <= tagEnd) {
          await raf.setPosition(pos);
          final extLenBytes = await raf.read(4);
          if (extLenBytes.length == 4) {
            final extSize = majorVer == 4
                ? (((extLenBytes[0] & 0x7F) << 21) |
                    ((extLenBytes[1] & 0x7F) << 14) |
                    ((extLenBytes[2] & 0x7F) << 7) |
                    (extLenBytes[3] & 0x7F))
                : _readUint32BE(extLenBytes, 0);
            final nextPos = majorVer == 4 ? pos + extSize : pos + 4 + extSize;
            if (extSize >= 0 && nextPos > pos && nextPos <= tagEnd) {
              pos = nextPos;
            }
          }
        }

        final tagLimit = math.min(tagEnd, _maxId3TagScanBytes);
        final globalUnsync = majorVer == 3 && (headerFlags & 0x80) != 0;
        int framesRead = 0;

        while (pos + 10 <= tagLimit && framesRead < 64) {
          await raf.setPosition(pos);
          final fh = await raf.read(10);
          if (fh.length < 10) break;
          if (fh[0] == 0 && fh[1] == 0 && fh[2] == 0 && fh[3] == 0) break;
          if (!_isValidId3FrameId(fh)) break;

          final frameId = String.fromCharCodes(fh.sublist(0, 4));
          final frameSize = majorVer == 4
              ? (((fh[4] & 0x7F) << 21) |
                  ((fh[5] & 0x7F) << 14) |
                  ((fh[6] & 0x7F) << 7) |
                  (fh[7] & 0x7F))
              : _readUint32BE(fh, 4);
          if (frameSize <= 0 || pos + 10 + frameSize > tagLimit) break;

          final frameFlags2 = fh[9];
          framesRead++;

          final isCompressedOrEncrypted = majorVer == 4
              ? (frameFlags2 & 0x0C) != 0
              : (frameFlags2 & 0xC0) != 0;
          final frameUnsync =
              globalUnsync || (majorVer == 4 && (frameFlags2 & 0x02) != 0);

          if (!isCompressedOrEncrypted) {
            if ((frameId == 'TIT2' || frameId == 'TPE1' || frameId == 'TALB') &&
                frameSize <= _maxId3TextFrameBytes) {
              List<int> payload = await raf.read(frameSize);
              if (payload.length == frameSize) {
                if (frameUnsync) {
                  payload = _undoId3Unsynchronisation(payload);
                }
                if (majorVer == 4 &&
                    (frameFlags2 & 0x01) != 0 &&
                    payload.length > 4) {
                  payload = payload.sublist(4);
                }
                final text = _decodeId3TextFrame(payload);
                if (text != null && text.isNotEmpty) {
                  if (frameId == 'TIT2') title ??= text;
                  if (frameId == 'TPE1') artist ??= text;
                  if (frameId == 'TALB') album ??= text;
                }
              }
            } else if (frameId == 'USLT' &&
                frameSize <= _maxEmbeddedLyricBytes) {
              List<int> payload = await raf.read(frameSize);
              if (payload.length == frameSize) {
                if (frameUnsync) {
                  payload = _undoId3Unsynchronisation(payload);
                }
                final rawLyrics = _decodeId3UsltFrame(
                  payload,
                  majorVer: majorVer,
                  frameFlags2: frameFlags2,
                );
                if (rawLyrics != null && rawLyrics.isNotEmpty) {
                  final parsed = _parseRawLyricText(rawLyrics);
                  if (parsed.isNotEmpty && lyrics.isEmpty) {
                    lyrics = parsed;
                  }
                }
              }
            }
          }

          // APIC 等大帧或非目标帧不读取体内容，直接推进偏移并在下一轮 setPosition 跳过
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
      lyrics: lyrics,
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

  String? _decodeId3UsltFrame(
    List<int> payload, {
    required int majorVer,
    required int frameFlags2,
  }) {
    int offset = 0;
    if (majorVer == 4 && (frameFlags2 & 0x01) != 0) {
      if (payload.length <= 4) return null;
      offset += 4;
    }
    if (offset + 4 >= payload.length) return null;
    final encoding = payload[offset];
    // 跳过 1B encoding + 3B language
    offset += 4;

    int textStart = -1;
    if (encoding == 0 || encoding == 3) {
      for (int i = offset; i < payload.length; i++) {
        if (payload[i] == 0x00) {
          textStart = i + 1;
          break;
        }
      }
    } else if (encoding == 1 || encoding == 2) {
      for (int i = offset; i + 1 < payload.length; i += 2) {
        if (payload[i] == 0x00 && payload[i + 1] == 0x00) {
          textStart = i + 2;
          break;
        }
      }
    } else {
      return null;
    }

    if (textStart < 0 || textStart >= payload.length) return null;
    final body = payload.sublist(textStart);
    if (body.isEmpty) return null;
    try {
      String raw;
      if (encoding == 0) {
        raw = _decodeLatin1OrUtf8(body);
      } else if (encoding == 3) {
        raw = utf8.decode(body, allowMalformed: true);
      } else {
        raw = _decodeUtf16Bytes(body, bigEndian: encoding == 2);
      }
      final cleaned = raw.replaceAll('\x00', '').trim();
      return cleaned.isEmpty ? null : cleaned;
    } catch (_) {
      return null;
    }
  }

  String _decodeLatin1OrUtf8(List<int> bytes) {
    final hasHighByte = bytes.any((b) => b >= 0x80);
    if (hasHighByte) {
      try {
        return utf8.decode(bytes, allowMalformed: false);
      } catch (_) {}
    }
    return latin1.decode(bytes);
  }

  String? _decodeId3TextFrame(List<int> payload) {
    if (payload.isEmpty) return null;
    final encoding = payload[0];
    final body = payload.sublist(1);
    if (body.isEmpty) return null;
    try {
      String raw;
      if (encoding == 0) {
        raw = _decodeLatin1OrUtf8(body);
      } else if (encoding == 3) {
        raw = utf8.decode(body, allowMalformed: true);
      } else if (encoding == 1 || encoding == 2) {
        raw = _decodeUtf16Bytes(body, bigEndian: encoding == 2);
      } else {
        return null;
      }
      final parts = raw
          .split('\x00')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (parts.isEmpty) return null;
      return parts.join(' / ');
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
      notifyListeners();
    }
  }

  /// 移除单首本地曲目
  void removeLocalTrack(String trackId) {
    final before = _localTracks.length;
    _localTracks.removeWhere((t) => t.id == trackId);
    if (_localTracks.length != before) {
      StorageService.instance.saveLocalTracks(_localTracks);
      notifyListeners();
    }
  }

  /// 清空本地曲库
  void clearLocalTracks() {
    _localTracks.clear();
    _scannedDirectories.clear();
    StorageService.instance.saveLocalTracks(_localTracks);
    StorageService.instance.saveLocalDirectories(_scannedDirectories);
    notifyListeners();
  }
}
