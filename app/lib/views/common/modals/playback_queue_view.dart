import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 1. 播放队列抽屉 (Queue Drawer / Sheet)
/// 使用 Selector + SliverFixedExtentList 惰性虚拟化渲染，杜绝万首队列卡顿并局部刷新歌词/当前项。
class PlaybackQueueView extends StatefulWidget {
  final VoidCallback? onClose;
  const PlaybackQueueView({super.key, this.onClose});

  @override
  State<PlaybackQueueView> createState() => _PlaybackQueueViewState();
}

class _PlaybackQueueViewState extends State<PlaybackQueueView> {
  static const double _itemExtent = 70.0;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scrollToCurrentTrack();
    });
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToCurrentTrack() {
    if (!_scrollController.hasClients) return;
    final player = context.read<AudioPlayerService>();
    final currentIndex = player.currentIndex;
    if (currentIndex <= 0 || currentIndex >= player.playlist.length) return;
    final targetOffset = (currentIndex * _itemExtent - 120.0).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );
    _scrollController.jumpTo(targetOffset);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 360,
          minWidth: 280,
          maxHeight: MediaQuery.sizeOf(context).height,
        ),
        child: Container(
          width: 360,
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: MellowColors.card(isDark),
            borderRadius: const BorderRadius.horizontal(left: MellowRadii.r24),
            boxShadow: isDark ? MellowShadows.floatingPillDark : MellowShadows.floatingPillLight,
          ),
          child: Selector<AudioPlayerService, ({List<String> ids, int currentIndex})>(
            selector: (_, p) => (
              ids: p.playlist.map((t) => t.id).toList(growable: false),
              currentIndex: p.currentIndex,
            ),
            shouldRebuild: (prev, next) =>
                prev.currentIndex != next.currentIndex || !listEquals(prev.ids, next.ids),
            builder: (context, snapshot, _) {
              final tracks = player.playlist;
              final currentIndex = snapshot.currentIndex;

              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '待播队列',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                                color: theme.textPrimary,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '共 ${tracks.length} 首曲目',
                              style: TextStyle(fontSize: 12, color: theme.textMuted),
                            ),
                          ],
                        ),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SoftButton(
                            icon: Icons.delete_outline_rounded,
                            isCircle: true,
                            tooltip: '清空列表',
                            onTap: tracks.isEmpty ? null : () => player.clearQueue(),
                          ),
                          if (widget.onClose != null) ...[
                            const SizedBox(width: 8),
                            SoftButton(
                              icon: Icons.close_rounded,
                              isCircle: true,
                              onTap: widget.onClose,
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: tracks.isEmpty
                        ? Center(
                            child: Text(
                              '待播列表为空',
                              style: TextStyle(color: theme.textMuted),
                            ),
                          )
                        : CustomScrollView(
                            controller: _scrollController,
                            physics: const BouncingScrollPhysics(),
                            slivers: [
                              SliverFixedExtentList(
                                itemExtent: _itemExtent,
                                delegate: SliverChildBuilderDelegate(
                                  (context, index) {
                                    final track = tracks[index];
                                    final isCurrent = index == currentIndex;
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 8),
                                      child: RepaintBoundary(
                                        child: _QueueTrackTile(
                                          track: track,
                                          isCurrent: isCurrent,
                                          theme: theme,
                                          onTap: () => player.playTrack(track),
                                          onRemove: () => player.removeTrackAt(index),
                                        ),
                                      ),
                                    );
                                  },
                                  childCount: tracks.length,
                                ),
                              ),
                            ],
                          ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _QueueTrackTile extends StatelessWidget {
  final Track track;
  final bool isCurrent;
  final ThemeProvider theme;
  final VoidCallback onTap;
  final VoidCallback onRemove;

  const _QueueTrackTile({
    required this.track,
    required this.isCurrent,
    required this.theme,
    required this.onTap,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();

    return SoftCard(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      borderRadius: MellowRadii.borderR16,
      color: isCurrent ? theme.accentColor.withValues(alpha: 0.12) : null,
      onTap: onTap,
      child: Row(
        children: [
          MellowImage(
            url: track.coverUrl,
            width: 42,
            height: 42,
            borderRadius: MellowRadii.borderR8,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  track.title,
                  style: TextStyle(
                    fontWeight: isCurrent ? FontWeight.bold : FontWeight.w500,
                    color: isCurrent ? theme.accentColor : theme.textPrimary,
                    fontSize: 13.5,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                if (isCurrent)
                  ValueListenableBuilder<String>(
                    valueListenable: player.currentLyricLineListenable,
                    builder: (context, lyricLine, _) {
                      final subtitle = lyricLine.trim().isNotEmpty ? lyricLine.trim() : track.artist;
                      return Text(
                        subtitle,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: lyricLine.trim().isNotEmpty ? theme.accentColor.withValues(alpha: 0.85) : theme.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      );
                    },
                  )
                else
                  Text(
                    track.artist,
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.textSecondary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
              ],
            ),
          ),
          if (isCurrent) ...[
            const SizedBox(width: 4),
            Icon(Icons.graphic_eq_rounded, size: 18, color: theme.accentColor),
          ],
          IconButton(
            icon: const Icon(Icons.close_rounded, size: 16),
            color: theme.textMuted,
            onPressed: onRemove,
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}
