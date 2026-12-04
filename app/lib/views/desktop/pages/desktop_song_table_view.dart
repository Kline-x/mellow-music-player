import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';

/// 桌面端通用插播到「下一首播放」辅助函数（供表格与搜索共用）
void desktopInsertTrackAsPlayNext(
  BuildContext context,
  AudioPlayerService player,
  Track track,
) {
  if (player.playlist.isEmpty) {
    player.playTrack(track);
  } else if (player.currentTrack?.id != track.id) {
    for (int i = player.playlist.length - 1; i >= 0; i--) {
      if (i != player.currentIndex && player.playlist[i].id == track.id) {
        player.removeTrackAt(i);
      }
    }
    final curIdx = player.currentIndex;
    if (curIdx < 0 || curIdx >= player.playlist.length) {
      player.addToQueue(track);
    } else {
      final tail = player.playlist.sublist(curIdx + 1);
      for (int i = player.playlist.length - 1; i > curIdx; i--) {
        player.removeTrackAt(i);
      }
      player.addToQueue(track);
      if (tail.isNotEmpty) {
        player.appendPlaylist(tail);
      }
    }
  }
  ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(
      content: Text('已将「${track.title}」设为下一首播放'),
      behavior: SnackBarBehavior.floating,
      margin: mellowDialogSafeMargin(context),
      duration: const Duration(seconds: 2),
    ),
  );
}

/// 桌面端通用曲目菜单动作处理（右键菜单与行末「更多操作」共用）
void handleDesktopTrackMenuAction(
  BuildContext context, {
  required String action,
  required AudioPlayerService player,
  required Track track,
  VoidCallback? onPlay,
  VoidCallback? onRemove,
}) {
  switch (action) {
    case 'play':
      if (onPlay != null) {
        onPlay();
      } else {
        player.playTrack(track);
      }
      break;
    case 'play_next':
      desktopInsertTrackAsPlayNext(context, player, track);
      break;
    case 'favorite':
      player.toggleFavorite(track.id, track);
      break;
    case 'add_to_playlist':
      showDialog(
        context: context,
        builder: (_) => AddToPlaylistModal(track: track),
      );
      break;
    case 'switch_source':
      showDialog(
        context: context,
        builder: (_) => SourceSwitcherModal(track: track),
      );
      break;
    case 'remove':
      onRemove?.call();
      break;
  }
}

/// 构造桌面端通用曲目操作菜单项列表
List<PopupMenuEntry<String>> buildDesktopTrackMenuItems({
  required ThemeProvider theme,
  required bool isFavorite,
  bool canRemove = false,
}) {
  return [
    PopupMenuItem(
      value: 'play',
      child: Row(
        children: [
          Icon(Icons.play_arrow_rounded, size: 17, color: theme.accentColor),
          const SizedBox(width: 8),
          Text('立即播放', style: TextStyle(fontSize: 13, color: theme.textPrimary)),
        ],
      ),
    ),
    PopupMenuItem(
      value: 'play_next',
      child: Row(
        children: [
          Icon(Icons.playlist_play_rounded, size: 18, color: theme.textPrimary),
          const SizedBox(width: 8),
          Text('下一首播放', style: TextStyle(fontSize: 13, color: theme.textPrimary)),
        ],
      ),
    ),
    PopupMenuItem(
      value: 'add_to_playlist',
      child: Row(
        children: [
          Icon(Icons.playlist_add_rounded, size: 17, color: theme.textPrimary),
          const SizedBox(width: 8),
          Text('收录到歌单', style: TextStyle(fontSize: 13, color: theme.textPrimary)),
        ],
      ),
    ),
    PopupMenuItem(
      value: 'favorite',
      child: Row(
        children: [
          Icon(
            isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            size: 16,
            color: isFavorite ? const Color(0xFFEF4444) : theme.textPrimary,
          ),
          const SizedBox(width: 8),
          Text(
            isFavorite ? '取消红心收藏' : '红心收藏',
            style: TextStyle(fontSize: 13, color: theme.textPrimary),
          ),
        ],
      ),
    ),
    PopupMenuItem(
      value: 'switch_source',
      child: Row(
        children: [
          Icon(Icons.swap_calls_rounded, size: 17, color: theme.textPrimary),
          const SizedBox(width: 8),
          Text('切换音源', style: TextStyle(fontSize: 13, color: theme.textPrimary)),
        ],
      ),
    ),
    if (canRemove)
      const PopupMenuItem(
        value: 'remove',
        child: Row(
          children: [
            Icon(Icons.remove_circle_outline_rounded, size: 16, color: Color(0xFFEF4444)),
            SizedBox(width: 8),
            Text('从歌单移出', style: TextStyle(fontSize: 13, color: Color(0xFFEF4444))),
          ],
        ),
      ),
  ];
}

