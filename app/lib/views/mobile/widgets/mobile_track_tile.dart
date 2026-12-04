import 'dart:math';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';
import '../pages/mobile_nav_args.dart';

/// 判断音轨是否为试听曲目（如 iTunes 30 秒片段）
bool isPreviewTrack(Track track) {
  return track.isPreview || track.source.toLowerCase().contains('itunes');
}

/// 试听徽标（30s 试听）
class MobilePreviewBadge extends StatelessWidget {
  const MobilePreviewBadge({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
          width: 0.7,
        ),
      ),
      child: const Text(
        '30s 试听',
        style: TextStyle(
          color: Color(0xFFD97706),
          fontSize: 9.5,
          fontWeight: FontWeight.bold,
          height: 1.1,
        ),
      ),
    );
  }
}

/// 无打断将曲目精准插播到当前播放曲目的下一首（currentIndex + 1）
void insertTrackAsPlayNext(AudioPlayerService player, Track track) {
  if (player.playlist.isEmpty) {
    player.playTrack(track);
    return;
  }
  if (player.currentTrack?.id == track.id) {
    return;
  }

  // 先移除队列中除当前正在播放项以外同 ID 的旧项，防止重复占位
  for (int i = player.playlist.length - 1; i >= 0; i--) {
    if (i != player.currentIndex && player.playlist[i].id == track.id) {
      player.removeTrackAt(i);
    }
  }

  final curIdx = player.currentIndex;
  if (curIdx < 0 || curIdx >= player.playlist.length) {
    player.addToQueue(track);
    return;
  }

  // 暂存当前曲目之后的所有待播项，不打断当前正在播放的曲目
  final tail = player.playlist.sublist(curIdx + 1);
  for (int i = player.playlist.length - 1; i > curIdx; i--) {
    player.removeTrackAt(i);
  }

  // 将目标曲目放在 curIdx + 1，随后接回原后继队列
  player.addToQueue(track);
  if (tail.isNotEmpty) {
    player.appendPlaylist(tail);
  }
}

/// 全站统一的移动端单曲 `...` 操作菜单底部弹层
Future<void> showMobileTrackActionSheet(
  BuildContext context,
  Track track, {
  String? playlistName,
  VoidCallback? onRemoveFromPlaylist,
  VoidCallback? onOpenArtist,
}) {
  final navScope = MobileShellNavScope.maybeOf(context);
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetCtx) => _MobileTrackActionSheet(
      track: track,
      parentNavScope: navScope,
      playlistName: playlistName,
      onRemoveFromPlaylist: onRemoveFromPlaylist,
      onOpenArtist: onOpenArtist,
    ),
  );
}

class _MobileTrackActionSheet extends StatelessWidget {
  final Track track;
  final MobileShellNavScope? parentNavScope;
  final String? playlistName;
  final VoidCallback? onRemoveFromPlaylist;
  final VoidCallback? onOpenArtist;

  const _MobileTrackActionSheet({
    required this.track,
    this.parentNavScope,
    this.playlistName,
    this.onRemoveFromPlaylist,
    this.onOpenArtist,
  });

