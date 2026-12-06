import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mellow_music/core/services/version_check_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/common/update_dialog.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef _MockResponder = Future<ResponseBody> Function(RequestOptions options);

class _RoutingDioAdapter implements HttpClientAdapter {
  final _MockResponder responder;
  final List<String> requestedUrls = [];

  _RoutingDioAdapter(this.responder);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requestedUrls.add(options.uri.toString());
    return responder(options);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('全端 OTA 在线更新 7 重断链修复专项闭环测试', () {
    late VersionCheckService service;
    late List<MethodCall> installerCalls;
    late List<MethodCall> windowCalls;
    late bool launchInstallerResult;
    late bool shouldRequireAndroidPermOnce;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      service = VersionCheckService();
      service.activeDownload.value?.cancelToken.cancel('test reset');
      service.activeDownload.value = null;
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 64;
      service.downloadDirectoryOverride = null;
      service.exitProcessHookForTest = null;
      service.pendingInstallerExit.value = false;
      service.currentVersionName = '1.1.4';
      service.currentVersionCode = 6;

      installerCalls = [];
      windowCalls = [];
      launchInstallerResult = true;
      shouldRequireAndroidPermOnce = false;

      const installerChannel =
          MethodChannel('com.kline.mellow_music/app_installer');
      const windowChannel = MethodChannel('com.kline.mellow_music/window');
      service.setMockInstallerChannel(installerChannel);
      service.setMockWindowChannel(windowChannel);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(installerChannel, (call) async {
        installerCalls.add(call);
        switch (call.method) {
          case 'getAppVersion':
            return {'versionName': '1.1.4', 'versionCode': 6};
          case 'launchInstaller':
            return launchInstallerResult;
          case 'installApk':
            if (shouldRequireAndroidPermOnce) {
              shouldRequireAndroidPermOnce = false;
              throw PlatformException(
                code: 'INSTALL_PERMISSION_REQUIRED',
                message: '请开启允许安装未知应用权限后重试',
              );
            }
            return true;
          default:
            return null;
        }
      });

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(windowChannel, (call) async {
        windowCalls.add(call);
        if (call.method == 'openFile' || call.method == 'openUrl') {
          return true;
        }
        return null;
      });
    });

