import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mellow_music/core/services/version_check_service.dart';

class _MockBytesAdapter implements HttpClientAdapter {
  final Uint8List payloadBytes;
  final bool omitContentLength;

  _MockBytesAdapter(this.payloadBytes, {this.omitContentLength = false});

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final headers = <String, List<String>>{
      Headers.contentTypeHeader: ['application/octet-stream'],
      if (!omitContentLength)
        Headers.contentLengthHeader: [payloadBytes.length.toString()],
    };
    return ResponseBody.fromBytes(payloadBytes, 200, headers: headers);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VersionCheckService - OTA 安全校验、全端版本同步与多平台安装器测试', () {
    late VersionCheckService service;
    late List<MethodCall> installerCalls;
    late List<MethodCall> windowCalls;

    setUp(() {
      service = VersionCheckService();
      service.isAndroidOverride = true;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 1024 * 1024;
      service.downloadDirectoryOverride = null;
      installerCalls = [];
      windowCalls = [];

      const installerChannel =
          MethodChannel('com.kline.mellow_music/app_installer');
      const windowChannel = MethodChannel('com.kline.mellow_music/window');
      service.setMockInstallerChannel(installerChannel);
      service.setMockWindowChannel(windowChannel);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        installerChannel,
        (MethodCall call) async {
          installerCalls.add(call);
          if (call.method == 'getAppVersion') {
            return {
              'versionName': '1.1.3',
              'versionCode': 5,
            };
          } else if (call.method == 'installApk') {
            return true;
          }
          return null;
        },
      );

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        windowChannel,
        (MethodCall call) async {
          windowCalls.add(call);
          if (call.method == 'openFile') {
            return true;
          }
          return null;
        },
      );
    });

    tearDown(() {
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 1024 * 1024;
      service.downloadDirectoryOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.kline.mellow_music/app_installer'),
        null,
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('com.kline.mellow_music/window'),
        null,
      );
    });

    test('syncCurrentVersionFromPlatform 全端动态同步原生版本号（含非 Android 平台）',
        () async {
      service.isAndroidOverride = false;
      await service.syncCurrentVersionFromPlatform();

      expect(service.currentVersionName, '1.1.3');
      expect(service.currentVersionCode, 5);
      expect(installerCalls.any((c) => c.method == 'getAppVersion'), isTrue);
    });

    test('清单与下载候选优先官方 Release 最新清单与直连，存活反代后置兜底', () {
      final endpoints = VersionCheckService.manifestEndpoints;
      expect(
        endpoints.first,
        'https://github.com/Kline-x/mellow-music-player/releases/latest/download/version_manifest.json',
      );
      expect(endpoints.any((u) => u.contains('edgeone.gh-proxy.org')), isTrue);
      expect(endpoints.any((u) => u.contains('cdn.gh-proxy.org')), isTrue);
      expect(endpoints.any((u) => u.contains('gh-proxy.org')), isTrue);
      expect(endpoints.any((u) => u.contains('gh-proxy.com')), isTrue);
      expect(endpoints.any((u) => u.contains('hk.gh-proxy.org')), isFalse);
      expect(endpoints.any((u) => u.contains('raw.githubusercontent.com')), isTrue);

      const originalUrl =
          'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Android-arm64.apk';
      final candidates =
          VersionCheckService.buildAcceleratedDownloadUrls(originalUrl);
      expect(candidates.first, originalUrl);
      expect(candidates.any((u) => u.contains('edgeone.gh-proxy.org')), isTrue);
      expect(candidates.any((u) => u.contains('cdn.gh-proxy.org')), isTrue);
      expect(candidates.any((u) => u.contains('gh-proxy.org')), isTrue);
      expect(candidates.any((u) => u.contains('hk.gh-proxy.org')), isFalse);
    });

    test('sanitizeVersionTag 严防命令注入与路径穿越字符', () {
      expect(
        VersionCheckService.sanitizeVersionTag('1.2.0 & calc.exe'),
        '1.2.0___calc.exe',
      );
      expect(
        VersionCheckService.sanitizeVersionTag('../../evil;rm -rf'),
        '.._.._evil_rm_-rf',
      );
      expect(VersionCheckService.sanitizeVersionTag('1.1.5-beta+7'), '1.1.5-beta+7');
    });

    test('流式 SHA256 校验：空摘要强制拒绝安装，错配摘要拒绝，匹配摘要放行', () async {
      final tempDir = Directory.systemTemp.createTempSync('verify_sha_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final file = File('${tempDir.path}/installer.apk');
      final content = Uint8List.fromList(List.filled(1024 * 1024 + 64, 42));
      file.writeAsBytesSync(content);
      final validSha = sha256.convert(content).toString();

      // 1. 缺失或空 SHA256 在默认正式环境必须拒绝
      final missingErr = await service.verifyDownloadedFile(
        file,
        const PlatformUpdateInfo(sha256: null),
      );
      expect(missingErr, isNotNull);
      expect(missingErr, contains('SHA256'));

      final emptyErr = await service.verifyDownloadedFile(
        file,
        const PlatformUpdateInfo(sha256: '   '),
      );
      expect(emptyErr, isNotNull);

      // 2. 错配 SHA256 拒绝
      final mismatchErr = await service.verifyDownloadedFile(
        file,
        const PlatformUpdateInfo(sha256: 'deadbeef'),
      );
      expect(mismatchErr, contains('SHA256 不一致'));

      // 3. 正确 SHA256 通过
      final ok = await service.verifyDownloadedFile(
        file,
        PlatformUpdateInfo(sha256: validSha),
      );
      expect(ok, isNull);
    });

    test('executePlatformUpdate 在 Android 与 macOS 端强制 SHA256 + 无 Content-Length 进度反馈 + openFile 通道调用',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('ota_exec_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      service.downloadDirectoryOverride = tempDir;
      service.minInstallerBytesForTest = 64;

      final payload = Uint8List.fromList(utf8.encode('A' * 2048));
      final validSha = sha256.convert(payload).toString();
      service.customDio = Dio()
        ..httpClientAdapter = _MockBytesAdapter(payload, omitContentLength: true);

      // 1. Android：无 sha256 强制报错拦截
      await expectLater(
        service.executePlatformUpdate(
          const AppVersionInfo(
            versionCode: 99,
            versionName: '1.2.0',
            releaseNotes: 'test',
            publishDate: '2026-12-04',
            platforms: {
              'android': PlatformUpdateInfo(
                downloadUrl: 'https://github.com/Kline-x/test/app.apk',
              ),
            },
          ),
          onProgress: (_, [__]) {},
        ),
        throwsException,
      );

      // 2. Android：带合法 SHA256 且无 Content-Length 时正常下载、回调合理进度并调 installApk
      final progressEvents = <(double, String?)>[];
      await service.executePlatformUpdate(
        AppVersionInfo(
          versionCode: 99,
          versionName: '1.2.0',
          releaseNotes: 'test',
          publishDate: '2026-12-04',
          platforms: {
            'android': PlatformUpdateInfo(
              downloadUrl: 'https://github.com/Kline-x/test/app.apk',
              sha256: validSha,
            ),
          },
        ),
        onProgress: (p, [s]) => progressEvents.add((p, s)),
      );

      expect(progressEvents.any((e) => e.$1 == 0.0), isTrue);
      expect(progressEvents.last.$1, 1.0);
      expect(installerCalls.any((c) => c.method == 'installApk'), isTrue);

      // 3. macOS：模拟 Platform.isMacOS 下通过 window channel openFile 打开 DMG 且执行了 SHA256 校验
      service.isAndroidOverride = false;
      service.isMacOsOverride = true;
      await service.executePlatformUpdate(
        AppVersionInfo(
          versionCode: 100,
          versionName: '1.2.1',
          releaseNotes: 'mac test',
          publishDate: '2026-12-04',
          platforms: {
            'macos': PlatformUpdateInfo(
              downloadUrl: 'https://github.com/Kline-x/test/app.dmg',
              sha256: validSha,
            ),
          },
        ),
        onProgress: (_, [__]) {},
      );

      final openCall = windowCalls.firstWhere((c) => c.method == 'openFile');
      expect((openCall.arguments as Map)['path'], endsWith('.dmg'));
    });

    test('normalizeVersionCode 能够正确过滤 split-per-abi 的 1000*ABI 偏移', () {
      expect(VersionCheckService.normalizeVersionCode(5), 5);
      expect(VersionCheckService.normalizeVersionCode(1005), 5);
      expect(VersionCheckService.normalizeVersionCode(2005), 5);
      expect(VersionCheckService.normalizeVersionCode(3005), 5);
      expect(VersionCheckService.normalizeVersionCode(2006), 6);
    });

    test('compareVersionStrings 与 isNewerVersion 能够正确识别高版本与防误判', () {
      expect(VersionCheckService.compareVersionStrings('1.1.4', '1.1.3'), 1);
      expect(VersionCheckService.compareVersionStrings('1.1.3', '1.1.4'), -1);
      expect(VersionCheckService.compareVersionStrings('1.1.3', '1.1.3'), 0);
      expect(VersionCheckService.compareVersionStrings('v1.2.0', '1.1.3'), 1);

      service.currentVersionName = '1.1.3';
      service.currentVersionCode = 2005;

      const remoteNew = AppVersionInfo(
        versionCode: 6,
        versionName: '1.1.4',
        releaseNotes: '新版本',
        publishDate: '2026-10-09',
      );
      expect(service.isNewerVersion(remoteNew), isTrue);

      const remoteSame = AppVersionInfo(
        versionCode: 5,
        versionName: '1.1.3',
        releaseNotes: '同版本',
        publishDate: '2026-10-09',
      );
      expect(service.isNewerVersion(remoteSame), isFalse);

      const remoteOld = AppVersionInfo(
        versionCode: 4,
        versionName: '1.1.2',
        releaseNotes: '旧版本',
        publishDate: '2026-10-09',
      );
      expect(service.isNewerVersion(remoteOld), isFalse);
    });
  });
}
