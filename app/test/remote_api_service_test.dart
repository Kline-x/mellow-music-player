import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/services/remote_api_server_adapter.dart';
import 'package:mellow_music/core/services/remote_api_service.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/window/desktop_floating_lyric_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/common/remote_api_settings_card.dart';

/// 发送真实 HTTP 请求到绑定的本地测试端口并解析 JSON 响应
Future<({int statusCode, Map<String, dynamic> json, Map<String, String> headers})>
    _sendHttpRequest({
  required String method,
  required int port,
  required String path,
  Map<String, String>? headers,
  Object? body,
}) async {
  final client = HttpClient();
  try {
    final uri = Uri.parse('http://127.0.0.1:$port$path');
    final req = await client.openUrl(method, uri);
    headers?.forEach((k, v) => req.headers.set(k, v));
    if (body != null) {
      req.headers.set('content-type', 'application/json; charset=utf-8');
      req.add(utf8.encode(body is String ? body : jsonEncode(body)));
    }
    final resp = await req.close();
    final respBytes = await resp.fold<List<int>>(
      <int>[],
      (prev, chunk) => prev..addAll(chunk),
    );
    final respHeaders = <String, String>{};
    resp.headers.forEach((name, values) {
      respHeaders[name.toLowerCase()] = values.join(', ');
    });
    final decoded = respBytes.isEmpty
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(
            jsonDecode(utf8.decode(respBytes)) as Map,
          );
    return (
      statusCode: resp.statusCode,
      json: decoded,
      headers: respHeaders,
    );
  } finally {
    client.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late InMemoryAudioPlayerBackend backend;
  late AudioPlayerService player;
  late RemoteApiService service;

  late Directory tempDir;
  late String tempLocalFlacPath;
  late List<Track> testTracks;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('remote_api_test_');
    tempLocalFlacPath = '${tempDir.path}/gaoshan.flac';
    File(tempLocalFlacPath).writeAsBytesSync(const [0x66, 0x4C, 0x61, 0x43]);

    testTracks = [
      Track(
        id: 'wy_1001',
        title: '稻香',
        artist: '周杰伦',
        album: '魔杰座',
        coverUrl: 'https://example.com/1001.jpg',
        duration: const Duration(minutes: 3, seconds: 43),
        source: 'netease-online',
        lyrics: const [
          LyricLine(time: Duration(seconds: 0), text: '对这个世界如果你有太多的抱怨'),
          LyricLine(time: Duration(seconds: 5), text: '跌倒了就不敢继续往前走'),
          LyricLine(time: Duration(seconds: 10), text: '为什么人要这么的脆弱堕落'),
        ],
      ),
      Track(
        id: 'local_2002',
        title: '高山流水',
        artist: '古琴大师',
        album: '本地无损',
        coverUrl: '',
        duration: const Duration(minutes: 4, seconds: 10),
        source: 'local',
        localPath: tempLocalFlacPath,
        lyrics: const [
          LyricLine(time: Duration(seconds: 0), text: '巍巍乎志在高山'),
          LyricLine(time: Duration(seconds: 6), text: '洋洋乎志在流水'),
        ],
      ),
      const Track(
        id: 'kw_3003',
        title: '海阔天空',
        artist: 'Beyond',
        album: '乐与怒',
        coverUrl: '',
        duration: Duration(minutes: 5, seconds: 24),
        source: 'kuwo-sq',
      ),
    ];

    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    OnlineMusicService.enableKuwoSearch = false;

    // 拦截悬浮歌词原生通道，避免测试输出噪音
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(DesktopFloatingLyricService.channelName),
      (call) async => true,
    );
    DesktopFloatingLyricService.instance.setMockMethodChannel(
      const MethodChannel(DesktopFloatingLyricService.channelName),
    );
    await DesktopFloatingLyricService.instance.init();
    EqualizerManager.instance.reset();
    EqualizerManager.instance.setEnabled(true);

    backend = InMemoryAudioPlayerBackend();
    player = AudioPlayerService(backend: backend);
    player.setVolume(0.8);
    player.playPlaylist(testTracks, startIndex: 0);

    service = RemoteApiService.forTesting(
      player: player,
      adapters: RemoteApiDataAdapters(
        searchTracks: (query, {page = 1, limit = 20}) async {
          if (query.contains('稻香') || query.contains('周杰伦')) {
            return [testTracks[0]];
          }
          if (query.contains('海阔天空')) {
            return [testTracks[2]];
          }
          return const [];
        },
        resolveAudioStream: (track,
            {forceRefresh = false, preferredQuality}) async {
          return ResolvedAudioStream(
            url: 'https://cdn.example.com/${track.id}.flac',
            actualSource: 'kuwo-sq',
            actualQuality: preferredQuality ?? AudioQuality.flac,
            isPreview: false,
            headers: const {'User-Agent': 'MellowTest'},
          );
        },
        fetchTrackLyric: (trackId,
            {title, artist, expectedDuration}) async {
          return testTracks[0].lyrics;
        },
      ),
    );
    await service.init(player: player, autoStartIfEnabled: false);
  });

  tearDown(() async {
    await service.stop();
    service.dispose();
    player.dispose();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(DesktopFloatingLyricService.channelName),
      null,
    );
  });

  group('1. 配置持久化与私网 IP 白名单校验', () {
    test('默认端口 23333 与配置读写持久化生效', () async {
      expect(service.port, RemoteApiService.defaultPort);
      expect(service.enabled, isFalse);
      expect(service.authEnabled, isFalse);
      expect(service.token, startsWith('mlw_'));

      await service.setPort(24444);
      await service.setAuthEnabled(true);
      await service.setToken('custom_secret_token_99');

      final reloaded = RemoteApiService.forTesting(player: player);
      await reloaded.init(player: player, autoStartIfEnabled: false);
      expect(reloaded.port, 24444);
      expect(reloaded.authEnabled, isTrue);
      expect(reloaded.token, 'custom_secret_token_99');
      reloaded.dispose();
    });

    test('私网 IP 白名单严格匹配所有 Loopback 与私网段并拦截公网地址', () async {
      // 允许的 IPv4 & IPv6
      const allowedIps = [
        '127.0.0.1',
        '127.0.1.5',
        '::1',
        '10.0.0.1',
        '10.255.255.254',
        '172.16.0.1',
        '172.31.255.254',
        '192.168.0.1',
        '192.168.50.128',
        '100.64.0.1',
        '100.127.255.254',
        'fc00::1',
        'fd12:3456:789a::1',
        'fe80::1',
        'fe80::1%en0',
        '::ffff:192.168.1.25',
        '::ffff:127.0.0.1',
      ];
      for (final ip in allowedIps) {
        expect(RemoteApiService.isAllowedLanAddress(ip), isTrue,
            reason: '预期允许私网/回环 IP: $ip');
      }

      // 拦截的公网或越界 IP
      const blockedIps = [
        '',
        '8.8.8.8',
        '1.1.1.1',
        '114.114.114.114',
        '172.15.255.255',
        '172.32.0.1',
        '192.169.1.1',
        '100.63.255.255',
        '100.128.0.1',
        '2001:4860:4860::8888',
        '2400:3200::1',
        '::ffff:8.8.8.8',
        'not-an-ip',
      ];
      for (final ip in blockedIps) {
        expect(RemoteApiService.isAllowedLanAddress(ip), isFalse,
            reason: '预期拦截非私网 IP: $ip');
      }

      // HTTP 请求级 403 拦截验证
      final forbiddenResp = await service.handleHttpRequest(
        const RemoteApiHttpRequest(
          method: 'GET',
          path: '/api/v1/health',
          remoteAddress: '8.8.8.8',
        ),
      );
      expect(forbiddenResp.statusCode, 403);
      final body = jsonDecode(utf8.decode(forbiddenResp.bodyBytes)) as Map;
      expect(body['ok'], isFalse);
      expect(body['error'], 'forbidden_ip');
      expect(service.recentLogs.first.statusCode, 403);
      expect(service.recentLogs.first.allowed, isFalse);
    });
  });

  group('2. 轨道 A（通用技能协议 v1.0）与 Token 鉴权真实 HTTP E2E', () {
    late int boundPort;

    setUp(() async {
      final started = await service.start(
        overridePort: 0,
        bindAddress: InternetAddress.loopbackIPv4.address,
      );
      expect(started, isTrue);
      boundPort = service.boundPort;
      expect(boundPort, greaterThan(0));
    });

    test('GET /api/v1/health 始终免密放行且包含协议字段，Token 开启时拦截未鉴权接口', () async {
      await service.setAuthEnabled(true);
      await service.setToken('mlw_secret_12345');

      // 1. 无 Token 访问 /api/v1/health 依然 200 放行
      final healthRes = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/health',
      );
      expect(healthRes.statusCode, 200);
      expect(healthRes.json['status'], 'ok');
      expect(healthRes.json['protocol'], 'generic-skill-v1');
      expect(healthRes.json['app_id'], 'mellow_music');
      expect(healthRes.json['app_name'], '润音音乐播放器');
      expect(
        List<String>.from(healthRes.json['app_aliases'] as List),
        equals(['润音', '音乐', '播放器']),
      );
      expect(healthRes.json['auth_required'], isTrue);
      expect(healthRes.json['tools_endpoint'], '/api/v1/tools');
      expect(healthRes.json['call_endpoint'], '/api/v1/tools/call');

      // 2. 无 Token 或错误 Token 访问 /api/v1/status & /api/v1/tools 返回 401
      final unauthStatus = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/status',
      );
      expect(unauthStatus.statusCode, 401);

      final wrongTokenTools = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/tools',
        headers: {'Authorization': 'Bearer wrong_token'},
      );
      expect(wrongTokenTools.statusCode, 401);

      // 3. Bearer / X-Api-Token / Query 三种有效鉴权方式均放行 200
      final byBearer = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/status',
        headers: {'Authorization': 'Bearer mlw_secret_12345'},
      );
      expect(byBearer.statusCode, 200);

      final byHeader = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/status',
        headers: {'X-Api-Token': 'mlw_secret_12345'},
      );
      expect(byHeader.statusCode, 200);

      final byQuery = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/status?token=mlw_secret_12345',
      );
      expect(byQuery.statusCode, 200);
    });

    test('GET /api/v1/tools 返回 4 个高内聚工具且动态注入歌单名和内置场景', () async {
      player.createCustomPlaylist('夜跑电音精选');

      final toolsRes = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/tools',
      );
      expect(toolsRes.statusCode, 200);
      expect(toolsRes.json['protocol'], 'generic-skill-v1');
      final tools = List<Map<String, dynamic>>.from(
        (toolsRes.json['tools'] as List).map((e) => Map<String, dynamic>.from(e as Map)),
      );
      expect(tools.length, 4);
      final toolNames = tools.map((t) => t['name']).toSet();
      expect(
        toolNames,
        equals({
          'music_play',
          'music_control',
          'music_query',
          'music_playlist_manage',
        }),
      );

      final musicPlay = tools.firstWhere((t) => t['name'] == 'music_play');
      final desc = musicPlay['description'] as String;
      expect(desc, contains('夜跑电音精选'));
      expect(desc, contains('深度专注'));
      expect(desc, contains('深夜疗愈'));
    });

    test('POST /api/v1/tools/call 端到端覆盖 4 个聚合工具执行与直接播报响应', () async {
      // 1) music_playlist_manage 创建歌单 & 加入当前歌
      final createPlRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_playlist_manage',
          'arguments': {
            'action': 'create',
            'new_name': '通勤专属',
          },
        },
      );
      expect(createPlRes.statusCode, 200);
      expect(createPlRes.json['ok'], isTrue);
      expect(createPlRes.json['direct_speak'], isTrue);
      expect(createPlRes.json['speech'], contains('通勤专属'));

      final addTrackRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_playlist_manage',
          'arguments': {
            'action': 'add_track',
            'playlist': '通勤专属',
          },
        },
      );
      expect(addTrackRes.statusCode, 200);
      expect(addTrackRes.json['ok'], isTrue);

      // 2) music_play 播放指定歌名
      final playRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_play',
          'arguments': {
            'type': 'track',
            'query': '海阔天空',
          },
        },
      );
      expect(playRes.statusCode, 200);
      expect(playRes.json['ok'], isTrue);
      expect(playRes.json['direct_speak'], isTrue);
      expect(player.currentTrack?.title, '海阔天空');

      // 3) music_control 播完当前停
      final ctrlRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_control',
          'arguments': {'action': 'sleep_stop_after_current'},
        },
      );
      expect(ctrlRes.statusCode, 200);
      expect(ctrlRes.json['ok'], isTrue);
      expect(player.pauseAfterCurrent, isTrue);

      // 4) music_query 查询歌单与状态
      final queryRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_query',
          'arguments': {'target': 'playlists'},
        },
      );
      expect(queryRes.statusCode, 200);
      expect(queryRes.json['ok'], isTrue);
      expect(queryRes.json['speech'], contains('通勤专属'));
    });
  });

  group('3. 轨道 B（超低延迟直连 REST）真实 HTTP E2E', () {
    late int boundPort;

    setUp(() async {
      final started = await service.start(
        overridePort: 0,
        bindAddress: InternetAddress.loopbackIPv4.address,
      );
      expect(started, isTrue);
      boundPort = service.boundPort;
    });

    test('GET /api/v1/status 精准同步当前实时歌词与下一句歌词', () async {
      player.playPlaylist(testTracks, startIndex: 0);
      player.seek(const Duration(seconds: 6));

      final statusRes = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/status',
      );
      expect(statusRes.statusCode, 200);
      expect(statusRes.json['ok'], isTrue);
      expect(statusRes.json['current_track']['title'], '稻香');
      expect(statusRes.json['current_track']['is_local'], isFalse);
      expect(statusRes.json['lyric_line'], '跌倒了就不敢继续往前走');
      expect(statusRes.json['next_lyric_line'], '为什么人要这么的脆弱堕落');

      // 验证本地歌曲 is_local 标记符合规范
      player.playPlaylist(testTracks, startIndex: 1);
      final localStatus = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/status',
      );
      expect(localStatus.json['current_track']['title'], '高山流水');
      expect(localStatus.json['current_track']['is_local'], isTrue);
    });

    test('POST /api/v1/play_query 与 /api/v1/play_collection（场景/每日推荐/收藏/本地）',
        () async {
      // play_query 搜歌播放
      final pqRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/play_query',
        body: {'query': '海阔天空'},
      );
      expect(pqRes.statusCode, 200);
      expect(pqRes.json['ok'], isTrue);
      expect(player.currentTrack?.title, '海阔天空');

      // play_collection 播放场景歌单（走 ScenarioPlaylistService.searchScenarioPlaylists(..., recordHistory: false)）
      final scenarioRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/play_collection',
        body: {'type': 'scenario', 'name': '深度专注'},
      );
      expect(scenarioRes.statusCode, 200);
      expect(scenarioRes.json['ok'], isTrue);
      expect(scenarioRes.json['collection'], '深度专注');
      expect(player.playlist, isNotEmpty);

      // play_collection 播放每日推荐
      final dailyRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/play_collection',
        body: {'type': 'daily'},
      );
      expect(dailyRes.statusCode, 200);
      expect(dailyRes.json['ok'], isTrue);

      // play_collection 播放红心收藏
      player.toggleFavorite(testTracks[0].id, testTracks[0]);
      final favRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/play_collection',
        body: {'type': 'favorites'},
      );
      expect(favRes.statusCode, 200);
      expect(favRes.json['ok'], isTrue);
      expect(player.currentTrack?.id, testTracks[0].id);
    });

    test('POST /api/v1/control 完整验证 17 种控歌与音效词条', () async {
      expect(RemoteApiService.supportedControlActions.length, 17);

      // 1-3: pause / play / toggle
      var res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'pause'},
      );
      expect(res.json['is_playing'], isFalse);

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'play'},
      );
      expect(res.json['is_playing'], isTrue);

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'toggle'},
      );
      expect(res.json['is_playing'], isFalse);

      // 4-5: next / prev
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'next'},
      );
      expect(res.json['current_index'], 1);

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'prev'},
      );
      expect(res.json['current_index'], 0);

      // 6-7: seek / seek_relative
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'seek', 'position_sec': 30},
      );
      expect(res.json['position_ms'], 30000);

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'seek_relative', 'delta_sec': -10},
      );
      expect(res.json['position_ms'], 20000);

      // 8-11: volume_set / volume_up / volume_down / mute_toggle
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'volume_set', 'value': 50},
      );
      expect((res.json['volume'] as num).toDouble(), closeTo(0.5, 0.01));

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'volume_up', 'step': 0.2},
      );
      expect((res.json['volume'] as num).toDouble(), closeTo(0.7, 0.01));

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'volume_down', 'step': 0.1},
      );
      expect((res.json['volume'] as num).toDouble(), closeTo(0.6, 0.01));

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'mute_toggle'},
      );
      expect(res.json['is_muted'], isTrue);
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'mute_toggle'},
      );
      expect(res.json['is_muted'], isFalse);

      // 12: playback_mode
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'playback_mode', 'mode': 'shuffle'},
      );
      expect(player.playbackMode, PlaybackMode.shuffle);

      // 13: favorite_toggle
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'favorite_toggle', 'favorite': true},
      );
      expect(res.json['is_favorite'], isTrue);
      expect(player.isFavorite(player.currentTrack!.id), isTrue);

      // 14: sleep_stop_after_current
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'sleep_stop_after_current'},
      );
      expect(res.json['pause_after_current'], isTrue);
      expect(player.pauseAfterCurrent, isTrue);

      // 15-16: equalizer_toggle / equalizer_preset
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'equalizer_toggle', 'enabled': false},
      );
      expect(EqualizerManager.instance.isEnabled, isFalse);

      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {'action': 'equalizer_preset', 'preset': 'bassBoost'},
      );
      expect(EqualizerManager.instance.isEnabled, isTrue);
      expect(EqualizerManager.instance.currentPreset, EqualizerPreset.bassBoost);

      // 17: floating_lyric
      res = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: {
          'action': 'floating_lyric',
          'enabled': true,
          'locked': true,
          'font_size': 'large',
        },
      );
      expect(DesktopFloatingLyricService.instance.isEnabled, isTrue);
      expect(DesktopFloatingLyricService.instance.isLocked, isTrue);
      expect(DesktopFloatingLyricService.instance.fontSizeLevel, 'large');
    });

    test('POST /api/v1/duck 压低音量、重入不覆盖原音量、手动恢复与超时自动防卡死恢复',
        () async {
      player.setVolume(0.75);

      // 1. 首次 duck 压低到 0.12（设置 200ms 超时）
      final duck1 = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/duck',
        body: {
          'action': 'duck',
          'target_volume': 0.12,
          'timeout_ms': 200,
        },
      );
      expect(duck1.statusCode, 200);
      expect(duck1.json['is_ducking'], isTrue);
      expect((duck1.json['original_volume'] as num).toDouble(), closeTo(0.75, 0.01));
      expect(player.volume, closeTo(0.12, 0.01));

      // 2. 在未恢复前重入第二次 duck，严禁将原音量误覆盖为 0.12
      final duck2 = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/duck',
        body: {
          'action': 'duck',
          'target_volume': 0.08,
          'timeout_ms': 120,
        },
      );
      expect((duck2.json['original_volume'] as num).toDouble(), closeTo(0.75, 0.01));
      expect(player.volume, closeTo(0.08, 0.01));

      // 3. 等待 220ms 超过 timeout_ms，验证防卡死定时器自动恢复原音量 0.75
      await Future.delayed(const Duration(milliseconds: 220));
      expect(service.isDucking, isFalse);
      expect(player.volume, closeTo(0.75, 0.01));

      // 4. 再次 duck 并主动 restore 立即恢复
      await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/duck',
        body: {'action': 'duck', 'target_volume': 0.15, 'timeout_ms': 5000},
      );
      expect(player.volume, closeTo(0.15, 0.01));

      final restoreRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/duck',
        body: {'action': 'restore'},
      );
      expect(restoreRes.statusCode, 200);
      expect(restoreRes.json['is_ducking'], isFalse);
      expect(restoreRes.json['restored'], isTrue);
      expect(player.volume, closeTo(0.75, 0.01));
    });

    test('Android 移动端显式支持 /api/v1/duck 闪避与恢复及远程 volume_set 实时调节',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final mobilePlayer = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(mobilePlayer.dispose);
      expect(mobilePlayer.volume, closeTo(1.0, 0.01));

      final mobileSvc = RemoteApiService.forTesting(
        player: mobilePlayer,
        adapters: RemoteApiDataAdapters(
          searchTracks: (q, {int page = 1, int limit = 20}) async => [
            const Track(
              id: 'netease_fake',
              title: '稻香(治愈版)',
              artist: '周杰伦. / 街道办GDC',
              album: '翻唱集',
              coverUrl: '',
              duration: Duration(minutes: 2),
              source: 'netease-online',
            ),
            const Track(
              id: 'kuwo_real',
              title: '稻香',
              artist: '周杰伦',
              album: '魔杰座',
              coverUrl: '',
              duration: Duration(minutes: 3, seconds: 43),
              source: 'kuwo-online',
            ),
          ],
        ),
      );
      await mobileSvc.init(player: mobilePlayer, autoStartIfEnabled: false);
      final started = await mobileSvc.start(
        overridePort: 0,
        bindAddress: InternetAddress.loopbackIPv4.address,
      );
      expect(started, isTrue);
      addTearDown(() async {
        await mobileSvc.stop();
        mobileSvc.dispose();
      });

      // 1. 验证语音点播原唱优先命中《稻香 - 周杰伦》而非《稻香(治愈版)》
      final playRes = await _sendHttpRequest(
        method: 'POST',
        port: mobileSvc.boundPort,
        path: '/api/v1/tools/call',
        body: {
          'name': 'music_play',
          'arguments': {'type': 'track', 'query': '周杰伦 稻香'},
        },
      );
      expect(playRes.statusCode, 200);
      expect(playRes.json['ok'], isTrue);
      expect(mobilePlayer.currentTrack?.id, 'kuwo_real');
      expect(mobilePlayer.currentTrack?.title, '稻香');
      expect(mobilePlayer.currentTrack?.artist, '周杰伦');

      // 2. 验证 Android 下 /api/v1/duck percent=20 真正将输出音量压低至 20% 并可恢复
      final duckRes = await _sendHttpRequest(
        method: 'POST',
        port: mobileSvc.boundPort,
        path: '/api/v1/duck',
        body: {'action': 'duck', 'percent': 20, 'timeout_ms': 5000},
      );
      expect(duckRes.statusCode, 200);
      expect(duckRes.json['is_ducking'], isTrue);
      expect((duckRes.json['current_volume'] as num).toDouble(), closeTo(0.20, 0.01));
      expect(mobilePlayer.volume, closeTo(0.20, 0.01));

      final statusDuringDuck = await _sendHttpRequest(
        method: 'GET',
        port: mobileSvc.boundPort,
        path: '/api/v1/status',
      );
      expect(statusDuringDuck.json['volume_percent'], 20);

      final restoreRes = await _sendHttpRequest(
        method: 'POST',
        port: mobileSvc.boundPort,
        path: '/api/v1/duck',
        body: {'action': 'restore'},
      );
      expect(restoreRes.json['is_ducking'], isFalse);
      expect((restoreRes.json['current_volume'] as num).toDouble(), closeTo(1.0, 0.01));
      expect(mobilePlayer.volume, closeTo(1.0, 0.01));

      // 3. 验证远程控歌 volume_set 也能在移动端临时调节音量
      final volRes = await _sendHttpRequest(
        method: 'POST',
        port: mobileSvc.boundPort,
        path: '/api/v1/control',
        body: {'action': 'volume_set', 'value': 40},
      );
      expect(volRes.statusCode, 200);
      expect(volRes.json['volume_percent'], 40);
      expect(mobilePlayer.volume, closeTo(0.40, 0.01));
    });

    test('GET /api/v1/playlists、/queue、/search 与 POST /api/v1/resolve 正常工作',
        () async {
      player.createCustomPlaylist('驾驶歌单');

      final plRes = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/playlists',
      );
      expect(plRes.statusCode, 200);
      expect((plRes.json['playlists'] as List).first['title'], '驾驶歌单');
      expect((plRes.json['scenarios'] as List).length, greaterThanOrEqualTo(10));

      final qRes = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/queue?offset=0&limit=2',
      );
      expect(qRes.statusCode, 200);
      expect(qRes.json['total'], 3);
      expect((qRes.json['tracks'] as List).length, 2);

      final searchRes = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/search?q=${Uri.encodeQueryComponent('周杰伦 稻香')}',
      );
      expect(searchRes.statusCode, 200);
      expect((searchRes.json['tracks'] as List).first['title'], '稻香');

      final resolveRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/resolve',
        body: {
          'id': 'wy_1001',
          'title': '稻香',
          'artist': '周杰伦',
          'quality': 'flac',
          'include_lyrics': true,
        },
      );
      expect(resolveRes.statusCode, 200);
      expect(resolveRes.json['ok'], isTrue);
      expect(resolveRes.json['url'], 'https://cdn.example.com/wy_1001.flac');
      expect((resolveRes.json['lyrics'] as List).length, 3);

      // 本地歌曲直链解析
      final localResolveRes = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/resolve',
        body: {'id': 'local_2002'},
      );
      expect(localResolveRes.statusCode, 200);
      expect(localResolveRes.json['source'], 'local');
      expect(localResolveRes.json['url'], tempLocalFlacPath);

      // 方法不允许 / 无效 JSON / 未知路径边界码验证
      final methodErr = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/control',
      );
      expect(methodErr.statusCode, 405);

      final badJsonErr = await _sendHttpRequest(
        method: 'POST',
        port: boundPort,
        path: '/api/v1/control',
        body: '{invalid-json',
      );
      expect(badJsonErr.statusCode, 400);

      final notFoundErr = await _sendHttpRequest(
        method: 'GET',
        port: boundPort,
        path: '/api/v1/not_exists',
      );
      expect(notFoundErr.statusCode, 404);
    });
  });

  group('4. RemoteApiSettingsCard 跨端组件渲染与交互测试', () {
    Widget buildTestHost({required double width, required RemoteApiService svc}) {
      return MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
          ChangeNotifierProvider<AudioPlayerService>.value(value: player),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                child: SingleChildScrollView(
                  child: RemoteApiSettingsCard(service: svc),
                ),
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('桌面端宽屏 (760px) 与移动端窄屏 (340px) 渲染零溢出且交互可用',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // 先产生一条请求调试日志验证日志列表渲染与清空按钮
      await service.handleHttpRequest(
        const RemoteApiHttpRequest(
          method: 'GET',
          path: '/api/v1/health',
          remoteAddress: '127.0.0.1',
        ),
      );

      await tester.pumpWidget(buildTestHost(width: 760, svc: service));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('remote_api_settings_card')), findsOneWidget);
      expect(find.text('23333'), findsOneWidget);
      expect(find.byKey(const Key('remote_api_enable_switch')), findsOneWidget);
      expect(find.byKey(const Key('remote_api_auth_switch')), findsOneWidget);
      expect(find.textContaining('GET /api/v1/health'), findsOneWidget);

      // 切换至移动端窄屏宽度 340px 验证布局适配无溢出
      await tester.pumpWidget(buildTestHost(width: 340, svc: service));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('remote_api_settings_card')), findsOneWidget);

      // 点击开关启用鉴权 & 重新生成 Token
      final authSwitch = find.byKey(const Key('remote_api_auth_switch'));
      await tester.ensureVisible(authSwitch);
      await tester.tap(authSwitch);
      await tester.pumpAndSettle();
      expect(service.authEnabled, isTrue);

      final oldToken = service.token;
      final regenBtn = find.byKey(const Key('remote_api_token_regen_btn'));
      await tester.ensureVisible(regenBtn);
      await tester.tap(regenBtn);
      await tester.pumpAndSettle();
      expect(service.token, isNot(equals(oldToken)));

      // 修改端口操作
      final portEditBtn = find.byKey(const Key('remote_api_port_edit_btn'));
      await tester.ensureVisible(portEditBtn);
      await tester.tap(portEditBtn);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('remote_api_port_input')),
        '25555',
      );
      final portSaveBtn = find.byKey(const Key('remote_api_port_save_btn'));
      await tester.ensureVisible(portSaveBtn);
      await tester.tap(portSaveBtn);
      await tester.pumpAndSettle();
      expect(service.port, 25555);

      // 清空调试日志
      final clearLogsBtn = find.byKey(const Key('remote_api_clear_logs_btn'));
      await tester.ensureVisible(clearLogsBtn);
      await tester.tap(clearLogsBtn);
      await tester.pumpAndSettle();
      expect(service.recentLogs, isEmpty);

      // 推进时间等待 showMellowToast 自动收起，避免残余 Timer 警告
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('Web / 非支持平台渲染友好沙箱限制提示文案', (tester) async {
      final stubDriver = _FakeUnsupportedDriver();
      final webLikeService = RemoteApiService.forTesting(
        player: player,
        driver: stubDriver,
      );
      await webLikeService.init(player: player, autoStartIfEnabled: false);

      await tester.pumpWidget(buildTestHost(width: 380, svc: webLikeService));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('remote_api_web_notice')), findsOneWidget);
      expect(find.textContaining('Web'), findsWidgets);

      webLikeService.dispose();
    });
  });
}

class _FakeUnsupportedDriver implements RemoteApiServerDriver {
  @override
  int get boundPort => 0;

  @override
  Future<List<String>> enumerateLocalIPv4s() async => const [];

  @override
  bool get isRunning => false;

  @override
  bool get isSupported => false;

  @override
  Future<int> start({
    required int port,
    required RemoteApiRequestHandler handler,
    String? bindAddress,
  }) async {
    throw UnsupportedError('Web 端不支持');
  }

  @override
  Future<void> stop() async {}
}
