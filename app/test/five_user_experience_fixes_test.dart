import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/local_music_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/services/remote_api_server_adapter.dart';
import 'package:mellow_music/core/services/remote_api_service.dart';
import 'package:mellow_music/core/sources/daily_recommend_service.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/core/window/desktop_floating_lyric_service.dart';
import 'package:mellow_music/design_system/acoustic_mesh_glow.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/common/remote_api_settings_card.dart';
import 'package:mellow_music/views/desktop/fullscreen_lyrics_view.dart';
import 'package:mellow_music/views/desktop/pages/desktop_settings_page.dart';
import 'package:mellow_music/views/mobile/mobile_tabs.dart';

class _MockDioAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) onFetch;

  _MockDioAdapter(this.onFetch);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      onFetch(options);

  @override
  void close({bool force = false}) {}
}

ResponseBody _dioJsonBody(Object data, {int statusCode = 200}) {
  return ResponseBody.fromBytes(
    Uint8List.fromList(utf8.encode(jsonEncode(data))),
    statusCode,
    headers: const {
      Headers.contentTypeHeader: ['application/json; charset=utf-8'],
    },
  );
}

http.Response _httpJsonResponse(Object data, {int statusCode = 200}) {
  return http.Response.bytes(
    utf8.encode(jsonEncode(data)),
    statusCode,
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

class _InMemoryRemoteApiDriver implements RemoteApiServerDriver {
  bool _running = false;
  int _boundPort = 0;

  @override
  bool get isSupported => true;

  @override
  bool get isRunning => _running;

  @override
  int get boundPort => _boundPort;

  @override
  Future<int> start({
    required int port,
    required RemoteApiRequestHandler handler,
    String? bindAddress,
  }) async {
    _running = true;
    _boundPort = port == 0 ? 23333 : port;
    return _boundPort;
  }

  @override
  Future<void> stop() async {
    _running = false;
    _boundPort = 0;
  }

  @override
  Future<List<String>> enumerateLocalIPv4s() async => const ['127.0.0.1'];
}

/// 构造 SyncSafe 32位整数 (ID3v2 使用)
Uint8List _encodeSyncSafe32(int value) {
  return Uint8List.fromList([
    (value >> 21) & 0x7F,
    (value >> 14) & 0x7F,
    (value >> 7) & 0x7F,
    value & 0x7F,
  ]);
}

/// 构造大端 32 位整数
Uint8List _encodeUint32BE(int value) {
  final bd = ByteData(4)..setUint32(0, value, Endian.big);
  return bd.buffer.asUint8List();
}

/// 构造小端 32 位整数
Uint8List _encodeUint32LE(int value) {
  final bd = ByteData(4)..setUint32(0, value, Endian.little);
  return bd.buffer.asUint8List();
}

/// 构造真实的 ID3v2 MP3 测试字节流
/// 支持 ID3v2.3 / ID3v2.4、APIC 大封面帧跳过、TIT2/TPE1/TALB、USLT (含 v2.4 DataLengthIndicator)
Uint8List buildSyntheticMp3Bytes({
  int majorVersion = 3,
  String? title,
  String? artist,
  String? album,
  String? lyrics,
  String? descriptor,
  bool includeBigApic = false,
  bool v24DataLengthIndicator = false,
}) {
  final framesBuilder = BytesBuilder();

  void addTextFrame(String id, String text) {
    final payload = <int>[0x03, ...utf8.encode(text)];
    framesBuilder.add(ascii.encode(id));
    if (majorVersion >= 4) {
      framesBuilder.add(_encodeSyncSafe32(payload.length));
    } else {
      framesBuilder.add(_encodeUint32BE(payload.length));
    }
    framesBuilder.add(const [0x00, 0x00]); // frame flags
    framesBuilder.add(payload);
  }

  if (includeBigApic) {
    // 构造一个 64KB 的 APIC 封面帧，用于测试跳过大帧不阻塞也不越界
    final apicPayload = Uint8List(65536)..fillRange(0, 65536, 0xAA);
    framesBuilder.add(ascii.encode('APIC'));
    if (majorVersion >= 4) {
      framesBuilder.add(_encodeSyncSafe32(apicPayload.length));
    } else {
      framesBuilder.add(_encodeUint32BE(apicPayload.length));
    }
    framesBuilder.add(const [0x00, 0x00]);
    framesBuilder.add(apicPayload);
  }

  if (title != null) addTextFrame('TIT2', title);
  if (artist != null) addTextFrame('TPE1', artist);
  if (album != null) addTextFrame('TALB', album);

  if (lyrics != null) {
    final usltCore = BytesBuilder();
    usltCore.addByte(0x03); // UTF-8
    usltCore.add(ascii.encode('chi'));
    if (descriptor != null && descriptor.isNotEmpty) {
      usltCore.add(utf8.encode(descriptor));
    }
    usltCore.addByte(0x00); // null-terminated descriptor
    usltCore.add(utf8.encode(lyrics));
    final coreBytes = usltCore.toBytes();

    final frameData = BytesBuilder();
    var flagsByte1 = 0x00;
    if (majorVersion >= 4 && v24DataLengthIndicator) {
      flagsByte1 = 0x01; // Data length indicator flag
      frameData.add(_encodeSyncSafe32(coreBytes.length));
    }
    frameData.add(coreBytes);
    final payload = frameData.toBytes();

    framesBuilder.add(ascii.encode('USLT'));
    if (majorVersion >= 4) {
      framesBuilder.add(_encodeSyncSafe32(payload.length));
    } else {
      framesBuilder.add(_encodeUint32BE(payload.length));
    }
    framesBuilder.add([0x00, flagsByte1]);
    framesBuilder.add(payload);
  }

  final framesBytes = framesBuilder.toBytes();
  final fileBuilder = BytesBuilder();
  fileBuilder.add(ascii.encode('ID3'));
  fileBuilder.add([majorVersion, 0x00]); // version
  fileBuilder.addByte(0x00); // flags
  fileBuilder.add(_encodeSyncSafe32(framesBytes.length));
  fileBuilder.add(framesBytes);
  // 附带伪造 MP3 MPEG Sync 帧尾，标记音频数据起止
  fileBuilder.add(const [0xFF, 0xFB, 0x90, 0x64, 0x00, 0x00, 0x00, 0x00]);
  return fileBuilder.toBytes();
}

/// 构造真实的 FLAC 测试字节流（含 STREAMINFO 与 VORBIS_COMMENT）
Uint8List buildSyntheticFlacBytes({
  int sampleRate = 44100,
  int durationSeconds = 210,
  Map<String, String> comments = const {},
}) {
  final totalSamples = sampleRate * durationSeconds;
  final streamInfo = Uint8List(34);
  // min/max block size (4096)
  streamInfo[0] = 0x10;
  streamInfo[1] = 0x00;
  streamInfo[2] = 0x10;
  streamInfo[3] = 0x00;
  // bytes 10..17: sampleRate (20b) | channels-1 (3b) | bps-1 (5b) | totalSamples (36b)
  final channelsMinus1 = 1; // stereo
  final bpsMinus1 = 15; // 16-bit
  streamInfo[10] = (sampleRate >> 12) & 0xFF;
  streamInfo[11] = (sampleRate >> 4) & 0xFF;
  streamInfo[12] = ((sampleRate & 0x0F) << 4) |
      ((channelsMinus1 & 0x07) << 1) |
      ((bpsMinus1 >> 4) & 0x01);
  streamInfo[13] = ((bpsMinus1 & 0x0F) << 4) | ((totalSamples >> 32) & 0x0F);
  streamInfo[14] = (totalSamples >> 24) & 0xFF;
  streamInfo[15] = (totalSamples >> 16) & 0xFF;
  streamInfo[16] = (totalSamples >> 8) & 0xFF;
  streamInfo[17] = totalSamples & 0xFF;

  final hasComments = comments.isNotEmpty;
  final out = BytesBuilder();
  out.add(ascii.encode('fLaC'));
  // Block 0: STREAMINFO
  out.addByte(hasComments ? 0x00 : 0x80);
  out.add([0x00, 0x00, 34]);
  out.add(streamInfo);

  if (hasComments) {
    final vc = BytesBuilder();
    final vendor = utf8.encode('MellowTestEncoder');
    vc.add(_encodeUint32LE(vendor.length));
    vc.add(vendor);
    vc.add(_encodeUint32LE(comments.length));
    comments.forEach((k, v) {
      final entry = utf8.encode('$k=$v');
      vc.add(_encodeUint32LE(entry.length));
      vc.add(entry);
    });
    final vcBytes = vc.toBytes();
    final len = vcBytes.length;
    out.addByte(0x84); // isLast (0x80) | VORBIS_COMMENT (4)
    out.add([(len >> 16) & 0xFF, (len >> 8) & 0xFF, len & 0xFF]);
    out.add(vcBytes);
  }
  return out.toBytes();
}

/// 构造真实的 M4A (ISO BMFF) 测试字节流（ftyp + moov -> mvhd + udta -> meta -> ilst）
Uint8List buildSyntheticM4aBytes({
  int timescale = 1000,
  int durationUnits = 185000,
  String? title,
  String? artist,
  String? album,
  String? lyrics,
  bool includeCovr = false,
}) {
  Uint8List makeBox(List<int> typeBytes, Uint8List payload) {
    final totalSize = 8 + payload.length;
    final bb = BytesBuilder();
    bb.add(_encodeUint32BE(totalSize));
    bb.add(typeBytes);
    bb.add(payload);
    return bb.toBytes();
  }

  Uint8List makeIlstTextAtom(List<int> atomType, String text) {
    final dataPayload = BytesBuilder();
    dataPayload.add(const [0x00, 0x00, 0x00, 0x01]); // UTF-8 indicator
    dataPayload.add(const [0x00, 0x00, 0x00, 0x00]); // locale
    dataPayload.add(utf8.encode(text));
    final dataBox = makeBox(ascii.encode('data'), dataPayload.toBytes());
    return makeBox(atomType, dataBox);
  }

  // ftyp box
  final ftyp = makeBox(
    ascii.encode('ftyp'),
    Uint8List.fromList([
      ...ascii.encode('M4A '),
      0x00, 0x00, 0x00, 0x00,
      ...ascii.encode('M4A '),
      ...ascii.encode('mp42'),
    ]),
  );

  // mvhd box (version 0: 100 bytes payload)
  final mvhdPayload = Uint8List(100);
  final mvhdBd = ByteData.sublistView(mvhdPayload);
  mvhdBd.setUint32(12, timescale, Endian.big);
  mvhdBd.setUint32(16, durationUnits, Endian.big);
  final mvhd = makeBox(ascii.encode('mvhd'), mvhdPayload);

  // ilst children
  final ilstChildren = BytesBuilder();
  if (includeCovr) {
    final fakeCover = Uint8List(4096)..fillRange(0, 4096, 0x55);
    final covrData = makeBox(
      ascii.encode('data'),
      Uint8List.fromList([0x00, 0x00, 0x00, 0x0D, 0, 0, 0, 0, ...fakeCover]),
    );
    ilstChildren.add(makeBox(ascii.encode('covr'), covrData));
  }
  if (title != null) {
    ilstChildren.add(makeIlstTextAtom([0xA9, 0x6E, 0x61, 0x6D], title)); // ©nam
  }
  if (artist != null) {
    ilstChildren.add(makeIlstTextAtom([0xA9, 0x41, 0x52, 0x54], artist)); // ©ART
  }
  if (album != null) {
    ilstChildren.add(makeIlstTextAtom([0xA9, 0x61, 0x6C, 0x62], album)); // ©alb
  }
  if (lyrics != null) {
    ilstChildren.add(makeIlstTextAtom([0xA9, 0x6C, 0x79, 0x72], lyrics)); // ©lyr
  }
  final ilst = makeBox(ascii.encode('ilst'), ilstChildren.toBytes());

  // meta box (4 bytes version/flags + ilst)
  final metaPayload = BytesBuilder()
    ..add(const [0x00, 0x00, 0x00, 0x00])
    ..add(ilst);
  final meta = makeBox(ascii.encode('meta'), metaPayload.toBytes());
  final udta = makeBox(ascii.encode('udta'), meta);
  final moov = makeBox(
    ascii.encode('moov'),
    Uint8List.fromList([...mvhd, ...udta]),
  );

  return Uint8List.fromList([...ftyp, ...moov]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NeteaseMusicService prevNetease;
  late ItunesMusicService prevItunes;
  late bool prevKuwo;
  late bool prevKugou;

  setUpAll(() {
    MellowImage.isInTest = true;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    await DesktopFloatingLyricService.instance.init();
    LocalMusicService.instance.clearLocalTracks();
    EqualizerManager.instance.reset();
    EqualizerManager.instance.setEnabled(true);
    DailyRecommendService.instance.resetForTesting();

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;
    prevKugou = OnlineMusicService.enableKugouSearch;
    OnlineMusicService.customDio = null;
    OnlineMusicService.clearUrlCache();
  });

  tearDown(() {
    DailyRecommendService.instance.resetForTesting();
    OnlineMusicService.customDio = null;
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.enableKugouSearch = prevKugou;
    OnlineMusicService.clearUrlCache();
    debugDefaultTargetPlatformOverride = null;
  });

  group('1. EqualizerManager 防叠爆 Hi-Fi 预设曲线与老版本迁移校验', () {
    test('五大优化预设曲线精准匹配新配方并严守防叠爆锚点', () {
      final eq = EqualizerManager.instance;
      final dispatched = <({bool enabled, List<double> gains, double bass, double spatial})>[];
      final prevApplier = EqualizerManager.globalEffectsApplier;
      EqualizerManager.globalEffectsApplier = ({
        required bool enabled,
        required List<double> bandGainsDb,
        required double bassBoost,
        required double spatializer,
      }) async {
        dispatched.add((
          enabled: enabled,
          gains: List<double>.from(bandGainsDb),
          bass: bassBoost,
          spatial: spatializer,
        ));
      };
      addTearDown(() => EqualizerManager.globalEffectsApplier = prevApplier);

      // flat
      eq.applyPreset(EqualizerPreset.flat);
      expect(eq.bandGains, equals(List.filled(10, 0.0)));
      expect(eq.bassBoostStrength, closeTo(0.0, 1e-6));
      expect(eq.spatializerStrength, closeTo(0.0, 1e-6));

      // clearVocal
      eq.applyPreset(EqualizerPreset.clearVocal);
      expect(
        eq.bandGains,
        equals(const [-2.0, -1.5, -0.5, -0.8, 1.2, 2.5, 3.2, 2.2, 0.8, 0.0]),
      );

      // warmJazz
      eq.applyPreset(EqualizerPreset.warmJazz);
      expect(
        eq.bandGains,
        equals(const [2.0, 2.5, 3.0, 3.2, 1.8, 1.0, 0.5, 0.0, -0.8, -1.2]),
      );

      // bassBoost + 锚点
      eq.applyPreset(EqualizerPreset.bassBoost);
      expect(eq.bassBoostStrength, closeTo(0.42, 1e-6));
      expect(eq.spatializerStrength, closeTo(0.0, 1e-6));
      expect(eq.bandGains[0], closeTo(3.5, 1e-6));
      expect(
        eq.bandGains,
        equals(const [3.5, 4.5, 3.0, 0.0, 0.5, 1.0, 1.5, 1.2, 0.8, 0.5]),
      );

      // electronic + 锚点
      eq.applyPreset(EqualizerPreset.electronic);
      expect(eq.bassBoostStrength, closeTo(0.28, 1e-6));
      expect(eq.spatializerStrength, closeTo(0.15, 1e-6));
      expect(eq.bandGains[0], closeTo(3.8, 1e-6));
      expect(eq.bandGains[1], closeTo(4.2, 1e-6));
      expect(eq.bandGains[9], closeTo(3.8, 1e-6));
      expect(
        eq.bandGains,
        equals(const [3.8, 4.2, 2.0, -0.5, 0.5, 1.2, 2.0, 2.5, 2.8, 3.8]),
      );

      // rock + 锚点
      eq.applyPreset(EqualizerPreset.rock);
      expect(eq.bandGains[2], closeTo(2.4, 1e-6));
      expect(eq.bandGains[7], closeTo(3.0, 1e-6));
      expect(
        eq.bandGains,
        equals(const [3.0, 3.2, 2.4, -0.5, 0.5, 1.2, 2.2, 3.0, 2.2, 1.8]),
      );

      // spatial3d + 锚点（先切 bassBoost 再切 spatial3d，验证重低音强度归零无残留）
      eq.applyPreset(EqualizerPreset.bassBoost);
      expect(eq.bassBoostStrength, closeTo(0.42, 1e-6));
      eq.applyPreset(EqualizerPreset.spatial3d);
      expect(eq.bassBoostStrength, closeTo(0.0, 1e-6));
      expect(eq.spatializerStrength, closeTo(0.65, 1e-6));
      expect(eq.bandGains[9], closeTo(3.8, 1e-6));
      expect(
        eq.bandGains,
        equals(const [1.5, 1.0, 0.0, -0.5, 0.8, 1.6, 2.4, 2.8, 2.5, 3.8]),
      );

      // classical 锚点同步守卫
      eq.applyPreset(EqualizerPreset.classical);
      expect(eq.bandGains[0], closeTo(2.5, 1e-6));
      expect(eq.bandGains[9], closeTo(3.2, 1e-6));
      expect(
        eq.bandGains,
        equals(const [2.5, 2.2, 1.8, 0.8, -0.5, -0.5, 0.8, 2.0, 2.8, 3.2]),
      );

      expect(dispatched, isNotEmpty);
    });

    test('验证老版本旧预设存储曲线冷启动自动无感迁移至新版防破音曲线，且自定义数组不被覆盖', () async {
      final storage = StorageService.instance;
      final prefs = storage.prefs;

      // 1. 模拟旧版 bassBoost 内置曲线与旧默认强度 0.65
      await storage.saveEqualizerPreset('bassBoost');
      await storage.saveEqualizerGains(
        const [7.0, 5.0, 2.5, -0.5, 0.5, 1.5, 2.0, 1.5, 1.0, 1.0],
      );
      await prefs.setDouble('mellow_equalizer_bass_boost', 0.65);
      final migratedBass = EqualizerManager();
      expect(migratedBass.currentPreset, EqualizerPreset.bassBoost);
      expect(
        migratedBass.bandGains,
        equals(const [3.5, 4.5, 3.0, 0.0, 0.5, 1.0, 1.5, 1.2, 0.8, 0.5]),
      );
      expect(migratedBass.bassBoostStrength, closeTo(0.42, 1e-6));
      expect(
        storage.getEqualizerGains(),
        equals(const [3.5, 4.5, 3.0, 0.0, 0.5, 1.0, 1.5, 1.2, 0.8, 0.5]),
      );
      expect(prefs.getDouble('mellow_equalizer_bass_boost'), closeTo(0.42, 1e-6));

      // 2. 模拟旧版 spatial3d 内置曲线与旧默认强度 0.75
      await storage.saveEqualizerPreset('spatial3d');
      await storage.saveEqualizerGains(
        const [2.0, 1.0, 0.0, -0.5, 1.0, 2.0, 3.2, 3.8, 3.5, 7.0],
      );
      await prefs.setDouble('mellow_equalizer_spatializer', 0.75);
      final migratedSpatial = EqualizerManager();
      expect(
        migratedSpatial.bandGains,
        equals(const [1.5, 1.0, 0.0, -0.5, 0.8, 1.6, 2.4, 2.8, 2.5, 3.8]),
      );
      expect(migratedSpatial.spatializerStrength, closeTo(0.65, 1e-6));
      expect(prefs.getDouble('mellow_equalizer_spatializer'), closeTo(0.65, 1e-6));

      // 3. 模拟旧版 electronic 内置曲线与旧默认强度 0.35
      await storage.saveEqualizerPreset('electronic');
      await storage.saveEqualizerGains(
        const [6.0, 5.0, 2.0, -0.5, 0.5, 1.5, 2.5, 3.0, 3.5, 6.0],
      );
      await prefs.setDouble('mellow_equalizer_bass_boost', 0.35);
      await prefs.setDouble('mellow_equalizer_spatializer', 0.15);
      final migratedElec = EqualizerManager();
      expect(
        migratedElec.bandGains,
        equals(const [3.8, 4.2, 2.0, -0.5, 0.5, 1.2, 2.0, 2.5, 2.8, 3.8]),
      );
      expect(migratedElec.bassBoostStrength, closeTo(0.28, 1e-6));
      expect(migratedElec.spatializerStrength, closeTo(0.15, 1e-6));

      // 4. 用户自定义数组（即使 preset 仍标记为 rock）绝不被覆盖
      const userCustom = [2.0, 3.0, 4.0, 1.0, 0.0, 0.0, 1.0, 2.0, 3.0, 4.0];
      await storage.saveEqualizerPreset('rock');
      await storage.saveEqualizerGains(userCustom);
      await prefs.setDouble('mellow_equalizer_bass_boost', 0.55);
      final preservedCustom = EqualizerManager();
      expect(preservedCustom.currentPreset, EqualizerPreset.rock);
      expect(preservedCustom.bandGains, equals(userCustom));
      expect(preservedCustom.bassBoostStrength, closeTo(0.55, 1e-6));
      expect(storage.getEqualizerGains(), equals(userCustom));
    });
  });

  group('2. DailyRecommendService 动态换批、个性化召回与无网不锁死缓存', () {
    test('推荐歌曲 forceRefresh: true 连续刷新发生轮换洗牌变化且无网兜底不锁死缓存', () async {
      final service = DailyRecommendService.instance;
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      final offlineDio = Dio()
        ..httpClientAdapter = _MockDioAdapter(
          (_) async => _dioJsonBody({'code': 500}, statusCode: 500),
        );
      OnlineMusicService.customDio = offlineDio;
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((_) async => http.Response('{"code":500}', 500)),
      );
      OnlineMusicService.itunesService = ItunesMusicService(
        client: MockClient((_) async => http.Response('{"results":[]}', 200)),
      );

      // 无网首刷返回静态兜底池
      final fallback1 = await service.getDailyRecommendTracksAsync(
        limit: 12,
        forceRefresh: true,
      );
      expect(fallback1, isNotEmpty);

      // 无网再次强制刷新：应当洗牌/轮换且不锁死
      final fallback2 = await service.getDailyRecommendTracksAsync(
        limit: 12,
        forceRefresh: true,
      );
      expect(fallback2, isNotEmpty);
      expect(
        fallback2.map((t) => t.id).toList(),
        isNot(equals(fallback1.map((t) => t.id).toList())),
        reason: 'forceRefresh: true 时即使在无网兜底态也应轮换/洗牌而非返回一模一样的固定列表',
      );

      // 恢复模拟真实在线数据源（此时如果前面无网兜底被错误写入有效缓存，不带 forceRefresh 就会被锁死）
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/detail')) {
            final pid = options.uri.queryParameters['id'] ?? '1';
            final songs = List.generate(
              20,
              (i) => {
                'id': 910000 + i,
                'name': '云端新日推_${pid}_$i',
                'fee': 0,
                'ar': [
                  {'name': '在线歌手_${i % 12}'},
                ],
                'al': {'name': '在线专辑', 'picUrl': 'https://example.com/c.jpg'},
                'dt': 210000,
              },
            );
            return _dioJsonBody({
              'code': 200,
              'playlist': {
                'name': '日推榜',
                'coverImgUrl': 'https://example.com/c.jpg',
                'tracks': songs,
              },
              'privileges': List.generate(
                20,
                (i) => {'id': 910000 + i, 'pl': 320000},
              ),
            });
          }
          return _dioJsonBody({'code': 404}, statusCode: 404);
        });

      // 不传 forceRefresh 再请求：因为前面只是无网兜底，不能锁死当日缓存，应拉取到真实线上歌曲！
      final onlineBatch = await service.getDailyRecommendTracksAsync(
        limit: 12,
        forceRefresh: false,
      );
      expect(
        onlineBatch.any((t) => t.title.startsWith('云端新日推_')),
        isTrue,
        reason: '无网兜底严禁写入当日有效缓存，网络恢复后应立即刷新出真实在线推荐',
      );
    });

    test('推荐歌单 getCuratedPlaylistsAsync forceRefresh: true 连续刷新变化与滑窗状态更新', () async {
      final service = DailyRecommendService.instance;
      var callIdx = 0;
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/list')) {
            callIdx++;
            final cat = options.uri.queryParameters['cat'] ?? '精选';
            final offset = options.uri.queryParameters['offset'] ?? '0';
            final playlists = List.generate(
              6,
              (i) => {
                'id': 880000 + callIdx * 100 + i,
                'name': '$cat精选歌单_${offset}_$i',
                'coverImgUrl': 'https://example.com/pl_$i.jpg',
                'description': '动态流派歌单 $cat',
                'playCount': 123456,
                'trackCount': 30 + i,
              },
            );
            return _dioJsonBody({'code': 200, 'playlists': playlists});
          }
          return _dioJsonBody({'code': 404}, statusCode: 404);
        });

      final batch1 = await service.getCuratedPlaylistsAsync(
        limit: 4,
        forceRefresh: true,
      );
      expect(batch1.length, 4);
      expect(service.curatedPlaylists.length, 4);
      expect(service.isLoadingPlaylists, isFalse);

      final batch2 = await service.getCuratedPlaylistsAsync(
        limit: 4,
        forceRefresh: true,
      );
      expect(batch2.length, 4);
      expect(
        batch2.map((p) => p.id).toSet(),
        isNot(equals(batch1.map((p) => p.id).toSet())),
        reason: '甄选歌单点击换一批后应推荐不同批次的新歌单',
      );
      expect(StorageService.instance.getRecentRecommendedPlaylistIds(), isNotEmpty);
    });

    test('个性化常听歌手召回、单歌手最多2首限制与黑名单曲目过滤', () async {
      final service = DailyRecommendService.instance;
      const favTrack = Track(
        id: 'fav-taste-1',
        title: '常听曲',
        artist: '常听定制歌手',
        album: '常听专辑',
        coverUrl: '',
        duration: Duration(minutes: 4),
      );
      await StorageService.instance.saveFavoriteTracks([favTrack]);
      await StorageService.instance.saveBlockedTrackIds({'netease_blocked_1', 'blocked_1'});

      final searchedArtists = <String>[];
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter((options) async {
          if (options.uri.path.contains('/playlist/detail')) {
            final songs = <Map<String, dynamic>>[
              {
                'id': 'blocked_1',
                'name': '已屏蔽歌曲',
                'fee': 0,
                'ar': [
                  {'name': '黑名单歌手'},
                ],
                'al': {'name': '专辑', 'picUrl': ''},
                'dt': 180000,
              },
              ...List.generate(
                15,
                (i) => {
                  'id': 88000 + i,
                  'name': '榜单歌_$i',
                  'fee': 0,
                  'ar': [
                    {'name': '榜单歌手_$i'},
                  ],
                  'al': {'name': '榜专', 'picUrl': ''},
                  'dt': 210000,
                },
              ),
            ];
            return _dioJsonBody({
              'code': 200,
              'playlist': {
                'name': '榜单',
                'coverImgUrl': 'https://example.com/a.jpg',
                'tracks': songs,
              },
              'privileges': [
                {'id': 'blocked_1', 'pl': 320000},
                ...List.generate(15, (i) => {'id': 88000 + i, 'pl': 320000}),
              ],
            });
          }
          return _dioJsonBody({'code': 404}, statusCode: 404);
        });
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((req) async {
          if (req.url.path.contains('/search/get/web')) {
            final kw = req.url.queryParameters['s'] ?? '';
            searchedArtists.add(kw);
            final songs = List.generate(
              5,
              (i) => {
                'id': 77000 + i,
                'name': '定制召回歌_$i',
                'fee': 0,
                'artists': [
                  {'name': '常听定制歌手'},
                ],
                'album': {'name': '专辑', 'picUrl': 'https://example.com/a.jpg'},
                'duration': 200000,
              },
            );
            return _httpJsonResponse({'code': 200, 'result': {'songs': songs}});
          }
          return _httpJsonResponse({'code': 200, 'songs': []});
        }),
      );

      final result = await service.getDailyRecommendTracksAsync(
        limit: 12,
        forceRefresh: true,
      );
      expect(searchedArtists, contains('常听定制歌手'));
      expect(
        result.any((t) => t.id == 'netease_blocked_1' || t.id == 'blocked_1'),
        isFalse,
      );
      final sameArtistCount = result.where((t) => t.artist == '常听定制歌手').length;
      expect(sameArtistCount, lessThanOrEqualTo(2));
    });
  });

  group('3. AudioPlayerService 上一曲直切、洗牌倒序回退与 Seek 400ms 防回跳', () {
    List<Track> buildOfflineTracks(int count) {
      return List.generate(
        count,
        (i) => Track(
          id: 'prev_t_$i',
          title: '测试歌曲 $i',
          artist: '测试歌手 $i',
          album: '测试专辑',
          coverUrl: '',
          duration: const Duration(minutes: 4),
          source: 'offline',
          audioUrl: 'https://music.126.net/mock/prev_$i.mp3',
          lyrics: const [LyricLine(time: Duration.zero, text: '测试歌词')],
        ),
      );
    }

    test('播放到 45 秒时点击 previous() 1 次直切上一首（不再停在本曲开头）', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final tracks = buildOfflineTracks(3);
      player.playPlaylist(tracks, startIndex: 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.currentTrack?.id, 'prev_t_1');

      // 模拟播放进度推进到 45 秒
      backend.emitPosition(const Duration(seconds: 45));
      await Future<void>.delayed(Duration.zero);
      expect(player.position.inSeconds, 45);

      // 调用 1 次 previous() 必须直接切回上一首 prev_t_0
      player.previous();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.currentTrack?.id, 'prev_t_0');
      expect(player.currentIndex, 0);
    });

    test('单曲队列或仅有 1 首有效曲目时，播放到 45s 点击 previous() 从头重播', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final tracks = buildOfflineTracks(1);
      player.playPlaylist(tracks, startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      backend.emitPosition(const Duration(seconds: 45));
      await Future<void>.delayed(Duration.zero);
      expect(player.position.inSeconds, 45);

      player.previous();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.currentTrack?.id, 'prev_t_0');
      expect(player.position, Duration.zero);
    });

    test('随机洗牌模式下播放到 45s 点击 previous() 仍沿原洗牌游标倒序回退', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final tracks = buildOfflineTracks(5);
      player.playPlaylist(tracks, startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      player.setPlaybackMode(PlaybackMode.shuffle);

      final forwardHistory = <String>[player.currentTrack!.id];
      for (int i = 0; i < 3; i++) {
        player.next();
        forwardHistory.add(player.currentTrack!.id);
      }

      for (int back = 2; back >= 0; back--) {
        backend.emitPosition(const Duration(seconds: 45));
        await Future<void>.delayed(Duration.zero);
        player.previous();
        expect(player.currentTrack!.id, forwardHistory[back]);
      }
    });

    test('Seek 400ms 防回跳保护锁拦截 1500ms+ 偏差的陈旧进度包并在期满后放行', () async {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final tracks = buildOfflineTracks(2);
      player.playPlaylist(tracks, startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // 执行 Seek 到 100 秒
      player.seek(const Duration(seconds: 100));
      expect(player.position, const Duration(seconds: 100));

      // 保护期内收到陈旧进度包 (5s，偏差 95s > 1500ms) -> 必须被忽略
      backend.emitPosition(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.position, const Duration(seconds: 100));

      // 保护期内收到正常邻近进度包 (100.5s，偏差 <= 1500ms) -> 允许微调推进
      backend.emitPosition(const Duration(seconds: 100, milliseconds: 500));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        player.position,
        const Duration(seconds: 100, milliseconds: 500),
      );

      // 等待超过 400ms 保护窗口期满，新位置包可正常同步
      await Future<void>.delayed(const Duration(milliseconds: 450));
      backend.emitPosition(const Duration(seconds: 110));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.position, const Duration(seconds: 110));

      // 切歌后防回跳锁必须立即清零，允许新歌 00:00 正常同步
      player.seek(const Duration(seconds: 120));
      player.next();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      backend.emitPosition(const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.position, const Duration(seconds: 1));
    });
  });

  group('4. LocalMusicService 二进制内嵌歌词、LRC 解析、占位词清洗与在线回写', () {
    test('真实二进制构造 MP3(ID3v2.3 & ID3v2.4 USLT+APIC跳过)、FLAC(VORBIS_COMMENT)、M4A(ilst ©lyr) 提取歌词与标签', () async {
      final tempDir = Directory.systemTemp.createTempSync('mellow_bin_tags_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      // 1. MP3 ID3v2.3 含超大 APIC + TIT2/TPE1/TALB + USLT
      final mp3v23 = File(p.join(tempDir.path, 'track1.mp3'))
        ..writeAsBytesSync(
          buildSyntheticMp3Bytes(
            majorVersion: 3,
            title: '内嵌晴天',
            artist: '周杰伦',
            album: '叶惠美',
            lyrics: '[00:02.00]故事的小黄花\n[00:08.50]从出生那年就飘着\n',
            descriptor: 'desc',
            includeBigApic: true,
          ),
        );
      final parsedMp3v23 = await LocalMusicService.instance.parseAudioFileAsync(mp3v23);
      expect(parsedMp3v23.title, '内嵌晴天');
      expect(parsedMp3v23.artist, '周杰伦');
      expect(parsedMp3v23.album, '叶惠美');
      expect(parsedMp3v23.lyrics.length, 2);
      expect(parsedMp3v23.lyrics[0].text, '故事的小黄花');

      // 2. MP3 ID3v2.4 含 Data Length Indicator (flags 0x01) + 纯文本无时间戳 USLT
      final mp3v24 = File(p.join(tempDir.path, 'track2.mp3'))
        ..writeAsBytesSync(
          buildSyntheticMp3Bytes(
            majorVersion: 4,
            title: '纯文本歌词歌',
            artist: '测试v24歌手',
            lyrics: '第一行无时间戳歌词\n第二行无时间戳歌词\n',
            v24DataLengthIndicator: true,
          ),
        );
      final v24Lyrics = await LocalMusicService.instance.extractLocalLyricsFromFile(mp3v24);
      expect(v24Lyrics.length, 2);
      expect(v24Lyrics[0].text, '第一行无时间戳歌词');
      expect(v24Lyrics[1].time, const Duration(seconds: 4));

      // 3. FLAC VORBIS_COMMENT LYRICS & STREAMINFO 时长
      final flacFile = File(p.join(tempDir.path, 'track3.flac'))
        ..writeAsBytesSync(
          buildSyntheticFlacBytes(
            sampleRate: 44100,
            durationSeconds: 215,
            comments: {
              'TITLE': 'FLAC海阔天空',
              'ARTIST': 'Beyond',
              'ALBUM': '乐与怒',
              'LYRICS': '[00:05.00]今天我寒夜里看雪飘过\n[00:12.00]怀着冷却了的心窝漂远方\n',
            },
          ),
        );
      final parsedFlac = await LocalMusicService.instance.parseAudioFileAsync(flacFile);
      expect(parsedFlac.title, 'FLAC海阔天空');
      expect(parsedFlac.artist, 'Beyond');
      expect(parsedFlac.album, '乐与怒');
      expect(parsedFlac.duration.inSeconds, 215);
      expect(parsedFlac.lyrics.length, 2);
      expect(parsedFlac.lyrics[1].text, '怀着冷却了的心窝漂远方');

      // 4. M4A udta -> meta -> ilst ©nam/©ART/©alb/©lyr + covr 跳过
      final m4aFile = File(p.join(tempDir.path, 'track4.m4a'))
        ..writeAsBytesSync(
          buildSyntheticM4aBytes(
            timescale: 1000,
            durationUnits: 192000,
            title: 'M4A江南',
            artist: '林俊杰',
            album: '第二天堂',
            lyrics: '[00:03.00]风到这里就是粘\n[00:09.00]粘住过客的思念\n',
            includeCovr: true,
          ),
        );
      final parsedM4a = await LocalMusicService.instance.parseAudioFileAsync(m4aFile);
      expect(parsedM4a.title, 'M4A江南');
      expect(parsedM4a.artist, '林俊杰');
      expect(parsedM4a.album, '第二天堂');
      expect(parsedM4a.duration.inSeconds, 192);
      expect(parsedM4a.lyrics.length, 2);
      expect(parsedM4a.lyrics[0].text, '风到这里就是粘');
    });

    test('大小写不敏感 .LRC 与 UTF-16LE/BOM 读取、文件名编号剥离与 1997.mp3 防误伤', () async {
      final tempDir = Directory.systemTemp.createTempSync('mellow_lrc_ci_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      // 大写 .LRC + UTF-8 BOM
      File(p.join(tempDir.path, '01. 陈奕迅 - 富士山下.mp3')).createSync();
      File(p.join(tempDir.path, '01. 陈奕迅 - 富士山下.LRC')).writeAsBytesSync([
        0xEF, 0xBB, 0xBF,
        ...utf8.encode('[00:01.00]拦路雨偏似雪花\n[00:05.00]饮泣的你冻吗\n'),
      ]);

      // 数字歌名 1997.mp3 不可误剥离为空
      final yearFile = File(p.join(tempDir.path, '1997.mp3'))..createSync();

      // UTF-16LE BOM + $title.LRC 匹配测试
      File(p.join(tempDir.path, '林俊杰 - 修炼爱情.mp3')).createSync();
      final utf16Text = '[00:02.00]修炼爱情的心酸\n[00:07.00]学会放好以前的渴望\n';
      final utf16Bytes = BytesBuilder()..add(const [0xFF, 0xFE]);
      for (final unit in utf16Text.codeUnits) {
        utf16Bytes.add([unit & 0xFF, (unit >> 8) & 0xFF]);
      }
      File(p.join(tempDir.path, '修炼爱情.LRC')).writeAsBytesSync(utf16Bytes.toBytes());

      await LocalMusicService.instance.scanDirectory(tempDir.path);
      final easonTrack = LocalMusicService.instance.localTracks.firstWhere(
        (t) => t.title == '富士山下',
      );
      expect(easonTrack.artist, '陈奕迅');
      expect(easonTrack.lyrics.length, 2);
      expect(easonTrack.lyrics[0].text, '拦路雨偏似雪花');

      final jjTrack = LocalMusicService.instance.localTracks.firstWhere(
        (t) => t.title == '修炼爱情',
      );
      expect(jjTrack.lyrics.length, 2);
      expect(jjTrack.lyrics[0].text, '修炼爱情的心酸');

      final yearTrack = LocalMusicService.instance.parseAudioFile(yearFile);
      expect(yearTrack.title, '1997');
      expect(yearTrack.artist, '本地音乐');
    });

    test('无歌词扫描返回空列表 + 冷启动自动清洗历史 2 行假占位词 + 占位歌手在线搜词容错及回写缓存', () async {
      final tempDir = Directory.systemTemp.createTempSync('mellow_no_placeholder_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final bareMp3 = File(p.join(tempDir.path, '简单爱.mp3'))..createSync();
      final parsedSync = LocalMusicService.instance.parseAudioFile(bareMp3);
      final parsedAsync = await LocalMusicService.instance.parseAudioFileAsync(bareMp3);

      expect(parsedSync.lyrics, isEmpty);
      expect(parsedAsync.lyrics, isEmpty);
      expect(
        LocalMusicService.hasLegacyPlaceholderLyrics(parsedAsync.lyrics),
        isFalse,
      );

      // 构造历史遗留 2 行假占位歌词落盘后，验证冷启动 loadFromStorage() 自动清洗
      final legacyTrack = parsedAsync.copyWith(
        lyrics: [
          LyricLine(time: Duration.zero, text: '${parsedAsync.artist} - ${parsedAsync.title}'),
          const LyricLine(
            time: Duration(seconds: 4),
            text: '本地音频文件，支持同目录同名 .lrc 歌词自动加载',
          ),
        ],
      );
      expect(LocalMusicService.hasLegacyPlaceholderLyrics(legacyTrack.lyrics), isTrue);
      await StorageService.instance.saveLocalTracks([legacyTrack]);

      LocalMusicService.instance.loadFromStorage();
      final cleaned = LocalMusicService.instance.localTracks.first;
      expect(cleaned.lyrics, isEmpty);

      // 验证 isPlaceholderArtist
      expect(LocalMusicService.isPlaceholderArtist('本地音乐'), isTrue);
      expect(LocalMusicService.isPlaceholderArtist('<unknown>'), isTrue);
      expect(LocalMusicService.isPlaceholderArtist('12345'), isTrue);
      expect(LocalMusicService.isPlaceholderArtist('周杰伦'), isFalse);

      // 验证播放无歌词占位歌手本地歌曲时，OnlineMusicService 容错匹配并持久化回写
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter(
          (_) async => _dioJsonBody({'code': 404}, statusCode: 404),
        );
      final queriesCaptured = <String>[];
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((req) async {
          if (req.url.path.contains('/search/get/web')) {
            final kw = req.url.queryParameters['s'] ?? '';
            queriesCaptured.add(kw);
            return _httpJsonResponse({
              'code': 200,
              'result': {
                'songs': [
                  {
                    'id': 555666,
                    'name': '简单爱',
                    'fee': 0,
                    'artists': [
                      {'name': '周杰伦'},
                    ],
                    'album': {'name': '范特西', 'picUrl': ''},
                    'duration': 210000,
                  },
                ],
              },
            });
          }
          if (req.url.path.contains('/song/lyric')) {
            return _httpJsonResponse({
              'code': 200,
              'lrc': {
                'lyric':
                    '[00:01.00]说不上为什么我变得很主动\n[00:06.00]若爱上一个人什么都会值得去做\n[00:12.00]我想大声宣布对你依依不舍\n',
              },
            });
          }
          return _httpJsonResponse({'code': 200, 'songs': []});
        }),
      );

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      await LocalMusicService.instance.scanDirectory(tempDir.path);
      final targetLocal = LocalMusicService.instance.localTracks.first;
      expect(targetLocal.lyrics, isEmpty);

      player.playPlaylist([targetLocal], startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 350));

      expect(queriesCaptured, isNotEmpty);
      expect(
        queriesCaptured.any((q) => q.contains('本地音乐')),
        isFalse,
        reason: '占位歌手「本地音乐」不可污染在线搜词关键字',
      );
      expect(player.currentTrack?.lyrics.length, greaterThanOrEqualTo(2));
      expect(
        LocalMusicService.instance.localTracks.first.lyrics.length,
        greaterThanOrEqualTo(2),
        reason: '在线抓取成功后必须回写 LocalMusicService 缓存',
      );

      // 模拟冷重启：LocalMusicService 重新从存储加载，已回写的在线歌词依然保留
      LocalMusicService.instance.loadFromStorage();
      expect(
        LocalMusicService.instance.localTracks.first.lyrics.length,
        greaterThanOrEqualTo(2),
      );
    });

    test('AudioPlayerService 队列快照恢复自动清洗历史 2 行假占位歌词', () async {
      SharedPreferences.setMockInitialValues({
        'mellow_audio_playback_queue': jsonEncode({
          'currentIndex': 0,
          'positionMs': 0,
          'updatedAt': DateTime.now().millisecondsSinceEpoch,
          'tracks': [
            {
              'id': 'local_legacy_q_1',
              'title': '旧快照歌',
              'artist': '本地音乐',
              'album': '本地专辑',
              'coverUrl': '',
              'durationMs': 180000,
              'source': 'local',
              'localPath': '/tmp/non_existent_legacy_song.mp3',
              'lyrics': [
                {'ms': 0, 'text': '本地音乐 - 旧快照歌'},
                {'ms': 4000, 'text': '本地音频文件，支持同目录同名 .lrc 歌词自动加载'},
              ],
            },
          ],
        }),
      });
      await StorageService.instance.init();

      final restoredPlayer = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(restoredPlayer.dispose);
      expect(restoredPlayer.playlist.length, 1);
      expect(
        LocalMusicService.hasLegacyPlaceholderLyrics(
          restoredPlayer.playlist.first.lyrics,
        ),
        isFalse,
      );
      expect(restoredPlayer.playlist.first.lyrics, isEmpty);
    });

    test('冷启动从剥离歌词队列恢复时自动按 ID 与规范化路径从 LocalMusicService/Storage 回补缓存歌词并拒绝旧占位词', () async {
      // 故意保持 LocalMusicService.instance.localTracks 为空，验证冷启动即使在内存未加载前也能由 Storage 兜底索引回补
      LocalMusicService.instance.clearLocalTracks();

      const localA = Track(
        id: 'local_hydrate_a',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'local',
        localPath: '/tmp/music/晴天.mp3',
        lyrics: [
          LyricLine(time: Duration(seconds: 1), text: '故事的小黄花'),
          LyricLine(time: Duration(seconds: 4), text: '从出生那年就飘着'),
          LyricLine(time: Duration(seconds: 10), text: '童年的荡秋千'),
        ],
      );
      const localB = Track(
        id: 'local_hydrate_b_saved',
        title: '七里香',
        artist: '周杰伦',
        album: '七里香',
        coverUrl: '',
        duration: Duration(minutes: 4),
        source: 'local',
        localPath: '/tmp/music/七里香.flac',
        lyrics: [
          LyricLine(time: Duration(seconds: 2), text: '窗外的麻雀'),
          LyricLine(time: Duration(seconds: 6), text: '在电线杆上多嘴'),
        ],
      );
      const localLegacy = Track(
        id: 'local_hydrate_legacy',
        title: '假词曲目',
        artist: '本地音乐',
        album: '本地专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'local',
        localPath: '/tmp/music/legacy.mp3',
        lyrics: [
          LyricLine(time: Duration.zero, text: '本地音乐 - 假词曲目'),
          LyricLine(
            time: Duration(seconds: 4),
            text: '本地音频文件，支持同目录同名 .lrc 歌词自动加载',
          ),
        ],
      );
      await StorageService.instance.saveLocalTracks([localA, localB, localLegacy]);

      // savePlaybackQueue 真实写入剥离歌词后的队列快照（includeLyrics: false），模拟真机强杀前磁盘状态
      await StorageService.instance.savePlaybackQueue(
        [
          localA.copyWith(lyrics: const []),
          localB.copyWith(
            id: 'local_hydrate_b_alt_id',
            localPath: '/tmp/music/sub/../七里香.flac',
            lyrics: const [],
          ),
          localLegacy.copyWith(lyrics: const []),
        ],
        currentIndex: 0,
        positionMs: 5000,
      );

      final coldPlayer = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(coldPlayer.dispose);

      expect(coldPlayer.playlist.length, 3);
      // 1. 通过 ID 命中回补并立即同步到 5 秒位置歌词行
      expect(coldPlayer.playlist[0].lyrics.length, 3);
      expect(coldPlayer.currentLyricLineListenable.value, '从出生那年就飘着');

      // 2. 通过规范化 localPath 跨 ID 兜底命中回补
      expect(coldPlayer.playlist[1].lyrics.length, 2);
      expect(coldPlayer.playlist[1].lyrics.first.text, '窗外的麻雀');

      // 3. 旧版 2 行假占位词绝不回补
      expect(coldPlayer.playlist[2].lyrics, isEmpty);

      // 4. reloadFromStorage 热回补测试：后续内存本地库写入新歌词并调用 reloadFromStorage
      final dir = Directory.systemTemp.createTempSync('mellow_reload_hydrate_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      File(p.join(dir.path, '晴天.mp3')).createSync();
      await LocalMusicService.instance.scanDirectory(dir.path);
      final scanned = LocalMusicService.instance.localTracks.first;
      expect(scanned.lyrics, isEmpty);

      coldPlayer.playPlaylist([scanned], startIndex: 0);
      await LocalMusicService.instance.updateTrackLyrics(
        scanned.id,
        const [
          LyricLine(time: Duration.zero, text: '热回补歌词第一句'),
          LyricLine(time: Duration(seconds: 3), text: '热回补歌词第二句'),
        ],
      );
      coldPlayer.reloadFromStorage();
      expect(coldPlayer.playlist.first.lyrics.length, 2);
      expect(coldPlayer.playlist.first.lyrics.first.text, '热回补歌词第一句');
    });

    test('30s 本地/短音频二段式在线歌词兜底精确匹配与正常长曲 15s 容差防误配保护', () async {
      OnlineMusicService.enableKuwoSearch = false;
      OnlineMusicService.enableKugouSearch = false;
      OnlineMusicService.customDio = Dio()
        ..httpClientAdapter = _MockDioAdapter(
          (_) async => _dioJsonBody({'code': 404}, statusCode: 404),
        );

      final fetchedLyricIds = <String>[];
      OnlineMusicService.neteaseService = NeteaseMusicService(
        client: MockClient((req) async {
          if (req.url.path.contains('/search/get/web')) {
            final kw = req.url.queryParameters['s'] ?? '';
            if (kw.contains('晴天')) {
              return _httpJsonResponse({
                'code': 200,
                'result': {
                  'songs': [
                    {
                      'id': 111001,
                      'name': '晴天的故事',
                      'fee': 0,
                      'artists': [
                        {'name': '其他歌手'},
                      ],
                      'album': {'name': '专辑A', 'picUrl': ''},
                      'duration': 269000,
                    },
                    {
                      'id': 111002,
                      'name': '晴天 (Live)',
                      'fee': 0,
                      'artists': [
                        {'name': '翻唱歌手'},
                      ],
                      'album': {'name': '专辑B', 'picUrl': ''},
                      'duration': 31000, // 虽接近 30s，但非原唱且被归为修饰版本测试精确与宽松
                    },
                    {
                      'id': 111003,
                      'name': '晴天',
                      'fee': 0,
                      'artists': [
                        {'name': '周杰伦'},
                      ],
                      'album': {'name': '叶惠美', 'picUrl': ''},
                      'duration': 269000, // 与 30s 相差 239s，仅二段式精确相等歌名兜底可命中
                    },
                  ],
                },
              });
            }
            if (kw.contains('七里香')) {
              return _httpJsonResponse({
                'code': 200,
                'result': {
                  'songs': [
                    {
                      'id': 222001,
                      'name': '七里香',
                      'fee': 0,
                      'artists': [
                        {'name': '周杰伦'},
                      ],
                      'album': {'name': '七里香', 'picUrl': ''},
                      'duration': 299000, // 与 180s 相差 119s > 15s
                    },
                  ],
                },
              });
            }
          }
          if (req.url.path.contains('/song/lyric')) {
            final id = req.url.queryParameters['id'] ?? '';
            fetchedLyricIds.add(id);
            if (id == '111003') {
              return _httpJsonResponse({
                'code': 200,
                'lrc': {
                  'lyric':
                      '[00:01.00]故事的小黄花\n[00:05.00]从出生那年就飘着\n[00:10.00]童年的荡秋千\n',
                },
              });
            }
            // 111002 模拟无词（迫使第一阶段未命中后进入二段式筛选）
            return _httpJsonResponse({'code': 200});
          }
          return _httpJsonResponse({'code': 200, 'songs': []});
        }),
      );

      // 1. 30s 短本地音频：第一阶段 15s 容差排除 269s 候选，二段式放宽时长且仅精准相等歌名 '晴天'(111003) 命中，不误取 '晴天的故事'(111001)
      final shortLocalLyrics = await OnlineMusicService.fetchTrackLyric(
        'local_short_30s',
        title: '晴天',
        artist: '本地音乐',
        expectedDuration: const Duration(seconds: 30),
        forceRefresh: true,
      );
      expect(shortLocalLyrics.length, 3);
      expect(shortLocalLyrics.first.text, '故事的小黄花');
      expect(fetchedLyricIds, isNot(contains('111001')));
      expect(fetchedLyricIds, contains('111003'));

      // 2. 正常在线长曲（非 local_ 且 expectedDuration 180s > 75s）：严守 15s 容差，不被误放宽
      fetchedLyricIds.clear();
      final longOnlineLyrics = await OnlineMusicService.fetchTrackLyric(
        'online_long_check_180s',
        title: '七里香',
        artist: '周杰伦',
        expectedDuration: const Duration(seconds: 180),
        forceRefresh: true,
      );
      expect(longOnlineLyrics, isEmpty);
      expect(fetchedLyricIds, isEmpty);
    });
  });

  group('5. 双端设置页改版、RemoteApiSettingsCard 折叠与 MobileDiscoverTab 换一批', () {
    testWidgets('RemoteApiSettingsCard(collapsible: true) 默认折叠并可点击展开完整配置', (tester) async {
      final remote = RemoteApiService.forTesting(
        driver: _InMemoryRemoteApiDriver(),
      );
      await remote.init(autoStartIfEnabled: false);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
            ChangeNotifierProvider<AudioPlayerService>(create: (_) => AudioPlayerService()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: RemoteApiSettingsCard(
                  service: remote,
                  collapsible: true,
                  initiallyExpanded: false,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 折叠态保留启停开关，隐藏日志清空按钮等深层控件
      expect(find.byKey(const Key('remote_api_enable_switch')), findsOneWidget);
      expect(find.byKey(const Key('remote_api_auth_switch')), findsNothing);

      // 点击展开按钮
      final expandBtn = find.byKey(const Key('remote_api_expand_btn'));
      expect(expandBtn, findsOneWidget);
      await tester.tap(expandBtn);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('remote_api_auth_switch')), findsOneWidget);

      // 点击收起按钮还原折叠态
      final collapseBtn = find.byKey(const Key('remote_api_collapse_btn'));
      expect(collapseBtn, findsOneWidget);
      await tester.tap(collapseBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('remote_api_auth_switch')), findsNothing);
    });

    testWidgets('DesktopSettingsView 分类胶囊切换、快捷键折叠与顶部搜索框即时过滤/清空恢复', (tester) async {
      tester.view.physicalSize = const Size(1440, 960);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DesktopSettingsView(onNavigate: (_, [__]) {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 验证搜索框与分类胶囊存在
      final searchField = find.byKey(const Key('desktop_settings_search_field'));
      expect(searchField, findsOneWidget);
      expect(find.byKey(const Key('desktop_settings_cat_全部')), findsOneWidget);
      expect(find.byKey(const Key('desktop_settings_cat_外观与主题')), findsOneWidget);
      expect(find.byKey(const Key('desktop_settings_cat_播放与音源')), findsOneWidget);
      expect(find.byKey(const Key('desktop_settings_cat_歌词与窗口')), findsOneWidget);
      expect(find.byKey(const Key('desktop_settings_cat_高级与远程 API')), findsOneWidget);
      expect(find.byKey(const Key('desktop_settings_cat_关于与更新')), findsOneWidget);

      // 切换到「关于与更新」分类，隐藏外观卡片仅呈现版本信息
      await tester.tap(find.byKey(const Key('desktop_settings_cat_关于与更新')));
      await tester.pumpAndSettle();
      expect(find.text('软件版本与在线更新'), findsOneWidget);
      expect(find.text('桌面悬浮歌词与置顶穿透'), findsNothing);

      // 切回「全部」并用搜索框过滤「托盘」
      await tester.tap(find.byKey(const Key('desktop_settings_cat_全部')));
      await tester.pumpAndSettle();
      await tester.enterText(searchField, '托盘');
      await tester.pumpAndSettle();
      expect(find.textContaining('托盘'), findsWidgets);
      expect(find.text('软件版本与在线更新'), findsNothing);

      // 搜索不存在关键字展示空态并一键清空恢复
      await tester.enterText(searchField, 'zzzz_no_setting_999');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('desktop_settings_empty_state')), findsOneWidget);
      await tester.tap(find.byKey(const Key('desktop_settings_empty_clear_btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('desktop_settings_empty_state')), findsNothing);
      expect(find.byKey(const Key('desktop_settings_appearance_card')), findsOneWidget);

      // 测试快捷键默认折叠态展开与收起
      final shortcutToggle = find.byKey(const Key('desktop_shortcuts_toggle_btn'));
      await tester.scrollUntilVisible(
        shortcutToggle,
        240,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      await tester.tap(shortcutToggle);
      await tester.pumpAndSettle();
      expect(find.text('收起'), findsOneWidget);
    });

    testWidgets('MobileProfileTab 紧凑分组 + 二级 BottomSheet 弹出与开关交互', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
          const MethodChannel('com.kline.mellow_music/android_audio'),
          (call) async => call.method == 'hasNotificationPermission',
        );
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(
            const MethodChannel('com.kline.mellow_music/android_audio'),
            null,
          );
        });

        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
        addTearDown(player.dispose);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
              ChangeNotifierProvider<AudioPlayerService>.value(value: player),
            ],
            child: const MaterialApp(
              home: Scaffold(body: MobileProfileTab()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 一级页面应有紧凑入口而非铺开完整配置
        final lyricTile = find.byKey(const Key('profile_floating_lyric_tile'));
        await tester.ensureVisible(lyricTile);
        expect(lyricTile, findsOneWidget);
        expect(find.text('悬浮歌词字号档位'), findsNothing);

        // 点击打开歌词二级 BottomSheet 并交互开关
        await tester.tap(lyricTile);
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('开启桌面悬浮歌词'), findsOneWidget);
        final lockscreenSwitch = find.byKey(const Key('profile_lockscreen_lyric_switch'));
        expect(lockscreenSwitch, findsOneWidget);
        final beforeLockscreen = DesktopFloatingLyricService.instance.lockscreenLyricEnabled;
        await tester.tap(lockscreenSwitch);
        await tester.pumpAndSettle();
        expect(
          DesktopFloatingLyricService.instance.lockscreenLyricEnabled,
          equals(!beforeLockscreen),
        );

        // 关闭当前 BottomSheet
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        // 滚动点击远程控制 API 入口打开二级 BottomSheet
        final remoteTile = find.byKey(const Key('profile_remote_api_tile'));
        await tester.ensureVisible(remoteTile);
        expect(remoteTile, findsOneWidget);
        await tester.tap(remoteTile);
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.byKey(const Key('remote_api_settings_card')), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('MobileDiscoverTab 接入每日推荐与甄选歌单换一批按钮与刷新', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: MobileDiscoverTab(
                onNavigatePage: (_, [__]) {},
                onOpenSearch: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final dailyRefreshBtn = find.byKey(const Key('discover_daily_refresh_btn'));
      expect(dailyRefreshBtn, findsOneWidget);
      await tester.tap(dailyRefreshBtn);
      await tester.pumpAndSettle();

      final playlistRefreshBtn = find.byKey(const Key('discover_playlist_refresh_btn'));
      await tester.ensureVisible(playlistRefreshBtn);
      expect(playlistRefreshBtn, findsOneWidget);
      await tester.tap(playlistRefreshBtn);
      await tester.pumpAndSettle();

      expect(DailyRecommendService.instance.curatedPlaylists, isNotEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AcousticMeshGlow 320x180 低分画布与 DesktopFullscreenLyricsView 非跨行进度更新 0 重建', (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      const lyricTrack = Track(
        id: 'fs_perf_track_1',
        title: '巨幕性能验证曲',
        artist: '声学测试歌手',
        album: '声学专辑',
        coverUrl: '',
        duration: Duration(minutes: 3),
        source: 'offline',
        audioUrl: 'https://music.126.net/mock/fs_perf.mp3',
        lyrics: [
          LyricLine(time: Duration.zero, text: '第一行歌词 · 稳态测试中'),
          LyricLine(time: Duration(seconds: 15), text: '第二行歌词 · 跨行切换高亮'),
          LyricLine(time: Duration(seconds: 30), text: '第三行歌词 · 结尾余韵'),
        ],
      );
      player.playPlaylist([lyricTrack], startIndex: 0);
      await tester.pump(const Duration(milliseconds: 50));

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DesktopFullscreenLyricsView(onClose: () {}),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 80));

      // 1. 验证 AcousticMeshGlow 采用固定 320x180 低分辨率离屏画布 + FittedBox(BoxFit.fill)
      final glowSizedBoxFinder = find.descendant(
        of: find.byType(AcousticMeshGlow),
        matching: find.byWidgetPredicate(
          (w) => w is SizedBox && w.width == 320 && w.height == 180,
        ),
      );
      expect(glowSizedBoxFinder, findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AcousticMeshGlow),
          matching: find.byType(FittedBox),
        ),
        findsOneWidget,
      );

      // 2. 同句内高频推进播放进度 (2s -> 5s -> 10s，均处于第 0 行 [0s..15s) 区间)
      final firstLineBefore = tester.widget<Text>(find.text('第一行歌词 · 稳态测试中'));
      backend.emitPosition(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 50));
      backend.emitPosition(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 50));
      backend.emitPosition(const Duration(seconds: 10));
      await tester.pump(const Duration(milliseconds: 50));

      // 进度条已更新到 00:10，而歌词列表非跨行零重建（同一 Text 实例引用未变）
      expect(find.text('00:10'), findsOneWidget);
      final firstLineAfter = tester.widget<Text>(find.text('第一行歌词 · 稳态测试中'));
      expect(
        identical(firstLineBefore, firstLineAfter),
        isTrue,
        reason: '同一句歌词内 10Hz 进度跳变不得触发 _FullscreenLyricList rebuild',
      );

      // 3. 跨越至第 1 行 (16s >= 15s)：触发一次重建切换高亮行
      backend.emitPosition(const Duration(seconds: 16));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('00:16'), findsOneWidget);
      final firstLineCrossed = tester.widget<Text>(find.text('第一行歌词 · 稳态测试中'));
      expect(
        identical(firstLineBefore, firstLineCrossed),
        isFalse,
        reason: '跨行切换活跃歌词时应精准重建更新高亮状态',
      );

      // 4. 验证黑胶唱盘 RepaintBoundary 贴合在 Transform 内部静态大碟上（不反包 AnimatedBuilder 外层）
      final innerVinylBoundary = find.descendant(
        of: find.byType(Transform),
        matching: find.byType(RepaintBoundary),
      );
      expect(innerVinylBoundary, findsWidgets);

      // 5. 暂停态停帧安全校验
      player.pause();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
    });
  });
}
