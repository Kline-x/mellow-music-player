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
import '../../core/audio/audio_player_service.dart';
import '../../core/audio/track_model.dart';
import '../common/modals.dart';

ValueListenable<Duration>? _resolveLyricPositionListenable(
    AudioPlayerService player) {
  try {
    final dynamic dyn = player;
    final dynamic candidate = dyn.positionListenable;
    if (candidate is ValueListenable<Duration>) {
      return candidate;
    }
  } catch (_) {}
  return null;
}

/// 桌面端巨幕沉浸动效大屏歌词 (MusicFull)
class DesktopFullscreenLyricsView extends StatefulWidget {
  final VoidCallback onClose;
  const DesktopFullscreenLyricsView({super.key, required this.onClose});

  @override
  State<DesktopFullscreenLyricsView> createState() =>
      _DesktopFullscreenLyricsViewState();
}

class _DesktopFullscreenLyricsViewState
    extends State<DesktopFullscreenLyricsView> with TickerProviderStateMixin {
  late AnimationController _vinylController;
  late AnimationController _armController;
  final ScrollController _lyricScrollController = ScrollController();

  bool _isQueueOpen = false;

  @override
  void initState() {
    super.initState();
    _vinylController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 24),
    );
    _armController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 400),
    );
  }

  @override
  void dispose() {
    _vinylController.dispose();
    _armController.dispose();
    _lyricScrollController.dispose();
    super.dispose();
  }

  void _syncVinylAnimations(bool isPlaying, Track? track) {
    if (isPlaying && track != null) {
      if (!_vinylController.isAnimating) _vinylController.repeat();
      if (!_armController.isAnimating && _armController.value < 1.0) {
        _armController.forward();
      }
    } else {
      if (_vinylController.isAnimating) _vinylController.stop();
      if (!_armController.isAnimating && _armController.value > 0.0) {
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

              // 3. 右上角浮动喜欢与关闭条
              Positioned(
                top: isMac ? 18 : 24,
                right: 28,
                child: Selector<AudioPlayerService, (Track?, bool)>(
                  selector: (_, p) {
                    final t = p.currentTrack;
                    return (t, t != null ? p.isFavorite(t.id) : false);
                  },
                  builder: (context, favState, _) {
                    final track = favState.$1;
                    final isFav = favState.$2;
                    return Row(
                      children: [
                        if (track != null) ...[
                          SoftButton(
                            icon: isFav
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            iconSize: 20,
                            isCircle: true,
                            onTap: () => player.toggleFavorite(track.id, track),
                          ),
                          const SizedBox(width: 12),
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
                  child: Selector<AudioPlayerService,
                      (Track?, bool, PlaybackMode, String)>(
                    selector: (_, p) => (
                      p.currentTrack,
                      p.isPlaying,
                      p.playbackMode,
                      p.actualQualityLabel,
                    ),
                    builder: (context, state, _) {
                      final track = state.$1;
                      final isPlaying = state.$2;
                      final playbackMode = state.$3;
                      final qualityLabel = state.$4;

                      _syncVinylAnimations(isPlaying, track);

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
                                    mainAxisAlignment: MainAxisAlignment.center,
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
                                        _buildQualityBadges(
                                            track, qualityLabel, theme, isDark),
                                      const SizedBox(height: 14),
                                      _FullscreenProgressRow(
                                        track: track,
                                        theme: theme,
                                      ),
                                      const SizedBox(height: 10),
                                      // 底栏控制按键：左侧播放模式，右侧待播队列抽屉开关（移除重复模式按键）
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
                                            icon: Icons.skip_previous_rounded,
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
                                            padding: const EdgeInsets.all(14),
                                            onTap: () => player.togglePlay(),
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
                                                _isQueueOpen = !_isQueueOpen),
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

                          // 右栏：动态行高 GlobalKey + 4s 防抢夺冷却的 Apple Music 质感歌词流
                          Expanded(
                            flex: 6,
                            child: _FullscreenLyricList(
                              track: track,
                              scrollController: _lyricScrollController,
                              theme: theme,
                              isDark: isDark,
                              onSeekLine: (t) => player.seek(t),
                            ),
                          ),
                        ],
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
          Container(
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

          // 1. 黑胶转动大碟（外包 RepaintBoundary 独立合成层）
          RepaintBoundary(
            child: AnimatedBuilder(
              animation: _vinylController,
              builder: (context, child) {
                return Transform.rotate(
                  angle: _vinylController.value * 2 * pi,
                  child: child,
                );
              },
              child: Container(
                width: 290,
                height: 290,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xFF141416),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.1),
                    width: 1.5,
                  ),
                ),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Container(
                      width: 250,
                      height: 250,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.05),
                          width: 1.2,
                        ),
                      ),
                    ),
                    Container(
                      width: 200,
                      height: 200,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.06),
                          width: 1.2,
                        ),
                      ),
                    ),
                    Container(
                      width: 126,
                      height: 126,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.black87, width: 3),
                      ),
                      child: ClipOval(
                        child: track != null
                            ? MellowImage(
                                url: track.coverUrl,
                                width: 126,
                                height: 126,
                              )
                            : Container(
                                color: isDark
                                    ? const Color(0xFF222226)
                                    : const Color(0xFFE5E7EB),
                                child: Center(
                                  child: Icon(
                                    Icons.music_note_rounded,
                                    size: 48,
                                    color: theme.accentColor,
                                  ),
                                ),
                              ),
                      ),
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

          // 2. 真实旋转黑胶唱针 (Tonearm)
          Positioned(
            top: 0,
            right: 30,
            child: RepaintBoundary(
              child: AnimatedBuilder(
                animation: _armController,
                builder: (context, child) {
                  final angle = -0.38 * (1.0 - _armController.value);
                  return Transform(
                    alignment: Alignment.topRight,
                    transform: Matrix4.rotationZ(angle),
                    child: child,
                  );
                },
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
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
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
        const SizedBox(width: 8),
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
  ) {
    final track = widget.track;
    final theme = widget.theme;
    final isDark = theme.isDarkMode;
    final maxMs = track != null
        ? max(1.0, track.duration.inMilliseconds.toDouble())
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
          track?.formattedDuration ?? '00:00',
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
    final posListenable = _resolveLyricPositionListenable(player);
    if (posListenable != null) {
      return ValueListenableBuilder<Duration>(
        valueListenable: posListenable,
        builder: (context, pos, _) => _buildRow(context, player, pos),
      );
    }
    return Selector<AudioPlayerService, Duration>(
      selector: (_, p) => p.currentPosition,
      builder: (context, pos, _) => _buildRow(context, player, pos),
    );
  }
}

class _FullscreenLyricList extends StatefulWidget {
  final Track? track;
  final ScrollController scrollController;
  final ThemeProvider theme;
  final bool isDark;
  final ValueChanged<Duration> onSeekLine;

  const _FullscreenLyricList({
    required this.track,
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
  int _lastActiveIndex = -1;
  DateTime? _lastManualScrollTime;
  String? _lastTrackId;
  int _lastLyricLength = 0;

  @override
  void didUpdateWidget(covariant _FullscreenLyricList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newId = widget.track?.id;
    final newLen = widget.track?.lyrics.length ?? 0;
    if (newId != _lastTrackId || newLen != _lastLyricLength) {
      _lastTrackId = newId;
      _lastLyricLength = newLen;
      _lineKeys.clear();
      _lastActiveIndex = -1;
      _lastManualScrollTime = null;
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

  Widget _buildLyricView(Duration currentPos) {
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
      return Center(
        child: Text(
          '纯音乐，请静心聆听',
          style: TextStyle(fontSize: 18, color: theme.textMuted),
        ),
      );
    }

    int activeLineIndex = 0;
    for (int i = 0; i < track.lyrics.length; i++) {
      if (currentPos >= track.lyrics[i].time) {
        activeLineIndex = i;
      } else {
        break;
      }
    }

    if (activeLineIndex != _lastActiveIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _scrollToActiveLine(activeLineIndex);
        }
      });
    }

    return NotificationListener<UserScrollNotification>(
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();
    final posListenable = _resolveLyricPositionListenable(player);
    if (posListenable != null) {
      return ValueListenableBuilder<Duration>(
        valueListenable: posListenable,
        builder: (context, pos, _) => _buildLyricView(pos),
      );
    }
    return Selector<AudioPlayerService, Duration>(
      selector: (_, p) => p.currentPosition,
      builder: (context, pos, _) => _buildLyricView(pos),
    );
  }
}

/// 拟物黑胶唱针微组件 (Tonearm - 支持旋转摆动物理质感)
class _TonearmWidget extends StatelessWidget {
  final Color accentColor;
  const _TonearmWidget({required this.accentColor});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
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
          margin: const EdgeInsets.only(right: 13),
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
          margin: const EdgeInsets.only(right: 8),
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
