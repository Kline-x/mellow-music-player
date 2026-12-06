import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/lx_bootstrap.dart';
import 'package:mellow_music/core/sources/lx_js_bridge.dart';
import 'package:mellow_music/core/sources/lx_script_runner.dart';
import 'package:mellow_music/core/sources/lx_script_sandbox.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/views/common/modals/source_modals.dart';

class _FakeBundledJsBridge implements LxJsBridge {
  final Set<String> loadedIds = <String>{};

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<LxSandboxLoadResult> loadScript({
    required String sourceId,
    required String scriptJs,
    Map<String, dynamic>? scriptInfo,
    String? env,
  }) async {
    loadedIds.add(sourceId);
    final sources = <String, LxSandboxSourceDeclaration>{};
    for (final plat in const ['kw', 'wy', 'tx', 'kg', 'mg']) {
      sources[plat] = LxSandboxSourceDeclaration(
        platformId: plat,
        name: plat,
        type: 'music',
        actions: const ['musicUrl'],
        qualities: const [
          AudioQuality.k128k,
          AudioQuality.k320k,
          AudioQuality.flac,
          AudioQuality.flac24bit,
        ],
      );
    }
    return LxSandboxLoadResult(ok: true, sources: sources);
  }

  @override
  Future<LxSandboxActionResult> invokeAction({
    required String sourceId,
    required String source,
    required String action,
    required Map<String, dynamic> info,
  }) async {
    return LxSandboxActionResult(
      ok: true,
      data: 'https://cdn.example.com/$sourceId/$source.mp3',
    );
  }

  @override
  Future<void> disposeScript(String sourceId) async {
    loadedIds.remove(sourceId);
  }

