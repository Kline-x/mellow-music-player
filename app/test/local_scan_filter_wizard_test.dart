import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/local_music_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/common/modals.dart';
import 'package:mellow_music/views/desktop/pages/desktop_library_pages.dart';
import 'package:mellow_music/views/mobile/pages/mobile_local_music_page.dart';

/// 构造指定秒数和字节大小的合法 PCM WAV 测试文件
void _writeTestWavFile(
  String filePath, {
  required int durationSeconds,
  int? padToMinBytes,
}) {
  const sampleRate = 44100;
  const byteRate = 176400; // 44100 * 2ch * 2bytes
  final dataSize = durationSeconds * byteRate;
  final wavHeader = ByteData(44);
  // "RIFF"
  wavHeader.setUint8(0, 0x52);
  wavHeader.setUint8(1, 0x49);
  wavHeader.setUint8(2, 0x46);
  wavHeader.setUint8(3, 0x46);
  wavHeader.setUint32(4, 36 + dataSize, Endian.little);
  // "WAVE"
  wavHeader.setUint8(8, 0x57);
  wavHeader.setUint8(9, 0x41);
  wavHeader.setUint8(10, 0x56);
  wavHeader.setUint8(11, 0x45);
  // "fmt "
  wavHeader.setUint8(12, 0x66);
  wavHeader.setUint8(13, 0x6D);
  wavHeader.setUint8(14, 0x74);
  wavHeader.setUint8(15, 0x20);
  wavHeader.setUint32(16, 16, Endian.little);
  wavHeader.setUint16(20, 1, Endian.little);
  wavHeader.setUint16(22, 2, Endian.little);
  wavHeader.setUint32(24, sampleRate, Endian.little);
  wavHeader.setUint32(28, byteRate, Endian.little);
  wavHeader.setUint16(32, 4, Endian.little);
  wavHeader.setUint16(34, 16, Endian.little);
  // "data"
  wavHeader.setUint8(36, 0x64);
  wavHeader.setUint8(37, 0x61);
  wavHeader.setUint8(38, 0x74);
  wavHeader.setUint8(39, 0x61);
  wavHeader.setUint32(40, dataSize, Endian.little);

  final targetLen = (padToMinBytes != null && padToMinBytes > 44)
      ? padToMinBytes
      : 44;
  final bytes = Uint8List(targetLen);
  bytes.setRange(0, 44, wavHeader.buffer.asUint8List());
  File(filePath).writeAsBytesSync(bytes);
}

