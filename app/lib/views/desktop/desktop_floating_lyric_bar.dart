import 'dart:math';
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../core/audio/audio_player_service.dart';
import '../../core/audio/track_model.dart';
import '../../core/window/desktop_floating_lyric_service.dart';
import '../../design_system/theme_provider.dart';

/// 桌面内嵌悬浮动效歌词小组件 (DesktopFloatingLyricBar)
/// 用于 Linux 及测试回退视图：提供柔光双行歌词、鼠标拖拽定位、三档字号与锁定操作
class DesktopFloatingLyricBar extends StatefulWidget {
  final VoidCallback onClose;
  final Offset? initialPosition;

  const DesktopFloatingLyricBar({
    super.key,
    required this.onClose,
    this.initialPosition,
  });

  @override
  State<DesktopFloatingLyricBar> createState() =>
      _DesktopFloatingLyricBarState();
}

class _DesktopFloatingLyricBarState extends State<DesktopFloatingLyricBar> {
  late Offset _position;
  bool _isHovered = false;
  final DesktopFloatingLyricService _lyricService =
      DesktopFloatingLyricService.instance;

  @override
  void initState() {
    super.initState();
    _position =
        widget.initialPosition ?? _lyricService.position ?? const Offset(360, 60);
  }

  static ValueListenable<Duration>? _resolvePositionListenable(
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

  (String currentLine, String nextLine) _computeLines(
      Track? track, Duration position) {
    String currentLine = '♪ Mellow Music · 润音 ♪';
    String nextLine = track != null
        ? (track.artist.isNotEmpty
            ? '${track.title} - ${track.artist}'
            : track.title)
        : '暂无播放曲目，请在主界面点播';

    if (track != null && track.lyrics.isNotEmpty) {
      int activeIndex = -1;
      for (int i = 0; i < track.lyrics.length; i++) {
        if (position >= track.lyrics[i].time) {
          activeIndex = i;
        } else {
          break;
        }
      }
      if (activeIndex != -1) {
        currentLine = track.lyrics[activeIndex].text;
        if (activeIndex + 1 < track.lyrics.length) {
          nextLine = track.lyrics[activeIndex + 1].text;
        } else {
          nextLine = '··· 尾奏 ···';
        }
      } else {
        currentLine = track.lyrics.first.text;
        if (track.lyrics.length > 1) {
          nextLine = track.lyrics[1].text;
        }
      }
    }
    return (currentLine, nextLine);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return ListenableBuilder(
      listenable: _lyricService,
      builder: (context, _) {
        final isLocked = _lyricService.isLocked;
        final fontLevel = _lyricService.fontSizeLevel;
        final mainFontSize =
            DesktopFloatingLyricService.fontSizeForLevel(fontLevel);
        final subFontSize = fontLevel == 'xlarge'
            ? 15.0
            : (fontLevel == 'large' ? 13.5 : 12.0);
        // 在不支持系统级置顶的 Linux 平台上隐藏虚假置顶开关
        final showPinButton =
            !(!kIsWeb && defaultTargetPlatform == TargetPlatform.linux);

        return LayoutBuilder(
          builder: (context, constraints) {
            final maxX = max(20.0, constraints.maxWidth - 580);
            final maxY = max(20.0, constraints.maxHeight - 140);
            final clampedX = _position.dx.clamp(10.0, maxX);
            final clampedY = _position.dy.clamp(10.0, maxY);

            return Stack(
              children: [
                Positioned(
                  left: clampedX,
                  top: clampedY,
                  child: GestureDetector(
                    onPanUpdate: (details) {
                      if (!isLocked) {
                        setState(() {
                          _position += details.delta;
                        });
                      }
                    },
                    onPanEnd: (_) {
                      if (!isLocked) {
                        _lyricService.savePosition(_position);
                      }
                    },
                    child: MouseRegion(
                      onEnter: (_) => setState(() => _isHovered = true),
                      onExit: (_) => setState(() => _isHovered = false),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(18),
                        child: BackdropFilter(
                          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                          child: Container(
                            width: 560,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 18, vertical: 12),
                            decoration: BoxDecoration(
                              color: isDark
                                  ? Colors.black
                                      .withValues(alpha: isLocked ? 0.40 : 0.65)
                                  : Colors.white
                                      .withValues(alpha: isLocked ? 0.60 : 0.85),
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                color: _isHovered && !isLocked
                                    ? theme.accentColor.withValues(alpha: 0.45)
                                    : (isDark
                                        ? Colors.white.withValues(alpha: 0.12)
                                        : Colors.black.withValues(alpha: 0.08)),
                                width: 1.2,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black
                                      .withValues(alpha: isDark ? 0.4 : 0.12),
                                  blurRadius: 20,
                                  offset: const Offset(0, 8),
                                ),
                              ],
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // 顶部工具控制栏
                                if (!isLocked && _isHovered) ...[
                                  _buildControlToolbar(
                                    context: context,
                                    player: player,
                                    theme: theme,
                                    isDark: isDark,
                                    fontLevel: fontLevel,
                                    showPinButton: showPinButton,
                                  ),
                                  const SizedBox(height: 6),
                                ] else if (isLocked && _isHovered) ...[
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.end,
                                    children: [
                                      Tooltip(
                                        message: '已锁定歌词，点击解锁',
                                        child: InkWell(
                                          onTap: _lyricService.toggleLocked,
                                          borderRadius:
                                              BorderRadius.circular(12),
                                          child: Padding(
                                            padding: const EdgeInsets.all(4),
                                            child: Icon(
                                              Icons.lock_rounded,
                                              size: 14,
                                              color: theme.accentColor,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],

                                // 局部隔离监听曲目与实时进度，彻底消除父级重绘与 build 内平台副作用
                                Selector<AudioPlayerService, Track?>(
                                  selector: (_, p) => p.currentTrack,
                                  builder: (context, track, _) {
                                    final posListenable =
                                        _resolvePositionListenable(player);
                                    if (posListenable != null) {
                                      return ValueListenableBuilder<Duration>(
                                        valueListenable: posListenable,
                                        builder: (context, pos, _) =>
                                            _buildLyricTexts(
                                          track: track,
                                          position: pos,
                                          theme: theme,
                                          isDark: isDark,
                                          mainFontSize: mainFontSize,
                                          subFontSize: subFontSize,
                                        ),
                                      );
                                    }
                                    return Selector<AudioPlayerService,
                                        Duration>(
                                      selector: (_, p) => p.currentPosition,
                                      builder: (context, pos, _) =>
                                          _buildLyricTexts(
                                        track: track,
                                        position: pos,
                                        theme: theme,
                                        isDark: isDark,
                                        mainFontSize: mainFontSize,
                                        subFontSize: subFontSize,
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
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

  Widget _buildLyricTexts({
    required Track? track,
    required Duration position,
    required ThemeProvider theme,
    required bool isDark,
    required double mainFontSize,
    required double subFontSize,
  }) {
    final (currentLine, nextLine) = _computeLines(track, position);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: Text(
            currentLine,
            key: ValueKey<String>(currentLine),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: mainFontSize,
              fontWeight: FontWeight.w700,
              color: theme.accentColor,
              letterSpacing: 0.4,
              shadows: [
                Shadow(
                  color: theme.accentColor.withValues(alpha: 0.35),
                  blurRadius: 10,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 4),
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: Text(
            nextLine,
            key: ValueKey<String>(nextLine),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: subFontSize,
              fontWeight: FontWeight.w400,
              color: isDark ? Colors.white60 : Colors.black54,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildControlToolbar({
    required BuildContext context,
    required AudioPlayerService player,
    required ThemeProvider theme,
    required bool isDark,
    required String fontLevel,
    required bool showPinButton,
  }) {
    final fontIcon = switch (fontLevel) {
      'large' => Icons.text_increase_rounded,
      'xlarge' => Icons.text_decrease_rounded,
      _ => Icons.text_fields_rounded,
    };
    final fontTooltip = switch (fontLevel) {
      'large' => '字号：放大（点击切换超大）',
      'xlarge' => '字号：超大（点击恢复标准）',
      _ => '字号：标准（点击切换放大）',
    };

    return Row(
      children: [
        // 拖拽手柄
        GestureDetector(
          onPanUpdate: (details) {
            setState(() {
              _position += details.delta;
            });
          },
          onPanEnd: (_) {
            _lyricService.savePosition(_position);
          },
          child: MouseRegion(
            cursor: SystemMouseCursors.move,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: isDark ? Colors.white10 : Colors.black12,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.drag_indicator_rounded,
                    size: 14,
                    color: isDark ? Colors.white70 : Colors.black54,
                  ),
                  const SizedBox(width: 2),
                  Text(
                    '拖拽',
                    style: TextStyle(
                      fontSize: 10,
                      color: isDark ? Colors.white70 : Colors.black54,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),

        // 正在播放简标 (仅随曲目切换重建)
        Expanded(
          child: Selector<AudioPlayerService, Track?>(
            selector: (_, p) => p.currentTrack,
            builder: (context, track, _) => Text(
              track != null ? '${track.title} · ${track.artist}' : '未在播放曲目',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                color: isDark ? Colors.white54 : Colors.black45,
              ),
            ),
          ),
        ),

        // 播放控制微按钮集
        IconButton(
          icon: const Icon(Icons.skip_previous_rounded, size: 16),
          color: isDark ? Colors.white70 : Colors.black54,
          tooltip: '上一曲',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
          onPressed: () => player.previous(),
        ),
        Selector<AudioPlayerService, bool>(
          selector: (_, p) => p.isPlaying,
          builder: (context, isPlaying, _) => IconButton(
            icon: Icon(
              isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
              size: 18,
            ),
            color: theme.accentColor,
            tooltip: isPlaying ? '暂停' : '播放',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: () => player.togglePlay(),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.skip_next_rounded, size: 16),
          color: isDark ? Colors.white70 : Colors.black54,
          tooltip: '下一曲',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
          onPressed: () => player.next(),
        ),
        const SizedBox(width: 6),

        if (showPinButton)
          IconButton(
            icon: Icon(
              _lyricService.isAlwaysOnTop
                  ? Icons.push_pin_rounded
                  : Icons.push_pin_outlined,
              size: 14,
            ),
            color: _lyricService.isAlwaysOnTop
                ? theme.accentColor
                : (isDark ? Colors.white70 : Colors.black54),
            tooltip: _lyricService.isAlwaysOnTop ? '取消窗口置顶' : '窗口始终置顶',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            onPressed: _lyricService.toggleAlwaysOnTop,
          ),

        // 三档字号循环调节 (标准 17.5 -> 放大 20.5 -> 超大 24.0)
        IconButton(
          icon: Icon(fontIcon, size: 15),
          color: fontLevel != 'normal'
              ? theme.accentColor
              : (isDark ? Colors.white70 : Colors.black54),
          tooltip: fontTooltip,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
          onPressed: _lyricService.cycleFontSize,
        ),

        // 锁定按键
        IconButton(
          icon: const Icon(Icons.lock_open_rounded, size: 14),
          color: isDark ? Colors.white70 : Colors.black54,
          tooltip: '锁定歌词位置',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
          onPressed: _lyricService.toggleLocked,
        ),

        // 关闭按键
        IconButton(
          icon: const Icon(Icons.close_rounded, size: 14),
          color: isDark ? Colors.white70 : Colors.black54,
          tooltip: '关闭桌面歌词',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
          onPressed: widget.onClose,
        ),
      ],
    );
  }
}
