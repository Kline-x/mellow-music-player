import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/lx_js_bridge.dart';
import 'package:mellow_music/core/sources/lx_script_runner.dart';
import 'package:mellow_music/core/sources/lx_script_sandbox.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';

/// 构造包含完整 STREAMINFO 元数据块的 FLAC 首包字节，用于验证真实采样率与位深探测
List<int> _buildFlacStreamInfoBytes({
  required int sampleRate,
  required int bitsPerSample,
  int channels = 2,
}) {
  final bytes = List<int>.filled(42, 0);
  // 'fLaC'
  bytes[0] = 0x66;
  bytes[1] = 0x4C;
  bytes[2] = 0x61;
  bytes[3] = 0x43;
  // Last metadata block flag (0x80) + block type 0 (STREAMINFO) -> (bytes[4] & 0x7F) == 0
  bytes[4] = 0x80;
  // Length of STREAMINFO = 34 bytes
  bytes[5] = 0x00;
  bytes[6] = 0x00;
  bytes[7] = 0x22;
  // bytes[18..21]: 20-bit sampleRate | 3-bit (channels-1) | 5-bit (bps-1) | upper 4-bit totalSamples
  final bpsField = (bitsPerSample - 1) & 0x1F;
  final chField = (channels - 1) & 0x07;
  bytes[18] = (sampleRate >> 12) & 0xFF;
  bytes[19] = (sampleRate >> 4) & 0xFF;
  bytes[20] = ((sampleRate & 0x0F) << 4) | (chField << 1) | ((bpsField >> 4) & 0x01);
  bytes[21] = ((bpsField & 0x0F) << 4);
  return bytes;
}

/// 构造包含连续两帧合法 MPEG-1 Layer III 帧头的数据流
List<int> _buildValidTwoFrameMp3Bytes({required bool highBitrate320k}) {
  // MPEG-1 (version=3 -> bits 11), Layer III (layer=1 -> bits 01) => second byte 0xFB
  // sampleRateIdx=0 (44100Hz), padding=0
  // bitrateIdx: 14 (0xE -> 320kbps, frameLen = 144*320000/44100 = 1044)
  //             9  (0x9 -> 128kbps, frameLen = 144*128000/44100 = 417)
  final bitrateNibble = highBitrate320k ? 0xE0 : 0x90;
  final frameLen = highBitrate320k ? 1044 : 417;
  final bytes = List<int>.filled(frameLen + 16, 0x55);
  // Frame 1 at offset 0
  bytes[0] = 0xFF;
  bytes[1] = 0xFB;
  bytes[2] = bitrateNibble;
  bytes[3] = 0x00;
  // Frame 2 at offset frameLen
  bytes[frameLen] = 0xFF;
  bytes[frameLen + 1] = 0xFB;
  bytes[frameLen + 2] = bitrateNibble;
  bytes[frameLen + 3] = 0x00;
  return bytes;
}

/// 构造包含连续两帧合法 ADTS AAC 帧头的数据流（支持 MPEG-4 0xF1 与 MPEG-2 0xF9）
List<int> _buildValidTwoFrameAdtsAacBytes({bool mpeg2 = false}) {
  const frameLen = 128;
  final b1 = mpeg2 ? 0xF9 : 0xF1; // 0xFFF sync, layer=00, protection_absent=1
  // profile=1 (AAC-LC), samplingFreqIdx=4 (44100Hz), channelConfig=2
  const b2 = 0x50;
  const b3 = 0x80 | ((frameLen >> 11) & 0x03);
  const b4 = (frameLen >> 3) & 0xFF;
  const b5 = ((frameLen & 0x07) << 5) | 0x1F;
  const b6 = 0xFC;

  final bytes = List<int>.filled(frameLen + 16, 0x33);
  bytes[0] = 0xFF;
  bytes[1] = b1;
  bytes[2] = b2;
  bytes[3] = b3;
  bytes[4] = b4;
  bytes[5] = b5;
  bytes[6] = b6;

  bytes[frameLen] = 0xFF;
  bytes[frameLen + 1] = b1;
  bytes[frameLen + 2] = b2;
  bytes[frameLen + 3] = b3;
  bytes[frameLen + 4] = b4;
  bytes[frameLen + 5] = b5;
  bytes[frameLen + 6] = b6;
  return bytes;
}

class _CapturingQualityBridge implements LxJsBridge {
  final List<Map<String, dynamic>> invokedInfos = [];
  final Map<String, LxSandboxSourceDeclaration> declarations;

  _CapturingQualityBridge(this.declarations);

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    return LxSandboxLoadResult(ok: true, sources: declarations);
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) async {
    invokedInfos.add({
      'sourceId': sourceId,
      'source': source,
      'action': action,
      'info': Map<String, dynamic>.from(info),
    });
    return const LxSandboxActionResult(
      ok: true,
      data: 'https://cdn.example.com/audio/stream.flac',
    );
  }

  @override
  Future<void> disposeScript(String sourceId) async {}

  @override
  Future<void> disposeAll() async {}
}

class _SeekTrackingBackend extends InMemoryAudioPlayerBackend {
  final List<({String uri, Duration seekTarget, bool pausedAfter})> playEvents = [];
  int playCallCount = 0;

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    playCallCount++;
    await super.play(uri, headers: headers);
  }
}