/// 现代桌面端一体化高密度歌曲列表组件
/// - 使用 CustomScrollView + SliverFixedExtentList 惰性虚拟化渲染，轻松承载万首级大歌单
/// - 表头序号区域占位宽度 (32 + 58 = 90px) 与行内编号列+封面 (32 + 8 + 38 + 12 = 90px) 像素级精准对齐
/// - 行级高亮与红心状态通过独立 Selector 局部刷新，切歌/点红心不重绘整表
class DesktopSongTableView extends StatelessWidget {
  final List<Track> tracks;
  final Function(Track)? onTrackTap;
  final Function(int index)? onIndexTap;
  final String? emptyMessage;
  final bool isToplistRank;

  /// 可选顶部/底部 Sliver，使详情页整页合并为单一 CustomScrollView 零嵌套滚动
  final List<Widget>? headerSlivers;
  final List<Widget>? footerSlivers;
  final ScrollController? scrollController;
  final EdgeInsetsGeometry padding;

  /// 可选行内移出回调（用于自建/导入歌单详情页单曲移出）
  final void Function(Track track, int index)? onRemoveTrack;

  static const double rowExtent = 58.0;

  const DesktopSongTableView({
    super.key,
    required this.tracks,
    this.onTrackTap,
    this.onIndexTap,
    this.emptyMessage,
    this.isToplistRank = false,
    this.headerSlivers,
    this.footerSlivers,
    this.scrollController,
    this.padding = EdgeInsets.zero,
    this.onRemoveTrack,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return LayoutBuilder(
      builder: (context, constraints) {
        final effectiveWidth = constraints.maxWidth - padding.horizontal;
        final showAlbum = effectiveWidth >= 650;
        const double actionColWidth = 136.0;

        final headerSliversList = headerSlivers ?? const <Widget>[];
        final footerSliversList = footerSlivers ?? const <Widget>[];
        final hasTopSlivers = headerSliversList.isNotEmpty;
        final resolvedHorizontal = padding.horizontal / 2;
        final resolvedTop = hasTopSlivers ? padding.vertical * 0.16 : 0.0;
        final resolvedBottom = hasTopSlivers ? 128.0 : 0.0;

        final cardColor = MellowColors.card(isDark);
        final borderColor = isDark
            ? Colors.white.withValues(alpha: 0.07)
            : Colors.black.withValues(alpha: 0.05);

        final tableHeader = _buildTableHeader(
          theme: theme,
          isDark: isDark,
          cardColor: cardColor,
          borderColor: borderColor,
          showAlbum: showAlbum,
          actionColWidth: actionColWidth,
          hasEmptyBody: tracks.isEmpty,
        );

        final slivers = <Widget>[
          for (final sliver in headerSliversList)
            SliverPadding(
              padding: EdgeInsets.only(
                left: resolvedHorizontal,
                right: resolvedHorizontal,
                top: sliver == headerSliversList.first ? resolvedTop : 0,
              ),
              sliver: sliver,
            ),
          if (tracks.isEmpty)
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: resolvedHorizontal),
              sliver: SliverToBoxAdapter(
                child: SoftCard(
                  padding: const EdgeInsets.all(40),
                  borderRadius: MellowRadii.borderR20,
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.music_off_rounded, size: 44, color: theme.textMuted),
                        const SizedBox(height: 12),
                        Text(
                          emptyMessage ?? '暂无曲目',
                          style: TextStyle(color: theme.textMuted, fontSize: 13),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          else ...[
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: resolvedHorizontal),
              sliver: SliverToBoxAdapter(child: tableHeader),
            ),
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: resolvedHorizontal),
              sliver: SliverFixedExtentList(
                itemExtent: rowExtent,
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final t = tracks[index];
                    return RepaintBoundary(
                      key: ValueKey('song_row_${t.id}_$index'),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: cardColor,
                          border: Border(
                            left: BorderSide(color: borderColor, width: 0.7),
                            right: BorderSide(color: borderColor, width: 0.7),
                          ),
                        ),
                        child: _DesktopSongTableRow(
                          index: index + 1,
                          track: t,
                          showAlbum: showAlbum,
                          isToplistRank: isToplistRank,
                          actionColWidth: actionColWidth,
                          onRemove: onRemoveTrack != null ? () => onRemoveTrack!(t, index) : null,
                          onTap: () {
                            Future.delayed(const Duration(milliseconds: 60), () {
                              if (!context.mounted) return;
                              if (onIndexTap != null) {
                                onIndexTap!(index);
                              } else if (onTrackTap != null) {
                                onTrackTap!(t);
                              } else {
                                player.playTrack(t);
                              }
                            });
                          },
                        ),
                      ),
                    );
                  },
                  childCount: tracks.length,
                ),
              ),
            ),
            // 表格底部圆角收口
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: resolvedHorizontal),
              sliver: SliverToBoxAdapter(
                child: Container(
                  height: 8,
                  decoration: BoxDecoration(
                    color: cardColor,
                    borderRadius: const BorderRadius.vertical(bottom: MellowRadii.r20),
                    border: Border(
                      left: BorderSide(color: borderColor, width: 0.7),
                      right: BorderSide(color: borderColor, width: 0.7),
                      bottom: BorderSide(color: borderColor, width: 0.7),
                    ),
                  ),
                ),
              ),
            ),
          ],
          for (final sliver in footerSliversList)
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: resolvedHorizontal),
              sliver: sliver,
            ),
          if (resolvedBottom > 0)
            SliverToBoxAdapter(child: SizedBox(height: resolvedBottom)),
        ];

        // 在绝大多数页面与测试（Scaffold body）中具有有界高度：直接使用零 shrinkWrap 的 CustomScrollView
        if (constraints.hasBoundedHeight) {
          return CustomScrollView(
            controller: scrollController,
            physics: const BouncingScrollPhysics(),
            slivers: slivers,
          );
        }

        // 若被外部遗留组件放进无界高度的滚动容器，安全降级防止 RenderBox 布局报错
        return CustomScrollView(
          controller: scrollController,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          slivers: slivers,
        );
      },
    );
  }

  Widget _buildTableHeader({
    required ThemeProvider theme,
    required bool isDark,
    required Color cardColor,
    required Color borderColor,
    required bool showAlbum,
    required double actionColWidth,
    required bool hasEmptyBody,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: hasEmptyBody
            ? MellowRadii.borderR20
            : const BorderRadius.vertical(top: MellowRadii.r20),
        border: Border(
          top: BorderSide(color: borderColor, width: 0.7),
          left: BorderSide(color: borderColor, width: 0.7),
          right: BorderSide(color: borderColor, width: 0.7),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Row(
              children: [
                // 序号列 (32px) + 封面占位 (8间距 + 38封面 + 12间距 = 58px)，合计 90px 与行内严丝合缝对齐
                SizedBox(
                  width: 32,
                  child: Text(
                    '#',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.textMuted),
                  ),
                ),
                const SizedBox(width: 58),
                Expanded(
                  flex: showAlbum ? 5 : 6,
                  child: Text(
                    '音乐标题',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.textMuted),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: showAlbum ? 3 : 4,
                  child: Text(
                    '歌手',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.textMuted),
                  ),
                ),
                if (showAlbum) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 3,
                    child: Text(
                      '专辑',
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.textMuted),
                    ),
                  ),
                ],
                Container(
                  width: 50,
                  alignment: Alignment.centerRight,
                  child: Text(
                    '时长',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.textMuted),
                  ),
                ),
                const SizedBox(width: 10),
                SizedBox(
                  width: actionColWidth,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: Text(
                      '操作',
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.textMuted),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Divider(
            height: 1,
            color: isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04),
          ),
        ],
      ),
    );
  }
}

