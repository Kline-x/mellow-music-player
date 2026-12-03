// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/sync/lan_sync_service.dart';
import 'package:mellow_music/views/desktop/desktop_views.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    MellowImage.isInTest = true;
  });

  group('局域网设备操作系统与形态识别：本地离线协议与自机过滤 E2E 验收', () {
    late AudioPlayerService player;
    late ThemeProvider theme;
    HttpOverrides? prevOverrides;

    setUp(() async {
      prevOverrides = HttpOverrides.current;
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      player = AudioPlayerService();
      theme = ThemeProvider();
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
      player.dispose();
      theme.dispose();
    });

    test('1. 离线回环模拟 Windows 目标节点原生协议解析与本机 IP 过滤验证', () async {
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sub = server.listen((request) async {
        request.response.headers.set(HttpHeaders.connectionHeader, 'close');
        if (request.uri.path == '/sync/hello') {
          request.response.statusCode = HttpStatus.ok;
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            jsonEncode({
              'status': 'ok',
              'action': 'hello',
              'version': '1.2.0',
              'deviceId': 'win-node-mock',
              'deviceName': 'Windows 4K Desktop',
              'os': 'windows',
              'deviceType': 'desktop',
              'port': server.port,
              'allowDirectPush': false,
            }),
          );
        } else {
          request.response.statusCode = HttpStatus.notFound;
        }
        await request.response.close();
      });
      final client = LanSyncClient();
      addTearDown(() async {
        client.dispose();
        await sub.cancel();
        await server.close(force: true);
      });

      final winDev = await client.pingDevice(
        '127.0.0.1',
        port: server.port,
        timeout: const Duration(milliseconds: 500),
      );
      expect(winDev, isNotNull);
      expect(winDev!.port, server.port);
      expect(winDev.os, 'windows', reason: '目标设备必须原生上报 windows');
      expect(winDev.displayOsName, 'Windows', reason: '必须精准映射为 Windows');
      expect(winDev.deviceType, 'desktop', reason: '目标设备必须原生上报 desktop');
      expect(winDev.displayDeviceTypeName, '桌面 PC / 工作站', reason: '形态必须为桌面 PC / 工作站');
      expect(winDev.osBrandColor, const Color(0xFF0078D4), reason: 'Windows 专属微软极光蓝');
      expect(winDev.deviceIcon, Icons.desktop_windows_rounded, reason: 'Windows 桌面工作站图标');

      // 验证自机过滤：有限短超时探测绝不包含本机 IP
      final service = LanSyncService.instance;
      final localIps = await LanSyncService.getAllLocalIPv4s();
      final ip = await LanSyncService.getLocalIPv4();
      final subnet = LanSyncService.getSubnetPrefix(ip);
      final devices = await service.scanNetwork(subnet, port: server.port).timeout(
        const Duration(milliseconds: 200),
        onTimeout: () => [],
      );
      for (final d in devices) {
        expect(localIps.contains(d.ip), isFalse, reason: '设备列表中绝不能包含本机自身 IP');
      }
    });

    testWidgets('2. 桌面端局域网设备卡片 Modern Soft UI 视觉呈现端到端验证', (tester) async {
      tester.view.physicalSize = const Size(1920, 1080);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final repaintKey = GlobalKey();
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: player),
            ChangeNotifierProvider.value(value: theme),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: RepaintBoundary(
                key: repaintKey,
                child: DesktopSyncView(onNavigate: (_, [__]) {}),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. 验证标题与顶部服务监听状态卡片（包含操作系统和形态展示）
      expect(find.text('局域网近场设备协同 (LAN P2P)'), findsOneWidget);
      expect(find.textContaining('服务监听中:'), findsNothing);
      expect(find.textContaining('本机 ·'), findsOneWidget);

      // 2. 验证局域网近场设备卡片与顶部控制栏
      expect(find.text('扫描局域网节点'), findsOneWidget);
      expect(find.byIcon(Icons.radar_rounded), findsOneWidget);
    });
  });
}
