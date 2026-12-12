import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../design_system/tokens.dart';
import '../../design_system/theme_provider.dart';
import '../../design_system/soft_button.dart';
import '../../design_system/acoustic_mesh_glow.dart';
import '../../design_system/mellow_image.dart';
import '../../design_system/mellow_image_cache.dart';
import '../../core/audio/audio_player_service.dart';
import '../../core/audio/track_model.dart';
import '../../core/window/desktop_floating_lyric_service.dart';
import '../common/modals.dart';

/// 桌面端巨幕沉浸动效大屏歌词 (MusicFull)
class DesktopFullscreenLyricsView extends StatefulWidget {
  final VoidCallback onClose;
  const DesktopFullscreenLyricsView({super.key, required this.onClose});

  @override
  State<DesktopFullscreenLyricsView> createState() =>
      _DesktopFullscreenLyricsViewState();
}

class _DesktopFullscreenLyricsViewState
    extends State<DesktopFullscreenLyricsView>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  late AnimationController _vinylController;
  late AnimationController _armController;
  final ScrollController _lyricScrollController = ScrollController();
  final FocusNode _keyboardFocusNode = FocusNode();

  Timer? _winVinylStepTimer;
  bool _isAppActive = true;
  bool _lastIsPlaying = false;
  Track? _lastTrack;
  bool _isQueueOpen = false;

  bool get _throttleWindowsGpu =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.windows &&
      !AudioPlayerService.isRunningInTest;

  bool _isLifecycleActive(AppLifecycleState? state) {
    return state == null || state == AppLifecycleState.resumed;
  }

  void _stopWinVinylTimer() {
    _winVinylStepTimer?.cancel();
    _winVinylStepTimer = null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _isAppActive = _isLifecycleActive(WidgetsBinding.instance.lifecycleState);
    _vinylController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 24),
    );
    _armController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_keyboardFocusNode.hasFocus) {
        _keyboardFocusNode.requestFocus();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = _isLifecycleActive(state);
    if (active != _isAppActive) {
      _isAppActive = active;
      _syncVinylAnimations(_lastIsPlaying, _lastTrack);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopWinVinylTimer();
    _keyboardFocusNode.dispose();
    _vinylController.dispose();
    _armController.dispose();
    _lyricScrollController.dispose();
    super.dispose();
  }

  void _syncVinylAnimations(bool isPlaying, Track? track) {
    _lastIsPlaying = isPlaying;
    _lastTrack = track;
    final shouldSpin = isPlaying && track != null && _isAppActive;

    if (shouldSpin) {
      if (_throttleWindowsGpu) {
        if (_vinylController.isAnimating) {
          _vinylController.stop();
        }
        _winVinylStepTimer ??= Timer.periodic(
          const Duration(milliseconds: 80),
          (_) {
            if (!mounted ||
                !_lastIsPlaying ||
                _lastTrack == null ||
                !_isAppActive) {
              _stopWinVinylTimer();
              return;
            }
            _vinylController.value =
                (_vinylController.value + 0.08 / 24.0) % 1.0;
          },
        );
      } else {
        _stopWinVinylTimer();
        if (!_vinylController.isAnimating) _vinylController.repeat();
      }
      if (!_armController.isAnimating && _armController.value < 1.0) {
        _armController.forward();
      }
    } else {
      _stopWinVinylTimer();
      if (_vinylController.isAnimating) _vinylController.stop();
      if ((!isPlaying || track == null) &&
          !_armController.isAnimating &&
          _armController.value > 0.0) {
        _armController.reverse();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

    final lyricShortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (_isQueueOpen) {
          setState(() => _isQueueOpen = false);
        } else {
          widget.onClose();
        }
      },
      const SingleActivator(LogicalKeyboardKey.keyL): widget.onClose,
      const SingleActivator(LogicalKeyboardKey.keyQ): () {
        setState(() => _isQueueOpen = !_isQueueOpen);
      },
      const SingleActivator(LogicalKeyboardKey.keyD, control: true): () =>
          DesktopFloatingLyricService.instance.toggleEnabled(),
      const SingleActivator(LogicalKeyboardKey.keyD, meta: true): () =>
          DesktopFloatingLyricService.instance.toggleEnabled(),
      const SingleActivator(LogicalKeyboardKey.space): () =>
          player.togglePlay(),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
        player.seek(player.currentPosition - const Duration(seconds: 5));
      },
      const SingleActivator(LogicalKeyboardKey.arrowRight): () {
        player.seek(player.currentPosition + const Duration(seconds: 5));
      },
      const SingleActivator(LogicalKeyboardKey.keyM): () => player.toggleMute(),
    };

    return CallbackShortcuts(
      bindings: lyricShortcuts,
      child: Focus(
        focusNode: _keyboardFocusNode,
        autofocus: true,
        child: Scaffold(
          backgroundColor: MellowColors.canvas(isDark),
          body: Stack(
            children: [
              // 1. 全屏流体动态弥散光晕背景
              const Positioned.fill(
                child: AcousticMeshGlow(),
              ),

              // 2. 左上角显式返回胶囊按钮 (macOS 自动向右偏移避让红黄绿交通灯)
              Positioned(
                top: isMac ? 18 : 24,
                left: isMac ? 88 : 28,
                child: SoftButton(
                  icon: Icons.arrow_back_ios_new_rounded,
                  iconSize: 13,
                  label: '返回主界面 (ESC)',
                  isPill: true,
                  onTap: widget.onClose,
                ),
              ),

              // 3. 右上角浮动喜欢、桌面词开关与关闭条
              Positioned(
                top: isMac ? 18 : 24,
                right: 28,
                child: Selector<
                    AudioPlayerService,
                    ({
                      Track? track,
                      String? trackId,
                      int lyricsLength,
                      bool isLoadingLyrics,
                      String? source,
                      bool isPreview,
                      bool isFav,
                    })>(
                  selector: (_, p) {
                    final t = p.currentTrack;
                    return (
                      track: t,
                      trackId: t?.id,
                      lyricsLength: t?.lyrics.length ?? 0,
                      isLoadingLyrics: p.isLoadingLyrics,
                      source: t?.source,
                      isPreview: t?.isPreview ?? false,
                      isFav: t != null ? p.isFavorite(t.id) : false,
                    );
                  },
                  builder: (context, favState, _) {
                    final track = favState.track;
                    final isFav = favState.isFav;
                    return Row(
                      children: [
                        ListenableBuilder(
                          listenable: DesktopFloatingLyricService.instance,
                          builder: (context, _) {
                            final lyricService =
                                DesktopFloatingLyricService.instance;
                            final isLyricOn = lyricService.isEnabled;
                            return SoftButton(
                              key: const Key('fullscreen_floating_lyric_button'),
                              icon: Icons.subtitles_rounded,
                              label: '桌面词',
                              iconSize: 16,
                              isPill: true,
                              isActive: isLyricOn,
                              tooltip: isMac ? '桌面歌词 (⌘D)' : '桌面歌词 (Ctrl+D)',
                              onTap: () => lyricService.toggleEnabled(),
                            );
                          },
                        ),
                        const SizedBox(width: 10),
                        if (track != null) ...[
                          SoftButton(
                            icon: isFav
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            iconSize: 20,
                            isCircle: true,
                            onTap: () => player.toggleFavorite(track.id, track),
                          ),
                          const SizedBox(width: 10),
                        ],
                        SoftButton(
                          icon: Icons.fullscreen_exit_rounded,
                          isCircle: true,
                          tooltip: '退出全屏 (ESC)',
                          onTap: widget.onClose,
                        ),
                      ],
                    );
                  },
                ),
              ),

              // 4. 双栏巨幕内容区 (使用局部 Selector 订阅低频状态，彻底脱离全树高频率重绘)
              Positioned.fill(
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 64, vertical: 48),
                  child: Selector<
                      AudioPlayerService,
                      ({
                        Track? track,
                        String? trackId,
                        int lyricsLength,
                        bool isLoadingLyrics,
                        String? source,
                        bool isPreview,
                        bool isPlaying,
                        PlaybackMode playbackMode,
                        String qualityLabel,
                      })>(
                    selector: (_, p) {
                      final t = p.currentTrack;
                      return (
                        track: t,
                        trackId: t?.id,
                        lyricsLength: t?.lyrics.length ?? 0,
                        isLoadingLyrics: p.isLoadingLyrics,
                        source: t?.source,
                        isPreview: t?.isPreview ?? false,
                        isPlaying: p.isPlaying,
                        playbackMode: p.playbackMode,
                        qualityLabel: p.actualQualityLabel,
                      );
                    },
                    builder: (context, state, _) {
                      final track = state.track;
                      final isPlaying = state.isPlaying;
                      final playbackMode = state.playbackMode;
                      final qualityLabel = state.qualityLabel;

                      _syncVinylAnimations(isPlaying, track);

                      return LayoutBuilder(
                        builder: (context, layoutConstraints) {
                          final rightPaneAvail = max(
                            0.0,
                            (layoutConstraints.maxWidth - 48) * (6 / 11),
                          );
                          // 桌面常规宽屏严格避让 356px 队列抽屉；极端窄视口则自适应留白防歌词列被压碎
                          final double queueAvoidPadding = _isQueueOpen
                              ? (rightPaneAvail >= 520.0
                                  ? 356.0
                                  : max(0.0, rightPaneAvail - 180.0))
                              : 0.0;

                          return Row(
                            children: [
                              // 左栏：微拟物黑胶大碟唱机与播控台
                              Expanded(
                                flex: 5,
                                child: Center(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: SizedBox(
                                      width: 380,
                                      child: Column(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          _buildVinylTurntable(
                                              track, theme, isDark),
                                          const SizedBox(height: 24),
                                          Text(
                                            track?.title ?? '当前暂无播放曲目',
                                            style: TextStyle(
                                              fontSize: 24,
                                              fontWeight: FontWeight.bold,
                                              color: theme.textPrimary,
                                              letterSpacing: -0.5,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            track != null
                                                ? '${track.artist} · ${track.album}'
                                                : '请在主界面点播喜爱的歌曲',
                                            style: TextStyle(
                                              fontSize: 14,
                                              color: theme.textSecondary,
                                            ),
                                            textAlign: TextAlign.center,
                                          ),
                                          const SizedBox(height: 8),
                                          if (track != null)
                                            _buildQualityBadges(track,
                                                qualityLabel, theme, isDark),
                                          const SizedBox(height: 14),
                                          RepaintBoundary(
                                            child: _FullscreenProgressRow(
                                              track: track,
                                              theme: theme,
                                            ),
                                          ),
                                          const SizedBox(height: 10),
                                          // 底栏控制按键：左侧播放模式，右侧待播队列抽屉开关
                                          Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            children: [
                                              SoftButton(
                                                icon: playbackMode ==
                                                        PlaybackMode.singleLoop
                                                    ? Icons.repeat_one_rounded
                                                    : (playbackMode ==
                                                            PlaybackMode.shuffle
                                                        ? Icons.shuffle_rounded
                                                        : Icons.repeat_rounded),
                                                iconSize: 18,
                                                isCircle: true,
                                                tooltip: playbackMode.label,
                                                onTap: () =>
                                                    player.cyclePlaybackMode(),
                                              ),
                                              const SizedBox(width: 16),
                                              SoftButton(
                                                icon:
                                                    Icons.skip_previous_rounded,
                                                isCircle: true,
                                                onTap: () => player.previous(),
                                              ),
                                              const SizedBox(width: 16),
                                              SoftButton(
                                                icon: isPlaying
                                                    ? Icons.pause_rounded
                                                    : Icons.play_arrow_rounded,
                                                iconSize: 28,
                                                isActive: true,
                                                isCircle: true,
                                                padding:
                                                    const EdgeInsets.all(14),
                                                onTap: () =>
                                                    player.togglePlay(),
                                              ),
                                              const SizedBox(width: 16),
                                              SoftButton(
                                                icon: Icons.skip_next_rounded,
                                                isCircle: true,
                                                onTap: () => player.next(),
                                              ),
                                              const SizedBox(width: 16),
                                              SoftButton(
                                                icon: Icons.queue_music_rounded,
                                                iconSize: 18,
                                                isCircle: true,
                                                isActive: _isQueueOpen,
                                                tooltip: '待播队列 (Q)',
                                                onTap: () => setState(() =>
                                                    _isQueueOpen =
                                                        !_isQueueOpen),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),

                              const SizedBox(width: 48),

                              // 右栏：动态行高 GlobalKey + 4s 防抢夺冷却的 Apple Music 质感歌词流（开队列时平滑避让）
                              Expanded(
                                flex: 6,
                                child: AnimatedPadding(
                                  duration: MellowDurations.normal,
                                  curve: MellowDurations.smooth,
                                  padding:
                                      EdgeInsets.only(right: queueAvoidPadding),
                                  child: RepaintBoundary(
                                    child: _FullscreenLyricList(
                                      track: track,
                                      isLoadingLyrics: state.isLoadingLyrics,
                                      scrollController: _lyricScrollController,
                                      theme: theme,
                                      isDark: isDark,
                                      onSeekLine: (t) => player.seek(t),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          );
                        },
                      );
                    },
                  ),
                ),
              ),

              // 5. 右侧滑出待播队列抽屉
              if (_isQueueOpen) ...[
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () => setState(() => _isQueueOpen = false),
                    child: const SizedBox.expand(),
                  ),
                ),
                Positioned(
                  top: 72,
                  bottom: 32,
                  right: 24,
                  child: PlaybackQueueView(
                    onClose: () => setState(() => _isQueueOpen = false),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVinylTurntable(
      Track? track, ThemeProvider theme, bool isDark) {
    return SizedBox(
      width: 340,
      height: 330,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // 静态外晕发光与深色阴影独立抽离：只光栅化一次，不随黑胶旋转每帧重绘
          RepaintBoundary(
            child: Container(
              width: 290,
              height: 290,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF141416),
                boxShadow: [
                  BoxShadow(
                    color: theme.accentColor.withValues(alpha: 0.28),
                    blurRadius: 48,
                    spreadRadius: 4,
                  ),
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.6),
                    blurRadius: 36,
                    offset: const Offset(0, 16),
                  ),
                ],
              ),
            ),
          ),

          // 1. 黑胶转动大碟（RepaintBoundary 贴合静态大碟 child，让外层 Transform.rotate 仅推 GPU 变换矩阵）
          AnimatedBuilder(
            animation: _vinylController,
            builder: (context, child) {
              return Transform.rotate(
                angle: _vinylController.value * 2 * pi,
                child: child,
              );
            },
            child: RepaintBoundary(
              child: Container(
                width: 290,
                height: 290,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const RadialGradient(
                    colors: [
                      Color(0xFF1F1F24),
                      Color(0xFF121215),
                      Color(0xFF1B1B20),
                    ],
                    stops: [0.25, 0.72, 1.0],
                  ),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.1),
                    width: 1.5,
                  ),
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    // 光学斜向扇形反光纹理
                    Container(
                      width: 274,
                      height: 274,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: SweepGradient(
                          colors: [
                            Colors.transparent,
                            Colors.white.withValues(alpha: 0.055),
                            Colors.transparent,
                            Colors.white.withValues(alpha: 0.04),
                            Colors.transparent,
                          ],
                          stops: const [0.0, 0.18, 0.46, 0.68, 1.0],
                        ),
                      ),
                    ),
                    // 细腻黑胶音轨同心圆环
                    for (final diameter in const [262.0, 238.0, 212.0, 186.0, 160.0])
                      Container(
                        width: diameter,
                        height: diameter,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.05),
                            width: 1.0,
                          ),
                        ),
                      ),
                    // 圆形封面（使用 BoxDecoration.image 消除抗锯齿白边）
                    _VinylCircleCover(
                      url: track?.coverUrl ?? '',
                      size: 126,
                      accentColor: theme.accentColor,
                      isDark: isDark,
                    ),
                    Container(
                      width: 14,
                      height: 14,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: 0.9),
                        border: Border.all(color: Colors.black54, width: 2),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // 2. 真实旋转黑胶唱针 (Tonearm：RepaintBoundary 包裹静态唱针 child)
          Positioned(
            top: 4,
            right: 24,
            child: AnimatedBuilder(
              animation: _armController,
              builder: (context, child) {
                final t = Curves.easeInOutCubic.transform(_armController.value);
                final angle = -0.22 + (0.36 - (-0.22)) * t;
                return Transform.rotate(
                  angle: angle,
                  alignment: Alignment.topCenter,
                  origin: const Offset(0, 16),
                  child: child,
                );
              },
              child: RepaintBoundary(
                child: _TonearmWidget(accentColor: theme.accentColor),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildQualityBadges(
    Track track,
    String qualityLabel,
    ThemeProvider theme,
    bool isDark,
  ) {
    final isPreview = mellowIsPreviewTrack(track);
    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 6,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
          decoration: BoxDecoration(
            color: theme.accentColor.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: theme.accentColor.withValues(alpha: 0.3),
              width: 0.8,
            ),
          ),
          child: Text(
            AudioPlayerService.formatSourceDisplayName(track.source),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: theme.accentColor,
            ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
          decoration: BoxDecoration(
            color: isDark
                ? Colors.white.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.06),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.15)
                  : Colors.black.withValues(alpha: 0.12),
              width: 0.8,
            ),
          ),
          child: Text(
            qualityLabel,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              color: qualityLabel.contains('Hi-Res')
                  ? const Color(0xFFF59E0B)
                  : (qualityLabel.contains('SQ')
                      ? const Color(0xFF10B981)
                      : theme.textSecondary),
            ),
          ),
        ),
        if (isPreview)
          const MellowPreviewBadge(
            padding: EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
            fontSize: 11,
          ),
      ],
    );
  }
}

class _FullscreenProgressRow extends StatefulWidget {
  final Track? track;
  final ThemeProvider theme;

  const _FullscreenProgressRow({
    required this.track,
    required this.theme,
  });

  @override
  State<_FullscreenProgressRow> createState() => _FullscreenProgressRowState();
}

class _FullscreenProgressRowState extends State<_FullscreenProgressRow> {
  double? _dragMs;

  String _formatDuration(Duration d) {
    final safe = d.isNegative ? Duration.zero : d;
    final m = safe.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = safe.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Widget _buildRow(
    BuildContext context,
    AudioPlayerService player,
    Duration pos,
    Duration playerDuration,
  ) {
    final track = widget.track;
    final theme = widget.theme;
    final isDark = theme.isDarkMode;
    final effectiveDuration = playerDuration > Duration.zero
        ? playerDuration
        : (track?.duration ?? Duration.zero);
    final maxMs = track != null
        ? max(1.0, effectiveDuration.inMilliseconds.toDouble())
        : 1.0;
    final currentMs = _dragMs ?? (track != null ? pos.inMilliseconds.toDouble() : 0.0);

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          _formatDuration(Duration(milliseconds: currentMs.toInt())),
          style: TextStyle(
            fontSize: 11,
            color: theme.textMuted,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3.5,
              activeTrackColor: theme.accentColor,
              inactiveTrackColor: isDark ? Colors.white12 : Colors.black12,
              thumbColor: theme.accentColor,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
            ),
            child: Slider(
              value: track != null ? currentMs.clamp(0.0, maxMs) : 0.0,
              max: maxMs,
              onChanged: track != null
                  ? (val) => setState(() => _dragMs = val)
                  : null,
              onChangeEnd: track != null
                  ? (val) {
                      player.seek(Duration(milliseconds: val.toInt()));
                      setState(() => _dragMs = null);
                    }
                  : null,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          effectiveDuration > Duration.zero
              ? _formatDuration(effectiveDuration)
              : (track?.formattedDuration ?? '00:00'),
          style: TextStyle(
            fontSize: 11,
            color: theme.textMuted,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();
    return Selector<AudioPlayerService, Duration>(
      selector: (_, p) => p.duration,
      builder: (context, totalDuration, _) => ValueListenableBuilder<Duration>(
        valueListenable: player.positionListenable,
        builder: (context, pos, _) =>
            _buildRow(context, player, pos, totalDuration),
      ),
    );
  }
}

class _FullscreenLyricList extends StatefulWidget {
  final Track? track;
  final bool isLoadingLyrics;
  final ScrollController scrollController;
  final ThemeProvider theme;
  final bool isDark;
  final ValueChanged<Duration> onSeekLine;

  const _FullscreenLyricList({
    required this.track,
    required this.isLoadingLyrics,
    required this.scrollController,
    required this.theme,
    required this.isDark,
    required this.onSeekLine,
  });

  @override
  State<_FullscreenLyricList> createState() => _FullscreenLyricListState();
}

class _FullscreenLyricListState extends State<_FullscreenLyricList> {
  final Map<int, GlobalKey> _lineKeys = {};
  ValueListenable<Duration>? _positionListenable;
  int _activeLineIndex = -1;
  int _lastActiveIndex = -1;
  DateTime? _lastManualScrollTime;
  String? _lastTrackId;
  int _lastLyricLength = 0;

  static bool _isInstrumentalTrack(Track track) {
    final lower = track.title.toLowerCase();
    return lower.contains('纯音乐') ||
        lower.contains('伴奏') ||
        lower.contains('instrumental') ||
        lower.contains('inst.') ||
        RegExp(r'(^|[\s(\[（【\-_])inst($|[\s)\]）】.])').hasMatch(lower);
  }

  static int _computeActiveLineIndex(Track? track, Duration currentPos) {
    if (track == null || track.lyrics.isEmpty) return -1;
    int active = 0;
    for (int i = 0; i < track.lyrics.length; i++) {
      if (currentPos >= track.lyrics[i].time) {
        active = i;
      } else {
        break;
      }
    }
    return active;
  }

  @override
  void initState() {
    super.initState();
    _lastTrackId = widget.track?.id;
    _lastLyricLength = widget.track?.lyrics.length ?? 0;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AudioPlayerService? player;
    try {
      player = context.read<AudioPlayerService>();
    } on ProviderNotFoundException {
      player = null;
    }
    final nextListenable = player?.positionListenable;
    if (!identical(nextListenable, _positionListenable)) {
      _positionListenable?.removeListener(_onPositionChanged);
      _positionListenable = nextListenable;
      _positionListenable?.addListener(_onPositionChanged);
      _activeLineIndex = _computeActiveLineIndex(
        widget.track,
        _positionListenable?.value ?? Duration.zero,
      );
    }
  }

  @override
  void didUpdateWidget(covariant _FullscreenLyricList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newId = widget.track?.id;
    final newLen = widget.track?.lyrics.length ?? 0;
    final trackChanged = newId != _lastTrackId;
    final lyricsChanged =
        !identical(widget.track?.lyrics, oldWidget.track?.lyrics);
    if (trackChanged || newLen != _lastLyricLength || lyricsChanged) {
      _lastTrackId = newId;
      _lastLyricLength = newLen;
      _lineKeys.clear();
      _lastActiveIndex = -1;
      _lastManualScrollTime = null;
      _activeLineIndex = _computeActiveLineIndex(
        widget.track,
        _positionListenable?.value ?? Duration.zero,
      );
      if (trackChanged && widget.scrollController.hasClients) {
        widget.scrollController.jumpTo(0);
      }
    }
  }

  @override
  void dispose() {
    _positionListenable?.removeListener(_onPositionChanged);
    _positionListenable = null;
    super.dispose();
  }

  void _onPositionChanged() {
    if (!mounted) return;
    final pos = _positionListenable?.value ?? Duration.zero;
    final nextIdx = _computeActiveLineIndex(widget.track, pos);
    if (nextIdx != _activeLineIndex) {
      setState(() => _activeLineIndex = nextIdx);
    }
  }

  GlobalKey _keyForLine(int idx) => _lineKeys.putIfAbsent(idx, GlobalKey.new);

  bool get _isInManualCooldown {
    final last = _lastManualScrollTime;
    if (last == null) return false;
    return DateTime.now().difference(last) < const Duration(seconds: 4);
  }

  void _scrollToActiveLine(int index) {
    if (index == _lastActiveIndex || index < 0) return;
    _lastActiveIndex = index;

    if (!widget.scrollController.hasClients || _isInManualCooldown) {
      return;
    }

    final lineCtx = _lineKeys[index]?.currentContext;
    if (lineCtx != null) {
      Scrollable.ensureVisible(
        lineCtx,
        alignment: 0.42,
        duration: MellowDurations.lyricScroll,
        curve: MellowDurations.smooth,
      );
      return;
    }

    // 目标歌词尚在懒加载窗口外时先逼近估算偏移，再于下一帧精准 ensureVisible 居中
    final pos = widget.scrollController.position;
    final approxOffset =
        (index * 68.0).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    widget.scrollController.jumpTo(approxOffset);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isInManualCooldown) return;
      final delayedCtx = _lineKeys[index]?.currentContext;
      if (delayedCtx != null) {
        Scrollable.ensureVisible(
          delayedCtx,
          alignment: 0.42,
          duration: MellowDurations.lyricScroll,
          curve: MellowDurations.smooth,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final theme = widget.theme;
    final isDark = widget.isDark;

    if (track == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.queue_music_rounded,
                size: 54, color: theme.textMuted.withValues(alpha: 0.4)),
            const SizedBox(height: 16),
            Text(
              '当前暂无播放曲目',
              style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary),
            ),
            const SizedBox(height: 8),
            Text(
              '在歌单或搜索中点播歌曲，开启高保真声学与动效歌词',
              style: TextStyle(fontSize: 14, color: theme.textMuted),
            ),
          ],
        ),
      );
    }

    if (track.lyrics.isEmpty) {
      if (widget.isLoadingLyrics) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: theme.accentColor,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                '正在匹配双语歌词...',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '正在从多源歌词引擎检索高清时间轴与翻译',
                style: TextStyle(fontSize: 13.5, color: theme.textMuted),
              ),
            ],
          ),
        );
      }

      if (_isInstrumentalTrack(track)) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.music_note_rounded,
                size: 46,
                color: theme.accentColor.withValues(alpha: 0.72),
              ),
              const SizedBox(height: 14),
              Text(
                '纯音乐，请静心聆听',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: theme.textSecondary,
                ),
              ),
            ],
          ),
        );
      }

      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lyrics_outlined,
              size: 46,
              color: theme.textMuted.withValues(alpha: 0.55),
            ),
            const SizedBox(height: 14),
            Text(
              '暂未找到匹配歌词',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: theme.textSecondary,
              ),
            ),
            const SizedBox(height: 16),
            SoftButton(
              label: '重试匹配歌词',
              icon: Icons.refresh_rounded,
              isPill: true,
              isActive: true,
              onTap: () =>
                  context.read<AudioPlayerService>().reloadCurrentTrackLyrics(),
            ),
          ],
        ),
      );
    }

    final int activeLineIndex = _activeLineIndex >= 0
        ? _activeLineIndex.clamp(0, track.lyrics.length - 1)
        : 0;

    if (activeLineIndex != _lastActiveIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _scrollToActiveLine(activeLineIndex);
        }
      });
    }

    return ShaderMask(
      shaderCallback: (Rect bounds) {
        return const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.transparent,
            Colors.white,
            Colors.white,
            Colors.transparent,
          ],
          stops: [0.0, 0.12, 0.86, 1.0],
        ).createShader(bounds);
      },
      blendMode: BlendMode.dstIn,
      child: NotificationListener<UserScrollNotification>(
        onNotification: (notification) {
          if (notification.direction != ScrollDirection.idle) {
            _lastManualScrollTime = DateTime.now();
          }
          return false;
        },
        child: ListView.builder(
          controller: widget.scrollController,
          padding: const EdgeInsets.symmetric(vertical: 180),
          itemCount: track.lyrics.length,
          itemBuilder: (context, idx) {
            final line = track.lyrics[idx];
            final isActive = idx == activeLineIndex;
            final hasTranslation =
                line.translation != null && line.translation!.trim().isNotEmpty;

            return GestureDetector(
              key: _keyForLine(idx),
              onTap: () {
                _lastManualScrollTime = null;
                _lastActiveIndex = -1;
                if (idx == activeLineIndex) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) {
                      _scrollToActiveLine(idx);
                    }
                  });
                }
                widget.onSeekLine(line.time);
              },
              child: AnimatedContainer(
                duration: MellowDurations.normal,
                curve: MellowDurations.smooth,
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    AnimatedDefaultTextStyle(
                      duration: MellowDurations.normal,
                      style: TextStyle(
                        fontSize: isActive ? 26 : 18,
                        fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
                        color: isActive
                            ? theme.accentColor
                            : (isDark
                                ? Colors.white.withValues(alpha: 0.35)
                                : Colors.black.withValues(alpha: 0.35)),
                        height: 1.4,
                      ),
                      child: Text(line.text),
                    ),
                    if (hasTranslation) ...[
                      const SizedBox(height: 4),
                      Text(
                        line.translation!,
                        style: TextStyle(
                          fontSize: isActive ? 16 : 13.5,
                          fontWeight: FontWeight.w400,
                          color: isActive
                              ? theme.accentColor.withValues(alpha: 0.78)
                              : (isDark
                                  ? Colors.white.withValues(alpha: 0.25)
                                  : Colors.black.withValues(alpha: 0.28)),
                          height: 1.35,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 基于 BoxDecoration.image 的黑胶圆形封面组件（彻底消除 ClipOval 抗锯齿白边并复用防盗链/磁盘缓存）
class _VinylCircleCover extends StatefulWidget {
  final String url;
  final double size;
  final Color accentColor;
  final bool isDark;

  const _VinylCircleCover({
    required this.url,
    required this.size,
    required this.accentColor,
    required this.isDark,
  });

  @override
  State<_VinylCircleCover> createState() => _VinylCircleCoverState();
}

class _VinylCircleCoverState extends State<_VinylCircleCover> {
  String? _cachedPath;
  bool _useNetwork = false;
  bool _loadFailed = false;
  int _token = 0;

  @override
  void initState() {
    super.initState();
    _resolveSource();
  }

  @override
  void didUpdateWidget(covariant _VinylCircleCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _resolveSource();
    }
  }

  bool get _isTestEnv {
    final isWidgetTestBinding =
        WidgetsBinding.instance.runtimeType.toString().contains('Test');
    return MellowImage.isInTest ||
        MellowImageDiskCache.isFlutterTestEnvironment ||
        isWidgetTestBinding;
  }

  void _resolveSource() {
    _token++;
    _cachedPath = null;
    _useNetwork = false;
    _loadFailed = false;

    final rawUrl = widget.url.trim();
    if (rawUrl.isEmpty || _isTestEnv) return;

    if (MellowImage.isLocalFilePath(rawUrl)) {
      if (!kIsWeb) {
        _cachedPath = MellowImage.normalizeLocalPath(rawUrl);
      }
      return;
    }

    final lower = rawUrl.toLowerCase();
    if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
      return;
    }

    final optimized = MellowImage.optimizeImageUrl(
      rawUrl,
      width: widget.size,
      height: widget.size,
    );
    final memHit = MellowImageDiskCache.getMemoryHitPath(optimized);
    if (memHit != null) {
      _cachedPath = memHit;
      return;
    }
    if (kIsWeb) {
      _useNetwork = true;
      return;
    }
    _fetchCover(_token, optimized);
  }

  Future<void> _fetchCover(int reqToken, String optimizedUrl) async {
    final diskHit = await MellowImageDiskCache.resolveCachedPath(optimizedUrl);
    if (!mounted || reqToken != _token) return;
    if (diskHit != null) {
      setState(() => _cachedPath = diskHit);
      return;
    }
    final headers = MellowImage.getHeadersFor(optimizedUrl);
    final downloaded =
        await MellowImageDiskCache.fetchAndCacheCover(optimizedUrl, headers);
    if (!mounted || reqToken != _token) return;
    if (downloaded != null) {
      setState(() => _cachedPath = downloaded);
    } else {
      setState(() => _useNetwork = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rawUrl = widget.url.trim();
    final double dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final int? cachePx = MellowImage.computeCacheDimension(widget.size, dpr);

    ImageProvider? provider;
    if (!_loadFailed && rawUrl.isNotEmpty && !_isTestEnv) {
      if (_cachedPath != null) {
        provider = MellowImageDiskCache.createLocalFileProvider(_cachedPath!);
      } else if (_useNetwork) {
        final optimized = MellowImage.optimizeImageUrl(
          rawUrl,
          width: widget.size,
          height: widget.size,
        );
        provider = NetworkImage(
          optimized,
          headers: MellowImage.getHeadersFor(optimized),
        );
      }
    }

    final ImageProvider? sizedProvider =
        provider != null ? ResizeImage.resizeIfNeeded(cachePx, null, provider) : null;

    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: widget.isDark
            ? const Color(0xFF222226)
            : const Color(0xFFE5E7EB),
        border: Border.all(color: Colors.black87, width: 3),
        image: sizedProvider != null
            ? DecorationImage(
                image: sizedProvider,
                fit: BoxFit.cover,
                onError: (_, __) {
                  if (!mounted || _loadFailed) return;
                  if (_cachedPath != null && !MellowImage.isLocalFilePath(rawUrl)) {
                    final optimized = MellowImage.optimizeImageUrl(
                      rawUrl,
                      width: widget.size,
                      height: widget.size,
                    );
                    MellowImageDiskCache.invalidate(optimized);
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) {
                        setState(() {
                          _cachedPath = null;
                          _useNetwork = true;
                        });
                      }
                    });
                  } else {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) {
                        setState(() => _loadFailed = true);
                      }
                    });
                  }
                },
              )
            : null,
      ),
      child: sizedProvider == null
          ? Center(
              child: Icon(
                Icons.music_note_rounded,
                size: 46,
                color: widget.accentColor,
              ),
            )
          : null,
    );
  }
}