/// 写入指定大小（零填充）的占位音频文件
void _writeDummyFile(String filePath, int bytesLen) {
  final file = File(filePath);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(Uint8List(bytesLen));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const windowChannel = MethodChannel('com.kline.mellow_music/window');
  const androidAudioChannel =
      MethodChannel('com.kline.mellow_music/android_audio');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    final service = LocalMusicService.instance;
    service.debugForceAndroidOverride = null;
    service.debugForceDesktopOverride = null;
    service.debugHomeOverride = null;
    service.clearLocalTracks();
  });

  tearDown(() {
    final service = LocalMusicService.instance;
    service.debugForceAndroidOverride = null;
    service.debugForceDesktopOverride = null;
    service.debugHomeOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(androidAudioChannel, null);
  });

  group('1. LocalMusicService 16种格式、过滤规则持久化与候选扫描', () {
    test('supportedExtensions 完整支持 16 种格式且过滤配置正确读写 StorageService',
        () async {
      expect(LocalMusicService.supportedExtensions.length, 16);
      expect(
        LocalMusicService.supportedExtensions,
        containsAll([
          '.mp3',
          '.flac',
          '.wav',
          '.ogg',
          '.m4a',
          '.aac',
          '.ape',
          '.opus',
          '.wma',
          '.alac',
          '.aiff',
          '.aif',
          '.dsf',
          '.dff',
          '.amr',
          '.mid',
        ]),
      );

      final service = LocalMusicService.instance;
      final defaultCfg = service.getFilterConfig();
      expect(defaultCfg.mode, LocalExtensionFilterMode.whitelist);
      expect(defaultCfg.selectedExtensions.length, 16);
      expect(defaultCfg.minBytes, 64 * 1024);
      expect(defaultCfg.minDurationSec, 5);

      final customCfg = LocalScanFilterConfig(
        mode: LocalExtensionFilterMode.blacklist,
        selectedExtensions: {'.amr', '.mid'},
        customExtensions: LocalScanFilterConfig.parseCustomExtensions('WV, .Tak; dsf'),
        minBytes: 256 * 1024,
        minDurationSec: 15,
      );
      expect(customCfg.customExtensions, ['.wv', '.tak', '.dsf']);
      expect(await service.saveFilterConfig(customCfg), isTrue);

      final reloaded = service.getFilterConfig();
      expect(reloaded.mode, LocalExtensionFilterMode.blacklist);
      expect(reloaded.selectedExtensions, {'.amr', '.mid'});
      expect(reloaded.customExtensions, ['.wv', '.tak', '.dsf']);
      expect(reloaded.minBytes, 256 * 1024);
      expect(reloaded.minDurationSec, 15);

      // 切换模式应自动反演集合
      final switched = reloaded.switchMode(LocalExtensionFilterMode.whitelist);
      expect(switched.mode, LocalExtensionFilterMode.whitelist);
      expect(switched.selectedExtensions.contains('.flac'), isTrue);
      expect(switched.selectedExtensions.contains('.amr'), isFalse);
      expect(switched.selectedExtensions.contains('.mid'), isFalse);
    });

    test('scanCandidates 严格按白名单/黑名单、自定义后缀、最小体积与最短时长过滤并支持桌面 HOME 独立容错',
        () async {
      final tempRoot =
          Directory.systemTemp.createTempSync('mellow_wizard_scan_');
      addTearDown(() {
        if (tempRoot.existsSync()) {
          tempRoot.deleteSync(recursive: true);
        }
      });

      final musicDir = Directory(p.join(tempRoot.path, 'Music'))..createSync();
      final downloadsDir = Directory(p.join(tempRoot.path, 'Downloads'))
        ..createSync();
      final missingDirPath = p.join(tempRoot.path, 'NoPermissionOrMissing');

      // 写入各类合规与碎片文件
      _writeTestWavFile(
        p.join(musicDir.path, '试音 - 渡口10s.wav'),
        durationSeconds: 10,
        padToMinBytes: 120 * 1024,
      );
      _writeTestWavFile(
        p.join(musicDir.path, '提示音 - 短铃声2s.wav'),
        durationSeconds: 2,
        padToMinBytes: 120 * 1024,
      );
      _writeDummyFile(p.join(musicDir.path, '周杰伦 - 晴天.flac'), 180 * 1024);
      _writeDummyFile(p.join(musicDir.path, '碎片小文件.mp3'), 8 * 1024);
      _writeDummyFile(p.join(downloadsDir.path, '林俊杰 - 江南.ape'), 160 * 1024);
      _writeDummyFile(p.join(downloadsDir.path, '小众无损 - 采样.wv'), 150 * 1024);
      _writeDummyFile(p.join(downloadsDir.path, '录音 - 备忘.amr'), 140 * 1024);
      _writeDummyFile(p.join(downloadsDir.path, '封面图.jpg'), 200 * 1024);

      final service = LocalMusicService.instance;
      service.debugForceDesktopOverride = true;
      service.debugHomeOverride = tempRoot.path;
      await service.addScanDirectory(missingDirPath);

      final progressEvents = <(int, String)>[];

      // 1. 白名单模式（选定 .wav, .flac + 自定义 .wv，体积 >= 64KB，时长 >= 5s）
      final whitelistConfig = LocalScanFilterConfig(
        mode: LocalExtensionFilterMode.whitelist,
        selectedExtensions: {'.wav', '.flac'},
        customExtensions: const ['.wv'],
        minBytes: 64 * 1024,
        minDurationSec: 5,
      );
      final whitelistCandidates = await service.scanCandidates(
        config: whitelistConfig,
        onProgress: (count, dir) => progressEvents.add((count, dir)),
      );

      final whitelistNames = whitelistCandidates
          .map((c) => p.basename(c.filePath))
          .toList();
      expect(
        whitelistNames,
        unorderedEquals(['试音 - 渡口10s.wav', '周杰伦 - 晴天.flac', '小众无损 - 采样.wv']),
      );
      expect(whitelistNames, isNot(contains('提示音 - 短铃声2s.wav')));
      expect(whitelistNames, isNot(contains('碎片小文件.mp3')));
      expect(whitelistNames, isNot(contains('林俊杰 - 江南.ape')));
      expect(progressEvents, isNotEmpty);

      final flacCand =
          whitelistCandidates.firstWhere((c) => c.extension == '.flac');
      expect(flacCand.isLossless, isTrue);
      expect(flacCand.selected, isTrue);
      expect(flacCand.folderPath, musicDir.path);

      // 2. 黑名单模式（排除 .amr 与 .wav，体积 >= 64KB，时长 >= 5s）
      final blacklistConfig = LocalScanFilterConfig(
        mode: LocalExtensionFilterMode.blacklist,
        selectedExtensions: const {'.amr'},
        customExtensions: const ['.wav'],
        minBytes: 64 * 1024,
        minDurationSec: 5,
      );
      final blacklistCandidates =
          await service.scanCandidates(config: blacklistConfig);
      final blacklistNames = blacklistCandidates
          .map((c) => p.basename(c.filePath))
          .toList();
      expect(
        blacklistNames,
        unorderedEquals(['周杰伦 - 晴天.flac', '林俊杰 - 江南.ape']),
      );
      expect(blacklistNames, isNot(contains('封面图.jpg')));
      expect(blacklistNames, isNot(contains('录音 - 备忘.amr')));
      expect(blacklistNames, isNot(contains('试音 - 渡口10s.wav')));
    });

    test('Android MediaStore 权限申请与目录叠加规范化路径去重 + 批量导入移除持久化',
        () async {
      final tempDir =
          Directory.systemTemp.createTempSync('mellow_android_scan_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final dupFilePath = p.join(tempDir.path, '周杰伦 - 七里香.flac');
      final extraFilePath = p.join(tempDir.path, '陈奕迅 - 富士山下.dsf');
      _writeDummyFile(dupFilePath, 200 * 1024);
      _writeDummyFile(extraFilePath, 220 * 1024);

      bool permissionRequested = false;
      bool mediaStoreQueried = false;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(androidAudioChannel, (call) async {
        if (call.method == 'hasAudioPermission') return false;
        if (call.method == 'requestAudioPermission') {
          permissionRequested = true;
          return true;
        }
        return null;
      });

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(windowChannel, (call) async {
        if (call.method == 'queryMediaStoreAudio') {
          mediaStoreQueried = true;
          return [
            {
              'path': p.join(tempDir.path, '.', '周杰伦 - 七里香.flac'),
              'title': '七里香',
              'artist': '周杰伦',
              'album': '七里香',
              'durationMs': 299000,
              'sizeBytes': 32000000,
            },
            {
              'path': '/storage/emulated/0/Music/王菲 - 传奇.mp3',
              'title': '传奇',
              'artist': '王菲',
              'album': '传奇',
              'durationMs': 250000,
              'sizeBytes': 8500000,
            },
            {
              // 低于 5s 的短铃声应被过滤
              'path': '/storage/emulated/0/Notifications/ding.mp3',
              'title': 'ding',
              'artist': '',
              'album': '',
              'durationMs': 1500,
              'sizeBytes': 120000,
            },
          ];
        }
        return null;
      });

      final service = LocalMusicService.instance;
      service.debugForceAndroidOverride = true;
      await service.addScanDirectory(tempDir.path);

      final candidates = await service.scanCandidates(
        config: LocalScanFilterConfig.defaults(),
      );

      expect(permissionRequested, isTrue);
      expect(mediaStoreQueried, isTrue);
      // 七里香 (MediaStore 与目录重复，应规范化去重为1首) + 传奇 (MediaStore) + 富士山下 (目录补充)
      expect(candidates.length, 3);
      expect(
        candidates.where((c) => c.track.title == '七里香').length,
        1,
      );
      expect(
        candidates.any((c) => c.track.title == '富士山下' && c.isLossless),
        isTrue,
      );
      expect(
        candidates.any((c) => c.track.title == 'ding'),
        isFalse,
      );

      // 取消勾选其中一首再批量入库
      candidates.firstWhere((c) => c.track.title == '传奇').selected = false;
      final added = await service.importCandidates(candidates);
      expect(added, 2);
      expect(service.localTracks.length, 2);

      // 重复导入同一批应去重返回 0
      final addedAgain = await service.importCandidates(candidates);
      expect(addedAgain, 0);
      expect(service.localTracks.length, 2);

      // 批量移除验证与持久化恢复
      final toRemoveId =
          service.localTracks.firstWhere((t) => t.title == '七里香').id;
      final removedCount = await service.removeLocalTracksByIds({toRemoveId});
      expect(removedCount, 1);
      expect(service.localTracks.length, 1);

      service.loadFromStorage();
      expect(service.localTracks.length, 1);
      expect(service.localTracks.first.title, '富士山下');
    });

    test('scanDirectory 与 scanAllConfiguredDirectories 向后兼容', () async {
      final tempDir = Directory.systemTemp.createTempSync('mellow_compat_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      _writeDummyFile(p.join(tempDir.path, '张学友 - 吻别.opus'), 100 * 1024);

      final service = LocalMusicService.instance;
      final firstCount = await service.scanDirectory(tempDir.path);
      expect(firstCount, 1);

      _writeDummyFile(p.join(tempDir.path, 'Beyond - 情人.m4a'), 100 * 1024);
      final secondCount = await service.scanAllConfiguredDirectories();
      expect(secondCount, 1);
      expect(service.localTracks.length, 2);
    });
  });

  group('2. 跨端 LocalScanWizardModal 与双端本地曲库页面部件闭环测试', () {
    testWidgets('LocalScanWizardModal 桌面宽屏完整交互：配置->扫描->排除目录->仅选无损->导入',
        (tester) async {
      tester.view.physicalSize = const Size(1180, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final rootDir =
          Directory.systemTemp.createTempSync('mellow_wizard_ui_');
      addTearDown(() {
        if (rootDir.existsSync()) {
          rootDir.deleteSync(recursive: true);
        }
      });

      final folderA = Directory(p.join(rootDir.path, 'AlbumFLAC'))..createSync();
      final folderB = Directory(p.join(rootDir.path, 'PodcastMP3'))..createSync();
      _writeDummyFile(p.join(folderA.path, '周杰伦 - 晴天.flac'), 120 * 1024);
      _writeDummyFile(p.join(folderA.path, '林俊杰 - 曹操.mp3'), 120 * 1024);
      _writeDummyFile(p.join(folderB.path, '夜曲 - 钢琴版.ape'), 120 * 1024);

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
              body: Builder(
                builder: (ctx) => Center(
                  child: ElevatedButton(
                    onPressed: () {
                      showDialog<int>(
                        context: ctx,
                        builder: (_) => LocalScanWizardModal(
                          forceShowMacOsSandboxHint: true,
                          debugScanDirectories: [folderA.path, folderB.path],
                          debugIncludeSystemDirectories: false,
                          onPickNativeDirectory: () async => folderA.path,
                        ),
                      );
                    },
                    child: const Text('打开向导'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('打开向导'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('本地歌曲深度扫描向导'), findsOneWidget);
      expect(find.textContaining('macOS 沙箱授权提示'), findsOneWidget);

      // 1. 点击「+ 选择文件夹」添加扫描目录
      await tester.tap(find.text('+ 选择文件夹'));
      await tester.pumpAndSettle();
      expect(
        LocalMusicService.instance.scannedDirectories,
        contains(folderA.path),
      );

      // 2. 添加自定义后缀 .wv 并切换配置胶囊
      await tester.enterText(
        find.widgetWithText(
            TextField, '自定义后缀，如 .wv 或 tak（支持逗号/空格分隔）'),
        'wv',
      );
      await tester.tap(find.text('添加后缀'));
      await tester.pumpAndSettle();
      expect(
        LocalMusicService.instance.getFilterConfig().customExtensions,
        contains('.wv'),
      );

      // 3. 点击「开始深度扫描」进入预览区（等待真实 dart:io 文件系统异步扫描结束）
      await tester.tap(find.text('开始深度扫描'));
      await tester.pump();
      for (int i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('晴天').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('晴天'), findsOneWidget);
      expect(find.text('曹操'), findsOneWidget);
      expect(find.text('钢琴版'), findsOneWidget);
      expect(find.text('导入已勾选 (3 首)'), findsOneWidget);

      // 4. 点击文件夹胶囊排除 PodcastMP3 目录
      await tester.tap(find.text('PodcastMP3 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('钢琴版'), findsNothing);
      expect(find.text('导入已勾选 (2 首)'), findsOneWidget);

      // 5. 点击「仅选无损」，应仅剩晴天 (.flac) 被勾选
      await tester.tap(find.text('仅选无损'));
      await tester.pumpAndSettle();
      expect(find.text('导入已勾选 (1 首)'), findsOneWidget);

      // 6. 点击「导入已勾选 (1 首)」入库并关闭弹窗
      await tester.tap(find.text('导入已勾选 (1 首)'));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pumpAndSettle();
      expect(LocalMusicService.instance.localTracks.length, 1);
      expect(LocalMusicService.instance.localTracks.first.title, '晴天');

      // 排空 showMellowToast 定时器防止测试挂起 Timer 告警
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('LocalScanWizardModal 360x780 极窄移动端屏零溢出', (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = ThemeProvider();
      await tester.pumpWidget(
        ChangeNotifierProvider<ThemeProvider>.value(
          value: theme,
          child: const MaterialApp(
            home: Scaffold(
              body: LocalScanWizardModal(
                forceShowMacOsSandboxHint: true,
                debugScanDirectories: [],
                debugIncludeSystemDirectories: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('LocalScanDirectoryModal 可无缝跳转深度扫描向导', (tester) async {
      tester.view.physicalSize = const Size(960, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme),
            ChangeNotifierProvider<AudioPlayerService>.value(value: player),
          ],
          child: const MaterialApp(
            home: Scaffold(
              body: LocalScanDirectoryModal(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('扫描本地音频目录'), findsOneWidget);
      expect(find.text('深度扫描筛选向导'), findsOneWidget);

      await tester.tap(find.text('深度扫描筛选向导'));
      await tester.pumpAndSettle();
      expect(find.text('本地歌曲深度扫描向导'), findsOneWidget);
    });

    testWidgets('DesktopLocalMusicView 格式筛选胶囊与批量移除闭环', (tester) async {
      tester.view.physicalSize = const Size(1280, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('mellow_desk_lib_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      _writeDummyFile(p.join(tempDir.path, '邓紫棋 - 光年之外.flac'), 120 * 1024);
      _writeDummyFile(p.join(tempDir.path, '毛不易 - 消愁.mp3'), 120 * 1024);
      await tester.runAsync(
        () => LocalMusicService.instance.scanDirectory(tempDir.path),
      );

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
              body: DesktopLocalMusicView(onNavigate: (_, [__]) {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('全部 (2)'), findsOneWidget);
      expect(find.text('FLAC (1)'), findsOneWidget);
      expect(find.text('MP3 (1)'), findsOneWidget);

      // 按格式筛选
      await tester.tap(find.text('FLAC (1)'));
      await tester.pumpAndSettle();
      expect(find.text('光年之外'), findsOneWidget);
      expect(find.text('消愁'), findsNothing);

      // 批量管理 -> 全选 -> 移除
      await tester.tap(find.text('批量管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移除已选 (1)'));
      await tester.pumpAndSettle();

      // 确认移除弹窗
      await tester.tap(find.text('确认移除'));
      await tester.pumpAndSettle();

      expect(LocalMusicService.instance.localTracks.length, 1);
      expect(LocalMusicService.instance.localTracks.first.title, '消愁');

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    testWidgets('MobileLocalMusicPage 390x844 格式筛选胶囊、批量移除与向导入口验证',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('mellow_mob_lib_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      _writeDummyFile(p.join(tempDir.path, '周杰伦 - 稻香.flac'), 120 * 1024);
      _writeDummyFile(p.join(tempDir.path, '薛之谦 - 演员.mp3'), 120 * 1024);
      await tester.runAsync(
        () => LocalMusicService.instance.scanDirectory(tempDir.path),
      );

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
            home: MobileLocalMusicPage(onBack: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      expect(find.text('全部 (2)'), findsOneWidget);
      expect(find.text('FLAC (1)'), findsOneWidget);
      expect(find.text('MP3 (1)'), findsOneWidget);

      await tester.tap(find.text('MP3 (1)'));
      await tester.pumpAndSettle();
      expect(find.text('演员'), findsOneWidget);
      expect(find.text('稻香'), findsNothing);

      // 批量管理移除 MP3 歌曲
      await tester.tap(find.text('批量管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('移除已选 (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认移除'));
      await tester.pumpAndSettle();

      expect(LocalMusicService.instance.localTracks.length, 1);
      expect(LocalMusicService.instance.localTracks.first.title, '稻香');

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    });

    test('normalizeTrackPath 统一规范化 Android /sdcard 与 /storage/emulated/0 别名并生成一致稳定 ID', () {
      const p1 = '/storage/emulated/0/Music/E2E_FlacTone.flac';
      const p2 = '/sdcard/Music/E2E_FlacTone.flac';
      const p3 = '/storage/self/primary/Music/E2E_FlacTone.flac';
      const p4 = '/mnt/sdcard/Music/E2E_FlacTone.flac';

      expect(LocalMusicService.normalizeTrackPath(p2), p1);
      expect(LocalMusicService.normalizeTrackPath(p3), p1);
      expect(LocalMusicService.normalizeTrackPath(p4), p1);
      expect(
        LocalMusicService.buildStableTrackId(p1),
        equals(LocalMusicService.buildStableTrackId(p2)),
      );
      expect(
        LocalMusicService.buildStableTrackId(p1),
        equals(LocalMusicService.buildStableTrackId(p3)),
      );

      final service = LocalMusicService.instance;
      service.debugForceAndroidOverride = true;
      addTearDown(() => service.debugForceAndroidOverride = null);
      final dirs = service.resolveScanDirectories(
        customDirectories: ['/sdcard/Music', '/storage/emulated/0/Music'],
        includeSystemDirectories: true,
      );
      final normDirs = dirs.map(LocalMusicService.normalizeTrackPath).toList();
      expect(normDirs.toSet().length, normDirs.length);
      expect(normDirs.where((d) => d == '/storage/emulated/0/Music').length, 1);
    });
  });
}