  void _showFeedback(BuildContext hostContext, String msg) {
    if (hostContext.mounted) {
      showMellowToast(hostContext, msg, duration: const Duration(milliseconds: 1600));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.watch<AudioPlayerService>();
    final isFav = player.isFavorite(track.id);
    final isBlocked = player.isTrackBlocked(track.id);
    final isCurrent = player.currentTrack?.id == track.id;
    final bottomPadding = MediaQuery.viewPaddingOf(context).bottom;
    final maxSheetHeight = MediaQuery.sizeOf(context).height * 0.78;

    return Container(
      constraints: BoxConstraints(maxHeight: maxSheetHeight),
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: const BorderRadius.vertical(top: MellowRadii.r24),
        border: Border.all(
          color: theme.borderColor.withValues(alpha: 0.5),
          width: 0.8,
        ),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 顶部拖拽指示条
            Container(
              margin: const EdgeInsets.only(top: 10, bottom: 6),
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: theme.textMuted.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(2),
              ),
            ),

            // 歌曲信息头
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 6, 14, 12),
              child: Row(
                children: [
                  MellowImage(
                    url: track.coverUrl,
                    width: 48,
                    height: 48,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14.5,
                                  fontWeight: FontWeight.bold,
                                  color: theme.textPrimary,
                                ),
                              ),
                            ),
                            if (isPreviewTrack(track)) ...[
                              const SizedBox(width: 6),
                              const MobilePreviewBadge(),
                            ],
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${track.artist} · ${track.album.isNotEmpty ? track.album : AudioPlayerService.formatSourceDisplayName(track.source)}',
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
                  IconButton(
                    icon: Icon(Icons.close_rounded, color: theme.textMuted),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            Divider(
              height: 1,
              color: theme.borderColor.withValues(alpha: 0.4),
            ),

            // 操作菜单列表（可滚动防止超矮屏溢出）
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(8, 6, 8, max(bottomPadding, 10)),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _ActionTile(
                      icon: Icons.play_circle_outline_rounded,
                      iconColor: theme.accentColor,
                      title: isCurrent && player.isPlaying ? '正在播放此歌曲' : '立即播放',
                      onTap: () {
                        Navigator.of(context).pop();
                        player.playTrack(track);
                      },
                    ),
                    _ActionTile(
                      icon: Icons.playlist_play_rounded,
                      iconColor: theme.accentColor,
                      title: '下一首播放',
                      subtitle: isCurrent ? '当前曲目已在播放中' : '插播到当前曲目之后',
                      onTap: () {
                        final hostNav = Navigator.of(context);
                        final hostCtx = hostNav.context;
                        hostNav.pop();
                        if (isCurrent) {
                          _showFeedback(hostCtx, '当前正在播放「${track.title}」');
                        } else {
                          insertTrackAsPlayNext(player, track);
                          _showFeedback(hostCtx, '已将「${track.title}」设为下一首播放');
                        }
                      },
                    ),
                    _ActionTile(
                      icon: Icons.queue_music_rounded,
                      iconColor: theme.textSecondary,
                      title: '添加到播放队列',
                      onTap: () {
                        final hostNav = Navigator.of(context);
                        final hostCtx = hostNav.context;
                        hostNav.pop();
                        player.addToQueue(track);
                        _showFeedback(hostCtx, '已加入播放队列末尾');
                      },
                    ),
                    _ActionTile(
                      icon: Icons.bookmark_add_outlined,
                      iconColor: theme.textSecondary,
                      title: '加入歌单',
                      onTap: () {
                        final hostNav = Navigator.of(context);
                        hostNav.pop();
                        showDialog(
                          context: hostNav.context,
                          builder: (_) => AddToPlaylistModal(track: track),
                        );
                      },
                    ),
                    _ActionTile(
                      icon: isFav
                          ? Icons.favorite_rounded
                          : Icons.favorite_border_rounded,
                      iconColor: isFav ? const Color(0xFFEF4444) : theme.textSecondary,
                      title: isFav ? '取消红心收藏' : '红心收藏',
                      onTap: () {
                        final hostNav = Navigator.of(context);
                        final hostCtx = hostNav.context;
                        player.toggleFavorite(track.id, track);
                        hostNav.pop();
                        _showFeedback(
                          hostCtx,
                          isFav ? '已取消收藏「${track.title}」' : '已收藏「${track.title}」',
                        );
                      },
                    ),
                    _ActionTile(
                      icon: Icons.swap_calls_rounded,
                      iconColor: theme.textSecondary,
                      title: '切换音源 (${AudioPlayerService.formatSourceDisplayName(track.source)})',
                      onTap: () {
                        final hostNav = Navigator.of(context);
                        hostNav.pop();
                        showDialog(
                          context: hostNav.context,
                          builder: (_) => SourceSwitcherModal(track: track),
                        );
                      },
                    ),
                    if (onOpenArtist != null || parentNavScope != null)
                      _ActionTile(
                        icon: Icons.person_search_rounded,
                        iconColor: theme.textSecondary,
                        title: '查看歌手：${track.artist}',
                        onTap: () {
                          Navigator.of(context).pop();
                          if (onOpenArtist != null) {
                            onOpenArtist!();
                          } else {
                            parentNavScope?.openArtist(artistName: track.artist);
                          }
                        },
                      ),
                    if (onRemoveFromPlaylist != null)
                      _ActionTile(
                        icon: Icons.remove_circle_outline_rounded,
                        iconColor: const Color(0xFFF59E0B),
                        title: playlistName != null
                            ? '从「$playlistName」移出'
                            : '从本歌单移出',
                        onTap: () {
                          Navigator.of(context).pop();
                          onRemoveFromPlaylist!();
                        },
                      ),
                    _ActionTile(
                      icon: isBlocked
                          ? Icons.visibility_rounded
                          : Icons.block_rounded,
                      iconColor: isBlocked
                          ? const Color(0xFF10B981)
                          : const Color(0xFFEF4444),
                      title: isBlocked ? '取消屏蔽此歌曲' : '屏蔽此歌曲（跳过不再播放）',
                      onTap: () {
                        final hostNav = Navigator.of(context);
                        final hostCtx = hostNav.context;
                        hostNav.pop();
                        if (isBlocked) {
                          player.unblockTrack(track.id);
                          _showFeedback(hostCtx, '已解除对「${track.title}」的屏蔽');
                        } else {
                          player.blockTrack(track.id);
                          _showFeedback(hostCtx, '已屏蔽「${track.title}」');
                        }
                      },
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
}

class _ActionTile extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;

  const _ActionTile({
    required this.icon,
    required this.iconColor,
    required this.title,
    this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.read<ThemeProvider>();
    return ListTile(
      dense: true,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      leading: Icon(icon, color: iconColor, size: 21),
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w600,
          color: theme.textPrimary,
        ),
      ),
      subtitle: subtitle != null
          ? Text(
              subtitle!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: theme.textMuted),
            )
          : null,
      onTap: onTap,
    );
  }
}

