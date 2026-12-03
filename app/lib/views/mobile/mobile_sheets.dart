import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../core/audio/audio_player_service.dart';
import '../../core/audio/track_model.dart';
import '../../design_system/acoustic_mesh_glow.dart';
import '../../design_system/mellow_image.dart';
import '../../design_system/soft_button.dart';
import '../../design_system/soft_card.dart';
import '../../design_system/theme_provider.dart';
import '../../design_system/tokens.dart';
import '../common/modals.dart';
import 'widgets/mobile_track_tile.dart';

/// 1. 移动端全屏播放器/歌词页 (大黑胶与动效双语歌词横滑切换)
class MobilePlayerBottomSheet extends StatefulWidget {
  final VoidCallback onClose;
  const MobilePlayerBottomSheet({super.key, required this.onClose});

  @override
  State<MobilePlayerBottomSheet> createState() =>
      _MobilePlayerBottomSheetState();
}

class _MobilePlayerBottomSheetState extends State<MobilePlayerBottomSheet>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late PageController _pageController;
  late AnimationController _turntableController;
  final ScrollController _lyricScrollController = ScrollController();

  int _currentPage = 0; // 0: 黑胶大碟, 1: 全屏歌词
  int _lastActiveIndex = -1;
  String? _lastLyricTrackId;
  int _lastLyricCount = -1;
  List<GlobalKey> _lyricLineKeys = [];

  double? _dragPositionMs;
  DateTime? _manualScrollLockUntil;
  Timer? _cooldownTimer;
  bool _isForeground = true;
  bool _isTickerEnabled = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pageController = PageController();
    _turntableController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 22),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isTickerEnabled = TickerMode.valuesOf(context).enabled;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isForeground = state == AppLifecycleState.resumed;
    if (!_isForeground && _turntableController.isAnimating) {
      _turntableController.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cooldownTimer?.cancel();
    _pageController.dispose();
    _turntableController.dispose();
    _lyricScrollController.dispose();
    super.dispose();
  }

  bool get _isInManualCooldown {
    final until = _manualScrollLockUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  void _enterManualScrollCooldown() {
    final wasLocked = _isInManualCooldown;
    _manualScrollLockUntil = DateTime.now().add(const Duration(seconds: 4));
    _cooldownTimer?.cancel();
    _cooldownTimer = Timer(const Duration(seconds: 4), () {
      if (mounted) {
        setState(() {});
      }
    });
    if (!wasLocked && mounted) {
      setState(() {});
    }
  }

  void _ensureLyricKeysSynced(Track track) {
    if (_lastLyricTrackId != track.id ||
        _lastLyricCount != track.lyrics.length) {
      _lastLyricTrackId = track.id;
      _lastLyricCount = track.lyrics.length;
      _lastActiveIndex = -1;
      _lyricLineKeys = List.generate(track.lyrics.length, (_) => GlobalKey());
    }
  }

  void _scrollToActiveLine(int index, {bool force = false}) {
    if (index < 0 || index >= _lyricLineKeys.length) return;
    if (!force && (_isInManualCooldown || index == _lastActiveIndex)) return;
    _lastActiveIndex = index;
    final keyCtx = _lyricLineKeys[index].currentContext;
    if (keyCtx != null) {
      Scrollable.ensureVisible(
        keyCtx,
        alignment: 0.42,
        duration: const Duration(milliseconds: 340),
        curve: Curves.easeOutCubic,
      );
    }
  }

  int _resolveActiveLyricIndex(Track track, Duration pos) {
    if (track.lyrics.isEmpty) return 0;
    int activeLineIndex = 0;
    for (int i = 0; i < track.lyrics.length; i++) {
      if (pos >= track.lyrics[i].time) {
        activeLineIndex = i;
      } else {
        break;
      }
    }
    return activeLineIndex;
  }

  void _syncTurntableAnimation(bool isPlaying) {
    if (isPlaying && _isForeground && _isTickerEnabled && _currentPage == 0) {
      if (!_turntableController.isAnimating) _turntableController.repeat();
    } else {
      if (_turntableController.isAnimating) _turntableController.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    return Selector<
        AudioPlayerService,
        ({
          Track? track,
          bool isPlaying,
          bool isFav,
          PlaybackMode mode,
          double volume,
          int durationMs,
        })>(
      selector: (_, p) {
        final t = p.currentTrack;
        return (
          track: t,
          isPlaying: p.isPlaying,
          isFav: t != null && p.isFavorite(t.id),
          mode: p.playbackMode,
          volume: p.volume,
          durationMs: p.duration.inMilliseconds,
        );
      },
      builder: (context, snap, _) {
        final track = snap.track;
        if (track == null) {
          _syncTurntableAnimation(false);
          return Container(
            height: MediaQuery.of(context).size.height * 0.5,
            decoration: BoxDecoration(
              color: theme.canvasColor,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(32)),
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.music_note_rounded,
                      size: 48, color: theme.textMuted),
                  const SizedBox(height: 16),
                  Text('暂未播放任何歌曲',
                      style: TextStyle(
                          color: theme.textSecondary,
                          fontSize: 16,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  Text('前往发现页或搜索以挑选心仪单曲',
                      style: TextStyle(color: theme.textMuted, fontSize: 13)),
                  const SizedBox(height: 20),
                  SoftButton(
                      label: '返回', onTap: widget.onClose, isPill: true),
                ],
              ),
            ),
          );
        }

        _ensureLyricKeysSynced(track);
        _syncTurntableAnimation(snap.isPlaying);

        final overlayStyle = isDark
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

        final topPadding = MediaQuery.viewPaddingOf(context).top;
        final bottomPadding = MediaQuery.viewPaddingOf(context).bottom;
        final effectiveTop = max(topPadding, 20.0);

        return Scaffold(
          backgroundColor: theme.canvasColor,
          body: AnnotatedRegion<SystemUiOverlayStyle>(
            value: overlayStyle,
            child: Stack(
              children: [
                const Positioned.fill(child: AcousticMeshGlow()),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: effectiveTop + 56.0,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            (isDark ? Colors.black : Colors.white)
                                .withValues(alpha: isDark ? 0.22 : 0.12),
                            Colors.transparent,
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                Column(
                  children: [
                    // 顶栏
                    Padding(
                      padding: EdgeInsets.only(
                        top: effectiveTop + 4.0,
                        left: 16.0,
                        right: 16.0,
                        bottom: 4.0,
                      ),
                      child: SizedBox(
                        height: 44.0,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            IconButton(
                              icon: Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 30,
                                color: theme.textPrimary.withValues(alpha: 0.9),
                              ),
                              tooltip: '收起',
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 40, minHeight: 40),
                              onPressed: widget.onClose,
                            ),
                            const Spacer(),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  icon: Icon(
                                    snap.isFav
                                        ? Icons.favorite_rounded
                                        : Icons.favorite_border_rounded,
                                    color: snap.isFav
                                        ? Colors.pinkAccent
                                        : theme.textSecondary
                                            .withValues(alpha: 0.85),
                                    size: 22,
                                  ),
                                  tooltip: '红心收藏',
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 38, minHeight: 38),
                                  onPressed: () =>
                                      player.toggleFavorite(track.id, track),
                                ),
                                const SizedBox(width: 4),
                                IconButton(
                                  icon: Icon(
                                    Icons.bookmark_add_outlined,
                                    color: theme.textSecondary
                                        .withValues(alpha: 0.85),
                                    size: 22,
                                  ),
                                  tooltip: '收藏至歌单',
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                      minWidth: 38, minHeight: 38),
                                  onPressed: () => showDialog(
                                    context: context,
                                    builder: (_) =>
                                        AddToPlaylistModal(track: track),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),

                    // 中间黑胶与歌词横滑区域（仅内部进度/歌词区局部监听 positionListenable）
                    Expanded(
                      child: ValueListenableBuilder<Duration>(
                        valueListenable: player.positionListenable,
                        builder: (context, pos, _) {
                          final activeLineIndex =
                              _resolveActiveLyricIndex(track, pos);
                          if (_currentPage == 1 && !_isInManualCooldown) {
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) {
                                _scrollToActiveLine(activeLineIndex);
                              }
                            });
                          }

                          return LayoutBuilder(
                            builder: (context, constraints) {
                              final availH = constraints.maxHeight;
                              final double discSize =
                                  (availH * 0.48).clamp(146.0, 246.0);
                              final double innerCoverSize = discSize * 0.42;
                              final double spacingBelowDisc =
                                  (availH < 400) ? 12.0 : 20.0;

                              return PageView(
                                controller: _pageController,
                                onPageChanged: (page) {
                                  setState(() => _currentPage = page);
                                  if (page == 1) {
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                      if (mounted) {
                                        _scrollToActiveLine(activeLineIndex,
                                            force: true);
                                      }
                                    });
                                  }
                                },
                                children: [
                                  // 0: 黑胶唱片页
                                  _buildVinylDiscPage(
                                    context,
                                    theme: theme,
                                    track: track,
                                    discSize: discSize,
                                    innerCoverSize: innerCoverSize,
                                    spacingBelowDisc: spacingBelowDisc,
                                    maxWidth: constraints.maxWidth,
                                    activeLineIndex: activeLineIndex,
                                  ),

                                  // 1: 全屏双语动效歌词页（GlobalKey + ensureVisible + 4s 冷却）
                                  _buildLyricsPage(
                                    context,
                                    theme: theme,
                                    player: player,
                                    track: track,
                                    activeLineIndex: activeLineIndex,
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),
                    ),

                    // 底部进度条与播放控制台
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                          24, 0, 24, max(bottomPadding, 16)),
                      child: Column(
                        children: [
                          // 双点分页指示器
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6.0),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                _buildPageIndicatorDot(
                                  isSelected: _currentPage == 0,
                                  theme: theme,
                                  isDark: isDark,
                                  onTap: () => _pageController.animateToPage(
                                    0,
                                    duration: MellowDurations.normal,
                                    curve: MellowDurations.standard,
                                  ),
                                ),
                                _buildPageIndicatorDot(
                                  isSelected: _currentPage == 1,
                                  theme: theme,
                                  isDark: isDark,
                                  onTap: () => _pageController.animateToPage(
                                    1,
                                    duration: MellowDurations.normal,
                                    curve: MellowDurations.standard,
                                  ),
                                ),
                              ],
                            ),
                          ),

                          // 局部刷新进度条与时间
                          ValueListenableBuilder<Duration>(
                            valueListenable: player.positionListenable,
                            builder: (context, pos, _) {
                              final totalMs = max(1, snap.durationMs);
                              final currentMs = (_dragPositionMs ??
                                      pos.inMilliseconds.toDouble())
                                  .clamp(0.0, totalMs.toDouble());
                              final posSeconds = (currentMs / 1000).toInt();
                              final posText =
                                  '${(posSeconds ~/ 60).toString().padLeft(2, '0')}:${(posSeconds % 60).toString().padLeft(2, '0')}';

                              return Column(
                                children: [
                                  SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: 4,
                                      activeTrackColor: theme.accentColor,
                                      inactiveTrackColor: isDark
                                          ? Colors.white12
                                          : Colors.black12,
                                      thumbColor: theme.accentColor,
                                      thumbShape: const RoundSliderThumbShape(
                                          enabledThumbRadius: 6),
                                    ),
                                    child: Slider(
                                      value: currentMs,
                                      max: totalMs.toDouble(),
                                      onChanged: (val) =>
                                          setState(() => _dragPositionMs = val),
                                      onChangeEnd: (val) {
                                        player.seek(Duration(
                                            milliseconds: val.toInt()));
                                        setState(() => _dragPositionMs = null);
                                      },
                                    ),
                                  ),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8),
                                    child: Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(posText,
                                            style: TextStyle(
                                                fontSize: 11,
                                                color: theme.textMuted)),
                                        Text(track.formattedDuration,
                                            style: TextStyle(
                                                fontSize: 11,
                                                color: theme.textMuted)),
                                      ],
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                          const SizedBox(height: 12),

                          // 控制按钮排
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                            children: [
                              IconButton(
                                icon: Icon(
                                  snap.mode == PlaybackMode.singleLoop
                                      ? Icons.repeat_one_rounded
                                      : (snap.mode == PlaybackMode.shuffle
                                          ? Icons.shuffle_rounded
                                          : Icons.repeat_rounded),
                                  color: theme.textSecondary,
                                ),
                                onPressed: () => player.cyclePlaybackMode(),
                              ),
                              SoftButton(
                                icon: Icons.skip_previous_rounded,
                                iconSize: 26,
                                isCircle: true,
                                onTap: () => player.previous(),
                              ),
                              SoftButton(
                                icon: snap.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                iconSize: 32,
                                isActive: true,
                                isCircle: true,
                                padding: const EdgeInsets.all(16),
                                onTap: () => player.togglePlay(),
                              ),
                              SoftButton(
                                icon: Icons.skip_next_rounded,
                                iconSize: 26,
                                isCircle: true,
                                onTap: () => player.next(),
                              ),
                              IconButton(
                                icon: const Icon(Icons.queue_music_rounded),
                                color: theme.textSecondary,
                                onPressed: () {
                                  showModalBottomSheet(
                                    context: context,
                                    backgroundColor: Colors.transparent,
                                    isScrollControlled: true,
                                    builder: (_) =>
                                        const MobileQueueBottomSheet(),
                                  );
                                },
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),

                          // 辅助入口栏 (FittedBox 防窄屏溢出 + 独立监听睡眠倒计时)
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    foregroundColor: _currentPage == 1
                                        ? theme.accentColor
                                        : null,
                                    backgroundColor: _currentPage == 1
                                        ? theme.accentColor
                                            .withValues(alpha: 0.12)
                                        : null,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    visualDensity: VisualDensity.compact,
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(12)),
                                  ),
                                  icon: Icon(
                                    _currentPage == 0
                                        ? Icons.lyrics_rounded
                                        : Icons.album_rounded,
                                    size: 16,
                                    color: _currentPage == 1
                                        ? theme.accentColor
                                        : null,
                                  ),
                                  label: Text(
                                    _currentPage == 0 ? '歌词' : '唱片',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: _currentPage == 1
                                          ? FontWeight.bold
                                          : FontWeight.normal,
                                      color: _currentPage == 1
                                          ? theme.accentColor
                                          : null,
                                    ),
                                  ),
                                  onPressed: () {
                                    final targetPage =
                                        _currentPage == 0 ? 1 : 0;
                                    _pageController.animateToPage(
                                      targetPage,
                                      duration: MellowDurations.normal,
                                      curve: MellowDurations.standard,
                                    );
                                  },
                                ),
                                const SizedBox(width: 6),
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  icon: const Icon(Icons.tune_rounded, size: 16),
                                  label: const Text('EQ',
                                      style: TextStyle(fontSize: 12)),
                                  onPressed: () {
                                    showDialog(
                                      context: context,
                                      builder: (_) => const EqualizerModal(),
                                    );
                                  },
                                ),
                                const SizedBox(width: 6),
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4),
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  icon: Icon(
                                    snap.volume > 0.5
                                        ? Icons.volume_up_rounded
                                        : (snap.volume > 0
                                            ? Icons.volume_down_rounded
                                            : Icons.volume_off_rounded),
                                    size: 16,
                                  ),
                                  label: Text(
                                      '音量 ${(snap.volume * 100).toInt()}%',
                                      style: const TextStyle(fontSize: 12)),
                                  onPressed: () {
                                    showDialog(
                                      context: context,
                                      builder: (_) =>
                                          const _MobileVolumeDialog(),
                                    );
                                  },
                                ),
                                const SizedBox(width: 6),
                                ValueListenableBuilder<Duration?>(
                                  valueListenable:
                                      player.sleepRemainingListenable,
                                  builder: (context, remaining, _) {
                                    final hasTimer =
                                        player.sleepTimerMinutes != null;
                                    final remSec = remaining?.inSeconds ??
                                        player.sleepTimerRemainingSeconds;
                                    final timerText = hasTimer
                                        ? (player.pauseAfterCurrent
                                            ? '播完停'
                                            : '${max(1, (remSec / 60).ceil())}分')
                                        : '定时';
                                    return TextButton.icon(
                                      style: TextButton.styleFrom(
                                        foregroundColor: hasTimer
                                            ? theme.accentColor
                                            : null,
                                        backgroundColor: hasTimer
                                            ? theme.accentColor
                                                .withValues(alpha: 0.12)
                                            : null,
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 4),
                                        visualDensity: VisualDensity.compact,
                                        shape: RoundedRectangleBorder(
                                            borderRadius:
                                                BorderRadius.circular(12)),
                                      ),
                                      icon: Icon(
                                        hasTimer
                                            ? Icons.hourglass_top_rounded
                                            : Icons.bedtime_rounded,
                                        size: 16,
                                        color: hasTimer
                                            ? theme.accentColor
                                            : null,
                                      ),
                                      label: Text(
                                        timerText,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: hasTimer
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                          color: hasTimer
                                              ? theme.accentColor
                                              : null,
                                        ),
                                      ),
                                      onPressed: () {
                                        showDialog(
                                          context: context,
                                          builder: (_) =>
                                              const SleepTimerModal(),
                                        );
                                      },
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPageIndicatorDot({
    required bool isSelected,
    required ThemeProvider theme,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4.0, vertical: 4.0),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOutCubic,
          width: isSelected ? 18.0 : 6.0,
          height: 5.0,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(3.0),
            color: isSelected
                ? theme.accentColor
                : (isDark ? Colors.white24 : Colors.black26),
          ),
        ),
      ),
    );
  }

  Widget _buildVinylDiscPage(
    BuildContext context, {
    required ThemeProvider theme,
    required Track track,
    required double discSize,
    required double innerCoverSize,
    required double spacingBelowDisc,
    required double maxWidth,
    required int activeLineIndex,
  }) {
    final isDark = theme.isDarkMode;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _pageController.animateToPage(
        1,
        duration: MellowDurations.normal,
        curve: MellowDurations.standard,
      ),
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            RepaintBoundary(
              child: AnimatedBuilder(
                animation: _turntableController,
                builder: (context, child) {
                  return Transform.rotate(
                    angle: _turntableController.value * 2 * pi,
                    child: child,
                  );
                },
                child: Container(
                  width: discSize,
                  height: discSize,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF141414),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.35),
                        blurRadius: 28,
                        offset: const Offset(0, 10),
                      ),
                    ],
                    border: Border.all(
                      color: const Color(0xFF282828),
                      width: max(3.0, discSize * 0.02),
                    ),
                  ),
                  child: Center(
                    child: MellowImage(
                      url: track.coverUrl,
                      width: innerCoverSize,
                      height: innerCoverSize,
                      borderRadius: MellowRadii.borderPill,
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(height: spacingBelowDisc),

            // 左右安全水平边距防长歌名边缘裁剪
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Flexible(
                    child: Text(
                      track.title,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (isPreviewTrack(track)) ...[
                    const SizedBox(width: 8),
                    const MobilePreviewBadge(),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Text(
                track.artist,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, color: theme.textSecondary),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(height: 8),
            GestureDetector(
              onTap: () => showDialog(
                context: context,
                builder: (_) => SourceSwitcherModal(track: track),
              ),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: theme.accentColor.withValues(alpha: 0.3),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.swap_calls_rounded,
                        size: 13, color: theme.accentColor),
                    const SizedBox(width: 4),
                    Text(
                      '${AudioPlayerService.formatSourceDisplayName(track.source)} · 点击换源',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: theme.accentColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _pageController.animateToPage(
                1,
                duration: MellowDurations.normal,
                curve: MellowDurations.standard,
              ),
              child: Container(
                constraints:
                    BoxConstraints(maxWidth: min(320.0, maxWidth - 48)),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                decoration: BoxDecoration(
                  color: (isDark ? Colors.white : Colors.black)
                      .withValues(alpha: isDark ? 0.08 : 0.05),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: (isDark ? Colors.white : Colors.black)
                        .withValues(alpha: isDark ? 0.12 : 0.08),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.lyrics_rounded,
                      size: 14,
                      color: track.lyrics.isNotEmpty
                          ? theme.accentColor
                          : theme.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        track.lyrics.isNotEmpty
                            ? track.lyrics[activeLineIndex].text
                            : '轻触唱片或向左滑动查看歌词',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: track.lyrics.isNotEmpty
                              ? FontWeight.w500
                              : FontWeight.normal,
                          color: track.lyrics.isNotEmpty
                              ? theme.textPrimary.withValues(alpha: 0.9)
                              : theme.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: theme.textSecondary.withValues(alpha: 0.7),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLyricsPage(
    BuildContext context, {
    required ThemeProvider theme,
    required AudioPlayerService player,
    required Track track,
    required int activeLineIndex,
  }) {
    if (track.lyrics.isEmpty) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _pageController.animateToPage(
          0,
          duration: MellowDurations.normal,
          curve: MellowDurations.standard,
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.12),
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.music_note_rounded,
                    size: 32, color: theme.accentColor),
              ),
              const SizedBox(height: 16),
              Text(
                '纯音乐，请欣赏',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '暂无匹配歌词 · 点击返回唱片',
                style: TextStyle(fontSize: 12, color: theme.textMuted),
              ),
            ],
          ),
        ),
      );
    }

    return Stack(
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification is ScrollStartNotification &&
                notification.dragDetails != null) {
              _enterManualScrollCooldown();
            } else if (notification is UserScrollNotification &&
                notification.direction != ScrollDirection.idle) {
              _enterManualScrollCooldown();
            }
            return false;
          },
          child: SingleChildScrollView(
            controller: _lyricScrollController,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.symmetric(vertical: 140, horizontal: 24),
            child: Column(
              children: List.generate(track.lyrics.length, (idx) {
                final line = track.lyrics[idx];
                final isActive = idx == activeLineIndex;
                final hasTrans = line.translation != null &&
                    line.translation!.trim().isNotEmpty;
                return GestureDetector(
                  key: _lyricLineKeys[idx],
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    _manualScrollLockUntil = null;
                    _cooldownTimer?.cancel();
                    player.seek(line.time);
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _scrollToActiveLine(idx, force: true);
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          line.text,
                          style: TextStyle(
                            fontSize: isActive ? 20 : 15,
                            fontWeight:
                                isActive ? FontWeight.bold : FontWeight.w500,
                            color: isActive
                                ? theme.accentColor
                                : theme.textMuted,
                            height: 1.35,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        if (hasTrans) ...[
                          const SizedBox(height: 4),
                          Text(
                            line.translation!.trim(),
                            style: TextStyle(
                              fontSize: isActive ? 14 : 12.5,
                              color: isActive
                                  ? theme.accentColor.withValues(alpha: 0.78)
                                  : theme.textMuted.withValues(alpha: 0.7),
                              height: 1.3,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ],
                    ),
                  ),
                );
              }),
            ),
          ),
        ),

        // 手动浏览 4 秒冷却期间提供「回到当前歌词」快捷微胶囊
        if (_isInManualCooldown)
          Positioned(
            right: 18,
            bottom: 14,
            child: GestureDetector(
              onTap: () {
                setState(() {
                  _manualScrollLockUntil = null;
                  _cooldownTimer?.cancel();
                });
                _scrollToActiveLine(activeLineIndex, force: true);
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: theme.cardColor.withValues(alpha: 0.92),
                  borderRadius: MellowRadii.borderPill,
                  border: Border.all(
                      color: theme.accentColor.withValues(alpha: 0.4)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.15),
                      blurRadius: 8,
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.my_location_rounded,
                        size: 13, color: theme.accentColor),
                    const SizedBox(width: 4),
                    Text(
                      '定位当前歌词',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: theme.accentColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 2. 移动端待播队列底部弹层（支持单曲删除、全部清空、打开时自动定位当前播放曲目）
class MobileQueueBottomSheet extends StatefulWidget {
  const MobileQueueBottomSheet({super.key});

  @override
  State<MobileQueueBottomSheet> createState() => _MobileQueueBottomSheetState();
}

class _MobileQueueBottomSheetState extends State<MobileQueueBottomSheet> {
  final ScrollController _scrollController = ScrollController();
  static const double _itemExtent = 70.0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollToCurrentTrack();
    });
  }

  void _scrollToCurrentTrack() {
    if (!mounted || !_scrollController.hasClients) return;
    final player = context.read<AudioPlayerService>();
    final curIdx = player.currentIndex;
    if (curIdx <= 0 || curIdx >= player.playlist.length) return;
    final viewport = _scrollController.position.viewportDimension;
    final maxScroll = _scrollController.position.maxScrollExtent;
    final target = (curIdx * _itemExtent - viewport * 0.35).clamp(0.0, maxScroll);
    _scrollController.jumpTo(target);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;

    return Selector<AudioPlayerService, ({List<Track> playlist, int currentIndex})>(
      selector: (_, p) => (playlist: p.playlist, currentIndex: p.currentIndex),
      builder: (context, data, _) {
        return Container(
          height: MediaQuery.of(context).size.height * 0.65,
          decoration: BoxDecoration(
            color: theme.cardColor,
            borderRadius: const BorderRadius.vertical(top: MellowRadii.r28),
          ),
          padding: EdgeInsets.fromLTRB(18, 18, 18, 14 + bottomInset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      '当前播放队列 (${data.playlist.length})',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (data.playlist.isNotEmpty) ...[
                        SoftButton(
                          key: const Key('queue_clear_all_button'),
                          icon: Icons.delete_outline_rounded,
                          isCircle: true,
                          tooltip: '清空队列',
                          onTap: () => player.clearQueue(),
                        ),
                        const SizedBox(width: 8),
                      ],
                      SoftButton(
                        icon: Icons.close_rounded,
                        isCircle: true,
                        tooltip: '关闭',
                        onTap: () => Navigator.of(context).pop(),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: data.playlist.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.queue_music_rounded,
                                size: 46, color: theme.textMuted),
                            const SizedBox(height: 10),
                            Text(
                              '当前待播队列为空',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: theme.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              '点击发现或搜索曲目即可自动加入队列',
                              style: TextStyle(
                                  fontSize: 12, color: theme.textMuted),
                            ),
                          ],
                        ),
                      )
                    : ListView.builder(
                        controller: _scrollController,
                        physics: const BouncingScrollPhysics(),
                        itemExtent: _itemExtent,
                        itemCount: data.playlist.length,
                        itemBuilder: (context, idx) {
                          final t = data.playlist[idx];
                          final isCur = idx == data.currentIndex;

                          return Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: SoftCard(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 12, vertical: 8),
                              borderRadius: MellowRadii.borderR12,
                              color: isCur
                                  ? theme.accentColor.withValues(alpha: 0.12)
                                  : null,
                              onTap: () => player.playPlaylist(
                                data.playlist,
                                startIndex: idx,
                              ),
                              child: Row(
                                children: [
                                  MellowImage(
                                    url: t.coverUrl,
                                    width: 38,
                                    height: 38,
                                    borderRadius: MellowRadii.borderR8,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Row(
                                          children: [
                                            Flexible(
                                              child: Text(
                                                t.title,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontWeight: isCur
                                                      ? FontWeight.bold
                                                      : FontWeight.w600,
                                                  fontSize: 13.5,
                                                  color: isCur
                                                      ? theme.accentColor
                                                      : theme.textPrimary,
                                                ),
                                              ),
                                            ),
                                            if (isPreviewTrack(t)) ...[
                                              const SizedBox(width: 5),
                                              const MobilePreviewBadge(),
                                            ],
                                          ],
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          t.artist,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: isCur
                                                ? theme.accentColor
                                                    .withValues(alpha: 0.8)
                                                : theme.textMuted,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  if (isCur)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 4),
                                      child: Icon(Icons.graphic_eq_rounded,
                                          color: theme.accentColor, size: 19),
                                    ),
                                  IconButton(
                                    key: Key('queue_remove_track_$idx'),
                                    tooltip: '从队列移除',
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                        minWidth: 32, minHeight: 32),
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(Icons.close_rounded,
                                        color: theme.textMuted, size: 18),
                                    onPressed: () => player.removeTrackAt(idx),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 移动端音量微调弹层组件
class _MobileVolumeDialog extends StatelessWidget {
  const _MobileVolumeDialog();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final volume = context.select<AudioPlayerService, double>((p) => p.volume);
    final isDark = theme.isDarkMode;

    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 32),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
        decoration: BoxDecoration(
          color: theme.cardColor,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.12),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
          border: Border.all(
            color: theme.borderColor.withValues(alpha: 0.6),
            width: 0.8,
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(
                      volume > 0.5
                          ? Icons.volume_up_rounded
                          : (volume > 0
                              ? Icons.volume_down_rounded
                              : Icons.volume_off_rounded),
                      color: theme.accentColor,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '软音量微调',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: theme.textPrimary,
                      ),
                    ),
                  ],
                ),
                Text(
                  '${(volume * 100).toInt()}%',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13,
                    color: theme.accentColor,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                activeTrackColor: theme.accentColor,
                inactiveTrackColor: theme.borderColor.withValues(alpha: 0.4),
                thumbColor: theme.accentColor,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                trackHeight: 4,
              ),
              child: Slider(
                value: volume.clamp(0.0, 1.0),
                min: 0.0,
                max: 1.0,
                onChanged: (v) => player.setVolume(v),
              ),
            ),
            const SizedBox(height: 6),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  TextButton(
                    onPressed: () => player.setVolume(0.0),
                    child: const Text('静音', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: () => player.setVolume(0.5),
                    child: const Text('50%', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: () => player.setVolume(1.0),
                    child: const Text('100%', style: TextStyle(fontSize: 12)),
                  ),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('完成',
                        style: TextStyle(
                            fontSize: 12, fontWeight: FontWeight.bold)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
