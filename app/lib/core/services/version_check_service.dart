import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../storage/storage_service.dart';

/// 跨平台版本升级包详情
class PlatformUpdateInfo {
  final String? downloadUrl;
  final String? storeUrl;
  final String? backupUrl;
  final int? fileSize;
  final String? sha256;
  final int? versionCode;
  final String installMode; // in_app_download, browser, app_store

  const PlatformUpdateInfo({
    this.downloadUrl,
    this.storeUrl,
    this.backupUrl,
    this.fileSize,
    this.sha256,
    this.versionCode,
    this.installMode = 'in_app_download',
  });

  factory PlatformUpdateInfo.fromJson(Map<String, dynamic> json) =>
      PlatformUpdateInfo(
        downloadUrl: json['downloadUrl'] as String?,
        storeUrl: json['storeUrl'] as String?,
        backupUrl: json['backupUrl'] as String?,
        fileSize: (json['fileSize'] as num?)?.toInt(),
        sha256: json['sha256'] as String?,
        versionCode: (json['versionCode'] as num?)?.toInt(),
        installMode: json['installMode'] as String? ?? 'in_app_download',
      );

  Map<String, dynamic> toJson() => {
        if (downloadUrl != null) 'downloadUrl': downloadUrl,
        if (storeUrl != null) 'storeUrl': storeUrl,
        if (backupUrl != null) 'backupUrl': backupUrl,
        if (fileSize != null) 'fileSize': fileSize,
        if (sha256 != null) 'sha256': sha256,
        if (versionCode != null) 'versionCode': versionCode,
        'installMode': installMode,
      };
}

/// 版本更新信息数据模型 (跨端自适应矩阵)
class AppVersionInfo {
  final int versionCode;
  final String versionName;
  final String releaseNotes;
  final String publishDate;
  final bool isForceUpdate;
  final Map<String, PlatformUpdateInfo> platforms;

  const AppVersionInfo({
    required this.versionCode,
    required this.versionName,
    required this.releaseNotes,
    required this.publishDate,
    this.isForceUpdate = false,
    this.platforms = const {},
  });

  factory AppVersionInfo.fromJson(Map<String, dynamic> json) {
    final rawPlatforms = json['platforms'] as Map<String, dynamic>? ?? {};
    final parsedPlatforms = <String, PlatformUpdateInfo>{};
    rawPlatforms.forEach((key, val) {
      if (val is Map<String, dynamic>) {
        parsedPlatforms[key] = PlatformUpdateInfo.fromJson(val);
      }
    });

    return AppVersionInfo(
      versionCode: (json['versionCode'] as num?)?.toInt() ?? 1,
      versionName: json['versionName'] as String? ?? '1.0.0',
      releaseNotes: json['releaseNotes'] as String? ?? '',
      publishDate: json['publishDate'] as String? ?? '',
      isForceUpdate: json['isForceUpdate'] as bool? ?? false,
      platforms: parsedPlatforms,
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    platforms.forEach((k, v) => map[k] = v.toJson());
    return {
      'versionCode': versionCode,
      'versionName': versionName,
      'releaseNotes': releaseNotes,
      'publishDate': publishDate,
      'isForceUpdate': isForceUpdate,
      'platforms': map,
    };
  }

  /// 获取当前宿主平台的专属升级配置
  PlatformUpdateInfo? get currentPlatformInfo {
    if (kIsWeb) return platforms['web'] ?? platforms['windows'];
    if (Platform.isWindows) return platforms['windows'];
    if (Platform.isMacOS) return platforms['macos'];
    if (Platform.isAndroid) return platforms['android'];
    if (Platform.isIOS) return platforms['ios'];
    if (Platform.isLinux) return platforms['linux'];
    return platforms['windows'];
  }

  String get downloadUrl {
    final info = currentPlatformInfo;
    return info?.downloadUrl ??
        info?.backupUrl ??
        'https://github.com/Kline-x/mellow-music-player/releases';
  }

  String get displayTag => 'v$versionName+$versionCode';
}

/// 正在执行的后台下载任务
class ActiveDownload {
  final AppVersionInfo info;
  final CancelToken cancelToken;
  final double progress;
  final String? speedText;

  const ActiveDownload({
    required this.info,
    required this.cancelToken,
    this.progress = 0.0,
    this.speedText,
  });

  ActiveDownload copyWith({double? progress, String? speedText}) =>
      ActiveDownload(
        info: info,
        cancelToken: cancelToken,
        progress: progress ?? this.progress,
        speedText: speedText ?? this.speedText,
      );
}

/// 远程版本检测与安全校验应用内升级服务 (VersionCheckService)
class VersionCheckService {
  static final VersionCheckService _instance = VersionCheckService._internal();
  static VersionCheckService get instance => _instance;
  factory VersionCheckService() => _instance;
  VersionCheckService._internal();

  Dio? _customDio;
  Dio? _defaultDio;

  /// 复用单例 Dio 实例，避免反复构造泄漏 socket 连接池
  Dio get _dio =>
      _customDio ??
      (_defaultDio ??= Dio(
        BaseOptions(
          connectTimeout: const Duration(milliseconds: 5000),
          receiveTimeout: const Duration(milliseconds: 10000),
        ),
      ));

  @visibleForTesting
  set customDio(Dio dio) => _customDio = dio;

  /// 后台正在进行的下载（用于防止重复触发及供弹窗恢复进度）
  final ValueNotifier<ActiveDownload?> activeDownload =
      ValueNotifier<ActiveDownload?>(null);

  /// Windows 安装包拉起后的退出准备信号（释放进程对旧 EXE/DLL 的文件锁）
  final ValueNotifier<bool> pendingInstallerExit = ValueNotifier<bool>(false);

  bool get hasActiveDownload => activeDownload.value != null;

  Object? _lastDownloadError;
  bool _lastDownloadCancelled = false;
  int? _lastDownloadVersionCode;

  /// 最近一次后台下载或安装调度失败的异常对象（成功或取消时为 null）
  Object? get lastDownloadError => _lastDownloadError;

  /// 最近一次后台下载是否因取消而中止
  bool get lastDownloadCancelled => _lastDownloadCancelled;

  /// 最近一次启动下载或安装会话的目标版本号
  int? get lastDownloadVersionCode => _lastDownloadVersionCode;

  /// 清空最近一次下载/安装错误与取消状态
  void clearLastDownloadError() {
    _lastDownloadError = null;
    _lastDownloadCancelled = false;
  }

  @visibleForTesting
  Future<void> Function()? exitProcessHookForTest;

  @visibleForTesting
  Duration lowSpeedTimeoutForTest = const Duration(seconds: 10);

  @visibleForTesting
  int minDownloadBytesPerSecForTest = 4 * 1024;

  @visibleForTesting
  Duration chunkStallTimeoutForTest = const Duration(seconds: 4);

  @visibleForTesting
  int chunkMinBytesPerSecForTest = 128 * 1024;

  @visibleForTesting
  int multipartMinBytesForTest = 2 * 1024 * 1024;

  @visibleForTesting
  int multipartWorkersForTest = 4;

  MethodChannel _installerChannel =
      const MethodChannel('com.kline.mellow_music/app_installer');

  MethodChannel _windowChannel =
      const MethodChannel('com.kline.mellow_music/window');

  @visibleForTesting
  void setMockInstallerChannel(MethodChannel channel) {
    _installerChannel = channel;
  }

  @visibleForTesting
  void setMockWindowChannel(MethodChannel channel) {
    _windowChannel = channel;
  }

  @visibleForTesting
  bool isAndroidOverride = false;

  @visibleForTesting
  bool isMacOsOverride = false;

  @visibleForTesting
  bool isWindowsOverride = false;

  @visibleForTesting
  bool isIosOverride = false;

  /// 仅限单元测试显式放行空 SHA256 或自定义最小体积，正式环境严禁开启
  @visibleForTesting
  bool allowEmptySha256ForTest = false;

  @visibleForTesting
  int minInstallerBytesForTest = 1024 * 1024;

  @visibleForTesting
  Directory? downloadDirectoryOverride;

  bool get _hasPlatformOverride =>
      isAndroidOverride || isMacOsOverride || isWindowsOverride || isIosOverride;

  bool get isAndroidPlatform =>
      isAndroidOverride ||
      (!_hasPlatformOverride && !kIsWeb && Platform.isAndroid);

  bool get isMacOsPlatform =>
      isMacOsOverride ||
      (!_hasPlatformOverride && !kIsWeb && Platform.isMacOS);

  bool get isWindowsPlatform =>
      isWindowsOverride ||
      (!_hasPlatformOverride && !kIsWeb && Platform.isWindows);

  bool get isIosPlatform =>
      isIosOverride || (!_hasPlatformOverride && !kIsWeb && Platform.isIOS);

  /// 当前客户端基准版本号 (启动/检查时动态从原生通道同步，兜底对齐 pubspec.yaml)
  int currentVersionCode = 12;
  String currentVersionName = '1.1.10';

