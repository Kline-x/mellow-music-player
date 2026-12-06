import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/services/version_check_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/common/update_dialog.dart';
import 'package:mellow_music/views/mobile/widgets/mobile_profile_sheets.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef _MockFetchHandler = Future<ResponseBody> Function(
  RequestOptions options,
  Future<void>? cancelFuture,
);

class _StreamMockDioAdapter implements HttpClientAdapter {
  final _MockFetchHandler handler;
  final List<({String url, String? range})> requests = [];

  _StreamMockDioAdapter(this.handler);

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add((
      url: options.uri.toString(),
      range: options.headers['Range']?.toString(),
    ));
    return handler(options, cancelFuture);
  }
}

Uint8List _buildDeterministicPayload(int length, {int seed = 17}) {
  final data = Uint8List(length);
  for (var i = 0; i < length; i++) {
    data[i] = (i * 31 + seed) & 0xFF;
  }
  return data;
}

({int start, int end})? _parseByteRangeHeader(String? header, int totalLength) {
  if (header == null) return null;
  final m = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(header.trim());
  if (m == null) return null;
  final start = int.parse(m.group(1)!);
  final endGroup = m.group(2)!;
  final end = endGroup.isEmpty
      ? totalLength - 1
      : int.parse(endGroup).clamp(start, totalLength - 1);
  return (start: start, end: end);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OTA 4路分片加速与全流程校验闭环测试', () {
    late VersionCheckService service;
    late List<MethodCall> installerCalls;
    late List<MethodCall> windowCalls;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      service = VersionCheckService();
      service.activeDownload.value?.cancelToken.cancel('setUp reset');
      service.activeDownload.value = null;
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 64;
      service.multipartMinBytesForTest = 2 * 1024 * 1024;
      service.multipartWorkersForTest = 4;
      service.chunkStallTimeoutForTest = const Duration(seconds: 4);
      service.chunkMinBytesPerSecForTest = 128 * 1024;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 10);
      service.minDownloadBytesPerSecForTest = 4 * 1024;
      service.downloadDirectoryOverride = null;
      service.exitProcessHookForTest = null;
      service.pendingInstallerExit.value = false;
      service.currentVersionName = '1.1.5';
      service.currentVersionCode = 7;

      installerCalls = [];
      windowCalls = [];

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
            return {'versionName': '1.1.5', 'versionCode': 7};
          case 'launchInstaller':
          case 'installApk':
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
      service.activeDownload.value?.cancelToken.cancel('tearDown reset');
      service.activeDownload.value = null;
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 1024 * 1024;
      service.multipartMinBytesForTest = 2 * 1024 * 1024;
      service.multipartWorkersForTest = 4;
      service.chunkStallTimeoutForTest = const Duration(seconds: 4);
      service.chunkMinBytesPerSecForTest = 128 * 1024;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 10);
      service.minDownloadBytesPerSecForTest = 4 * 1024;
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

    test('1. checkLatestVersion 并发竞速：最快合法正式清单胜出并取消慢请求，全草稿返回 null',
        () async {
      service.isWindowsOverride = true;
      const validSha =
          '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
      final cancelledUrls = <String>[];

      String makeManifestJson({
        required String releaseNotes,
        required String sha256Value,
      }) {
        return jsonEncode({
          'versionCode': 9,
          'versionName': '1.2.0',
          'publishDate': '2026-12-06',
          'releaseNotes': releaseNotes,
          'platforms': {
            'windows': {
              'downloadUrl':
                  'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.0/setup.exe',
              'sha256': sha256Value,
            },
          },
        });
      }

      final adapter = _StreamMockDioAdapter((options, cancelFuture) async {
        final url = options.uri.toString();
        if (url.startsWith('https://github.com/')) {
          return ResponseBody.fromString('Not Found', 404);
        }
        if (url.contains('edgeone.gh-proxy.org/https://github.com/')) {
          return ResponseBody.fromString(
            makeManifestJson(releaseNotes: 'empty draft', sha256Value: ''),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json']
            },
          );
        }
        if (url.contains('cdn.gh-proxy.org/https://github.com/')) {
          return ResponseBody.fromString(
            makeManifestJson(releaseNotes: 'bad sha draft', sha256Value: 'abcd1234'),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json']
            },
          );
        }
        if (url.contains('gh-proxy.org/https://github.com/')) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          return ResponseBody.fromString(
            makeManifestJson(releaseNotes: 'winner manifest', sha256Value: validSha),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json']
            },
          );
        }

        // 其余端点模拟慢响应 (2500ms)，应当被胜出者 CancelToken 立即打断
        final c = Completer<ResponseBody>();
        cancelFuture?.then((_) {
          cancelledUrls.add(url);
          if (!c.isCompleted) {
            c.completeError(
              DioException.requestCancelled(
                requestOptions: options,
                reason: 'cancelled by winner',
              ),
            );
          }
        });
        Future<void>.delayed(const Duration(milliseconds: 2500)).then((_) {
          if (!c.isCompleted) {
            c.complete(
              ResponseBody.fromString(
                makeManifestJson(releaseNotes: 'slow manifest', sha256Value: validSha),
                200,
                headers: {
                  Headers.contentTypeHeader: ['application/json']
                },
              ),
            );
          }
        });
        return c.future;
      });
      service.customDio = Dio()..httpClientAdapter = adapter;

      final sw = Stopwatch()..start();
      final result = await service.checkLatestVersion();
      sw.stop();

      expect(result, isNotNull);
      expect(result!.releaseNotes, 'winner manifest');
      expect(result.platforms['windows']?.sha256, validSha);
      expect(cancelledUrls, isNotEmpty);
      expect(sw.elapsedMilliseconds, lessThan(1500));

      // 全部节点皆为非法 SHA256 或空草稿时返回 null 不抛异常
      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((_, __) async {
          return ResponseBody.fromString(
            makeManifestJson(releaseNotes: 'all bad sha', sha256Value: 'not-64-hex'),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json']
            },
          );
        });
      expect(await service.checkLatestVersion(), isNull);

      // 全部节点网络失败/非 200 时向上抛错
      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((_, __) async {
          return ResponseBody.fromString('Service Unavailable', 503);
        });
      await expectLater(service.checkLatestVersion(), throwsException);
    });

    test(
        '2. raceCandidateUrls 256KB 测速优选：按吞吐降序排列、1.5MB/s 极速早停、200 OK 采样主动断流、浏览器优选及全失败回退',
        () async {
      const slowFirstByteUrl = 'https://slow-first-byte.example.com/pkg.exe';
      const fastHighThroughputUrl = 'https://fast-mirror.example.com/pkg.exe';
      const full200StreamUrl = 'https://no-range-200.example.com/pkg.exe';
      const stalledBlackholeUrl = 'https://stalled.example.com/pkg.exe';

      var stream200ChunksSent = 0;
      var stalledCancelled = false;

      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, cancelFuture) async {
          final url = options.uri.toString();
          expect(options.headers['Range'], 'bytes=0-262143');

          if (url == slowFirstByteUrl) {
            // 首包极快(0ms 吐 1KB)，但后续限速约 25KB/s
            final ctrl = StreamController<Uint8List>();
            unawaited(() async {
              ctrl.add(Uint8List(1024));
              for (var i = 0; i < 6; i++) {
                await Future<void>.delayed(const Duration(milliseconds: 40));
                if (ctrl.isClosed) break;
                ctrl.add(Uint8List(1024));
              }
              if (!ctrl.isClosed) await ctrl.close();
            }());
            cancelFuture?.then((_) {
              if (!ctrl.isClosed) ctrl.close();
            });
            return ResponseBody(
              ctrl.stream,
              206,
              headers: {
                'content-range': ['bytes 0-262143/2097152'],
              },
            );
          }

          if (url == fastHighThroughputUrl) {
            // 零等待直接高吞吐吐出 270KB (>256KB, >>1.5MB/s -> 稳居第一并触发 120ms 极速早停)
            return ResponseBody.fromBytes(
              Uint8List(270 * 1024),
              206,
              headers: {
                'content-range': ['bytes 0-262143/2097152'],
              },
            );
          }

          if (url == full200StreamUrl) {
            // 服务端不支持 Range，返回 200 尝试分 32 包持续吐出 2MB，应当在采满 256KB 后立即被主动断流
            final ctrl = StreamController<Uint8List>();
            unawaited(() async {
              for (var i = 0; i < 32; i++) {
                if (ctrl.isClosed) break;
                stream200ChunksSent++;
                ctrl.add(Uint8List(64 * 1024));
                await Future<void>.delayed(const Duration(milliseconds: 15));
              }
              if (!ctrl.isClosed) await ctrl.close();
            }());
            cancelFuture?.then((_) {
              if (!ctrl.isClosed) ctrl.close();
            });
            return ResponseBody(
              ctrl.stream,
              200,
              headers: {
                Headers.contentLengthHeader: ['2097152'],
              },
            );
          }

          // 黑洞挂死源：不取消时会拖到 1200ms 超时
          final hole = Completer<ResponseBody>();
          cancelFuture?.then((_) {
            stalledCancelled = true;
            if (!hole.isCompleted) {
              hole.completeError(
                DioException.requestCancelled(
                  requestOptions: options,
                  reason: 'early stopped',
                ),
              );
            }
          });
          return hole.future;
        });

      final sw = Stopwatch()..start();
      final ranked = await VersionCheckService.raceCandidateUrls(
        const [
          slowFirstByteUrl,
          fastHighThroughputUrl,
          full200StreamUrl,
          stalledBlackholeUrl,
        ],
        timeout: const Duration(milliseconds: 1200),
      );
      sw.stop();

      expect(ranked.first, fastHighThroughputUrl);
      expect(ranked.last, stalledBlackholeUrl);
      expect(stalledCancelled, isTrue);
      // 验证 200 OK 大流采满 256KB 后立即主动断流，未读完整 32 包 (2MB)
      expect(stream200ChunksSent, lessThan(10));
      // 验证 120ms 极速早停明显缩短总耗时（远小于 1200ms timeout）
      expect(sw.elapsedMilliseconds, lessThan(800));

      // resolveFastestBrowserDownloadUrl 验证优选结果与全失败回退
      service.isAndroidOverride = true;
      const info = AppVersionInfo(
        versionCode: 9,
        versionName: '1.2.0',
        publishDate: '2026-12-06',
        releaseNotes: 'browser race',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl:
                'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.0/app.apk',
            backupUrl: fastHighThroughputUrl,
          ),
        },
      );
      final browserAdapter = _StreamMockDioAdapter((options, _) async {
        final url = options.uri.toString();
        if (url == fastHighThroughputUrl) {
          return ResponseBody.fromBytes(
            Uint8List(270 * 1024),
            206,
            headers: {
              'content-range': ['bytes 0-262143/2097152'],
            },
          );
        }
        return ResponseBody.fromString('Timeout', 504);
      });
      service.customDio = Dio()..httpClientAdapter = browserAdapter;
      expect(
        await service.resolveFastestBrowserDownloadUrl(info),
        fastHighThroughputUrl,
      );

      // 全部测速失败时优先回退至 backupUrl（若无 backupUrl 则回退 downloadUrl）
      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter(
          (_, __) async => ResponseBody.fromString('Down', 502),
        );
      expect(
        await service.resolveFastestBrowserDownloadUrl(info),
        fastHighThroughputUrl,
      );
      const noBackupInfo = AppVersionInfo(
        versionCode: 9,
        versionName: '1.2.0',
        publishDate: '2026-12-06',
        releaseNotes: 'browser race no backup',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl:
                'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.0/app.apk',
          ),
        },
      );
      expect(
        await service.resolveFastestBrowserDownloadUrl(noBackupInfo),
        'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.0/app.apk',
      );
    });

    test(
        '3. 4 路 HTTP Range 并发分片下载 + 协议背叛剔除 + 慢分片动态漂移续传 + .part.meta 断点续传 + SHA256 篡改拦截',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('fast_ota_4part_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isWindowsOverride = true;
      service.downloadDirectoryOverride = tempDir;
      service.multipartMinBytesForTest = 64 * 1024;
      service.chunkStallTimeoutForTest = const Duration(milliseconds: 120);
      service.chunkMinBytesPerSecForTest = 64 * 1024;

      const totalSize = 256 * 1024; // 切为 4 个 64KB 分片并发下载
      final payload = _buildDeterministicPayload(totalSize, seed: 41);
      final validSha = sha256.convert(payload).toString();

      const infoUrlBase =
          'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.0/Mellow-Music-Windows-x64-Setup.exe';
      const fallbackHealthyMirror =
          'https://cdn.gh-proxy.org/$infoUrlBase';
      const stallingFirstMirror =
          'https://edgeone.gh-proxy.org/$infoUrlBase';
      const betraying200Mirror =
          'https://gh-proxy.org/$infoUrlBase';

      final versionInfo = AppVersionInfo(
        versionCode: 12,
        versionName: '1.2.0',
        publishDate: '2026-12-06',
        releaseNotes: '4-way chunk download',
        platforms: {
          'windows': PlatformUpdateInfo(
            downloadUrl: infoUrlBase,
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );

      // ---- 3A: 4 路并发 + edgeone 分片 #0 卡死漂移 + gh-proxy.org 背叛返回 200 被踢出 ----
      var stalledChunk0Once = false;
      final adapter3A = _StreamMockDioAdapter((options, cancelFuture) async {
        final url = options.uri.toString();
        final range = options.headers['Range']?.toString();

        // 测速探针阶段：用吞吐量与响应延迟拉开数倍差距，确保并发重压下排名确定为
        // edgeone (256KB/0ms) > gh-proxy.org (32KB/20ms) > cdn.gh-proxy.org (16KB/40ms)，其余 404
        if (range == 'bytes=0-262143') {
          if (url == stallingFirstMirror) {
            return ResponseBody.fromBytes(
              payload,
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          if (url == betraying200Mirror) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return ResponseBody.fromBytes(
              payload.sublist(0, 32 * 1024),
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          if (url == fallbackHealthyMirror) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            return ResponseBody.fromBytes(
              payload.sublist(0, 16 * 1024),
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          return ResponseBody.fromString('Not Found', 404);
        }

        // 分片请求阶段
        final parsed = _parseByteRangeHeader(range, totalSize);
        if (parsed == null) {
          return ResponseBody.fromString('Bad Range', 400);
        }

        // gh-proxy.org 在分片阶段故意违背协议返回 200 全量流，应被立刻踢出不再复试
        if (url == betraying200Mirror) {
          return ResponseBody.fromBytes(
            payload,
            200,
            headers: {
              Headers.contentLengthHeader: [totalSize.toString()],
            },
          );
        }

        // edgeone 对 chunk #0 吐出一半字节 (16KB) 后卡死停滞，触发 120ms 漂移换源至 fallbackHealthyMirror
        if (url == stallingFirstMirror && parsed.start == 0 && !stalledChunk0Once) {
          stalledChunk0Once = true;
          final ctrl = StreamController<Uint8List>();
          ctrl.add(payload.sublist(0, 16384));
          cancelFuture?.then((_) {
            if (!ctrl.isClosed) ctrl.close();
          });
          return ResponseBody(
            ctrl.stream,
            206,
            headers: {
              'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
            },
          );
        }

        if (url == stallingFirstMirror || url == fallbackHealthyMirror) {
          final slice = payload.sublist(parsed.start, parsed.end + 1);
          return ResponseBody.fromBytes(
            slice,
            206,
            headers: {
              'content-range': [
                'bytes ${parsed.start}-${parsed.end}/$totalSize'
              ],
              Headers.contentLengthHeader: [slice.length.toString()],
            },
          );
        }

        return ResponseBody.fromString('Unavailable', 503);
      });
      service.customDio = Dio()..httpClientAdapter = adapter3A;

      final progressEvents = <(double, String?)>[];
      await service.executePlatformUpdate(
        versionInfo,
        onProgress: (p, [s]) => progressEvents.add((p, s)),
      );

      final savedExe = File('${tempDir.path}/mellow_music_setup_v1.2.0.exe');
      expect(savedExe.existsSync(), isTrue);
      expect(await savedExe.readAsBytes(), payload);
      expect(File('${savedExe.path}.part').existsSync(), isFalse);
      expect(File('${savedExe.path}.part.meta').existsSync(), isFalse);
      expect(stalledChunk0Once, isTrue);
      // 验证发生过漂移后的续传请求 (从偏移 16384 继续下载分片 0 剩余字节)
      expect(
        adapter3A.requests.any((r) => r.range == 'bytes=16384-65535'),
        isTrue,
      );
      // gh-proxy.org 协议背叛 200 后最多只被尝试过 1 次分片请求即永久踢出
      final betrayChunkReqs = adapter3A.requests
          .where((r) => r.url == betraying200Mirror && r.range != 'bytes=0-262143')
          .length;
      expect(betrayChunkReqs, lessThanOrEqualTo(1));
      expect(progressEvents.last.$1, 1.0);
      expect(installerCalls.where((c) => c.method == 'launchInstaller').length, 1);

      // ---- 3B: .part & .part.meta 真实断点续传（已写好 chunk 0/1，仅拉取 chunk 2/3） ----
      await savedExe.delete();
      final partFile = File('${savedExe.path}.part');
      final metaFile = File('${savedExe.path}.part.meta');
      final partBytes = Uint8List(totalSize);
      partBytes.setRange(0, 128 * 1024, payload.sublist(0, 128 * 1024));
      await partFile.writeAsBytes(partBytes);
      await metaFile.writeAsString(jsonEncode({
        'version': 1,
        'versionCode': versionInfo.versionCode,
        'expectedSha256': validSha,
        'totalBytes': totalSize,
        'chunkSize': 64 * 1024,
        'completedChunks': [0, 1],
      }));

      final adapter3B = _StreamMockDioAdapter((options, _) async {
        final url = options.uri.toString();
        final range = options.headers['Range']?.toString();
        if (url != fallbackHealthyMirror && url != infoUrlBase) {
          return ResponseBody.fromString('Unavailable', 503);
        }
        if (range == 'bytes=0-262143') {
          return ResponseBody.fromBytes(
            payload,
            206,
            headers: {
              'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
            },
          );
        }
        final parsed = _parseByteRangeHeader(range, totalSize)!;
        final slice = payload.sublist(parsed.start, parsed.end + 1);
        return ResponseBody.fromBytes(
          slice,
          206,
          headers: {
            'content-range': ['bytes ${parsed.start}-${parsed.end}/$totalSize'],
            Headers.contentLengthHeader: [slice.length.toString()],
          },
        );
      });
      service.customDio = Dio()..httpClientAdapter = adapter3B;

      await service.executePlatformUpdate(
        versionInfo,
        onProgress: (_, [__]) {},
      );

      final resumedChunkRanges = adapter3B.requests
          .map((r) => r.range)
          .where((r) => r != null && r != 'bytes=0-262143')
          .toList();
      // 严禁重复拉取已落盘完成的 chunk 0 (0-65535) 和 chunk 1 (65536-131071)
      expect(resumedChunkRanges, isNot(contains('bytes=0-65535')));
      expect(resumedChunkRanges, isNot(contains('bytes=65536-131071')));
      expect(resumedChunkRanges, contains('bytes=131072-196607'));
      expect(resumedChunkRanges, contains('bytes=196608-262143'));
      expect(await savedExe.readAsBytes(), payload);

      // ---- 3C: SHA256 篡改拦截并自动清理 .part / .part.meta ----
      await savedExe.delete();
      final corruptedPayload = Uint8List.fromList(payload)..[1234] ^= 0xFF;
      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, _) async {
          final url = options.uri.toString();
          if (url != fallbackHealthyMirror && url != infoUrlBase) {
            return ResponseBody.fromString('Not Found', 404);
          }
          final range = options.headers['Range']?.toString();
          if (range == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              corruptedPayload,
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          if (range != null) {
            final parsed = _parseByteRangeHeader(range, totalSize)!;
            final slice = corruptedPayload.sublist(parsed.start, parsed.end + 1);
            return ResponseBody.fromBytes(
              slice,
              206,
              headers: {
                'content-range': [
                  'bytes ${parsed.start}-${parsed.end}/$totalSize'
                ],
              },
            );
          }
          return ResponseBody.fromBytes(
            corruptedPayload,
            200,
            headers: {
              Headers.contentLengthHeader: [totalSize.toString()],
            },
          );
        });

      await expectLater(
        service.executePlatformUpdate(versionInfo, onProgress: (_, [__]) {}),
        throwsA(
          predicate((e) => e.toString().contains('SHA256')),
        ),
      );
      expect(savedExe.existsSync(), isFalse);
      expect(File('${savedExe.path}.part').existsSync(), isFalse);
      expect(File('${savedExe.path}.part.meta').existsSync(), isFalse);
    });

    testWidgets(
        '4. UpdateDialog 实时显示已下载体积与下载速率，并严格执行 80ms UI 刷新节流',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('dialog_metrics_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isAndroidOverride = true;
      service.downloadDirectoryOverride = tempDir;

      const totalSize = 512 * 1024;
      final payload = _buildDeterministicPayload(totalSize, seed: 89);
      final validSha = sha256.convert(payload).toString();
      final streamSubscribed = Completer<void>();
      final streamCtrl = StreamController<Uint8List>(
        onListen: () {
          if (!streamSubscribed.isCompleted) {
            streamSubscribed.complete();
          }
        },
      );
      addTearDown(() async {
        if (!streamCtrl.isClosed) {
          await streamCtrl.close();
        }
      });

      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, cancelFuture) async {
          final url = options.uri.toString();
          if (!url.startsWith('https://github.com/')) {
            return ResponseBody.fromString('Not Found', 404);
          }
          // 测速探针阶段返回 200 走单流下载，便于精确控制 4 次流式推送节奏
          if (options.headers['Range'] == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload.sublist(0, 1024),
              200,
              headers: {
                Headers.contentLengthHeader: [totalSize.toString()],
              },
            );
          }
          cancelFuture?.then((_) {
            if (!streamCtrl.isClosed) streamCtrl.close();
          });
          return ResponseBody(
            streamCtrl.stream,
            200,
            headers: {
              Headers.contentLengthHeader: [totalSize.toString()],
            },
          );
        });

      final info = AppVersionInfo(
        versionCode: 15,
        versionName: '1.2.0',
        publishDate: '2026-12-06',
        releaseNotes: 'transfer metrics UI test',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl: 'https://github.com/Kline-x/test/mellow.apk',
            fileSize: totalSize,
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
      // 交替推进 FakeAsync 微任务与真实事件循环，等待单流下载真正订阅 streamCtrl
      final subDeadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(subDeadline) &&
          !streamSubscribed.isCompleted) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(streamSubscribed.isCompleted, isTrue);

      Future<void> waitUiText(Finder finder) async {
        final limit = DateTime.now().add(const Duration(seconds: 15));
        while (DateTime.now().isBefore(limit)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 15));
          if (finder.evaluate().isNotEmpty) return;
        }
        final texts = find
            .byType(Text)
            .evaluate()
            .map((e) => (e.widget as Text).data)
            .whereType<String>()
            .toList();
        fail('等待文本超时: $finder; 当前Text: $texts');
      }

      // 第 1 包：64KB -> 首次回调立即渲染体积（64 KB / 512 KB）
      await tester.runAsync(() async {
        streamCtrl.add(payload.sublist(0, 64 * 1024));
      });
      await waitUiText(find.textContaining('64 KB / 512 KB'));

      // 第 2 包：间隔 > 300ms 速率窗与 80ms 节流窗后吐出至 256KB -> 显示完整体积 + 实时速率 (/s)
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 320));
        streamCtrl.add(payload.sublist(64 * 1024, 256 * 1024));
      });
      await waitUiText(find.textContaining('256 KB / 512 KB'));
      expect(find.textContaining('/s'), findsOneWidget);

      // 第 3 包：刚刷新 UI 后 < 80ms 内紧接着推送 32KB (至 288KB) -> 被 80ms UI 节流拦截，不立刻跳变
      await tester.runAsync(() async {
        streamCtrl.add(payload.sublist(256 * 1024, 288 * 1024));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      });
      await tester.pump(const Duration(milliseconds: 5));
      expect(find.textContaining('256 KB / 512 KB'), findsOneWidget);
      expect(find.textContaining('288 KB / 512 KB'), findsNothing);

      // 交替推进真事件循环与 FakeAsync 约 240ms，排空第 3 包异步写盘并跨越 80ms UI 冷却窗
      for (var i = 0; i < 12; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }

      // 第 4 包：冷却期已远超 80ms，推送至 352KB -> 必定刷新出最新体积与实时速率
      await tester.runAsync(() async {
        streamCtrl.add(payload.sublist(288 * 1024, 352 * 1024));
      });
      await waitUiText(find.textContaining('352 KB / 512 KB'));
      expect(find.textContaining('/s'), findsOneWidget);

      // 吐完剩余字节并关闭流 -> 校验完成并唤起安装器
      await tester.runAsync(() async {
        streamCtrl.add(payload.sublist(352 * 1024));
        await streamCtrl.close();
      });

      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline) &&
          find.text('安装器已启动，请按指引完成升级').evaluate().isEmpty) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('安装器已启动，请按指引完成升级'), findsOneWidget);
      expect(installerCalls.where((c) => c.method == 'installApk').length, 1);
    });
  });

  group('vivo 免 Root 全局悬浮原子岛闭环与原生静态契约测试', () {
    const androidAudioChannel =
        MethodChannel('com.kline.mellow_music/android_audio');

    late bool mockIsVivoFamily;
    late bool mockCanDrawOverlays;
    late bool mockGrantOnRequestOverlay;
    late bool mockNativeIslandEnabled;
    late bool mockNotificationPermission;
    late List<MethodCall> androidChannelCalls;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      mockIsVivoFamily = true;
      mockCanDrawOverlays = true;
      mockGrantOnRequestOverlay = false;
      mockNativeIslandEnabled = false;
      mockNotificationPermission = true;
      androidChannelCalls = [];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(androidAudioChannel, (call) async {
        androidChannelCalls.add(call);
        switch (call.method) {
          case 'hasNotificationPermission':
            return mockNotificationPermission;
          case 'getGlobalIslandInfo':
            return <String, dynamic>{
              'manufacturer': mockIsVivoFamily ? 'vivo' : 'Xiaomi',
              'brand': mockIsVivoFamily ? 'vivo' : 'Redmi',
              'isVivoFamily': mockIsVivoFamily,
              'canDrawOverlays': mockCanDrawOverlays,
              'enabled': mockNativeIslandEnabled,
              'visible': false,
            };
          case 'canDrawOverlays':
            return mockCanDrawOverlays;
          case 'requestOverlayPermission':
            if (mockGrantOnRequestOverlay) {
              mockCanDrawOverlays = true;
            }
            return mockCanDrawOverlays;
          case 'setGlobalIslandEnabled':
            final enabled =
                (call.arguments as Map?)?['enabled'] as bool? ?? false;
            if (enabled && !mockCanDrawOverlays) {
              return false;
            }
            mockNativeIslandEnabled = enabled;
            return true;
          default:
            return null;
        }
      });
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(androidAudioChannel, null);
    });

    test('1. StorageService 全局悬浮岛开关可空三态语义 (null -> true -> false)', () async {
      expect(StorageService.instance.getGlobalIslandOverlayEnabled(), isNull);

      await StorageService.instance.saveGlobalIslandOverlayEnabled(true);
      await StorageService.instance.init();
      expect(StorageService.instance.getGlobalIslandOverlayEnabled(), isTrue);

      await StorageService.instance.saveGlobalIslandOverlayEnabled(false);
      await StorageService.instance.init();
      expect(StorageService.instance.getGlobalIslandOverlayEnabled(), isFalse);
    });

    test(
        '2. AudioPlayerService 首次默认策略：vivo+有权限自动开启，非 vivo 不重影保持关闭；权限回收降级与手动开关持久化',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      // 场景 A: vivo + 有悬浮窗权限 + 首次 (persisted == null) -> 自动开启
      mockIsVivoFamily = true;
      mockCanDrawOverlays = true;
      final vivoPlayer = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(vivoPlayer.dispose);

      await vivoPlayer.refreshGlobalIslandStatus();
      expect(vivoPlayer.isVivoFamilyDevice, isTrue);
      expect(vivoPlayer.hasOverlayPermission, isTrue);
      expect(vivoPlayer.globalIslandOverlayEnabled, isTrue);
      expect(mockNativeIslandEnabled, isTrue);

      // 场景 B: 非 vivo 品牌即使有权限，首次默认保持 false 防系统原生岛叠影
      mockIsVivoFamily = false;
      mockCanDrawOverlays = true;
      mockNativeIslandEnabled = false;
      final otherPlayer = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(otherPlayer.dispose);

      await otherPlayer.refreshGlobalIslandStatus();
      expect(otherPlayer.isVivoFamilyDevice, isFalse);
      expect(otherPlayer.globalIslandOverlayEnabled, isFalse);

      // 场景 C: 已显式开启 (persisted == true) 后悬浮窗权限被系统回收 -> refresh 自动降级并关闭原生开关
      await StorageService.instance.saveGlobalIslandOverlayEnabled(true);
      mockIsVivoFamily = true;
      mockCanDrawOverlays = false;
      mockNativeIslandEnabled = true;

      await vivoPlayer.refreshGlobalIslandStatus();
      expect(vivoPlayer.hasOverlayPermission, isFalse);
      expect(vivoPlayer.globalIslandOverlayEnabled, isFalse);
      expect(mockNativeIslandEnabled, isFalse);

      // 场景 D: 手动开启先被拒再授权成功；随后手动关闭应持久化 false 且 refresh 不自动覆写为 true
      mockGrantOnRequestOverlay = false;
      final denied = await vivoPlayer.setGlobalIslandOverlayEnabled(
        true,
        requestPermissionIfNeeded: true,
      );
      expect(denied, isFalse);
      expect(vivoPlayer.globalIslandOverlayEnabled, isFalse);

      mockGrantOnRequestOverlay = true;
      final granted = await vivoPlayer.setGlobalIslandOverlayEnabled(
        true,
        requestPermissionIfNeeded: true,
      );
      expect(granted, isTrue);
      expect(vivoPlayer.hasOverlayPermission, isTrue);
      expect(vivoPlayer.globalIslandOverlayEnabled, isTrue);
      expect(StorageService.instance.getGlobalIslandOverlayEnabled(), isTrue);

      final closed = await vivoPlayer.setGlobalIslandOverlayEnabled(false);
      expect(closed, isTrue);
      expect(vivoPlayer.globalIslandOverlayEnabled, isFalse);
      expect(StorageService.instance.getGlobalIslandOverlayEnabled(), isFalse);

      // 用户已显式关闭，即使系统权限齐全，切回刷新也保持 false
      await vivoPlayer.refreshGlobalIslandStatus();
      expect(vivoPlayer.globalIslandOverlayEnabled, isFalse);
    });

    testWidgets(
        '3. MobileSystemIslandStatusCard 渲染 vivo 推荐徽标、开关授权流及非 vivo 品牌差异化',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        final theme = ThemeProvider();
        addTearDown(theme.dispose);

        // 3a: vivo 机型，初始未授悬浮窗权限
        mockIsVivoFamily = true;
        mockCanDrawOverlays = false;
        mockGrantOnRequestOverlay = false;
        final vivoPlayer =
            AudioPlayerService(backend: InMemoryAudioPlayerBackend());
        addTearDown(vivoPlayer.dispose);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<AudioPlayerService>.value(
                  value: vivoPlayer),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: MobileSystemIslandStatusCard(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byKey(const Key('global_island_overlay_switch_row')),
            findsOneWidget);
        expect(find.byKey(const Key('global_island_overlay_switch')),
            findsOneWidget);
        expect(find.text('跨应用全局悬浮原子岛（实时歌词胶囊）'), findsOneWidget);
        expect(find.text('vivo / iQOO 专享推荐'), findsOneWidget);
        expect(find.textContaining('实时歌词胶囊岛'), findsOneWidget);
        expect(find.textContaining('悬浮窗权限'), findsWidgets);

        var switchWidget = tester.widget<Switch>(
          find.byKey(const Key('global_island_overlay_switch')),
        );
        expect(switchWidget.value, isFalse);

        // 未授权时点击开启 -> 弹窗提示未授权，开关保持关闭
        await tester.tap(find.byKey(const Key('global_island_overlay_switch')));
        await tester.pump(const Duration(milliseconds: 50));
        switchWidget = tester.widget<Switch>(
          find.byKey(const Key('global_island_overlay_switch')),
        );
        expect(switchWidget.value, isFalse);
        expect(find.textContaining('尚未授予'), findsWidgets);

        // 模拟授权允许并再次点击开关 -> 成功开启并显示提示
        mockGrantOnRequestOverlay = true;
        await tester.tap(find.byKey(const Key('global_island_overlay_switch')));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));
        switchWidget = tester.widget<Switch>(
          find.byKey(const Key('global_island_overlay_switch')),
        );
        expect(switchWidget.value, isTrue);
        expect(StorageService.instance.getGlobalIslandOverlayEnabled(), isTrue);

        // 3b: 非 vivo 机型不展示 vivo / iQOO 专享推荐徽标
        SharedPreferences.setMockInitialValues({});
        await StorageService.instance.init();
        mockIsVivoFamily = false;
        mockCanDrawOverlays = true;
        final otherPlayer =
            AudioPlayerService(backend: InMemoryAudioPlayerBackend());
        addTearDown(otherPlayer.dispose);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<AudioPlayerService>.value(
                  value: otherPlayer),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: MobileSystemIslandStatusCard(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('跨应用全局悬浮原子岛（实时歌词胶囊）'), findsOneWidget);
        expect(find.textContaining('默认关闭防双岛重叠'), findsOneWidget);
        expect(find.text('vivo / iQOO 专享推荐'), findsNothing);

        // 消耗完 MellowToast 内部延时定时器，避免 dispose 后残留 pending timer
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 5));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('4. AndroidManifest 与原生 Kotlin 全局悬浮原子岛核心契约静态回归守护', () {
      final manifest =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      expect(manifest, contains('android.permission.SYSTEM_ALERT_WINDOW'));
      expect(manifest, contains('android:appCategory="audio"'));
      expect(manifest, contains('android.media.browse.MediaBrowserService'));
      expect(manifest, contains('com.vivo.musicwidgetmix.support.service'));
      // #143 单实例任务栈：singleTask 且移除空 taskAffinity=""
      expect(manifest, contains('android:launchMode="singleTask"'));
      expect(manifest, isNot(contains('android:taskAffinity=""')));

      final overlayKt = File(
        'android/app/src/main/kotlin/com/mellow/music/app/MellowGlobalIslandOverlay.kt',
      ).readAsStringSync();
      expect(overlayKt, contains('fun canDrawOverlays()'));
      expect(overlayKt, contains('DisplayCutout'));
      expect(overlayKt, contains('ACTION_OUTSIDE'));
      expect(overlayKt, contains('morphAnimator?.cancel()'));
      expect(overlayKt, contains('discAnimator?.cancel()'));
      expect(overlayKt, contains('waveAnimator?.cancel()'));

      // Wave 2 Issue #3 原生几何复位、长按清理与权限动态撤销守卫契约
      expect(overlayKt, contains('private val longPressRunnable = Runnable'));
      expect(overlayKt, contains('private fun ensureOverlayPermissionOrHide(): Boolean'));
      expect(
        overlayKt,
        allOf(
          contains('mainHandler.removeCallbacks(longPressRunnable)'),
          contains('fun syncIdleAnimations()'),
          contains('fun updateProgress('),
        ),
      );
      final hideIdx = overlayKt.indexOf('private fun hideInternal()');
      final createOverlayIdx = overlayKt.indexOf('private fun createOverlayViews()', hideIdx);
      expect(hideIdx, greaterThan(-1));
      expect(createOverlayIdx, greaterThan(hideIdx));
      final hideBlock = overlayKt.substring(hideIdx, createOverlayIdx);
      final resetExpandedIdx = hideBlock.indexOf('isExpanded = false');
      final cancelMorphIdx = hideBlock.indexOf('runningMorph?.cancel()');
      expect(resetExpandedIdx, greaterThan(-1));
      expect(cancelMorphIdx, greaterThan(resetExpandedIdx));
      expect(hideBlock, contains('width = capsuleWidthPx'));
      expect(hideBlock, contains('lp.height = capsuleHeightPx'));

      final showIdx = overlayKt.indexOf('fun show(): Boolean');
      final hideFnIdx = overlayKt.indexOf('fun hide()', showIdx);
      expect(showIdx, greaterThan(-1));
      expect(hideFnIdx, greaterThan(showIdx));
      final showBlock = overlayKt.substring(showIdx, hideFnIdx);
      final applyBeforeAddIdx = showBlock.indexOf('applyGeometryToViews()');
      final addViewIdx = showBlock.indexOf('windowManager.addView(view, params)');
      expect(applyBeforeAddIdx, greaterThan(-1));
      expect(addViewIdx, greaterThan(applyBeforeAddIdx));
      expect(showBlock, contains('safeUpdateLayout()'));

      // Wave 3 Issue #1 状态栏与挖孔下沿锚点 (max(statusBarInsetTop, cutoutSafeTop) + dp(4))
      expect(overlayKt, contains('private fun resolveStatusBarInsetTop(): Int'));
      expect(overlayKt, contains('WindowInsets.Type.statusBars()'));
      expect(overlayKt, contains('"status_bar_height"'));
      expect(overlayKt, contains('private fun resolveCutoutSafeTop(): Int'));
      expect(overlayKt, contains('val safeTop = max(statusBarInsetTop, cutoutSafeTop)'));
      expect(overlayKt, contains('safeTop + dp(4)'));
      expect(overlayKt, contains('hasCenterCutout = false'));
      expect(overlayKt, contains('LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES'));

      // 增量轮次：收起态实时歌词胶囊 (256dp x 36dp)、无词回退歌名、动画全路径清理
      expect(overlayKt, contains('private const val CAPSULE_MAX_WIDTH_DP = 256'));
      expect(overlayKt, contains('private const val CAPSULE_HEIGHT_DP = 36'));
      expect(overlayKt, contains('capsuleWidthPx = min(maxCapsuleByScreen, dp(CAPSULE_MAX_WIDTH_DP))'));
      expect(
        overlayKt,
        contains('val targetText = if (currentLyric.isNotEmpty()) currentLyric else currentTitle'),
      );
      expect(overlayKt, contains('capsuleTv.visibility = View.VISIBLE'));
      expect(overlayKt, isNot(contains('capsuleTitleView?.visibility = View.GONE')));
      expect(overlayKt, contains('private fun cancelCapsuleTextAnimator(resetAlpha: Boolean)'));
      expect(
        'cancelCapsuleTextAnimator(resetAlpha = true)'.allMatches(overlayKt).length,
        greaterThanOrEqualTo(6),
      );
      expect(hideBlock, contains('cancelCapsuleTextAnimator(resetAlpha = true)'));

      final mainActivityKt = File(
        'android/app/src/main/kotlin/com/mellow/music/app/MainActivity.kt',
      ).readAsStringSync();
      expect(mainActivityKt, contains('"getGlobalIslandInfo"'));
      expect(mainActivityKt, contains('"canDrawOverlays"'));
      expect(mainActivityKt, contains('"requestOverlayPermission"'));
      expect(mainActivityKt, contains('"setGlobalIslandEnabled"'));
      expect(
        'playbackService?.clearCallback(this@MainActivity)'.allMatches(mainActivityKt).length,
        greaterThanOrEqualTo(2),
      );
      expect(mainActivityKt, isNot(contains('setCallback(null)')));

      final playbackSvcKt = File(
        'android/app/src/main/kotlin/com/mellow/music/app/MellowPlaybackService.kt',
      ).readAsStringSync();
      expect(playbackSvcKt, contains('MellowGlobalIslandOverlay'));
      expect(playbackSvcKt, contains('fun setGlobalIslandEnabled('));
      expect(playbackSvcKt, contains('fun syncGlobalIslandVisibility()'));
      expect(playbackSvcKt, contains('"LYRICS_WHOLE"'));
      // 切歌防旧词串台与默认关闭防双岛冲突保护
      expect(playbackSvcKt, contains('val trackIdentityChanged ='));
      expect(playbackSvcKt, contains('globalIslandOverlay.updateLyric("")'));
      expect(playbackSvcKt, contains('.getBoolean(KEY_GLOBAL_ISLAND_ENABLED, false)'));
      // #143 回调身份守卫与 resume() 在 !isPrepared 时唤醒引擎解除死锁
      expect(playbackSvcKt, contains('fun clearCallback(callback: ServiceCallback)'));
      expect(playbackSvcKt, contains('if (callbackRef?.get() === callback)'));
      final resumeIdx = playbackSvcKt.indexOf('fun resume() {');
      expect(resumeIdx, greaterThan(-1));
      final resumeBlock = playbackSvcKt.substring(resumeIdx, resumeIdx + 900);
      final engineResumeIdx = resumeBlock.indexOf('engine.resume()');
      final isPreparedCheckIdx = resumeBlock.indexOf('if (isPrepared)');
      expect(engineResumeIdx, greaterThan(-1));
      expect(isPreparedCheckIdx, greaterThan(engineResumeIdx));

      // #143 MellowAndroidPcmEngine 首帧尚未送达 (!hasDeliveredAudio) 时绝不在解码前阻塞于 cond.await()
      final pcmEngineKt = File(
        'android/app/src/main/kotlin/com/mellow/music/app/MellowAndroidPcmEngine.kt',
      ).readAsStringSync();
      final waitFnIdx = pcmEngineKt.indexOf('private fun waitPauseAndConsumeSeek(): Long');
      expect(waitFnIdx, greaterThan(-1));
      final waitFnBlock = pcmEngineKt.substring(waitFnIdx, waitFnIdx + 700);
      final nonBlockingIdx = waitFnBlock.indexOf('if (!paused || !hasDeliveredAudio)');
      final condAwaitIdx = waitFnBlock.indexOf('cond.await()');
      expect(nonBlockingIdx, greaterThan(-1));
      expect(condAwaitIdx, greaterThan(nonBlockingIdx));
    });

    testWidgets(
        '5. Wave 3：点击「重新检测」按钮 (system_island_recheck_btn) 同步刷新通知权限与全局悬浮原子岛状态，且无 Provider 时安全降级',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        final theme = ThemeProvider();
        addTearDown(theme.dispose);

        // 5a: 初始无通知权限 + 无悬浮窗权限 (vivo 机型)
        mockNotificationPermission = false;
        mockIsVivoFamily = true;
        mockCanDrawOverlays = false;
        final vivoPlayer =
            AudioPlayerService(backend: InMemoryAudioPlayerBackend());
        addTearDown(vivoPlayer.dispose);

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider<ThemeProvider>.value(value: theme),
              ChangeNotifierProvider<AudioPlayerService>.value(
                  value: vivoPlayer),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: MobileSystemIslandStatusCard(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.byKey(const Key('system_island_recheck_btn')),
            findsOneWidget);
        expect(find.byKey(const Key('system_island_request_perm_btn')),
            findsOneWidget);
        expect(find.textContaining('悬浮窗权限'), findsWidgets);
        expect(
          tester
              .widget<Switch>(
                  find.byKey(const Key('global_island_overlay_switch')))
              .value,
          isFalse,
        );

        // 模拟用户在系统设置中同时授予通知与悬浮窗权限，随后点击「重新检测」
        androidChannelCalls.clear();
        mockNotificationPermission = true;
        mockCanDrawOverlays = true;

        await tester.tap(find.byKey(const Key('system_island_recheck_btn')));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          androidChannelCalls.any((c) => c.method == 'hasNotificationPermission'),
          isTrue,
        );
        expect(
          androidChannelCalls.any((c) => c.method == 'getGlobalIslandInfo'),
          isTrue,
        );
        expect(find.text('系统通知与超级岛权限：已授权'), findsOneWidget);
        expect(find.byKey(const Key('system_island_request_perm_btn')),
            findsNothing);
        expect(find.text('开启需授予「在其他应用上层显示」悬浮窗权限'), findsNothing);
        expect(vivoPlayer.hasOverlayPermission, isTrue);
        expect(vivoPlayer.globalIslandOverlayEnabled, isTrue);
        expect(
          tester
              .widget<Switch>(
                  find.byKey(const Key('global_island_overlay_switch')))
              .value,
          isTrue,
        );

        // 5b: 无 AudioPlayerService Provider 上下文时点击「重新检测」安全不抛异常
        await tester.pumpWidget(
          ChangeNotifierProvider<ThemeProvider>.value(
            value: theme,
            child: const MaterialApp(
              home: Scaffold(
                body: SingleChildScrollView(
                  child: MobileSystemIslandStatusCard(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(find.byKey(const Key('system_island_recheck_btn')));
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('系统通知与超级岛权限：已授权'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('Wave 2 深层缺陷专项回归：分片组取消/断网断点续传/Content-Range拦截/后台弹窗终态', () {
    late VersionCheckService service;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      service = VersionCheckService();
      service.activeDownload.value?.cancelToken.cancel('wave2 setUp reset');
      service.activeDownload.value = null;
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 64;
      service.multipartMinBytesForTest = 64 * 1024;
      service.multipartWorkersForTest = 4;
      service.chunkStallTimeoutForTest = const Duration(seconds: 4);
      service.chunkMinBytesPerSecForTest = 128 * 1024;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 10);
      service.minDownloadBytesPerSecForTest = 4 * 1024;
      service.downloadDirectoryOverride = null;
      service.exitProcessHookForTest = null;
      service.pendingInstallerExit.value = false;
      service.currentVersionName = '1.1.5';
      service.currentVersionCode = 7;

      const installerChannel =
          MethodChannel('com.kline.mellow_music/app_installer');
      const windowChannel = MethodChannel('com.kline.mellow_music/window');
      service.setMockInstallerChannel(installerChannel);
      service.setMockWindowChannel(windowChannel);

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(installerChannel, (call) async {
        switch (call.method) {
          case 'getAppVersion':
            return {'versionName': '1.1.5', 'versionCode': 7};
          case 'launchInstaller':
          case 'installApk':
            return true;
          default:
            return null;
        }
      });

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(windowChannel, (call) async => true);
    });

    tearDown(() {
      service.activeDownload.value?.cancelToken.cancel('wave2 tearDown reset');
      service.activeDownload.value = null;
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 1024 * 1024;
      service.multipartMinBytesForTest = 2 * 1024 * 1024;
      service.multipartWorkersForTest = 4;
      service.chunkStallTimeoutForTest = const Duration(seconds: 4);
      service.chunkMinBytesPerSecForTest = 128 * 1024;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 10);
      service.minDownloadBytesPerSecForTest = 4 * 1024;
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

    test('1. 4路分片单Worker抛错触发 groupToken 组级取消，慢Worker不写空洞分片入 .part.meta',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('w2_group_cancel_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isWindowsOverride = true;
      service.downloadDirectoryOverride = tempDir;

      const totalSize = 256 * 1024; // 4 个 64KB 分片
      final payload = _buildDeterministicPayload(totalSize, seed: 53);
      final validSha = sha256.convert(payload).toString();
      const baseUrl =
          'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.1/Mellow-Music-Windows-x64-Setup.exe';
      const activeMirror = 'https://edgeone.gh-proxy.org/$baseUrl';

      final versionInfo = AppVersionInfo(
        versionCode: 16,
        versionName: '1.2.1',
        publishDate: '2026-12-06',
        releaseNotes: 'group cancel regression',
        platforms: {
          'windows': PlatformUpdateInfo(
            downloadUrl: baseUrl,
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );

      final chunk3Served = Completer<void>();
      var cancelledSlowWorkers = 0;
      final openSlowStreams = <StreamController<Uint8List>>[];
      addTearDown(() async {
        for (final c in openSlowStreams) {
          if (!c.isClosed) await c.close();
        }
      });

      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, cancelFuture) async {
          final url = options.uri.toString();
          if (url != activeMirror) {
            return ResponseBody.fromString('Not Found', 404);
          }
          final range = options.headers['Range']?.toString();
          if (range == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload,
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          final parsed = _parseByteRangeHeader(range, totalSize)!;
          // Chunk #3 完整完成，产生真实 .part / .part.meta 文件供磁盘核查
          if (parsed.start == 196608) {
            if (!chunk3Served.isCompleted) chunk3Served.complete();
            return ResponseBody.fromBytes(
              payload.sublist(parsed.start, parsed.end + 1),
              206,
              headers: {
                'content-range': [
                  'bytes ${parsed.start}-${parsed.end}/$totalSize'
                ],
              },
            );
          }
          // Chunk #1 & #2 吐出前 16KB 后挂起等待，必须被 groupToken 组级取消并禁止写入 completedChunks
          if (parsed.start == 65536 || parsed.start == 131072) {
            final ctrl = StreamController<Uint8List>();
            openSlowStreams.add(ctrl);
            ctrl.add(payload.sublist(parsed.start, parsed.start + 16384));
            cancelFuture?.then((_) {
              cancelledSlowWorkers++;
              if (!ctrl.isClosed) ctrl.close();
            });
            return ResponseBody(
              ctrl.stream,
              206,
              headers: {
                'content-range': [
                  'bytes ${parsed.start}-${parsed.end}/$totalSize'
                ],
              },
            );
          }
          // Chunk #0 等 Chunk #3 落盘后直接返回 500 耗尽重试抛错
          await chunk3Served.future;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return ResponseBody.fromString('Server Error', 500);
        });

      await expectLater(
        service.executePlatformUpdate(versionInfo, onProgress: (_, [__]) {}),
        throwsException,
      );

      // 验证在途慢 Worker #1 和 #2 均收到 groupToken 组级取消信号
      expect(cancelledSlowWorkers, greaterThanOrEqualTo(2));

      final exePath = '${tempDir.path}/mellow_music_setup_v1.2.1.exe';
      final metaFile = File('$exePath.part.meta');
      expect(metaFile.existsSync(), isTrue);
      final metaJson =
          jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      // 只有真正写满的 chunk #3 在 completedChunks 中，绝无被中断的空洞分片 0/1/2
      expect(metaJson['completedChunks'], equals([3]));
    });

    test('2. 4路分片中途真实断网报错保留 .part + .part.meta，二次重试零重下秒级续传并通过 SHA256',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('w2_resume_keep_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isWindowsOverride = true;
      service.downloadDirectoryOverride = tempDir;

      const totalSize = 256 * 1024;
      final payload = _buildDeterministicPayload(totalSize, seed: 67);
      final validSha = sha256.convert(payload).toString();
      const baseUrl =
          'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.2/Mellow-Music-Windows-x64-Setup.exe';
      const activeMirror = 'https://edgeone.gh-proxy.org/$baseUrl';

      final versionInfo = AppVersionInfo(
        versionCode: 17,
        versionName: '1.2.2',
        publishDate: '2026-12-06',
        releaseNotes: 'offline resume preservation',
        platforms: {
          'windows': PlatformUpdateInfo(
            downloadUrl: baseUrl,
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );

      // 第一轮：Chunk #0 和 #1 成功写盘；等其落盘后，Chunk #2 和 #3 断网报错
      var chunk0Served = false;
      var chunk1Served = false;
      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, _) async {
          if (options.uri.toString() != activeMirror) {
            return ResponseBody.fromString('Offline', 503);
          }
          final range = options.headers['Range']?.toString();
          if (range == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload,
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          final parsed = _parseByteRangeHeader(range, totalSize)!;
          if (parsed.start == 0) {
            chunk0Served = true;
            return ResponseBody.fromBytes(
              payload.sublist(parsed.start, parsed.end + 1),
              206,
              headers: {
                'content-range': [
                  'bytes ${parsed.start}-${parsed.end}/$totalSize'
                ],
              },
            );
          }
          if (parsed.start == 65536) {
            chunk1Served = true;
            return ResponseBody.fromBytes(
              payload.sublist(parsed.start, parsed.end + 1),
              206,
              headers: {
                'content-range': [
                  'bytes ${parsed.start}-${parsed.end}/$totalSize'
                ],
              },
            );
          }
          // 等待前两块完成写盘与持久化后模拟突然断网
          while (!chunk0Served || !chunk1Served) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          await Future<void>.delayed(const Duration(milliseconds: 35));
          return ResponseBody.fromString('Network Dropped', 503);
        });

      await expectLater(
        service.executePlatformUpdate(versionInfo, onProgress: (_, [__]) {}),
        throwsException,
      );

      final savedExe = File('${tempDir.path}/mellow_music_setup_v1.2.2.exe');
      final partFile = File('${savedExe.path}.part');
      final metaFile = File('${savedExe.path}.part.meta');
      // 严禁被单流兜底误删进度：真实 .part 与 .part.meta 必须完整保留在磁盘上
      expect(savedExe.existsSync(), isFalse);
      expect(partFile.existsSync(), isTrue);
      expect(metaFile.existsSync(), isTrue);
      final metaAfterDrop =
          jsonDecode(await metaFile.readAsString()) as Map<String, dynamic>;
      expect(metaAfterDrop['completedChunks'], equals([0, 1]));

      // 第二轮：恢复网络后重试更新 -> 跳过 chunk 0/1，仅拉取 chunk 2/3 并提交完整安装包
      final round2Adapter = _StreamMockDioAdapter((options, _) async {
        if (options.uri.toString() != activeMirror) {
          return ResponseBody.fromString('Not Found', 404);
        }
        final range = options.headers['Range']?.toString();
        if (range == 'bytes=0-262143') {
          return ResponseBody.fromBytes(
            payload,
            206,
            headers: {
              'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
            },
          );
        }
        final parsed = _parseByteRangeHeader(range, totalSize)!;
        return ResponseBody.fromBytes(
          payload.sublist(parsed.start, parsed.end + 1),
          206,
          headers: {
            'content-range': [
              'bytes ${parsed.start}-${parsed.end}/$totalSize'
            ],
          },
        );
      });
      service.customDio = Dio()..httpClientAdapter = round2Adapter;

      await service.executePlatformUpdate(
        versionInfo,
        onProgress: (_, [__]) {},
      );

      final round2ChunkRanges = round2Adapter.requests
          .map((r) => r.range)
          .where((r) => r != null && r != 'bytes=0-262143')
          .toList();
      expect(round2ChunkRanges, isNot(contains('bytes=0-65535')));
      expect(round2ChunkRanges, isNot(contains('bytes=65536-131071')));
      expect(round2ChunkRanges, contains('bytes=131072-196607'));
      expect(round2ChunkRanges, contains('bytes=196608-262143'));
      expect(savedExe.existsSync(), isTrue);
      expect(await savedExe.readAsBytes(), payload);
      expect(partFile.existsSync(), isFalse);
      expect(metaFile.existsSync(), isFalse);
    });

    test('3. 畸形或跨版本陈旧 Content-Range (respTotal != totalBytes) 自动踢出漂移至健康镜像',
        () async {
      final tempDir = Directory.systemTemp.createTempSync('w2_bad_cr_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isWindowsOverride = true;
      service.downloadDirectoryOverride = tempDir;

      const totalSize = 256 * 1024;
      final payload = _buildDeterministicPayload(totalSize, seed: 91);
      final validSha = sha256.convert(payload).toString();
      const baseUrl =
          'https://github.com/Kline-x/mellow-music-player/releases/download/v1.2.3/Mellow-Music-Windows-x64-Setup.exe';
      const staleMirror = 'https://edgeone.gh-proxy.org/$baseUrl';
      const healthyMirror = 'https://cdn.gh-proxy.org/$baseUrl';

      final adapter = _StreamMockDioAdapter((options, _) async {
        final url = options.uri.toString();
        final range = options.headers['Range']?.toString();

        if (range == 'bytes=0-262143') {
          if (url == staleMirror) {
            return ResponseBody.fromBytes(
              payload,
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          if (url == healthyMirror) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return ResponseBody.fromBytes(
              payload.sublist(0, 32 * 1024),
              206,
              headers: {
                'content-range': ['bytes 0-${totalSize - 1}/$totalSize'],
              },
            );
          }
          return ResponseBody.fromString('Not Found', 404);
        }

        final parsed = _parseByteRangeHeader(range, totalSize)!;
        if (url == staleMirror) {
          // 偶数分片返回跨版本陈旧总大小 131072；奇数分片返回畸形 Content-Range bytes */total
          final badHeader = parsed.start == 0 || parsed.start == 131072
              ? 'bytes ${parsed.start}-${parsed.end}/131072'
              : 'bytes */$totalSize';
          return ResponseBody.fromBytes(
            Uint8List(parsed.end - parsed.start + 1),
            206,
            headers: {
              'content-range': [badHeader],
            },
          );
        }

        if (url == healthyMirror) {
          return ResponseBody.fromBytes(
            payload.sublist(parsed.start, parsed.end + 1),
            206,
            headers: {
              'content-range': [
                'bytes ${parsed.start}-${parsed.end}/$totalSize'
              ],
            },
          );
        }
        return ResponseBody.fromString('Unavailable', 503);
      });
      service.customDio = Dio()..httpClientAdapter = adapter;

      await service.executePlatformUpdate(
        AppVersionInfo(
          versionCode: 18,
          versionName: '1.2.3',
          publishDate: '2026-12-06',
          releaseNotes: 'content-range validation',
          platforms: {
            'windows': PlatformUpdateInfo(
              downloadUrl: baseUrl,
              fileSize: totalSize,
              sha256: validSha,
            ),
          },
        ),
        onProgress: (_, [__]) {},
      );

      final savedExe = File('${tempDir.path}/mellow_music_setup_v1.2.3.exe');
      expect(savedExe.existsSync(), isTrue);
      expect(await savedExe.readAsBytes(), payload);

      // 异常 Content-Range 镜像一旦触发即被拉黑，转由健康镜像完成全部分片
      final healthyRequests = adapter.requests
          .where((r) => r.url == healthyMirror && r.range != 'bytes=0-262143')
          .length;
      expect(healthyRequests, equals(4));
    });

    testWidgets(
        '4. UpdateDialog 后台下载失败与主动取消后重开弹窗精准分流终态，绝不误报“下载完成”',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('w2_bg_states_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isAndroidOverride = true;
      service.downloadDirectoryOverride = tempDir;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 60);

      Future<void> pumpTransitions() async {
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      const totalSize = 256 * 1024;
      final payload = _buildDeterministicPayload(totalSize, seed: 33);
      final validSha = sha256.convert(payload).toString();

      late Completer<void> activeSubCompleter;
      late StreamController<Uint8List> activeStreamCtrl;

      Future<void> pumpUntilReady(
        Finder finder, {
        bool Function()? extraDone,
      }) async {
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (DateTime.now().isBefore(deadline)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          final done = extraDone != null ? extraDone() : true;
          if (finder.evaluate().isNotEmpty && done) return;
        }
        fail('等待组件超时: $finder');
      }

      void installHangingStreamAdapter() {
        activeSubCompleter = Completer<void>();
        activeStreamCtrl = StreamController<Uint8List>(
          onListen: () {
            if (!activeSubCompleter.isCompleted) {
              activeSubCompleter.complete();
            }
          },
        );
        service.customDio = Dio()
          ..httpClientAdapter =
              _StreamMockDioAdapter((options, cancelFuture) async {
            if (!options.uri.toString().startsWith('https://cdn.example.com/')) {
              return ResponseBody.fromString('Not Found', 404);
            }
            if (options.headers['Range'] == 'bytes=0-262143') {
              return ResponseBody.fromBytes(
                payload.sublist(0, 1024),
                200,
                headers: {
                  Headers.contentLengthHeader: [totalSize.toString()],
                },
              );
            }
            cancelFuture?.then((_) {
              if (!activeStreamCtrl.isClosed) activeStreamCtrl.close();
            });
            return ResponseBody(
              activeStreamCtrl.stream,
              200,
              headers: {
                Headers.contentLengthHeader: [totalSize.toString()],
              },
            );
          });
      }

      final theme = ThemeProvider();
      addTearDown(theme.dispose);

      Future<void> openBgAndReopen({
        required AppVersionInfo info,
        required String buttonLabel,
      }) async {
        installHangingStreamAdapter();
        final ctrl = activeStreamCtrl;
        addTearDown(() {
          if (!ctrl.isClosed) unawaited(ctrl.close());
        });
        await tester.pumpWidget(
          ChangeNotifierProvider.value(
            value: theme,
            child: MaterialApp(
              home: Scaffold(
                body: Builder(
                  builder: (ctx) => ElevatedButton(
                    onPressed: () => UpdateDialog.show(ctx, info),
                    child: Text(buttonLabel),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text(buttonLabel));
        await pumpTransitions();
        await tester.tap(find.text('立即更新'));
        await pumpUntilReady(
          find.text('后台下载'),
          extraDone: () => activeSubCompleter.isCompleted,
        );
        await tester.runAsync(() async {
          activeStreamCtrl.add(payload.sublist(0, 16 * 1024));
        });
        await tester.tap(find.text('后台下载'));
        await pumpTransitions();

        // 重开 UpdateDialog 接管仍在运行中的后台下载
        await tester.tap(find.text(buttonLabel));
        await pumpTransitions();
        expect(find.text('高速下载中...'), findsOneWidget);
      }

      // ---- 4A: 转入后台 -> 重开弹窗 -> 后台流报错 -> 展示错误与「重试更新」，绝不误报下载完成 ----
      final infoA = AppVersionInfo(
        versionCode: 20,
        versionName: '1.2.4',
        publishDate: '2026-12-06',
        releaseNotes: 'bg error regression',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl: 'https://cdn.example.com/test/bg_err.apk',
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );
      await openBgAndReopen(info: infoA, buttonLabel: '打开更新窗A');

      await tester.runAsync(() async {
        activeStreamCtrl.addError(StateError('模拟后台断网故障'));
        unawaited(activeStreamCtrl.close());
      });
      await pumpUntilReady(find.text('重试更新'));

      expect(service.lastDownloadCancelled, isFalse);
      expect(service.lastDownloadError, isNotNull);
      expect(find.textContaining('下载完成'), findsNothing);
      expect(find.textContaining('已唤起安装程序'), findsNothing);
      expect(find.text('重试更新'), findsOneWidget);

      await tester.tap(find.text('稍后提醒'));
      await pumpTransitions();

      // ---- 4B: 转入后台 -> 重开弹窗 -> 主动 CancelToken 取消 -> 复位“立即更新/准备就绪” ----
      final infoB = AppVersionInfo(
        versionCode: 21,
        versionName: '1.2.5',
        publishDate: '2026-12-06',
        releaseNotes: 'bg cancel regression',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl: 'https://cdn.example.com/test/bg_cancel.apk',
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );
      await openBgAndReopen(info: infoB, buttonLabel: '打开更新窗B');

      service.activeDownload.value!.cancelToken.cancel('测试主动取消后台下载');
      await pumpUntilReady(find.text('立即更新'));

      expect(service.lastDownloadCancelled, isTrue);
      expect(service.lastDownloadError, isNull);
      // 取消后进度区隐藏复位为初始空闲态（展示「立即更新」与「稍后提醒」）
      expect(find.text('立即更新'), findsOneWidget);
      expect(find.text('稍后提醒'), findsOneWidget);
      expect(find.text('高速下载中...'), findsNothing);
      expect(find.textContaining('下载完成'), findsNothing);
      expect(find.text('重试更新'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });
  });

  group('Wave 4 终审边界回归：下载会话覆盖安装拉起、待续装恢复与 resolvePlatformInfo 解析', () {
    late VersionCheckService service;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      service = VersionCheckService();
      service.activeDownload.value?.cancelToken.cancel('wave4 setUp reset');
      service.activeDownload.value = null;
      service.clearLastDownloadError();
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 64;
      service.multipartMinBytesForTest = 2 * 1024 * 1024;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 60);
      service.downloadDirectoryOverride = null;
      service.exitProcessHookForTest = null;
      service.pendingInstallerExit.value = false;
      service.currentVersionName = '1.1.5';
      service.currentVersionCode = 7;

      const windowChannel = MethodChannel('com.kline.mellow_music/window');
      service.setMockWindowChannel(windowChannel);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(windowChannel, (call) async => true);
    });

    tearDown(() {
      service.activeDownload.value?.cancelToken.cancel('wave4 tearDown reset');
      service.activeDownload.value = null;
      service.clearLastDownloadError();
      service.isAndroidOverride = false;
      service.isMacOsOverride = false;
      service.isWindowsOverride = false;
      service.isIosOverride = false;
      service.allowEmptySha256ForTest = false;
      service.minInstallerBytesForTest = 1024 * 1024;
      service.lowSpeedTimeoutForTest = const Duration(seconds: 10);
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

    testWidgets(
        '1. 后台下载完成后 installApk 抛 INSTALL_PERMISSION_REQUIRED：重开不误报完成、关窗重开 initState 自动恢复待续装、返前台续装后清空错误',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('w4_android_perm_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isAndroidOverride = true;
      service.downloadDirectoryOverride = tempDir;

      var installApkAttempts = 0;
      const installerChannel =
          MethodChannel('com.kline.mellow_music/app_installer');
      service.setMockInstallerChannel(installerChannel);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(installerChannel, (call) async {
        if (call.method == 'getAppVersion') {
          return {'versionName': '1.1.5', 'versionCode': 7};
        }
        if (call.method == 'installApk') {
          installApkAttempts++;
          if (installApkAttempts == 1) {
            throw PlatformException(
              code: 'INSTALL_PERMISSION_REQUIRED',
              message: '请开启允许安装未知应用权限',
            );
          }
          return true;
        }
        return null;
      });

      const totalSize = 64 * 1024;
      final payload = _buildDeterministicPayload(totalSize, seed: 101);
      final validSha = sha256.convert(payload).toString();
      final subCompleter = Completer<void>();
      final streamCtrl = StreamController<Uint8List>(
        onListen: () {
          if (!subCompleter.isCompleted) subCompleter.complete();
        },
      );
      addTearDown(() {
        if (!streamCtrl.isClosed) unawaited(streamCtrl.close());
      });

      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, cancelFuture) async {
          if (options.headers['Range'] == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload.sublist(0, 1024),
              200,
              headers: {
                Headers.contentLengthHeader: [totalSize.toString()],
              },
            );
          }
          cancelFuture?.then((_) {
            if (!streamCtrl.isClosed) unawaited(streamCtrl.close());
          });
          return ResponseBody(
            streamCtrl.stream,
            200,
            headers: {
              Headers.contentLengthHeader: [totalSize.toString()],
            },
          );
        });

      final info = AppVersionInfo(
        versionCode: 30,
        versionName: '1.3.0',
        publishDate: '2026-12-06',
        releaseNotes: 'android install permission session',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl: 'https://cdn.example.com/test/w4_perm.apk',
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );

      final theme = ThemeProvider();
      addTearDown(theme.dispose);

      Future<void> pumpTransitions() async {
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> pumpUntilReady(Finder finder, {bool Function()? extra}) async {
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (DateTime.now().isBefore(deadline)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump(const Duration(milliseconds: 25));
          final ok = extra != null ? extra() : true;
          if (finder.evaluate().isNotEmpty && ok) return;
        }
        fail('等待组件超时: $finder');
      }

      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: theme,
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => UpdateDialog.show(ctx, info),
                  child: const Text('打开W4弹窗'),
                ),
              ),
            ),
          ),
        ),
      );

      // 1) 打开弹窗 1 -> 开始下载 -> 转入后台
      await tester.tap(find.text('打开W4弹窗'));
      await pumpTransitions();
      await tester.tap(find.text('立即更新'));
      await pumpUntilReady(
        find.text('后台下载'),
        extra: () => subCompleter.isCompleted,
      );
      await tester.runAsync(() async {
        streamCtrl.add(payload.sublist(0, 16 * 1024));
      });
      await tester.tap(find.text('后台下载'));
      await pumpTransitions();

      // 2) 重开弹窗 2 接管 -> 推完字节触发 installApk 抛 INSTALL_PERMISSION_REQUIRED
      await tester.tap(find.text('打开W4弹窗'));
      await pumpTransitions();
      expect(find.text('高速下载中...'), findsOneWidget);

      await tester.runAsync(() async {
        streamCtrl.add(payload.sublist(16 * 1024));
        unawaited(streamCtrl.close());
      });
      await pumpUntilReady(find.text('已授权，立即续装'));

      expect(installApkAttempts, equals(1));
      expect(service.lastDownloadVersionCode, equals(30));
      expect(service.lastDownloadError, isA<PlatformException>());
      expect(find.textContaining('下载完成'), findsNothing);
      expect(find.textContaining('已唤起安装程序'), findsNothing);
      expect(find.textContaining('允许安装未知应用'), findsWidgets);

      // 3) 关闭弹窗 2 再打开弹窗 3：验证 initState 自动恢复同版本待续装引导态
      await tester.tap(find.text('稍后提醒'));
      await pumpTransitions();
      await tester.tap(find.text('打开W4弹窗'));
      await pumpTransitions();

      expect(find.text('已授权，立即续装'), findsOneWidget);
      expect(find.textContaining('允许安装未知应用'), findsWidgets);

      // 4) 模拟授权后返回前台 -> 自动 0 流量续装成功并清空错误记录
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pumpUntilReady(find.text('安装器已启动，请按指引完成升级'));

      expect(installApkAttempts, equals(2));
      expect(service.lastDownloadError, isNull);
      expect(service.lastDownloadCancelled, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets(
        '2. Windows launchInstaller 挂起防重入与返回 false (INSTALL_CANCELLED)：重开弹窗精准报错绝不误报完成',
        (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('w4_win_uac_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      service.isWindowsOverride = true;
      service.downloadDirectoryOverride = tempDir;

      final uacGate = Completer<bool>();
      const installerChannel =
          MethodChannel('com.kline.mellow_music/app_installer');
      service.setMockInstallerChannel(installerChannel);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(installerChannel, (call) async {
        if (call.method == 'getAppVersion') {
          return {'versionName': '1.1.5', 'versionCode': 7};
        }
        if (call.method == 'launchInstaller') {
          return await uacGate.future;
        }
        return null;
      });

      const totalSize = 64 * 1024;
      final payload = _buildDeterministicPayload(totalSize, seed: 113);
      final validSha = sha256.convert(payload).toString();
      service.customDio = Dio()
        ..httpClientAdapter = _StreamMockDioAdapter((options, _) async {
          if (options.headers['Range'] == 'bytes=0-262143') {
            return ResponseBody.fromBytes(
              payload,
              200,
              headers: {
                Headers.contentLengthHeader: [totalSize.toString()],
              },
            );
          }
          return ResponseBody.fromBytes(
            payload,
            200,
            headers: {
              Headers.contentLengthHeader: [totalSize.toString()],
            },
          );
        });

      final info = AppVersionInfo(
        versionCode: 31,
        versionName: '1.3.1',
        publishDate: '2026-12-06',
        releaseNotes: 'windows uac cancel session',
        platforms: {
          'windows': PlatformUpdateInfo(
            downloadUrl: 'https://cdn.example.com/test/w4_setup.exe',
            fileSize: totalSize,
            sha256: validSha,
          ),
        },
      );

      final theme = ThemeProvider();
      addTearDown(theme.dispose);

      Future<void> pumpTransitions() async {
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      // 1) 下载完成后挂起在 UAC 确认期间
      final updateFuture = service.executePlatformUpdate(
        info,
        onProgress: (_, [__]) {},
      );
      final waitUacDeadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(waitUacDeadline) &&
          service.activeDownload.value?.speedText != '正在唤起安装程序...') {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)),
        );
        await tester.pump(const Duration(milliseconds: 20));
      }

      expect(service.activeDownload.value, isNotNull);
      expect(service.activeDownload.value!.speedText, '正在唤起安装程序...');

      // 等待 UAC 确认期间，同版本防重入锁依然保持有效
      await expectLater(
        service.executePlatformUpdate(info, onProgress: (_, [__]) {}),
        throwsStateError,
      );

      // 2) 在安装阶段重开 UpdateDialog 接管，随后模拟用户取消 UAC (launchInstaller == false)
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
      await pumpTransitions();
      expect(find.text('高速下载中...'), findsOneWidget);

      uacGate.complete(false);
      await expectLater(
        updateFuture,
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'INSTALL_CANCELLED'),
        ),
      );
      await pumpTransitions();

      expect(service.activeDownload.value, isNull);
      expect(service.lastDownloadError, isA<PlatformException>());
      expect(find.text('重试更新'), findsOneWidget);
      expect(find.textContaining('取消安装授权'), findsWidgets);
      expect(find.textContaining('下载完成'), findsNothing);
      expect(find.textContaining('已唤起安装程序'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
    });

    test('3. resolvePlatformInfo 按 Override 解析目标平台配置（fileSize 与 installMode）',
        () {
      const info = AppVersionInfo(
        versionCode: 32,
        versionName: '1.3.2',
        publishDate: '2026-12-06',
        releaseNotes: 'platform info resolve',
        platforms: {
          'android': PlatformUpdateInfo(
            downloadUrl: 'https://cdn.example.com/app.apk',
            fileSize: 512 * 1024,
            installMode: 'in_app_download',
          ),
          'macos': PlatformUpdateInfo(
            downloadUrl: 'https://cdn.example.com/app.dmg',
            fileSize: 2048 * 1024,
            installMode: 'browser',
          ),
        },
      );

      service.isAndroidOverride = true;
      expect(service.resolvePlatformInfo(info)?.fileSize, 512 * 1024);
      expect(service.resolvePlatformInfo(info)?.installMode, 'in_app_download');

      service.isAndroidOverride = false;
      service.isMacOsOverride = true;
      expect(service.resolvePlatformInfo(info)?.fileSize, 2048 * 1024);
      expect(service.resolvePlatformInfo(info)?.installMode, 'browser');

      service.isMacOsOverride = false;
      service.isWindowsOverride = true;
      expect(service.resolvePlatformInfo(info), isNull);
    });
  });
}