/// 移动端全站通用单曲列表行（带试听徽标、红心实体收藏、统一 `...` 菜单、局部状态订阅）
class MobileTrackTile extends StatelessWidget {
  final Track track;
  final int? rankIndex;
  final bool showRankMedalColors;
  final bool showCover;
  final VoidCallback onTap;
  final String? playlistName;
  final VoidCallback? onRemoveFromPlaylist;
  final VoidCallback? onOpenArtist;
  final Widget? trailingWidget;

  const MobileTrackTile({
    super.key,
    required this.track,
    required this.onTap,
    this.rankIndex,
    this.showRankMedalColors = false,
    this.showCover = true,
    this.playlistName,
    this.onRemoveFromPlaylist,
    this.onOpenArtist,
    this.trailingWidget,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService,
        ({bool isCurrent, bool isPlaying, bool isLoading, bool isFav, bool isBlocked})>(
      selector: (_, p) => (
        isCurrent: p.currentTrack?.id == track.id,
        isPlaying: p.currentTrack?.id == track.id && p.isPlaying,
        isLoading: p.currentTrack?.id == track.id && p.isLoadingTrack,
        isFav: p.isFavorite(track.id),
        isBlocked: p.isTrackBlocked(track.id),
      ),
      builder: (context, state, _) {
        final rank = (rankIndex ?? -1) + 1;
        Color rankColor = theme.textMuted;
        if (showRankMedalColors && rank > 0) {
          if (rank == 1) {
            rankColor = const Color(0xFFFFB800);
          } else if (rank == 2) {
            rankColor = const Color(0xFF94A3B8);
          } else if (rank == 3) {
            rankColor = const Color(0xFFCD7F32);
          }
        } else if (rank > 0 && rank <= 3) {
          rankColor = theme.accentColor;
        }

        final subtitleParts = <String>[
          track.artist,
          if (track.album.isNotEmpty) track.album,
        ];

        return SoftCard(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          onTap: onTap,
          child: Row(
            children: [
              if (rankIndex != null) ...[
                SizedBox(
                  width: 24,
                  child: Text(
                    '$rank',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: rank <= 3 ? FontWeight.w900 : FontWeight.w600,
                      color: state.isCurrent ? theme.accentColor : rankColor,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
              ],
              if (showCover) ...[
                Stack(
                  alignment: Alignment.center,
                  children: [
                    MellowImage(
                      url: track.coverUrl,
                      width: 44,
                      height: 44,
                      borderRadius: MellowRadii.borderR8,
                    ),
                    if (state.isCurrent)
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.45),
                          borderRadius: MellowRadii.borderR8,
                        ),
                        child: state.isLoading
                            ? Center(
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    valueColor: AlwaysStoppedAnimation<Color>(
                                        theme.accentColor),
                                  ),
                                ),
                              )
                            : Icon(
                                state.isPlaying
                                    ? Icons.graphic_eq_rounded
                                    : Icons.pause_rounded,
                                color: theme.accentColor,
                                size: 19,
                              ),
                      ),
                  ],
                ),
                const SizedBox(width: 11),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13.5,
                              color: state.isBlocked
                                  ? theme.textMuted
                                  : (state.isCurrent
                                      ? theme.accentColor
                                      : theme.textPrimary),
                              decoration: state.isBlocked
                                  ? TextDecoration.lineThrough
                                  : null,
                            ),
                          ),
                        ),
                        if (isPreviewTrack(track)) ...[
                          const SizedBox(width: 6),
                          const MobilePreviewBadge(),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      state.isBlocked
                          ? '${subtitleParts.join(' · ')} · 已屏蔽'
                          : subtitleParts.join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              IconButton(
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  state.isFav
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  color: state.isFav ? const Color(0xFFEF4444) : theme.textMuted,
                  size: 19,
                ),
                onPressed: () => player.toggleFavorite(track.id, track),
              ),
              if (trailingWidget != null)
                trailingWidget!
              else
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                  visualDensity: VisualDensity.compact,
                  tooltip: '更多操作',
                  icon: Icon(
                    Icons.more_horiz_rounded,
                    color: theme.textMuted,
                    size: 20,
                  ),
                  onPressed: () => showMobileTrackActionSheet(
                    context,
                    track,
                    playlistName: playlistName,
                    onRemoveFromPlaylist: onRemoveFromPlaylist,
                    onOpenArtist: onOpenArtist,
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