  /// 全端动态从宿主平台同步最新当前版本号
  Future<void> syncCurrentVersionFromPlatform() async {
    if (kIsWeb) return;
    try {
      final res = await _installerChannel.invokeMethod<dynamic>('getAppVersion');
      if (res is Map) {
        final vName = res['versionName'] as String?;
        final vCode = res['versionCode'];
        if (vName != null && vName.isNotEmpty) {
          currentVersionName = vName;
        }
        if (vCode is int) {
          currentVersionCode = vCode;
        } else if (vCode is num) {
          currentVersionCode = vCode.toInt();
        }
      }
    } catch (e) {
      debugPrint('[VersionCheckService] 获取原生版本号失败，沿用默认值: $e');
    }
  }

  static const String appRepo = 'Kline-x/mellow-music-player';

  /// 第三方高速反代镜像列表（移除失效节点，受 64 位 SHA256 校验保护）
  static const List<String> gitHubProxyMirrors = [
    'https://edgeone.gh-proxy.org/',
    'https://cdn.gh-proxy.org/',
    'https://gh-proxy.org/',
    'https://cors.isteed.cc/',
    'https://gh.chjina.com/',
    'https://gh-proxy.com/',
  ];

  static const List<String> _legacyProxyPrefixes = [
    'https://hk.gh-proxy.org/',
    'https://ghproxy.net/',
    'https://ghfast.top/',
  ];

  static final RegExp _sha256HexPattern = RegExp(r'^[0-9a-fA-F]{64}$');
  static final RegExp _contentRangePattern = RegExp(
    r'bytes\s+(?:(\d+)-(\d+)|\*)/(\d+)',
    caseSensitive: false,
  );
  static const int _probeTargetBytes = 256 * 1024;
  static const double _probeFastEarlyStopBps = 1.5 * 1024 * 1024;

  /// 净化版本号字符串，仅保留安全字符 `[a-zA-Z0-9._+-]` 防止路径穿越或命令注入
  static String sanitizeVersionTag(String rawVersion) {
    final cleaned = rawVersion.replaceAll(RegExp(r'[^a-zA-Z0-9._+\-]'), '_');
    return cleaned.isEmpty ? '0.0.0' : cleaned;
  }

  /// 生成候选下载列表：优先官方直连 URL，高速反代置于后续备选
  static List<String> buildAcceleratedDownloadUrls(String? originalUrl) {
    if (originalUrl == null || originalUrl.trim().isEmpty) return [];
    var cleanUrl = originalUrl.trim();
    for (final mirror in [...gitHubProxyMirrors, ..._legacyProxyPrefixes]) {
      if (cleanUrl.startsWith(mirror)) {
        cleanUrl = cleanUrl.substring(mirror.length);
        break;
      }
    }

    final result = <String>[cleanUrl];
    if (cleanUrl.contains('github.com') ||
        cleanUrl.contains('githubusercontent.com')) {
      for (final mirror in gitHubProxyMirrors) {
        result.add('$mirror$cleanUrl');
      }
    }
    return result.toSet().toList();
  }

  /// 为当前宿主平台生成去重后的完整候选下载地址列表
  List<String> buildDownloadCandidateUrls(AppVersionInfo info) {
    final platformInfo = resolvePlatformInfo(info);
    return <String>{
      ...buildAcceleratedDownloadUrls(platformInfo?.downloadUrl),
      ...buildAcceleratedDownloadUrls(platformInfo?.backupUrl),
      if (platformInfo == null) ...buildAcceleratedDownloadUrls(info.downloadUrl),
    }.toList();
  }

  /// 并发探测候选 URL（Range: bytes=0-262143，最高读取 256KB 后立即主动断流），
  /// 按真实吞吐率降序排列，并在已有源 >= 1.5MB/s 时留 120ms 窗口极速早停。
  static Future<List<String>> raceCandidateUrls(
    List<String> urls, {
    Duration timeout = const Duration(milliseconds: 1500),
    CancelToken? cancelToken,
  }) async {
    if (urls.length <= 1) return urls;
    final probe = await VersionCheckService()._probeCandidateUrls(
      urls,
      timeout: timeout,
      cancelToken: cancelToken,
    );
    return probe.sortedUrls;
  }

  /// 浏览器下载前置测速：在 2000ms 总预算内选出最快可达直链，全失败回退 backupUrl ?? downloadUrl
  Future<String> resolveFastestBrowserDownloadUrl(AppVersionInfo info) async {
    final platformInfo = resolvePlatformInfo(info);
    final backup = platformInfo?.backupUrl?.trim();
    final direct = platformInfo?.downloadUrl?.trim();
    final fallback = (backup != null && backup.isNotEmpty)
        ? backup
        : ((direct != null && direct.isNotEmpty) ? direct : info.downloadUrl);

    final candidates = buildDownloadCandidateUrls(info);
    if (candidates.isEmpty) return fallback;
    try {
      final probe = await _probeCandidateUrls(
        candidates,
        timeout: const Duration(milliseconds: 2000),
      );
      if (probe.succeededUrls.isNotEmpty) {
        return probe.succeededUrls.first;
      }
    } catch (_) {}
    return fallback;
  }

  Future<_CandidateProbeReport> _probeCandidateUrls(
    List<String> urls, {
    Duration timeout = const Duration(milliseconds: 1500),
    CancelToken? cancelToken,
  }) async {
    if (urls.isEmpty) {
      return const _CandidateProbeReport(
        sortedUrls: [],
        succeededUrls: [],
        metrics: {},
      );
    }

    final originalIndex = <String, int>{
      for (int i = 0; i < urls.length; i++) urls[i]: i,
    };
    final metrics = <String, _ProbeCandidateMetrics>{};
    final tokens = <CancelToken>[];
    final completer = Completer<void>();
    var remaining = urls.length;
    Timer? earlyStopTimer;
    var earlyStopTriggered = false;

    void cancelAllRemaining(String reason) {
      earlyStopTimer?.cancel();
      earlyStopTimer = null;
      for (final t in tokens) {
        if (!t.isCancelled) {
          t.cancel(reason);
        }
      }
      if (!completer.isCompleted) {
        completer.complete();
      }
    }

    if (cancelToken != null) {
      if (cancelToken.isCancelled) {
        return _CandidateProbeReport(
          sortedUrls: urls,
          succeededUrls: const [],
          metrics: const {},
        );
      }
      unawaited(cancelToken.whenCancel.then((_) {
        cancelAllRemaining('上级取消测速');
      }));
    }

    for (final url in urls) {
      final childToken = CancelToken();
      tokens.add(childToken);

      unawaited(() async {
        final sw = Stopwatch()..start();
        StreamSubscription<List<int>>? sub;
        Timer? sampleTimeoutTimer;
        var bytesReceived = 0;
        var supportsRange206 = false;
        int? totalBytes;
        var streamClosed = false;

        try {
          final res = await _dio.get<ResponseBody>(
            url,
            cancelToken: childToken,
            options: Options(
              responseType: ResponseType.stream,
              sendTimeout: timeout,
              receiveTimeout: timeout,
              headers: const {'Range': 'bytes=0-262143'},
              validateStatus: (status) =>
                  status != null && status >= 200 && status < 400,
            ),
          );

          final status = res.statusCode ?? 0;
          if ((status == 200 || status == 206) &&
              !childToken.isCancelled &&
              !completer.isCompleted) {
            supportsRange206 = status == 206;
            if (supportsRange206) {
              final contentRange = res.headers.value('content-range');
              if (contentRange != null) {
                final match = _contentRangePattern.firstMatch(contentRange);
                if (match != null) {
                  totalBytes = int.tryParse(match.group(3)!);
                }
              }
            } else {
              final contentLen = res.headers.value(Headers.contentLengthHeader);
              if (contentLen != null) {
                totalBytes = int.tryParse(contentLen.trim());
              }
            }

            final stream = res.data?.stream;
            if (stream != null) {
              final streamDone = Completer<void>();

              Future<void> finishStream() async {
                if (streamClosed) return;
                streamClosed = true;
                sampleTimeoutTimer?.cancel();
                sampleTimeoutTimer = null;
                try {
                  await sub?.cancel();
                } catch (_) {}
                if (!childToken.isCancelled) {
                  childToken.cancel('采样完成断开探测流');
                }
                if (!streamDone.isCompleted) {
                  streamDone.complete();
                }
              }

              final elapsedSinceReq = sw.elapsedMilliseconds;
              final remainingSampleMs =
                  math.max(100, timeout.inMilliseconds - elapsedSinceReq);
              sampleTimeoutTimer = Timer(
                Duration(milliseconds: remainingSampleMs),
                () {
                  unawaited(finishStream());
                },
              );

              sub = stream.listen(
                (chunk) {
                  if (streamClosed) return;
                  bytesReceived += chunk.length;
                  if (bytesReceived >= _probeTargetBytes) {
                    unawaited(finishStream());
                  }
                },
                onError: (_) {
                  unawaited(finishStream());
                },
                onDone: () {
                  unawaited(finishStream());
                },
                cancelOnError: true,
              );

              await streamDone.future;
            }

            if (bytesReceived > 0) {
              final elapsedMs = math.max(sw.elapsedMilliseconds, 1);
              final bps = bytesReceived / (elapsedMs / 1000.0);
              metrics[url] = _ProbeCandidateMetrics(
                url: url,
                bytesReceived: bytesReceived,
                elapsedMs: elapsedMs,
                throughputBps: bps,
                supportsRange206: supportsRange206,
                totalBytes: totalBytes,
              );

              if (!earlyStopTriggered &&
                  bps >= _probeFastEarlyStopBps &&
                  remaining > 1) {
                earlyStopTriggered = true;
                earlyStopTimer ??= Timer(
                  const Duration(milliseconds: 120),
                  () => cancelAllRemaining('命中高速源极速早停'),
                );
              }
            }
          }
        } catch (_) {
        } finally {
          sampleTimeoutTimer?.cancel();
          if (!streamClosed) {
            try {
              await sub?.cancel();
            } catch (_) {}
          }
          if (!childToken.isCancelled) {
            childToken.cancel('测速探针结束');
          }
          remaining--;
          if (remaining <= 0 && !completer.isCompleted) {
            earlyStopTimer?.cancel();
            completer.complete();
          }
        }
      }());
    }

    await completer.future;

    if (metrics.isEmpty) {
      return _CandidateProbeReport(
        sortedUrls: urls,
        succeededUrls: const [],
        metrics: const {},
      );
    }

    final succeededUrls = metrics.keys.toList()
      ..sort((a, b) {
        final mA = metrics[a]!;
        final mB = metrics[b]!;
        final bpsCmp = mB.throughputBps.compareTo(mA.throughputBps);
        if (bpsCmp != 0) return bpsCmp;
        final timeCmp = mA.elapsedMs.compareTo(mB.elapsedMs);
        if (timeCmp != 0) return timeCmp;
        return (originalIndex[a] ?? 0).compareTo(originalIndex[b] ?? 0);
      });

    final failedUrls = urls.where((u) => !metrics.containsKey(u)).toList();
    final sortedUrls = [...succeededUrls, ...failedUrls];
    return _CandidateProbeReport(
      sortedUrls: sortedUrls,
      succeededUrls: succeededUrls,
      metrics: Map.unmodifiable(metrics),
    );
  }

