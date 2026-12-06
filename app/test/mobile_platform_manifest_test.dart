import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/mobile/widgets/mobile_profile_sheets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('移动端平台合规与发布配置测试 (Mobile Platform Manifest & Configuration)', () {
    test('Android AndroidManifest.xml 声明 MediaBrowserService 并采用最小化受控明文白名单策略', () {
      final manifestFile = File('android/app/src/main/AndroidManifest.xml');
      expect(manifestFile.existsSync(), isTrue, reason: 'AndroidManifest.xml 必须存在');

      final content = manifestFile.readAsStringSync();

      // 网络与后台唤醒
      expect(content.contains('android.permission.INTERNET'), isTrue);
      expect(content.contains('android.permission.ACCESS_NETWORK_STATE'), isTrue);
      expect(content.contains('android.permission.WAKE_LOCK'), isTrue);

      // 后台音频与 MediaBrowserService 媒体浏览服务声明
      expect(content.contains('android.permission.FOREGROUND_SERVICE'), isTrue);
      expect(content.contains('android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK'), isTrue);
      expect(content.contains('android:foregroundServiceType="mediaPlayback"'), isTrue);
      expect(content.contains('android.intent.action.MEDIA_BUTTON'), isTrue);
      expect(
        content.contains('android.media.browse.MediaBrowserService'),
        isTrue,
        reason: 'MellowPlaybackService 必须声明 MediaBrowserService intent-filter 以支持全品牌原子岛/流体云识别',
      );

      // 局域网近场同步与组播发现
      expect(content.contains('android.permission.ACCESS_WIFI_STATE'), isTrue);
      expect(content.contains('android.permission.CHANGE_WIFI_MULTICAST_STATE'), isTrue);

      // 通知与音频设置
      expect(content.contains('android.permission.POST_NOTIFICATIONS'), isTrue);
      expect(content.contains('android.permission.MODIFY_AUDIO_SETTINGS'), isTrue);

      // 安全策略收紧：禁用全局明文开关，改为受控的 network_security_config 最小白名单
      expect(content.contains('android:usesCleartextTraffic="true"'), isFalse);
      expect(
        content.contains('android:networkSecurityConfig="@xml/network_security_config"'),
        isTrue,
      );

      final netSecFile = File('android/app/src/main/res/xml/network_security_config.xml');
      expect(netSecFile.existsSync(), isTrue, reason: 'network_security_config.xml 必须存在');
      final netSecContent = netSecFile.readAsStringSync();
      expect(netSecContent.contains('<base-config cleartextTrafficPermitted="false">'), isTrue);
      expect(netSecContent.contains('<domain-config cleartextTrafficPermitted="true">'), isTrue);
      expect(netSecContent.contains('localhost'), isTrue);
      expect(netSecContent.contains('127.0.0.1'), isTrue);
      expect(netSecContent.contains('kuwo.cn'), isTrue);
      expect(netSecContent.contains('music.163.com'), isTrue);
      expect(
        netSecContent.contains('<domain includeSubdomains="true">migu.cn</domain>'),
        isTrue,
        reason: 'network_security_config.xml 需允许 migu.cn 音频 CDN 回退',
      );
      expect(
        netSecContent.contains('nxinxz.com'),
        isFalse,
        reason: 'network_security_config.xml 不得残留已废弃 nxinxz.com 域名',
      );
    });

    test('原生音频与媒体服务源码契约：Terminal 状态同步、24-in-32 零扩展右对齐识别与会话锁定', () {
      final serviceFile = File('android/app/src/main/kotlin/com/mellow/music/app/MellowPlaybackService.kt');
      expect(serviceFile.existsSync(), isTrue);
      final serviceContent = serviceFile.readAsStringSync();
      expect(serviceContent.contains('private fun handleTrackPlaybackCompleted()'), isTrue);
      expect(serviceContent.contains('private fun handleTerminalPlaybackFailure('), isTrue);
      expect(serviceContent.contains('wantToPlay = false'), isTrue);
      expect(serviceContent.contains('syncMediaSessionAndNotification()'), isTrue);

      final androidPcmFile = File('android/app/src/main/kotlin/com/mellow/music/app/MellowAndroidPcmEngine.kt');
      expect(androidPcmFile.existsSync(), isTrue);
      final androidPcmContent = androidPcmFile.readAsStringSync();
      expect(androidPcmContent.contains('resolve24BitContainerMode'), isTrue);
      expect(androidPcmContent.contains('topByteZeroCount'), isTrue);
      expect(androidPcmContent.contains('(v ushr 24) == 0'), isTrue);
      expect(androidPcmContent.contains('(ib.get(i) shl 8) shr 8'), isTrue);
      expect(androidPcmContent.contains('exclusiveRightAligned'), isTrue);
      expect(androidPcmContent.contains('exclusiveLeftAligned'), isTrue);
      expect(
        androidPcmContent.contains('if (!exclusiveRightAligned && !exclusiveLeftAligned)'),
        isTrue,
      );

      final winCppFile = File('windows/runner/mellow_win_audio_engine.cpp');
      expect(winCppFile.existsSync(), isTrue);
      final winCppContent = winCppFile.readAsStringSync();
      expect(winCppContent.contains('resolved_24bit_mode'), isTrue);
      expect(winCppContent.contains('top_byte_zero_count'), isTrue);
      expect(winCppContent.contains('exclusive_right_aligned'), isTrue);
      expect(winCppContent.contains('exclusive_left_aligned'), isTrue);
      expect(winCppContent.contains('0xFF000000U'), isTrue);
      expect(winCppContent.contains('0x00800000U'), isTrue);
    });

    test('Android build.gradle.kts 配置包含正确的 namespace 与 application ID', () {
      final gradleFile = File('android/app/build.gradle.kts');
      expect(gradleFile.existsSync(), isTrue);

      final content = gradleFile.readAsStringSync();
      expect(content.contains('namespace = "com.mellow.music.app"'), isTrue);
      expect(content.contains('applicationId = "com.mellow.music.app"'), isTrue);
    });

    test('iOS Runner/Info.plist 包含后台音频模式、局域网权限声明与 ATS 明文支持', () {
      final plistFile = File('ios/Runner/Info.plist');
      expect(plistFile.existsSync(), isTrue, reason: 'iOS Info.plist 必须存在');

      final content = plistFile.readAsStringSync();

      // 显示名称（支持中文名称“润音”或“Mellow Music”）
      expect(content.contains('<string>润音</string>') || content.contains('<string>Mellow Music</string>'), isTrue);

      // 后台音频播放模式
      expect(content.contains('<key>UIBackgroundModes</key>'), isTrue);
      expect(content.contains('<string>audio</string>'), isTrue);

      // 局域网权限声明
      expect(content.contains('<key>NSLocalNetworkUsageDescription</key>'), isTrue);
      expect(content.contains('_mellowsync._tcp'), isTrue);

      // ATS 网络安全配置
      expect(content.contains('<key>NSAppTransportSecurity</key>'), isTrue);
      expect(content.contains('<key>NSAllowsArbitraryLoads</key>'), isTrue);
    });

    testWidgets('MobileSystemIslandStatusCard 未授通知权限时展示告警态文案且支持授权刷新与全品牌指南',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      const channel = MethodChannel('com.kline.mellow_music/android_audio');
      bool permissionGranted = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'hasNotificationPermission') return permissionGranted;
        if (call.method == 'requestNotificationPermission') {
          permissionGranted = true;
          return true;
        }
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await tester.pumpWidget(
          ChangeNotifierProvider(
            create: (_) => ThemeProvider(),
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: MobileSystemIslandStatusCard(),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('未授予系统通知权限，原子岛/流体云/超级岛无法显示，请点击授权'),
          findsOneWidget,
        );
        expect(
          find.text('缺少通知权限将无法推送系统媒体通知，请点击下方「申请权限」或「前往设置」开启'),
          findsOneWidget,
        );
        expect(find.textContaining('已就绪'), findsNothing);
        expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);

        await tester.tap(find.byKey(const Key('system_island_request_perm_btn')));
        await tester.pumpAndSettle();

        expect(find.text('系统通知与超级岛权限：已授权'), findsOneWidget);

        await tester.tap(find.text('查看上岛指南'));
        await tester.pumpAndSettle();

        expect(find.textContaining('OriginOS 原子岛'), findsOneWidget);
        expect(find.textContaining('ColorOS 流体云'), findsOneWidget);
        expect(find.textContaining('MagicOS 灵动胶囊'), findsOneWidget);
        expect(find.textContaining('HyperOS 超级岛'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
