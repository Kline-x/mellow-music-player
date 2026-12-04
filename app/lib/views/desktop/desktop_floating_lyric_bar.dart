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
  Offset? _position;
  bool _isHovered = false;
  final DesktopFloatingLyricService _lyricService =
      DesktopFloatingLyricService.instance;

  @override
  void initState() {
    super.initState();
    _position = widget.initialPosition ?? _lyricService.position;
  }

  static bool _isInstrumentalTrack(Track track) {
    final lower = track.title.toLowerCase();
    return lower.contains('纯音乐') ||
        lower.contains('伴奏') ||
        lower.contains('instrumental') ||
        lower.contains('inst.') ||
        RegExp(r'(^|[\s(\[（【\-_])inst($|[\s)\]）】.])').hasMatch(lower);
  }

  (String currentLine, String nextLine) _computeLines(
      Track? track, Duration position) {
    if (track == null) {
      return ('♪ Mellow Music · 润音 ♪', '暂无播放曲目，请在主界面点播');
    }

    final subtitle = track.artist.isNotEmpty
        ? '${track.title} - ${track.artist}'
        : track.title;

    if (track.lyrics.isEmpty) {
      return ('', subtitle);
    }

    int activeIndex = -1;
    for (int i = 0; i < track.lyrics.length; i++) {
      if (position >= track.lyrics[i].time) {
        activeIndex = i;
      } else {
        break;
      }
    }
    if (activeIndex != -1) {
      final currentLine = track.lyrics[activeIndex].text;
      final nextLine = activeIndex + 1 < track.lyrics.length
          ? track.lyrics[activeIndex + 1].text
          : '··· 尾奏 ···';
      return (currentLine, nextLine);
    }
    final currentLine = track.lyrics.first.text;
    final nextLine =
        track.lyrics.length > 1 ? track.lyrics[1].text : subtitle;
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
            final preferredWidth = fontLevel == 'xlarge'
                ? 640.0
                : (fontLevel == 'large' ? 600.0 : 560.0);
            final barWidth = min(
              preferredWidth,
              max(240.0, constraints.maxWidth - 24.0),
            );
            final estimatedHeight = isLocked ? 96.0 : 124.0;
            final maxX = max(12.0, constraints.maxWidth - barWidth - 12.0);
            final maxY = max(16.0, constraints.maxHeight - estimatedHeight - 16.0);
            final defaultPos = Offset(
              max(12.0, (constraints.maxWidth - barWidth) / 2.0),
              // 默认坐标居中并稳居底部播放控制栏之上的安全区域
              max(
                16.0,
                min(maxY, constraints.maxHeight - estimatedHeight - 108.0),
              ),
            );
            final activePos = _position ?? defaultPos;
            final clampedX = activePos.dx.clamp(10.0, maxX);
            final clampedY = activePos.dy.clamp(10.0, maxY);

            void handleDragDelta(Offset delta) {
              if (isLocked) return;
              final base = _position ?? Offset(clampedX, clampedY);
              setState(() {
                _position = Offset(
                  (base.dx + delta.dx).clamp(10.0, maxX),
                  (base.dy + delta.dy).clamp(10.0, maxY),
                );
              });
            }

            void handleDragEnd() {
              if (isLocked) return;
              final saveTarget = _position ?? Offset(clampedX, clampedY);
              _lyricService.savePosition(saveTarget);
            }

            return Stack(
              children: [
                Positioned(
                  left: clampedX,
                  top: clampedY,
                  child: GestureDetector(
                    onPanUpdate: (details) => handleDragDelta(details.delta),
                    onPanEnd: (_) => handleDragEnd(),
                    child: MouseRegion(
                      onEnter: (_) => setState(() => _isHovered = true),
                      onExit: (_) => setState(() => _isHovered = false),
                      child: AnimatedOpacity(
                        duration: const Duration(milliseconds: 180),
                        opacity: isLocked && !_isHovered
                            ? 0.56
                            : (isLocked ? 0.78 : 1.0),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(18),
                          child: BackdropFilter(
                            filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                            child: Container(
                              width: barWidth,
                              padding: EdgeInsets.symmetric(
                                horizontal: barWidth < 360 ? 12 : 18,
                                vertical: 12,
                              ),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? Colors.black.withValues(
                                        alpha: isLocked ? 0.28 : 0.66)
                                    : Colors.white.withValues(
                                        alpha: isLocked ? 0.44 : 0.86),
                                borderRadius: BorderRadius.circular(18),
                                border: Border.all(
                                  color: isLocked
                                      ? (isDark
                                          ? Colors.white.withValues(alpha: 0.06)
                                          : Colors.black
                                              .withValues(alpha: 0.05))
                                      : (_isHovered
                                          ? theme.accentColor
                                              .withValues(alpha: 0.45)
                                          : (isDark
                                              ? Colors.white
                                                  .withValues(alpha: 0.12)
                                              : Colors.black
                                                  .withValues(alpha: 0.08))),
                                  width: 1.2,
                                ),
                                boxShadow: isLocked
                                    ? [
                                        BoxShadow(
                                          color: Colors.black.withValues(
                                              alpha: isDark ? 0.16 : 0.05),
                                          blurRadius: 10,
                                          offset: const Offset(0, 4),
                                        ),
                                      ]
                                    : [
                                        BoxShadow(
                                          color: Colors.black.withValues(
                                              alpha: isDark ? 0.4 : 0.12),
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
                                      barWidth: barWidth,
                                      onDragDelta: handleDragDelta,
                                      onDragEnd: handleDragEnd,
                                    ),
                                    const SizedBox(height: 6),
                                  ] else if (isLocked && _isHovered) ...[
                                    Row(
                                      mainAxisAlignment:
                                          MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          '已锁定穿透 · 悬停可解锁',
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            color: isDark
                                                ? Colors.white60
                                                : Colors.black54,
                                          ),
                                        ),
                                        Tooltip(
                                          message: '已锁定歌词，点击解锁',
                                          child: InkWell(
                                            onTap: _lyricService.toggleLocked,
                                            borderRadius:
                                                BorderRadius.circular(12),
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 3),
                                              decoration: BoxDecoration(
                                                color: theme.accentColor
                                                    .withValues(alpha: 0.14),
                                                borderRadius:
                                                    BorderRadius.circular(12),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.lock_rounded,
                                                    size: 13,
                                                    color: theme.accentColor,
                                                  ),
                                                  const SizedBox(width: 3),
                                                  Text(
                                                    '解锁',
                                                    style: TextStyle(
                                                      fontSize: 10.5,
                                                      fontWeight:
                                                          FontWeight.w600,
                                                      color: theme.accentColor,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                  ],

                                  // 局部隔离监听曲目与实时进度，打破 Track.operator == 只比 id 的刷新拦截
                                  Selector<
                                      AudioPlayerService,
                                      ({
                                        Track? track,
                                        String? trackId,
                                        int lyricsLength,
                                        bool isLoadingLyrics,
                                        String? source,
                                        bool isPreview,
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
                                      );
                                    },
                                    builder: (context, snap, _) {
                                      return ValueListenableBuilder<Duration>(
                                        valueListenable:
                                            player.positionListenable,
                                        builder: (context, pos, _) =>
                                            _buildLyricTexts(
                                          player: player,
                                          track: snap.track,
                                          isLoadingLyrics: snap.isLoadingLyrics,
                                          isLocked: isLocked,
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
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildLyricTexts({
    required AudioPlayerService player,
    required Track? track,
    required bool isLoadingLyrics,
    required bool isLocked,
    required Duration position,
    required ThemeProvider theme,
    required bool isDark,
    required double mainFontSize,
    required double subFontSize,
  }) {
    final (currentLine, nextLine) = _computeLines(track, position);
    final bool isEmptyLyricsTrack = track != null && track.lyrics.isEmpty;

    Widget mainRow;
    if (isEmptyLyricsTrack) {
      if (isLoadingLyrics) {
        mainRow = Row(
          key: const ValueKey<String>('__loading_lyrics__'),
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: theme.accentColor,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                '正在匹配双语歌词...',
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: mainFontSize,
                  fontWeight: FontWeight.w700,
                  color: theme.accentColor,
                  letterSpacing: 0.4,
                ),
              ),
            ),
          ],
        );
      } else if (_isInstrumentalTrack(track)) {
        mainRow = Text(
          '纯音乐，请静心聆听',
          key: const ValueKey<String>('__instrumental_lyrics__'),
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: mainFontSize,
            fontWeight: FontWeight.w700,
            color: theme.accentColor,
            letterSpacing: 0.4,
          ),
        );
      } else {
        mainRow = Row(
          key: const ValueKey<String>('__empty_lyrics__'),
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Flexible(
              child: Text(
                '暂未找到匹配歌词',
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: mainFontSize,
                  fontWeight: FontWeight.w700,
                  color: theme.accentColor,
                  letterSpacing: 0.4,
                ),
              ),
            ),
            if (!isLocked) ...[
              const SizedBox(width: 10),
              InkWell(
                onTap: () => player.reloadCurrentTrackLyrics(),
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                  decoration: BoxDecoration(
                    color: theme.accentColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: theme.accentColor.withValues(alpha: 0.4),
                      width: 0.9,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.refresh_rounded,
                        size: 12,
                        color: theme.accentColor,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '重试匹配歌词',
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
            ],
          ],
        );
      }
    } else {
      mainRow = Text(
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
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: mainRow,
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

  Widget _buildFontChip({
    required String label,
    required String targetLevel,
    required String currentLevel,
    required ThemeProvider theme,
    required bool isDark,
  }) {
    final isSelected = currentLevel == targetLevel;
    return InkWell(
      onTap: () => _lyricService.setFontSizeLevel(targetLevel),
      borderRadius: BorderRadius.circular(8),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: isSelected
              ? theme.accentColor
              : (isDark
                  ? Colors.white.withValues(alpha: 0.06)
                  : Colors.black.withValues(alpha: 0.05)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 10,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
            color: isSelected
                ? Colors.white
                : (isDark ? Colors.white70 : Colors.black54),
          ),
        ),
      ),
    );
  }

  Widget _buildControlToolbar({
    required BuildContext context,
    required AudioPlayerService player,
    required ThemeProvider theme,
    required bool isDark,
    required String fontLevel,
    required bool showPinButton,
    required double barWidth,
    required ValueChanged<Offset> onDragDelta,
    required VoidCallback onDragEnd,
  }) {
    final bool isCompact = barWidth < 460;
    final bool isVeryNarrow = barWidth < 360;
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
          onPanUpdate: (details) => onDragDelta(details.delta),
          onPanEnd: (_) => onDragEnd(),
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
                  if (!isCompact) ...[
                    const SizedBox(width: 2),
                    Text(
                      '拖拽',
                      style: TextStyle(
                        fontSize: 10,
                        color: isDark ? Colors.white70 : Colors.black54,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),

        // 正在播放简标 (窄视口自动让位给功能键，绝不溢出)
        if (!isVeryNarrow)
          Expanded(
            child: Selector<
                AudioPlayerService,
                ({
                  Track? track,
                  String? trackId,
                  int lyricsLength,
                  bool isLoadingLyrics,
                  String? source,
                  bool isPreview,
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
                );
              },
              builder: (context, snap, _) {
                final track = snap.track;
                return Text(
                  track != null
                      ? '${track.title} · ${track.artist}'
                      : '未在播放曲目',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: isDark ? Colors.white54 : Colors.black45,
                  ),
                );
              },
            ),
          )
        else
          const Spacer(),

        // 播放控制微按钮集
        IconButton(
          icon: const Icon(Icons.skip_previous_rounded, size: 16),
          color: isDark ? Colors.white70 : Colors.black54,
          tooltip: '上一曲',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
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
            constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
            onPressed: () => player.togglePlay(),
          ),
        ),
        IconButton(
          icon: const Icon(Icons.skip_next_rounded, size: 16),
          color: isDark ? Colors.white70 : Colors.black54,
          tooltip: '下一曲',
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
          onPressed: () => player.next(),
        ),
        const SizedBox(width: 4),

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

        // 三档字号选中态（宽屏三连分段选中胶囊，窄视口紧凑高亮胶囊）
        if (!isCompact) ...[
          Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.05)
                  : Colors.black.withValues(alpha: 0.04),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildFontChip(
                  label: '标准',
                  targetLevel: 'normal',
                  currentLevel: fontLevel,
                  theme: theme,
                  isDark: isDark,
                ),
                const SizedBox(width: 2),
                _buildFontChip(
                  label: '放大',
                  targetLevel: 'large',
                  currentLevel: fontLevel,
                  theme: theme,
                  isDark: isDark,
                ),
                const SizedBox(width: 2),
                _buildFontChip(
                  label: '超大',
                  targetLevel: 'xlarge',
                  currentLevel: fontLevel,
                  theme: theme,
                  isDark: isDark,
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
        ] else
          Tooltip(
            message: fontTooltip,
            child: InkWell(
              onTap: _lyricService.cycleFontSize,
              borderRadius: BorderRadius.circular(8),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(fontIcon, size: 14, color: theme.accentColor),
              ),
            ),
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
