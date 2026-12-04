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
  });

  group('内置四大落雪社区音源资产、引导兼容与换源联动测试', () {
    test('4 个随包落雪脚本均可正常读取、通过安全校验且无 Chakra 不兼容 ES2020 语法', () async {
      for (final item in LxSourceEngine.bundledRealScriptAssets) {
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

        final driver = LxCustomScriptDriver.fromScript(
          script,
          customId: item.id,
        );
        expect(driver.metadata.id, equals(item.id));
        expect(driver.metadata.name, isNotEmpty);
        expect(driver.isTemplatePlaceholder, isFalse);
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
        containsAll(LxSourceEngine.bundledRealScriptIds),
      );

      final visibleIds = engine.visibleSources.map((m) => m.id).toSet();
      expect(
        visibleIds,
        containsAll(LxSourceEngine.bundledRealScriptIds),
      );
      expect(visibleIds.contains('lx_sixyin'), isFalse);
      expect(visibleIds.contains('lx_huibq'), isFalse);
      expect(visibleIds.contains('lx_ikun'), isFalse);

      expect(StorageService.instance.getCustomScripts() ?? const [], isEmpty);

      expect(
        AudioPlayerService.formatSourceDisplayName('lx-lx_xinghai'),
        contains('星海'),
      );
      expect(
        AudioPlayerService.formatSourceDisplayName('lx_huanyin'),
        contains('幻音'),
      );
    });

    testWidgets('SourceSwitcherModal 在内置落雪源激活后展示可用源、解锁 QQ/咪咕并隐藏旧模板栏',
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
      expect(find.text('幻音音源'), findsOneWidget);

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
