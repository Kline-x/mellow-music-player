import 'dart:math';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/storage/storage_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../pages/mobile_nav_args.dart';

/// 应用内置灵动岛全局控制器（支持持久化和多处即时联动）
class MellowDynamicIslandController {
  static const String prefsKey = 'mellow_in_app_dynamic_island_enabled';

  /// 灵动岛开关实时状态（「我的」页面与顶层浮层即时联动）
  static final ValueNotifier<bool> enabledNotifier = ValueNotifier<bool>(true);

  /// 灵动岛当前是否处于二段展开态（跟随当前活跃岛屿实例重置，杜绝跨页面/跨测试泄漏）
  static final ValueNotifier<bool> isExpandedNotifier = ValueNotifier<bool>(false);

  static bool _loadedOnce = false;

  /// 绑定/重置当前视图树实例时复位展开态
  static void resetExpandedQuietly() {
    if (isExpandedNotifier.value) {
      isExpandedNotifier.value = false;
    }
  }

  /// 从 StorageService.instance.prefs 同步加载开关配置（默认 true）
  static void syncFromStorage({bool force = false}) {
    if (_loadedOnce && !force) return;
    _loadedOnce = true;
    try {
      final saved = StorageService.instance.prefs.getBool(prefsKey);
      if (saved != null && enabledNotifier.value != saved) {
        enabledNotifier.value = saved;
        if (!saved) {
          isExpandedNotifier.value = false;
        }
      }
    } catch (_) {
      // 测试环境未初始化 StorageService 时保持默认开启态
    }
  }

  /// 切换开关并立即持久化
  static Future<void> setEnabled(bool enabled) async {
    _loadedOnce = true;
    enabledNotifier.value = enabled;
    if (!enabled) {
      isExpandedNotifier.value = false;
    }
    try {
      await StorageService.instance.prefs.setBool(prefsKey, enabled);
    } catch (_) {}
  }

  static void setExpanded(bool expanded) {
    if (isExpandedNotifier.value != expanded) {
      isExpandedNotifier.value = expanded;
    }
  }

  static void collapse() => setExpanded(false);
}

/// 60fps 真实相位差 4 柱正弦动态声波频谱（暂停收敛为呼吸微点，退后台/隐藏/TickerMode 禁用自动停帧）
class MellowDynamicSpectrum extends StatefulWidget {
  final bool isPlaying;
  final Color color;
  final double maxHeight;
  final double barWidth;
  final double spacing;

  const MellowDynamicSpectrum({
    super.key,
    required this.isPlaying,
    required this.color,
    this.maxHeight = 15.0,
    this.barWidth = 2.4,
    this.spacing = 2.2,
  });

  @override
  State<MellowDynamicSpectrum> createState() => _MellowDynamicSpectrumState();
}