class _DesktopSongTableRow extends StatefulWidget {
  final int index;
  final Track track;
  final bool showAlbum;
  final bool isToplistRank;
  final double actionColWidth;
  final VoidCallback onTap;
  final VoidCallback? onRemove;

  const _DesktopSongTableRow({
    required this.index,
    required this.track,
    this.showAlbum = true,
    this.isToplistRank = false,
    required this.actionColWidth,
    required this.onTap,
    this.onRemove,
  });

  @override
  State<_DesktopSongTableRow> createState() => _DesktopSongTableRowState();
}

class _DesktopSongTableRowState extends State<_DesktopSongTableRow> {
  bool _isHovered = false;

  Future<void> _showContextMenu(
    BuildContext context,
    Offset globalPos,
    AudioPlayerService player,
    ThemeProvider theme,
    bool isFavorite,
  ) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final selected = await showMenu<String>(
      context: context,
      color: theme.cardColor,
      shape: RoundedRectangleBorder(borderRadius: MellowRadii.borderR12),
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPos.dx, globalPos.dy, 0, 0),
        Offset.zero & overlay.size,
      ),
      items: buildDesktopTrackMenuItems(
        theme: theme,
        isFavorite: isFavorite,
        canRemove: widget.onRemove != null,
      ),
    );
    if (selected != null && context.mounted) {
      handleDesktopTrackMenuAction(
        context,
        action: selected,
        player: player,
        track: widget.track,
        onPlay: widget.onTap,
        onRemove: widget.onRemove,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return Selector<AudioPlayerService, ({bool isPlaying, bool isFavorite})>(
      selector: (_, p) => (
        isPlaying: p.currentTrack?.id == widget.track.id,
        isFavorite: p.isFavorite(widget.track.id),
      ),
      builder: (context, rowState, _) {
        final isPlaying = rowState.isPlaying;
        final isFavorite = rowState.isFavorite;
        final isPreview = mellowIsPreviewTrack(widget.track);

        final bgColor = isPlaying
            ? theme.accentColor.withValues(alpha: isDark ? 0.18 : 0.1)
            : (_isHovered
                ? (isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.03))
                : Colors.transparent);

        return ExcludeSemantics(
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _isHovered = true),
            onExit: (_) => setState(() => _isHovered = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              onSecondaryTapDown: (details) =>
                  _showContextMenu(context, details.globalPosition, player, theme, isFavorite),
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: bgColor,
                  borderRadius: MellowRadii.borderR12,
                ),
                child: Row(
                  children: [
                    // 序号列 (32) + 间距 (8) + 封面 (38) + 间距 (12) = 90px
                    SizedBox(
                      width: 32,
                      child: isPlaying
                          ? Icon(Icons.volume_up_rounded, size: 16, color: theme.accentColor)
                          : (_isHovered
                              ? Icon(Icons.play_arrow_rounded, size: 18, color: theme.accentColor)
                              : (widget.isToplistRank && widget.index <= 3
                                  ? Container(
                                      alignment: Alignment.centerLeft,
                                      child: Text(
                                        widget.index.toString().padLeft(2, '0'),
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w900,
                                          color: widget.index == 1
                                              ? const Color(0xFFFFB800)
                                              : widget.index == 2
                                                  ? const Color(0xFF94A3B8)
                                                  : const Color(0xFFCD7F32),
                                          fontFeatures: const [FontFeature.tabularFigures()],
                                        ),
                                      ),
                                    )
                                  : Text(
                                      widget.index.toString().padLeft(2, '0'),
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: theme.textMuted,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                      ),
                                    ))),
                    ),
                    const SizedBox(width: 8),
                    MellowImage(
                      url: widget.track.coverUrl,
                      width: 38,
                      height: 38,
                      borderRadius: MellowRadii.borderR8,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: widget.showAlbum ? 5 : 6,
                      child: Row(
                        children: [
                          Flexible(
                            child: Text(
                              widget.track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: isPlaying ? FontWeight.bold : FontWeight.w500,
                                color: isPlaying ? theme.accentColor : theme.textPrimary,
                              ),
                            ),
                          ),
                          if (isPreview) ...[
                            const SizedBox(width: 6),
                            const MellowPreviewBadge(),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      flex: widget.showAlbum ? 3 : 4,
                      child: Text(
                        widget.track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: theme.textSecondary),
                      ),
                    ),
                    if (widget.showAlbum) ...[
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 3,
                        child: Text(
                          widget.track.album,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ),
                    ],
                    Container(
                      width: 50,
                      alignment: Alignment.centerRight,
                      child: Text(
                        widget.track.formattedDuration,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: theme.textMuted,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      width: widget.actionColWidth,
                      child: Theme(
                        data: Theme.of(context).copyWith(
                          materialTapTargetSize:
                              MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            SizedBox(
                              width: 32,
                              height: 32,
                              child: IconButton(
                                icon: Icon(
                                  Icons.playlist_play_rounded,
                                  size: 19,
                                  color: theme.textMuted,
                                ),
                                tooltip: '下一首播放',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(32, 32),
                                  padding: EdgeInsets.zero,
                                ),
                                constraints: const BoxConstraints.tightFor(
                                    width: 32, height: 32),
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                                splashRadius: 15,
                                onPressed: () => desktopInsertTrackAsPlayNext(
                                    context, player, widget.track),
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              height: 32,
                              child: IconButton(
                                icon: Icon(
                                  isFavorite
                                      ? Icons.favorite_rounded
                                      : Icons.favorite_border_rounded,
                                  size: 17,
                                  color: isFavorite
                                      ? const Color(0xFFEF4444)
                                      : theme.textMuted,
                                ),
                                tooltip: isFavorite ? '取消红心' : '红心收藏',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(32, 32),
                                  padding: EdgeInsets.zero,
                                ),
                                constraints: const BoxConstraints.tightFor(
                                    width: 32, height: 32),
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                                splashRadius: 15,
                                onPressed: () => player.toggleFavorite(
                                    widget.track.id, widget.track),
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              height: 32,
                              child: IconButton(
                                icon: Icon(
                                  Icons.playlist_add_rounded,
                                  size: 18,
                                  color: theme.textMuted,
                                ),
                                tooltip: '收录到歌单',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(32, 32),
                                  padding: EdgeInsets.zero,
                                ),
                                constraints: const BoxConstraints.tightFor(
                                    width: 32, height: 32),
                                padding: EdgeInsets.zero,
                                visualDensity: VisualDensity.compact,
                                splashRadius: 15,
                                onPressed: () => showDialog(
                                  context: context,
                                  builder: (_) =>
                                      AddToPlaylistModal(track: widget.track),
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 32,
                              height: 32,
                              child: PopupMenuButton<String>(
                                tooltip: '更多操作',
                                icon: Icon(
                                  Icons.more_horiz_rounded,
                                  size: 17,
                                  color: theme.textMuted,
                                ),
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints.tightFor(
                                    width: 32, height: 32),
                                color: theme.cardColor,
                                shape: RoundedRectangleBorder(
                                    borderRadius: MellowRadii.borderR12),
                                onSelected: (action) =>
                                    handleDesktopTrackMenuAction(
                                  context,
                                  action: action,
                                  player: player,
                                  track: widget.track,
                                  onPlay: widget.onTap,
                                  onRemove: widget.onRemove,
                                ),
                                itemBuilder: (_) => buildDesktopTrackMenuItems(
                                  theme: theme,
                                  isFavorite: isFavorite,
                                  canRemove: widget.onRemove != null,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
