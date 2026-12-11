import 'dart:math';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/audio/audio_player_service.dart';
import '../../core/audio/track_model.dart';
import '../../core/services/remote_api_service.dart';
import '../../core/services/version_check_service.dart';
import '../../core/sources/daily_recommend_service.dart';
import '../../core/sources/explore_deduplicator.dart';
import '../../core/sources/lx_script_sandbox.dart';
import '../../core/sources/online_music_service.dart';
import '../../core/sources/scenario_playlist_service.dart';
import '../../core/storage/storage_service.dart';
import '../../core/sync/webdav_sync_service.dart';
import '../../core/window/desktop_floating_lyric_service.dart';
import '../../design_system/mellow_image.dart';
import '../../design_system/mellow_logo.dart';
import '../../design_system/mellow_toast.dart';
import '../../design_system/soft_button.dart';
import '../../design_system/soft_card.dart';
import '../../design_system/theme_provider.dart';
import '../../design_system/tokens.dart';
import '../common/modals.dart';
import '../common/update_dialog.dart';
import 'mobile_pages.dart';
import 'widgets/mobile_profile_sheets.dart';

/// 1. 移动端 Tab 1: 发现音乐 (MobileDiscoverTab)
class MobileDiscoverTab extends StatefulWidget {
  final Function(String pageId, [String? extra]) onNavigatePage;
  final VoidCallback onOpenSearch;
  final void Function(MobilePlaylistDetailArgs args)? onOpenPlaylistDetail;

  const MobileDiscoverTab({
    super.key,
    required this.onNavigatePage,
    required this.onOpenSearch,
    this.onOpenPlaylistDetail,
  });

  @override
  State<MobileDiscoverTab> createState() => _MobileDiscoverTabState();
}