class _MellowDynamicSpectrumState extends State<MellowDynamicSpectrum>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _waveController;
  late final AnimationController _blendController;
  bool _isForeground = true;
  bool _isTickerEnabled = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _waveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    );
    _blendController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
      value: widget.isPlaying ? 1.0 : 0.0,
    );
    _blendController.addStatusListener(_onBlendStatusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isTickerEnabled = TickerMode.valuesOf(context).enabled;
    _syncAnimationState();
  }

  @override
  void didUpdateWidget(covariant MellowDynamicSpectrum oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isPlaying != widget.isPlaying) {
      _syncAnimationState();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (_isForeground != active) {
      _isForeground = active;
      _syncAnimationState();
    }
  }

  void _onBlendStatusChanged(AnimationStatus status) {
    // 收敛至静态微点后立即停掉波形主 Ticker，保证零功耗
    if (status == AnimationStatus.dismissed && _waveController.isAnimating) {
      _waveController.stop();
    }
  }

  void _syncAnimationState() {
    final canAnimate = _isForeground && _isTickerEnabled;
    if (!canAnimate) {
      if (_waveController.isAnimating) _waveController.stop();
      if (_blendController.isAnimating) _blendController.stop();
      return;
    }

    if (widget.isPlaying) {
      if (!_waveController.isAnimating) {
        _waveController.repeat();
      }
      if (_blendController.value < 1.0) {
        _blendController.forward();
      }
    } else {
      if (_blendController.value > 0.0) {
        _blendController.reverse();
      } else if (_waveController.isAnimating) {
        _waveController.stop();
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _blendController.removeStatusListener(_onBlendStatusChanged);
    _waveController.dispose();
    _blendController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final totalWidth = widget.barWidth * 4 + widget.spacing * 3;
    return RepaintBoundary(
      child: SizedBox(
        width: totalWidth,
        height: widget.maxHeight,
        child: AnimatedBuilder(
          animation: Listenable.merge([_waveController, _blendController]),
          builder: (context, _) {
            return CustomPaint(
              painter: _FourBarWavePainter(
                phase: _waveController.value * 2 * pi,
                blend: _blendController.value,
                color: widget.color,
                barWidth: widget.barWidth,
                spacing: widget.spacing,
                maxHeight: widget.maxHeight,
              ),
            );
          },
        ),
      ),
    );
  }
}

class _FourBarWavePainter extends CustomPainter {
  final double phase;
  final double blend;
  final Color color;
  final double barWidth;
  final double spacing;
  final double maxHeight;

  const _FourBarWavePainter({
    required this.phase,
    required this.blend,
    required this.color,
    required this.barWidth,
    required this.spacing,
    required this.maxHeight,
  });

  // 4 柱独立相位差（无跳变周期整数谐波组合）
  static const List<double> _phaseOffsets = [0.0, 1.35, 2.75, 4.15];
  static const List<double> _secondaryOffsets = [0.6, 2.2, 3.8, 5.1];

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color.withValues(alpha: 0.35 + 0.65 * blend)
      ..style = PaintingStyle.fill;

    final dotHeight = barWidth; // 暂停时收敛为精致圆点
    final minActiveHeight = max(dotHeight + 1.2, maxHeight * 0.28);
    final centerY = size.height / 2;

    for (int i = 0; i < 4; i++) {
      final w1 = 0.5 + 0.5 * sin(phase + _phaseOffsets[i]);
      final w2 = 0.5 + 0.5 * cos(phase * 2.0 + _secondaryOffsets[i]);
      final waveFactor = (w1 * 0.68 + w2 * 0.32).clamp(0.0, 1.0);
      final activeHeight =
          minActiveHeight + (maxHeight - minActiveHeight) * waveFactor;
      final h = dotHeight + (activeHeight - dotHeight) * blend;
      final x = i * (barWidth + spacing);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, centerY - h / 2, barWidth, h),
        Radius.circular(barWidth / 2),
      );
      canvas.drawRRect(rect, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _FourBarWavePainter oldDelegate) {
    return oldDelegate.phase != phase ||
        oldDelegate.blend != blend ||
        oldDelegate.color != color;
  }
}

/// 紧凑态左侧微型旋转封面（受播放态/前台生命周期/TickerMode 严格节流停帧）
class _MiniSpinningCover extends StatefulWidget {
  final String coverUrl;
  final bool isPlaying;
  final double size;

  const _MiniSpinningCover({
    required this.coverUrl,
    required this.isPlaying,
    this.size = 22.0,
  });

  @override
  State<_MiniSpinningCover> createState() => _MiniSpinningCoverState();
}

