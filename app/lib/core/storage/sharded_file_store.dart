import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'sharded_file_store_stub.dart'
    if (dart.library.io) 'sharded_file_store_io.dart';

/// 轻量异步分片 JSON 存储引擎
///
/// 将大体积业务数据拆分到独立 `.json` 分片文件，采用：
/// 1. 内存实时镜像（保证原有同步 getter 零阻塞、零时序竞态）；
/// 2. 300ms 写入防抖合并高频变更；
/// 3. 后台 Isolate JSON 编解码与 `.tmp` 原子 rename 写入；
/// 4. 初始化时自动无损迁移旧 SharedPreferences 中的大 JSON 数据；
/// 5. 若在 Web 或测试环境中缺少文件目录权限，自动透明回退至内存 + SharedPreferences。
class ShardedFileStore {
  static const String shardImportedPlaylists = 'imported_playlists.json';
  static const String shardFavoritesTracks = 'favorites_tracks.json';
  static const String shardPlayHistory = 'play_history.json';
  static const String shardLocalTracks = 'local_tracks.json';
  static const String shardPlaybackQueue = 'playback_queue.json';
  static const String shardSyncTombstones = 'sync_tombstones.json';

  final ShardedIoDriver _driver = ShardedIoDriver();
  SharedPreferences? _prefs;

  Duration _debounceDuration = const Duration(milliseconds: 300);
  final Map<String, Object> _memoryCache = {};
  final Map<String, Timer> _debounceTimers = {};
  final Map<String, String> _pendingLegacyKeys = {};
  final Map<String, Future<void>> _writeChains = {};
  bool _initialized = false;

  bool get isInitialized => _initialized;
  bool get isFileBackendActive => _driver.isFileBackendActive;
  String? get activeDirectoryPath => _driver.activeDirectoryPath;

  /// 初始化分片存储并从旧 SharedPreferences 自动无损迁移分片数据
  ///
  /// [shardToLegacyKey] 为分片文件名到旧 SharedPreferences key 的映射表。
  Future<void> init({
    required SharedPreferences prefs,
    required Map<String, String> shardToLegacyKey,
    String? overrideDirectoryPath,
    Duration debounceDuration = const Duration(milliseconds: 300),
  }) async {
    await disposePending();
    _prefs = prefs;
    _debounceDuration = debounceDuration;

    await _driver.initDirectory(overridePath: overrideDirectoryPath);

    for (final entry in shardToLegacyKey.entries) {
      final shardName = entry.key;
      final legacyKey = entry.value;

      if (_driver.isFileBackendActive) {
        // 1. 优先尝试从本地分片文件读取
        final diskPayload = await _driver.readAndDecodeJson(shardName);
        if (diskPayload != null) {
          _memoryCache[shardName] = diskPayload;
          // 清理已完成迁移但尚未删除的旧 SharedPreferences 冗余大键值
          if (prefs.containsKey(legacyKey)) {
            await prefs.remove(legacyKey);
          }
          continue;
        }

        // 2. 磁盘无分片文件时，检查旧 SharedPreferences 是否有遗留数据待无损迁移
        final legacyRaw = prefs.getString(legacyKey);
        if (legacyRaw != null && legacyRaw.trim().isNotEmpty) {
          try {
            final parsed = await decodeJsonOffMainThread(legacyRaw);
            if (parsed != null) {
              _memoryCache[shardName] = parsed;
              await _driver.encodeAndWriteAtomic(shardName, parsed);
              await prefs.remove(legacyKey);
            }
          } catch (e) {
            debugPrint('[ShardedFileStore] 迁移旧分片 $shardName 失败: $e');
          }
        }
      } else {
        // 回退模式（Web / 未挂 path_provider 的单元测试）：从 SharedPreferences 装载到内存镜像
        final legacyRaw = prefs.getString(legacyKey);
        if (legacyRaw != null && legacyRaw.trim().isNotEmpty) {
          try {
            final parsed = jsonDecode(legacyRaw);
            if (parsed != null) {
              _memoryCache[shardName] = parsed;
            }
          } catch (e) {
            debugPrint('[ShardedFileStore] 解析回退分片 $shardName 失败: $e');
          }
        }
      }
    }

    _initialized = true;
  }

  /// 同步读取内存缓存中的分片对象
  Object? readCached(String shardName) => _memoryCache[shardName];