class _MockDioAdapter implements HttpClientAdapter {
  final Future<ResponseBody> Function(RequestOptions options) handler;
  _MockDioAdapter(this.handler);

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NeteaseMusicService prevNetease;
  late ItunesMusicService prevItunes;
  late bool prevKuwo;
  late bool prevKugou;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;
    prevKugou = OnlineMusicService.enableKugouSearch;

    OnlineMusicService.clearUrlCache();
    OnlineMusicService.customDio = null;
    OnlineMusicService.enableKuwoSearch = true;
    OnlineMusicService.enableKugouSearch = true;
    OnlineMusicService.neteaseService = NeteaseMusicService(
      client: MockClient((_) async => http.Response('{"code":200,"data":[],"result":{"songs":[]}}', 200)),
    );
    OnlineMusicService.itunesService = ItunesMusicService(
      client: MockClient((_) async => http.Response('{"results":[]}', 200)),
    );
    LxSourceEngine.instance.setPreferredQuality(AudioQuality.flac);
  });

  tearDown(() async {
    OnlineMusicService.customDio = null;
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.enableKugouSearch = prevKugou;
    OnlineMusicService.clearUrlCache();
    LxJsBridge.setMockInstance(null);
  });

  group('1. OnlineMusicService 首包魔数门禁与容器位深探测测试', () {
    test('精确放行 fLaC (区分 24-bit Hi-Res 与 16-bit 44.1kHz), ID3, ftyp 与有效双帧 MPEG 同步头', () {
      // 1) 24-bit 96kHz FLAC
      final flac24_96 = _buildFlacStreamInfoBytes(
        sampleRate: 96000,
        bitsPerSample: 24,
      );
      final resFlac24 = OnlineMusicService.inspectAudioMagicBytes(flac24_96);
      expect(resFlac24.isValid, isTrue);
      expect(resFlac24.detectedQuality, equals(AudioQuality.flac24bit));

      // 2) 24-bit 48kHz FLAC
      final flac24_48 = _buildFlacStreamInfoBytes(
        sampleRate: 48000,
        bitsPerSample: 24,
      );
      final resFlac24_48 = OnlineMusicService.inspectAudioMagicBytes(flac24_48);
      expect(resFlac24_48.isValid, isTrue);
      expect(resFlac24_48.detectedQuality, equals(AudioQuality.flac24bit));

      // 3) 16-bit 44.1kHz FLAC
      final flac16_44 = _buildFlacStreamInfoBytes(
        sampleRate: 44100,
        bitsPerSample: 16,
      );
      final resFlac16 = OnlineMusicService.inspectAudioMagicBytes(flac16_44);
      expect(resFlac16.isValid, isTrue);
      expect(resFlac16.detectedQuality, equals(AudioQuality.flac));

      // 4) ID3v2 MP3
      final id3Bytes = <int>[0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10];
      final resId3Default = OnlineMusicService.inspectAudioMagicBytes(id3Bytes);
      expect(resId3Default.isValid, isTrue);
      expect(resId3Default.detectedQuality, equals(AudioQuality.k320k));
      final resId3_128 = OnlineMusicService.inspectAudioMagicBytes(
        id3Bytes,
        fallbackQuality: AudioQuality.k128k,
      );
      expect(resId3_128.isValid, isTrue);
      expect(resId3_128.detectedQuality, equals(AudioQuality.k128k));

      // 5) ISO BMFF ftyp (M4A)
      final m4aBytes = <int>[
        0x00, 0x00, 0x00, 0x20,
        0x66, 0x74, 0x79, 0x70, // 'ftyp'
        0x4D, 0x34, 0x41, 0x20, // 'M4A '
        0x00, 0x00, 0x00, 0x00,
      ];
      final resM4a = OnlineMusicService.inspectAudioMagicBytes(m4aBytes);
      expect(resM4a.isValid, isTrue);

      // 6) 有效裸 MPEG 同步帧 (320K 与 128K)
      final mp3_320 = _buildValidTwoFrameMp3Bytes(highBitrate320k: true);
      final resMp3_320 = OnlineMusicService.inspectAudioMagicBytes(mp3_320);
      expect(resMp3_320.isValid, isTrue);
      expect(resMp3_320.detectedQuality, equals(AudioQuality.k320k));

      final mp3_128 = _buildValidTwoFrameMp3Bytes(highBitrate320k: false);
      final resMp3_128 = OnlineMusicService.inspectAudioMagicBytes(mp3_128);
      expect(resMp3_128.isValid, isTrue);
      expect(resMp3_128.detectedQuality, equals(AudioQuality.k128k));

      // 7) 裸 ADTS AAC 流（0xFF 0xF1 与 0xFF 0xF9 连续双帧同步）
      final aacMpeg4 = _buildValidTwoFrameAdtsAacBytes(mpeg2: false);
      final resAacMpeg4 = OnlineMusicService.inspectAudioMagicBytes(aacMpeg4);
      expect(resAacMpeg4.isValid, isTrue);

      final aacMpeg2 = _buildValidTwoFrameAdtsAacBytes(mpeg2: true);
      final resAacMpeg2 = OnlineMusicService.inspectAudioMagicBytes(aacMpeg2);
      expect(resAacMpeg2.isValid, isTrue);
    });

    test('精确拦截非法 layer == 0 伪头（保留采样率索引 / 长度非法 / 续帧不同步）', () {
      // 1) sampling_frequency_index == 15 (非法保留值)
      final badFreq = List<int>.filled(160, 0x22);
      badFreq[0] = 0xFF;
      badFreq[1] = 0xF1;
      badFreq[2] = 0x7C; // (1<<6) | (15<<2) -> samplingFreqIdx = 15
      badFreq[3] = 0x80;
      badFreq[4] = 0x10;
      badFreq[5] = 0x1F;
      badFreq[6] = 0xFC;
      expect(OnlineMusicService.inspectAudioMagicBytes(badFreq).isValid, isFalse);

      // 2) frameLen < 7 (0xFF 0xF1 合法同步头特征，但声明帧长为 4 字节)
      final tooShortLen = List<int>.filled(32, 0x22);
      tooShortLen[0] = 0xFF;
      tooShortLen[1] = 0xF1;
      tooShortLen[2] = 0x50;
      tooShortLen[3] = 0x80;
      tooShortLen[4] = 0x00;
      tooShortLen[5] = 0x9F; // frameLen = 4
      tooShortLen[6] = 0xFC;
      expect(OnlineMusicService.inspectAudioMagicBytes(tooShortLen).isValid, isFalse);

      // 3) 首帧看似合法但后续 offset = 128 处不是合法续帧同步头（高熵碰撞伪造）
      final fakeBrokenSync = _buildValidTwoFrameAdtsAacBytes(mpeg2: false);
      fakeBrokenSync[128] = 0x12;
      fakeBrokenSync[129] = 0x34;
      expect(OnlineMusicService.inspectAudioMagicBytes(fakeBrokenSync).isValid, isFalse);
    });

    test('精确拦截 yeelion-kuwo, qmc 加密魔数, HTML <!DOCTYPE html>, 错误 JSON 与高熵假 MP3 密文', () {
      // 1) yeelion-kuwo / kwm
      final kwm = utf8.encode('yeelion-kuwo-tme-encrypted-payload-0123456789');
      expect(OnlineMusicService.inspectAudioMagicBytes(kwm).isValid, isFalse);

      // 2) qmc / mflac / ncm
      final qmc = utf8.encode('qmcflac-encrypted-stream-header-0000');
      expect(OnlineMusicService.inspectAudioMagicBytes(qmc).isValid, isFalse);
      final mflac = utf8.encode('mflac-encrypted-stream-header-0000');
      expect(OnlineMusicService.inspectAudioMagicBytes(mflac).isValid, isFalse);
      final ncm = utf8.encode('CTENFDAM\x00\x00\x00\x01');
      expect(OnlineMusicService.inspectAudioMagicBytes(ncm).isValid, isFalse);

      // 3) HTML <!DOCTYPE html> (含前导 BOM/空白与错误 Content-Type)
      final htmlDoc = utf8.encode('\uFEFF  <!DOCTYPE html><html><body>403 Forbidden</body></html>');
      expect(OnlineMusicService.inspectAudioMagicBytes(htmlDoc).isValid, isFalse);
      expect(
        OnlineMusicService.inspectAudioMagicBytes(
          [0x49, 0x44, 0x33, 0x03],
          contentType: 'text/html; charset=utf-8',
        ).isValid,
        isFalse,
      );

      // 4) 错误 JSON
      final errJson = utf8.encode('{"code":403,"message":"vip required"}');
      expect(OnlineMusicService.inspectAudioMagicBytes(errJson).isValid, isFalse);

      // 5) 随机高熵假 MP3 密文（避开合法帧头并验证即使带单字节 0xFF 偶发碰撞也无法伪造连续有效帧）
      final rng = math.Random(20261206);
      final fakeCipher = List<int>.generate(2048, (i) {
        final v = rng.nextInt(256);
        // 避免前 32 字节碰巧随机出连续 0xFF 0xE0 同步序列
        if (i < 36 && v == 0xFF) return 0xFE;
        return v;
      });
      // 确保开头也不是文本或已知头
      fakeCipher[0] = 0x7A;
      fakeCipher[1] = 0x91;
      fakeCipher[2] = 0xC3;
      fakeCipher[3] = 0x2D;
      expect(OnlineMusicService.inspectAudioMagicBytes(fakeCipher).isValid, isFalse);
    });

    test('probeAudioStreamMagic 配合 MockClient 在线探针拦截毒流、放行真实 24bit FLAC 并回传 302 展开后的 resolvedUrl', () async {
      final htmlClient = MockClient.streaming((request, bodyStream) async {
        final payload = utf8.encode('<!DOCTYPE html><html><body>Access Denied</body></html>');
        return http.StreamedResponse(
          Stream.value(payload),
          200,
          headers: {'content-type': 'text/html'},
        );
      });
      final htmlProbe = await OnlineMusicService.probeAudioStreamMagic(
        'https://cdn.example.com/fake_audio.mp3',
        customClient: htmlClient,
      );
      expect(htmlProbe.isValid, isFalse);
      expect(htmlProbe.resolvedUrl, isNull);

      final redirectClient = MockClient.streaming((request, bodyStream) async {
        if (request.url.host == 'gate.example.com') {
          return http.StreamedResponse(
            const Stream<List<int>>.empty(),
            302,
            headers: {
              'location': 'https://cdn.example.com/final_one_time_token.flac?sig=abc123',
            },
          );
        }
        final payload = _buildFlacStreamInfoBytes(
          sampleRate: 96000,
          bitsPerSample: 24,
        );
        return http.StreamedResponse(
          Stream.value(payload),
          206,
          headers: {'content-type': 'audio/flac'},
        );
      });
      final flacProbe = await OnlineMusicService.probeAudioStreamMagic(
        'https://gate.example.com/redirect_audio.flac',
        customClient: redirectClient,
      );
      expect(flacProbe.isValid, isTrue);
      expect(flacProbe.detectedQuality, equals(AudioQuality.flac24bit));
      expect(
        flacProbe.resolvedUrl,
        equals('https://cdn.example.com/final_one_time_token.flac?sig=abc123'),
      );
    });
  });

  group('2. 沙箱原始音质别名保留与 inferQualityFromUrl 保留 24bit 测试', () {
    test('LxSandboxSourceDeclaration 保留 hires -> flac24bit 原始 token 并原样回传给 invokeAction', () async {
      final declHires = LxSandboxSourceDeclaration.fromMap('wy', {
        'name': '网易云',
        'type': 'music',
        'actions': ['musicUrl'],
        'qualitys': ['128k', '320k', 'flac', 'hires'],
      });
      expect(declHires.qualities, contains(AudioQuality.flac24bit));
      expect(declHires.rawQualityTokens[AudioQuality.flac24bit], equals('hires'));

      // 同时存在 hires 与 flac24bit 时优先保留标准键名 flac24bit
      final declBoth = LxSandboxSourceDeclaration.fromMap('tx', {
        'actions': ['musicUrl'],
        'qualitys': ['hires', 'flac24bit'],
      });
      expect(declBoth.rawQualityTokens[AudioQuality.flac24bit], equals('flac24bit'));

      // 严格白名单校验：严禁将 atmos/atmos_plus/spatial/sky/jyeffect 等多声道特效误归为 k128k，
      // 正确映射 master/jymaster 为 flac24bit 并按优先级保留 rawQualityTokens
      final declStrict = LxSandboxSourceDeclaration.fromMap('wy', {
        'actions': ['musicUrl'],
        'qualitys': [
          'atmos',
          'atmos_plus',
          'spatial',
          'sky',
          'jyeffect',
          'unknown_token',
          '192k',
          'ape',
          'sq',
          'jymaster',
          'master',
        ],
      });
      expect(declStrict.qualities, equals([AudioQuality.k320k, AudioQuality.flac, AudioQuality.flac24bit]));
      expect(declStrict.qualities.contains(AudioQuality.k128k), isFalse);
      expect(declStrict.rawQualityTokens[AudioQuality.k320k], equals('192k'));
      expect(declStrict.rawQualityTokens[AudioQuality.flac], equals('sq'));
      expect(declStrict.rawQualityTokens[AudioQuality.flac24bit], equals('master'));

      final declPriority = LxSandboxSourceDeclaration.fromMap('kg', {
        'actions': ['musicUrl'],
        'qualitys': [
          '192k',
          '320k',
          'ape',
          'sq',
          'lossless',
          'flac',
          'jymaster',
          'master',
          '24bit',
          'hi-res',
          'hires',
          'flac24bit',
        ],
      });
      expect(declPriority.rawQualityTokens[AudioQuality.k320k], equals('320k'));
      expect(declPriority.rawQualityTokens[AudioQuality.flac], equals('flac'));
      expect(declPriority.rawQualityTokens[AudioQuality.flac24bit], equals('flac24bit'));

      final declEffectsOnly = LxSandboxSourceDeclaration.fromMap('mg', {
        'actions': ['musicUrl'],
        'qualitys': ['atmos', 'spatial'],
      });
      expect(declEffectsOnly.rawQualityTokens, isEmpty);

      final bridge = _CapturingQualityBridge({'wy': declHires});
      final runner = LxScriptRunner(bridge: bridge);
      addTearDown(runner.dispose);

      const song = LxSongInfo(
        id: 'wy_123456',
        songMid: '123456',
        title: '母带测试曲',
        artist: '歌手',
        album: '专辑',
        source: 'wy',
        duration: Duration(minutes: 4),
      );

      final audio = await runner.resolveSandboxMusicUrl(
        sourceId: 'lx_xinghai',
        song: song,
        quality: AudioQuality.flac24bit,
        declaredSources: {'wy': declHires},
      );

      expect(audio, isNotNull);
      expect(bridge.invokedInfos, hasLength(1));
      final sentInfo = bridge.invokedInfos.first['info'] as Map<String, dynamic>;
      expect(sentInfo['type'], equals('hires'));
    });

    test('inferQualityFromUrl 保留 24bit 而不误降级，且对明确 .mp3 严格封顶 320K', () {
      expect(
        OnlineMusicService.inferQualityFromUrl(
          'https://cdn.music.com/track/9988.flac?token=abc',
          fallback: AudioQuality.flac24bit,
        ),
        equals(AudioQuality.flac24bit),
      );
      expect(
        OnlineMusicService.inferQualityFromUrl(
          'https://cdn.music.com/track/9988_16bit.flac',
          fallback: AudioQuality.flac24bit,
        ),
        equals(AudioQuality.flac),
      );
      expect(
        OnlineMusicService.inferQualityFromUrl(
          'https://cdn.music.com/track/9988.mp3',
          fallback: AudioQuality.flac24bit,
        ),
        equals(AudioQuality.k320k),
      );
    });
  });

  group('3. AudioPlayerService.actualQualityLabel 实时同步与 applyPreferredQuality 无缝切流测试', () {
    test('未起播时 actualQualityLabel 实时跟随 preferredQuality（不再卡死 128K）', () {
      final backend = InMemoryAudioPlayerBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      LxSourceEngine.instance.setPreferredQuality(AudioQuality.flac24bit);
      expect(player.actualQualityLabel, equals('Hi-Res · 24bit'));

      LxSourceEngine.instance.setPreferredQuality(AudioQuality.flac);
      expect(player.actualQualityLabel, equals('SQ · FLAC'));

      LxSourceEngine.instance.setPreferredQuality(AudioQuality.k320k);
      expect(player.actualQualityLabel, equals('HQ · 320K'));

      LxSourceEngine.instance.setPreferredQuality(AudioQuality.k128k);
      expect(player.actualQualityLabel, equals('标准 · 128K'));

      // 即使加载了一首待播在线曲目但 audioUrl 为空且未起播，仍应实时反映首选音质
      player.appendPlaylist(const [
        Track(
          id: 'wy_pending_01',
          title: '待播曲目',
          artist: '测试歌手',
          album: '专辑',
          duration: Duration(minutes: 4),
          coverUrl: '',
          audioUrl: '',
          source: 'wy',
        ),
      ]);
      LxSourceEngine.instance.setPreferredQuality(AudioQuality.flac24bit);
      expect(player.actualQualityLabel, equals('Hi-Res · 24bit'));
    });

    test('applyPreferredQuality 修改音质后立即清空 URL 缓存，并在在线播放/暂停态按新音质无缝重解析切流保留进度', () async {
      // 1) 通过 Dio 适配器计数验证 _streamCache 确实被 applyPreferredQuality 清空
      int kuwoApiHits = 0;
      final dio = Dio();
      dio.httpClientAdapter = _MockDioAdapter((options) async {
        if (options.uri.host == 'mobi.kuwo.cn' && options.uri.path == '/mobi.s') {
          kuwoApiHits++;
          final br = options.uri.queryParameters['br'] ?? '';
          return ResponseBody.fromString(
            jsonEncode({
              'code': 200,
              'data': {
                'bitrate': br == '128kmp3' ? 128 : 2000,
                'duration': 240,
                'format': br == '128kmp3' ? 'mp3' : 'flac',
                'url': 'https://cdn.example.com/kuwo_${br}_$kuwoApiHits.${br == '128kmp3' ? 'mp3' : 'flac'}',
              },
            }),
            200,
            headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType],
            },
          );
        }
        return ResponseBody.fromString('not found', 404);
      });
      OnlineMusicService.customDio = dio;

      const cacheProbeTrack = Track(
        id: 'kw_999001',
        title: '缓存清理测试曲',
        artist: '歌手A',
        album: '专辑A',
        duration: Duration(minutes: 4),
        coverUrl: '',
        audioUrl: '',
        source: 'kw',
      );
      LxSourceEngine.instance.setPreferredQuality(AudioQuality.k128k);
      final firstResolve = await OnlineMusicService.resolveAudioStream(cacheProbeTrack);
      expect(firstResolve, isNotNull);
      expect(kuwoApiHits, equals(1));

      // 第二次未清缓存时命中 _streamCache，不再发请求
      final cachedResolve = await OnlineMusicService.resolveAudioStream(cacheProbeTrack);
      expect(cachedResolve?.url, equals(firstResolve!.url));
      expect(kuwoApiHits, equals(1));

      // 2) 创建播放器测试播放中与暂停中调用 applyPreferredQuality
      final backend = _SeekTrackingBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final resolveCalls = <({AudioQuality quality, bool forceRefresh, String? inputUrl})>[];
      player.streamResolverOverride = (
        track, {
        bool forceRefresh = false,
        cancelToken,
        Set<String>? excludedSources,
      }) async {
        final q = LxSourceEngine.instance.preferredQuality;
        resolveCalls.add((
          quality: q,
          forceRefresh: forceRefresh,
          inputUrl: track.audioUrl,
        ));
        return ResolvedAudioStream(
          url: 'https://cdn.example.com/stream_${q.value}_${resolveCalls.length}.flac',
          actualSource: 'lx_xinghai',
          actualQuality: q,
          isPreview: false,
        );
      };

      const onlineTrack = Track(
        id: 'wy_online_sync_01',
        title: '晴天',
        artist: '周杰伦',
        album: '叶惠美',
        duration: Duration(minutes: 4, seconds: 29),
        coverUrl: '',
        audioUrl: '',
        source: 'wy',
      );

      player.playTrack(onlineTrack);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(player.isPlaying, isTrue);
      expect(player.actualQualityLabel, equals('标准 · 128K'));

      // 模拟播放到 42 秒
      player.seek(const Duration(seconds: 42));
      expect(player.position, equals(const Duration(seconds: 42)));

      // 在播放中切换至 Hi-Res 24bit：
      // 期望：清空缓存、forceRefresh=true 重解析（清理旧 audioUrl）、保留 42 秒进度、维持播放态、更新标签为 Hi-Res · 24bit
      final switchedPlaying = await player.applyPreferredQuality(AudioQuality.flac24bit);
      expect(switchedPlaying, isTrue);
      expect(LxSourceEngine.instance.preferredQuality, equals(AudioQuality.flac24bit));
      expect(player.actualQualityLabel, equals('Hi-Res · 24bit'));
      expect(player.isPlaying, isTrue);
      expect(player.position, equals(const Duration(seconds: 42)));
      expect(backend.lastPlayedUri, contains('flac24bit'));
      expect(resolveCalls.last.quality, equals(AudioQuality.flac24bit));
      expect(resolveCalls.last.forceRefresh, isTrue);
      expect(resolveCalls.last.inputUrl, isEmpty);

      // 印证先前的 k128k _streamCache 确实已被 applyPreferredQuality 清空：
      LxSourceEngine.instance.setPreferredQuality(AudioQuality.k128k);
      await OnlineMusicService.resolveAudioStream(cacheProbeTrack);
      expect(kuwoApiHits, equals(2));

      // 3) 暂停已装载态切换至 320K：维持暂停态、保留进度、更新音质标签
      player.pause();
      player.seek(const Duration(seconds: 88));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(player.isPlaying, isFalse);

      final switchedPaused = await player.applyPreferredQuality(AudioQuality.k320k);
      expect(switchedPaused, isTrue);
      expect(player.isPlaying, isFalse);
      expect(player.position, equals(const Duration(seconds: 88)));
      expect(player.actualQualityLabel, equals('HQ · 320K'));
      expect(backend.lastPlayedUri, contains('320k'));
    });

    test('切换首选音质清空播放队列其余曲目旧缓存 audioUrl，切下一首不会短路复用旧低音质流', () async {
      final backend = _SeekTrackingBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      final resolverEvents = <({String trackId, String? inputUrl, AudioQuality quality})>[];
      player.streamResolverOverride = (
        track, {
        bool forceRefresh = false,
        cancelToken,
        Set<String>? excludedSources,
      }) async {
        final q = LxSourceEngine.instance.preferredQuality;
        resolverEvents.add((
          trackId: track.id,
          inputUrl: track.audioUrl,
          quality: q,
        ));
        return ResolvedAudioStream(
          url: 'https://cdn.example.com/${track.id}_${q.value}.flac',
          actualSource: 'lx_xinghai',
          actualQuality: q,
        );
      };

      const tracks = [
        Track(
          id: 'q_song_1',
          title: '队列第一首',
          artist: '歌手1',
          album: '专辑1',
          duration: Duration(minutes: 3),
          coverUrl: '',
          audioUrl: 'https://old.example.com/song1_128k.mp3',
          source: 'wy',
        ),
        Track(
          id: 'q_song_2',
          title: '队列第二首',
          artist: '歌手2',
          album: '专辑2',
          duration: Duration(minutes: 4),
          coverUrl: '',
          audioUrl: 'https://old.example.com/song2_128k.mp3',
          source: 'wy',
        ),
        Track(
          id: 'q_song_3',
          title: '队列第三首',
          artist: '歌手3',
          album: '专辑3',
          duration: Duration(minutes: 4),
          coverUrl: '',
          audioUrl: 'https://old.example.com/song3_128k.mp3',
          source: 'wy',
        ),
      ];

      // 场景 A：未起播状态下切换音质 -> 全队列旧 audioUrl 均清空
      player.appendPlaylist(tracks);
      await player.applyPreferredQuality(AudioQuality.flac);
      expect(player.playlist.every((t) => (t.audioUrl ?? '').isEmpty), isTrue);

      // 场景 B：正在播放第 0 首（带旧链/重新解析后）时切换首选音质至 Hi-Res -> 其余曲目旧 audioUrl 必须全部清空
      player.playPlaylist(tracks, startIndex: 0);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(player.playlist[1].audioUrl, equals('https://old.example.com/song2_128k.mp3'));
      expect(player.playlist[2].audioUrl, equals('https://old.example.com/song3_128k.mp3'));

      await player.applyPreferredQuality(AudioQuality.flac24bit);
      expect(player.playlist[1].audioUrl, isEmpty);
      expect(player.playlist[2].audioUrl, isEmpty);

      // 切到下一首第 1 首，必须触发重解析按 flac24bit 解析而绝不短路播放 song2_128k.mp3
      resolverEvents.clear();
      player.next();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(resolverEvents.any((e) => e.trackId == 'q_song_2'), isTrue);
      expect(
        resolverEvents.firstWhere((e) => e.trackId == 'q_song_2').inputUrl,
        isEmpty,
      );
      expect(
        resolverEvents.firstWhere((e) => e.trackId == 'q_song_2').quality,
        equals(AudioQuality.flac24bit),
      );
      expect(backend.lastPlayedUri, contains('q_song_2_flac24bit.flac'));
    });

    test('播放完整版在线曲目期间 applyPreferredQuality 仅命中 30s 试听保底流时严禁降级覆盖完整音轨', () async {
      final backend = _SeekTrackingBackend();
      final player = AudioPlayerService(backend: backend);
      addTearDown(player.dispose);

      var returnPreviewMode = false;
      var previewUrlToReturn = 'https://cdn.example.com/preview_30s.m4a';
      player.streamResolverOverride = (
        track, {
        bool forceRefresh = false,
        cancelToken,
        Set<String>? excludedSources,
      }) async {
        if (!returnPreviewMode) {
          return const ResolvedAudioStream(
            url: 'https://cdn.example.com/full_master_track_320k.mp3',
            actualSource: 'lx_xinghai',
            actualQuality: AudioQuality.k320k,
            isPreview: false,
          );
        }
        return ResolvedAudioStream(
          url: previewUrlToReturn,
          actualSource: 'itunes-preview',
          actualQuality: AudioQuality.k320k,
          isPreview: previewUrlToReturn.contains('preview_30s'),
          trialDuration: const Duration(seconds: 30),
        );
      };

      LxSourceEngine.instance.setPreferredQuality(AudioQuality.k320k);
      const fullOnlineTrack = Track(
        id: 'wy_full_9001',
        title: '完整版长曲',
        artist: '周杰伦',
        album: '专辑',
        duration: Duration(minutes: 4, seconds: 30),
        coverUrl: '',
        audioUrl: '',
        source: 'wy',
        isPreview: false,
      );

      player.playTrack(fullOnlineTrack);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(player.isPlaying, isTrue);
      expect(player.currentTrack?.isPreview, isFalse);
      expect(backend.lastPlayedUri, equals('https://cdn.example.com/full_master_track_320k.mp3'));

      // 模拟播放到 02:15（135 秒，远超 30 秒）
      player.seek(const Duration(seconds: 135));
      expect(player.position, equals(const Duration(seconds: 135)));

      // 1) 若解析回落为 isPreview=true 的 30s 试听流：严禁覆盖完整音轨，不得重置进度，返回 false
      returnPreviewMode = true;
      previewUrlToReturn = 'https://cdn.example.com/preview_30s.m4a';
      final blocked1 = await player.applyPreferredQuality(AudioQuality.flac24bit);
      expect(blocked1, isFalse);
      expect(player.isPlaying, isTrue);
      expect(player.currentTrack?.isPreview, isFalse);
      expect(
        player.currentTrack?.audioUrl,
        equals('https://cdn.example.com/full_master_track_320k.mp3'),
      );
      expect(backend.lastPlayedUri, equals('https://cdn.example.com/full_master_track_320k.mp3'));
      expect(player.position, equals(const Duration(seconds: 135)));
      expect(player.actualQualityLabel, equals('HQ · 320K'));
      expect(player.playbackNotice, contains('完整音源'));

      // 2) 若解析回落为 mzstatic.com 试听域名（即便 isPreview 标志未置 true）：同样拦截不覆写
      previewUrlToReturn = 'https://audio-ssl.mzstatic.com/itunes-assets/Music/preview.m4a';
      final blocked2 = await player.applyPreferredQuality(AudioQuality.flac);
      expect(blocked2, isFalse);
      expect(player.currentTrack?.isPreview, isFalse);
      expect(backend.lastPlayedUri, equals('https://cdn.example.com/full_master_track_320k.mp3'));
      expect(player.position, equals(const Duration(seconds: 135)));
    });
  });

  group('4. 跨平台补盲熔断防误杀与单曲会话去重计次测试', () {
    test('跨平台无版权补盲快速返回空不误熔断内置落雪源；真实异常按单曲会话去重满3首才熔断', () async {
      const driverId = 'test_guard_xinghai';
      const script = '''/*!
 * @id $driverId
 * @name 熔断保护测试源
 * @version 1.0.0
 * @author Tester
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: '' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['128k','320k','flac'] }, tx: { actions: ['musicUrl'], qualitys: ['128k','320k','flac'] }, kw: { actions: ['musicUrl'], qualitys: ['128k','320k','flac'] } } });
''';

      var behavior = 'no_copyright'; // 'no_copyright' | 'throw_error' | 'ok'
      final invokedPlatforms = <String>[];
      final invokedDetails = <({String source, String songmid, String id})>[];

      final mockBridge = _ConfigurableGuardBridge(
        onInvoke: (sourceId, source, info) async {
          invokedPlatforms.add(source);
          final musicInfo = info['musicInfo'] as Map? ?? const {};
          invokedDetails.add((
            source: source,
            songmid: musicInfo['songmid']?.toString() ?? '',
            id: musicInfo['id']?.toString() ?? '',
          ));
          if (behavior == 'no_copyright') {
            return const LxSandboxActionResult(ok: false, error: '该平台暂无版权');
          }
          if (behavior == 'throw_error') {
            throw Exception('沙箱执行异常或超时');
          }
          return const LxSandboxActionResult(
            ok: true,
            data: 'https://cdn.example.com/guard_recovered.flac',
          );
        },
      );
      LxJsBridge.setMockInstance(mockBridge);

      // 配置 QQ 补盲与酷我补盲返回有效 mid（而 mobi.kuwo.cn 返回 404，保证由落雪脚本尝试 wy -> tx -> kw）
      final dio = Dio();
      dio.httpClientAdapter = _MockDioAdapter((options) async {
        if (options.uri.host == 'u.y.qq.com') {
          return ResponseBody.fromString(
            jsonEncode({
              'code': 0,
              'req': {
                'data': {
                  'body': {
                    'song': {
                      'list': [
                        {
                          'mid': 'qq_mid_01',
                          'name': '跨平台补盲歌',
                          'interval': 240,
                          'singer': [
                            {'name': '歌手X'}
                          ],
                          'file': {'media_mid': 'qq_media_01'},
                        }
                      ],
                    },
                  },
                },
              },
            }),
            200,
            headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
          );
        }
        if (options.uri.host == 'search.kuwo.cn') {
          return ResponseBody.fromString(
            jsonEncode({
              'abslist': [
                {
                  'MUSICRID': 'MUSIC_887766',
                  'SONGNAME': '跨平台补盲歌',
                  'ARTIST': '歌手X',
                  'DURATION': '240',
                }
              ],
            }),
            200,
            headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
          );
        }
        return ResponseBody.fromString('{"code":404}', 404);
      });
      OnlineMusicService.customDio = dio;

      await LxSourceEngine.instance.importScriptAsync(script, customId: driverId);
      addTearDown(() async {
        LxSourceEngine.instance.unregisterDriver(driverId);
        SharedPreferences.setMockInitialValues({});
        await StorageService.instance.init();
      });

      const missingSong1 = Track(
        id: 'netease_7001',
        title: '跨平台补盲歌',
        artist: '歌手X',
        album: '专辑',
        duration: Duration(minutes: 4),
        coverUrl: '',
        audioUrl: '',
        source: 'wy',
      );
      const missingSong2 = Track(
        id: 'netease_7002',
        title: '跨平台补盲歌',
        artist: '歌手X',
        album: '专辑',
        duration: Duration(minutes: 4),
        coverUrl: '',
        audioUrl: '',
        source: 'wy',
      );
      const okSong = Track(
        id: 'netease_7003',
        title: '可命中歌曲',
        artist: '歌手Y',
        album: '专辑',
        duration: Duration(minutes: 4),
        coverUrl: '',
        audioUrl: '',
        source: 'wy',
      );

      // 1) 连续 2 首无版权歌跨 wy->tx->kw 共 6 次快速返回空：绝不误熔断
      behavior = 'no_copyright';
      await OnlineMusicService.resolveAudioStream(missingSong1);
      await OnlineMusicService.resolveAudioStream(missingSong2);
      expect(invokedPlatforms, containsAll(const ['wy', 'tx', 'kw']));

      invokedPlatforms.clear();
      invokedDetails.clear();
      behavior = 'ok';
      final afterNoCopyright = await OnlineMusicService.resolveAudioStream(okSong);
      expect(afterNoCopyright, isNotNull);
      expect(afterNoCopyright!.url, equals('https://cdn.example.com/guard_recovered.flac'));

      // 2) 单首曲目跨 wy->tx->kw 3 个平台均抛异常：按单首去重仅记 1 次失败，且每个平台 songmid/id 均纯净匹配目标平台
      invokedPlatforms.clear();
      invokedDetails.clear();
      behavior = 'throw_error';
      await OnlineMusicService.resolveAudioStream(
        missingSong1.copyWith(id: 'netease_7010'),
      );
      expect(invokedPlatforms, containsAll(const ['wy', 'tx', 'kw']));
      expect(
        invokedDetails,
        containsAll(const [
          (source: 'wy', songmid: '7010', id: 'netease_7010'),
          (source: 'tx', songmid: 'qq_mid_01', id: 'tx_qq_mid_01'),
          (source: 'kw', songmid: '887766', id: 'kw_887766'),
        ]),
      );

      invokedPlatforms.clear();
      invokedDetails.clear();
      behavior = 'ok';
      final afterOneSongFail = await OnlineMusicService.resolveAudioStream(
        okSong.copyWith(id: 'netease_7011'),
      );
      expect(afterOneSongFail, isNotNull);
      expect(afterOneSongFail!.url, equals('https://cdn.example.com/guard_recovered.flac'));

      // 3) 连续 3 首不同曲目真实抛异常累计满 3 次 -> 第 4 首歌该源进入熔断不再被调用
      behavior = 'throw_error';
      for (var i = 0; i < 3; i++) {
        await OnlineMusicService.resolveAudioStream(
          missingSong1.copyWith(id: 'netease_702$i'),
        );
      }

      invokedPlatforms.clear();
      invokedDetails.clear();
      behavior = 'ok';
      await OnlineMusicService.resolveAudioStream(
        okSong.copyWith(id: 'netease_7030'),
      );
      expect(invokedPlatforms, isEmpty);
    });
  });
}

class _ConfigurableGuardBridge implements LxJsBridge {
  final Future<LxSandboxActionResult> Function(
    String sourceId,
    String source,
    Map<String, dynamic> info,
  ) onInvoke;

  _ConfigurableGuardBridge({required this.onInvoke});

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    return const LxSandboxLoadResult(
      ok: true,
      sources: {
        'wy': LxSandboxSourceDeclaration(
          platformId: 'wy',
          name: 'wy',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
        ),
        'tx': LxSandboxSourceDeclaration(
          platformId: 'tx',
          name: 'tx',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
        ),
        'kw': LxSandboxSourceDeclaration(
          platformId: 'kw',
          name: 'kw',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [AudioQuality.k128k, AudioQuality.k320k, AudioQuality.flac],
        ),
      },
    );
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) =>
      onInvoke(sourceId, source, info);

  @override
  Future<void> disposeScript(String sourceId) async {}

  @override
  Future<void> disposeAll() async {}
}
