import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../core/audio/audio_player_service.dart';
import '../core/audio/equalizer_manager.dart';
import '../core/audio/track_model.dart';
import '../core/sync/lan_sync_service.dart';
import '../core/sync/sync_data_model.dart';
import '../design_system/acoustic_mesh_glow.dart';
import '../design_system/mellow_image.dart';
import '../design_system/theme_provider.dart';
import '../design_system/tokens.dart';
import '../views/mobile/mobile_pages.dart';
import '../views/mobile/mobile_scenario_page.dart';
import '../views/mobile/mobile_sheets.dart';
import '../views/mobile/mobile_tabs.dart';

/// 移动端应用脚手架（4-Tab 常驻保活、强类型壳内导航栈、二段灵动岛悬浮覆盖、返回退后台触发系统超级岛）
class MobileScaffold extends StatefulWidget {
  const MobileScaffold({super.key});

  @override
  State<MobileScaffold> createState() => _MobileScaffoldState();
}

class _MobileScaffoldState extends State<MobileScaffold> {
  static const MethodChannel _windowChannel =
      MethodChannel('com.kline.mellow_music/window');

  int _currentTab = 0;
  final List<MobileSubPageRoute> _subPageStack = [];
  StreamSubscription<SyncSnapshot>? _snapshotSub;

  MobileSubPageRoute? get _topRoute =>
      _subPageStack.isEmpty ? null : _subPageStack.last;

