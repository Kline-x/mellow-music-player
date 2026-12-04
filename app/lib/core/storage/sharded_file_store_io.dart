import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 原生平台（IO）异步文件分片存储驱动
/// 使用后台 Isolate 进行 JSON 编解码，并通过 `.tmp` 临时文件原子 rename 防写入损坏。
class ShardedIoDriver {
  String? _dirPath;
  bool _isActive = false;

  bool get isFileBackendActive => _isActive;
  String? get activeDirectoryPath => _dirPath;

  Future<bool> initDirectory({String? overridePath}) async {
    _dirPath = null;
    _isActive = false;
    // 在 Flutter 测试环境下若未显式传入隔离测试目录，必须强制回退内存 + SharedPreferences，
    // 防止 macOS 等端通过 FFI 返回真实 Application Support 路径并在 testWidgets FakeAsync 下产生 I/O 死锁或污染宿主机数据
    if ((overridePath == null || overridePath.trim().isEmpty) &&
        !kIsWeb &&
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return false;
    }
    try {
      String targetPath;
      if (overridePath != null && overridePath.trim().isNotEmpty) {
        targetPath = overridePath.trim();
      } else {
        final supportDir = await getApplicationSupportDirectory();
        targetPath = p.join(supportDir.path, 'mellow_shards');
      }
      final dir = Directory(targetPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      _dirPath = dir.path;
      _isActive = true;
      return true;
    } on MissingPluginException {
      // 测试环境未注册 path_provider 插件时，透明回退至内存 + SharedPreferences
      return false;
    } catch (e) {
      debugPrint('[ShardedIoDriver] 初始化分片目录失败，回退兼容存储: $e');
      return false;
    }
  }

  Future<Object?> readAndDecodeJson(String fileName) async {
    final dirPath = _dirPath;
    if (!_isActive || dirPath == null) return null;

    final file = File(p.join(dirPath, fileName));
    final tmpFile = File('${file.path}.tmp');

    Future<Object?> tryReadFile(File target) async {
      if (!await target.exists()) return null;
      final raw = await target.readAsString();
      if (raw.trim().isEmpty) return null;
      // 数据较小时避免无谓 Isolate 派生开销，较大时放到后台 Isolate 解码
      if (raw.length < 4096) {
        return jsonDecode(raw);
      }
      return await Isolate.run(() => jsonDecode(raw));
    }

    try {
      final decoded = await tryReadFile(file);
      if (decoded != null) return decoded;
    } catch (e) {
      debugPrint('[ShardedIoDriver] 读取分片 $fileName 失败，尝试临时备份: $e');
    }

    // 若主文件损坏或丢失，尝试从最近一次的 .tmp 恢复
    try {
      final recovered = await tryReadFile(tmpFile);
      if (recovered != null) {
        await tmpFile.rename(file.path);
        return recovered;
      }
    } catch (e) {
      debugPrint('[ShardedIoDriver] 恢复分片 $fileName 临时备份失败: $e');
    }

    return null;
  }

  Future<void> encodeAndWriteAtomic(String fileName, Object payload) async {
    final dirPath = _dirPath;
    if (!_isActive || dirPath == null) return;

    final encoded = await Isolate.run(() => jsonEncode(payload));
    final targetPath = p.join(dirPath, fileName);
    final tmpFile = File('$targetPath.tmp');
    if (!await tmpFile.parent.exists()) {
      await tmpFile.parent.create(recursive: true);
    }
    await tmpFile.writeAsString(encoded, flush: true);
    await tmpFile.rename(targetPath);
  }

  Future<void> deleteFile(String fileName) async {
    final dirPath = _dirPath;
    if (!_isActive || dirPath == null) return;
    final file = File(p.join(dirPath, fileName));
    final tmpFile = File('${file.path}.tmp');
    if (await file.exists()) {
      await file.delete();
    }
    if (await tmpFile.exists()) {
      await tmpFile.delete();
    }
  }
}

/// 在合适环境下用后台 Isolate 解析大型 JSON 字符串（用于旧 SharedPreferences 数据迁移）
Future<Object?> decodeJsonOffMainThread(String raw) async {
  if (raw.length < 4096) {
    return jsonDecode(raw);
  }
  return await Isolate.run(() => jsonDecode(raw));
}

Future<String> encodeJsonOffMainThread(Object payload) async {
  return await Isolate.run(() => jsonEncode(payload));
}
