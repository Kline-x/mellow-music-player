import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('移动端平台合规与发布配置测试 (Mobile Platform Manifest & Configuration)', () {
    test('Android AndroidManifest.xml 与 network_security_config.xml 采用最小化受控明文白名单策略', () {
      final manifestFile = File('android/app/src/main/AndroidManifest.xml');
      expect(manifestFile.existsSync(), isTrue, reason: 'AndroidManifest.xml 必须存在');

      final content = manifestFile.readAsStringSync();

      // 网络与后台唤醒
      expect(content.contains('android.permission.INTERNET'), isTrue);
      expect(content.contains('android.permission.ACCESS_NETWORK_STATE'), isTrue);
      expect(content.contains('android.permission.WAKE_LOCK'), isTrue);

      // 后台音频与服务
      expect(content.contains('android.permission.FOREGROUND_SERVICE'), isTrue);
      expect(content.contains('android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK'), isTrue);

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
  });
}
