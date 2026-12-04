import 'dart:async';
import 'dart:convert';
import 'dart:io';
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

  @visibleForTesting
  Future<void> Function()? exitProcessHookForTest;

  @visibleForTesting
  Duration lowSpeedTimeoutForTest = const Duration(seconds: 10);

  @visibleForTesting
  int minDownloadBytesPerSecForTest = 4 * 1024;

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
  int currentVersionCode = 7;
  String currentVersionName = '1.1.5';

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

  /// 第三方反代镜像列表（仅作为官方源直连失败时的后置备选，且产物受强 SHA256 校验保护）
  static const List<String> gitHubProxyMirrors = [
    'https://gh-proxy.com/',
    'https://gh-proxy.org/',
    'https://hk.gh-proxy.org/',
  ];

  /// 净化版本号字符串，仅保留安全字符 `[a-zA-Z0-9._+-]` 防止路径穿越或命令注入
  static String sanitizeVersionTag(String rawVersion) {
    final cleaned = rawVersion.replaceAll(RegExp(r'[^a-zA-Z0-9._+\-]'), '_');
    return cleaned.isEmpty ? '0.0.0' : cleaned;
  }

  /// 生成候选下载列表：优先官方直连 URL，第三方反代置于后续备选
  static List<String> buildAcceleratedDownloadUrls(String? originalUrl) {
    if (originalUrl == null || originalUrl.trim().isEmpty) return [];
    var cleanUrl = originalUrl.trim();
    for (final mirror in gitHubProxyMirrors) {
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

  /// 对候选下载节点并发轻量测速探测（带 Range: bytes=0-0 的轻量 GET 探针，复用共享 Dio）
  static Future<List<String>> raceCandidateUrls(
    List<String> urls, {
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    if (urls.length <= 1) return urls;
    final results = <String, int>{};
    final originalIndex = <String, int>{
      for (int i = 0; i < urls.length; i++) urls[i]: i,
    };
    final futures = <Future<void>>[];
    final probeDio = VersionCheckService()._dio;

    for (final url in urls) {
      futures.add(() async {
        final cancelToken = CancelToken();
        final sw = Stopwatch()..start();
        try {
          final res = await probeDio.get<ResponseBody>(
            url,
            cancelToken: cancelToken,
            options: Options(
              responseType: ResponseType.stream,
              sendTimeout: timeout,
              receiveTimeout: timeout,
              headers: const {'Range': 'bytes=0-0'},
              validateStatus: (status) =>
                  status != null && status >= 200 && status < 400,
            ),
          );
          if (res.statusCode == 200 || res.statusCode == 206) {
            final stream = res.data?.stream;
            if (stream != null) {
              await stream.take(1).drain<void>().timeout(timeout);
            }
            results[url] = sw.elapsedMilliseconds;
          }
        } catch (_) {
        } finally {
          if (!cancelToken.isCancelled) {
            cancelToken.cancel('测速探针完成');
          }
        }
      }());
    }

    await Future.wait(futures);
    if (results.isEmpty) return urls;

    final sorted = urls.toList()
      ..sort((a, b) {
        final tA = results[a] ?? 999999;
        final tB = results[b] ?? 999999;
        final cmp = tA.compareTo(tB);
        if (cmp != 0) return cmp;
        return (originalIndex[a] ?? 0).compareTo(originalIndex[b] ?? 0);
      });
    return sorted;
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

  /// 远程清单探测地址（首选官方 Release 最新已签发资产清单及其存活加速镜像，分支主清单作为末位兜底）
  static List<String> get manifestEndpoints => [
        'https://github.com/$appRepo/releases/latest/download/version_manifest.json',
        'https://gh-proxy.com/https://github.com/$appRepo/releases/latest/download/version_manifest.json',
        'https://gh-proxy.org/https://github.com/$appRepo/releases/latest/download/version_manifest.json',
        'https://hk.gh-proxy.org/https://github.com/$appRepo/releases/latest/download/version_manifest.json',
        'https://raw.githubusercontent.com/$appRepo/main/version_manifest.json',
        'https://cdn.jsdelivr.net/gh/$appRepo@main/version_manifest.json',
        'https://gh-proxy.com/https://raw.githubusercontent.com/$appRepo/main/version_manifest.json',
      ];

  /// 检查是否有最新版本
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

    bool networkSuccess = false;
    for (final endpoint in endpoints) {
      try {
        final uri = Uri.parse(endpoint);
        final queryParams = Map<String, String>.from(uri.queryParameters);
        queryParams['_t'] = DateTime.now().millisecondsSinceEpoch.toString();
        final requestUrl = uri.replace(queryParameters: queryParams).toString();

        final res = await _dio.get<dynamic>(
          requestUrl,
          options: Options(
            sendTimeout: const Duration(milliseconds: 3000),
            receiveTimeout: const Duration(milliseconds: 4000),
            headers: {
              'Cache-Control': 'no-cache, no-store, must-revalidate',
              'Pragma': 'no-cache',
            },
          ),
        );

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
            networkSuccess = true;
            final info = AppVersionInfo.fromJson(jsonMap);
            final platformInfo = _resolvePlatformInfo(info);
            final platformSha = platformInfo?.sha256?.trim() ?? '';
            final requiresSha = platformInfo != null &&
                platformInfo.installMode != 'app_store' &&
                !allowEmptySha256ForTest;
            if (requiresSha && platformSha.isEmpty) {
              debugPrint(
                '[VersionCheckService] 节点 $endpoint 返回占位草稿清单（当前平台 sha256 为空），跳过并探测下一节点',
              );
              continue;
            }
            if (isNewerVersion(info)) {
              return info;
            } else {
              return null; // 已经是最新版
            }
          }
        }
      } catch (e) {
        debugPrint('[VersionCheckService] 节点 $endpoint 探测未响应: $e');
      }
    }

    if (!networkSuccess) {
      throw Exception('网络连接超时，无法连接至更新服务器');
    }

    return null;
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
      await _downloadAndInstallAndroidApk(
        info,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
      return;
    }

    if (isWindowsPlatform) {
      await _downloadAndExecuteWindowsInstaller(
        info,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
      return;
    }

    if (isMacOsPlatform) {
      await _downloadAndOpenMacInstaller(
        info,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
      return;
    }

    if (isIosPlatform || _resolvePlatformInfo(info)?.installMode == 'browser') {
      final platformInfo = _resolvePlatformInfo(info);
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
      await _downloadAndOpenLinuxPackage(
        info,
        onProgress: onProgress,
        cancelToken: cancelToken,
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
    final platformInfo = info != null ? _resolvePlatformInfo(info) : null;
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
    final safeVersion = sanitizeVersionTag(info.versionName);
    final saveFile = await _downloadVerifiedPackage(
      info,
      fileName: 'mellow_music_v$safeVersion.apk',
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    await _installerChannel.invokeMethod('installApk', {
      'filePath': saveFile.path,
    });
  }

  Future<void> _downloadAndExecuteWindowsInstaller(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    final safeVersion = sanitizeVersionTag(info.versionName);
    final saveFile = await _downloadVerifiedPackage(
      info,
      fileName: 'mellow_music_setup_v$safeVersion.exe',
      onProgress: onProgress,
      cancelToken: cancelToken,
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
    final safeVersion = sanitizeVersionTag(info.versionName);
    final saveFile = await _downloadVerifiedPackage(
      info,
      fileName: 'mellow_music_v$safeVersion.dmg',
      onProgress: onProgress,
      cancelToken: cancelToken,
    );

    try {
      await _windowChannel.invokeMethod('openFile', {'path': saveFile.path});
    } catch (e) {
      debugPrint('[VersionCheckService] macOS window channel openFile 回退: $e');
      await Process.run('open', [saveFile.path], runInShell: false);
    }
  }

  Future<void> _downloadAndOpenLinuxPackage(
    AppVersionInfo info, {
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    final safeVersion = sanitizeVersionTag(info.versionName);
    final saveFile = await _downloadVerifiedPackage(
      info,
      fileName: 'mellow_music_v$safeVersion.deb',
      onProgress: onProgress,
      cancelToken: cancelToken,
    );
    await Process.run('xdg-open', [saveFile.path], runInShell: false);
  }

  PlatformUpdateInfo? _resolvePlatformInfo(AppVersionInfo info) {
    if (isAndroidOverride) return info.platforms['android'];
    if (isMacOsOverride) return info.platforms['macos'];
    if (isWindowsOverride) return info.platforms['windows'];
    if (isIosOverride) return info.platforms['ios'];
    return info.currentPlatformInfo;
  }

  /// 统一安全流式下载与校验核心（带并发锁、本地已校验包 0 流量缓存命中、无 Content-Length 进度反馈及强 SHA256 校验）
  Future<File> _downloadVerifiedPackage(
    AppVersionInfo info, {
    required String fileName,
    required void Function(double progress, [String? speedText]) onProgress,
    CancelToken? cancelToken,
  }) async {
    final running = activeDownload.value;
    if (running != null && running.info.versionCode == info.versionCode) {
      throw StateError('相同版本的更新包正在下载中');
    }

    final token = cancelToken ?? CancelToken();
    activeDownload.value = ActiveDownload(info: info, cancelToken: token);

    try {
      final tempDir = downloadDirectoryOverride ?? await getTemporaryDirectory();
      final saveFile = File(p.join(tempDir.path, fileName));
      final platformInfo = _resolvePlatformInfo(info);

      // 优先官方直连地址，仅在官方失败时回退加速节点
      final rawCandidates = <String>{
        ...buildAcceleratedDownloadUrls(platformInfo?.downloadUrl),
        ...buildAcceleratedDownloadUrls(platformInfo?.backupUrl),
        if (platformInfo == null)
          ...buildAcceleratedDownloadUrls(info.downloadUrl),
      }.toList();

      if (rawCandidates.isEmpty) {
        throw Exception('当前版本未提供可用的下载链接');
      }

      // 正式环境提前阻断无 SHA256 摘要的下载，防止耗费流量下载未签名受信任包
      final expectedSha = platformInfo?.sha256?.trim();
      if ((expectedSha == null || expectedSha.isEmpty) &&
          !allowEmptySha256ForTest) {
        throw Exception('安全校验拒绝：版本清单缺少安装包 SHA256 校验摘要');
      }

      // 命中本地同名且完整通过 SHA256 校验的已下载安装包时，直接 0 流量秒装
      if (await saveFile.exists()) {
        final cachedErr = await verifyDownloadedFile(saveFile, platformInfo);
        if (cachedErr == null) {
          debugPrint('[VersionCheckService] 命中本地已校验安装包缓存，0 流量秒装: ${saveFile.path}');
          onProgress(1.0, '本地缓存校验通过');
          return saveFile;
        }
        try {
          await saveFile.delete();
        } catch (_) {}
      }

      // 并发轻量 GET 测速并对直连/反代候选节点按实测响应排序
      final candidates = await raceCandidateUrls(rawCandidates);

      String? lastVerifyError;
      for (final url in candidates) {
        if (token.isCancelled) {
          throw DioException.requestCancelled(
            requestOptions: RequestOptions(path: url),
            reason: '下载已取消',
          );
        }

        final attemptToken = CancelToken();
        bool isAttemptFinished = false;
        DateTime windowStartAt = DateTime.now();
        int windowStartBytes = 0;
        int latestBytes = 0;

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
              final speedBps =
                  elapsedSec > 0 ? bytesInWindow / elapsedSec : 0.0;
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
          if (await saveFile.exists()) {
            await saveFile.delete();
          }
          int lastReceived = 0;
          int lastTimestamp = DateTime.now().millisecondsSinceEpoch;
          double currentSpeedBytesPerSec = 0.0;

          final response = await _dio.download(
            url,
            saveFile.path,
            cancelToken: attemptToken,
            options: Options(
              receiveTimeout: const Duration(seconds: 90),
              sendTimeout: const Duration(seconds: 20),
            ),
            onReceiveProgress: (received, total) {
              latestBytes = received;
              final now = DateTime.now().millisecondsSinceEpoch;
              final deltaMs = now - lastTimestamp;
              if (deltaMs >= 500) {
                final bytesDelta = received - lastReceived;
                currentSpeedBytesPerSec = bytesDelta / (deltaMs / 1000.0);
                lastReceived = received;
                lastTimestamp = now;
              }

              final effectiveTotal = total > 0
                  ? total
                  : (platformInfo?.fileSize ?? 0);
              final double progress = effectiveTotal > 0
                  ? (received / effectiveTotal).clamp(0.0, total > 0 ? 1.0 : 0.99)
                  : 0.0; // 未知总长时传 0.0 触发 UI 不确定进度条动画

              final speedLabel = _formatSpeedLabel(
                currentSpeedBytesPerSec,
                receivedBytes: received,
                unknownTotal: effectiveTotal <= 0,
              );

              activeDownload.value = activeDownload.value?.copyWith(
                progress: progress,
                speedText: speedLabel,
              );
              onProgress(progress, speedLabel);
            },
          );

          if (response.statusCode == 200 && await saveFile.exists()) {
            final reason = await verifyDownloadedFile(saveFile, platformInfo);
            if (reason != null) {
              lastVerifyError = reason;
              debugPrint('[VersionCheckService] 文件校验未通过($reason)，尝试备选节点');
              await saveFile.delete();
              continue;
            }
            onProgress(1.0, null);
            return saveFile;
          }
        } catch (e) {
          if (token.isCancelled) rethrow;
          debugPrint('[VersionCheckService] 节点 $url 下载失败: $e');
          if (await saveFile.exists()) {
            try {
              await saveFile.delete();
            } catch (_) {}
          }
        } finally {
          isAttemptFinished = true;
          slowWatchTimer.cancel();
        }
      }

      throw Exception(
        lastVerifyError ?? '所有下载节点均不可用，请检查网络后重试',
      );
    } finally {
      activeDownload.value = null;
    }
  }

  String? _formatSpeedLabel(
    double bytesPerSec, {
    required int receivedBytes,
    required bool unknownTotal,
  }) {
    String? rate;
    if (bytesPerSec >= 1024 * 1024) {
      rate = '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    } else if (bytesPerSec >= 1024) {
      rate = '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }

    if (unknownTotal) {
      final downloadedMb = (receivedBytes / (1024 * 1024)).toStringAsFixed(1);
      return rate != null ? '已下 $downloadedMb MB · $rate' : '已下 $downloadedMb MB';
    }
    return rate;
  }

  /// 流式 SHA256 文件完整性与安全校验（避免 readAsBytes 引发 OOM）
  @visibleForTesting
  Future<String?> verifyDownloadedFile(
    File file,
    PlatformUpdateInfo? info,
  ) async {
    if (!await file.exists()) return '文件不存在';
    final len = await file.length();
    if (len < minInstallerBytesForTest) {
      return '文件过小($len B)';
    }

    final expectedSha = info?.sha256?.trim().toLowerCase();
    if (expectedSha == null || expectedSha.isEmpty) {
      if (allowEmptySha256ForTest) {
        return null;
      }
      return '安全校验拒绝：缺少 SHA256 校验摘要';
    }

    // 流式分块计算 SHA256 摘要，避免几十 MB 安装包全量读入内存导致 OOM
    final digest = await sha256.bind(file.openRead()).first;
    final actualSha = digest.toString().toLowerCase();
    if (actualSha != expectedSha) {
      return 'SHA256 不一致: 期望 $expectedSha, 实际 $actualSha';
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
            'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Android-arm64.apk',
        backupUrl:
            'https://gh-proxy.com/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Android-arm64.apk',
        fileSize: 20938241,
        installMode: 'in_app_download',
      ),
      'windows': PlatformUpdateInfo(
        downloadUrl:
            'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Windows-x64-Setup.exe',
        backupUrl:
            'https://gh-proxy.com/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Windows-x64-Setup.exe',
        fileSize: 42100000,
        installMode: 'in_app_download',
      ),
      'macos': PlatformUpdateInfo(
        downloadUrl:
            'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-macOS.dmg',
        backupUrl:
            'https://gh-proxy.com/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-macOS.dmg',
        fileSize: 38200000,
        installMode: 'in_app_download',
      ),
    },
  );
}