    tearDown(() {
      service.activeDownload.value?.cancelToken.cancel('test teardown');
      service.activeDownload.value = null;
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 1024 * 1024;
      service.downloadDirectoryOverride = null;
      service.exitProcessHookForTest = null;
      service.pendingInstallerExit.value = false;
      service.customDio = Dio();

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

    test('1. manifestEndpoints 首选 releases/latest 清单，gitHubProxyMirrors 仅含最新 6 个稳定加速镜像',
        () {
      expect(
        VersionCheckService.gitHubProxyMirrors,
        const [
          'https://edgeone.gh-proxy.org/',
          'https://cdn.gh-proxy.org/',
          'https://gh-proxy.org/',
          'https://cors.isteed.cc/',
          'https://gh.chjina.com/',
          'https://gh-proxy.com/',
        ],
      );

      final endpoints = VersionCheckService.manifestEndpoints;
      expect(
        endpoints.first,
        'https://github.com/Kline-x/mellow-music-player/releases/latest/download/version_manifest.json',
      );
      expect(endpoints[1], startsWith('https://edgeone.gh-proxy.org/'));
      expect(endpoints[2], startsWith('https://cdn.gh-proxy.org/'));
      expect(endpoints[3], startsWith('https://gh-proxy.org/'));
      expect(endpoints.any((e) => e.contains('hk.gh-proxy.org')), isFalse);
      expect(endpoints.any((e) => e.contains('ghproxy.net')), isFalse);
      expect(endpoints.any((e) => e.contains('ghfast.top')), isFalse);

      // 能正确剥离旧镜像前缀并生成直连优先列表（含已淘汰的 hk.gh-proxy.org）
      const legacyUrl =
          'https://hk.gh-proxy.org/https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Windows-x64-Setup.exe';
      final urls = VersionCheckService.buildAcceleratedDownloadUrls(legacyUrl);
      expect(
        urls.first,
        'https://github.com/Kline-x/mellow-music-player/releases/download/v1.1.5/Mellow-Music-Windows-x64-Setup.exe',
      );
      expect(urls.length, 1 + VersionCheckService.gitHubProxyMirrors.length);
      expect(urls.any((u) => u.contains('hk.gh-proxy.org')), isFalse);
    });

    test('2. checkLatestVersion 自动跳过空 sha256 占位草稿端点并在全草稿时不裸报错', () async {
      service.isWindowsOverride = true;
      const validSha =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

      // 场景 A: 首个节点返回 404，次节点返回空 sha256 草稿，第三节点返回带有效 sha256 正式版
      final adapterA = _RoutingDioAdapter((options) async {
        final url = options.uri.toString();
        if (url.contains('releases/latest') && !url.contains('gh-proxy')) {
          return ResponseBody.fromString('Not Found', 404);
        }
        if (url.contains('gh-proxy.com/https://github.com/')) {
          return ResponseBody.fromString(
            jsonEncode({
              'versionCode': 8,
              'versionName': '1.2.0',
              'publishDate': '2026-12-04',
              'releaseNotes': 'draft manifest',
              'platforms': {
                'windows': {
                  'downloadUrl': 'https://github.com/Kline-x/test/setup.exe',
                  'sha256': '',
                },
              },
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        }
        return ResponseBody.fromString(
          jsonEncode({
            'versionCode': 8,
            'versionName': '1.2.0',
            'publishDate': '2026-12-04',
            'releaseNotes': 'signed release manifest',
            'platforms': {
              'windows': {
                'downloadUrl': 'https://github.com/Kline-x/test/setup.exe',
                'sha256': validSha,
              },
            },
          }),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });
      service.customDio = Dio()..httpClientAdapter = adapterA;

      final resolved = await service.checkLatestVersion();
      expect(resolved, isNotNull);
      expect(resolved!.versionName, '1.2.0');
      expect(resolved.platforms['windows']?.sha256, validSha);

      // 场景 B: 所有节点均为未发版空 sha256 草稿 -> 优雅返回 null，不抛异常
      final adapterB = _RoutingDioAdapter((_) async {
        return ResponseBody.fromString(
          jsonEncode({
            'versionCode': 8,
            'versionName': '1.2.0',
            'publishDate': '2026-12-04',
            'releaseNotes': 'draft only',
            'platforms': {
              'windows': {
                'downloadUrl': 'https://github.com/Kline-x/test/setup.exe',
                'sha256': '',
              },
            },
          }),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });
      service.customDio = Dio()..httpClientAdapter = adapterB;

      final draftResult = await service.checkLatestVersion();
      expect(draftResult, isNull);
    });

    test('3. 命中本地同名且通过 SHA256 校验缓存时 0 流量秒装；Windows 仅 launchInstaller==true 退出主进程',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('win_ota_cache_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isWindowsOverride = true;
      service.downloadDirectoryOverride = tempDir;

      final payload = Uint8List.fromList(utf8.encode('MZ_MOCK_INSTALLER_' * 32));
      final validSha = sha256.convert(payload).toString();
      final cachedFile = File('${tempDir.path}/mellow_music_setup_v1.2.0.exe');
      await cachedFile.writeAsBytes(payload);

      var httpCallCount = 0;
      service.customDio = Dio()
        ..httpClientAdapter = _RoutingDioAdapter((_) async {
          httpCallCount++;
          return ResponseBody.fromBytes(payload, 200);
        });

      bool exitHookCalled = false;
      service.exitProcessHookForTest = () async {
        exitHookCalled = true;
      };

      final versionInfo = AppVersionInfo(
        versionCode: 8,
        versionName: '1.2.0',
        publishDate: '2026-12-04',
        releaseNotes: 'win ota test',
        platforms: {
          'windows': PlatformUpdateInfo(
            downloadUrl: 'https://github.com/Kline-x/test/setup.exe',
            sha256: validSha,
          ),
        },
      );

      // 3a: 用户取消 UAC (launchInstaller 返回 false) -> 绝不退出主进程，且 0 流量命中缓存
      launchInstallerResult = false;
      await expectLater(
        service.executePlatformUpdate(versionInfo, onProgress: (_, [__]) {}),
        throwsA(isA<PlatformException>().having(
          (e) => e.code,
          'code',
          'INSTALL_CANCELLED',
        )),
      );
      expect(httpCallCount, 0);
      expect(exitHookCalled, isFalse);
      expect(service.pendingInstallerExit.value, isFalse);

      // 3b: 用户确认 UAC (launchInstaller 返回 true) -> 仍 0 流量命中本地缓存并退出主进程
      launchInstallerResult = true;
      final progressLog = <(double, String?)>[];
      await service.executePlatformUpdate(
        versionInfo,
        onProgress: (p, [s]) => progressLog.add((p, s)),
      );
      expect(httpCallCount, 0);
      expect(exitHookCalled, isTrue);
      expect(service.pendingInstallerExit.value, isTrue);
      expect(progressLog.last.$1, 1.0);
      expect(installerCalls.where((c) => c.method == 'launchInstaller').length, 2);
    });

    test('4. openReleaseInBrowser 仅放行 http/https 链接并通过 window_channel openUrl 打开',
        () async {
      final ok = await service.openReleaseInBrowser(
        url: 'https://github.com/Kline-x/mellow-music-player/releases/latest',
      );
      expect(ok, isTrue);
      expect(windowCalls.any((c) => c.method == 'openUrl'), isTrue);

      windowCalls.clear();
      final blockedFile = await service.openReleaseInBrowser(
        url: 'file:///C:/Windows/System32/cmd.exe',
      );
      expect(blockedFile, isFalse);
      expect(windowCalls, isEmpty);
    });

    Future<void> pumpUntilFound(
      WidgetTester tester,
      Finder finder, {
      Duration timeout = const Duration(seconds: 5),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (finder.evaluate().isNotEmpty) {
          return;
        }
      }
      final allTexts = find
          .byType(Text)
          .evaluate()
          .map((e) => (e.widget as Text).data)
          .whereType<String>()
          .toList();
      fail('等待组件出现超时: $finder; 当前文本: $allTexts');
    }

    testWidgets(
        '5. UpdateDialog：Android 授权返回自动续装、真实错误摘要、常驻浏览器下载',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('dialog_android_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isAndroidOverride = true;
      service.downloadDirectoryOverride = tempDir;
      shouldRequireAndroidPermOnce = true;

      final payload = Uint8List.fromList(utf8.encode('APK_MOCK_BYTES_' * 32));
      final validSha = sha256.convert(payload).toString();
      var downloadCount = 0;
      service.customDio = Dio()
        ..httpClientAdapter = _RoutingDioAdapter((options) async {
          if (options.headers['Range'] == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload,
              206,
              headers: {
                'content-range': ['bytes 0-${payload.length - 1}/${payload.length}'],
                Headers.contentLengthHeader: [payload.length.toString()],
              },
            );
          }
          downloadCount++;
          return ResponseBody.fromBytes(
            payload,
            200,
            headers: {
              Headers.contentLengthHeader: [payload.length.toString()],
            },
          );
        });

      final info = AppVersionInfo(
        versionCode: 8,
        versionName: '1.2.0',
        publishDate: '2026-12-04',
        releaseNotes: '修复已知问题',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl: 'https://github.com/Kline-x/test/app.apk',
            sha256: validSha,
          ),
        },
      );

      final theme = ThemeProvider();
      addTearDown(theme.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: theme,
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => UpdateDialog.show(context, info),
                  child: const Text('打开更新'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开更新'));
      await tester.pumpAndSettle();

      // 常驻浏览器下载按钮可见（点击后会经过测速优选再调用 openUrl）
      expect(find.text('浏览器下载'), findsOneWidget);
      await tester.tap(find.text('浏览器下载'));
      final openUrlDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (DateTime.now().isBefore(openUrlDeadline) &&
          !windowCalls.any((c) => c.method == 'openUrl')) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(windowCalls.any((c) => c.method == 'openUrl'), isTrue);

      // 点击立即更新 -> 下载一次 -> 触发 INSTALL_PERMISSION_REQUIRED
      await tester.tap(find.text('立即更新'));
      await pumpUntilFound(tester, find.textContaining('允许安装未知应用'));

      expect(downloadCount, 1);
      expect(find.textContaining('允许安装未知应用'), findsWidgets);

      // 模拟用户从系统授权页切回前台 -> 自动触发 0 流量续装并成功调 installApk
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpUntilFound(tester, find.text('安装器已启动，请按指引完成升级'));

      expect(downloadCount, 1); // 0 流量命中本地缓存，未二次下载
      expect(installerCalls.where((c) => c.method == 'installApk').length, 2);
      expect(find.text('安装器已启动，请按指引完成升级'), findsOneWidget);
    });

    testWidgets(
        '6. UpdateDialog：macOS 打开 dmg 后展示拖拽提示与一键退出旧版按钮，且缺 SHA256 展示真实错误摘要',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('dialog_macos_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isMacOsOverride = true;
      service.downloadDirectoryOverride = tempDir;

      var exitCalled = false;
      service.exitProcessHookForTest = () async {
        exitCalled = true;
      };

      final payload = Uint8List.fromList(utf8.encode('DMG_MOCK_BYTES_' * 32));
      final validSha = sha256.convert(payload).toString();
      service.customDio = Dio()
        ..httpClientAdapter = _RoutingDioAdapter((options) async {
          if (options.headers['Range'] == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload,
              206,
              headers: {
                'content-range': ['bytes 0-${payload.length - 1}/${payload.length}'],
                Headers.contentLengthHeader: [payload.length.toString()],
              },
            );
          }
          return ResponseBody.fromBytes(
            payload,
            200,
            headers: {
              Headers.contentLengthHeader: [payload.length.toString()],
            },
          );
        });

      final info = AppVersionInfo(
        versionCode: 9,
        versionName: '1.2.1',
        publishDate: '2026-12-04',
        releaseNotes: 'macOS DMG 闭环测试',
        platforms: {
          'macos': PlatformUpdateInfo(
            downloadUrl: 'https://github.com/Kline-x/test/app.dmg',
            sha256: validSha,
          ),
        },
      );

      final theme = ThemeProvider();
      addTearDown(theme.dispose);

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: theme,
          child: MaterialApp(
            home: Scaffold(
              body: UpdateDialog(info: info),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('立即更新'));
      await pumpUntilFound(tester, find.text('退出当前旧版'));

      expect(windowCalls.any((c) => c.method == 'openFile'), isTrue);
      expect(find.textContaining('Applications'), findsOneWidget);
      expect(find.text('退出当前旧版'), findsOneWidget);

      await tester.tap(find.text('退出当前旧版'));
      await tester.pump();
      expect(exitCalled, isTrue);

      // 验证缺少 SHA256 时直接展示真实错误摘要，且浏览器下载依然常驻可用
      const badInfo = AppVersionInfo(
        versionCode: 10,
        versionName: '1.2.2',
        publishDate: '2026-12-04',
        releaseNotes: '错误摘要验证',
        platforms: {
          'macos': PlatformUpdateInfo(
            downloadUrl: 'https://github.com/Kline-x/test/app.dmg',
          ),
        },
      );
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: theme,
          child: const MaterialApp(
            home: Scaffold(
              body: UpdateDialog(
                key: ValueKey('bad_info_dialog'),
                info: badInfo,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('立即更新'));
      await pumpUntilFound(tester, find.textContaining('SHA256'));
      expect(find.textContaining('SHA256'), findsWidgets);
      expect(find.text('浏览器下载'), findsOneWidget);
    });

    test('7. 仓库配置与工程门禁文件校验 (version_manifest.json / release.yml / installer.iss)',
        () {
      final pubspecText = File('pubspec.yaml').readAsStringSync();
      final pubMatch = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)',
              multiLine: true)
          .firstMatch(pubspecText);
      expect(pubMatch, isNotNull);

      final manifestFile = File('../version_manifest.json');
      expect(manifestFile.existsSync(), isTrue);
      final manifest =
          jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
      expect(manifest['versionName'], pubMatch!.group(1));
      expect(manifest['versionCode'], int.parse(pubMatch.group(2)!));

      final platforms = manifest['platforms'] as Map<String, dynamic>;
      for (final pKey in ['windows', 'macos', 'android', 'linux', 'ios']) {
        expect(platforms.containsKey(pKey), isTrue, reason: '缺少平台 $pKey');
        final entry = platforms[pKey] as Map<String, dynamic>;
        expect(
          entry['backupUrl']?.toString(),
          startsWith('https://edgeone.gh-proxy.org/'),
        );
      }

      final releaseYml =
          File('../.github/workflows/release.yml').readAsStringSync();
      expect(releaseYml, contains("'ios': ('Mellow-Music-iOS.ipa'"));
      expect(releaseYml, contains("manifest['publishDate']"));
      expect(releaseYml, contains("mirror_prefix = 'https://edgeone.gh-proxy.org/'"));

      final issText = File('windows/installer.iss').readAsStringSync();
      expect(issText, contains('PrivilegesRequiredOverridesAllowed=dialog'));
      expect(issText, contains('CloseApplications=force'));
      expect(issText, contains('RestartApplications=no'));
    });
  });
}