  @override
  void initState() {
    super.initState();
    MellowDynamicIslandController.syncFromStorage();
    MellowDynamicIslandController.resetExpandedQuietly();

    // 冷启动禁止自动监听 0.0.0.0:23332，仅保留被动接收订阅；
    // LAN 服务端在用户主动打开局域网同步面板时按需启动。
    _snapshotSub =
        LanSyncService.instance.onSnapshotReceived.listen((incoming) async {
      if (!mounted) return;
      final player = context.read<AudioPlayerService>();
      final eq = EqualizerManager.instance;
      final local =
          SyncSnapshot.createFromAppState(player: player, eqManager: eq);
      final merged = local.merge(incoming);
      await SyncSnapshot.applyToAppState(merged, player: player, eqManager: eq);
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              '收到局域网设备无线快照！已智能合并 ${merged.favorites.length} 首红心、${merged.playlists.length} 个歌单',
            ),
            backgroundColor: Colors.teal.shade700,
          ),
        );
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _snapshotSub?.cancel();
    super.dispose();
  }

  void _pushRoute(MobileSubPageRoute route) {
    MellowDynamicIslandController.collapse();
    setState(() {
      _subPageStack.add(route);
    });
  }

  void _navigateToPage(String pageId, [String? extra]) {
    _pushRoute(MobileSubPageRoute.fromLegacy(pageId, extra));
  }

  void _openPlaylistDetail(MobilePlaylistDetailArgs args) {
    _pushRoute(
      MobileSubPageRoute(
        page: MobileSubPage.playlistDetail,
        playlistArgs: args,
      ),
    );
  }

  void _openArtistDetail(MobileArtistDetailArgs args) {
    _pushRoute(
      MobileSubPageRoute(
        page: MobileSubPage.artistDetail,
        artistArgs: args,
      ),
    );
  }

  void _popSubPage() {
    MellowDynamicIslandController.collapse();
    setState(() {
      if (_subPageStack.isNotEmpty) {
        _subPageStack.removeLast();
      }
    });
  }

  void _openFullPlayerSheet() {
    MellowDynamicIslandController.collapse();
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: false,
      backgroundColor: Colors.transparent,
      builder: (_) =>
          MobilePlayerBottomSheet(onClose: () => Navigator.of(context).pop()),
    );
  }

  Future<void> _moveAndroidTaskToBack() async {
    try {
      await _windowChannel.invokeMethod<bool>('moveTaskToBack');
    } catch (_) {
      // 无原生通道（如桌面预览/测试环境）静默兜底
    }
  }

  Widget _buildSubPageWidget(MobileSubPageRoute route) {
    switch (route.page) {
      case MobileSubPage.search:
        return MobileSearchPage(onBack: _popSubPage);
      case MobileSubPage.recommend:
        return MobileDailyRecommendPage(onBack: _popSubPage);
      case MobileSubPage.personalFm:
        return MobilePersonalFMPage(onBack: _popSubPage);
      case MobileSubPage.playlists:
        return MobilePlaylistSquarePage(
          onBack: _popSubPage,
          onOpenScenarios: () =>
              _pushRoute(const MobileSubPageRoute(page: MobileSubPage.scenarios)),
          onOpenPlaylistDetail: _openPlaylistDetail,
        );
      case MobileSubPage.scenarios:
        return MobileScenarioPlaylistPage(
          onBack: _popSubPage,
          onNavigatePage: _navigateToPage,
          onOpenPlaylistDetail: _openPlaylistDetail,
        );
      case MobileSubPage.toplist:
        return MobileToplistPage(
          onBack: _popSubPage,
          onSelectToplist: (chart) =>
              _openPlaylistDetail(MobilePlaylistDetailArgs.chart(chart)),
        );
      case MobileSubPage.playlistDetail:
        return MobileToplistDetailPage(
          chartName: route.legacyParam ?? route.playlistArgs?.title ?? '飙升榜',
          detailArgs: route.playlistArgs,
          onBack: _popSubPage,
        );
      case MobileSubPage.radio:
        return MobileRadioPage(onBack: _popSubPage);
      case MobileSubPage.artists:
        return MobileArtistsPage(
          onBack: _popSubPage,
          onSelectArtist: (name) => _openArtistDetail(
            MobileArtistDetailArgs(artistName: name),
          ),
          onSelectArtistDetail: _openArtistDetail,
        );
      case MobileSubPage.artistDetail:
        final a = route.artistArgs;
        return MobileArtistDetailPage(
          artistName: a?.artistName ?? route.legacyParam ?? '巫娜',
          artistId: a?.artistId ?? '',
          avatarUrl: a?.avatarUrl ?? '',
          bio: a?.bio ?? '',
          onBack: _popSubPage,
        );
      case MobileSubPage.local:
        return MobileLocalMusicPage(onBack: _popSubPage);
      case MobileSubPage.history:
        return MobileHistoryPage(onBack: _popSubPage);
      case MobileSubPage.favorites:
        return MobileFavoritesPage(onBack: _popSubPage);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final viewPaddingBottom = MediaQuery.viewPaddingOf(context).bottom;
    final hasSubPage = _subPageStack.isNotEmpty;
    final isPersonalFmActive = _topRoute?.page == MobileSubPage.personalFm;

    final overlayStyle = theme.isDarkMode
        ? const SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.light,
            statusBarBrightness: Brightness.dark,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarIconBrightness: Brightness.light,
          )
        : const SystemUiOverlayStyle(
            statusBarColor: Colors.transparent,
            statusBarIconBrightness: Brightness.dark,
            statusBarBrightness: Brightness.light,
            systemNavigationBarColor: Colors.transparent,
            systemNavigationBarIconBrightness: Brightness.dark,
          );

    return ValueListenableBuilder<bool>(
      valueListenable: MellowDynamicIslandController.enabledNotifier,
      builder: (context, islandEnabled, _) {
        return ValueListenableBuilder<bool>(
          valueListenable: MellowDynamicIslandController.isExpandedNotifier,
          builder: (context, isIslandExpanded, _) {
            return Selector<AudioPlayerService,
                ({bool hasTrack, bool isPlaying})>(
              selector: (_, p) => (
                hasTrack: p.currentTrack != null,
                isPlaying: p.isPlaying,
              ),
              builder: (context, playerMeta, _) {
                final bool hasFloatingDynamicIsland =
                    islandEnabled && playerMeta.hasTrack;
                final bool isAndroidBackgroundKeepAlive = !kIsWeb &&
                    defaultTargetPlatform == TargetPlatform.android &&
                    !hasSubPage &&
                    (playerMeta.isPlaying || playerMeta.hasTrack);
                final bool canPop = !isIslandExpanded &&
                    !hasSubPage &&
                    !isAndroidBackgroundKeepAlive;

                return AnnotatedRegion<SystemUiOverlayStyle>(
                  value: overlayStyle,
                  child: PopScope(
                    canPop: canPop,
                    onPopInvokedWithResult: (didPop, result) {
                      if (didPop) return;
                      if (isIslandExpanded) {
                        MellowDynamicIslandController.collapse();
                        return;
                      }
                      if (hasSubPage) {
                        _popSubPage();
                        return;
                      }
                      if (isAndroidBackgroundKeepAlive) {
                        _moveAndroidTaskToBack();
                      }
                    },
                    child: MobileShellNavScope(
                      pushRoute: _pushRoute,
                      popRoute: _popSubPage,
                      openFullPlayer: _openFullPlayerSheet,
                      hasFloatingDynamicIsland: hasFloatingDynamicIsland,
                      child: Scaffold(
                        resizeToAvoidBottomInset: false,
                        backgroundColor: theme.canvasColor,
                        body: Stack(
                          fit: StackFit.expand,
                          children: [
                            // 1. 全局弥散光晕背景
                            const Positioned.fill(child: AcousticMeshGlow()),

                            // 2. 主 4-Tab 视图（常驻保活不卸载状态，下钻子页时停帧节能）
                            Offstage(
                              offstage: hasSubPage,
                              child: TickerMode(
                                enabled: !hasSubPage,
                                child: SafeArea(
                                  bottom: false,
                                  child: IndexedStack(
                                    index: _currentTab,
                                    children: [
                                      MobileDiscoverTab(
                                        onNavigatePage: _navigateToPage,
                                        onOpenSearch: () => _pushRoute(
                                          const MobileSubPageRoute(
                                            page: MobileSubPage.search,
                                          ),
                                        ),
                                        onOpenPlaylistDetail:
                                            _openPlaylistDetail,
                                      ),
                                      MobileExploreTab(
                                        onNavigatePage: _navigateToPage,
                                      ),
                                      MobileLibraryTab(
                                        onNavigatePage: _navigateToPage,
                                        onOpenUserPlaylist: (pl) =>
                                            _openPlaylistDetail(
                                          MobilePlaylistDetailArgs.userPlaylist(
                                            pl,
                                          ),
                                        ),
                                      ),
                                      const MobileProfileTab(),
                                    ],
                                  ),
                                ),
                              ),
                            ),

                            // 3. 壳内强类型子页导航栈（各层历史状态保活，顶部灵动岛与底部 MiniPlayer 常驻）
                            if (hasSubPage)
                              Positioned.fill(
                                child: Builder(
                                  builder: (context) {
                                    final mq = MediaQuery.of(context);
                                    // 当悬浮灵动岛可见时，为壳内全部二级页统一下移顶部安全区 52dp，
                                    // 使 AppBar 整行清晰落于灵动岛胶囊之下，同时背景色贯通状态栏。
                                    final subPageMq = hasFloatingDynamicIsland
                                        ? mq.copyWith(
                                            padding: mq.padding.copyWith(
                                              top: mq.padding.top + 52.0,
                                            ),
                                            viewPadding: mq.viewPadding.copyWith(
                                              top: mq.viewPadding.top + 52.0,
                                            ),
                                          )
                                        : mq;
                                    return MediaQuery(
                                      data: subPageMq,
                                      child: Stack(
                                        fit: StackFit.expand,
                                        children: [
                                          for (int i = 0;
                                              i < _subPageStack.length;
                                              i++)
                                            Offstage(
                                              key: ValueKey('subpage_stack_$i'),
                                              offstage:
                                                  i != _subPageStack.length - 1,
                                              child: TickerMode(
                                                enabled:
                                                    i == _subPageStack.length - 1,
                                                child: _buildSubPageWidget(
                                                  _subPageStack[i],
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ),

                            // 4. 底部悬浮毛玻璃迷你播放条（私人 FM 页面自动隐藏防重复）
                            _MobileFloatingMiniPlayer(
                              bottom: (hasSubPage ? 16.0 : 72.0) +
                                  viewPaddingBottom,
                              hidden: isPersonalFmActive,
                              onOpenFullPlayer: _openFullPlayerSheet,
                            ),

                            // 5. 底部原生 4-Tab 毛玻璃导航栏（仅根 Tab 显示）
                            if (!hasSubPage)
                              _buildBottomTabBar(context, viewPaddingBottom),

                            // 6. 最顶层独立悬浮「二段式声波灵动岛」覆盖层（绝不挤压下方内容，全壳内子页常驻）
                            Positioned.fill(
                              child: MellowDynamicIslandOverlay(
                                onOpenFullPlayer: _openFullPlayerSheet,
                              ),
                            ),

                            // 7. 全局浮动播放通知胶囊（局部订阅 playbackNotice）
                            _MobilePlaybackNoticeBanner(
                              hasFloatingDynamicIsland:
                                  hasFloatingDynamicIsland,
                              hasSubPage: hasSubPage,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildBottomTabBar(BuildContext context, double bottomInset) {
    if (MediaQuery.viewInsetsOf(context).bottom > 0) {
      return const SizedBox.shrink();
    }
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        padding: EdgeInsets.only(bottom: bottomInset),
        decoration: BoxDecoration(
          color: MellowColors.canvas(isDark).withValues(alpha: 0.92),
          border: Border(
            top: BorderSide(
              color: theme.borderColor.withValues(alpha: 0.5),
              width: 0.8,
            ),
          ),
        ),
        child: SizedBox(
          height: 64,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _buildTabButton(0, '发现', Icons.explore_rounded, theme),
              _buildTabButton(1, '探索', Icons.grid_view_rounded, theme),
              _buildTabButton(2, '资料库', Icons.library_music_rounded, theme),
              _buildTabButton(3, '我的', Icons.person_rounded, theme),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTabButton(
      int index, String label, IconData icon, ThemeProvider theme) {
    final isSelected = _currentTab == index;

    return GestureDetector(
      onTap: () {
        MellowDynamicIslandController.collapse();
        setState(() {
          _currentTab = index;
          _subPageStack.clear();
        });
      },
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: isSelected
                  ? BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                    )
                  : null,
              child: Icon(
                icon,
                color: isSelected ? theme.accentColor : theme.textMuted,
                size: 22,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.normal,
                color: isSelected ? theme.accentColor : theme.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 独立局部订阅的底部悬浮毛玻璃胶囊播放条（仅局部订阅 positionListenable，消除每秒整树重建）
class _MobileFloatingMiniPlayer extends StatelessWidget {
  final double bottom;
  final bool hidden;
  final VoidCallback onOpenFullPlayer;

  const _MobileFloatingMiniPlayer({
    required this.bottom,
    required this.hidden,
    required this.onOpenFullPlayer,
  });

  @override
  Widget build(BuildContext context) {
    if (hidden) return const SizedBox.shrink();
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (isKeyboardOpen) return const SizedBox.shrink();

    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return Selector<
        AudioPlayerService,
        ({
          Track? track,
          bool isPlaying,
          bool isFav,
          int durationMs,
        })>(
      selector: (_, p) {
        final t = p.currentTrack;
        return (
          track: t,
          isPlaying: p.isPlaying,
          isFav: t != null && p.isFavorite(t.id),
          durationMs: p.duration.inMilliseconds,
        );
      },
      builder: (context, snap, _) {
        final track = snap.track;
        if (track == null) return const SizedBox.shrink();

        return Positioned(
          left: 14,
          right: 14,
          bottom: bottom,
          child: GestureDetector(
            key: const Key('mini_player_pill'),
            behavior: HitTestBehavior.opaque,
            onTap: onOpenFullPlayer,
            onVerticalDragEnd: (details) {
              final vy = details.primaryVelocity ?? 0;
              if (vy < -150) {
                onOpenFullPlayer();
              }
            },
            onHorizontalDragEnd: (details) {
              final vx = details.primaryVelocity ?? 0;
              if (vx < -150) {
                player.next();
              } else if (vx > 150) {
                player.previous();
              }
            },
            child: Container(
              clipBehavior: Clip.antiAlias,
              decoration: BoxDecoration(
                color: theme.cardColor.withValues(alpha: 0.95),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(
                  color: theme.borderColor.withValues(alpha: 0.6),
                  width: 0.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black
                        .withValues(alpha: theme.isDarkMode ? 0.35 : 0.1),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // 2px 极细进度条仅局部监听 positionListenable
                  ValueListenableBuilder<Duration>(
                    valueListenable: player.positionListenable,
                    builder: (context, pos, _) {
                      final totalMs = snap.durationMs;
                      final currMs = pos.inMilliseconds;
                      final progress = (totalMs > 0)
                          ? (currMs / totalMs).clamp(0.0, 1.0)
                          : 0.0;
                      return SizedBox(
                        height: 2.2,
                        child: LinearProgressIndicator(
                          value: progress,
                          backgroundColor:
                              theme.borderColor.withValues(alpha: 0.3),
                          valueColor:
                              AlwaysStoppedAnimation<Color>(theme.accentColor),
                        ),
                      );
                    },
                  ),
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    child: Row(
                      children: [
                        MellowImage(
                          url: track.coverUrl,
                          width: 38,
                          height: 38,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      track.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                        color: theme.textPrimary,
                                      ),
                                    ),
                                  ),
                                  if (isPreviewTrack(track)) ...[
                                    const SizedBox(width: 5),
                                    const MobilePreviewBadge(),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 2),
                              Text(
                                track.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: theme.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        // 传入完整 Track 实体收藏
                        IconButton(
                          key: const Key('mini_player_fav_button'),
                          icon: Icon(
                            snap.isFav
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            color: snap.isFav
                                ? const Color(0xFFEF4444)
                                : theme.textMuted,
                            size: 20,
                          ),
                          onPressed: () =>
                              player.toggleFavorite(track.id, track),
                          visualDensity: VisualDensity.compact,
                        ),
                        GestureDetector(
                          key: const Key('mini_player_play_button'),
                          onTap: () => player.togglePlay(),
                          child: Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: theme.accentColor,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color:
                                      theme.accentColor.withValues(alpha: 0.4),
                                  blurRadius: 6,
                                  offset: const Offset(0, 2),
                                ),
                              ],
                            ),
                            child: Icon(
                              snap.isPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 20,
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          key: const Key('mini_player_next_button'),
                          icon: const Icon(Icons.skip_next_rounded, size: 22),
                          color: theme.textSecondary,
                          onPressed: () => player.next(),
                          visualDensity: VisualDensity.compact,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 独立局部订阅的全局悬浮播放通知胶囊
class _MobilePlaybackNoticeBanner extends StatelessWidget {
  final bool hasFloatingDynamicIsland;
  final bool hasSubPage;

  const _MobilePlaybackNoticeBanner({
    required this.hasFloatingDynamicIsland,
    required this.hasSubPage,
  });

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, String?>(
      selector: (_, p) => p.playbackNotice,
      builder: (context, notice, _) {
        if (notice == null || notice.isEmpty) {
          return const SizedBox.shrink();
        }

        final topInset = MediaQuery.viewPaddingOf(context).top;
        final double bannerTop;
        if (hasSubPage) {
          // 二级子页内将提示胶囊置于 AppBar (56dp) 下方，避免遮挡返回图标与标题
          bannerTop = topInset +
              (hasFloatingDynamicIsland ? 52.0 : 0.0) +
              kToolbarHeight +
              6.0;
        } else {
          final islandBottom = hasFloatingDynamicIsland
              ? (topInset > 0 ? topInset + 38.0 : 42.0)
              : topInset;
          bannerTop = islandBottom + 10.0;
        }

        return Positioned(
          top: bannerTop,
          left: 16,
          right: 16,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B).withValues(alpha: 0.95),
                borderRadius: BorderRadius.circular(20),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.15),
                  width: 0.8,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.info_outline_rounded,
                      color: Colors.white, size: 16),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      notice,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 10),
                  GestureDetector(
                    onTap: () => player.clearPlaybackNotice(),
                    child: const Icon(Icons.close_rounded,
                        color: Colors.white70, size: 16),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
