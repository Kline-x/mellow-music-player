import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/sources/daily_recommend_service.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import 'desktop_song_table_view.dart';

/// 3.6. 每日推荐歌单详情页 (DesktopDailyRecommendView)
/// 去除无谓 `context.watch<AudioPlayerService>()`，整页合并为单一 `CustomScrollView` + `SliverFixedExtentList` 惰性虚拟化
class DesktopDailyRecommendView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;

  const DesktopDailyRecommendView({
    super.key,
    required this.onNavigate,
  });

  @override
  State<DesktopDailyRecommendView> createState() => _DesktopDailyRecommendViewState();
}

class _DesktopDailyRecommendViewState extends State<DesktopDailyRecommendView> {
  bool _isLoading = true;
  bool _isRefreshing = false;

  @override
  void initState() {
    super.initState();
    _loadDailyTracks();
  }

  void _loadDailyTracks() async {
    final service = DailyRecommendService.instance;
    if (service.getDailyRecommendTracks(limit: 30).isNotEmpty &&
        service.hasTracks) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
      return;
    }
    await service.getDailyRecommendTracksAsync(limit: 30);
    if (mounted) {
      setState(() => _isLoading = false);
    }
  }

  Future<void> _handleRefreshBatch() async {
    if (_isRefreshing) return;
    setState(() => _isRefreshing = true);
    try {
      await DailyRecommendService.instance.getDailyRecommendTracksAsync(
        limit: 30,
        forceRefresh: true,
      );
    } finally {
      if (mounted) {
        setState(() => _isRefreshing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return ListenableBuilder(
      listenable: DailyRecommendService.instance,
      builder: (context, _) {
        final service = DailyRecommendService.instance;
        final tracks = service.getDailyRecommendTracks(limit: 30);
        final greeting = service.getGreeting();
        final dayStr = service.getFormattedDay();
        final weekdayStr = service.getFormattedWeekday();
        final monthYearStr = service.getFormattedMonthYear();
        final isSpinning = _isRefreshing || service.isLoading;

        return DesktopSongTableView(
          tracks: tracks,
          padding: const EdgeInsets.fromLTRB(32, 20, 32, 128),
          emptyMessage: (_isLoading || service.isLoading)
              ? '正在拉取今日专属日推曲目...'
              : '今日暂无推荐曲目',
          onIndexTap: (idx) {
            player.playPlaylist(tracks, startIndex: idx);
          },
          headerSlivers: [
            SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 顶部返回按钮与层级导航
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => widget.onNavigate('discover'),
                      borderRadius: BorderRadius.circular(20),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SoftButton(
                              icon: Icons.arrow_back_rounded,
                              isCircle: true,
                              onTap: () => widget.onNavigate('discover'),
                            ),
                            const SizedBox(width: 12),
                            Text('发现音乐', style: TextStyle(color: theme.textSecondary, fontSize: 13, fontWeight: FontWeight.w500)),
                            const SizedBox(width: 8),
                            Icon(Icons.chevron_right_rounded, size: 16, color: theme.textMuted),
                            const SizedBox(width: 8),
                            Text('每日推荐', style: TextStyle(color: theme.accentColor, fontSize: 13, fontWeight: FontWeight.bold)),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),

                  // 拟物日历便签头大卡片 Banner
                  SoftCard(
                    padding: const EdgeInsets.all(24),
                    borderRadius: MellowRadii.borderR24,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Container(
                          width: 156,
                          height: 156,
                          decoration: BoxDecoration(
                            color: isDark ? const Color(0xFF1E2028) : Colors.white,
                            borderRadius: MellowRadii.borderR20,
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFFFF3366).withValues(alpha: 0.28),
                                blurRadius: 20,
                                offset: const Offset(0, 8),
                              ),
                            ],
                            border: Border.all(
                              color: isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.06),
                              width: 0.8,
                            ),
                          ),
                          child: Column(
                            children: [
                              Container(
                                height: 40,
                                width: double.infinity,
                                decoration: const BoxDecoration(
                                  gradient: LinearGradient(
                                    colors: [Color(0xFFFF3366), Color(0xFFFF655B)],
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                  ),
                                  borderRadius: BorderRadius.only(
                                    topLeft: Radius.circular(19),
                                    topRight: Radius.circular(19),
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  '$monthYearStr · $weekdayStr',
                                  style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold, letterSpacing: 0.5),
                                ),
                              ),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Text(
                                      dayStr,
                                      style: TextStyle(
                                        fontSize: 54,
                                        fontWeight: FontWeight.w900,
                                        height: 1.0,
                                        color: isDark ? Colors.white : const Color(0xFF1F2937),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFFF3366).withValues(alpha: 0.12),
                                        borderRadius: MellowRadii.borderPill,
                                      ),
                                      child: const Text(
                                        '每日06:00更新',
                                        style: TextStyle(fontSize: 10, color: Color(0xFFFF3366), fontWeight: FontWeight.bold),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 24),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                    decoration: BoxDecoration(
                                      gradient: const LinearGradient(
                                        colors: [Color(0xFFFF3366), Color(0xFFFF655B)],
                                      ),
                                      borderRadius: MellowRadii.borderPill,
                                    ),
                                    child: const Text(
                                      '每日推荐',
                                      style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w900),
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFF3366).withValues(alpha: 0.14),
                                      borderRadius: MellowRadii.borderPill,
                                    ),
                                    child: const Text(
                                      '专属声学算法推荐',
                                      style: TextStyle(color: Color(0xFFFF3366), fontSize: 11, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                  Text(
                                    '契合度 99.8%',
                                    style: TextStyle(fontSize: 12, color: theme.textMuted),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              Text(
                                greeting,
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w900,
                                  color: theme.textPrimary,
                                  letterSpacing: -0.5,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '根据你的近期听歌偏好与时光节律，为你精选 ${tracks.length} 首高保真温润纯音',
                                style: TextStyle(fontSize: 13, color: theme.textSecondary),
                              ),
                              const SizedBox(height: 18),
                              Wrap(
                                spacing: 12,
                                runSpacing: 10,
                                children: [
                                  SoftButton(
                                    label: '播放全部 (${tracks.length}首)',
                                    icon: Icons.play_arrow_rounded,
                                    isActive: true,
                                    isPill: true,
                                    padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                                    onTap: () {
                                      if (tracks.isNotEmpty) {
                                        player.playPlaylist(tracks, startIndex: 0);
                                      }
                                    },
                                  ),
                                  _DailyRefreshPillButton(
                                    key: const Key('desktop_daily_recommend_refresh_btn'),
                                    label: '换一批推荐',
                                    isSpinning: isSpinning,
                                    theme: theme,
                                    onTap: _handleRefreshBatch,
                                  ),
                                  SoftButton(
                                    label: '添加到播放列表',
                                    icon: Icons.playlist_add_rounded,
                                    isPill: true,
                                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                                    onTap: () {
                                      if (tracks.isNotEmpty) {
                                        player.appendPlaylist(tracks);
                                        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                          SnackBar(
                                            content: Text('已添加 ${tracks.length} 首每日推荐歌曲到播放列表'),
                                            behavior: SnackBarBehavior.floating,
                                            duration: const Duration(seconds: 2),
                                          ),
                                        );
                                      }
                                    },
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),

                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Text(
                          '今日专属曲目列表 (${tracks.length})',
                          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: theme.textPrimary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text('每日 06:00 自动刷新 · 支持随时换一批', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _DailyRefreshPillButton extends StatefulWidget {
  final String label;
  final bool isSpinning;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _DailyRefreshPillButton({
    super.key,
    required this.label,
    required this.isSpinning,
    required this.theme,
    required this.onTap,
  });

  @override
  State<_DailyRefreshPillButton> createState() =>
      _DailyRefreshPillButtonState();
}

class _DailyRefreshPillButtonState extends State<_DailyRefreshPillButton>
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
  void didUpdateWidget(covariant _DailyRefreshPillButton oldWidget) {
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
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: MellowRadii.borderPill,
            border: Border.all(
              color: accent.withValues(alpha: 0.28),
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
                  size: 18,
                  color: accent,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                widget.label,
                style: TextStyle(
                  fontSize: 13.5,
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