  /// 将平台 versionCode 规范化为真实基准构建号 (过滤 Android split-per-abi 自动附加的 1000 * ABI)
  static int normalizeVersionCode(int code) {
    if (code >= 1000) {
      return code % 1000;
    }
    return code;
  }

  static final RegExp _digitsOnlyPattern = RegExp(r'^\d+$');

  /// 比较两个语义化版本号（完整支持 SemVer 2.0.0 预发布标识比较），v1 > v2 返回 1，v1 < v2 返回 -1，相等返回 0
  static int compareVersionStrings(String v1, String v2) {
    final s1 = v1.trim().replaceAll(RegExp(r'^[vV]'), '').split('+')[0];
    final s2 = v2.trim().replaceAll(RegExp(r'^[vV]'), '').split('+')[0];

    final dash1 = s1.indexOf('-');
    final dash2 = s2.indexOf('-');
    final core1 = dash1 >= 0 ? s1.substring(0, dash1) : s1;
    final core2 = dash2 >= 0 ? s2.substring(0, dash2) : s2;
    final pre1 = (dash1 >= 0 && dash1 + 1 < s1.length)
        ? s1.substring(dash1 + 1)
        : null;
    final pre2 = (dash2 >= 0 && dash2 + 1 < s2.length)
        ? s2.substring(dash2 + 1)
        : null;

    final parts1 = core1.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final parts2 = core2.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final maxCoreLen =
        parts1.length > parts2.length ? parts1.length : parts2.length;
    for (int i = 0; i < maxCoreLen; i++) {
      final p1 = i < parts1.length ? parts1[i] : 0;
      final p2 = i < parts2.length ? parts2[i] : 0;
      if (p1 != p2) return p1.compareTo(p2);
    }

    // 主版本号相同：正式版（无预发布后缀）严格大于预发布版（如 1.2.0 > 1.2.0-beta.1）
    if (pre1 == null && pre2 == null) return 0;
    if (pre1 == null) return 1;
    if (pre2 == null) return -1;

    final ids1 = pre1.split('.');
    final ids2 = pre2.split('.');
    final minLen = ids1.length < ids2.length ? ids1.length : ids2.length;
    for (int i = 0; i < minLen; i++) {
      final id1 = ids1[i];
      final id2 = ids2[i];
      if (id1 == id2) continue;

      final isNum1 = _digitsOnlyPattern.hasMatch(id1);
      final isNum2 = _digitsOnlyPattern.hasMatch(id2);
      if (isNum1 && isNum2) {
        final cmp = int.parse(id1).compareTo(int.parse(id2));
        if (cmp != 0) return cmp;
      } else if (isNum1 != isNum2) {
        // SemVer 规范：纯数字预发布段优先级低于非数字段
        return isNum1 ? -1 : 1;
      } else {
        final cmp = id1.compareTo(id2);
        if (cmp != 0) return cmp;
      }
    }
    return ids1.length.compareTo(ids2.length);
  }

  /// 判断远程版本是否确实新于当前客户端版本
  bool isNewerVersion(AppVersionInfo remoteInfo) {
    final cmp =
        compareVersionStrings(remoteInfo.versionName, currentVersionName);
    if (cmp > 0) return true;
    if (cmp < 0) return false;

    final remoteNormCode = normalizeVersionCode(remoteInfo.versionCode);
    final localNormCode = normalizeVersionCode(currentVersionCode);
    return remoteNormCode > localNormCode;
  }

  /// 远程清单探测地址（首选官方 Release 最新已签发资产清单及其高速加速镜像，分支主清单作为兜底）
  static List<String> get manifestEndpoints => [
        'https://github.com/$appRepo/releases/latest/download/version_manifest.json',
        for (final mirror in gitHubProxyMirrors)
          '${mirror}https://github.com/$appRepo/releases/latest/download/version_manifest.json',
        'https://cdn.jsdelivr.net/gh/$appRepo@main/version_manifest.json',
        'https://raw.githubusercontent.com/$appRepo/main/version_manifest.json',
        'https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/$appRepo/main/version_manifest.json',
        'https://cdn.gh-proxy.org/https://raw.githubusercontent.com/$appRepo/main/version_manifest.json',
      ];

  /// 检查是否有最新版本（多端点并发竞速，首个返回合法完整清单者立即胜出并取消其余请求）
  Future<AppVersionInfo?> checkLatestVersion({
    String? customEndpoint,
    bool forceMock = false,
  }) async {
    if (forceMock) {
      return defaultMockVersion;
    }

    await syncCurrentVersionFromPlatform();

    final endpoints = customEndpoint != null
        ? [customEndpoint, ...manifestEndpoints]
        : manifestEndpoints;
    if (endpoints.isEmpty) return null;

    final tokens = <CancelToken>[];
    final completer = Completer<AppVersionInfo?>();
    var remaining = endpoints.length;
    var anyNetworkSuccess = false;
    var anyValidDecision = false;

    void cancelOtherRequests(CancelToken winner) {
      for (final t in tokens) {
        if (!identical(t, winner) && !t.isCancelled) {
          t.cancel('已从最快有效端点获取正式版本清单');
        }
      }
    }

    for (final endpoint in endpoints) {
      final token = CancelToken();
      tokens.add(token);

      unawaited(() async {
        try {
          if (token.isCancelled || completer.isCompleted) return;
          final uri = Uri.parse(endpoint);
          final queryParams = Map<String, String>.from(uri.queryParameters);
          queryParams['_t'] = DateTime.now().millisecondsSinceEpoch.toString();
          final requestUrl = uri.replace(queryParameters: queryParams).toString();

          final res = await _dio.get<dynamic>(
            requestUrl,
            cancelToken: token,
            options: Options(
              sendTimeout: const Duration(milliseconds: 3000),
              receiveTimeout: const Duration(milliseconds: 4000),
              headers: {
                'Cache-Control': 'no-cache, no-store, must-revalidate',
                'Pragma': 'no-cache',
              },
            ),
          );

          if (token.isCancelled || completer.isCompleted) return;

          if (res.statusCode == 200 && res.data != null) {
            Map<String, dynamic>? jsonMap;
            if (res.data is Map<String, dynamic>) {
              jsonMap = res.data as Map<String, dynamic>;
            } else if (res.data is Map) {
              jsonMap = Map<String, dynamic>.from(res.data as Map);
            } else if (res.data is String) {
              final decoded = jsonDecode((res.data as String).trim());
              if (decoded is Map<String, dynamic>) {
                jsonMap = decoded;
              } else if (decoded is Map) {
                jsonMap = Map<String, dynamic>.from(decoded);
              }
            }

            if (jsonMap != null) {
              anyNetworkSuccess = true;
              final info = AppVersionInfo.fromJson(jsonMap);
              final platformInfo = resolvePlatformInfo(info);
              final platformSha = platformInfo?.sha256?.trim() ?? '';
              final requiresSha = platformInfo != null &&
                  platformInfo.installMode != 'app_store' &&
                  !allowEmptySha256ForTest;
              final hasValidSha = _sha256HexPattern.hasMatch(platformSha);

              // 草稿或 SHA256 非法的清单绝不打断其余并发端点，直接跳过继续等待正式节点
              if (requiresSha && !hasValidSha) {
                debugPrint(
                  '[VersionCheckService] 节点 $endpoint 返回占位或非法摘要清单（sha256="${platformSha.isEmpty ? '空' : '格式错误'}"），等待其余节点',
                );
                return;
              }

              if (!completer.isCompleted) {
                anyValidDecision = true;
                cancelOtherRequests(token);
                completer.complete(isNewerVersion(info) ? info : null);
              }
            }
          }
        } catch (e) {
          if (!token.isCancelled) {
            debugPrint('[VersionCheckService] 节点 $endpoint 探测未响应: $e');
          }
        } finally {
          remaining--;
          if (remaining <= 0 && !completer.isCompleted) {
            if (!anyNetworkSuccess && !anyValidDecision) {
              completer.completeError(Exception('网络连接超时，无法连接至更新服务器'));
            } else {
              completer.complete(null);
            }
          }
        }
      }());
    }

    return completer.future;
  }

