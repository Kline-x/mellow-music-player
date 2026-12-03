import 'package:flutter/widgets.dart';

/// Web 端图片文件与磁盘缓存安全占位实现（零 dart:io 依赖）
class MellowImageDiskCache {
  static bool get isFlutterTestEnvironment => false;

  static String? getMemoryHitPath(String url) => null;

  static Future<String?> resolveCachedPath(String url) async => null;

  static Future<String?> fetchAndCacheCover(
    String url,
    Map<String, String> headers,
  ) async =>
      null;

  static Future<void> invalidate(String url) async {}

  static ImageProvider? createLocalFileProvider(String path) => null;

  static Widget? buildLocalFileImage({
    required String path,
    required double? width,
    required double? height,
    required BoxFit fit,
    required int? cacheWidth,
    required int? cacheHeight,
    required ImageFrameBuilder frameBuilder,
    required ImageErrorWidgetBuilder errorBuilder,
  }) =>
      null;
}