/// 拟物黑胶唱针微组件 (Tonearm - 严格绕 32x32 轴承几何圆心同轴旋转)
class _TonearmWidget extends StatelessWidget {
  final Color accentColor;
  const _TonearmWidget({required this.accentColor});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: const LinearGradient(
              colors: [Color(0xFFE2E8F0), Color(0xFF94A3B8)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.35),
                blurRadius: 6,
                offset: const Offset(0, 2),
              ),
            ],
            border: Border.all(color: Colors.white, width: 1.5),
          ),
          child: Center(
            child: Container(
              width: 12,
              height: 12,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Color(0xFF475569),
              ),
            ),
          ),
        ),
        Container(
          width: 5,
          height: 86,
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              colors: [Color(0xFFCBD5E1), Color(0xFF64748B)],
            ),
            borderRadius: BorderRadius.circular(2.5),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.3),
                blurRadius: 4,
                offset: const Offset(1, 2),
              ),
            ],
          ),
        ),
        Container(
          width: 16,
          height: 22,
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: const Color(0xFF94A3B8), width: 1),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.3),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Container(
              width: 4,
              height: 4,
              margin: const EdgeInsets.only(bottom: 2),
              decoration: BoxDecoration(
                color: accentColor,
                shape: BoxShape.circle,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
