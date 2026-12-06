import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:mellow_music/core/audio/audio_player_service.dart';
import 'package:mellow_music/core/audio/equalizer_manager.dart';
import 'package:mellow_music/core/audio/player_backend.dart';
import 'package:mellow_music/core/audio/track_model.dart';
import 'package:mellow_music/core/sources/lx_js_bridge.dart';
import 'package:mellow_music/core/sources/lx_script_runner.dart';
import 'package:mellow_music/core/sources/lx_script_sandbox.dart';
import 'package:mellow_music/core/sources/lx_source_model.dart';
import 'package:mellow_music/core/sources/online_music_service.dart';
import 'package:mellow_music/core/storage/storage_service.dart';
import 'package:mellow_music/design_system/mellow_image.dart';
import 'package:mellow_music/design_system/theme_provider.dart';
import 'package:mellow_music/navigation/mobile_scaffold.dart';
import 'package:mellow_music/views/common/modals.dart';
import 'package:mellow_music/views/mobile/mobile_tabs.dart';
import 'package:mellow_music/views/mobile/widgets/mellow_dynamic_island.dart';
import 'package:mellow_music/views/mobile/widgets/mobile_profile_sheets.dart';

/// 可控离线沙箱桥接：精确返回各自定义脚本专属静态音频直链，全程零外网 I/O
class _Wave6MockJsBridge implements LxJsBridge {
  final Map<String, String> urlBySourceId;
  final List<String> invokedSourceIds = [];

