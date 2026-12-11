import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/daily_recommend_service.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 1. 发现音乐主页 (DiscoverView - Bento Grid 仪表盘)
/// 使用 `CustomScrollView` + `SliverGrid` 消除 `shrinkWrap`，并移除整页 `context.watch<AudioPlayerService>()`
class DesktopDiscoverView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopDiscoverView({super.key, required this.onNavigate});

  @override
  State<DesktopDiscoverView> createState() => _DesktopDiscoverViewState();
}

class _DesktopDiscoverViewState extends State<DesktopDiscoverView> {
  final List<ImportedPlaylist> _testFallbackPlaylists =
      AudioPlayerService.isRunningInTest
          ? [
              ImportedPlaylist(
                id: 'test_curated_wuna',
                title: '东方禅境 · 幽篁古筝琴韵精选',
                coverUrl:
                    'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/69/49/61/694961f3-1414-355e-66e4-9649ba13ec55/23UM1IM57770.rgb.jpg/600x600bb.jpg',
                description: '甄选推荐歌单 · 4首单曲',
                trackCount: mockWuNaTracks.length,
                tracks: mockWuNaTracks,
              ),
            ]
          : [];
  List<ArtistProfile> _popularArtists = AudioPlayerService.isRunningInTest
      ? List.from(mockArtistsProfiles)
      : [];
  bool _isLoadingContent = false;
  bool _isStartingRoam = false;
  bool _isRefreshingDaily = false;
  bool _isRefreshingPlaylists = false;

  @override
  void initState() {
    super.initState();
    _loadRealDiscoverData();
  }