class _MiniSpinningCoverState extends State<_MiniSpinningCover>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _spinController;
  bool _isForeground = true;
  bool _isTickerEnabled = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _spinController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 14),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isTickerEnabled = TickerMode.valuesOf(context).enabled;
    _syncSpin();
  }

  @override
  void didUpdateWidget(covariant _MiniSpinningCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isPlaying != widget.isPlaying) {
      _syncSpin();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (_isForeground != active) {
      _isForeground = active;
      _syncSpin();
    }
  }

  void _syncSpin() {
    if (widget.isPlaying && _isForeground && _isTickerEnabled) {
      if (!_spinController.isAnimating) _spinController.repeat();
    } else {
      if (_spinController.isAnimating) _spinController.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _spinController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: RotationTransition(
        turns: _spinController,
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.22),
              width: 0.8,
            ),
          ),
          child: ClipOval(
            child: MellowImage(
              url: widget.coverUrl,
              width: widget.size,
              height: widget.size,
              fit: BoxFit.cover,
            ),
          ),
        ),
      ),
    );
  }
}

class _IslandPlayerSnapshot {
  final Track? track;
  final bool isPlaying;
  final bool isLoadingTrack;
  final bool isFavorite;
  final int durationMs;

  const _IslandPlayerSnapshot({
    required this.track,
    required this.isPlaying,
    required this.isLoadingTrack,
    required this.isFavorite,
    required this.durationMs,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is _IslandPlayerSnapshot &&
            track?.id == other.track?.id &&
            track?.title == other.track?.title &&
            track?.artist == other.track?.artist &&
            track?.coverUrl == other.track?.coverUrl &&
            track?.source == other.track?.source &&
            track?.isPreview == other.track?.isPreview &&
            isPlaying == other.isPlaying &&
            isLoadingTrack == other.isLoadingTrack &&
            isFavorite == other.isFavorite &&
            durationMs == other.durationMs;
  }

  @override
  int get hashCode => Object.hash(
        track?.id,
        track?.title,
        track?.artist,
        track?.coverUrl,
        track?.source,
        track?.isPreview,
        isPlaying,
        isLoadingTrack,
        isFavorite,
        durationMs,
      );
}

/// 移动端独立悬浮「二段式声波灵动岛」覆盖层（覆盖于 MobileScaffold 最顶层 Stack 安全区，绝不挤压下方内容）
class MellowDynamicIslandOverlay extends StatefulWidget {
  final VoidCallback onOpenFullPlayer;

  const MellowDynamicIslandOverlay({
    super.key,
    required this.onOpenFullPlayer,
  });

  @override
  State<MellowDynamicIslandOverlay> createState() =>
      _MellowDynamicIslandOverlayState();
}

class _MellowDynamicIslandOverlayState extends State<MellowDynamicIslandOverlay> {
  double? _dragPositionMs;

  @override
  void initState() {
    super.initState();
    MellowDynamicIslandController.syncFromStorage();
    MellowDynamicIslandController.resetExpandedQuietly();
  }

  @override
  void dispose() {
    // 若上层未手动收起即卸载页面，下次 initState 会强制归零，同时静默清理不引发 dispose 期重建
    if (MellowDynamicIslandController.isExpandedNotifier.value) {
      MellowDynamicIslandController.isExpandedNotifier.value = false;
    }
    super.dispose();
  }