  _Wave6MockJsBridge(this.urlBySourceId);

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
          name: '网易云沙箱',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [
            AudioQuality.k128k,
            AudioQuality.k320k,
            AudioQuality.flac,
          ],
        ),
        'kw': LxSandboxSourceDeclaration(
          platformId: 'kw',
          name: '酷我沙箱',
          type: 'music',
          actions: ['musicUrl'],
          qualities: [
            AudioQuality.k128k,
            AudioQuality.k320k,
            AudioQuality.flac,
          ],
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
  }) async {
    invokedSourceIds.add(sourceId);
    final url = urlBySourceId[sourceId];
    if (url != null) {
      return LxSandboxActionResult(ok: true, data: url);
    }
    return const LxSandboxActionResult(ok: false, error: '未匹配曲目');
  }

  @override
  Future<void> disposeScript(String sourceId) async {}

  @override
  Future<void> disposeAll() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late NeteaseMusicService prevNetease;
  late ItunesMusicService prevItunes;
  late bool prevKuwo;

  const builtInAndPlaceholderIds = <String>{
    'mellow',
    'kw',
    'kg',
    'tx',
    'wy',
    'mg',
    'lx_official_builtin',
    'lx_default_aggregate',
    'lx_sixyin',
    'lx_huibq',
    'lx_ikun',
  };

  void cleanupExtraCustomDrivers() {
    final engine = LxSourceEngine.instance;
    final extraIds = engine.drivers.keys
        .where((id) => !builtInAndPlaceholderIds.contains(id))
        .toList();
    for (final id in extraIds) {
      engine.unregisterDriver(id);
    }
  }

  setUpAll(() {
    MellowImage.isInTest = true;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.instance.init();
    cleanupExtraCustomDrivers();
    await LxSourceEngine.instance.initFromStorage();

    await MellowDynamicIslandController.setEnabled(true);
    MellowDynamicIslandController.resetExpandedQuietly();
    EqualizerManager.instance.reset();
    EqualizerManager.instance.setEnabled(true);

    prevNetease = OnlineMusicService.neteaseService;
    prevItunes = OnlineMusicService.itunesService;
    prevKuwo = OnlineMusicService.enableKuwoSearch;

    OnlineMusicService.enableKuwoSearch = false;
    OnlineMusicService.clearUrlCache();
    OnlineMusicService.neteaseService = NeteaseMusicService(
      client: MockClient((_) async {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': 200,
              'result': {'songs': [], 'playlists': [], 'artists': []},
              'data': [],
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    OnlineMusicService.itunesService = ItunesMusicService(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'results': []}), 200),
      ),
    );
  });

  tearDown(() async {
    cleanupExtraCustomDrivers();
    OnlineMusicService.neteaseService = prevNetease;
    OnlineMusicService.itunesService = prevItunes;
    OnlineMusicService.enableKuwoSearch = prevKuwo;
    OnlineMusicService.clearUrlCache();

    await MellowDynamicIslandController.setEnabled(true);
    MellowDynamicIslandController.resetExpandedQuietly();
  });

  void configureMobileViewport(WidgetTester tester) {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Widget buildApp({
    required Widget child,
    required AudioPlayerService player,
    required ThemeProvider theme,
    EdgeInsets viewPadding = EdgeInsets.zero,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ThemeProvider>.value(value: theme),
        ChangeNotifierProvider<AudioPlayerService>.value(value: player),
        ChangeNotifierProvider<EqualizerManager>.value(
          value: EqualizerManager.instance,
        ),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          brightness: theme.isDarkMode ? Brightness.dark : Brightness.light,
          scaffoldBackgroundColor: theme.canvasColor,
        ),
        builder: (context, widget) {
          if (viewPadding == EdgeInsets.zero) return widget!;
          return MediaQuery(
            data: MediaQuery.of(context).copyWith(
              padding: viewPadding,
              viewPadding: viewPadding,
            ),
            child: widget!,
          );
        },
        home: child,
      ),
    );
  }

  Track makeTrack({
    String id = 'netease_666001',
    String title = '稻香',
    String artist = '周杰伦',
    String source = 'netease-online',
  }) {
    return Track(
      id: id,
      title: title,
      artist: artist,
      album: '魔杰座',
      coverUrl: '',
      duration: const Duration(minutes: 3, seconds: 43),
      source: source,
    );
  }

  // =========================================================================
  // 修复 1：顶部状态栏灵动岛遮罩 & 底部 MiniPlayer / 底栏 8dp 夹缝遮罩几何与渐变
  // =========================================================================
  group('Wave D 修复 1：MobileScaffold 顶部灵动岛与底部夹缝遮罩参数精准验证', () {
    testWidgets('有曲目+灵动岛+根底栏时，顶底 4 段渐变与几何高度完整封死重叠与 8dp 夹缝',
        (tester) async {
      configureMobileViewport(tester);
      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      // 注入当前曲目以激活灵动岛与底部悬浮 MiniPlayer
      player.playPlaylist([makeTrack()], startIndex: 0);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          viewPadding: const EdgeInsets.only(top: 32.0, bottom: 20.0),
          child: const MobileScaffold(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      // 1. 验证顶部灵动岛渐变遮罩
      final topFinder = find.byKey(const Key('mobile_top_island_scrim'));
      expect(topFinder, findsOneWidget);
      expect(tester.getSize(topFinder).height, closeTo(32.0 + 64.0, 0.1));

      final topBox = tester.widget<DecoratedBox>(topFinder);
      final topGrad =
          (topBox.decoration as BoxDecoration).gradient! as LinearGradient;
      expect(topGrad.begin, equals(Alignment.topCenter));
      expect(topGrad.end, equals(Alignment.bottomCenter));
      expect(topGrad.colors.length, equals(4));
      expect(topGrad.colors[0].a, closeTo(1.0, 0.01));
      expect(topGrad.colors[1].a, closeTo(0.98, 0.01));
      expect(topGrad.colors[2].a, closeTo(0.62, 0.01));
      expect(topGrad.colors[3].a, closeTo(0.0, 0.01));
      expect(topGrad.stops, equals(const [0.0, 0.62, 0.82, 1.0]));

      // 2. 验证底部 MiniPlayer + 底栏 8dp 夹缝遮罩
      final bottomFinder = find.byKey(const Key('mobile_bottom_bar_scrim'));
      expect(bottomFinder, findsOneWidget);
      expect(tester.getSize(bottomFinder).height, closeTo(152.0 + 20.0, 0.1));

      final bottomBox = tester.widget<DecoratedBox>(bottomFinder);
      final bottomGrad =
          (bottomBox.decoration as BoxDecoration).gradient! as LinearGradient;
      expect(bottomGrad.begin, equals(Alignment.bottomCenter));
      expect(bottomGrad.end, equals(Alignment.topCenter));
      expect(bottomGrad.colors.length, equals(4));
      expect(bottomGrad.colors[0].a, closeTo(1.0, 0.01));
      expect(bottomGrad.colors[1].a, closeTo(0.99, 0.01));
      expect(bottomGrad.colors[2].a, closeTo(0.72, 0.01));
      expect(bottomGrad.colors[3].a, closeTo(0.0, 0.01));
      expect(bottomGrad.stops, equals(const [0.0, 0.60, 0.84, 1.0]));

      // 3. 切入壳内搜索子页（!hasBottomNav && hasMiniPlayer）验证子页底部遮罩高度与 4 段渐变
      await tester.tap(find.textContaining('搜索歌曲'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(tester.getSize(bottomFinder).height, closeTo(96.0 + 20.0, 0.1));
      final subBottomBox = tester.widget<DecoratedBox>(bottomFinder);
      final subBottomGrad =
          (subBottomBox.decoration as BoxDecoration).gradient! as LinearGradient;
      expect(subBottomGrad.colors.length, equals(4));
      expect(subBottomGrad.stops, equals(const [0.0, 0.45, 0.78, 1.0]));

      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('无灵动岛且无 MiniPlayer 时，顶底遮罩切换为紧凑 3 段羽化高度',
        (tester) async {
      configureMobileViewport(tester);
      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);
      player.clearQueue();

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          viewPadding: const EdgeInsets.only(top: 28.0, bottom: 16.0),
          child: const MobileScaffold(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      final topFinder = find.byKey(const Key('mobile_top_island_scrim'));
      expect(tester.getSize(topFinder).height, closeTo(28.0 + 24.0, 0.1));
      final topGrad = (tester.widget<DecoratedBox>(topFinder).decoration
              as BoxDecoration)
          .gradient! as LinearGradient;
      expect(topGrad.colors.length, equals(3));
      expect(topGrad.stops, equals(const [0.0, 0.72, 1.0]));

      final bottomFinder = find.byKey(const Key('mobile_bottom_bar_scrim'));
      expect(tester.getSize(bottomFinder).height, closeTo(88.0 + 16.0, 0.1));
      final bottomGrad = (tester.widget<DecoratedBox>(bottomFinder).decoration
              as BoxDecoration)
          .gradient! as LinearGradient;
      expect(bottomGrad.colors.length, equals(3));
      expect(bottomGrad.stops, equals(const [0.0, 0.74, 1.0]));
    });
  });

  // =========================================================================
  // 修复 2：lx- 前缀剥离直切非主源自定义脚本 + 真名展示 + 精准生效中 + MellowToast
  // =========================================================================
  group('Wave D 修复 2：落雪自定义脚本 lx- 前缀剥离、真名显示与零 SnackBar 换源', () {
    const alphaScript = '''/*!
 * @id custom_alpha_demo
 * @name 星海无损真源
 * @description 支持网易云与酷我高保真直链解析
 * @version 1.2.0
 * @author StarAudio
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/alpha.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['flac'] } } });
''';

    const betaScript = '''/*!
 * @id custom_beta_demo
 * @name 极光独立脚本源
 * @description 独立的第二套自定义落雪沙箱脚本
 * @version 2.1.0
 * @author AuroraDev
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/beta.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['flac'] } } });
''';

    test('resolveAudioStreamFromSpecificSource 剥离 lx- 前缀精准命中非主源脚本，且绝不冒用空壳源',
        () async {
      final engine = LxSourceEngine.instance;
      final bridge = _Wave6MockJsBridge({
        'custom_alpha_demo': 'https://cdn.example.com/alpha_non_active.flac',
        'custom_beta_demo': 'https://cdn.example.com/beta_non_active.flac',
      });

      final alphaDriver = LxCustomScriptDriver.fromScript(
        alphaScript,
        customId: 'custom_alpha_demo',
        runner: LxScriptRunner(bridge: bridge),
      );
      final betaDriver = LxCustomScriptDriver.fromScript(
        betaScript,
        customId: 'custom_beta_demo',
        runner: LxScriptRunner(bridge: bridge),
      );
      await alphaDriver.initialize();
      await betaDriver.initialize();
      engine.registerDriver(alphaDriver);
      engine.registerDriver(betaDriver);

      // 故意保持主源为落雪官方内置聚合直连源，绝非 custom_alpha_demo / custom_beta_demo
      engine.setActiveSource('lx_official_builtin');
      expect(engine.activeSourceId, equals('lx_official_builtin'));

      // 1. 携带 lx- 前缀直点非主源脚本 custom_beta_demo，必须直接路由至 custom_beta_demo
      final resolvedBeta =
          await OnlineMusicService.resolveAudioStreamFromSpecificSource(
        '稻香',
        '周杰伦',
        'lx-custom_beta_demo',
        trackId: 'netease_666001',
      );
      expect(resolvedBeta, isNotNull);
      expect(
        resolvedBeta!.url,
        equals('https://cdn.example.com/beta_non_active.flac'),
      );
      expect(resolvedBeta.actualSource, equals('custom_beta_demo'));
      expect(bridge.invokedSourceIds, contains('custom_beta_demo'));

      // 2. 显式指定空壳模板源 lx_sixyin 或不存在的 lx- 前缀源，必须直接返回 null，不冒用其他源
      final placeholderRes =
          await OnlineMusicService.resolveAudioStreamFromSpecificSource(
        '稻香',
        '周杰伦',
        'lx_sixyin',
        trackId: 'netease_666001',
      );
      expect(placeholderRes, isNull);

      final missingLxRes =
          await OnlineMusicService.resolveAudioStreamFromSpecificSource(
        '稻香',
        '周杰伦',
        'lx-not_exists_script',
        trackId: 'netease_666001',
      );
      expect(missingLxRes, isNull);

      // 3. formatSourceDisplayName 直接返回自定义脚本真实 @name（带或不带 lx- 前缀）
      expect(
        AudioPlayerService.formatSourceDisplayName('custom_alpha_demo'),
        equals('星海无损真源'),
      );
      expect(
        AudioPlayerService.formatSourceDisplayName('lx-custom_beta_demo'),
        equals('极光独立脚本源'),
      );
      // 内置占位源与内置通道映射不受干扰
      expect(
        AudioPlayerService.formatSourceDisplayName('lx_sixyin'),
        equals('六音无损源'),
      );
      expect(
        AudioPlayerService.formatSourceDisplayName('kuwo-sq'),
        equals('酷我高保真'),
      );
    });

    testWidgets(
        'SourceSwitcherModal 仅单选高亮生效中的自定义脚本，直切另一脚本弹出 MellowToast 且零原生 SnackBar',
        (tester) async {
      configureMobileViewport(tester);
      final engine = LxSourceEngine.instance;
      final bridge = _Wave6MockJsBridge({
        'custom_alpha_demo': 'https://cdn.example.com/alpha_live.flac',
        'custom_beta_demo': 'https://cdn.example.com/beta_live.flac',
      });
      final alphaDriver = LxCustomScriptDriver.fromScript(
        alphaScript,
        customId: 'custom_alpha_demo',
        runner: LxScriptRunner(bridge: bridge),
      );
      final betaDriver = LxCustomScriptDriver.fromScript(
        betaScript,
        customId: 'custom_beta_demo',
        runner: LxScriptRunner(bridge: bridge),
      );
      await alphaDriver.initialize();
      await betaDriver.initialize();
      engine.registerDriver(alphaDriver);
      engine.registerDriver(betaDriver);
      engine.setActiveSource('lx_official_builtin');

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      final track = makeTrack(source: 'custom_alpha_demo');
      player.playPlaylist([track], startIndex: 0);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          child: Scaffold(
            body: Builder(
              builder: (hostCtx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showDialog<void>(
                      context: hostCtx,
                      builder: (_) => SourceSwitcherModal(track: track),
                    );
                  },
                  child: const Text('打开换源'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开换源'));
      await tester.pumpAndSettle();

      // 验证仅有 1 个「生效中」（custom_alpha_demo），不会多个 lx 脚本同时误亮
      expect(find.byType(SourceSwitcherModal), findsOneWidget);
      expect(find.text('生效中'), findsOneWidget);

      // 点击第二个非主源脚本「极光独立脚本源」
      await tester.tap(find.textContaining('极光独立脚本源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // 弹窗应关闭，且曲目已切换至 custom_beta_demo
      expect(find.byType(SourceSwitcherModal), findsNothing);
      expect(player.currentTrack?.source, equals('custom_beta_demo'));

      // 必须使用 showMellowToast 展示脚本真名「极光独立脚本源」，且全树零原生 SnackBar
      expect(find.byType(SnackBar), findsNothing);
      expect(find.textContaining('已成功切换至【极光独立脚本源】'), findsOneWidget);

      // 等待 Toast 淡出销毁内部 Timer，防止 pending timers
      await tester.pump(const Duration(seconds: 3));
    });
  });

  // =========================================================================
  // 修复 3：覆盖升级历史 custom_scripts 中的旧内置死链模板回流过滤与持久化净化
  // =========================================================================
  group('Wave D 修复 3：initFromStorage 自动过滤并净化历史遗留旧内置死链模板', () {
    test('历史持久化含旧版六音死链与 MellowLxCommunity 模板时自动净化并保留真实用户脚本',
        () async {
      const legacyDeadSixYin = '''/*!
 * @id lx_sixyin
 * @name 六音无损聚合源 (旧版死链)
 * @description 旧版本遗留死链脚本
 * @version 1.0.0
 * @author sixyin & Mellow Community
 */
const API_URL = 'https://legacy-dead-sixyin.example.com/music/url';
''';

      const legacyDefaultCommunity = '''/*!
 * @id legacy_old_agg_999
 * @name 旧版默认聚合源
 * @version 1.0.0
 * @author MellowLxCommunity
 */
const API_URL = 'https://legacy-dead-default.example.com/music/url';
''';

      const userOwnValidScript = '''/*!
 * @id user_keep_clean_01
 * @name 用户自研纯净源
 * @description 用户手动导入的真实脚本必须保留
 * @version 3.0.0
 * @author IndependentUser
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/user.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['flac'] } } });
''';

      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      await StorageService.instance.saveCustomScripts([
        legacyDeadSixYin,
        legacyDefaultCommunity,
        userOwnValidScript,
      ]);

      final freshEngine = LxSourceEngine();
      addTearDown(freshEngine.dispose);
      await freshEngine.initFromStorage();

      // 1. lx_sixyin 必须为新版干净空壳占位模板，不得携带旧死链端点
      final sixyin = freshEngine.getDriver('lx_sixyin') as LxCustomScriptDriver?;
      expect(sixyin, isNotNull);
      expect(sixyin!.isTemplatePlaceholder, isTrue);
      expect(sixyin.endpoint, isNull);

      // 2. MellowLxCommunity 旧死链脚本被彻底拦截不注册
      expect(freshEngine.getDriver('legacy_old_agg_999'), isNull);

      // 3. 用户自己的真实脚本完好保留
      final userDriver =
          freshEngine.getDriver('user_keep_clean_01') as LxCustomScriptDriver?;
      expect(userDriver, isNotNull);
      expect(userDriver!.metadata.name, equals('用户自研纯净源'));
      expect(userDriver.isTemplatePlaceholder, isFalse);

      // 4. 本地存储已被 _persistCustomScripts() 自动覆写净化，只剩用户真实脚本
      final persisted = StorageService.instance.getCustomScripts() ?? const [];
      expect(persisted.length, equals(1));
      expect(persisted.first, contains('用户自研纯净源'));
      expect(persisted.any((s) => s.contains('legacy-dead-sixyin')), isFalse);
      expect(persisted.any((s) => s.contains('MellowLxCommunity')), isFalse);
    });
  });

  // =========================================================================
  // 修复 4：单行块注释 parseScriptHeader 严格截断防吞源码 + 换源弹窗描述限高
  // =========================================================================
  group('Wave D 修复 4：parseScriptHeader 单行块注释防吞正文 & 弹窗描述 maxLines 保护', () {
    test('单行块注释紧跟整篇 JS 正文时精确提取各字段，绝不吞入代码', () {
      const oneLineBlockScript =
          "/*! @name 单行紧凑源 @description 高速无损解析 @version 2.4.1 @author SingleLineDev */ const { EVENT_NAMES, on, send } = globalThis.lx; on(EVENT_NAMES.request, async ({ info }) => ({ url: 'https://cdn.example.com/' + info.musicInfo.songmid + '.flac' }));";

      final meta = LxScriptRunner.parseScriptHeader(oneLineBlockScript);
      expect(meta.name, equals('单行紧凑源'));
      expect(meta.description, equals('高速无损解析'));
      expect(meta.version, equals('2.4.1'));
      expect(meta.author, equals('SingleLineDev'));
      expect(meta.name.contains('const'), isFalse);
      expect(meta.description.contains('globalThis'), isFalse);
      expect(meta.author.contains('*/'), isFalse);
    });

    test('单行块注释缺省字段不越界扫入正文干扰，连续 // 注释与超长字段安全裁剪', () {
      const minimalSingleLine =
          '/*! @name 极简源 */ const a = 1; // @description 正文干扰绝对不能被读取';
      final m1 = LxScriptRunner.parseScriptHeader(minimalSingleLine);
      expect(m1.name, equals('极简源'));
      expect(m1.description, equals('第三方导入的音乐解析脚本'));

      const slashHeader = '''
// @name 双斜杠源
// @description 简洁双斜杠头部描述
// @version 0.8.8
const api = 'https://cdn.example.com'; // @author 干扰作者
''';
      final m2 = LxScriptRunner.parseScriptHeader(slashHeader);
      expect(m2.name, equals('双斜杠源'));
      expect(m2.description, equals('简洁双斜杠头部描述'));
      expect(m2.version, equals('0.8.8'));
      expect(m2.author, equals('Community'));

      final overlongName = '超' * 90;
      final overlongDesc = '描' * 260;
      final overlongScript =
          '/*!\n * @name $overlongName\n * @description $overlongDesc\n */\nconst x = 1;';
      final m3 = LxScriptRunner.parseScriptHeader(overlongScript);
      expect(m3.name.length, lessThanOrEqualTo(60));
      expect(m3.description.length, lessThanOrEqualTo(200));

      // 多块前置注释（模拟 customId 注入前缀）完整兼容
      const multiHeader =
          '/*! @id lx_sixyin */\n/*!\n * @name 六音聚合源\n * @version 1.2.1\n */\nconst k = 1;';
      final m4 = LxScriptRunner.parseScriptHeader(multiHeader);
      expect(m4.id, equals('lx_sixyin'));
      expect(m4.name, equals('六音聚合源'));
      expect(m4.version, equals('1.2.1'));
    });

    testWidgets('SourceSwitcherModal 列表项描述强制 maxLines: 2 且 ellipsis 防撑爆',
        (tester) async {
      configureMobileViewport(tester);
      final longDesc = List.filled(25, '这是一段非常长的音源脚本描述说明').join('，');
      final longDescScript = '''/*!
 * @id custom_long_desc_01
 * @name 长描述测试源
 * @description $longDesc
 * @version 1.0.0
 * @author Tester
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/a.mp3' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['320k'] } } });
''';
      LxSourceEngine.instance
          .importScript(longDescScript, customId: 'custom_long_desc_01');

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          child: Scaffold(
            body: SourceSwitcherModal(track: makeTrack()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final descFinder = find.textContaining('这是一段非常长的音源脚本描述说明');
      expect(descFinder, findsOneWidget);
      final descWidget = tester.widget<Text>(descFinder);
      expect(descWidget.maxLines, equals(2));
      expect(descWidget.overflow, equals(TextOverflow.ellipsis));
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // 修复 5：移动端 _MobileSourceManagerSheet 空壳防误选与卸载二次确认
  // =========================================================================
  group('Wave D 修复 5：移动端音源管理面板空壳模板防误选与自定义脚本卸载删除', () {
    testWidgets('点击空壳占位模板拦截切源并弹错误轻提示；点击自定义脚本卸载按钮走二次确认并移除',
        (tester) async {
      configureMobileViewport(tester);
      final engine = LxSourceEngine.instance;
      const removableScript = '''/*!
 * @id mobile_del_custom_01
 * @name 移动端待卸载真源
 * @description 真实落雪沙箱测试源
 * @version 1.0.0
 * @author MobileTester
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/m.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      engine.importScript(removableScript, customId: 'mobile_del_custom_01');
      engine.setActiveSource('kw');

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          child: Scaffold(
            body: Builder(
              builder: (hostCtx) => Center(
                child: ElevatedButton(
                  onPressed: () => showMobileSourceManagerSheet(hostCtx),
                  child: const Text('打开音源管理'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开音源管理'));
      await tester.pumpAndSettle();

      expect(find.text('数据源与解析脚本管理'), findsOneWidget);

      // 1. 滚动到空壳占位源（六音无损聚合源），验证「未配端点 · 模板」徽标、0.68 置灰、无卸载按钮及点击拦截
      final listViewFinder = find.byType(Scrollable).first;
      await tester.scrollUntilVisible(
        find.textContaining('六音无损聚合源'),
        180,
        scrollable: listViewFinder,
      );
      await tester.pumpAndSettle();

      expect(find.text('未配端点 · 模板'), findsWidgets);
      expect(find.byKey(const Key('mobile_delete_source_lx_sixyin')),
          findsNothing);

      final sixyinOpacity = tester.widget<Opacity>(
        find
            .ancestor(
              of: find.textContaining('六音无损聚合源'),
              matching: find.byType(Opacity),
            )
            .first,
      );
      expect(sixyinOpacity.opacity, closeTo(0.68, 0.01));

      await tester.tap(find.textContaining('六音无损聚合源'));
      await tester.pump(const Duration(milliseconds: 250));

      // 主源未被误切换，仍为 kw，且弹出 MellowToast 错误提示
      expect(engine.activeSourceId, equals('kw'));
      expect(
        find.text('该项为空白模板占位，请先点击右上角「导入脚本」加载真实音源'),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);

      // 2. 滚动到自定义脚本，验证「JS 沙箱」徽标与卸载按钮，走 MobileConfirmDialog 确认删除
      await tester.scrollUntilVisible(
        find.text('移动端待卸载真源'),
        180,
        scrollable: listViewFinder,
      );
      await tester.pumpAndSettle();

      expect(find.text('JS 沙箱'), findsWidgets);
      final deleteBtnFinder =
          find.byKey(const Key('mobile_delete_source_mobile_del_custom_01'));
      expect(deleteBtnFinder, findsOneWidget);

      await tester.tap(deleteBtnFinder);
      await tester.pumpAndSettle();

      // 验证二次确认弹窗弹出
      expect(find.text('卸载自定义音源'), findsOneWidget);
      expect(find.textContaining('确定卸载「移动端待卸载真源」'), findsOneWidget);

      // 点击确认卸载
      await tester.tap(find.text('卸载'));
      await tester.pump(const Duration(milliseconds: 300));

      expect(engine.getDriver('mobile_del_custom_01'), isNull);
      expect(find.text('已卸载自定义音源「移动端待卸载真源」'), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      // 清理 Toast Timer
      await tester.pump(const Duration(seconds: 3));
    });
  });

  // =========================================================================
  // 修复 6：发现页「私人漫游 FM」徽章错别字修复为「无限漫游」
  // =========================================================================
  group('Wave D 修复 6：发现页私人漫游 FM 徽章文案与全仓零「无线漫游」巡检', () {
    testWidgets('MobileDiscoverTab 私人漫游 FM 徽章展示「无限漫游」而非「无线漫游」',
        (tester) async {
      configureMobileViewport(tester);
      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          child: Scaffold(
            body: MobileDiscoverTab(
              onNavigatePage: (_, [__]) {},
              onOpenSearch: () {},
              onOpenPlaylistDetail: (_) {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('私人漫游 FM'), findsOneWidget);
      expect(find.text('无限漫游'), findsOneWidget);
      expect(find.text('无线漫游'), findsNothing);
    });

    test('lib/ 目录所有源码均无「无线漫游」错别字残留', () {
      final libDir = Directory('lib');
      expect(libDir.existsSync(), isTrue);

      final offenders = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          final content = entity.readAsStringSync();
          if (content.contains('无线漫游')) {
            offenders.add(entity.path);
          }
        }
      }
      expect(offenders, isEmpty, reason: '发现残留错别字「无线漫游」的文件: $offenders');
    });
  });

  // =========================================================================
  // 修复 7 (Wave E D2-1 & D2-2 专项回归)：默认有效主源迁移、屏蔽单测假源与多端一致性
  // =========================================================================
  group('Wave E D2-1 & D2-2：默认星海主源迁移、启停回退与移动端列表计数一致性', () {
    test('升级覆盖旧持久化 lx_default_aggregate / mellow / 空壳源 / 旧内置源自动迁移至 lx_xinghai',
        () async {
      for (final legacyId in [
        'lx_default_aggregate',
        LxPlatformId.mellow,
        'lx_sixyin',
        'lx_huibq',
        'lx_ikun',
        'lx_official_builtin',
        'lx_changqing',
        'lx_huanyin',
      ]) {
        SharedPreferences.setMockInitialValues({});
        await StorageService.instance.init();
        await StorageService.instance.saveActiveSourceId(legacyId);

        final freshEngine = LxSourceEngine();
        addTearDown(freshEngine.dispose);
        await freshEngine.initFromStorage();

        expect(
          freshEngine.activeSourceId,
          equals('lx_xinghai'),
          reason: '历史持久化主源 $legacyId 必须自动迁移至 lx_xinghai',
        );
        expect(
          StorageService.instance.getActiveSourceId(),
          equals('lx_xinghai'),
        );
      }

      // 真实外部用户脚本作为主源时，冷启动后必须完整保留而不被误覆盖
      const realCustomScript = '''/*!
 * @id user_valid_keep_active
 * @name 保留的真实自定义主源
 * @version 1.0.0
 * @author RealUser
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/keep.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      SharedPreferences.setMockInitialValues({});
      await StorageService.instance.init();
      await StorageService.instance.saveCustomScripts([realCustomScript]);
      await StorageService.instance.saveActiveSourceId('user_valid_keep_active');

      final keepEngine = LxSourceEngine();
      addTearDown(keepEngine.dispose);
      await keepEngine.initFromStorage();
      expect(keepEngine.activeSourceId, equals('user_valid_keep_active'));
    });

    testWidgets(
        '切主源至 kw 后在移动端面板点击落雪官方内置音源顺畅切回，且卸载/停用自定义主源自动回退至 lx_official_builtin',
        (tester) async {
      configureMobileViewport(tester);
      final engine = LxSourceEngine.instance;
      addTearDown(() {
        engine.setSourceEnabled('lx_official_builtin', true);
        engine.setActiveSource('lx_official_builtin');
      });

      // 1. 导入自定义主源并激活 -> 卸载后必须平滑回退到真实可用的 lx_official_builtin
      const customPrimaryScript = '''/*!
 * @id d2_custom_primary_01
 * @name D2 临时自定义主源
 * @version 1.0.0
 * @author Tester
 */
const { EVENT_NAMES, on, send } = globalThis.lx;
on(EVENT_NAMES.request, async () => ({ url: 'https://cdn.example.com/d2.flac' }));
send(EVENT_NAMES.inited, { status: true, sources: { wy: { actions: ['musicUrl'], qualitys: ['flac'] } } });
''';
      engine.importScript(customPrimaryScript, customId: 'd2_custom_primary_01');
      engine.setActiveSource('d2_custom_primary_01');
      expect(engine.activeSourceId, equals('d2_custom_primary_01'));

      engine.unregisterDriver('d2_custom_primary_01');
      expect(engine.activeSourceId, equals('lx_official_builtin'));
      expect(
        StorageService.instance.getActiveSourceId(),
        equals('lx_official_builtin'),
      );

      // 2. 验证 lx_official_builtin 启停开关持久化更新后仍为 LxOfficialSourceDriver
      engine.setSourceEnabled('lx_official_builtin', false);
      expect(
        engine.getDriver('lx_official_builtin')!.metadata.isEnabled,
        isFalse,
      );
      expect(
        engine.getDriver('lx_official_builtin')!.runtimeType.toString(),
        equals('LxOfficialSourceDriver'),
      );
      expect(engine.activeSourceId, isNot(equals(LxPlatformId.mellow)));
      engine.setSourceEnabled('lx_official_builtin', true);
      expect(
        engine.getDriver('lx_official_builtin')!.metadata.isEnabled,
        isTrue,
      );

      // 3. 切主源至 kw，并在移动端面板点击第一项「落雪官方内置音源 (多平台聚合)」顺畅切回
      engine.setActiveSource(LxPlatformId.kw);
      expect(engine.activeSourceId, equals(LxPlatformId.kw));

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          child: Scaffold(
            body: Builder(
              builder: (hostCtx) => Center(
                child: ElevatedButton(
                  onPressed: () => showMobileSourceManagerSheet(hostCtx),
                  child: const Text('打开音源面板'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('打开音源面板'));
      await tester.pumpAndSettle();

      expect(find.text('落雪官方内置音源 (多平台聚合)'), findsOneWidget);
      expect(find.text('官方直连'), findsOneWidget);

      await tester.tap(find.text('落雪官方内置音源 (多平台聚合)'));
      await tester.pump(const Duration(milliseconds: 250));

      expect(engine.activeSourceId, equals('lx_official_builtin'));
      expect(find.text('当前主源: 落雪官方源'), findsOneWidget);
      expect(
        find.text('已切换主音源为「落雪官方内置音源 (多平台聚合)」'),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);

      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('移动端「我的」页计数与数据源管理弹层列表严格剔除润音内置基准源且数量 100% 一致',
        (tester) async {
      configureMobileViewport(tester);
      final engine = LxSourceEngine.instance;
      final expectedVisible = engine.visibleSources;
      expect(
        expectedVisible.any(
          (s) => s.id == LxPlatformId.mellow || s.id == 'lx_default_aggregate',
        ),
        isFalse,
      );
      expect(expectedVisible.length, lessThan(engine.sources.length));

      final theme = ThemeProvider();
      final player = AudioPlayerService(backend: InMemoryAudioPlayerBackend());
      addTearDown(player.dispose);

      await tester.pumpWidget(
        buildApp(
          player: player,
          theme: theme,
          child: const Scaffold(
            body: MobileProfileTab(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      // 1. 「我的」页副标题显示的音源数量必须等于 visibleSources.length，主源显示当前活跃源名
      final activeName =
          AudioPlayerService.formatSourceDisplayName(engine.activeSourceId);
      final expectedSubtitle =
          '当前主源：$activeName · 共 ${expectedVisible.length} 个音源';
      await tester.scrollUntilVisible(
        find.byKey(const Key('profile_source_manager_tile')),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text(expectedSubtitle), findsOneWidget);

      // 2. 点开数据源弹层，校验列表总量与逐项剔除假源一致性
      await tester.tap(find.byKey(const Key('profile_source_manager_tile')));
      await tester.pumpAndSettle();

      final listFinder = find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(ListView),
      );
      expect(listFinder, findsOneWidget);
      final listView = tester.widget<ListView>(listFinder);
      expect(listView.semanticChildCount, equals(expectedVisible.length));

      // 首屏即不包含润音内置基准源与空壳默认聚合源，且首项为落雪官方内置音源
      expect(find.text('润音内置基准源'), findsNothing);
      expect(find.text('默认落雪聚合音源'), findsNothing);
      expect(find.text('落雪官方内置音源 (多平台聚合)'), findsOneWidget);

      // 滚动到底部核查全列表没有任何假源漏网
      final sheetScrollable = find.descendant(
        of: find.byType(BottomSheet),
        matching: find.byType(Scrollable),
      );
      for (int i = 0; i < 6; i++) {
        await tester.drag(sheetScrollable.first, const Offset(0, -300));
        await tester.pump(const Duration(milliseconds: 80));
        expect(find.text('润音内置基准源'), findsNothing);
        expect(find.text('默认落雪聚合音源'), findsNothing);
      }
    });
  });
}