  static final Object _sessionTokenZoneKey = Object();

  /// 统一管理「下载校验 + 安装器拉起」完整会话生命周期（支持嵌套复用、同版本防重入及异常终态精准归档）
  Future<T> _withDownloadSession<T>(
    AppVersionInfo info,
    CancelToken? cancelToken,
    Future<T> Function(CancelToken sessionToken) body,
  ) async {
    final zoneToken = Zone.current[_sessionTokenZoneKey];
    final currentActive = activeDownload.value;
    if (zoneToken is CancelToken &&
        currentActive != null &&
        identical(currentActive.cancelToken, zoneToken)) {
      return await body(zoneToken);
    }

    if (currentActive != null &&
        currentActive.info.versionCode == info.versionCode) {
      throw StateError('相同版本的更新包正在下载中');
    }

    _lastDownloadVersionCode = info.versionCode;
    _lastDownloadError = null;
    _lastDownloadCancelled = false;
    final token = cancelToken ?? CancelToken();
    activeDownload.value = ActiveDownload(info: info, cancelToken: token);

    try {
      final result = await runZoned(
        () => body(token),
        zoneValues: {_sessionTokenZoneKey: token},
      );
      _lastDownloadError = null;
      _lastDownloadCancelled = false;
      return result;
    } catch (e) {
      final cancelled = token.isCancelled ||
          (e is DioException && e.type == DioExceptionType.cancel);
      if (cancelled) {
        _lastDownloadCancelled = true;
        _lastDownloadError = null;
      } else {
        _lastDownloadCancelled = false;
        _lastDownloadError = e;
      }
      rethrow;
    } finally {
      if (identical(activeDownload.value?.cancelToken, token)) {
        activeDownload.value = null;
      }
    }
  }

  /// 跨平台执行下载、校验与安装升级
  Future<void> executePlatformUpdate(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    if (kIsWeb) {
      throw UnsupportedError('Web 端请直接刷新页面获取最新版本');
    }

    if (isAndroidPlatform) {
      await _withDownloadSession<void>(
        info,
        cancelToken,
        (sessionToken) => _downloadAndInstallAndroidApk(
          info,
          onProgress: onProgress,
          cancelToken: sessionToken,
        ),
      );
      return;
    }

    if (isWindowsPlatform) {
      await _withDownloadSession<void>(
        info,
        cancelToken,
        (sessionToken) => _downloadAndExecuteWindowsInstaller(
          info,
          onProgress: onProgress,
          cancelToken: sessionToken,
        ),
      );
      return;
    }

    if (isMacOsPlatform) {
      await _withDownloadSession<void>(
        info,
        cancelToken,
        (sessionToken) => _downloadAndOpenMacInstaller(
          info,
          onProgress: onProgress,
          cancelToken: sessionToken,
        ),
      );
      return;
    }

    if (isIosPlatform || resolvePlatformInfo(info)?.installMode == 'browser') {
      final platformInfo = resolvePlatformInfo(info);
      final targetUrl =
          platformInfo?.storeUrl ?? platformInfo?.downloadUrl ?? info.downloadUrl;
      final opened = await openReleaseInBrowser(url: targetUrl);
      if (!opened) {
        throw Exception('无法唤起系统浏览器打开下载页面');
      }
      onProgress(1.0, null);
      return;
    }

    if (Platform.isLinux) {
      await _withDownloadSession<void>(
        info,
        cancelToken,
        (sessionToken) => _downloadAndOpenLinuxPackage(
          info,
          onProgress: onProgress,
          cancelToken: sessionToken,
        ),
      );
      return;
    }

    throw UnsupportedError('当前平台不支持应用内直装更新，请前往官方 Release 页面获取安装包');
  }

  /// 通过原生窗口通道（或桌面回退）在系统浏览器中打开指定链接或 GitHub Releases 页面
  Future<bool> openReleaseInBrowser({
    AppVersionInfo? info,
    String? url,
  }) async {
    final platformInfo = info != null ? resolvePlatformInfo(info) : null;
    final rawTarget = (url != null && url.trim().isNotEmpty)
        ? url.trim()
        : (platformInfo?.storeUrl ??
            platformInfo?.downloadUrl ??
            info?.downloadUrl ??
            'https://github.com/$appRepo/releases/latest');

    final parsed = Uri.tryParse(rawTarget);
    if (parsed == null ||
        (parsed.scheme.toLowerCase() != 'http' &&
            parsed.scheme.toLowerCase() != 'https')) {
      debugPrint('[VersionCheckService] 拒绝打开非 http/https 链接: $rawTarget');
      return false;
    }

    if (kIsWeb) return false;

    try {
      final res = await _windowChannel.invokeMethod<dynamic>('openUrl', {
        'url': rawTarget,
      });
      if (res is bool) return res;
      return true;
    } on MissingPluginException {
      if (Platform.isLinux) {
        try {
          final proc = await Process.run('xdg-open', [rawTarget], runInShell: false);
          return proc.exitCode == 0;
        } catch (_) {}
      } else if (Platform.isMacOS) {
        try {
          final proc = await Process.run('open', [rawTarget], runInShell: false);
          return proc.exitCode == 0;
        } catch (_) {}
      }
      return false;
    } catch (e) {
      debugPrint('[VersionCheckService] openReleaseInBrowser 调用失败: $e');
      return false;
    }
  }

