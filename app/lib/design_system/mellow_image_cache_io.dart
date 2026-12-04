import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// 原生端轻量级本地文件渲染与系统临时目录磁盘封面缓存（非 Web 且非 FLUTTER_TEST 下生效）
class MellowImageDiskCache {
  static const int _maxMemoryIndexEntries = 240;
  static const int _maxDiskCacheFiles = 240;
  static const int _maxCacheableBytes = 8 * 1024 * 1024;
  static const int _minValidImageBytes = 64;
  static const int _maxConcurrentDownloads = 6;
  static const Duration _cacheTtl = Duration(days: 7);

  static final LinkedHashMap<String, String> _memoryPathIndex =
      LinkedHashMap<String, String>();
  static final Map<String, Future<String?>> _inFlightDownloads = {};
  static int _activeDownloads = 0;
  static DateTime _lastPruneAt = DateTime.fromMillisecondsSinceEpoch(0);
  static HttpClient? _sharedHttpClient;

  static bool get isFlutterTestEnvironment {
    if (kIsWeb) return false;
    try {
      return Platform.environment.containsKey('FLUTTER_TEST');
    } catch (_) {
      return false;
    }
  }

  static String get _pathSeparator => kIsWeb ? '/' : Platform.pathSeparator;

  static Directory get _cacheDirectory => Directory(
        '${Directory.systemTemp.path}${_pathSeparator}mellow_cover_cache',
      );

  static String _cacheKeyFor(String url) {
    return sha256.convert(utf8.encode(url)).toString();
  }

  static File _targetFileFor(String url) {
    return File(
      '${_cacheDirectory.path}$_pathSeparator${_cacheKeyFor(url)}.img',
    );
  }

  static void _recordMemoryHit(String url, String filePath) {
    if (_memoryPathIndex.containsKey(url)) {
      _memoryPathIndex.remove(url);
    } else if (_memoryPathIndex.length >= _maxMemoryIndexEntries) {
      _memoryPathIndex.remove(_memoryPathIndex.keys.first);
    }
    _memoryPathIndex[url] = filePath;
  }

  /// 同步读取当前会话已确认落盘的内存索引路径（零同步磁盘 I/O）
  static String? getMemoryHitPath(String url) {
    if (kIsWeb || isFlutterTestEnvironment) return null;
    final hit = _memoryPathIndex[url];
    if (hit != null) {
      _memoryPathIndex.remove(url);
      _memoryPathIndex[url] = hit;
    }
    return hit;
  }

  /// 异步校验磁盘缓存中是否已存在未过期的有效封面文件
  static Future<String?> resolveCachedPath(String url) async {
    if (kIsWeb || isFlutterTestEnvironment) return null;
    try {
      final file = _targetFileFor(url);
      if (!await file.exists()) return null;
      final stat = await file.stat();
      if (stat.size < _minValidImageBytes || stat.size > _maxCacheableBytes) {
        await _safeDelete(file);
        return null;
      }
      if (DateTime.now().difference(stat.modified) > _cacheTtl) {
        await _safeDelete(file);
        return null;
      }
      _recordMemoryHit(url, file.path);
      return file.path;
    } catch (_) {
      return null;
    }
  }