  @override
  Future<void> disposeAll() async {
    loadedIds.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    LxJsBridge.setMockInstance(null);
    for (final id in LxSourceEngine.bundledRealScriptIds) {
      LxSourceEngine.instance.unregisterDriver(id);
    }
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
  });

  group('内置四大落雪社区音源资产、引导兼容与换源联动测试', () {
    test('4 大新随包落雪源清单对齐、已清除旧死源且 100% 明文兼容 Windows Chakra', () async {
      expect(
        LxSourceEngine.bundledRealScriptAssets.map((e) => e.id).toList(),
        equals(const ['lx_xinghai', 'lx_xigua', 'lx_yuxi', 'lx_qingliang']),
      );
      expect(
        LxSourceEngine.bundledRealScriptIds,
        equals({'lx_xinghai', 'lx_xigua', 'lx_yuxi', 'lx_qingliang'}),
      );
      expect(LxSourceEngine.bundledRealScriptIds.contains('lx_changqing'), isFalse);
      expect(LxSourceEngine.bundledRealScriptIds.contains('lx_huanyin'), isFalse);

      expect(File('assets/lx_sources/lx_changqing.js').existsSync(), isFalse);
      expect(File('assets/lx_sources/lx_huanyin.js').existsSync(), isFalse);

      for (final item in LxSourceEngine.bundledRealScriptAssets) {
        expect(
          File(item.assetPath).existsSync(),
          isTrue,
          reason: '${item.assetPath} 资产文件必须存在',
        );
        final script = await rootBundle.loadString(item.assetPath);
        expect(script.trim(), isNotEmpty, reason: '${item.id} 不应为空');
        expect(
          LxScriptRunner.hasSandboxEventHandlers(script),
          isTrue,
          reason: '${item.id} 必须注册落雪事件处理器',
        );
        expect(
          script.contains('?.'),
          isFalse,
          reason: '${item.id} 不应保留 Windows Chakra 不兼容的可选链 ?.',
        );
        expect(
          script.contains('??'),
          isFalse,
          reason: '${item.id} 不应保留 Windows Chakra 不兼容的空值合并 ??',
        );
        expect(
          RegExp(r'\beval\s*\(|Function\s*\(').hasMatch(script),
          isFalse,
          reason: '${item.id} 必须为 100% 明文脚本，不得包含动态混淆求值',
        );

        final driver = LxCustomScriptDriver.fromScript(
          script,
          customId: item.id,
        );
        expect(driver.metadata.id, equals(item.id));
        expect(driver.metadata.name, isNotEmpty);
        expect(driver.isTemplatePlaceholder, isFalse);

        expect(
          script.contains('wy-qjqq'),
          isFalse,
          reason: '${item.id} 全文不得残留已失效 wy-qjqq（含未启用定义）',
        );
        expect(
          script.contains('music.163.com/song/media/outer/url'),
          isFalse,
          reason: '${item.id} 不得残留外链重定向死链回退',
        );
        expect(
          script.contains('175.27.166.236'),
          isFalse,
          reason: '${item.id} 不得残留已废弃长青明文死 IP',
        );
        expect(
          script.contains('QISHUI_API_HTTP'),
          isFalse,
          reason: '${item.id} 不得残留 QISHUI_API_HTTP 明文死链配置',
        );

        if (item.id == 'lx_xigua') {
          expect(script.contains('sayqz.com'), isFalse, reason: 'lx_xigua 不得残留失效 sayqz.com 域名');
        }
        if (item.id == 'lx_xinghai' || item.id == 'lx_xigua' || item.id == 'lx_yuxi') {
          final timeoutMatches = RegExp(r'\btimeout\s*:\s*(\d+)').allMatches(script);
          expect(timeoutMatches, isNotEmpty, reason: '${item.id} 必须显式配置请求超时');
          for (final m in timeoutMatches) {
            final ms = int.parse(m.group(1)!);
            expect(
              ms,
              lessThanOrEqualTo(3500),
              reason: '${item.id} 超时配置 ${m.group(0)} 不得超过 3500ms（防阻塞 Dart 单源预算）',
            );
            if (item.id == 'lx_xinghai') {
              expect(
                ms,
                lessThanOrEqualTo(3000),
                reason: 'lx_xinghai 默认主源单跳超时 ${m.group(0)} 须 <= 3000ms 以保障三级域名容灾走通',
              );
            }
          }
        }
      }
    });

    test('LxBootstrap 引导脚本包含 console 垫片与回调异常保护', () {
      final js = LxBootstrap.buildBootstrapJs(
        env: 'desktop',
        sourceId: 'lx_xinghai',
      );
      expect(js, contains('ensureConsoleMethods'));
      expect(js, contains("'groupCollapsed'"));
      expect(js, contains("'groupEnd'"));
      expect(js, contains('try {\n      state.callback'));
    });

    test('initFromStorage 默认激活 lx_xinghai 且自动将旧默认 lx_official_builtin 及废弃旧源迁移为 lx_xinghai',
        () async {
      // 1. 全新冷启动：默认激活 lx_xinghai
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      final freshEngine = LxSourceEngine();
      addTearDown(freshEngine.dispose);
      await freshEngine.initFromStorage();
      expect(freshEngine.activeSourceId, equals('lx_xinghai'));
      expect(StorageService.instance.getActiveSourceId(), equals('lx_xinghai'));

      // 2. 覆盖升级老用户：旧默认 lx_official_builtin / lx_changqing / lx_huanyin 自动迁移为 lx_xinghai
      for (final legacyId in const [
        'lx_official_builtin',
        'lx_changqing',
        'lx_huanyin',
      ]) {
        SharedPreferences.setMockInitialValues({});
        await StorageService.instance.init();
        await StorageService.instance.saveActiveSourceId(legacyId);

        final migratedEngine = LxSourceEngine();
        addTearDown(migratedEngine.dispose);
        await migratedEngine.initFromStorage();

        expect(
          migratedEngine.activeSourceId,
          equals('lx_xinghai'),
          reason: '旧源 $legacyId 必须自动迁移为 lx_xinghai',
        );
        expect(StorageService.instance.getActiveSourceId(), equals('lx_xinghai'));
      }

      // 3. 已完成一次性迁移后，若用户手动切至其他合法源（如 lx_official_builtin 或 kw），重启不应被覆盖
      await StorageService.instance.saveActiveSourceId('lx_official_builtin');
      final preservedEngine = LxSourceEngine();
      addTearDown(preservedEngine.dispose);
      await preservedEngine.initFromStorage();
      expect(preservedEngine.activeSourceId, equals('lx_official_builtin'));
    });

    test('loadBundledRealScripts 激活 4 大落雪源、过滤旧失效模板且不污染本地自定义列表', () async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();

      final fakeBridge = _FakeBundledJsBridge();
      LxJsBridge.setMockInstance(fakeBridge);

      final engine = LxSourceEngine.instance;
      await engine.loadBundledRealScripts();

      expect(engine.hasActiveLxScriptDriver, isTrue);
      expect(engine.hasExternalCustomSource, isTrue);
      expect(
        fakeBridge.loadedIds,
        containsAll(const ['lx_xinghai', 'lx_xigua', 'lx_yuxi', 'lx_qingliang']),
      );

      final visibleIds = engine.visibleSources.map((m) => m.id).toSet();
      expect(
        visibleIds,
        containsAll(const ['lx_xinghai', 'lx_xigua', 'lx_yuxi', 'lx_qingliang']),
      );
      expect(visibleIds.contains('lx_changqing'), isFalse);
      expect(visibleIds.contains('lx_huanyin'), isFalse);
      expect(visibleIds.contains('lx_sixyin'), isFalse);
      expect(visibleIds.contains('lx_huibq'), isFalse);
      expect(visibleIds.contains('lx_ikun'), isFalse);

      expect(StorageService.instance.getCustomScripts() ?? const [], isEmpty);

      expect(
        AudioPlayerService.formatSourceDisplayName('lx-lx_xinghai'),
        equals('星海音乐源'),
      );
      expect(
        AudioPlayerService.formatSourceDisplayName('lx_xigua'),
        equals('西瓜聚合源'),
      );
      expect(
        AudioPlayerService.formatSourceDisplayName('lx_yuxi'),
        equals('屿溪音源'),
      );
      expect(
        AudioPlayerService.formatSourceDisplayName('lx_qingliang'),
        contains('轻量音源'),
      );
    });

    testWidgets('SourceSwitcherModal 在内置落雪源激活后展示 4 大新内置源、解锁 QQ/咪咕并隐藏旧模板栏',
        (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        await StorageService.instance.init();
        final fakeBridge = _FakeBundledJsBridge();
        LxJsBridge.setMockInstance(fakeBridge);
        await LxSourceEngine.instance.loadBundledRealScripts();
      });

      final track = mockPresetTracks.first;

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider(create: (_) => ThemeProvider()),
            ChangeNotifierProvider(
              create: (_) =>
                  AudioPlayerService(backend: InMemoryAudioPlayerBackend()),
            ),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: SourceSwitcherModal(track: track),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('可用 · 内置落雪源'), findsNWidgets(4));
      expect(find.text('星海音乐源'), findsOneWidget);
      expect(find.text('西瓜聚合源'), findsOneWidget);
      expect(find.text('屿溪音源'), findsOneWidget);
      expect(find.text('轻量音源（四平台多源并行）'), findsOneWidget);
      expect(find.text('幻音音源'), findsNothing);
      expect(find.text('长青音源'), findsNothing);
      expect(find.text('长青音乐源'), findsNothing);

      final scrollable = find
          .descendant(
            of: find.byType(SourceSwitcherModal),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.text('咪咕音乐 · 脚本调度源'),
        180,
        scrollable: scrollable,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('QQ音乐 · 脚本调度源'), findsOneWidget);
      expect(find.text('咪咕音乐 · 脚本调度源'), findsOneWidget);
      expect(find.text('可用 · 落雪脚本调度'), findsNWidgets(2));
      expect(find.text('高级脚本模板源'), findsNothing);
      expect(find.text('六音无损 · 模板占位源'), findsNothing);
    });
  });
}