  Future<void> _downloadAndInstallAndroidApk(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    await _withDownloadSession<void>(info, cancelToken, (sessionToken) async {
      final safeVersion = sanitizeVersionTag(info.versionName);
      final saveFile = await _downloadVerifiedPackage(
        info,
        fileName: 'mellow_music_v$safeVersion.apk',
        onProgress: onProgress,
        cancelToken: sessionToken,
      );
      if (sessionToken.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: saveFile.path),
          reason: '安装已取消',
        );
      }
      activeDownload.value = activeDownload.value?.copyWith(
        progress: 1.0,
        speedText: '正在唤起安装程序...',
      );
      await _installerChannel.invokeMethod('installApk', {
        'filePath': saveFile.path,
      });
    });
  }

  Future<void> _downloadAndExecuteWindowsInstaller(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    await _withDownloadSession<void>(info, cancelToken, (sessionToken) async {
      final safeVersion = sanitizeVersionTag(info.versionName);
      final saveFile = await _downloadVerifiedPackage(
        info,
        fileName: 'mellow_music_setup_v$safeVersion.exe',
        onProgress: onProgress,
        cancelToken: sessionToken,
      );
      if (sessionToken.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: saveFile.path),
          reason: '安装已取消',
        );
      }
      activeDownload.value = activeDownload.value?.copyWith(
        progress: 1.0,
        speedText: '正在唤起安装程序...',
      );
      final launched = await _installerChannel.invokeMethod<dynamic>(
        'launchInstaller',
        {'filePath': saveFile.path},
      );
      if (launched == true) {
        await _prepareExitForWindowsInstaller();
        return;
      }
      throw PlatformException(
        code: 'INSTALL_CANCELLED',
        message: '您已取消安装授权，可随时重试或通过浏览器下载安装包',
      );
    });
  }

  /// 主动请求退出当前应用（供 Windows 安装器或 macOS 拖拽覆盖后释放文件锁复用）
  Future<void> requestAppExit() => _prepareExitForWindowsInstaller();

  /// Windows/macOS 安装引导后刷盘并准备退出信号，及时释放当前进程对程序本体的文件锁
  Future<void> _prepareExitForWindowsInstaller() async {
    try {
      await StorageService.instance.flushShards();
    } catch (_) {}

    pendingInstallerExit.value = true;

    if (exitProcessHookForTest != null) {
      await exitProcessHookForTest!();
      return;
    }

    if (!kIsWeb &&
        !isWindowsOverride &&
        !isMacOsOverride &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        (Platform.isWindows || Platform.isMacOS)) {
      try {
        await const MethodChannel('com.kline.mellow_music/tray')
            .invokeMethod('setMinimizeToTray', {'enabled': false});
      } catch (_) {}
      try {
        await _windowChannel.invokeMethod('close');
      } catch (_) {}
      try {
        await SystemNavigator.pop();
      } catch (_) {}
      Future<void>.delayed(const Duration(milliseconds: 500), () {
        exit(0);
      });
    }
  }

  Future<void> _downloadAndOpenMacInstaller(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    await _withDownloadSession<void>(info, cancelToken, (sessionToken) async {
      final safeVersion = sanitizeVersionTag(info.versionName);
      final saveFile = await _downloadVerifiedPackage(
        info,
        fileName: 'mellow_music_v$safeVersion.dmg',
        onProgress: onProgress,
        cancelToken: sessionToken,
      );
      if (sessionToken.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: saveFile.path),
          reason: '安装已取消',
        );
      }
      activeDownload.value = activeDownload.value?.copyWith(
        progress: 1.0,
        speedText: '正在唤起安装程序...',
      );

      try {
        await _windowChannel.invokeMethod('openFile', {'path': saveFile.path});
      } catch (e) {
        debugPrint('[VersionCheckService] macOS window channel openFile 回退: $e');
        final proc =
            await Process.run('open', [saveFile.path], runInShell: false);
        if (proc.exitCode != 0) {
          final stderrText = proc.stderr?.toString().trim() ?? '';
          throw Exception(
            '打开 macOS 安装包失败 (exit=${proc.exitCode})${stderrText.isNotEmpty ? ': $stderrText' : ''}',
          );
        }
      }
    });
  }

  Future<void> _downloadAndOpenLinuxPackage(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    await _withDownloadSession<void>(info, cancelToken, (sessionToken) async {
      final safeVersion = sanitizeVersionTag(info.versionName);
      final saveFile = await _downloadVerifiedPackage(
        info,
        fileName: 'mellow_music_v$safeVersion.deb',
        onProgress: onProgress,
        cancelToken: sessionToken,
      );
      if (sessionToken.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: saveFile.path),
          reason: '安装已取消',
        );
      }
      activeDownload.value = activeDownload.value?.copyWith(
        progress: 1.0,
        speedText: '正在唤起安装程序...',
      );
      final proc =
          await Process.run('xdg-open', [saveFile.path], runInShell: false);
      if (proc.exitCode != 0) {
        final stderrText = proc.stderr?.toString().trim() ?? '';
        throw Exception(
          '打开 Linux 安装包失败 (exit=${proc.exitCode})${stderrText.isNotEmpty ? ': $stderrText' : ''}',
        );
      }
    });
  }

  /// 获取当前宿主平台的升级包配置（兼容单元测试平台覆写）
  PlatformUpdateInfo? resolvePlatformInfo(AppVersionInfo info) {
    if (isAndroidOverride) return info.platforms['android'];
    if (isMacOsOverride) return info.platforms['macos'];
    if (isWindowsOverride) return info.platforms['windows'];
    if (isIosOverride) return info.platforms['ios'];
    return info.currentPlatformInfo;
  }

  /// 统一安全分片/流式下载与校验核心：
  /// 1. 优先命中本地已通过 SHA256 校验的安装包 0 流量秒装；
  /// 2. 256KB 带宽探针优选测速；
  /// 3. >= 2MB 且支持 206 Range 时启用 4 路并发分片下载 + `.part` 断点续传 + 慢分片动态漂移；
  /// 4. 小包或不支持 206 时降级增强单流 `.part` 下载；
  /// 5. 全部通过 64 位 SHA256 铁闸校验后原子提交。
  Future<File> _downloadVerifiedPackage(
    AppVersionInfo info, {
    required String fileName,
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    return _withDownloadSession<File>(info, cancelToken, (token) async {
      final tempDir = downloadDirectoryOverride ?? await getTemporaryDirectory();
      final saveFile = File(p.join(tempDir.path, fileName));
      final partFile = File('${saveFile.path}.part');
      final metaFile = File('${saveFile.path}.part.meta');
      final platformInfo = resolvePlatformInfo(info);

      final rawCandidates = buildDownloadCandidateUrls(info);
      if (rawCandidates.isEmpty) {
        throw Exception('当前版本未提供可用的下载链接');
      }

      // 正式环境提前阻断无 SHA256 摘要或非 64 位十六进制的下载
      final expectedSha = platformInfo?.sha256?.trim().toLowerCase() ?? '';
      if (!allowEmptySha256ForTest && !_sha256HexPattern.hasMatch(expectedSha)) {
        throw Exception('安全校验拒绝：版本清单缺少合法 64 位安装包 SHA256 校验摘要');
      }

      // 命中本地同名且完整通过 SHA256 校验的已下载安装包时，直接 0 流量秒装
      if (await saveFile.exists()) {
        final cachedErr = await verifyDownloadedFile(
          saveFile,
          platformInfo,
          expectedSha256: expectedSha,
        );
        if (cachedErr == null) {
          debugPrint('[VersionCheckService] 命中本地已校验安装包缓存，0 流量秒装: ${saveFile.path}');
          onProgress(1.0, '本地缓存校验通过');
          return saveFile;
        }
        try {
          await saveFile.delete();
        } catch (_) {}
      }

      // 256KB 并发测速探测并对全部候选排序（同时收集 206 Range 支持及精确 totalBytes）
      final probeReport = await _probeCandidateUrls(
        rawCandidates,
        cancelToken: token,
      );
      if (token.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: rawCandidates.first),
          reason: '下载已取消',
        );
      }
      final candidates = probeReport.sortedUrls;

      // 从测速报告提取 206 Range 元信息；若无足够信息则必要时补一次轻量 0-0 探测
      final known200OnlyUrls = <String>{};
      int? rangeTotalBytes;
      for (final url in candidates) {
        final m = probeReport.metrics[url];
        if (m == null) continue;
        if (!m.supportsRange206) {
          known200OnlyUrls.add(url);
        } else if (m.totalBytes != null && m.totalBytes! > 0) {
          rangeTotalBytes ??= m.totalBytes;
        }
      }

      final shouldTryMultipart = rangeTotalBytes != null &&
          rangeTotalBytes >= multipartMinBytesForTest &&
          candidates.any((u) => !known200OnlyUrls.contains(u));

      String? lastVerifyError;
      if (shouldTryMultipart) {
        var multipartHasCompletedChunks = false;
        try {
          await _downloadMultipartWithResume(
            info: info,
            platformInfo: platformInfo,
            expectedSha: expectedSha,
            totalBytes: rangeTotalBytes,
            candidates: candidates,
            known200OnlyUrls: known200OnlyUrls,
            partFile: partFile,
            metaFile: metaFile,
            token: token,
            onProgress: onProgress,
            onCompletedChunksChanged: (hasAny) {
              multipartHasCompletedChunks = hasAny;
            },
          );
          final verifyErr = await verifyDownloadedFile(
            partFile,
            platformInfo,
            expectedSha256: expectedSha,
          );
          if (verifyErr == null) {
            await _commitVerifiedPartFile(
              partFile: partFile,
              saveFile: saveFile,
              metaFile: metaFile,
            );
            onProgress(1.0, null);
            return saveFile;
          }
          lastVerifyError = verifyErr;
          debugPrint('[VersionCheckService] 分片产物校验失败($verifyErr)，清理残片并降级纯净单流重试');
          await _safeDeletePartArtifacts(partFile, metaFile);
        } on _RangeUnsupportedFallbackException catch (e) {
          debugPrint('[VersionCheckService] 节点不支持 206 分片(${e.reason})，安全降级增强单流下载');
          await _safeDeletePartArtifacts(partFile, metaFile);
        } catch (e) {
          if (token.isCancelled) rethrow;
          if (multipartHasCompletedChunks) {
            debugPrint(
              '[VersionCheckService] 4路分片中途中断($e)，已保留本地分片断点 (.part / .part.meta) 供下次秒级续传',
            );
            rethrow;
          }
          debugPrint('[VersionCheckService] 4路分片未落盘有效分片即失败($e)，清理残片并尝试单流备选兜底');
          await _safeDeletePartArtifacts(partFile, metaFile);
        }
      }

      // 增强单流下载路径（<2MB 小包、不支持 206、或未产生有效断点的分片兜底）
      final singleResult = await _downloadSingleStreamWithFallback(
        candidates: candidates,
        platformInfo: platformInfo,
        expectedSha: expectedSha,
        partFile: partFile,
        saveFile: saveFile,
        metaFile: metaFile,
        token: token,
        onProgress: onProgress,
      );
      if (singleResult.savedFile != null) {
        return singleResult.savedFile!;
      }

      throw Exception(
        singleResult.lastVerifyError ??
            lastVerifyError ??
            '所有下载节点均不可用，请检查网络后重试',
      );
    });
  }

  int _computeChunkSize(int totalBytes) {
    if (totalBytes < 8 * 1024 * 1024) {
      return (totalBytes / 4).ceil().clamp(1, 2 * 1024 * 1024);
    }
    if (totalBytes <= 16 * 1024 * 1024) {
      return 2 * 1024 * 1024;
    }
    return (totalBytes / 8).ceil().clamp(2 * 1024 * 1024, 4 * 1024 * 1024);
  }

  Future<void> _downloadMultipartWithResume({
    required AppVersionInfo info,
    required PlatformUpdateInfo? platformInfo,
    required String expectedSha,
    required int totalBytes,
    required List<String> candidates,
    required Set<String> known200OnlyUrls,
    required File partFile,
    required File metaFile,
    required CancelToken token,
    required void Function(double progress, [String? speedText]) onProgress,
    void Function(bool hasCompletedChunks)? onCompletedChunksChanged,
  }) async {
    final chunkSize = _computeChunkSize(totalBytes);
    final chunkCount = (totalBytes / chunkSize).ceil();
    final chunkRanges = <({int index, int start, int end})>[];
    for (var i = 0; i < chunkCount; i++) {
      final start = i * chunkSize;
      final end = math.min(totalBytes - 1, start + chunkSize - 1);
      chunkRanges.add((index: i, start: start, end: end));
    }

    final completedChunks = <int>{};
    var canResume = false;
    if (await partFile.exists() && await metaFile.exists()) {
      try {
        final rawMeta = jsonDecode(await metaFile.readAsString());
        if (rawMeta is Map &&
            rawMeta['version'] == 1 &&
            rawMeta['versionCode'] == info.versionCode &&
            rawMeta['expectedSha256'] == expectedSha &&
            rawMeta['totalBytes'] == totalBytes &&
            rawMeta['chunkSize'] == chunkSize &&
            await partFile.length() == totalBytes) {
          final rawDone = rawMeta['completedChunks'];
          if (rawDone is List) {
            for (final item in rawDone) {
              if (item is int && item >= 0 && item < chunkCount) {
                completedChunks.add(item);
              }
            }
          }
          canResume = completedChunks.isNotEmpty;
        }
      } catch (_) {}
    }

    RandomAccessFile? raf;
    Future<void> ioChain = Future<void>.value();
    final resumeTempFile = File('${partFile.path}.resume');
    final groupToken = CancelToken();
    Object? firstError;
    StackTrace? firstStack;

    unawaited(token.whenCancel.then((_) {
      if (!groupToken.isCancelled) {
        groupToken.cancel('下载已取消');
      }
    }));

    Future<void> enqueueWrite(int offset, List<int> data) {
      final c = Completer<void>();
      ioChain = ioChain.then((_) async {
        try {
          final activeRaf = raf;
          if (activeRaf == null || groupToken.isCancelled || firstError != null) {
            c.completeError(StateError('分片文件句柄已关闭或分片组已中止'));
            return;
          }
          await activeRaf.setPosition(offset);
          await activeRaf.writeFrom(data);
          c.complete();
        } catch (e, st) {
          c.completeError(e, st);
        }
      });
      return c.future;
    }

    Future<void> persistMeta({bool checkGroupActive = true}) {
      final snapshot = jsonEncode({
        'version': 1,
        'versionCode': info.versionCode,
        'expectedSha256': expectedSha,
        'totalBytes': totalBytes,
        'chunkSize': chunkSize,
        'completedChunks': completedChunks.toList()..sort(),
      });
      final c = Completer<void>();
      ioChain = ioChain.then((_) async {
        try {
          if (checkGroupActive &&
              (raf == null || groupToken.isCancelled || firstError != null)) {
            c.completeError(StateError('分片文件句柄已关闭或分片组已中止'));
            return;
          }
          await metaFile.writeAsString(snapshot, flush: false);
          c.complete();
        } catch (e, st) {
          c.completeError(e, st);
        }
      });
      return c.future;
    }

    try {
      if (canResume) {
        onCompletedChunksChanged?.call(true);
        if (await resumeTempFile.exists()) {
          await resumeTempFile.delete();
        }
        await partFile.rename(resumeTempFile.path);
        raf = await partFile.open(mode: FileMode.write);
        await raf.truncate(totalBytes);

        // 安全从旧 .resume 文件流式回填已完成分片，绕开 FileMode.append 无随机偏移限制
        final reader = await resumeTempFile.open(mode: FileMode.read);
        try {
          for (final chunkIdx in completedChunks) {
            final range = chunkRanges[chunkIdx];
            var cursor = range.start;
            await reader.setPosition(cursor);
            while (cursor <= range.end) {
              final want = math.min(64 * 1024, range.end - cursor + 1);
              final buf = await reader.read(want);
              if (buf.isEmpty) {
                throw StateError('断点恢复文件损坏');
              }
              await raf.setPosition(cursor);
              await raf.writeFrom(buf);
              cursor += buf.length;
            }
          }
        } finally {
          await reader.close();
          if (await resumeTempFile.exists()) {
            await resumeTempFile.delete();
          }
        }
      } else {
        onCompletedChunksChanged?.call(false);
        await _safeDeletePartArtifacts(partFile, metaFile);
        if (await resumeTempFile.exists()) {
          await resumeTempFile.delete();
        }
        raf = await partFile.open(mode: FileMode.write);
        await raf.truncate(totalBytes);
        await persistMeta(checkGroupActive: false);
      }

      var initialBytes = 0;
      for (final idx in completedChunks) {
        final r = chunkRanges[idx];
        initialBytes += (r.end - r.start + 1);
      }

      var totalReceived = initialBytes;
      var maxReportedBytes = initialBytes;
      var speedWindowBytes = 0;
      var speedWindowStart = DateTime.now();
      var currentSpeedBps = 0.0;

      void reportProgressDelta(int delta, {bool forceEmit = false}) {
        totalReceived += delta;
        speedWindowBytes += delta;
        final now = DateTime.now();
        final elapsedMs = now.difference(speedWindowStart).inMilliseconds;
        if (elapsedMs >= 250) {
          currentSpeedBps = speedWindowBytes / (elapsedMs / 1000.0);
          speedWindowBytes = 0;
          speedWindowStart = now;
        }
        final clamped = totalReceived.clamp(0, totalBytes);
        if (!forceEmit && clamped < maxReportedBytes) return;
        maxReportedBytes = math.max(maxReportedBytes, clamped);

        final progress =
            (maxReportedBytes / totalBytes).clamp(0.0, 0.999);
        final speedLabel = _formatSpeedLabel(
          currentSpeedBps,
          receivedBytes: maxReportedBytes,
          totalBytes: totalBytes,
        );
        activeDownload.value = activeDownload.value?.copyWith(
          progress: progress,
          speedText: speedLabel,
        );
        onProgress(progress, speedLabel);
      }

      reportProgressDelta(0, forceEmit: true);

      final pendingQueue = chunkRanges
          .where((r) => !completedChunks.contains(r.index))
          .toList();
      var queueIndex = 0;
      final urlPenalty = <String, int>{};

      Future<void> runWorker() async {
        try {
          while (true) {
            if (groupToken.isCancelled || firstError != null) {
              return;
            }
            if (queueIndex >= pendingQueue.length) return;
            final chunk = pendingQueue[queueIndex++];

            await _downloadChunkWithDrift(
              chunkIndex: chunk.index,
              chunkStart: chunk.start,
              chunkEnd: chunk.end,
              totalBytes: totalBytes,
              candidates: candidates,
              known200OnlyUrls: known200OnlyUrls,
              urlPenalty: urlPenalty,
              token: groupToken,
              enqueueWrite: enqueueWrite,
              onBytesWritten: (count) => reportProgressDelta(count),
            );

            if (!groupToken.isCancelled && raf != null && firstError == null) {
              completedChunks.add(chunk.index);
              await persistMeta();
              onCompletedChunksChanged?.call(completedChunks.isNotEmpty);
            }
          }
        } catch (e, st) {
          final isGroupRelayCancel = e is DioException &&
              e.type == DioExceptionType.cancel &&
              groupToken.isCancelled &&
              !token.isCancelled;
          if (!isGroupRelayCancel) {
            final currentIsRelayCancel = firstError is DioException &&
                (firstError as DioException).type == DioExceptionType.cancel &&
                !token.isCancelled;
            if (firstError == null || currentIsRelayCancel) {
              firstError = e;
              firstStack = st;
            }
          } else {
            firstError ??= e;
            firstStack ??= st;
          }
          if (!groupToken.isCancelled) {
            groupToken.cancel('分片组异常中止');
          }
        }
      }

      final workerCount = math.min(
        math.max(1, multipartWorkersForTest),
        math.max(1, pendingQueue.length),
      );
      await Future.wait(
        List.generate(workerCount, (_) => runWorker()),
        eagerError: false,
      );

      await ioChain;
      if (firstError != null) {
        Error.throwWithStackTrace(firstError!, firstStack!);
      }
      if (token.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: candidates.first),
          reason: '下载已取消',
        );
      }
      await raf.flush();
    } finally {
      if (!groupToken.isCancelled) {
        groupToken.cancel('分片组收尾关闭');
      }
      try {
        await ioChain;
      } catch (_) {}
      try {
        await raf?.close();
      } catch (_) {}
      raf = null;
    }
  }

  Future<void> _downloadChunkWithDrift({
    required int chunkIndex,
    required int chunkStart,
    required int chunkEnd,
    required int totalBytes,
    required List<String> candidates,
    required Set<String> known200OnlyUrls,
    required Map<String, int> urlPenalty,
    required CancelToken token,
    required Future<void> Function(int offset, List<int> data) enqueueWrite,
    required void Function(int count) onBytesWritten,
  }) async {
    var currentPos = chunkStart;
    String? lastFailedUrl;
    Object? lastError;
    final maxAttempts = math.max(candidates.length * 3, 6);

    for (var attempt = 0;
        attempt < maxAttempts && currentPos <= chunkEnd;
        attempt++) {
      if (token.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: candidates.first),
          reason: '下载已取消',
        );
      }

      final eligible =
          candidates.where((u) => !known200OnlyUrls.contains(u)).toList();
      if (eligible.isEmpty) {
        throw const _RangeUnsupportedFallbackException('所有镜像均不支持 HTTP 206 Range');
      }

      eligible.sort((a, b) {
        final avoidA = a == lastFailedUrl ? 1 : 0;
        final avoidB = b == lastFailedUrl ? 1 : 0;
        if (avoidA != avoidB) return avoidA.compareTo(avoidB);
        final penCmp = (urlPenalty[a] ?? 0).compareTo(urlPenalty[b] ?? 0);
        if (penCmp != 0) return penCmp;
        return candidates.indexOf(a).compareTo(candidates.indexOf(b));
      });

      final url = eligible.first;
      final attemptToken = CancelToken();
      var aborted = false;
      var driftTriggered = false;
      var protocol200Violated = false;
      var attemptFinished = false;

      final linkCancel = token.whenCancel.then((_) {
        aborted = true;
        if (!attemptToken.isCancelled) {
          attemptToken.cancel('下载已取消');
        }
      });
      unawaited(linkCancel);

      final attemptStartAt = DateTime.now();
      var lastDataAt = attemptStartAt;
      var windowStartAt = attemptStartAt;
      var windowBytes = 0;

      final checkIntervalMs =
          (chunkStallTimeoutForTest.inMilliseconds ~/ 4).clamp(25, 500);
      Timer? watchTimer;
      StreamSubscription<List<int>>? sub;
      Future<void> writeQueue = Future<void>.value();

      try {
        final res = await _dio.get<ResponseBody>(
          url,
          cancelToken: attemptToken,
          options: Options(
            responseType: ResponseType.stream,
            sendTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 30),
            headers: {'Range': 'bytes=$currentPos-$chunkEnd'},
            validateStatus: (status) =>
                status != null && status >= 200 && status < 400,
          ),
        );

        final sc = res.statusCode ?? 0;
        if (sc == 200) {
          known200OnlyUrls.add(url);
          protocol200Violated = true;
          lastFailedUrl = url;
          final sub200 = res.data?.stream.listen((_) {});
          await sub200?.cancel();
          if (!attemptToken.isCancelled) {
            attemptToken.cancel('镜像违背 Range 返回 200 全量流');
          }
          continue;
        }
        if (sc != 206) {
          throw DioException.badResponse(
            statusCode: sc,
            requestOptions: res.requestOptions,
            response: Response(requestOptions: res.requestOptions, statusCode: sc),
          );
        }

        // 严格要求 206 响应携带合法 Content-Range，且起点与总字节数必须精准匹配，否则踢出防跨版本混拼
        final crHeader = res.headers.value('content-range');
        final m = crHeader != null ? _contentRangePattern.firstMatch(crHeader) : null;
        final respStart = m?.group(1) != null ? int.tryParse(m!.group(1)!) : null;
        final respTotal = m?.group(3) != null ? int.tryParse(m!.group(3)!) : null;
        if (m == null ||
            respStart == null ||
            respTotal == null ||
            respStart != currentPos ||
            respTotal != totalBytes) {
          known200OnlyUrls.add(url);
          lastFailedUrl = url;
          final badSub = res.data?.stream.listen((_) {});
          await badSub?.cancel();
          continue;
        }

        final stream = res.data?.stream;
        if (stream == null) {
          throw StateError('分片 #$chunkIndex 响应体流为空');
        }

        final streamCompleter = Completer<void>();

        watchTimer = Timer.periodic(
          Duration(milliseconds: checkIntervalMs),
          (t) {
            if (attemptFinished || aborted || token.isCancelled) {
              t.cancel();
              return;
            }
            final now = DateTime.now();
            final hasAlt = eligible.any((u) => u != url);
            final idle = now.difference(lastDataAt);
            if (idle >= chunkStallTimeoutForTest && hasAlt) {
              driftTriggered = true;
              aborted = true;
              urlPenalty[url] = (urlPenalty[url] ?? 0) + 1;
              lastFailedUrl = url;
              t.cancel();
              if (!attemptToken.isCancelled) {
                attemptToken.cancel('分片长时间无新字节，漂移至备选源');
              }
              if (!streamCompleter.isCompleted) streamCompleter.complete();
              return;
            }
            if (!hasAlt && idle >= lowSpeedTimeoutForTest) {
              aborted = true;
              t.cancel();
              if (!attemptToken.isCancelled) {
                attemptToken.cancel('唯一可用节点停滞超时');
              }
              if (!streamCompleter.isCompleted) {
                streamCompleter.completeError(
                  TimeoutException('分片 #$chunkIndex 下载停滞超时'),
                );
              }
              return;
            }

            final winElapsed = now.difference(windowStartAt);
            if (winElapsed >= chunkStallTimeoutForTest) {
              final sec = winElapsed.inMilliseconds / 1000.0;
              final bps = sec > 0 ? windowBytes / sec : 0.0;
              if (bps < chunkMinBytesPerSecForTest && hasAlt) {
                driftTriggered = true;
                aborted = true;
                urlPenalty[url] = (urlPenalty[url] ?? 0) + 1;
                lastFailedUrl = url;
                t.cancel();
                if (!attemptToken.isCancelled) {
                  attemptToken.cancel(
                    '分片速率过低 (${bps.toStringAsFixed(0)} B/s)，漂移至备选源',
                  );
                }
                if (!streamCompleter.isCompleted) streamCompleter.complete();
                return;
              }
              windowStartAt = now;
              windowBytes = 0;
            }
          },
        );

        sub = stream.listen(
          (rawChunk) {
            if (aborted || attemptFinished || token.isCancelled) return;
            if (rawChunk.isEmpty) return;

            final remaining = (chunkEnd + 1) - currentPos;
            if (remaining <= 0) {
              aborted = true;
              if (!attemptToken.isCancelled) {
                attemptToken.cancel('分片已满额完成');
              }
              if (!streamCompleter.isCompleted) streamCompleter.complete();
              return;
            }

            final data = rawChunk.length <= remaining
                ? rawChunk
                : rawChunk.sublist(0, remaining);
            final writeOffset = currentPos;
            currentPos += data.length;
            windowBytes += data.length;
            lastDataAt = DateTime.now();

            writeQueue = writeQueue.then((_) => enqueueWrite(writeOffset, data));
            onBytesWritten(data.length);

            if (currentPos > chunkEnd) {
              aborted = true;
              if (!attemptToken.isCancelled) {
                attemptToken.cancel('分片已满额完成');
              }
              if (!streamCompleter.isCompleted) streamCompleter.complete();
            }
          },
          onError: (Object err, StackTrace st) {
            if (driftTriggered || currentPos > chunkEnd) {
              if (!streamCompleter.isCompleted) streamCompleter.complete();
              return;
            }
            if (!streamCompleter.isCompleted) {
              streamCompleter.completeError(err, st);
            }
          },
          onDone: () {
            if (!streamCompleter.isCompleted) streamCompleter.complete();
          },
          cancelOnError: true,
        );

        await streamCompleter.future;
        await sub.cancel();
        await writeQueue;

        if (currentPos > chunkEnd) {
          return;
        }
        if (driftTriggered) {
          debugPrint(
            '[VersionCheckService] 分片 #$chunkIndex 从 $url 漂移续传 (已完成至偏移 $currentPos)',
          );
          continue;
        }
        // 流提前结束但未满 chunkEnd
        urlPenalty[url] = (urlPenalty[url] ?? 0) + 1;
        lastFailedUrl = url;
      } catch (e) {
        if (token.isCancelled) rethrow;
        if (protocol200Violated) continue;
        if (currentPos > chunkEnd) return;
        lastError = e;
        urlPenalty[url] = (urlPenalty[url] ?? 0) + 1;
        lastFailedUrl = url;
        debugPrint('[VersionCheckService] 分片 #$chunkIndex 节点 $url 失败: $e');
      } finally {
        attemptFinished = true;
        watchTimer?.cancel();
        await sub?.cancel();
        try {
          await writeQueue;
        } catch (_) {}
      }
    }

    if (candidates.every(known200OnlyUrls.contains)) {
      throw const _RangeUnsupportedFallbackException('全部候选均不支持 206 Range');
    }
    throw Exception(
      '分片 #$chunkIndex 下载失败 ($currentPos/$chunkEnd): ${lastError ?? '未知错误'}',
    );
  }

  Future<({File? savedFile, String? lastVerifyError})>
      _downloadSingleStreamWithFallback({
    required List<String> candidates,
    required PlatformUpdateInfo? platformInfo,
    required String expectedSha,
    required File partFile,
    required File saveFile,
    required File metaFile,
    required CancelToken token,
    required void Function(double progress, [String? speedText]) onProgress,
  }) async {
    String? lastVerifyError;
    for (final url in candidates) {
      if (token.isCancelled) {
        throw DioException.requestCancelled(
          requestOptions: RequestOptions(path: url),
          reason: '下载已取消',
        );
      }

      final attemptToken = CancelToken();
      var isAttemptFinished = false;
      var windowStartAt = DateTime.now();
      var windowStartBytes = 0;
      var latestBytes = 0;

      unawaited(token.whenCancel.then((_) {
        if (!isAttemptFinished && !attemptToken.isCancelled) {
          attemptToken.cancel('下载已取消');
        }
      }));

      final checkIntervalMs =
          (lowSpeedTimeoutForTest.inMilliseconds ~/ 2).clamp(20, 2000);
      final slowWatchTimer = Timer.periodic(
        Duration(milliseconds: checkIntervalMs),
        (timer) {
          if (isAttemptFinished) {
            timer.cancel();
            return;
          }
          if (token.isCancelled) {
            if (!attemptToken.isCancelled) {
              attemptToken.cancel('下载已取消');
            }
            timer.cancel();
            return;
          }
          final now = DateTime.now();
          final elapsed = now.difference(windowStartAt);
          if (elapsed >= lowSpeedTimeoutForTest) {
            final bytesInWindow = latestBytes - windowStartBytes;
            final elapsedSec = elapsed.inMilliseconds / 1000.0;
            final speedBps = elapsedSec > 0 ? bytesInWindow / elapsedSec : 0.0;
            if (speedBps < minDownloadBytesPerSecForTest) {
              debugPrint(
                '[VersionCheckService] 节点 $url 持续低速 (${speedBps.toStringAsFixed(0)} B/s)，切换下一镜像',
              );
              if (!attemptToken.isCancelled) {
                attemptToken.cancel('持续低速超时，切换下一镜像');
              }
              timer.cancel();
              return;
            }
            windowStartAt = now;
            windowStartBytes = latestBytes;
          }
        },
      );

      try {
        await _safeDeletePartArtifacts(partFile, metaFile);
        var lastReceived = 0;
        var lastTimestamp = DateTime.now().millisecondsSinceEpoch;
        var currentSpeedBytesPerSec = 0.0;
        var maxReportedProgress = 0.0;

        final response = await _dio.download(
          url,
          partFile.path,
          cancelToken: attemptToken,
          options: Options(
            receiveTimeout: const Duration(seconds: 90),
            sendTimeout: const Duration(seconds: 20),
          ),
          onReceiveProgress: (received, total) {
            latestBytes = received;
            final now = DateTime.now().millisecondsSinceEpoch;
            final deltaMs = now - lastTimestamp;
            if (deltaMs >= 250) {
              final bytesDelta = received - lastReceived;
              currentSpeedBytesPerSec = bytesDelta / (deltaMs / 1000.0);
              lastReceived = received;
              lastTimestamp = now;
            }

            final effectiveTotal = total > 0
                ? total
                : (platformInfo?.fileSize ?? 0);
            final double rawProgress = effectiveTotal > 0
                ? (received / effectiveTotal).clamp(0.0, total > 0 ? 0.999 : 0.99)
                : 0.0;
            final progress =
                rawProgress >= maxReportedProgress ? rawProgress : maxReportedProgress;
            maxReportedProgress = progress;

            final speedLabel = _formatSpeedLabel(
              currentSpeedBytesPerSec,
              receivedBytes: received,
              totalBytes: effectiveTotal,
            );

            activeDownload.value = activeDownload.value?.copyWith(
              progress: progress,
              speedText: speedLabel,
            );
            onProgress(progress, speedLabel);
          },
        );

        final sc = response.statusCode ?? 0;
        if ((sc == 200 || sc == 206) && await partFile.exists()) {
          final reason = await verifyDownloadedFile(
            partFile,
            platformInfo,
            expectedSha256: expectedSha,
          );
          if (reason != null) {
            lastVerifyError = reason;
            debugPrint('[VersionCheckService] 文件校验未通过($reason)，尝试备选节点');
            await _safeDeletePartArtifacts(partFile, metaFile);
            continue;
          }
          await _commitVerifiedPartFile(
            partFile: partFile,
            saveFile: saveFile,
            metaFile: metaFile,
          );
          onProgress(1.0, null);
          return (savedFile: saveFile, lastVerifyError: null);
        }
      } catch (e) {
        if (token.isCancelled) rethrow;
        debugPrint('[VersionCheckService] 节点 $url 下载失败: $e');
        await _safeDeletePartArtifacts(partFile, metaFile);
      } finally {
        isAttemptFinished = true;
        slowWatchTimer.cancel();
      }
    }
    return (savedFile: null, lastVerifyError: lastVerifyError);
  }

  Future<void> _commitVerifiedPartFile({
    required File partFile,
    required File saveFile,
    required File metaFile,
  }) async {
    if (await saveFile.exists()) {
      await saveFile.delete();
    }
    await partFile.rename(saveFile.path);
    if (await metaFile.exists()) {
      try {
        await metaFile.delete();
      } catch (_) {}
    }
  }

  Future<void> _safeDeletePartArtifacts(File partFile, File metaFile) async {
    if (await partFile.exists()) {
      try {
        await partFile.delete();
      } catch (_) {}
    }
    if (await metaFile.exists()) {
      try {
        await metaFile.delete();
      } catch (_) {}
    }
  }

  String _formatBytesText(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }

  String? _formatSpeedLabel(
    double bytesPerSec, {
    required int receivedBytes,
    int totalBytes = 0,
  }) {
    String? rate;
    if (bytesPerSec >= 1024 * 1024) {
      rate = '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    } else if (bytesPerSec >= 1024) {
      rate = '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }

    if (totalBytes > 0) {
      final useMb = totalBytes >= 1024 * 1024;
      final recvStr = useMb
          ? '${(receivedBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
          : _formatBytesText(receivedBytes);
      final totalStr = useMb
          ? '${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
          : _formatBytesText(totalBytes);
      return rate != null ? '$recvStr / $totalStr · $rate' : '$recvStr / $totalStr';
    }

    final downloadedMb = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
    return rate != null ? '已下 $downloadedMb MB · $rate' : '已下 $downloadedMb MB';
  }

  /// 流式 SHA256 文件完整性与安全校验（避免 readAsBytes 引发 OOM）
  @visibleForTesting
  Future<String?> verifyDownloadedFile(
    File file,
    PlatformUpdateInfo? info, {
    String? expectedSha256,
  }) async {
    if (!await file.exists()) return '文件不存在';
    final len = await file.length();
    if (len < minInstallerBytesForTest) {
      return '文件过小($len B)';
    }

    final rawSha = (expectedSha256 ?? info?.sha256)?.trim().toLowerCase();
    if (rawSha == null || rawSha.isEmpty) {
      if (allowEmptySha256ForTest) {
        return null;
      }
      return '安全校验拒绝：缺少 SHA256 校验摘要';
    }

    // 流式分块计算 SHA256 摘要，避免几十 MB 安装包全量读入内存导致 OOM
    final digest = await sha256.bind(file.openRead()).first;
    final actualSha = digest.toString().toLowerCase();
    if (actualSha != rawSha) {
      return 'SHA256 不一致: 期望 $rawSha, 实际 $actualSha';
    }
    return null;
  }

  /// 预置的 Mock 稳定新版本（供无网或演练验证）
  static const AppVersionInfo defaultMockVersion = AppVersionInfo(
    versionCode: 99,
    versionName: '1.2.0-Release',
    publishDate: '2026-10-10',
    releaseNotes:
        '1. 【切歌无缝自动起播】：重构音频切歌逻辑，彻底解决切歌卡住、延迟或暂停拦截的缺陷；\n2. 【歌词降噪与单行预览】：网易云歌词精准梯级匹配，播放页换源下方新增单行实时歌词随唱高亮胶囊；\n3. 【天顶打孔融合与双点手势】：顶部保留大气呼吸留白，全新柔性双点分页指示器，左右滑动与点击无缝翻转。',
    isForceUpdate: false,
    platforms: {
      'android': PlatformUpdateInfo(
        downloadUrl:
            'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.10/Mellow-Music-Android-arm64.apk',
        backupUrl:
            'https://edgeone.gh-proxy.org/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.10/Mellow-Music-Android-arm64.apk',
        fileSize: 20938241,
        installMode: 'in_app_download',
      ),
      'windows': PlatformUpdateInfo(
        downloadUrl:
            'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.10/Mellow-Music-Windows-x64-Setup.exe',
        backupUrl:
            'https://edgeone.gh-proxy.org/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.10/Mellow-Music-Windows-x64-Setup.exe',
        fileSize: 42100000,
        installMode: 'in_app_download',
      ),
      'macos': PlatformUpdateInfo(
        downloadUrl:
            'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.10/Mellow-Music-macOS.dmg',
        backupUrl:
            'https://edgeone.gh-proxy.org/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.10/Mellow-Music-macOS.dmg',
        fileSize: 38200000,
        installMode: 'in_app_download',
      ),
    },
  );
}

class _ProbeCandidateMetrics {
  final String url;
  final int bytesReceived;
  final int elapsedMs;
  final double throughputBps;
  final bool supportsRange206;
  final int? totalBytes;

  const _ProbeCandidateMetrics({
    required this.url,
    required this.bytesReceived,
    required this.elapsedMs,
    required this.throughputBps,
    required this.supportsRange206,
    required this.totalBytes,
  });
}

class _CandidateProbeReport {
  final List<String> sortedUrls;
  final List<String> succeededUrls;
  final Map<String, _ProbeCandidateMetrics> metrics;

  const _CandidateProbeReport({
    required this.sortedUrls,
    required this.succeededUrls,
    required this.metrics,
  });
}

class _RangeUnsupportedFallbackException implements Exception {
  final String reason;
  const _RangeUnsupportedFallbackException(this.reason);
}