  /// 写入分片（立即刷新内存镜像 + 默认 300ms 防抖或 [immediate] 立即入串行落盘队列）
  Future<bool> write(
    String shardName,
    Object payload, {
    required String legacyPrefsKey,
    bool immediate = false,
  }) async {
    _memoryCache[shardName] = payload;

    // 回退模式下（无文件后端）：同时直接序列化写入 SharedPreferences，确保冷重启立即读取一致
    if (!_driver.isFileBackendActive) {
      final prefs = _prefs;
      if (prefs == null) return false;
      try {
        final encoded = jsonEncode(payload);
        return await prefs.setString(legacyPrefsKey, encoded);
      } catch (e) {
        debugPrint('[ShardedFileStore] 回退模式写盘失败($shardName): $e');
        return false;
      }
    }

    // 取消并移除旧防抖定时器，避免随后 flush() 时重复入队
    _debounceTimers.remove(shardName)?.cancel();
    _pendingLegacyKeys[shardName] = legacyPrefsKey;

    if (immediate) {
      await _enqueueWrite(shardName, payload);
      return true;
    }

    _debounceTimers[shardName] = Timer(_debounceDuration, () async {
      _debounceTimers.remove(shardName);
      final latestPayload = _memoryCache[shardName];
      if (latestPayload == null) return;
      try {
        await _enqueueWrite(shardName, latestPayload);
      } catch (e) {
        debugPrint('[ShardedFileStore] 异步分片写入异常($shardName): $e');
      }
    });

    // 不阻塞上层调用：防抖队列按后台异步执行，当前内存已立即可见
    return true;
  }

  /// 等待在途防抖写入与串行写盘队列全部立即刷入磁盘
  Future<void> flush() async {
    while (_debounceTimers.isNotEmpty || _writeChains.isNotEmpty) {
      final pendingShards = _debounceTimers.keys.toList();
      for (final shardName in pendingShards) {
        _debounceTimers.remove(shardName)?.cancel();
        final payload = _memoryCache[shardName];
        if (payload != null && _driver.isFileBackendActive) {
          _enqueueWrite(shardName, payload);
        }
      }
      final inFlight = _writeChains.values.toList();
      if (inFlight.isEmpty) break;
      try {
        await Future.wait(inFlight);
      } catch (e) {
        debugPrint('[ShardedFileStore] 刷盘等待异常: $e');
      }
    }
  }

  /// 清除指定分片内存、磁盘文件及旧键
  Future<bool> clearShard(
    String shardName, {
    required String legacyPrefsKey,
  }) async {
    _debounceTimers.remove(shardName)?.cancel();
    _pendingLegacyKeys.remove(shardName);
    _memoryCache.remove(shardName);

    if (_driver.isFileBackendActive) {
      final prev = _writeChains[shardName] ?? Future<void>.value();
      late final Future<void> next;
      next = prev.catchError((_) {}).then((_) async {
        await _driver.deleteFile(shardName);
      }).whenComplete(() {
        if (identical(_writeChains[shardName], next)) {
          _writeChains.remove(shardName);
        }
      });
      _writeChains[shardName] = next;
      await next;
    }

    final prefs = _prefs;
    if (prefs != null && prefs.containsKey(legacyPrefsKey)) {
      return await prefs.remove(legacyPrefsKey);
    }
    return true;
  }

  Future<void> _enqueueWrite(String shardName, Object payload) {
    final prev = _writeChains[shardName] ?? Future<void>.value();
    late final Future<void> next;
    next = prev.catchError((_) {}).then((_) async {
      await _driver.encodeAndWriteAtomic(shardName, payload);
      final legacyKey = _pendingLegacyKeys.remove(shardName);
      final prefs = _prefs;
      if (legacyKey != null && prefs != null && prefs.containsKey(legacyKey)) {
        await prefs.remove(legacyKey);
      }
    }).whenComplete(() {
      if (identical(_writeChains[shardName], next)) {
        _writeChains.remove(shardName);
      }
    });
    _writeChains[shardName] = next;
    return next;
  }

  /// 清理挂起状态与定时器（供测试重置或重新初始化时调用）
  Future<void> disposePending() async {
    for (final timer in _debounceTimers.values) {
      timer.cancel();
    }
    _debounceTimers.clear();
    _pendingLegacyKeys.clear();
    if (_writeChains.isNotEmpty) {
      try {
        await Future.wait(_writeChains.values.toList());
      } catch (_) {}
    }
    _writeChains.clear();
    _memoryCache.clear();
    _initialized = false;
  }
}
