import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'mellow_image_cache.dart';

/// 安全声学图片渲染容器：
/// - 基于 LayoutBuilder + DPR 计算物理像素降采样（支持 double.infinity 布局）
/// - 原生端支持本地专辑封面文件路径（`/`、`file://`、`X:\`）与轻量异步临时磁盘缓存
/// - 内置防盗链请求头、圆角裁剪与优雅声学渐变兜底
class MellowImage extends StatelessWidget {
  /// 是否在测试模式下运行（测试模式下跳过网络请求渲染占位）
  static bool isInTest = false;

  /// 最大硬件解码降采样边长（防止超高清图解码撑爆内存）
  static const int maxMemCachePx = 1200;

  /// 智能防盗链 / 反爬请求头解析：依据目标域名动态注入专属 Referer，杜绝 403 跨域拦截
  static Map<String, String> getHeadersFor(String rawUrl) {
    final headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36',
      'Accept': 'image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8',
    };

    final uri = Uri.tryParse(rawUrl);
    if (uri != null) {
      final host = uri.host.toLowerCase();
      if (host.contains('music.126.net') || host.contains('163.com')) {
        headers['Referer'] = 'https://music.163.com/';
      } else if (host.contains('gtimg.cn') || host.contains('qq.com')) {
        headers['Referer'] = 'https://y.qq.com/';
      } else if (host.contains('kuwo.cn')) {
        headers['Referer'] = 'https://www.kuwo.cn/';
      } else if (host.contains('kugou.com')) {
        headers['Referer'] = 'https://www.kugou.com/';
      }
    }
    return headers;
  }

  /// 默认通用请求头（兼容旧引用）
  static const Map<String, String> defaultHeaders = {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36',
    'Referer': 'https://music.163.com/',
    'Accept': 'image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8',
  };

  final String url;
  final double? width;
  final double? height;
  final BoxFit fit;
  final BorderRadius? borderRadius;

  const MellowImage({
    super.key,
    required this.url,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.borderRadius,
  });

  /// 声学双色艺术调色板：当图片加载失败或离线时，呈现质感优异的专辑渐变封套
  static const List<List<Color>> _acousticGradients = [
    [Color(0xFF4F46E5), Color(0xFF7C3AED)], // 暮色紫藤
    [Color(0xFF0284C7), Color(0xFF0D9488)], // 碧海清波
    [Color(0xFFE11D48), Color(0xFFEA580C)], // 晨曦珊瑚
    [Color(0xFF059669), Color(0xFF10B981)], // 极光森屿
    [Color(0xFF8B5CF6), Color(0xFFEC4899)], // 霓虹极光
    [Color(0xFFD97706), Color(0xFFF59E0B)], // 琥珀暖阳
    [Color(0xFF4338CA), Color(0xFF3B82F6)], // 深海流光
    [Color(0xFFBE185D), Color(0xFF9333EA)], // 迷雾落霞
  ];

  static List<Color> _gradientFor(String seed) {
    if (seed.isEmpty) return _acousticGradients[0];
    final hash = seed.hashCode.abs();
    return _acousticGradients[hash % _acousticGradients.length];
  }

  /// 识别是否为本地封面文件路径（支持 POSIX `/`、`file://`、Windows `X:\` / `\\`）
  static bool isLocalFilePath(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      return false;
    }
    if (lower.startsWith('file://')) return true;
    if (trimmed.startsWith('/')) return true;
    if (RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(trimmed)) return true;
    if (trimmed.startsWith(r'\\')) return true;
    return false;
  }

  /// 将本地路径（含 `file://` URI）规范化为文件系统路径
  static String normalizeLocalPath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.toLowerCase().startsWith('file://')) {
      final uri = Uri.tryParse(trimmed);
      if (uri != null) {
        final isWindowsDrivePath = RegExp(r'^/[a-zA-Z]:/').hasMatch(uri.path);
        try {
          return uri.toFilePath(windows: isWindowsDrivePath);
        } catch (_) {
          var decoded = Uri.decodeFull(uri.path);
          if (isWindowsDrivePath) {
            decoded = decoded.substring(1);
          }
          return decoded;
        }
      }
      return trimmed.substring(7);
    }
    return trimmed;
  }

  /// 根据逻辑渲染尺寸与设备像素比安全计算物理降采样像素（防 `<= 0`、非有限数与超限爆内存）
  static int? computeCacheDimension(
    double? logicalSize,
    double devicePixelRatio, {
    int maxPx = maxMemCachePx,
  }) {
    if (logicalSize == null || !logicalSize.isFinite || logicalSize <= 0) {
      return null;
    }
    final safeDpr =
        (devicePixelRatio.isFinite && devicePixelRatio > 0) ? devicePixelRatio : 2.0;
    final computed = (logicalSize * safeDpr).round();
    if (computed <= 0) return 1;
    return computed.clamp(1, maxPx);
  }

  /// CDN 图片智能缩略裁剪与 HTTPS 升级（将多兆超大原图压缩至轻量微图，大幅提速秒开）
  static String optimizeImageUrl(String rawUrl, {double? width, double? height}) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty || isLocalFilePath(trimmed)) return trimmed;

    // 统一升级为 HTTPS
    final secure = trimmed.startsWith('http://')
        ? trimmed.replaceFirst('http://', 'https://')
        : trimmed;

    final uri = Uri.tryParse(secure);
    if (uri == null) return secure;

    final host = uri.host.toLowerCase();

    // 1. 网易云音乐 CDN: 注入 ?param={w}y{h} 缩微参数
    if (host.contains('music.126.net') || host.contains('163.com')) {
      final double effectiveDim = (width != null && width.isFinite && width > 0)
          ? width
          : ((height != null && height.isFinite && height > 0) ? height : 180);
      final int size = (effectiveDim * 1.5).round().clamp(80, 600);

      if (!secure.contains('param=')) {
        final separator = secure.contains('?') ? '&' : '?';
        return '$secure${separator}param=${size}y$size';
      }
    }

    // 2. 酷狗音乐 CDN: 优化默认缩略尺寸段
    if (host.contains('kugou.com')) {
      if (secure.contains('/softhead/480/')) {
        return secure.replaceAll('/softhead/480/', '/softhead/240/');
      }
    }

    return secure;
  }

  static Widget _buildAcousticPlaceholder({
    required String seed,
    required double? width,
    required double? height,
    required BorderRadius? borderRadius,
  }) {
    double iconSize = 24.0;
    if (width != null && height != null && width.isFinite && height.isFinite) {
      iconSize = max(14.0, min(width, height) * 0.38);
    }

    final gradientColors = _gradientFor(seed);

    return Container(
      width: (width != null && width.isFinite) ? width : null,
      height: (height != null && height.isFinite) ? height : null,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            gradientColors[0].withValues(alpha: 0.85),
            gradientColors[1].withValues(alpha: 0.95),
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: borderRadius,
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 微拟物半透明声学唱片同心圆饰纹
          Positioned(
            right: -iconSize * 0.4,
            bottom: -iconSize * 0.4,
            child: Container(
              width: iconSize * 2.2,
              height: iconSize * 2.2,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.12),
                  width: 2,
                ),
              ),
            ),
          ),
          Icon(
            Icons.music_note_rounded,
            size: iconSize,
            color: Colors.white.withValues(alpha: 0.9),
          ),
        ],
      ),
    );
  }

  static ImageFrameBuilder _buildFrameBuilder(Widget placeholder) {
    return (context, child, frame, wasSynchronouslyLoaded) {
      if (wasSynchronouslyLoaded || frame != null) {
        return child;
      }
      return placeholder;
    };
  }

  /// 统一图片解码降采样调度：
  /// - contain/scaleDown 模式使用 ResizeImagePolicy.fit 保比例防失真
  /// - cover/fill 等模式直传 Image.network / Image.file 硬件降采样参数
  static Widget _buildResizedImage({
    required double? width,
    required double? height,
    required BoxFit fit,
    required int? cacheWidth,
    required int? cacheHeight,
    required Widget placeholder,
    required ImageProvider Function() fitProviderBuilder,
    required Widget Function(int? directW, int? directH) directWidgetBuilder,
    ImageErrorWidgetBuilder? errorBuilder,
  }) {
    final frameBuilder = _buildFrameBuilder(placeholder);
    final effectiveErrorBuilder =
        errorBuilder ?? (context, error, stackTrace) => placeholder;

    if ((cacheWidth != null || cacheHeight != null) &&
        (fit == BoxFit.contain || fit == BoxFit.scaleDown)) {
      return Image(
        image: ResizeImage(
          fitProviderBuilder(),
          width: cacheWidth,
          height: cacheHeight,
          policy: ResizeImagePolicy.fit,
        ),
        width: width,
        height: height,
        fit: fit,
        gaplessPlayback: true,
        frameBuilder: frameBuilder,
        errorBuilder: effectiveErrorBuilder,
      );
    }

    final int? directCacheWidth = cacheWidth;
    final int? directCacheHeight = fit == BoxFit.fill
        ? cacheHeight
        : (directCacheWidth == null ? cacheHeight : null);
    return directWidgetBuilder(directCacheWidth, directCacheHeight);
  }

  static Widget _buildLocalImageWidget({
    required String path,
    required double? width,
    required double? height,
    required BoxFit fit,
    required int? cacheWidth,
    required int? cacheHeight,
    required Widget placeholder,
    ImageErrorWidgetBuilder? errorBuilder,
  }) {
    final provider = MellowImageDiskCache.createLocalFileProvider(path);
    if (provider == null) return placeholder;

    final frameBuilder = _buildFrameBuilder(placeholder);
    final effectiveErrorBuilder =
        errorBuilder ?? (context, error, stackTrace) => placeholder;

    return _buildResizedImage(
      width: width,
      height: height,
      fit: fit,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      placeholder: placeholder,
      fitProviderBuilder: () => provider,
      errorBuilder: effectiveErrorBuilder,
      directWidgetBuilder: (directW, directH) =>
          MellowImageDiskCache.buildLocalFileImage(
            path: path,
            width: width,
            height: height,
            fit: fit,
            cacheWidth: directW,
            cacheHeight: directH,
            frameBuilder: frameBuilder,
            errorBuilder: effectiveErrorBuilder,
          ) ??
          placeholder,
    );
  }

  static Widget _buildNetworkImage({
    required String url,
    required double? width,
    required double? height,
    required BoxFit fit,
    required int? cacheWidth,
    required int? cacheHeight,
    required Map<String, String> headers,
    required Widget placeholder,
  }) {
    final frameBuilder = _buildFrameBuilder(placeholder);
    return _buildResizedImage(
      width: width,
      height: height,
      fit: fit,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      placeholder: placeholder,
      fitProviderBuilder: () => NetworkImage(url, headers: headers),
      directWidgetBuilder: (directW, directH) => Image.network(
        url,
        width: width,
        height: height,
        fit: fit,
        cacheWidth: directW,
        cacheHeight: directH,
        headers: headers,
        frameBuilder: frameBuilder,
        errorBuilder: (context, error, stackTrace) => placeholder,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cleanUrl = url.trim();
    final bool isWidgetTestBinding =
        WidgetsBinding.instance.runtimeType.toString().contains('Test');
    final bool isTestEnv = isInTest ||
        MellowImageDiskCache.isFlutterTestEnvironment ||
        isWidgetTestBinding;
    final double dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;

    final Widget inner = LayoutBuilder(
      builder: (context, constraints) {
        final double? resolvedWidth =
            (width != null && width!.isFinite && width! > 0)
                ? width
                : (constraints.hasBoundedWidth &&
                        constraints.maxWidth.isFinite &&
                        constraints.maxWidth > 0
                    ? constraints.maxWidth
                    : null);
        final double? resolvedHeight =
            (height != null && height!.isFinite && height! > 0)
                ? height
                : (constraints.hasBoundedHeight &&
                        constraints.maxHeight.isFinite &&
                        constraints.maxHeight > 0
                    ? constraints.maxHeight
                    : null);

        final int? memCacheWidth = computeCacheDimension(resolvedWidth, dpr);
        final int? memCacheHeight = computeCacheDimension(resolvedHeight, dpr);

        // 对 cover 等填充裁切模式，用双边最大像素保证横/竖长卡片下的 1:1 封面依然高清且严格限流
        final int? effectiveMemCacheWidth =
            (fit != BoxFit.fill &&
                    fit != BoxFit.contain &&
                    fit != BoxFit.scaleDown &&
                    memCacheWidth != null &&
                    memCacheHeight != null)
                ? max(memCacheWidth, memCacheHeight)
                : memCacheWidth;

        final Widget placeholder = _buildAcousticPlaceholder(
          seed: cleanUrl,
          width: resolvedWidth,
          height: resolvedHeight,
          borderRadius: borderRadius,
        );

        Widget img;
        if (cleanUrl.isEmpty) {
          img = placeholder;
        } else if (isLocalFilePath(cleanUrl)) {
          if (isInTest || kIsWeb) {
            img = placeholder;
          } else {
            final localPath = normalizeLocalPath(cleanUrl);
            img = _buildLocalImageWidget(
              path: localPath,
              width: resolvedWidth,
              height: resolvedHeight,
              fit: fit,
              cacheWidth: effectiveMemCacheWidth,
              cacheHeight: memCacheHeight,
              placeholder: placeholder,
            );
          }
        } else {
          final lower = cleanUrl.toLowerCase();
          final isHttpUrl =
              lower.startsWith('http://') || lower.startsWith('https://');
          if (isTestEnv || !isHttpUrl) {
            img = placeholder;
          } else {
            final optimized = optimizeImageUrl(
              cleanUrl,
              width: resolvedWidth,
              height: resolvedHeight,
            );
            final headers = getHeadersFor(optimized);

            if (kIsWeb) {
              img = _buildNetworkImage(
                url: optimized,
                width: resolvedWidth,
                height: resolvedHeight,
                fit: fit,
                cacheWidth: effectiveMemCacheWidth,
                cacheHeight: memCacheHeight,
                headers: headers,
                placeholder: placeholder,
              );
            } else {
              img = _CachedNetworkCoverImage(
                url: optimized,
                width: resolvedWidth,
                height: resolvedHeight,
                fit: fit,
                cacheWidth: effectiveMemCacheWidth,
                cacheHeight: memCacheHeight,
                headers: headers,
                placeholder: placeholder,
              );
            }
          }
        }

        if (borderRadius != null) {
          img = ClipRRect(borderRadius: borderRadius!, child: img);
        }
        return img;
      },
    );

    if (width != null && height != null) {
      if (width!.isFinite && height!.isFinite) {
        return SizedBox(width: width, height: height, child: inner);
      }
      if (!width!.isFinite && !height!.isFinite) {
        return SizedBox.expand(child: inner);
      }
      return SizedBox(
        width: width!.isFinite ? width : double.infinity,
        height: height!.isFinite ? height : double.infinity,
        child: inner,
      );
    }
    if (width != null && width!.isFinite) {
      return SizedBox(width: width, child: inner);
    }
    if (height != null && height!.isFinite) {
      return SizedBox(height: height, child: inner);
    }
    return inner;
  }
}

/// 轻量级原生网络封面异步缓存宿主组件（命中即读本地临时文件，失败静默回退网络直连）
class _CachedNetworkCoverImage extends StatefulWidget {
  final String url;
  final double? width;
  final double? height;
  final BoxFit fit;
  final int? cacheWidth;
  final int? cacheHeight;
  final Map<String, String> headers;
  final Widget placeholder;

  const _CachedNetworkCoverImage({
    required this.url,
    required this.width,
    required this.height,
    required this.fit,
    required this.cacheWidth,
    required this.cacheHeight,
    required this.headers,
    required this.placeholder,
  });

  @override
  State<_CachedNetworkCoverImage> createState() =>
      _CachedNetworkCoverImageState();
}

class _CachedNetworkCoverImageState extends State<_CachedNetworkCoverImage> {
  String? _cachedFilePath;
  bool _useNetworkFallback = false;
  int _requestToken = 0;

  @override
  void initState() {
    super.initState();
    _syncCoverSource();
  }

  @override
  void didUpdateWidget(covariant _CachedNetworkCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _syncCoverSource();
    }
  }

  void _syncCoverSource() {
    _requestToken++;
    _useNetworkFallback = false;
    final memHit = MellowImageDiskCache.getMemoryHitPath(widget.url);
    if (memHit != null) {
      _cachedFilePath = memHit;
      return;
    }
    _cachedFilePath = null;
    _loadOrDownloadCover(_requestToken, widget.url, widget.headers);
  }

  Future<void> _loadOrDownloadCover(
    int token,
    String targetUrl,
    Map<String, String> headers,
  ) async {
    final diskHit = await MellowImageDiskCache.resolveCachedPath(targetUrl);
    if (!mounted || token != _requestToken) return;
    if (diskHit != null) {
      setState(() {
        _cachedFilePath = diskHit;
      });
      return;
    }

    final downloadedPath = await MellowImageDiskCache.fetchAndCacheCover(
      targetUrl,
      headers,
    );
    if (!mounted || token != _requestToken) return;

    if (downloadedPath != null) {
      setState(() {
        _cachedFilePath = downloadedPath;
      });
    } else {
      setState(() {
        _useNetworkFallback = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cachedPath = _cachedFilePath;
    if (cachedPath != null && !_useNetworkFallback) {
      final token = _requestToken;
      return MellowImage._buildLocalImageWidget(
        path: cachedPath,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        cacheWidth: widget.cacheWidth,
        cacheHeight: widget.cacheHeight,
        placeholder: widget.placeholder,
        errorBuilder: (context, error, stackTrace) {
          MellowImageDiskCache.invalidate(widget.url);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && token == _requestToken && !_useNetworkFallback) {
              setState(() {
                _cachedFilePath = null;
                _useNetworkFallback = true;
              });
            }
          });
          return widget.placeholder;
        },
      );
    }

    if (_useNetworkFallback) {
      return MellowImage._buildNetworkImage(
        url: widget.url,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        cacheWidth: widget.cacheWidth,
        cacheHeight: widget.cacheHeight,
        headers: widget.headers,
        placeholder: widget.placeholder,
      );
    }

    return widget.placeholder;
  }
}

/// 安全声学圆形头像组件：杜绝 NetworkImage 在测试或离线状态下的抛错
class MellowAvatar extends StatelessWidget {
  final String url;
  final double radius;

  const MellowAvatar({
    super.key,
    required this.url,
    required this.radius,
  });

  @override
  Widget build(BuildContext context) {
    return MellowImage(
      url: url,
      width: radius * 2,
      height: radius * 2,
      borderRadius: BorderRadius.circular(radius),
    );
  }
}
