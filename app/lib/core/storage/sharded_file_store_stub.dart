import 'dart:convert';

/// Web 及非 dart:io 平台的空实现驱动，透明回退至内存 + SharedPreferences。
class ShardedIoDriver {
  bool get isFileBackendActive => false;
  String? get activeDirectoryPath => null;

  Future<bool> initDirectory({String? overridePath}) async => false;

  Future<Object?> readAndDecodeJson(String fileName) async => null;

  Future<void> encodeAndWriteAtomic(String fileName, Object payload) async {}

  Future<void> deleteFile(String fileName) async {}
}

Future<Object?> decodeJsonOffMainThread(String raw) async => jsonDecode(raw);

Future<String> encodeJsonOffMainThread(Object payload) async => jsonEncode(payload);
