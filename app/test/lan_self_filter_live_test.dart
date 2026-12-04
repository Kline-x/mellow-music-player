import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/sync/lan_sync_service.dart';

void main() {
  test('局域网协同扫描真实网卡与 IP 集合剔除验证', () async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    final ip = await LanSyncService.getLocalIPv4();
    final allLocalIps = await LanSyncService.getAllLocalIPv4s();
    expect(allLocalIps.contains('127.0.0.1'), isTrue);
    expect(allLocalIps.contains('localhost'), isTrue);
    expect(allLocalIps.contains(ip), isTrue);

    final service = LanSyncService.instance;
    final uuidV4Pattern = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
    );
    expect(service.server.deviceId, isNotEmpty);
    expect(
      uuidV4Pattern.hasMatch(service.server.deviceId) ||
          service.server.deviceId.startsWith('mellow-'),
      isTrue,
    );
    // 验证 StorageService 持久化提供的设备 ID 非空且多次读取稳定一致
    final persistedId = StorageService.instance.getDeviceId();
    expect(persistedId, matches(uuidV4Pattern));
    expect(StorageService.instance.getDeviceId(), equals(persistedId));

    // 模拟构造发现设备列表（含本机多个 IP 与远端机器）
    final mockDevices = [
      LanDevice(
        id: service.server.deviceId,
        name: '本机自身节点',
        ip: ip,
        port: 23332,
        lastSeen: DateTime.now(),
      ),
      LanDevice(
        id: 'self-loopback',
        name: '本机回环',
        ip: '127.0.0.1',
        port: 23332,
        lastSeen: DateTime.now(),
      ),
      LanDevice(
        id: 'win-11-remote',
        name: 'Windows 远端设备',
        ip: '192.168.1.8',
        port: 23332,
        lastSeen: DateTime.now(),
      ),
    ];

    // 执行过滤逻辑
    final filtered = mockDevices.where((dev) {
      final isLocalIpAndPort = allLocalIps.contains(dev.ip) && dev.port == service.serverPort;
      final isSelfDeviceId = dev.id == service.server.deviceId;
      return !isLocalIpAndPort && !isSelfDeviceId;
    }).toList();

    expect(filtered.length, 1);
    expect(filtered.first.id, 'win-11-remote');
    expect(filtered.first.ip, '192.168.1.8');
    expect(filtered.any((d) => d.ip == ip), isFalse);
    expect(filtered.any((d) => d.ip == '127.0.0.1'), isFalse);
  });
}