  void _loadRealDiscoverData() async {
    if (AudioPlayerService.isRunningInTest) return;
    setState(() => _isLoadingContent = true);
    try {
      final dailyFuture =
          DailyRecommendService.instance.getDailyRecommendTracksAsync(limit: 30);
      final playlistsFuture =
          DailyRecommendService.instance.getCuratedPlaylistsAsync(limit: 4);
      final artistsFuture = OnlineMusicService.fetchArtistList(limit: 8)
          .catchError((_) => <Map<String, dynamic>>[]);

      final res = await Future.wait([
        dailyFuture,
        playlistsFuture,
        artistsFuture,
      ]);
      if (mounted) {
        setState(() {
          final rawArtists = res[2] as List<Map<String, dynamic>>;
          _popularArtists = rawArtists.map((a) {
            final id = a['id']?.toString() ?? '';
            final name = a['name']?.toString() ?? '华语音乐人';
            final pic = a['img1v1Url']?.toString() ?? a['picUrl']?.toString() ?? '';
            final musicSize = (a['musicSize'] as num?)?.toInt() ?? 0;
            return ArtistProfile(
              id: id,
              name: name,
              role: '热门华语歌手 · $musicSize首单曲',
              fans: '华语热榜',
              bio: '热门入驻音乐人',
              avatarUrl: pic.isNotEmpty
                  ? pic
                  : NeteaseMusicService.fallbackCoverFor(name, '歌手'),
              musicSize: musicSize,
              albumSize: 0,
            );
          }).toList();
          _isLoadingContent = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingContent = false);
    }
  }

  Future<void> _handleRefreshDaily() async {
    if (_isRefreshingDaily) return;
    setState(() => _isRefreshingDaily = true);
    try {
      await DailyRecommendService.instance.getDailyRecommendTracksAsync(
        limit: 30,
        forceRefresh: true,
      );
    } finally {
      if (mounted) setState(() => _isRefreshingDaily = false);
    }
  }

  Future<void> _handleRefreshPlaylists() async {
    if (_isRefreshingPlaylists) return;
    setState(() => _isRefreshingPlaylists = true);
    try {
      await DailyRecommendService.instance.getCuratedPlaylistsAsync(
        limit: 4,
        forceRefresh: true,
      );
    } finally {
      if (mounted) setState(() => _isRefreshingPlaylists = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return ListenableBuilder(
      listenable: DailyRecommendService.instance,
      builder: (context, _) {
        final dailyService = DailyRecommendService.instance;
        final serviceCurated = dailyService.curatedPlaylists;

        return LayoutBuilder(
          builder: (context, constraints) {
            final contentWidth = (constraints.maxWidth - 64).clamp(240.0, 2000.0);
            final crossAxisCount = (contentWidth / 220).floor().clamp(2, 4);

            final displayPlaylists = serviceCurated.isNotEmpty
                ? serviceCurated.take(4).toList()
                : (_testFallbackPlaylists.isNotEmpty
                    ? _testFallbackPlaylists.take(4).toList()
                    : player.importedPlaylists.take(4).toList());

            return CustomScrollView(
              physics: const BouncingScrollPhysics(),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(32, 24, 32, 0),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // Bento Hero 席位 - 今日私享雷达
                        SoftCard(
                          padding: const EdgeInsets.all(28),
                          borderRadius: MellowRadii.borderR28,
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                          decoration: BoxDecoration(
                                            color: theme.accentColor.withValues(alpha: 0.15),
                                            borderRadius: MellowRadii.borderPill,
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(Icons.radar_rounded, size: 14, color: theme.accentColor),
                                              const SizedBox(width: 4),
                                              Text(
                                                '今日私享雷达',
                                                style: TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: theme.accentColor,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Flexible(
                                          child: Text(
                                            '根据您常听的古风与经典流行智能漫游',
                                            style: TextStyle(fontSize: 12, color: theme.textMuted),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 14),
                                    Text(
                                      '在静谧中邂逅共鸣 · 听见内心的温润回响',
                                      style: TextStyle(
                                        fontSize: 24,
                                        fontWeight: FontWeight.bold,
                                        color: theme.textPrimary,
                                        letterSpacing: -0.5,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      '精选推荐曲目，沉浸式 Modern Soft UI 交互体验',
                                      style: TextStyle(fontSize: 13.5, color: theme.textSecondary),
                                    ),
                                    const SizedBox(height: 20),
                                    Wrap(
                                      spacing: 12,
                                      runSpacing: 10,
                                      children: [
                                        SoftButton(
                                          label: _isStartingRoam ? '正在生成漫游...' : '开启漫游播放',
                                          icon: _isStartingRoam
                                              ? Icons.hourglass_top_rounded
                                              : Icons.play_arrow_rounded,
                                          isActive: true,
                                          isPill: true,
                                          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                                          onTap: _isStartingRoam
                                              ? null
                                              : () async {
                                                  var dailyTracks = dailyService
                                                      .getDailyRecommendTracks(
                                                          limit: 30);
                                                  if (dailyTracks.isEmpty ||
                                                      (!dailyService.hasTracks &&
                                                          !AudioPlayerService
                                                              .isRunningInTest)) {
                                                    setState(() =>
                                                        _isStartingRoam = true);
                                                    try {
                                                      final fetched =
                                                          await dailyService
                                                              .getDailyRecommendTracksAsync(
                                                                  limit: 30);
                                                      if (fetched.isNotEmpty) {
                                                        dailyTracks = fetched;
                                                      }
                                                    } catch (_) {
                                                    } finally {
                                                      if (mounted) {
                                                        setState(() =>
                                                            _isStartingRoam = false);
                                                      }
                                                    }
                                                  }
                                                  if (!mounted) return;
                                                  if (dailyTracks.isNotEmpty) {
                                                    player.playPlaylist(
                                                      dailyTracks,
                                                      startIndex: 0,
                                                    );
                                                  } else if (player
                                                      .playlist.isNotEmpty) {
                                                    player.playTrack(
                                                        player.playlist[0]);
                                                  } else {
                                                    final pool = getAllKnownTracks();
                                                    if (pool.isNotEmpty) {
                                                      player.playPlaylist(
                                                        pool,
                                                        startIndex: 0,
                                                      );
                                                    }
                                                  }
                                                },
                                        ),
                                        SoftButton(
                                          label: '查看完整推荐',
                                          icon: Icons.explore_outlined,
                                          isPill: true,
                                          onTap: () => widget.onNavigate('playlists'),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 24),
                              MellowImage(
                                url: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/58/8d/6d/588d6d61-fbac-148a-86bd-0030ce076ac1/23UM1IM57281.rgb.jpg/600x600bb.jpg',
                                width: 150,
                                height: 150,
                                borderRadius: MellowRadii.borderR20,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 24),

                        // 每日专属推荐 Bento 卡片
                        SoftCard(
                          padding: const EdgeInsets.all(22),
                          borderRadius: MellowRadii.borderR24,
                          onTap: () => widget.onNavigate('daily_recommend'),
                          child: Row(
                            children: [
                              Container(
                                width: 86,
                                height: 86,
                                decoration: BoxDecoration(
                                  gradient: const LinearGradient(
                                    colors: [Color(0xFFFF3366), Color(0xFFFF655B)],
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                  ),
                                  borderRadius: MellowRadii.borderR20,
                                  boxShadow: [
                                    BoxShadow(
                                      color: const Color(0xFFFF3366).withValues(alpha: 0.35),
                                      blurRadius: 16,
                                      offset: const Offset(0, 6),
                                    ),
                                  ],
                                ),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                      dailyService.getFormattedWeekday(),
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                        letterSpacing: 0.8,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      dailyService.getFormattedDay(),
                                      style: const TextStyle(color: Colors.white, fontSize: 32, fontWeight: FontWeight.w900, height: 1.1),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 20),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 4,
                                      crossAxisAlignment: WrapCrossAlignment.center,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                                          decoration: BoxDecoration(
                                            color: theme.accentColor.withValues(alpha: 0.14),
                                            borderRadius: MellowRadii.borderPill,
                                          ),
                                          child: Text(
                                            '专属日推 · 每日06:00更新',
                                            style: TextStyle(color: theme.accentColor, fontSize: 11, fontWeight: FontWeight.bold),
                                          ),
                                        ),
                                        Text(
                                          '共 ${dailyService.getDailyRecommendTracks(limit: 30).length} 首精选单曲',
                                          style: TextStyle(color: theme.textMuted, fontSize: 12),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      dailyService.getGreeting(),
                                      style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.bold, color: theme.textPrimary),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '根据您的真实听歌品味深度算法定制，点击查看今日完整推荐曲目',
                                      style: TextStyle(fontSize: 12.5, color: theme.textSecondary),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 12),
                              Wrap(
                                spacing: 10,
                                runSpacing: 8,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  _DiscoverRefreshPillButton(
                                    key: const Key('desktop_discover_refresh_daily_btn'),
                                    label: '换一批',
                                    isSpinning: _isRefreshingDaily || dailyService.isLoading,
                                    theme: theme,
                                    onTap: _handleRefreshDaily,
                                  ),
                                  SoftButton(
                                    label: '播放全部',
                                    icon: Icons.play_arrow_rounded,
                                    isActive: true,
                                    isPill: true,
                                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                    onTap: () {
                                      final tracks = dailyService.getDailyRecommendTracks(limit: 30);
                                      if (tracks.isNotEmpty) {
                                        player.playPlaylist(tracks, startIndex: 0);
                                      }
                                    },
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 32),

                        // 推荐歌单网格标题
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              '甄选歌单推荐',
                              style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold, color: theme.textPrimary),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _DiscoverRefreshPillButton(
                                  key: const Key('desktop_discover_refresh_playlists_btn'),
                                  label: '换一批',
                                  isSpinning: _isRefreshingPlaylists ||
                                      dailyService.isLoadingPlaylists,
                                  theme: theme,
                                  onTap: _handleRefreshPlaylists,
                                ),
                                const SizedBox(width: 8),
                                TextButton(
                                  onPressed: () => widget.onNavigate('playlists'),
                                  child: Text('查看全部 >', style: TextStyle(color: theme.accentColor)),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                      ],
                    ),
                  ),
                ),

                // 推荐歌单 Sliver 网格（彻底避免 shrinkWrap）
                if ((_isLoadingContent || dailyService.isLoadingPlaylists) &&
                    displayPlaylists.isEmpty)
                  const SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.symmetric(vertical: 40),
                      child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                    ),
                  )
                else if (displayPlaylists.isEmpty)
                  SliverToBoxAdapter(
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text('暂无推荐歌单，可前往歌单广场发现音乐', style: TextStyle(color: theme.textMuted)),
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    sliver: SliverGrid(
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: crossAxisCount,
                        crossAxisSpacing: 16,
                        mainAxisSpacing: 16,
                        childAspectRatio: 0.82,
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (context, idx) {
                          final pl = displayPlaylists[idx];
                          return _buildPlaylistCard(
                            context,
                            theme,
                            pl.title,
                            pl.description.isNotEmpty
                                ? pl.description
                                : '甄选推荐歌单 · ${pl.trackCount}首单曲',
                            pl.coverUrl,
                            () async {
                              if (pl.tracks.isNotEmpty) {
                                player.playPlaylist(pl.tracks, startIndex: 0);
                              } else {
                                final detail = await OnlineMusicService.importNeteasePlaylist(pl.id);
                                if (detail != null && detail.tracks.isNotEmpty) {
                                  player.playPlaylist(detail.tracks, startIndex: 0);
                                }
                              }
                            },
                          );
                        },
                        childCount: displayPlaylists.length,
                      ),
                    ),
                  ),

                // 热门入驻与关注歌手
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(32, 32, 32, 128),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '热门入驻与关注歌手',
                          style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold, color: theme.textPrimary),
                        ),
                        const SizedBox(height: 16),
                        if (_popularArtists.isNotEmpty)
                          Wrap(
                            spacing: 24,
                            runSpacing: 16,
                            children: _popularArtists.map((a) {
                              return _buildArtistAvatar(
                                context,
                                theme,
                                a.name,
                                a.role.split('·').first.trim(),
                                a.avatarUrl,
                                () => widget.onNavigate('artist_detail', '${a.id}:::${a.name}:::${a.avatarUrl}'),
                              );
                            }).toList(),
                          )
                        else if (_isLoadingContent)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 24),
                            child: Center(
                              child: SizedBox(
                                width: 24,
                                height: 24,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildPlaylistCard(
    BuildContext context,
    ThemeProvider theme,
    String title,
    String sub,
    String img,
    VoidCallback onPlay,
  ) {
    return SoftCard(
      padding: const EdgeInsets.all(10),
      onTap: onPlay,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Stack(
              children: [
                MellowImage(url: img, width: double.infinity, height: double.infinity, borderRadius: MellowRadii.borderR16),
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: theme.accentColor,
                      shape: BoxShape.circle,
                      boxShadow: const [BoxShadow(color: Colors.black26, blurRadius: 8)],
                    ),
                    child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 18),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Text(
            title,
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: theme.textPrimary),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Text(
            sub,
            style: TextStyle(fontSize: 11, color: theme.textMuted),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }

  Widget _buildArtistAvatar(
    BuildContext context,
    ThemeProvider theme,
    String name,
    String tag,
    String img,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        children: [
          Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: theme.accentColor.withValues(alpha: 0.4), width: 2),
            ),
            child: MellowAvatar(
              radius: 40,
              url: img,
            ),
          ),
          const SizedBox(height: 8),
          Text(name, style: TextStyle(fontWeight: FontWeight.bold, color: theme.textPrimary, fontSize: 13.5)),
          Text(tag, style: TextStyle(color: theme.textMuted, fontSize: 11)),
        ],
      ),
    );
  }
}

class _DiscoverRefreshPillButton extends StatefulWidget {
  final String label;
  final bool isSpinning;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _DiscoverRefreshPillButton({
    super.key,
    required this.label,
    required this.isSpinning,
    required this.theme,
    required this.onTap,
  });

  @override
  State<_DiscoverRefreshPillButton> createState() =>
      _DiscoverRefreshPillButtonState();
}

class _DiscoverRefreshPillButtonState extends State<_DiscoverRefreshPillButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 750),
    );
    if (widget.isSpinning) {
      _controller.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant _DiscoverRefreshPillButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isSpinning && !oldWidget.isSpinning) {
      _controller.repeat();
    } else if (!widget.isSpinning && oldWidget.isSpinning) {
      _controller.animateTo(1.0, duration: const Duration(milliseconds: 180)).then((_) {
        if (mounted && !widget.isSpinning) {
          _controller.reset();
        }
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = widget.theme.accentColor;
    final bgColor = widget.theme.isDarkMode
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.045);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: widget.isSpinning ? null : widget.onTap,
        borderRadius: MellowRadii.borderPill,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: MellowRadii.borderPill,
            border: Border.all(
              color: accent.withValues(alpha: 0.25),
              width: 0.8,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              RotationTransition(
                turns: _controller,
                child: Icon(
                  Icons.refresh_rounded,
                  size: 15,
                  color: accent,
                ),
              ),
              const SizedBox(width: 5),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: widget.theme.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