  String _formatDurationMs(int ms) {
    final totalSec = max(0, ms ~/ 1000);
    final minPart = (totalSec ~/ 60).toString().padLeft(2, '0');
    final secPart = (totalSec % 60).toString().padLeft(2, '0');
    return '$minPart:$secPart';
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: MellowDynamicIslandController.enabledNotifier,
      builder: (context, isEnabled, _) {
        if (!isEnabled) return const SizedBox.shrink();

        return Selector<AudioPlayerService, _IslandPlayerSnapshot>(
          selector: (_, p) {
            final t = p.currentTrack;
            return _IslandPlayerSnapshot(
              track: t,
              isPlaying: p.isPlaying,
              isLoadingTrack: p.isLoadingTrack,
              isFavorite: t != null && p.isFavorite(t.id),
              durationMs: p.duration.inMilliseconds,
            );
          },
          builder: (context, snap, _) {
            final track = snap.track;
            if (track == null) return const SizedBox.shrink();

            final theme = context.watch<ThemeProvider>();
            final isDark = theme.isDarkMode;
            final mediaQuery = MediaQuery.of(context);
            final screenWidth = mediaQuery.size.width;
            final topInset = mediaQuery.viewPadding.top;
            final islandTop = topInset > 0 ? topInset + 4.0 : 8.0;

            final double compactWidth = min(232.0, max(150.0, screenWidth - 48.0));
            const double compactHeight = 34.0;
            final double expandedWidth = min(352.0, max(240.0, screenWidth - 20.0));
            const double expandedHeight = 154.0;

            final Color compactBgColor = const Color(0xEA090A0F);
            final Color expandedBgColor = isDark
                ? const Color(0xEA090A0F)
                : MellowColors.cardLight.withValues(alpha: 0.94);

            final Color compactBorderColor = snap.isPlaying
                ? theme.accentColor.withValues(alpha: isDark ? 0.42 : 0.55)
                : (isDark
                    ? Colors.white.withValues(alpha: 0.16)
                    : Colors.black.withValues(alpha: 0.18));
            final Color expandedBorderColor = snap.isPlaying
                ? theme.accentColor.withValues(alpha: isDark ? 0.42 : 0.48)
                : (isDark
                    ? Colors.white.withValues(alpha: 0.16)
                    : MellowColors.borderLight);

            final List<BoxShadow> compactShadows = [
              BoxShadow(
                color: Colors.black.withValues(alpha: isDark ? 0.44 : 0.18),
                blurRadius: isDark ? 12 : 10,
                offset: Offset(0, isDark ? 4 : 3),
              ),
              if (snap.isPlaying)
                BoxShadow(
                  color: theme.accentColor.withValues(alpha: isDark ? 0.16 : 0.14),
                  blurRadius: 10,
                  spreadRadius: 0.5,
                ),
            ];
            final List<BoxShadow> expandedShadows = isDark
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.44),
                      blurRadius: 26,
                      offset: const Offset(0, 10),
                    ),
                    if (snap.isPlaying)
                      BoxShadow(
                        color: theme.accentColor.withValues(alpha: 0.24),
                        blurRadius: 22,
                        spreadRadius: 0.5,
                      ),
                  ]
                : MellowShadows.floatingPillLight;

            return ValueListenableBuilder<bool>(
              valueListenable: MellowDynamicIslandController.isExpandedNotifier,
              builder: (context, isExpanded, _) {
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // 展开态外部遮罩：点击空白或上滑无缝收起
                    if (isExpanded)
                      Positioned.fill(
                        child: GestureDetector(
                          key: const Key('dynamic_island_backdrop'),
                          behavior: HitTestBehavior.opaque,
                          onTap: () =>
                              MellowDynamicIslandController.collapse(),
                          onVerticalDragEnd: (details) {
                            if ((details.primaryVelocity ?? 0) < -100) {
                              MellowDynamicIslandController.collapse();
                            }
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 220),
                            color: Colors.black
                                .withValues(alpha: isDark ? 0.34 : 0.16),
                          ),
                        ),
                      ),

                    // 状态栏下方居中悬浮的二段弹性膨胀灵动岛本体
                    Positioned(
                      top: islandTop,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: TweenAnimationBuilder<double>(
                          tween: Tween<double>(end: isExpanded ? 1.0 : 0.0),
                          duration: Duration(milliseconds: isExpanded ? 340 : 260),
                          curve: isExpanded
                              ? Curves.easeOutBack
                              : Curves.easeOutCubic,
                          builder: (context, rawT, _) {
                            final t = rawT.clamp(0.0, 1.0);
                            final width = lerpDouble(
                                compactWidth, expandedWidth, rawT.clamp(0.0, 1.04))!;
                            final height = lerpDouble(
                                compactHeight, expandedHeight, rawT.clamp(0.0, 1.04))!;
                            final radius = lerpDouble(19.0, 26.0, t)!;
                            final bgColor = Color.lerp(
                                compactBgColor, expandedBgColor, t)!;
                            final borderColor = Color.lerp(
                                compactBorderColor, expandedBorderColor, t)!;
                            final shadows = BoxShadow.lerpList(
                                compactShadows, expandedShadows, t);

                            return GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onVerticalDragEnd: isExpanded
                                  ? (details) {
                                      if ((details.primaryVelocity ?? 0) < -110) {
                                        MellowDynamicIslandController.collapse();
                                      }
                                    }
                                  : null,
                              child: Container(
                                width: width.clamp(120.0, screenWidth - 8.0),
                                height: height.clamp(32.0, expandedHeight + 8.0),
                                clipBehavior: Clip.antiAlias,
                                decoration: BoxDecoration(
                                  color: bgColor,
                                  borderRadius: BorderRadius.circular(radius),
                                  border: Border.all(
                                    color: borderColor,
                                    width: lerpDouble(0.85, 1.0, t)!,
                                  ),
                                  boxShadow: shadows,
                                ),
                                child: BackdropFilter(
                                  filter: ImageFilter.blur(
                                    sigmaX: lerpDouble(10, 22, t)!,
                                    sigmaY: lerpDouble(10, 22, t)!,
                                  ),
                                  child: Stack(
                                    alignment: Alignment.topCenter,
                                    children: [
                                      // 1. 紧凑态层（防动画中间帧溢出，由精确紧凑容器包裹）
                                      if (t < 0.85)
                                        Opacity(
                                          opacity: (1.0 - t * 1.4).clamp(0.0, 1.0),
                                          child: IgnorePointer(
                                            ignoring: isExpanded,
                                            child: OverflowBox(
                                              minWidth: compactWidth,
                                              maxWidth: compactWidth,
                                              minHeight: compactHeight,
                                              maxHeight: compactHeight,
                                              alignment: Alignment.center,
                                              child: _buildCompactPill(
                                                context,
                                                theme,
                                                snap,
                                                track,
                                              ),
                                            ),
                                          ),
                                        ),

                                      // 2. 展开态原子控制卡层（OverflowBox 保证过渡动画零溢出）
                                      if (t > 0.12)
                                        Opacity(
                                          opacity: ((t - 0.15) / 0.85).clamp(0.0, 1.0),
                                          child: IgnorePointer(
                                            ignoring: !isExpanded,
                                            child: OverflowBox(
                                              minWidth: expandedWidth,
                                              maxWidth: expandedWidth,
                                              minHeight: expandedHeight,
                                              maxHeight: expandedHeight,
                                              alignment: Alignment.topCenter,
                                              child: _buildExpandedCard(
                                                context,
                                                theme,
                                                snap,
                                                track,
                                                expandedWidth,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    );
  }

  Widget _buildCompactPill(
    BuildContext context,
    ThemeProvider theme,
    _IslandPlayerSnapshot snap,
    Track track,
  ) {
    final player = context.read<AudioPlayerService>();
    final isAtRootTab =
        MobileShellNavScope.maybeOf(context)?.isAtRootTab ?? false;

    return GestureDetector(
      key: const Key('dynamic_island_capsule'),
      behavior: HitTestBehavior.opaque,
      onTap: () => MellowDynamicIslandController.setExpanded(true),
      onLongPress: () => player.togglePlay(),
      onHorizontalDragEnd: (details) {
        final vx = details.primaryVelocity ?? 0;
        if (vx < -140) {
          player.next();
        } else if (vx > 140) {
          player.previous();
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10),
        child: ValueListenableBuilder<String>(
          valueListenable: player.currentLyricLineListenable,
          builder: (context, lyricLine, _) {
            final trimmedLyric = lyricLine.trim();
            final bool isRootIdleWithoutLyric = isAtRootTab &&
                !snap.isPlaying &&
                !snap.isLoadingTrack &&
                trimmedLyric.isEmpty;

            final String centerText = isRootIdleWithoutLyric
                ? (track.artist.isNotEmpty ? track.artist : '润音 · 待命')
                : (trimmedLyric.isNotEmpty ? trimmedLyric : track.title);

            return Row(
              children: [
                // 左侧微型旋转封面（加载解析期间不假转）
                _MiniSpinningCover(
                  coverUrl: track.coverUrl,
                  isPlaying: snap.isPlaying && !snap.isLoadingTrack,
                  size: 22,
                ),
                const SizedBox(width: 8),

                // 中间优先展示实时歌词；根 Tab 且暂停无歌词时避让底部 MiniPlayer 歌名
                Expanded(
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 180),
                    child: Text(
                      centerText,
                      key: ValueKey<String>(centerText),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),

                // 右侧：加载转圈 / 根 Tab 暂停无歌词微状态 / 4 柱动态声波频谱
                if (snap.isLoadingTrack)
                  SizedBox(
                    key: const Key('dynamic_island_loading_indicator'),
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      valueColor:
                          AlwaysStoppedAnimation<Color>(theme.accentColor),
                    ),
                  )
                else if (isRootIdleWithoutLyric)
                  Container(
                    key: const Key('dynamic_island_idle_badge'),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.16),
                        width: 0.6,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 4.5,
                          height: 4.5,
                          decoration: BoxDecoration(
                            color: theme.accentColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 4),
                        const Text(
                          '声学待命',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w600,
                            height: 1.1,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  MellowDynamicSpectrum(
                    isPlaying: snap.isPlaying,
                    color: theme.accentColor,
                    maxHeight: 14,
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildExpandedCard(
    BuildContext context,
    ThemeProvider theme,
    _IslandPlayerSnapshot snap,
    Track track,
    double cardWidth,
  ) {
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;
    final primaryTextColor = isDark ? Colors.white : theme.textPrimary;
    final secondaryTextColor =
        isDark ? Colors.white.withValues(alpha: 0.65) : theme.textSecondary;
    final mutedTextColor =
        isDark ? Colors.white.withValues(alpha: 0.55) : theme.textMuted;
    final controlSurfaceColor = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : MellowColors.recessedLight;
    final inactiveTrackColor = isDark
        ? Colors.white.withValues(alpha: 0.16)
        : Colors.black.withValues(alpha: 0.12);
    final previewTextColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);

    final isPreview =
        track.isPreview || track.source.toLowerCase().contains('itunes');

    return SizedBox(
      key: const Key('dynamic_island_expanded_card'),
      width: cardWidth,
      height: 154,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
        child: Column(
          mainAxisSize: MainAxisSize.max,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 顶行：高清封面 + 歌名/歌手/实时高亮歌词 + 右上角进入全屏黑胶页入口
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                MellowImage(
                  url: track.coverUrl,
                  width: 46,
                  height: 46,
                  borderRadius: BorderRadius.circular(12),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: primaryTextColor,
                                fontSize: 13.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          if (isPreview) ...[
                            const SizedBox(width: 5),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF59E0B)
                                    .withValues(alpha: isDark ? 0.2 : 0.14),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '30s 试听',
                                style: TextStyle(
                                  color: previewTextColor,
                                  fontSize: 9,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: secondaryTextColor,
                          fontSize: 11,
                        ),
                      ),
                      const SizedBox(height: 2),
                      ValueListenableBuilder<String>(
                        valueListenable: player.currentLyricLineListenable,
                        builder: (context, lyricLine, _) {
                          final line = lyricLine.trim();
                          return Text(
                            line.isNotEmpty
                                ? line
                                : (track.album.isNotEmpty
                                    ? track.album
                                    : (snap.isLoadingTrack
                                        ? '正在解析高保真音频...'
                                        : '沉浸声学播放中')),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: line.isNotEmpty
                                  ? theme.accentColor.withValues(alpha: 0.95)
                                  : mutedTextColor,
                              fontSize: 11,
                              fontWeight: line.isNotEmpty
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                // 右上角全屏黑胶入口按钮
                GestureDetector(
                  key: const Key('dynamic_island_fullscreen_button'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    MellowDynamicIslandController.collapse();
                    widget.onOpenFullPlayer();
                  },
                  child: Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: controlSurfaceColor,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.open_in_full_rounded,
                      color: primaryTextColor,
                      size: 15,
                    ),
                  ),
                ),
              ],
            ),

            const SizedBox(height: 4),

            // 中行：可拖拽实时进度条（局部监听 positionListenable）
            ValueListenableBuilder<Duration>(
              valueListenable: player.positionListenable,
              builder: (context, pos, _) {
                final totalMs = max(1, snap.durationMs);
                final currentMs = (_dragPositionMs ?? pos.inMilliseconds.toDouble())
                    .clamp(0.0, totalMs.toDouble());
                return SizedBox(
                  height: 26,
                  child: Row(
                    children: [
                      Text(
                        _formatDurationMs(currentMs.toInt()),
                        style: TextStyle(
                          color: mutedTextColor,
                          fontSize: 10,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2.6,
                            activeTrackColor: theme.accentColor,
                            inactiveTrackColor: inactiveTrackColor,
                            thumbColor: isDark ? Colors.white : theme.accentColor,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 4.8,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 11,
                            ),
                          ),
                          child: Slider(
                            value: currentMs,
                            min: 0.0,
                            max: totalMs.toDouble(),
                            onChanged: (v) {
                              setState(() => _dragPositionMs = v);
                            },
                            onChangeEnd: (v) {
                              player.seek(Duration(milliseconds: v.toInt()));
                              setState(() => _dragPositionMs = null);
                            },
                          ),
                        ),
                      ),
                      Text(
                        _formatDurationMs(snap.durationMs),
                        style: TextStyle(
                          color: mutedTextColor,
                          fontSize: 10,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),

            const Spacer(),

            // 底行：红心收藏（传完整 Track 实体） + 上一首 / 播停 / 下一首 + 收起
            SizedBox(
              height: 42,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  IconButton(
                    key: const Key('dynamic_island_fav_button'),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    icon: Icon(
                      snap.isFavorite
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      color: snap.isFavorite
                          ? const Color(0xFFEF4444)
                          : secondaryTextColor,
                      size: 20,
                    ),
                    onPressed: () => player.toggleFavorite(track.id, track),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: const Key('dynamic_island_prev_button'),
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 38, minHeight: 38),
                        icon: Icon(
                          Icons.skip_previous_rounded,
                          color: primaryTextColor,
                          size: 24,
                        ),
                        onPressed: () => player.previous(),
                      ),
                      const SizedBox(width: 8),
                      GestureDetector(
                        key: const Key('dynamic_island_play_button'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => player.togglePlay(),
                        child: Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: theme.accentColor,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                color: theme.accentColor.withValues(alpha: 0.4),
                                blurRadius: 8,
                                offset: const Offset(0, 2),
                              ),
                            ],
                          ),
                          child: snap.isLoadingTrack
                              ? const Center(
                                  child: SizedBox(
                                    width: 17,
                                    height: 17,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                          Colors.white),
                                    ),
                                  ),
                                )
                              : Icon(
                                  snap.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  color: Colors.white,
                                  size: 22,
                                ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        key: const Key('dynamic_island_next_button'),
                        padding: EdgeInsets.zero,
                        constraints:
                            const BoxConstraints(minWidth: 38, minHeight: 38),
                        icon: Icon(
                          Icons.skip_next_rounded,
                          color: primaryTextColor,
                          size: 24,
                        ),
                        onPressed: () => player.next(),
                      ),
                    ],
                  ),
                  IconButton(
                    key: const Key('dynamic_island_collapse_button'),
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 36, minHeight: 36),
                    icon: Icon(
                      Icons.keyboard_arrow_up_rounded,
                      color: secondaryTextColor,
                      size: 22,
                    ),
                    tooltip: '收起',
                    onPressed: () => MellowDynamicIslandController.collapse(),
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