  /// 轻量异步拉取网络封面字节流并原子写入系统临时目录，失败/超时/限流时静默返回 null
  static Future<String?> fetchAndCacheCover(
    String url,
    Map<String, String> headers,
  ) async {
    if (kIsWeb || isFlutterTestEnvironment) return null;

    final cached = await resolveCachedPath(url);
    if (cached != null) return cached;

    final existingTask = _inFlightDownloads[url];
    if (existingTask != null) {
      return existingTask;
    }

    if (_activeDownloads >= _maxConcurrentDownloads) {
      return null;
    }

    final future = _downloadAndWrite(url, headers);
    _inFlightDownloads[url] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightDownloads[url], future)) {
        _inFlightDownloads.remove(url);
      }
    }
  }

  static HttpClient _ensureHttpClient() {
    return _sharedHttpClient ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 15);
  }

  static Future<String?> _downloadAndWrite(
    String url,
    Map<String, String> headers,
  ) async {
    _activeDownloads++;
    try {
      final uri = Uri.tryParse(url);
      if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
        return null;
      }

      final client = _ensureHttpClient();
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 8));
      headers.forEach((k, v) {
        try {
          request.headers.set(k, v);
        } catch (_) {}
      });

      final response = await request
          .close()
          .timeout(const Duration(seconds: 12));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>().catchError((_) {});
        return null;
      }

      final contentType = response.headers.contentType?.mimeType.toLowerCase();
      if (contentType != null &&
          (contentType.startsWith('text/') ||
              contentType.contains('json') ||
              contentType.contains('html'))) {
        await response.drain<void>().catchError((_) {});
        return null;
      }

      if (response.contentLength > _maxCacheableBytes) {
        await response.drain<void>().catchError((_) {});
        return null;
      }

      final bytes = await consolidateHttpClientResponseBytes(response)
          .timeout(const Duration(seconds: 12));
      if (bytes.length < _minValidImageBytes ||
          bytes.length > _maxCacheableBytes) {
        return null;
      }

      final dir = _cacheDirectory;
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }

      final targetFile = _targetFileFor(url);
      final tmpFile = File(
        '${targetFile.path}.tmp.${pid}_${DateTime.now().microsecondsSinceEpoch}',
      );
      await tmpFile.writeAsBytes(bytes, flush: true);
      if (await targetFile.exists()) {
        await _safeDelete(targetFile);
      }
      await tmpFile.rename(targetFile.path);

      _recordMemoryHit(url, targetFile.path);
      unawaited(_pruneCacheIfNeeded());
      return targetFile.path;
    } catch (_) {
      return null;
    } finally {
      _activeDownloads = (_activeDownloads - 1).clamp(0, _maxConcurrentDownloads);
    }
  }

  static Future<void> _pruneCacheIfNeeded() async {
    final now = DateTime.now();
    if (now.difference(_lastPruneAt) < const Duration(minutes: 5)) {
      return;
    }
    _lastPruneAt = now;
    try {
      final dir = _cacheDirectory;
      if (!await dir.exists()) return;
      final entries = <({File file, DateTime modified})>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.img')) {
          final stat = await entity.stat();
          entries.add((file: entity, modified: stat.modified));
        }
      }
      if (entries.length <= _maxDiskCacheFiles) return;
      entries.sort((a, b) => a.modified.compareTo(b.modified));
      final removeCount = entries.length - (_maxDiskCacheFiles - 40);
      for (var i = 0; i < removeCount && i < entries.length; i++) {
        await _safeDelete(entries[i].file);
      }
    } catch (_) {}
  }

  /// 缓存文件损坏或失效时静默清理内存索引与磁盘文件
  static Future<void> invalidate(String url) async {
    _memoryPathIndex.remove(url);
    if (kIsWeb || isFlutterTestEnvironment) return;
    try {
      await _safeDelete(_targetFileFor(url));
    } catch (_) {}
  }

  static Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  /// 创建本地封面 ImageProvider（供外部按需组合 ResizeImagePolicy）
  static ImageProvider? createLocalFileProvider(String path) {
    if (kIsWeb) return null;
    return FileImage(File(path));
  }

  /// 安全接入本地 Image.file + 硬件降采样，文件不存在或损坏时由 errorBuilder 优雅降级
  static Widget? buildLocalFileImage({
    required String path,
    required double? width,
    required double? height,
    required BoxFit fit,
    required int? cacheWidth,
    required int? cacheHeight,
    required ImageFrameBuilder frameBuilder,
    required ImageErrorWidgetBuilder errorBuilder,
  }) {
    if (kIsWeb) return null;
    return Image.file(
      File(path),
      width: width,
      height: height,
      fit: fit,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      gaplessPlayback: true,
      frameBuilder: frameBuilder,
      errorBuilder: errorBuilder,
    );
  }
}