class _MobileDiscoverTabState extends State<MobileDiscoverTab>
    with TickerProviderStateMixin {
  late final List<ImportedPlaylist> _fallbackPlaylists;
  late final AnimationController _dailyRefreshAnim;
  late final AnimationController _playlistRefreshAnim;
  bool _isRefreshingDaily = false;
  bool _isRefreshingPlaylists = false;

  @override
  void initState() {
    super.initState();
    _dailyRefreshAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _playlistRefreshAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _fallbackPlaylists = _buildFallbackPlaylists();
    if (!AudioPlayerService.isRunningInTest) {
      DailyRecommendService.instance.getDailyRecommendTracksAsync(limit: 30);
      DailyRecommendService.instance.getCuratedPlaylistsAsync(limit: 6);
    }
  }

  @override
  void dispose() {
    _dailyRefreshAnim.dispose();
    _playlistRefreshAnim.dispose();
    super.dispose();
  }

  List<ImportedPlaylist> _buildFallbackPlaylists() {
    final hotCover =
        toplistHotTracks.isNotEmpty ? toplistHotTracks.first.coverUrl : '';
    final newCover =
        toplistNewTracks.isNotEmpty ? toplistNewTracks.first.coverUrl : '';
    final originCover =
        toplistOriginTracks.isNotEmpty ? toplistOriginTracks.first.coverUrl : '';
    final surgeCover =
        toplistSurgeTracks.isNotEmpty ? toplistSurgeTracks.first.coverUrl : '';

    return [
      ImportedPlaylist(
        id: 'netease_3778678',
        title: '云音乐热歌榜 · 甄选精选集',
        coverUrl: hotCover,
        description: '全网超高人气的甄选流行歌曲，随旋律开启沉浸心流',
        trackCount: 200,
        tracks: List<Track>.from(toplistHotTracks),
      ),
      ImportedPlaylist(
        id: 'netease_3779629',
        title: '新歌风向标 · 官方新碟首发',
        coverUrl: newCover,
        description: '甄选每周最新华语高保真单曲与原创佳作',
        trackCount: 100,
        tracks: List<Track>.from(toplistNewTracks),
      ),
      ImportedPlaylist(
        id: 'netease_2884035',
        title: '宝藏原创榜 · 独立声学精粹',
        coverUrl: originCover,
        description: '挖掘极具生命力的小众优质旋律与好声音',
        trackCount: 100,
        tracks: List<Track>.from(toplistOriginTracks),
      ),
      ImportedPlaylist(
        id: 'netease_19723756',
        title: '官方飙升榜 · 今日潮流热浪',
        coverUrl: surgeCover,
        description: '100首每日急速上升的潜质金曲与爆款',
        trackCount: 98,
        tracks: List<Track>.from(toplistSurgeTracks),
      ),
    ];
  }

  Future<void> _refreshDailyTracks() async {
    if (_isRefreshingDaily) return;
    setState(() => _isRefreshingDaily = true);
    _dailyRefreshAnim.repeat();
    try {
      await DailyRecommendService.instance.getDailyRecommendTracksAsync(
        limit: 30,
        forceRefresh: true,
      );
    } finally {
      if (mounted) {
        _dailyRefreshAnim.stop();
        _dailyRefreshAnim.reset();
        setState(() => _isRefreshingDaily = false);
      }
    }
  }

  Future<void> _refreshCuratedPlaylists() async {
    if (_isRefreshingPlaylists) return;
    setState(() => _isRefreshingPlaylists = true);
    _playlistRefreshAnim.repeat();
    try {
      await DailyRecommendService.instance.getCuratedPlaylistsAsync(
        limit: 6,
        forceRefresh: true,
      );
    } finally {
      if (mounted) {
        _playlistRefreshAnim.stop();
        _playlistRefreshAnim.reset();
        setState(() => _isRefreshingPlaylists = false);
      }
    }
  }

  Future<void> _handlePullRefresh() async {
    await Future.wait([
      DailyRecommendService.instance.getDailyRecommendTracksAsync(
        limit: 30,
        forceRefresh: true,
      ),
      DailyRecommendService.instance.getCuratedPlaylistsAsync(
        limit: 6,
        forceRefresh: true,
      ),
    ]);
  }

  void _openCuratedPlaylist(BuildContext context, ImportedPlaylist item) {
    final args = MobilePlaylistDetailArgs.onlinePlaylist(item);
    if (widget.onOpenPlaylistDetail != null) {
      widget.onOpenPlaylistDetail!(args);
      return;
    }
    final navScope = MobileShellNavScope.maybeOf(context);
    if (navScope != null) {
      navScope.openPlaylistDetail(args);
      return;
    }
    final desc = item.description.isNotEmpty
        ? item.description
        : '甄选推荐歌单 · ${item.trackCount > 0 ? item.trackCount : (item.tracks.isNotEmpty ? item.tracks.length : 30)}首';
    widget.onNavigatePage(
      'playlist_detail',
      'playlist:::${item.id}:::${item.title}:::${item.coverUrl}:::$desc',
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);
    // 顶部预留灵动岛呼吸距离（独立悬浮于 Stack 不压布局，但避免正中灵动岛压到 Header）
    final topPad = hasFloatingIsland ? 42.0 : 8.0;

    return ListenableBuilder(
      listenable: DailyRecommendService.instance,
      builder: (context, _) {
        return _TopSafeFadeMask(
          hasFloatingIsland: hasFloatingIsland,
          child: RefreshIndicator(
            color: theme.accentColor,
            backgroundColor: theme.cardColor,
            onRefresh: _handlePullRefresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(
                parent: BouncingScrollPhysics(),
              ),
              padding: EdgeInsets.fromLTRB(16, topPad, 16, bottomPad),
              children: [
                _buildHeader(context),
                const SizedBox(height: 14),
                _buildSearchPill(context),
                const SizedBox(height: 20),
                _buildKingKongSection(context),
                const SizedBox(height: 18),
                _buildPersonalFmEntry(context),
                const SizedBox(height: 22),
                _buildDailyRecommendSection(context),
                const SizedBox(height: 26),
                _buildCuratedPlaylistsSection(context),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHeader(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: Text(
              '发现音乐',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.w900,
                color: theme.textPrimary,
                letterSpacing: -0.5,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GestureDetector(
                onTap: () => theme.toggleTheme(),
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: theme.cardColor,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.borderColor.withValues(alpha: 0.8),
                      width: 0.8,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black
                            .withValues(alpha: isDark ? 0.3 : 0.06),
                        blurRadius: 6,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Icon(
                    isDark ? Icons.light_mode_rounded : Icons.dark_mode_rounded,
                    color: theme.accentColor,
                    size: 18,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              GestureDetector(
                key: const Key('discover_avatar_to_profile'),
                onTap: () => MobileShellNavScope.maybeOf(context)?.switchTab?.call(3),
                child: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: theme.accentColor.withValues(alpha: 0.35),
                      width: 1.2,
                    ),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: _MellowBuiltInAvatar(
                    size: 36,
                    borderRadius: BorderRadius.circular(11),
                    iconSize: 19,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 全幅圆角药丸搜索框（已彻底移除无功能假麦克风装饰图标）
  Widget _buildSearchPill(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    return GestureDetector(
      onTap: widget.onOpenSearch,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1E2028) : const Color(0xFFF1F5F9),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(
            color: theme.borderColor.withValues(alpha: 0.6),
            width: 0.8,
          ),
        ),
        child: Row(
          children: [
            Icon(Icons.search_rounded, size: 20, color: theme.accentColor),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '搜索歌曲、歌手、专辑...',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: theme.textMuted,
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ),
            Icon(Icons.arrow_forward_ios_rounded,
                size: 13, color: theme.textMuted.withValues(alpha: 0.7)),
          ],
        ),
      ),
    );
  }

  Widget _buildKingKongSection(BuildContext context) {
    final isDark = context.watch<ThemeProvider>().isDarkMode;

    return Row(
      children: [
        Expanded(
          child: _buildKingKongCard(
            context,
            label: '每日推荐',
            icon: Icons.calendar_today_rounded,
            bgColor: isDark
                ? const Color(0xFF0C4A6E).withValues(alpha: 0.35)
                : const Color(0xFFE0F2FE),
            iconColor: const Color(0xFF0284C7),
            onTap: () => widget.onNavigatePage('recommend'),
          ),
        ),
        Expanded(
          child: _buildKingKongCard(
            context,
            label: '歌单广场',
            icon: Icons.grid_view_rounded,
            bgColor: isDark
                ? const Color(0xFF064E3B).withValues(alpha: 0.35)
                : const Color(0xFFDCFCE7),
            iconColor: const Color(0xFF16A34A),
            onTap: () => widget.onNavigatePage('playlists'),
          ),
        ),
        Expanded(
          child: _buildKingKongCard(
            context,
            label: '排行榜',
            icon: Icons.leaderboard_rounded,
            bgColor: isDark
                ? const Color(0xFF78350F).withValues(alpha: 0.35)
                : const Color(0xFFFEF3C7),
            iconColor: const Color(0xFFD97706),
            onTap: () => widget.onNavigatePage('toplist'),
          ),
        ),
        Expanded(
          child: _buildKingKongCard(
            context,
            label: '声音电台',
            icon: Icons.radio_rounded,
            bgColor: isDark
                ? const Color(0xFF581C87).withValues(alpha: 0.35)
                : const Color(0xFFF3E8FF),
            iconColor: const Color(0xFF9333EA),
            onTap: () => widget.onNavigatePage('radio'),
          ),
        ),
        Expanded(
          child: _buildKingKongCard(
            context,
            label: '热门歌手',
            icon: Icons.people_alt_rounded,
            bgColor: isDark
                ? const Color(0xFF831843).withValues(alpha: 0.35)
                : const Color(0xFFFCE7F3),
            iconColor: const Color(0xFFDB2777),
            onTap: () => widget.onNavigatePage('artists'),
          ),
        ),
      ],
    );
  }

  Widget _buildKingKongCard(
    BuildContext context, {
    required String label,
    required IconData icon,
    required Color bgColor,
    required Color iconColor,
    required VoidCallback onTap,
  }) {
    final theme = context.watch<ThemeProvider>();

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 50,
            height: 50,
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                  color: iconColor.withValues(alpha: 0.2), width: 1),
              boxShadow: [
                BoxShadow(
                  color: iconColor.withValues(alpha: 0.12),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Icon(icon, color: iconColor, size: 23),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: theme.textPrimary,
            ),
          ),
        ],
      ),
    );
  }

  /// 私人漫游 FM 快捷入口卡片
  Widget _buildPersonalFmEntry(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    return SoftCard(
      key: const Key('mobile_discover_fm_entry'),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      borderRadius: MellowRadii.borderR20,
      onTap: () => widget.onNavigatePage('fm'),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  theme.accentColor,
                  theme.accentColor.withValues(alpha: 0.72),
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              borderRadius: BorderRadius.circular(13),
              boxShadow: [
                BoxShadow(
                  color: theme.accentColor.withValues(alpha: isDark ? 0.3 : 0.24),
                  blurRadius: 8,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: const Icon(
              Icons.podcasts_rounded,
              color: Colors.white,
              size: 22,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      '私人漫游 FM',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w800,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: theme.accentColor.withValues(alpha: 0.12),
                        borderRadius: MellowRadii.borderPill,
                      ),
                      child: Text(
                        '无限漫游',
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.bold,
                          color: theme.accentColor,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '根据你的音乐品味实时推荐心动好歌',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: theme.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: theme.accentColor.withValues(alpha: 0.12),
              borderRadius: MellowRadii.borderPill,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.play_arrow_rounded,
                    size: 16, color: theme.accentColor),
                const SizedBox(width: 2),
                Text(
                  '开启',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.bold,
                    color: theme.accentColor,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRefreshPillButton({
    required Key key,
    required ThemeProvider theme,
    required AnimationController controller,
    required bool isRefreshing,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      key: key,
      behavior: HitTestBehavior.opaque,
      onTap: isRefreshing ? null : onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: theme.cardColor,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: theme.borderColor.withValues(alpha: 0.7),
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            RotationTransition(
              turns: controller,
              child: Icon(
                Icons.refresh_rounded,
                size: 13.5,
                color: theme.accentColor,
              ),
            ),
            const SizedBox(width: 3),
            Text(
              '换一批',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 每日推荐（纯中文标题 + 1+4 矩阵）
  Widget _buildDailyRecommendSection(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final dailyService = DailyRecommendService.instance;
    final tracks = dailyService.getDailyRecommendTracks(limit: 30);

    final primaryTrack = tracks.isNotEmpty ? tracks[0] : null;
    final subTracks = tracks.length > 1
        ? tracks.sublist(1, tracks.length >= 5 ? 5 : tracks.length)
        : <Track>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onNavigatePage('recommend'),
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        '今日专属推荐',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(Icons.chevron_right_rounded,
                        size: 18, color: theme.textMuted),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildRefreshPillButton(
                  key: const Key('discover_daily_refresh_btn'),
                  theme: theme,
                  controller: _dailyRefreshAnim,
                  isRefreshing: _isRefreshingDaily,
                  onTap: _refreshDailyTracks,
                ),
                const SizedBox(width: 6),
                GestureDetector(
                  onTap: () {
                    if (tracks.isNotEmpty) {
                      player.playPlaylist(tracks, startIndex: 0);
                    }
                  },
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: theme.accentColor.withValues(alpha: 0.35),
                        width: 0.8,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.play_arrow_rounded,
                            size: 15, color: theme.accentColor),
                        const SizedBox(width: 2),
                        Text(
                          '播放全部',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: theme.accentColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        SizedBox(
          height: 216,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _buildDailyLargeCard(
                  context,
                  track: primaryTrack,
                  onPlay: () {
                    if (tracks.isNotEmpty) {
                      player.playPlaylist(tracks, startIndex: 0);
                    }
                  },
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Expanded(
                            child: _buildDailyMiniCard(
                              context,
                              track:
                                  subTracks.isNotEmpty ? subTracks[0] : null,
                              onPlay: () {
                                if (tracks.length > 1) {
                                  player.playPlaylist(tracks, startIndex: 1);
                                } else if (tracks.isNotEmpty) {
                                  player.playPlaylist(tracks, startIndex: 0);
                                }
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _buildDailyMiniCard(
                              context,
                              track:
                                  subTracks.length > 1 ? subTracks[1] : null,
                              onPlay: () {
                                if (tracks.length > 2) {
                                  player.playPlaylist(tracks, startIndex: 2);
                                } else if (tracks.isNotEmpty) {
                                  player.playPlaylist(tracks, startIndex: 0);
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: Row(
                        children: [
                          Expanded(
                            child: _buildDailyMiniCard(
                              context,
                              track:
                                  subTracks.length > 2 ? subTracks[2] : null,
                              onPlay: () {
                                if (tracks.length > 3) {
                                  player.playPlaylist(tracks, startIndex: 3);
                                } else if (tracks.isNotEmpty) {
                                  player.playPlaylist(tracks, startIndex: 0);
                                }
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _buildDailyMiniCard(
                              context,
                              track:
                                  subTracks.length > 3 ? subTracks[3] : null,
                              onPlay: () {
                                if (tracks.length > 4) {
                                  player.playPlaylist(tracks, startIndex: 4);
                                } else if (tracks.isNotEmpty) {
                                  player.playPlaylist(tracks, startIndex: 0);
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDailyLargeCard(
    BuildContext context, {
    required Track? track,
    required VoidCallback onPlay,
  }) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final title = track?.title ?? '今日推荐曲目';
    final String subtitle;
    if (track == null) {
      subtitle = '智能汇集今日灵感音乐';
    } else {
      final a = track.artist.trim();
      final alb = track.album.trim();
      subtitle = (alb.isEmpty || alb == a || alb.contains(a)) ? a : '$a · $alb';
    }
    final coverUrl = track?.coverUrl ?? '';

    return GestureDetector(
      onTap: onPlay,
      child: Container(
        decoration: BoxDecoration(
          color: theme.cardColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
              color: theme.borderColor.withValues(alpha: 0.6), width: 0.8),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.3 : 0.05),
              blurRadius: 10,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: ClipRRect(
                      borderRadius:
                          const BorderRadius.vertical(top: Radius.circular(15)),
                      child: coverUrl.isNotEmpty
                          ? MellowImage(
                              url: coverUrl,
                              width: double.infinity,
                              height: double.infinity,
                            )
                          : Container(
                              color: theme.accentColor.withValues(alpha: 0.1),
                              child: Icon(Icons.music_note_rounded,
                                  size: 40, color: theme.accentColor),
                            ),
                    ),
                  ),
                  if (track != null && isPreviewTrack(track))
                    const Positioned(
                      left: 8,
                      top: 8,
                      child: MobilePreviewBadge(),
                    ),
                  Positioned(
                    right: 8,
                    bottom: 8,
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.95),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.25),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Color(0xFF0F172A),
                        size: 22,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: theme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      color: theme.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDailyMiniCard(
    BuildContext context, {
    required Track? track,
    required VoidCallback onPlay,
  }) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final title = track?.title ?? '精选推荐';
    final artist = track?.artist ?? '未知歌手';
    final coverUrl = track?.coverUrl ?? '';

    return GestureDetector(
      onTap: onPlay,
      child: Container(
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          color: theme.cardColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
              color: theme.borderColor.withValues(alpha: 0.6), width: 0.8),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.25 : 0.04),
              blurRadius: 6,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: coverUrl.isNotEmpty
                          ? MellowImage(
                              url: coverUrl,
                              width: double.infinity,
                              height: double.infinity,
                            )
                          : Container(
                              color: theme.accentColor.withValues(alpha: 0.1),
                              child: Icon(Icons.music_note_rounded,
                                  size: 20, color: theme.accentColor),
                            ),
                    ),
                  ),
                  Positioned(
                    right: 4,
                    bottom: 4,
                    child: Container(
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.95),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.2),
                            blurRadius: 4,
                          ),
                        ],
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.black87,
                        size: 14,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 4),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: theme.textPrimary,
              ),
            ),
            Text(
              artist,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 9,
                color: theme.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCuratedPlaylistsSection(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final dailyService = DailyRecommendService.instance;
    final userPlaylists =
        context.select<AudioPlayerService, List<ImportedPlaylist>>(
      (p) => p.importedPlaylists,
    );
    final curated = dailyService.curatedPlaylists;
    final playlists = curated.isNotEmpty
        ? curated
        : (userPlaylists.isNotEmpty ? userPlaylists : _fallbackPlaylists);
    final isLoadingPlaylists = dailyService.isLoadingPlaylists;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onNavigatePage('playlists'),
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        '甄选歌单推荐',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(Icons.chevron_right_rounded,
                        size: 18, color: theme.textMuted),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildRefreshPillButton(
                  key: const Key('discover_playlist_refresh_btn'),
                  theme: theme,
                  controller: _playlistRefreshAnim,
                  isRefreshing: _isRefreshingPlaylists,
                  onTap: _refreshCuratedPlaylists,
                ),
                const SizedBox(width: 8),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => widget.onNavigatePage('playlists'),
                  child: Text(
                    '查看全部 >',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: theme.accentColor,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (isLoadingPlaylists && playlists.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: List.generate(playlists.length, (idx) {
                final item = playlists[idx];
                final desc = item.description.isNotEmpty
                    ? item.description
                    : '甄选推荐歌单 · ${item.trackCount > 0 ? item.trackCount : (item.tracks.isNotEmpty ? item.tracks.length : 30)}首';

                return Container(
                  width: 136,
                  margin: const EdgeInsets.only(right: 12),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _openCuratedPlaylist(context, item),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: Stack(
                            children: [
                              MellowImage(
                                url: item.coverUrl,
                                width: 136,
                                height: 136,
                              ),
                              Positioned(
                                right: 8,
                                bottom: 8,
                                child: GestureDetector(
                                  key: Key('curated_playlist_play_$idx'),
                                  onTap: () async {
                                    if (item.tracks.isNotEmpty) {
                                      player.playPlaylist(item.tracks,
                                          startIndex: 0);
                                    } else {
                                      final detail = await OnlineMusicService
                                          .importNeteasePlaylist(item.id);
                                      if (detail != null &&
                                          detail.tracks.isNotEmpty) {
                                        player.playPlaylist(detail.tracks,
                                            startIndex: 0);
                                      }
                                    }
                                  },
                                  child: Container(
                                    width: 32,
                                    height: 32,
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.white.withValues(alpha: 0.95),
                                      shape: BoxShape.circle,
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black
                                              .withValues(alpha: 0.25),
                                          blurRadius: 6,
                                          offset: const Offset(0, 2),
                                        ),
                                      ],
                                    ),
                                    child: const Icon(
                                      Icons.play_arrow_rounded,
                                      color: Color(0xFF0F172A),
                                      size: 20,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: theme.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          desc,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: theme.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
            ),
          ),
      ],
    );
  }
}

/// 2. 移动端 Tab 2: 探索全库 (MobileExploreTab)
class MobileExploreTab extends StatefulWidget {
  final Function(String pageId, [String? extra]) onNavigatePage;
  const MobileExploreTab({super.key, required this.onNavigatePage});

  @override
  State<MobileExploreTab> createState() => _MobileExploreTabState();
}

class _MobileExploreTabState extends State<MobileExploreTab>
    with SingleTickerProviderStateMixin {
  String _currentTag = '全部';
  final List<String> _tags = const [
    '全部',
    '华语',
    '流行',
    '摇滚',
    '民谣',
    '电子',
    '古典',
  ];
  final Map<String, int> _tagPageMap = {};
  List<Track> _tracks = [];
  bool _isLoading = true;
  bool _isRefreshing = false;
  late AnimationController _refreshAnimController;

  @override
  void initState() {
    super.initState();
    _refreshAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
    _loadExploreTracks(_currentTag);
  }

  @override
  void dispose() {
    _refreshAnimController.dispose();
    super.dispose();
  }

  Future<void> _loadExploreTracks(String tag, {bool refresh = false}) async {
    if (!mounted) return;
    if (refresh) {
      _tagPageMap[tag] = (_tagPageMap[tag] ?? 1) + 1;
      setState(() => _isRefreshing = true);
      _refreshAnimController.repeat();
    } else {
      _tagPageMap.putIfAbsent(tag, () => 1);
      setState(() {
        _isLoading = true;
        _tracks = [];
      });
    }

    final currentPage = _tagPageMap[tag] ?? 1;

    try {
      final subQueries = List<String>.from(
          ExploreDeduplicator.genreKeywords[tag] ?? [tag]);
      subQueries.shuffle(Random());
      final selectedQueries = subQueries.take(3).toList();

      final futures = selectedQueries.map((q) =>
          OnlineMusicService.searchOnlineTracks(q,
              page: currentPage, limit: 16));
      final nestedResults = await Future.wait(futures);

      final List<Track> combined = [];
      int maxLen = 0;
      for (final list in nestedResults) {
        if (list.length > maxLen) maxLen = list.length;
      }
      for (int i = 0; i < maxLen; i++) {
        for (final list in nestedResults) {
          if (i < list.length) {
            combined.add(list[i]);
          }
        }
      }

      final deduped = ExploreDeduplicator.filterDiverseTracks(
        combined,
        maxCount: 22,
        maxPerArtist: 1,
      );

      final allKnown = getAllKnownTracks();
      final offset = allKnown.isNotEmpty
          ? ((currentPage - 1) * 8) % allKnown.length
          : 0;
      final rotated = allKnown.isNotEmpty
          ? [...allKnown.sublist(offset), ...allKnown.sublist(0, offset)]
          : allKnown;
      final fallback = rotated.take(22).toList();

      final finalTracks = deduped.isNotEmpty ? deduped : fallback;
      if (mounted) {
        setState(() {
          _tracks = finalTracks;
          _isLoading = false;
          _isRefreshing = false;
        });
        _refreshAnimController.reset();
      }
    } catch (_) {
      final allKnown = getAllKnownTracks();
      final offset = allKnown.isNotEmpty
          ? ((currentPage - 1) * 8) % allKnown.length
          : 0;
      final rotated = allKnown.isNotEmpty
          ? [...allKnown.sublist(offset), ...allKnown.sublist(0, offset)]
          : allKnown;
      final fallback = rotated.take(22).toList();
      if (mounted) {
        setState(() {
          _tracks = fallback;
          _isLoading = false;
          _isRefreshing = false;
        });
        _refreshAnimController.reset();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);
    final topPad = hasFloatingIsland ? 42.0 : 12.0;

    return _TopSafeFadeMask(
      hasFloatingIsland: hasFloatingIsland,
      child: CustomScrollView(
        physics: const BouncingScrollPhysics(),
        slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(16, topPad, 16, 12),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 1. 顶部 Header 与换一批按键
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '探索音乐全库',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 21,
                              fontWeight: FontWeight.bold,
                              color: theme.textPrimary,
                              letterSpacing: -0.2,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '多元声学流派 · 场景精选与风格雷达',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11.5, color: theme.textMuted),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    GestureDetector(
                      onTap: _isRefreshing
                          ? null
                          : () => _loadExploreTracks(_currentTag, refresh: true),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: theme.cardColor,
                          borderRadius: MellowRadii.borderPill,
                          border: Border.all(
                            color: theme.borderColor.withValues(alpha: 0.6),
                            width: 0.8,
                          ),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(
                                  alpha: theme.isDarkMode ? 0.25 : 0.04),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            RotationTransition(
                              turns: _refreshAnimController,
                              child: Icon(Icons.refresh_rounded,
                                  size: 14, color: theme.accentColor),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '换一批',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: theme.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),

                // 2. 风格流派横向选择器
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  clipBehavior: Clip.none,
                  physics: const BouncingScrollPhysics(),
                  child: Row(
                    children: _tags.map((tag) {
                      final isSel = _currentTag == tag;
                      return Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: SoftButton(
                          label: tag,
                          isActive: isSel,
                          isPill: true,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 15, vertical: 8),
                          onTap: () {
                            if (_currentTag == tag) return;
                            setState(() => _currentTag = tag);
                            _loadExploreTracks(tag);
                          },
                        ),
                      );
                    }).toList(),
                  ),
                ),
                const SizedBox(height: 20),

                // 3. 精选场景歌单推荐专区
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 3.5,
                          height: 13,
                          decoration: BoxDecoration(
                            color: theme.accentColor,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '场景歌单推荐',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.bold,
                            color: theme.textPrimary,
                          ),
                        ),
                      ],
                    ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => widget.onNavigatePage('scenarios'),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '全部场景',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: theme.accentColor,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Icon(Icons.chevron_right_rounded,
                                size: 16, color: theme.accentColor),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                SizedBox(
                  height: 98,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    clipBehavior: Clip.none,
                    physics: const BouncingScrollPhysics(),
                    itemCount: ScenarioPlaylistService.presetScenarios.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 10),
                    itemBuilder: (context, idx) {
                      final scenario =
                          ScenarioPlaylistService.presetScenarios[idx];
                      return GestureDetector(
                        onTap: () => widget.onNavigatePage('scenarios'),
                        child: Container(
                          width: 142,
                          padding: const EdgeInsets.all(11),
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: scenario.gradient
                                  .map((c) => c.withValues(
                                      alpha: theme.isDarkMode ? 0.78 : 0.88))
                                  .toList(),
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            borderRadius: MellowRadii.borderR16,
                            boxShadow: [
                              BoxShadow(
                                color: scenario.gradient.first
                                    .withValues(alpha: 0.22),
                                blurRadius: 8,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: Stack(
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(5),
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.white.withValues(alpha: 0.22),
                                      shape: BoxShape.circle,
                                    ),
                                    child: Icon(scenario.icon,
                                        color: Colors.white, size: 16),
                                  ),
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        scenario.title,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 1.5),
                                      Text(
                                        scenario.description,
                                        style: TextStyle(
                                          color: Colors.white
                                              .withValues(alpha: 0.88),
                                          fontSize: 9.5,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              Positioned(
                                top: 0,
                                right: 0,
                                child: GestureDetector(
                                  onTap: () async {
                                    try {
                                      final playlists =
                                          await ScenarioPlaylistService.instance
                                              .searchScenarioPlaylists(
                                                  scenario.primaryKeyword,
                                                  limit: 1);
                                      if (playlists.isNotEmpty &&
                                          playlists.first.tracks.isNotEmpty) {
                                        player.playPlaylist(
                                            playlists.first.tracks,
                                            startIndex: 0);
                                        return;
                                      }
                                    } catch (_) {}
                                    try {
                                      final tracks = await OnlineMusicService
                                          .searchOnlineTracks(
                                              scenario.primaryKeyword,
                                              limit: 15);
                                      if (tracks.isNotEmpty) {
                                        player.playPlaylist(tracks,
                                            startIndex: 0);
                                      }
                                    } catch (_) {}
                                  },
                                  child: Container(
                                    width: 24,
                                    height: 24,
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.white.withValues(alpha: 0.25),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(Icons.play_arrow_rounded,
                                        color: Colors.white, size: 16),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 22),

                // 4. 流派精选单曲网格标题与状态
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Container(
                            width: 3.5,
                            height: 13,
                            decoration: BoxDecoration(
                              color: theme.accentColor,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: Text(
                              '$_currentTag 精选风格单曲',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.bold,
                                color: theme.textPrimary,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_tracks.isNotEmpty)
                      SoftButton(
                        icon: Icons.play_arrow_rounded,
                        label: '一键播放',
                        isPill: true,
                        isActive: true,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        onTap: () {
                          if (_tracks.isNotEmpty) {
                            player.playPlaylist(_tracks, startIndex: 0);
                          }
                        },
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),

        if (_isLoading && _tracks.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(16, 40, 16, bottomPad),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(
                      strokeWidth: 2.2,
                      valueColor:
                          AlwaysStoppedAnimation<Color>(theme.accentColor),
                    ),
                    const SizedBox(height: 12),
                    Text('正在汇集多元声学曲目...',
                        style:
                            TextStyle(fontSize: 12, color: theme.textMuted)),
                  ],
                ),
              ),
            ),
          )
        else if (_tracks.isEmpty)
          SliverPadding(
            padding: EdgeInsets.fromLTRB(16, 30, 16, bottomPad),
            sliver: SliverToBoxAdapter(
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.music_off_rounded,
                        size: 40, color: theme.textMuted),
                    const SizedBox(height: 8),
                    Text('暂无推荐曲目',
                        style:
                            TextStyle(fontSize: 13, color: theme.textMuted)),
                    const SizedBox(height: 10),
                    SoftButton(
                      label: '重试刷新',
                      onTap: () => _loadExploreTracks(_currentTag),
                    ),
                  ],
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPad),
            sliver: SliverGrid.builder(
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2,
                crossAxisSpacing: 12,
                mainAxisSpacing: 12,
                childAspectRatio: 0.77,
              ),
              itemCount: _tracks.length,
              itemBuilder: (context, idx) {
                final t = _tracks[idx];
                return Selector<AudioPlayerService,
                    ({bool isCurrent, bool isPlaying})>(
                  selector: (_, p) => (
                    isCurrent: p.currentTrack?.id == t.id,
                    isPlaying: p.currentTrack?.id == t.id && p.isPlaying,
                  ),
                  builder: (context, state, _) {
                    return SoftCard(
                      padding: const EdgeInsets.all(9),
                      onTap: () =>
                          player.playPlaylist(_tracks, startIndex: idx),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Stack(
                              children: [
                                Positioned.fill(
                                  child: MellowImage(
                                    url: t.coverUrl,
                                    width: double.infinity,
                                    height: double.infinity,
                                    borderRadius: MellowRadii.borderR12,
                                  ),
                                ),
                                if (isPreviewTrack(t))
                                  const Positioned(
                                    left: 6,
                                    top: 6,
                                    child: MobilePreviewBadge(),
                                  ),
                                Positioned(
                                  right: 4,
                                  top: 4,
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => showMobileTrackActionSheet(
                                        context, t),
                                    child: Container(
                                      width: 24,
                                      height: 24,
                                      decoration: BoxDecoration(
                                        color:
                                            Colors.black.withValues(alpha: 0.45),
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(
                                        Icons.more_horiz_rounded,
                                        color: Colors.white,
                                        size: 14,
                                      ),
                                    ),
                                  ),
                                ),
                                Positioned(
                                  right: 6,
                                  bottom: 6,
                                  child: GestureDetector(
                                    onTap: () {
                                      if (state.isCurrent) {
                                        player.togglePlay();
                                      } else {
                                        player.playPlaylist(_tracks,
                                            startIndex: idx);
                                      }
                                    },
                                    child: Container(
                                      width: 26,
                                      height: 26,
                                      decoration: BoxDecoration(
                                        color: state.isCurrent
                                            ? theme.accentColor
                                            : Colors.black
                                                .withValues(alpha: 0.5),
                                        shape: BoxShape.circle,
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black
                                                .withValues(alpha: 0.3),
                                            blurRadius: 4,
                                            offset: const Offset(0, 1.5),
                                          ),
                                        ],
                                      ),
                                      child: Icon(
                                        state.isPlaying
                                            ? Icons.pause_rounded
                                            : Icons.play_arrow_rounded,
                                        color: Colors.white,
                                        size: 16,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            t.title,
                            style: TextStyle(
                              fontWeight: state.isCurrent
                                  ? FontWeight.bold
                                  : FontWeight.w600,
                              fontSize: 12.5,
                              color: state.isCurrent
                                  ? theme.accentColor
                                  : theme.textPrimary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            t.artist,
                            style: TextStyle(
                                fontSize: 11, color: theme.textMuted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
      ],
      ),
    );
  }
}

/// 3. 移动端 Tab 3: 我的资料库 (MobileLibraryTab)
class MobileLibraryTab extends StatelessWidget {
  final Function(String pageId, [String? extra]) onNavigatePage;
  final void Function(ImportedPlaylist playlist)? onOpenUserPlaylist;

  const MobileLibraryTab({
    super.key,
    required this.onNavigatePage,
    this.onOpenUserPlaylist,
  });

  void _openPlaylistDetail(BuildContext context, ImportedPlaylist pl) {
    if (onOpenUserPlaylist != null) {
      onOpenUserPlaylist!(pl);
      return;
    }
    final navScope = MobileShellNavScope.maybeOf(context);
    if (navScope != null) {
      navScope.openPlaylistDetail(MobilePlaylistDetailArgs.userPlaylist(pl));
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobileToplistDetailPage(
          detailArgs: MobilePlaylistDetailArgs.userPlaylist(pl),
          onBack: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);
    final topPad = hasFloatingIsland ? 42.0 : 16.0;

    return Selector<
        AudioPlayerService,
        ({
          int favCount,
          int historyCount,
          List<ImportedPlaylist> playlists,
        })>(
      selector: (_, p) => (
        favCount: p.favoriteTracks.isNotEmpty
            ? p.favoriteTracks.length
            : p.favoriteIds.length,
        historyCount: p.playHistory.length,
        playlists: p.importedPlaylists,
      ),
      builder: (context, data, _) {
        return _TopSafeFadeMask(
          hasFloatingIsland: hasFloatingIsland,
          child: ListView(
            physics: const BouncingScrollPhysics(),
            padding: EdgeInsets.fromLTRB(16, topPad, 16, bottomPad),
          children: [
            Text(
              '我的音乐资料库',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.bold,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 16),

            Row(
              children: [
                Expanded(
                  child: SoftCard(
                    padding: const EdgeInsets.all(16),
                    onTap: () => onNavigatePage('local'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.folder_special_rounded,
                            color: theme.accentColor, size: 28),
                        const SizedBox(height: 10),
                        Text('本地与下载',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                                color: theme.textPrimary)),
                        Text('离线音乐管理',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11, color: theme.textMuted)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: SoftCard(
                    padding: const EdgeInsets.all(16),
                    onTap: () => onNavigatePage('history'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.history_rounded,
                            color: Color(0xFF8B5CF6), size: 28),
                        const SizedBox(height: 10),
                        Text('播放历史',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                                color: theme.textPrimary)),
                        Text('最近播放 · ${data.historyCount} 首',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11, color: theme.textMuted)),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),

            // 局域网多端同步快捷入口
            SoftCard(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              borderRadius: MellowRadii.borderR16,
              onTap: () => showDialog(
                context: context,
                builder: (_) => const LanPairingModal(),
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0284C7).withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.cell_tower_rounded,
                        color: Color(0xFF0284C7), size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('局域网多端同步中心',
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13.5,
                                color: theme.textPrimary)),
                        const SizedBox(height: 2),
                        Text('与 macOS / Windows 桌面端近场直连互传',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11, color: theme.textMuted)),
                      ],
                    ),
                  ),
                  Icon(Icons.arrow_forward_ios_rounded,
                      size: 14, color: theme.textMuted),
                ],
              ),
            ),
            const SizedBox(height: 14),

            // 我喜欢的音乐卡片
            SoftCard(
              padding: const EdgeInsets.all(16),
              onTap: () => onNavigatePage('favorites'),
              child: Row(
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                          colors: [Color(0xFFEC4899), Color(0xFFF472B6)]),
                      borderRadius: MellowRadii.borderR16,
                    ),
                    child: const Icon(Icons.favorite_rounded,
                        color: Colors.white, size: 28),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('我喜欢的音乐',
                            style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 15,
                                color: theme.textPrimary)),
                        const SizedBox(height: 2),
                        Text('已收藏 ${data.favCount} 首心动单曲',
                            style: TextStyle(
                                fontSize: 12, color: theme.textMuted)),
                      ],
                    ),
                  ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      if (player.favoriteTracks.isNotEmpty) {
                        player.playPlaylist(player.favoriteTracks,
                            startIndex: 0);
                      } else {
                        showMellowToast(
                          context,
                          '暂无收藏歌曲，快去探索并添加心动单曲吧',
                          duration: const Duration(seconds: 1),
                          icon: Icons.favorite_border_rounded,
                        );
                      }
                    },
                    child: Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: theme.accentColor.withValues(alpha: 0.12),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.play_arrow_rounded,
                          color: theme.accentColor, size: 22),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 22),

            // 自建与导入歌单区域
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text('自建与收藏歌单',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary)),
                ),
                const SizedBox(width: 8),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GestureDetector(
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => const CreatePlaylistModal(),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: theme.accentColor.withValues(alpha: 0.15),
                          borderRadius: MellowRadii.borderPill,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.add_rounded,
                                size: 14, color: theme.accentColor),
                            const SizedBox(width: 2),
                            Text('新建',
                                style: TextStyle(
                                    color: theme.accentColor,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold)),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GestureDetector(
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => const ImportPlaylistModal(),
                      ),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: theme.borderColor.withValues(alpha: 0.5),
                          borderRadius: MellowRadii.borderPill,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.add_link_rounded,
                                size: 14, color: theme.textSecondary),
                            const SizedBox(width: 2),
                            Text('导入',
                                style: TextStyle(
                                    color: theme.textSecondary,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold)),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),

            if (data.playlists.isEmpty)
              SoftCard(
                padding: const EdgeInsets.all(24),
                child: Center(
                  child: Column(
                    children: [
                      Icon(Icons.library_music_rounded,
                          size: 36, color: theme.textMuted),
                      const SizedBox(height: 8),
                      Text('暂无自建或导入歌单',
                          style:
                              TextStyle(fontSize: 13, color: theme.textMuted)),
                      const SizedBox(height: 12),
                      SoftButton(
                        label: '新建自建歌单',
                        icon: Icons.add_rounded,
                        isActive: true,
                        isPill: true,
                        onTap: () => showDialog(
                          context: context,
                          builder: (_) => const CreatePlaylistModal(),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else
              for (final pl in data.playlists)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: SoftCard(
                    padding: const EdgeInsets.all(12),
                    // 修复断链 1：点击歌单下钻完整歌单详情页，支持单曲增删改序与清空
                    onTap: () => _openPlaylistDetail(context, pl),
                    child: Row(
                      children: [
                        MellowImage(
                          url: pl.coverUrl,
                          width: 50,
                          height: 50,
                          borderRadius: MellowRadii.borderR12,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      pl.title,
                                      style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 14,
                                          color: theme.textPrimary),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: (pl.isCustom
                                              ? theme.accentColor
                                              : const Color(0xFF3B82F6))
                                          .withValues(alpha: 0.15),
                                      borderRadius: MellowRadii.borderPill,
                                    ),
                                    child: Text(
                                      pl.isCustom ? '自建' : '导入',
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.bold,
                                        color: pl.isCustom
                                            ? theme.accentColor
                                            : const Color(0xFF3B82F6),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text('包含 ${pl.tracks.length} 首曲目 · 点击管理与播放',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 11.5, color: theme.textMuted)),
                            ],
                          ),
                        ),
                        IconButton(
                          tooltip: '播放全部',
                          icon: Icon(Icons.play_circle_fill_rounded,
                              color: theme.accentColor, size: 26),
                          onPressed: () {
                            if (pl.tracks.isNotEmpty) {
                              player.playPlaylist(pl.tracks);
                            } else {
                              _openPlaylistDetail(context, pl);
                            }
                          },
                        ),
                        PopupMenuButton<String>(
                          icon: Icon(Icons.more_vert_rounded,
                              color: theme.textMuted, size: 18),
                          color: theme.cardColor,
                          shape: RoundedRectangleBorder(
                              borderRadius: MellowRadii.borderR12),
                          onSelected: (action) {
                            if (action == 'open') {
                              _openPlaylistDetail(context, pl);
                            } else if (action == 'delete') {
                              player.deletePlaylist(pl.id);
                              showMellowToast(
                                context,
                                '已删除歌单「${pl.title}」',
                                icon: Icons.delete_outline_rounded,
                              );
                            }
                          },
                          itemBuilder: (ctx) => [
                            const PopupMenuItem(
                              value: 'open',
                              child: Row(
                                children: [
                                  Icon(Icons.playlist_play_rounded, size: 17),
                                  SizedBox(width: 8),
                                  Text('进入歌单详情与管理',
                                      style: TextStyle(fontSize: 13)),
                                ],
                              ),
                            ),
                            const PopupMenuItem(
                              value: 'delete',
                              child: Row(
                                children: [
                                  Icon(Icons.delete_outline_rounded,
                                      size: 16, color: Color(0xFFEF4444)),
                                  SizedBox(width: 8),
                                  Text('删除歌单',
                                      style: TextStyle(
                                          color: Color(0xFFEF4444),
                                          fontSize: 13)),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
          ],
        ),
        );
      },
    );
  }
}

/// 4. 移动端 Tab 4: 个人与设置中心 (MobileProfileTab)
class MobileProfileTab extends StatefulWidget {
  const MobileProfileTab({super.key});

  @override
  State<MobileProfileTab> createState() => _MobileProfileTabState();
}

class _MobileProfileTabState extends State<MobileProfileTab> {
  bool _isCheckingUpdateMobile = false;

  @override
  void initState() {
    super.initState();
    MellowDynamicIslandController.syncFromStorage();
  }

  String _webDavSubtitle() {
    try {
      final cfg = StorageService.instance.getWebDavConfig();
      if (cfg != null && cfg.isConfigured) {
        return '已配置：${cfg.serverUrl}';
      }
    } catch (_) {}
    return '尚未配置服务器 · 点击设置账号与加密同步';
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);
    final topPad = hasFloatingIsland ? 42.0 : 12.0;
    final versionName = VersionCheckService().currentVersionName;

    return _TopSafeFadeMask(
      hasFloatingIsland: hasFloatingIsland,
      child: ListView(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(16, topPad, 16, bottomPad),
        children: [
          // 1. 紧凑顶部用户铭牌（绝不含 'PRO'）
          SoftCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                _MellowBuiltInAvatar(
                  size: 46,
                  borderRadius: BorderRadius.circular(23),
                  iconSize: 23,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              'Mellow 音乐探索家',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 15.5,
                                color: theme.textPrimary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.14),
                              borderRadius: MellowRadii.borderR8,
                            ),
                            child: Text(
                              'v$versionName',
                              style: TextStyle(
                                color: theme.accentColor,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '享受温润微质感 · 本地声学生态空间',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 2. 合并「界面主题与质感」与「声学柔光主色」为 1 张紧凑「外观与主题」卡
          SoftCard(
            key: const Key('profile_appearance_card'),
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '外观与主题',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: theme.textPrimary,
                      ),
                    ),
                    Text(
                      theme.accentType.label,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: theme.accentColor,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: SoftButton(
                        label: '跟随系统',
                        icon: Icons.brightness_auto_rounded,
                        isActive: theme.appThemeMode == AppThemeMode.system,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 8),
                        onTap: () => theme.setThemeMode(AppThemeMode.system),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SoftButton(
                        label: '温润白瓷',
                        icon: Icons.light_mode_rounded,
                        isActive: theme.appThemeMode == AppThemeMode.light,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 8),
                        onTap: () => theme.setThemeMode(AppThemeMode.light),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SoftButton(
                        label: '深石墨黑',
                        icon: Icons.dark_mode_rounded,
                        isActive: theme.appThemeMode == AppThemeMode.dark,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 8),
                        onTap: () => theme.setThemeMode(AppThemeMode.dark),
                      ),
                    ),
                  ],
                ),
                const Divider(height: 18),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '声学柔光主色',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: theme.textSecondary,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: AccentColorType.values.map((type) {
                        final isSelected = theme.accentType == type;
                        final swatchColor = type.getColor(isDark);
                        return Padding(
                          padding: const EdgeInsets.only(left: 10),
                          child: GestureDetector(
                            onTap: () => theme.setAccentType(type),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 180),
                              padding: EdgeInsets.all(isSelected ? 2.5 : 0),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: isSelected
                                      ? (isDark
                                          ? Colors.white.withValues(alpha: 0.92)
                                          : swatchColor.withValues(alpha: 0.92))
                                      : Colors.transparent,
                                  width: 1.8,
                                ),
                              ),
                              child: Container(
                                width: isSelected ? 26 : 30,
                                height: isSelected ? 26 : 30,
                                decoration: BoxDecoration(
                                  color: swatchColor,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: isSelected
                                        ? Colors.white
                                        : (isDark
                                            ? Colors.white
                                                .withValues(alpha: 0.14)
                                            : Colors.black
                                                .withValues(alpha: 0.08)),
                                    width: isSelected ? 1.6 : 1.0,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: swatchColor.withValues(
                                          alpha: isSelected ? 0.42 : 0.2),
                                      blurRadius: isSelected ? 8 : 4,
                                    ),
                                  ],
                                ),
                                child: isSelected
                                    ? const Icon(Icons.check,
                                        color: Colors.white, size: 14)
                                    : null,
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 3. 「声学播放与音源」分组
          _ProfileGroupHeader(title: '声学播放与音源', theme: theme),
          SoftCard(
            padding: EdgeInsets.zero,
            child: ListenableBuilder(
              listenable: LxSourceEngine.instance,
              builder: (context, _) {
                final engine = LxSourceEngine.instance;
                return Column(
                  children: [
                    _ProfileNavTile(
                      key: const Key('profile_quality_tile'),
                      embedded: true,
                      icon: Icons.high_quality_rounded,
                      iconColor: const Color(0xFF8B5CF6),
                      title: '默认音质偏好',
                      subtitle: '当前首选：${engine.preferredQuality.displayName}',
                      onTap: () => showMobileQualityPickerSheet(context),
                    ),
                    _ProfileGroupDivider(isDark: isDark),
                    _ProfileNavTile(
                      key: const Key('profile_source_manager_tile'),
                      embedded: true,
                      icon: Icons.extension_rounded,
                      iconColor: const Color(0xFF10B981),
                      title: '数据源与脚本管理',
                      subtitle:
                          '当前主源：${AudioPlayerService.formatSourceDisplayName(engine.activeSourceId)} · 共 ${engine.visibleSources.length} 个音源',
                      onTap: () => showMobileSourceManagerSheet(context),
                    ),
                    _ProfileGroupDivider(isDark: isDark),
                    _ProfileNavTile(
                      key: const Key('profile_eq_tile'),
                      embedded: true,
                      icon: Icons.tune_rounded,
                      iconColor: theme.accentColor,
                      title: '10 频段均衡器与 3D 环绕音效',
                      subtitle: '定制频响曲线、低音增强与空间声场',
                      onTap: () => showDialog(
                        context: context,
                        builder: (_) => const EqualizerModal(),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
          const SizedBox(height: 14),

          // 4. 「歌词与灵动岛」分组
          _ProfileGroupHeader(title: '歌词与灵动岛', theme: theme),
          SoftCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                ListenableBuilder(
                  listenable: DesktopFloatingLyricService.instance,
                  builder: (context, _) {
                    final lyricService = DesktopFloatingLyricService.instance;
                    final floatState =
                        lyricService.isEnabled ? '桌面悬浮已开启' : '桌面悬浮未开启';
                    final lockState = lyricService.lockscreenLyricEnabled
                        ? '锁屏歌词已开启'
                        : '锁屏歌词未开启';
                    return _ProfileNavTile(
                      key: const Key('profile_floating_lyric_tile'),
                      embedded: true,
                      icon: Icons.subtitles_rounded,
                      iconColor: const Color(0xFFEC4899),
                      title: '桌面悬浮与锁屏歌词',
                      subtitle: '$floatState · $lockState',
                      onTap: () => showMobileFloatingLyricSettingsSheet(context),
                    );
                  },
                ),
                _ProfileGroupDivider(isDark: isDark),
                ValueListenableBuilder<bool>(
                  valueListenable: MellowDynamicIslandController.enabledNotifier,
                  builder: (context, enabled, _) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 9),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(7),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Icon(Icons.graphic_eq_rounded,
                                color: theme.accentColor, size: 18),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '应用内灵动岛胶囊',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13.5,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  '顶部悬浮显示歌词与声波，点击原地展开控制卡',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 11, color: theme.textMuted),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Switch.adaptive(
                            key: const Key('profile_dynamic_island_switch'),
                            value: enabled,
                            onChanged: (val) =>
                                MellowDynamicIslandController.setEnabled(val),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          const MobileSystemIslandStatusCard(),
          const SizedBox(height: 14),

          // 5. 「多端协同与云端备份」分组
          _ProfileGroupHeader(title: '多端协同与云端备份', theme: theme),
          SoftCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                _ProfileNavTile(
                  key: const Key('profile_webdav_tile'),
                  embedded: true,
                  icon: Icons.cloud_sync_rounded,
                  iconColor: const Color(0xFF6366F1),
                  title: 'WebDAV 云备份同步',
                  subtitle: _webDavSubtitle(),
                  trailing: TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: () => triggerMobileWebDavQuickSync(context),
                    child: Text(
                      '同步',
                      style: TextStyle(
                        color: theme.accentColor,
                        fontWeight: FontWeight.bold,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  onTap: () async {
                    WebDavConfig? cfg;
                    try {
                      cfg = StorageService.instance.getWebDavConfig();
                    } catch (_) {}
                    await showDialog<void>(
                      context: context,
                      builder: (_) => WebDavConfigModal(
                        initialConfig: cfg,
                        onSaved: () {
                          if (mounted) setState(() {});
                        },
                      ),
                    );
                  },
                ),
                _ProfileGroupDivider(isDark: isDark),
                _ProfileNavTile(
                  key: const Key('profile_lan_sync_tile'),
                  embedded: true,
                  icon: Icons.cell_tower_rounded,
                  iconColor: const Color(0xFF0284C7),
                  title: '局域网多端同步中心',
                  subtitle: '与 macOS / Windows 桌面端近场直连互传',
                  onTap: () => showDialog(
                    context: context,
                    builder: (_) => const LanPairingModal(),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: SoftButton(
                  key: const Key('profile_export_snapshot_btn'),
                  label: '导出备份快照',
                  icon: Icons.file_upload_outlined,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  onTap: () => showDialog(
                    context: context,
                    builder: (_) => const ExportSnapshotModal(),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SoftButton(
                  key: const Key('profile_import_snapshot_btn'),
                  label: '导入还原快照',
                  icon: Icons.file_download_outlined,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                  onTap: () => showDialog(
                    context: context,
                    builder: (_) => const ImportSnapshotModal(),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // 6. 「高级服务与关于」分组
          _ProfileGroupHeader(title: '高级服务与关于', theme: theme),
          SoftCard(
            padding: EdgeInsets.zero,
            child: Column(
              children: [
                ListenableBuilder(
                  listenable: RemoteApiService.instance,
                  builder: (context, _) {
                    final api = RemoteApiService.instance;
                    final String apiSubtitle;
                    if (!api.isPlatformSupported) {
                      apiSubtitle = '当前浏览器环境暂不支持局域网监听';
                    } else if (api.isRunning) {
                      apiSubtitle =
                          '运行中 · 端口 ${api.boundPort}${api.authEnabled ? ' · Token 鉴权' : ''}';
                    } else {
                      apiSubtitle = '未开启 · 点击配置端口、鉴权与请求日志';
                    }
                    return _ProfileNavTile(
                      key: const Key('profile_remote_api_tile'),
                      embedded: true,
                      icon: Icons.hub_rounded,
                      iconColor: api.isRunning
                          ? const Color(0xFF10B981)
                          : theme.accentColor,
                      title: '局域网远程控制 API',
                      subtitle: apiSubtitle,
                      trailing: api.isRunning
                          ? Container(
                              margin: const EdgeInsets.only(right: 4),
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 7, vertical: 2),
                              decoration: BoxDecoration(
                                color: const Color(0xFF10B981)
                                    .withValues(alpha: 0.14),
                                borderRadius: MellowRadii.borderPill,
                              ),
                              child: Text(
                                ':${api.boundPort}',
                                style: const TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFF10B981),
                                ),
                              ),
                            )
                          : null,
                      onTap: () => showMobileRemoteApiSettingsSheet(context),
                    );
                  },
                ),
                _ProfileGroupDivider(isDark: isDark),
                StatefulBuilder(
                  builder: (context, setTileState) {
                    return GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onLongPress: () async {
                        try {
                          final service = VersionCheckService();
                          final mockVersion =
                              await service.checkLatestVersion(forceMock: true);
                          if (!context.mounted) return;
                          if (mockVersion != null) {
                            await UpdateDialog.show(context, mockVersion);
                          }
                        } catch (_) {}
                      },
                      child: _ProfileNavTile(
                        embedded: true,
                        icon: Icons.system_update_alt_rounded,
                        iconColor: theme.accentColor,
                        title:
                            _isCheckingUpdateMobile ? '正在检测最新版本...' : '检查新版本更新',
                        subtitle: _isCheckingUpdateMobile
                            ? '正在连接镜像源并比对 SHA256...'
                            : '当前版本 v$versionName · 检测 GitHub Releases',
                        trailing: _isCheckingUpdateMobile
                            ? Padding(
                                padding: const EdgeInsets.only(right: 4),
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: theme.accentColor,
                                  ),
                                ),
                              )
                            : null,
                        onTap: _isCheckingUpdateMobile
                            ? () {}
                            : () async {
                                setTileState(
                                    () => _isCheckingUpdateMobile = true);
                                try {
                                  final service = VersionCheckService();
                                  final newVersion =
                                      await service.checkLatestVersion();
                                  if (!context.mounted) return;
                                  if (newVersion != null) {
                                    await UpdateDialog.show(
                                        context, newVersion);
                                  } else {
                                    showMellowToast(
                                      context,
                                      '已是最新版本 (v${service.currentVersionName})',
                                      icon: Icons.verified_rounded,
                                    );
                                  }
                                } catch (e) {
                                  if (context.mounted) {
                                    showMellowToast(
                                      context,
                                      '检查更新失败: $e',
                                      isError: true,
                                    );
                                  }
                                } finally {
                                  if (context.mounted) {
                                    setTileState(
                                        () => _isCheckingUpdateMobile = false);
                                  }
                                }
                              },
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const MellowBrandLogo(
                    size: 26, borderRadius: 8, showGlow: true),
                const SizedBox(width: 8),
                Text(
                  'Mellow Music · 润音 v$versionName',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 12,
                    color: theme.textMuted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 顶部灵动岛区域滚动安全渐隐遮罩：避免列表内容滑入顶部灵动岛区时硬截断穿帮
class _TopSafeFadeMask extends StatelessWidget {
  final bool hasFloatingIsland;
  final Widget child;

  const _TopSafeFadeMask({
    required this.hasFloatingIsland,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (!hasFloatingIsland) return child;
    return ShaderMask(
      shaderCallback: (bounds) {
        if (bounds.height <= 48) {
          return const LinearGradient(
            colors: [Colors.black, Colors.black],
          ).createShader(bounds);
        }
        final clearStop = (14.0 / bounds.height).clamp(0.01, 0.12);
        final solidStop =
            (40.0 / bounds.height).clamp(clearStop + 0.01, 0.20);
        return LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: const [
            Colors.transparent,
            Colors.transparent,
            Colors.black,
            Colors.black,
          ],
          stops: [0.0, clearStop, solidStop, 1.0],
        ).createShader(bounds);
      },
      blendMode: BlendMode.dstIn,
      child: child,
    );
  }
}

/// 内置高质感渐变音符头像（彻底消除失效外链图片依赖，秒开零网络抖动）
class _MellowBuiltInAvatar extends StatelessWidget {
  final double size;
  final BorderRadius borderRadius;
  final double iconSize;

  const _MellowBuiltInAvatar({
    required this.size,
    required this.borderRadius,
    required this.iconSize,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final secondaryColor = Color.lerp(
          theme.accentColor,
          const Color(0xFF7C3AED),
          0.52,
        ) ??
        theme.accentColor;

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            theme.accentColor,
            secondaryColor,
          ],
        ),
        borderRadius: borderRadius,
        boxShadow: [
          BoxShadow(
            color: theme.accentColor.withValues(alpha: 0.28),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Positioned(
              right: -size * 0.22,
              bottom: -size * 0.22,
              child: Container(
                width: size * 0.78,
                height: size * 0.78,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.18),
                    width: 1.5,
                  ),
                ),
              ),
            ),
            Positioned(
              left: size * 0.1,
              top: size * 0.08,
              child: Container(
                width: size * 0.34,
                height: size * 0.18,
                decoration: BoxDecoration(
                  borderRadius: MellowRadii.borderPill,
                  color: Colors.white.withValues(alpha: 0.16),
                ),
              ),
            ),
            Icon(
              Icons.music_note_rounded,
              size: iconSize,
              color: Colors.white.withValues(alpha: 0.96),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProfileGroupHeader extends StatelessWidget {
  final String title;
  final ThemeProvider theme;

  const _ProfileGroupHeader({
    required this.title,
    required this.theme,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 6),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: theme.textMuted,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}

class _ProfileGroupDivider extends StatelessWidget {
  final bool isDark;

  const _ProfileGroupDivider({required this.isDark});

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      thickness: 0.7,
      indent: 52,
      endIndent: 14,
      color: MellowColors.borderSubtle(isDark),
    );
  }
}

class _ProfileNavTile extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final Widget? trailing;
  final bool embedded;

  const _ProfileNavTile({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.trailing,
    this.embedded = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final content = Padding(
      padding: EdgeInsets.symmetric(
        horizontal: 14,
        vertical: embedded ? 10 : 12,
      ),
      child: Row(
        children: [
          Container(
            padding: EdgeInsets.all(embedded ? 7 : 8),
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(embedded ? 9 : 10),
            ),
            child: Icon(icon, color: iconColor, size: embedded ? 18 : 20),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: 1.5),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: theme.textMuted),
                ),
              ],
            ),
          ),
          if (trailing != null) trailing!,
          Icon(Icons.chevron_right_rounded, size: 19, color: theme.textMuted),
        ],
      ),
    );

    if (embedded) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: content,
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: theme.cardColor.withValues(alpha: theme.isDarkMode ? 0.6 : 0.9),
          borderRadius: MellowRadii.borderR16,
          border: Border.all(
            color: theme.borderColor.withValues(alpha: 0.5),
            width: 0.8,
          ),
        ),
        child: content,
      ),
    );
  }
}
