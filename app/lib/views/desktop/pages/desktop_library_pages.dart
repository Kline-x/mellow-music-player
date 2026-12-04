import 'dart:io' show Directory, Platform;
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/local_music_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';
import 'desktop_song_table_view.dart';
import 'desktop_toplist_detail_page.dart';

/// 7. 我喜欢的音乐 (FavoriteView - 单一 CustomScrollView + SliverFixedExtentList 虚拟化)
class DesktopFavoriteView extends StatelessWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopFavoriteView({super.key, required this.onNavigate});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, List<String>>(
      selector: (_, p) => p.favoriteTracks.map((t) => t.id).toList(growable: false),
      shouldRebuild: (prev, next) => !listEquals(prev, next),
      builder: (context, _, __) {
        final favTracks = player.favoriteTracks;
        return DesktopSongTableView(
          tracks: favTracks,
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 128),
          emptyMessage: '暂无收藏曲目，在播放或搜索时点击红心即可收入心动歌单',
          onIndexTap: (idx) => player.playPlaylist(favTracks, startIndex: idx),
          headerSlivers: [
            SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SoftCard(
                    padding: const EdgeInsets.all(28),
                    borderRadius: MellowRadii.borderR24,
                    child: Row(
                      children: [
                        Container(
                          width: 100,
                          height: 100,
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(colors: [Color(0xFFEC4899), Color(0xFFF472B6)]),
                            borderRadius: MellowRadii.borderR20,
                            boxShadow: [
                              BoxShadow(
                                color: const Color(0xFFEC4899).withValues(alpha: 0.35),
                                blurRadius: 20,
                                offset: const Offset(0, 8),
                              ),
                            ],
                          ),
                          child: const Icon(Icons.favorite_rounded, color: Colors.white, size: 44),
                        ),
                        const SizedBox(width: 24),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('我喜欢的音乐', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                              const SizedBox(height: 6),
                              Text('共收藏 ${favTracks.length} 首心动单曲 · 本地安全持久化存储', style: TextStyle(color: theme.textSecondary, fontSize: 13)),
                              const SizedBox(height: 14),
                              Wrap(
                                spacing: 10,
                                runSpacing: 8,
                                children: [
                                  SoftButton(
                                    label: '一键播放全部',
                                    icon: Icons.play_arrow_rounded,
                                    isActive: true,
                                    isPill: true,
                                    onTap: () {
                                      if (favTracks.isNotEmpty) player.playPlaylist(favTracks);
                                    },
                                  ),
                                  SoftButton(
                                    label: '导入更多',
                                    icon: Icons.add_link_rounded,
                                    isPill: true,
                                    onTap: () => showDialog(
                                      context: context,
                                      builder: (_) => const ImportPlaylistModal(),
                                    ),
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
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 7.5. 导入与自建歌单中心 (DesktopImportedPlaylistsView)
/// 支持：
/// - CustomScrollView + SliverList.builder 虚拟化展示歌单库
/// - 点击任意自建/导入歌单进入完整歌单详情页（整单播放、改名、加歌、单曲移出、清空歌单）
class DesktopImportedPlaylistsView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopImportedPlaylistsView({super.key, required this.onNavigate});

  @override
  State<DesktopImportedPlaylistsView> createState() => _DesktopImportedPlaylistsViewState();
}

class _DesktopImportedPlaylistsViewState extends State<DesktopImportedPlaylistsView> {
  int _selectedFilter = 0; // 0: 全部, 1: 自建, 2: 外部导入
  String? _openedPlaylistId;
  String _detailFilter = '';
  final TextEditingController _detailSearchCtrl = TextEditingController();
  final FocusNode _detailSearchFocus = FocusNode();
  final ScrollController _detailScrollCtrl = ScrollController();
  final Map<String, List<Track>> _hydratedTracksMap = {};
  final Map<String, int> _hydratedOffsetMap = {};
  bool _isLoadingMoreDetail = false;
  int _appendSessionToken = 0;

  @override
  void initState() {
    super.initState();
    _detailScrollCtrl.addListener(_onDetailScroll);
  }

  @override
  void dispose() {
    _appendSessionToken++;
    _detailScrollCtrl.removeListener(_onDetailScroll);
    _detailScrollCtrl.dispose();
    _detailSearchCtrl.dispose();
    _detailSearchFocus.dispose();
    super.dispose();
  }

  List<Track> _resolvedDetailTracks(ImportedPlaylist pl) {
    final hydrated = _hydratedTracksMap[pl.id];
    if (hydrated == null || hydrated.length < pl.tracks.length) {
      final merged = List<Track>.from(pl.tracks);
      if (hydrated != null && hydrated.isNotEmpty) {
        final existing = merged.map((t) => t.id).toSet();
        for (final t in hydrated) {
          if (existing.add(t.id)) merged.add(t);
        }
      }
      _hydratedTracksMap[pl.id] = merged;
      return merged;
    }
    return hydrated;
  }

  int _resolvedDetailOffset(ImportedPlaylist pl) {
    return _hydratedOffsetMap.putIfAbsent(
      pl.id,
      () => computeInitialLoadedTrackOffset(
        pl.allTrackIds,
        _resolvedDetailTracks(pl),
      ),
    );
  }

  bool _hasMoreDetailTracks(ImportedPlaylist pl) {
    return pl.allTrackIds.isNotEmpty &&
        _resolvedDetailOffset(pl) < pl.allTrackIds.length;
  }

  void _onDetailScroll() {
    if (_openedPlaylistId == null || _isLoadingMoreDetail) return;
    if (!_detailScrollCtrl.hasClients) return;
    if (_detailScrollCtrl.position.pixels <
        _detailScrollCtrl.position.maxScrollExtent - 300) {
      return;
    }
    final player = context.read<AudioPlayerService>();
    final activePl = player.importedPlaylists
        .where((p) => p.id == _openedPlaylistId)
        .firstOrNull;
    if (activePl != null && _hasMoreDetailTracks(activePl)) {
      _loadMoreDetailTracks(activePl);
    }
  }

  void _checkAndAutoFillDetailViewport(ImportedPlaylist pl) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _openedPlaylistId != pl.id) return;
      if (_isLoadingMoreDetail || !_hasMoreDetailTracks(pl)) return;
      if (_detailScrollCtrl.hasClients &&
          _detailScrollCtrl.position.maxScrollExtent <= 100) {
        _loadMoreDetailTracks(pl);
      }
    });
  }

  Future<void> _loadMoreDetailTracks(ImportedPlaylist pl) async {
    if (_isLoadingMoreDetail || !_hasMoreDetailTracks(pl)) return;
    final start = _resolvedDetailOffset(pl);
    final end = (start + 50 < pl.allTrackIds.length)
        ? start + 50
        : pl.allTrackIds.length;
    if (start >= end) return;
    final batchIds = pl.allTrackIds.sublist(start, end);
    if (batchIds.isEmpty) return;

    setState(() => _isLoadingMoreDetail = true);
    try {
      final newTracks = await OnlineMusicService.fetchTracksByIds(
        batchIds,
        defaultCover: pl.coverUrl,
      );
      if (!mounted) return;
      _hydratedOffsetMap[pl.id] = start + batchIds.length;
      final currentList = _resolvedDetailTracks(pl);
      final existingIds = currentList.map((t) => t.id).toSet();
      final uniqueNew =
          newTracks.where((t) => !existingIds.contains(t.id)).toList();
      setState(() {
        currentList.addAll(uniqueNew);
        _isLoadingMoreDetail = false;
      });
      if (newTracks.isNotEmpty) {
        _checkAndAutoFillDetailViewport(pl);
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingMoreDetail = false);
    }
  }

  Future<void> _loadAllRemainingDetailTracks(ImportedPlaylist pl) async {
    if (_isLoadingMoreDetail || !_hasMoreDetailTracks(pl)) return;
    setState(() => _isLoadingMoreDetail = true);
    var offset = _resolvedDetailOffset(pl);
    try {
      while (offset < pl.allTrackIds.length && mounted) {
        final end = (offset + 50 < pl.allTrackIds.length)
            ? offset + 50
            : pl.allTrackIds.length;
        if (offset >= end) break;
        final batchIds = pl.allTrackIds.sublist(offset, end);
        if (batchIds.isEmpty) break;
        offset += batchIds.length;
        final newTracks = await OnlineMusicService.fetchTracksByIds(
          batchIds,
          defaultCover: pl.coverUrl,
        );
        if (!mounted) break;
        _hydratedOffsetMap[pl.id] = offset;
        if (newTracks.isEmpty) break;
        final currentList = _resolvedDetailTracks(pl);
        final existingIds = currentList.map((t) => t.id).toSet();
        final uniqueNew =
            newTracks.where((t) => !existingIds.contains(t.id)).toList();
        if (uniqueNew.isNotEmpty) {
          setState(() {
            currentList.addAll(uniqueNew);
          });
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _isLoadingMoreDetail = false);
  }

  void _playPlaylistFullUnclipped(
    AudioPlayerService player,
    ImportedPlaylist pl, {
    int startIndex = 0,
  }) {
    final currentList = _resolvedDetailTracks(pl);
    if (currentList.isEmpty && pl.allTrackIds.isEmpty) return;
    if (currentList.isNotEmpty) {
      player.playPlaylist(currentList, startIndex: startIndex);
    }
    if (!_hasMoreDetailTracks(pl)) return;

    final token = ++_appendSessionToken;
    final startOffset = _resolvedDetailOffset(pl);
    Future.microtask(() async {
      try {
        var currentOffset = startOffset;
        final queuedIds = player.playlist.map((t) => t.id).toSet();
        var started = currentList.isNotEmpty;
        while (currentOffset < pl.allTrackIds.length &&
            token == _appendSessionToken &&
            !player.isDisposed) {
          final end = (currentOffset + 50 < pl.allTrackIds.length)
              ? currentOffset + 50
              : pl.allTrackIds.length;
          if (currentOffset >= end) break;
          final batchIds = pl.allTrackIds.sublist(currentOffset, end);
          if (batchIds.isEmpty) break;
          currentOffset += batchIds.length;
          final newTracks = await OnlineMusicService.fetchTracksByIds(
            batchIds,
            defaultCover: pl.coverUrl,
          );
          if (token != _appendSessionToken || player.isDisposed) break;
          if (mounted) {
            final prevOff = _hydratedOffsetMap[pl.id] ?? 0;
            if (currentOffset > prevOff) {
              _hydratedOffsetMap[pl.id] = currentOffset;
            }
          }
          if (newTracks.isEmpty) break;
          if (!started) {
            started = true;
            player.playPlaylist(newTracks, startIndex: 0);
            queuedIds.addAll(newTracks.map((t) => t.id));
          } else {
            final toAppend =
                newTracks.where((t) => queuedIds.add(t.id)).toList();
            if (toAppend.isNotEmpty) {
              player.appendPlaylist(toAppend);
            }
          }
          if (mounted) {
            final list = _resolvedDetailTracks(pl);
            final existingIds = list.map((t) => t.id).toSet();
            final uiNew =
                newTracks.where((t) => !existingIds.contains(t.id)).toList();
            if (uiNew.isNotEmpty) {
              setState(() => list.addAll(uiNew));
            }
          }
        }
      } catch (_) {}
    });
  }

  void _openPlaylistDetail(ImportedPlaylist pl) {
    _detailSearchCtrl.clear();
    _hydratedTracksMap.putIfAbsent(pl.id, () => List<Track>.from(pl.tracks));
    _hydratedOffsetMap.putIfAbsent(
      pl.id,
      () => computeInitialLoadedTrackOffset(
        pl.allTrackIds,
        _hydratedTracksMap[pl.id]!,
      ),
    );
    setState(() {
      _openedPlaylistId = pl.id;
      _detailFilter = '';
    });
    _checkAndAutoFillDetailViewport(pl);
  }

  void _closePlaylistDetail() {
    _detailSearchCtrl.clear();
    setState(() {
      _openedPlaylistId = null;
      _detailFilter = '';
    });
  }

  void _showRenameDialog(BuildContext context, ImportedPlaylist pl) {
    showDialog(
      context: context,
      builder: (_) => RenamePlaylistModal(playlist: pl),
    );
  }

  void _showAddTracksDialog(BuildContext context, ImportedPlaylist pl) {
    showDialog(
      context: context,
      builder: (_) => PlaylistAddTracksModal(playlist: pl),
    );
  }

  Future<void> _showClearConfirmDialog(
      BuildContext context, ImportedPlaylist pl) async {
    final player = context.read<AudioPlayerService>();
    final confirmed = await MellowConfirmModal.show(
      context,
      title: '确认清空歌单曲目？',
      message: '将移除「${pl.title}」内的全部 ${pl.tracks.length} 首曲目，歌单壳体保留。',
      confirmLabel: '确认清空',
      icon: Icons.cleaning_services_rounded,
      isDanger: true,
    );
    if (!confirmed || !context.mounted) return;
    final snapshotTracks = List<Track>.from(pl.tracks);
    for (final t in snapshotTracks) {
      player.removeTrackFromPlaylist(pl.id, t.id);
    }
    _hydratedTracksMap.remove(pl.id);
    _hydratedOffsetMap.remove(pl.id);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已清空歌单「${pl.title}」全部曲目'),
        behavior: SnackBarBehavior.floating,
        margin: mellowDialogSafeMargin(context),
      ),
    );
  }

  Future<void> _showDeleteConfirmDialog(
      BuildContext context, ImportedPlaylist pl) async {
    final player = context.read<AudioPlayerService>();
    final confirmed = await MellowConfirmModal.show(
      context,
      title: '确认删除歌单？',
      message: '删除歌单「${pl.title}」不会影响歌曲原文件或收藏记录。',
      confirmLabel: '确认删除',
      icon: Icons.delete_outline_rounded,
      isDanger: true,
    );
    if (!confirmed || !context.mounted) return;
    player.deletePlaylist(pl.id);
    _hydratedTracksMap.remove(pl.id);
    _hydratedOffsetMap.remove(pl.id);
    if (_openedPlaylistId == pl.id) {
      _closePlaylistDetail();
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已删除歌单「${pl.title}」'),
        behavior: SnackBarBehavior.floating,
        margin: mellowDialogSafeMargin(context),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, List<({String id, String title, String desc, int count, int allIdsLen, List<String> trackIds})>>(
      selector: (_, p) => p.importedPlaylists
          .map(
            (pl) => (
              id: pl.id,
              title: pl.title,
              desc: pl.description,
              count: pl.trackCount,
              allIdsLen: pl.allTrackIds.length,
              trackIds: pl.tracks.map((t) => t.id).toList(growable: false),
            ),
          )
          .toList(growable: false),
      shouldRebuild: (prev, next) {
        if (prev.length != next.length) return true;
        for (int i = 0; i < prev.length; i++) {
          final a = prev[i];
          final b = next[i];
          if (a.id != b.id ||
              a.title != b.title ||
              a.desc != b.desc ||
              a.count != b.count ||
              a.allIdsLen != b.allIdsLen ||
              !listEquals(a.trackIds, b.trackIds)) {
            return true;
          }
        }
        return false;
      },
      builder: (context, _, __) {
        final allPlaylists = player.importedPlaylists;

        if (_openedPlaylistId != null) {
          final activePlaylist = allPlaylists.where((p) => p.id == _openedPlaylistId).firstOrNull;
          if (activePlaylist != null) {
            return _buildPlaylistDetailView(context, theme, player, activePlaylist);
          }
        }

        final filteredPlaylists = allPlaylists.where((pl) {
          if (_selectedFilter == 1) return pl.isCustom;
          if (_selectedFilter == 2) return !pl.isCustom;
          return true;
        }).toList();

        final customCount = allPlaylists.where((p) => p.isCustom).length;
        final importedCount = allPlaylists.where((p) => !p.isCustom).length;

        return CustomScrollView(
          physics: const BouncingScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 24, 32, 20),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 16,
                      runSpacing: 12,
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('导入与自建歌单', style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                            const SizedBox(height: 4),
                            Text('管理自建精选集，或一键导入网易云音乐、QQ音乐分享链接与公开歌单', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                          ],
                        ),
                        Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          children: [
                            SoftButton(
                              label: '新建自建歌单',
                              icon: Icons.add_circle_outline_rounded,
                              isActive: true,
                              isPill: true,
                              onTap: () => showDialog(
                                context: context,
                                builder: (_) => const CreatePlaylistModal(),
                              ),
                            ),
                            SoftButton(
                              label: '心动导出',
                              icon: Icons.favorite_border_rounded,
                              tooltip: '将我喜欢的音乐批量导出为新歌单',
                              isPill: true,
                              onTap: () {
                                final pl = player.exportFavoritesToPlaylist('心动收藏精选 · ${DateTime.now().month}月');
                                if (pl != null) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text('已成功导出自建歌单「${pl.title}」（共 ${pl.trackCount} 首）！')),
                                  );
                                }
                              },
                            ),
                            SoftButton(
                              label: '导入新歌单',
                              icon: Icons.add_link_rounded,
                              isPill: true,
                              onTap: () => showDialog(
                                context: context,
                                builder: (_) => const ImportPlaylistModal(),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        _buildFilterChip('全部 (${allPlaylists.length})', 0, theme),
                        _buildFilterChip('我的自建 ($customCount)', 1, theme),
                        _buildFilterChip('外部导入 ($importedCount)', 2, theme),
                      ],
                    ),
                  ],
                ),
              ),
            ),

            if (filteredPlaylists.isEmpty)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                sliver: SliverToBoxAdapter(
                  child: SoftCard(
                    padding: const EdgeInsets.all(40),
                    borderRadius: MellowRadii.borderR24,
                    child: Column(
                      children: [
                        Icon(Icons.queue_music_rounded, size: 56, color: theme.accentColor),
                        const SizedBox(height: 16),
                        Text(
                          _selectedFilter == 1
                              ? '暂无自建歌单'
                              : _selectedFilter == 2
                                  ? '暂无外部导入歌单'
                                  : '暂无歌单数据',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _selectedFilter == 1
                              ? '点击右上角“新建自建歌单”，或在播放歌曲时随时点击“收录到歌单”建立您的专属音乐集！'
                              : '点击右上角“导入新歌单”，粘贴网易云公开歌单即可完整同步！',
                          style: TextStyle(fontSize: 13, color: theme.textMuted),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 20),
                        SoftButton(
                          label: _selectedFilter == 1 ? '创建第一个歌单' : '立即体验导入',
                          icon: _selectedFilter == 1 ? Icons.add_rounded : Icons.download_rounded,
                          isActive: true,
                          onTap: () => showDialog(
                            context: context,
                            builder: (_) => _selectedFilter == 1 ? const CreatePlaylistModal() : const ImportPlaylistModal(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                sliver: SliverList.builder(
                  itemCount: filteredPlaylists.length,
                  itemBuilder: (context, index) {
                    final pl = filteredPlaylists[index];
                    return _buildPlaylistCard(context, theme, player, pl);
                  },
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildPlaylistCard(
    BuildContext context,
    ThemeProvider theme,
    AudioPlayerService player,
    ImportedPlaylist pl,
  ) {
    return SoftCard(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(20),
      borderRadius: MellowRadii.borderR20,
      onTap: () => _openPlaylistDetail(pl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              MellowImage(url: pl.coverUrl, width: 72, height: 72, borderRadius: MellowRadii.borderR12),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            pl.title,
                            style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: theme.textPrimary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: (pl.isCustom ? theme.accentColor : const Color(0xFF3B82F6)).withValues(alpha: 0.15),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            pl.isCustom ? '自建' : '外部导入',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: pl.isCustom ? theme.accentColor : const Color(0xFF3B82F6),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '包含 ${math.max(pl.trackCount, math.max(pl.allTrackIds.length, pl.tracks.length))} 首完整音轨 · ${pl.description}',
                      style: TextStyle(fontSize: 12.5, color: theme.textMuted),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SoftButton(
                    label: '管理详情',
                    icon: Icons.open_in_new_rounded,
                    isPill: true,
                    onTap: () => _openPlaylistDetail(pl),
                  ),
                  const SizedBox(width: 8),
                  SoftButton(
                    label: '播放全部',
                    icon: Icons.play_arrow_rounded,
                    isActive: true,
                    isPill: true,
                    onTap: () => _playPlaylistFullUnclipped(player, pl),
                  ),
                  const SizedBox(width: 8),
                  PopupMenuButton<String>(
                    icon: Icon(Icons.more_vert_rounded, color: theme.textSecondary, size: 20),
                    color: theme.cardColor,
                    shape: RoundedRectangleBorder(borderRadius: MellowRadii.borderR12),
                    onSelected: (action) {
                      if (action == 'detail') {
                        _openPlaylistDetail(pl);
                      } else if (action == 'rename') {
                        _showRenameDialog(context, pl);
                      } else if (action == 'add') {
                        _showAddTracksDialog(context, pl);
                      } else if (action == 'clear') {
                        _showClearConfirmDialog(context, pl);
                      } else if (action == 'delete') {
                        _showDeleteConfirmDialog(context, pl);
                      }
                    },
                    itemBuilder: (ctx) => [
                      PopupMenuItem(
                        value: 'detail',
                        child: Row(
                          children: [
                            Icon(Icons.list_alt_rounded, size: 16, color: theme.textPrimary),
                            const SizedBox(width: 8),
                            Text('打开完整详情页', style: TextStyle(color: theme.textPrimary, fontSize: 13)),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'add',
                        child: Row(
                          children: [
                            Icon(Icons.playlist_add_rounded, size: 16, color: theme.textPrimary),
                            const SizedBox(width: 8),
                            Text('添加歌曲到此歌单', style: TextStyle(color: theme.textPrimary, fontSize: 13)),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'rename',
                        child: Row(
                          children: [
                            Icon(Icons.edit_outlined, size: 16, color: theme.textPrimary),
                            const SizedBox(width: 8),
                            Text('重命名与描述', style: TextStyle(color: theme.textPrimary, fontSize: 13)),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'clear',
                        child: Row(
                          children: [
                            Icon(Icons.cleaning_services_rounded, size: 16, color: theme.textSecondary),
                            const SizedBox(width: 8),
                            Text('清空歌单曲目', style: TextStyle(color: theme.textSecondary, fontSize: 13)),
                          ],
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(Icons.delete_outline_rounded, size: 16, color: Color(0xFFEF4444)),
                            SizedBox(width: 8),
                            Text('删除此歌单', style: TextStyle(color: Color(0xFFEF4444), fontSize: 13)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),
          const Divider(height: 1),
          const SizedBox(height: 10),
          for (final t in pl.tracks.take(5))
            InkWell(
              onTap: () => player.playTrack(t),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
                child: Row(
                  children: [
                    Icon(Icons.play_circle_outline_rounded, size: 18, color: theme.accentColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${t.title} - ${t.artist}',
                        style: TextStyle(fontSize: 13, color: theme.textPrimary),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(t.formattedDuration, style: TextStyle(fontSize: 12, color: theme.textMuted)),
                    const SizedBox(width: 10),
                    InkWell(
                      onTap: () {
                        player.removeTrackFromPlaylist(pl.id, t.id);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('已从歌单中移除「${t.title}」')),
                        );
                      },
                      borderRadius: BorderRadius.circular(12),
                      child: Padding(
                        padding: const EdgeInsets.all(4),
                        child: Icon(Icons.remove_circle_outline_rounded, size: 16, color: theme.textMuted),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (math.max(pl.trackCount, math.max(pl.allTrackIds.length, pl.tracks.length)) > 5) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: InkWell(
                onTap: () => _openPlaylistDetail(pl),
                child: Text(
                  '还有 ${math.max(pl.trackCount, math.max(pl.allTrackIds.length, pl.tracks.length)) - 5} 首曲目 · 点击进入完整歌单详情页管理全部曲目 >',
                  style: TextStyle(fontSize: 11.5, color: theme.accentColor, fontWeight: FontWeight.w500),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// 桌面端自建/导入歌单完整详情页（支持整单播放、大型外部歌单 allTrackIds 滚动懒加载、改名、单曲移出、加歌、清空与虚拟化长列表）
  Widget _buildPlaylistDetailView(
    BuildContext context,
    ThemeProvider theme,
    AudioPlayerService player,
    ImportedPlaylist pl,
  ) {
    final isDark = theme.isDarkMode;
    final allTracks = _resolvedDetailTracks(pl);
    final totalDisplay = math.max(
      pl.trackCount,
      math.max(pl.allTrackIds.length, allTracks.length),
    );
    final hasMore = _hasMoreDetailTracks(pl);
    final loadedOffset = _resolvedDetailOffset(pl);

    final filteredTracks = _detailFilter.trim().isEmpty
        ? allTracks
        : allTracks.where((t) {
            final q = _detailFilter.trim().toLowerCase();
            return t.title.toLowerCase().contains(q) ||
                t.artist.toLowerCase().contains(q) ||
                t.album.toLowerCase().contains(q);
          }).toList();

    return Material(
      color: Colors.transparent,
      child: DesktopSongTableView(
        scrollController: _detailScrollCtrl,
        tracks: filteredTracks,
        padding: const EdgeInsets.fromLTRB(32, 20, 32, 128),
        emptyMessage: _detailFilter.isNotEmpty
            ? '未筛选到匹配的曲目'
            : '当前歌单为空，点击上方“添加歌曲”即可收入您喜爱的音乐',
        onIndexTap: (idx) {
          if (_detailFilter.trim().isEmpty && hasMore) {
            _playPlaylistFullUnclipped(player, pl, startIndex: idx);
          } else {
            player.playPlaylist(filteredTracks, startIndex: idx);
          }
        },
        onRemoveTrack: (track, _) {
          _hydratedTracksMap[pl.id]?.removeWhere((t) => t.id == track.id);
          player.removeTrackFromPlaylist(pl.id, track.id);
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('已从歌单「${pl.title}」移出「${track.title}」'),
              behavior: SnackBarBehavior.floating,
              margin: mellowDialogSafeMargin(context),
            ),
          );
        },
        headerSlivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkWell(
                  onTap: _closePlaylistDetail,
                  borderRadius: BorderRadius.circular(20),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SoftButton(
                          icon: Icons.arrow_back_rounded,
                          isCircle: true,
                          onTap: _closePlaylistDetail,
                        ),
                        const SizedBox(width: 12),
                        Text('返回导入与自建歌单', style: TextStyle(color: theme.textSecondary, fontSize: 14, fontWeight: FontWeight.w500)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),

                SoftCard(
                  padding: const EdgeInsets.all(24),
                  borderRadius: MellowRadii.borderR24,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      MellowImage(
                        url: pl.coverUrl,
                        width: 144,
                        height: 144,
                        borderRadius: MellowRadii.borderR20,
                      ),
                      const SizedBox(width: 24),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: (pl.isCustom ? theme.accentColor : const Color(0xFF3B82F6))
                                        .withValues(alpha: 0.15),
                                    borderRadius: MellowRadii.borderPill,
                                  ),
                                  child: Text(
                                    pl.isCustom ? '个人自建歌单' : '外部导入歌单',
                                    style: TextStyle(
                                      color: pl.isCustom ? theme.accentColor : const Color(0xFF3B82F6),
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                Text(
                                  '共 $totalDisplay 首曲目',
                                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Text(
                              pl.title,
                              style: TextStyle(
                                fontSize: 24,
                                fontWeight: FontWeight.w900,
                                color: theme.textPrimary,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              pl.description.isNotEmpty ? pl.description : '支持整单连播、改名、加歌与曲目管理',
                              style: TextStyle(fontSize: 13, color: theme.textSecondary),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 18),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                SoftButton(
                                  label: '播放全部 ($totalDisplay首)',
                                  icon: Icons.play_arrow_rounded,
                                  isActive: true,
                                  isPill: true,
                                  onTap: (allTracks.isEmpty && pl.allTrackIds.isEmpty)
                                      ? null
                                      : () => _playPlaylistFullUnclipped(player, pl),
                                ),
                                SoftButton(
                                  label: '添加歌曲',
                                  icon: Icons.playlist_add_rounded,
                                  isPill: true,
                                  onTap: () => _showAddTracksDialog(context, pl),
                                ),
                                SoftButton(
                                  label: '改名编辑',
                                  icon: Icons.edit_rounded,
                                  isPill: true,
                                  onTap: () => _showRenameDialog(context, pl),
                                ),
                                SoftButton(
                                  label: '清空歌单',
                                  icon: Icons.cleaning_services_rounded,
                                  isPill: true,
                                  onTap: allTracks.isEmpty ? null : () => _showClearConfirmDialog(context, pl),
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
                    Expanded(
                      child: Text(
                        _detailFilter.isEmpty
                            ? (hasMore
                                ? '歌单曲目列表 (已呈现 ${allTracks.length} 首 · 共 $totalDisplay 首)'
                                : '歌单曲目列表 (${allTracks.length})')
                            : '筛选结果 (${filteredTracks.length})',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: theme.textPrimary),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 240,
                      height: 36,
                      child: TextField(
                        controller: _detailSearchCtrl,
                        focusNode: _detailSearchFocus,
                        onChanged: (val) => setState(() => _detailFilter = val),
                        style: TextStyle(fontSize: 12, color: theme.textPrimary),
                        decoration: InputDecoration(
                          hintText: '在歌单内搜索歌曲/歌手...',
                          hintStyle: TextStyle(fontSize: 12, color: theme.textMuted),
                          prefixIcon: Icon(Icons.search_rounded, size: 16, color: theme.textMuted),
                          suffixIcon: _detailFilter.isNotEmpty
                              ? IconButton(
                                  icon: Icon(Icons.close_rounded, size: 14, color: theme.textMuted),
                                  tooltip: '清空筛选',
                                  onPressed: () {
                                    _detailSearchCtrl.clear();
                                    setState(() => _detailFilter = '');
                                  },
                                )
                              : null,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
                          filled: true,
                          fillColor: isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.03),
                          border: OutlineInputBorder(
                            borderRadius: MellowRadii.borderPill,
                            borderSide: BorderSide(
                              color: isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.05),
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: MellowRadii.borderPill,
                            borderSide: BorderSide(
                              color: isDark ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.05),
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: MellowRadii.borderPill,
                            borderSide: BorderSide(color: theme.accentColor, width: 1.2),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
              ],
            ),
          ),
        ],
        footerSlivers: [
          if (_isLoadingMoreDetail)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 22),
                child: Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: theme.accentColor),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '正在懒加载歌单曲目... (已呈现 ${allTracks.length} / $totalDisplay 首)',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (hasMore)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 20),
                child: Center(
                  child: Wrap(
                    spacing: 14,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '已加载 ${allTracks.length} 首 · 还有 ${pl.allTrackIds.length - loadedOffset} 首待加载',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                      SoftButton(
                        label: '立即加载全部',
                        icon: Icons.download_rounded,
                        isPill: true,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 7),
                        onTap: () => _loadAllRemainingDetailTracks(pl),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (pl.allTrackIds.isNotEmpty && allTracks.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: Text(
                    '已完整加载全部 ${allTracks.length} 首曲目',
                    style: TextStyle(fontSize: 12, color: theme.textMuted),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildFilterChip(String label, int index, ThemeProvider theme) {
    final isSelected = _selectedFilter == index;
    return GestureDetector(
      onTap: () => setState(() => _selectedFilter = index),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? theme.accentColor.withValues(alpha: 0.15) : theme.canvasColor,
          borderRadius: MellowRadii.borderPill,
          border: Border.all(
            color: isSelected ? theme.accentColor : theme.borderColor.withValues(alpha: 0.6),
            width: 1,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
            color: isSelected ? theme.accentColor : theme.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// 8. 播放历史 (HistoryView - 使用 Selector + 单一 CustomScrollView 虚拟化)
class DesktopHistoryView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopHistoryView({super.key, required this.onNavigate});

  @override
  State<DesktopHistoryView> createState() => _DesktopHistoryViewState();
}

class _DesktopHistoryViewState extends State<DesktopHistoryView> {
  late List<Track> _frozenTracks;
  int _lastHistoryLength = -1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final player = context.read<AudioPlayerService>();
    if (_lastHistoryLength == -1 || player.playHistory.length != _lastHistoryLength) {
      _frozenTracks = List.of(player.playHistory);
      _lastHistoryLength = _frozenTracks.length;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, int>(
      selector: (_, p) => p.playHistory.length,
      builder: (context, historyLen, _) {
        if (historyLen != _lastHistoryLength) {
          _frozenTracks = List.of(player.playHistory);
          _lastHistoryLength = _frozenTracks.length;
        }

        return DesktopSongTableView(
          tracks: _frozenTracks,
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 128),
          onTrackTap: (track) {
            Future.delayed(const Duration(milliseconds: 60), () {
              if (mounted) {
                player.playTrack(track);
              }
            });
          },
          emptyMessage: '暂无播放历史，在发现页、榜单或搜索播放音乐，足迹将自动安全记录在此',
          headerSlivers: [
            SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 16,
                    runSpacing: 10,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('播放足迹历史', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                          const SizedBox(height: 4),
                          Text('已记录最近 ${_frozenTracks.length} 首曲目 · 真实本地存储', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                        ],
                      ),
                      if (_frozenTracks.isNotEmpty)
                        SoftButton(
                          label: '清空足迹',
                          icon: Icons.delete_sweep_rounded,
                          isPill: true,
                          onTap: () {
                            player.clearPlayHistory();
                            setState(() {
                              _frozenTracks = [];
                              _lastHistoryLength = 0;
                            });
                            ScaffoldMessenger.of(context).hideCurrentSnackBar();
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已清空全部本地播放历史记录')),
                            );
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// 9. 本地与下载专区 (LocalMusicView)
/// - 使用 `CustomScrollView` + `SliverFixedExtentList` 彻底消除 `shrinkWrap` 嵌套卡顿
/// - 优先调用原生 `MethodChannel('com.kline.mellow_music/window').invokeMethod('pickMusicDirectory')`
///   唤醒 macOS `NSOpenPanel` + Security-Scoped Bookmark，失败或取消/其它平台回退向导/手输弹窗
class DesktopLocalMusicView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopLocalMusicView({super.key, required this.onNavigate});

  @override
  State<DesktopLocalMusicView> createState() => _DesktopLocalMusicViewState();
}

class _DesktopLocalMusicViewState extends State<DesktopLocalMusicView> {
  static const MethodChannel _windowChannel = MethodChannel('com.kline.mellow_music/window');
  static const double _localRowExtent = 74.0;

  String? _selectedExtension; // null 表示全部格式
  bool _isBatchMode = false;
  final Set<String> _selectedTrackIds = {};

  Future<String?> _invokePickMusicDirectory() async {
    if (kIsWeb || !(Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
      return null;
    }
    try {
      final selectedPath = await _windowChannel.invokeMethod<String>('pickMusicDirectory');
      if (selectedPath != null && selectedPath.trim().isNotEmpty) {
        return selectedPath.trim();
      }
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
    return null;
  }

  Future<void> _openScanWizard(BuildContext context) async {
    await LocalScanWizardModal.show(
      context,
      onPickNativeDirectory: _invokePickMusicDirectory,
    );
  }

  Future<void> _handleAddScanDirectory(BuildContext context) async {
    final player = context.read<AudioPlayerService>();
    final messenger = ScaffoldMessenger.maybeOf(context);

    // 桌面端优先调起原生目录选择器 (macOS NSOpenPanel + Security-Scoped Bookmark)
    if (!kIsWeb && (Platform.isMacOS || Platform.isWindows || Platform.isLinux)) {
      final pickedPath = await _invokePickMusicDirectory();
      if (!mounted) return;
      if (pickedPath != null && pickedPath.isNotEmpty) {
        final dir = Directory(pickedPath);
        if (await dir.exists()) {
          final count = await player.scanLocalDirectory(pickedPath);
          if (!mounted) return;
          messenger?.hideCurrentSnackBar();
          messenger?.showSnackBar(
            SnackBar(
              content: Text(count > 0 ? '扫描完成！成功载入 $count 首本地歌曲' : '扫描完成，未发现新支持的音频文件'),
            ),
          );
          return;
        }
      }
    }

    if (!mounted || !context.mounted) return;
    await showDialog<int>(
      context: context,
      builder: (_) => LocalScanDirectoryModal(
        onPickNativeDirectory: _invokePickMusicDirectory,
      ),
    );
  }

  void _toggleTrackSelection(String trackId) {
    setState(() {
      if (_selectedTrackIds.contains(trackId)) {
        _selectedTrackIds.remove(trackId);
      } else {
        _selectedTrackIds.add(trackId);
      }
    });
  }

  Future<void> _handleBatchRemove(
    BuildContext context,
    List<Track> visibleTracks,
  ) async {
    final visibleIds = {for (final t in visibleTracks) t.id};
    final targetIds = _selectedTrackIds.intersection(visibleIds);
    if (targetIds.isEmpty) return;

    final confirmed = await MellowConfirmModal.show(
      context,
      title: '批量移除本地曲目',
      message: '确认从本地曲库移除已勾选的 ${targetIds.length} 首曲目吗？（不会删除硬盘上的原始音频文件）',
      confirmLabel: '确认移除',
      cancelLabel: '取消',
      isDanger: true,
    );
    if (!confirmed || !mounted) return;

    final removed =
        await LocalMusicService.instance.removeLocalTracksByIds(targetIds);
    if (!context.mounted) return;
    setState(() {
      _selectedTrackIds.removeAll(targetIds);
      if (_selectedTrackIds.isEmpty) {
        _isBatchMode = false;
      }
    });
    showMellowToast(
      context,
      '已从曲库移除 $removed 首曲目',
      icon: Icons.delete_sweep_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return ListenableBuilder(
      listenable: LocalMusicService.instance,
      builder: (context, _) {
        return Selector<AudioPlayerService, ({List<String> trackIds, int dirCount})>(
          selector: (_, p) => (
            trackIds: p.localTracks.map((t) => t.id).toList(growable: false),
            dirCount: p.localDirectories.length,
          ),
          shouldRebuild: (prev, next) =>
              prev.dirCount != next.dirCount || !listEquals(prev.trackIds, next.trackIds),
          builder: (context, _, __) {
            final localTracks = player.localTracks;

            final extCounts = <String, int>{};
            for (final t in localTracks) {
              final ext = LocalMusicService.extractTrackExtension(t);
              extCounts[ext] = (extCounts[ext] ?? 0) + 1;
            }
            final sortedExts = extCounts.keys.toList()..sort();
            final activeExtension =
                (_selectedExtension != null && extCounts.containsKey(_selectedExtension))
                    ? _selectedExtension
                    : null;
            final filteredTracks = activeExtension == null
                ? localTracks
                : localTracks
                    .where((t) =>
                        LocalMusicService.extractTrackExtension(t) == activeExtension)
                    .toList(growable: false);

            final visibleIds = {for (final t in filteredTracks) t.id};
            final selectedVisibleCount =
                _selectedTrackIds.intersection(visibleIds).length;

            return CustomScrollView(
              physics: const BouncingScrollPhysics(),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(32, 24, 32, 0),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 1. 顶部标题栏
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 16,
                          runSpacing: 12,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('本地与离线下载', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                const SizedBox(height: 4),
                                Text('支持 FLAC / WAV / MP3 / APE / ALAC / DSD 等 16 种音频直接声卡解码回放', style: TextStyle(color: theme.textMuted, fontSize: 13)),
                              ],
                            ),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                SoftButton(
                                  label: '深度扫描向导',
                                  icon: Icons.radar_rounded,
                                  isActive: true,
                                  isPill: true,
                                  onTap: () => _openScanWizard(context),
                                ),
                                SoftButton(
                                  label: '快速添加目录',
                                  icon: Icons.create_new_folder_rounded,
                                  isPill: true,
                                  onTap: () => _handleAddScanDirectory(context),
                                ),
                                if (filteredTracks.isNotEmpty)
                                  SoftButton(
                                    label: '播放全部',
                                    icon: Icons.play_arrow_rounded,
                                    isPill: true,
                                    onTap: () => player.playPlaylist(filteredTracks, startIndex: 0),
                                  ),
                                if (localTracks.isNotEmpty) ...[
                                  SoftButton(
                                    label: _isBatchMode ? '取消批量' : '批量管理',
                                    icon: _isBatchMode ? Icons.close_rounded : Icons.checklist_rounded,
                                    isPill: true,
                                    isActive: _isBatchMode,
                                    onTap: () {
                                      setState(() {
                                        _isBatchMode = !_isBatchMode;
                                        if (!_isBatchMode) {
                                          _selectedTrackIds.clear();
                                        }
                                      });
                                    },
                                  ),
                                  SoftButton(
                                    label: '清空曲库',
                                    icon: Icons.delete_sweep_rounded,
                                    isPill: true,
                                    onTap: () {
                                      setState(() {
                                        _isBatchMode = false;
                                        _selectedTrackIds.clear();
                                        _selectedExtension = null;
                                      });
                                      player.clearLocalTracks();
                                    },
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),

                        // 2. 本地曲库统计看板
                        SoftCard(
                          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                          borderRadius: MellowRadii.borderR20,
                          child: Row(
                            children: [
                              Container(
                                width: 52,
                                height: 52,
                                decoration: BoxDecoration(
                                  color: theme.accentColor.withValues(alpha: 0.15),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(Icons.audio_file_rounded, size: 28, color: theme.accentColor),
                              ),
                              const SizedBox(width: 18),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('本地音乐库统计', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                    const SizedBox(height: 4),
                                    Text(
                                      '已收录 ${localTracks.length} 首离线曲目 · ${player.localDirectories.length} 个扫描目录',
                                      style: TextStyle(color: theme.textMuted, fontSize: 12.5),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 12),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: [
                                  _buildFormatBadge('FLAC', Colors.purpleAccent, isDark),
                                  _buildFormatBadge('WAV', Colors.tealAccent, isDark),
                                  _buildFormatBadge('MP3', Colors.blueAccent, isDark),
                                  _buildFormatBadge('Hi-Res', theme.accentColor, isDark),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (localTracks.isNotEmpty) ...[
                          const SizedBox(height: 16),
                          // 3. 按格式筛选胶囊条
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              _buildFilterFormatChip(
                                label: '全部 (${localTracks.length})',
                                isSelected: activeExtension == null,
                                theme: theme,
                                onTap: () => setState(() => _selectedExtension = null),
                              ),
                              ...sortedExts.map(
                                (ext) => _buildFilterFormatChip(
                                  label: '${ext.replaceFirst('.', '').toUpperCase()} (${extCounts[ext]})',
                                  isSelected: activeExtension == ext,
                                  theme: theme,
                                  onTap: () => setState(() {
                                    _selectedExtension = activeExtension == ext ? null : ext;
                                  }),
                                ),
                              ),
                            ],
                          ),
                        ],
                        if (_isBatchMode && localTracks.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          RecessedWell(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                            borderRadius: MellowRadii.borderR12,
                            child: Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 12,
                              runSpacing: 8,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    SoftButton(
                                      label: '全选当前',
                                      isPill: true,
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                      onTap: () {
                                        setState(() {
                                          _selectedTrackIds.addAll(visibleIds);
                                        });
                                      },
                                    ),
                                    SoftButton(
                                      label: '反选',
                                      isPill: true,
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                      onTap: () {
                                        setState(() {
                                          for (final id in visibleIds) {
                                            if (_selectedTrackIds.contains(id)) {
                                              _selectedTrackIds.remove(id);
                                            } else {
                                              _selectedTrackIds.add(id);
                                            }
                                          }
                                        });
                                      },
                                    ),
                                    Text(
                                      '已勾选 $selectedVisibleCount / ${filteredTracks.length} 首',
                                      style: TextStyle(fontSize: 12.5, color: theme.textSecondary, fontWeight: FontWeight.w600),
                                    ),
                                  ],
                                ),
                                SoftButton(
                                  label: '移除已选 ($selectedVisibleCount)',
                                  icon: Icons.delete_outline_rounded,
                                  iconSize: 16,
                                  isPill: true,
                                  isActive: selectedVisibleCount > 0,
                                  activeColor: const Color(0xFFEF4444),
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                                  onTap: selectedVisibleCount > 0
                                      ? () => _handleBatchRemove(context, filteredTracks)
                                      : null,
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 20),
                      ],
                    ),
                  ),
                ),

                if (localTracks.isEmpty)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                    sliver: SliverToBoxAdapter(
                      child: RecessedWell(
                        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 48),
                        borderRadius: MellowRadii.borderR24,
                        child: Column(
                          children: [
                            Icon(Icons.folder_open_rounded, size: 54, color: theme.textMuted.withValues(alpha: 0.5)),
                            const SizedBox(height: 16),
                            Text('本地曲库暂无内容', style: TextStyle(fontWeight: FontWeight.bold, color: theme.textPrimary, fontSize: 17)),
                            const SizedBox(height: 6),
                            Text(
                              '点击打开深度扫描向导自定义扫描目录与格式筛选，或快速选择本地音频文件夹载入曲库',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: theme.textMuted, fontSize: 13),
                            ),
                            const SizedBox(height: 20),
                            Wrap(
                              spacing: 12,
                              runSpacing: 10,
                              alignment: WrapAlignment.center,
                              children: [
                                SoftButton(
                                  label: '打开深度扫描向导',
                                  icon: Icons.radar_rounded,
                                  isActive: true,
                                  isPill: true,
                                  onTap: () => _openScanWizard(context),
                                ),
                                SoftButton(
                                  label: '立即添加并扫描目录',
                                  icon: Icons.add_circle_outline_rounded,
                                  isPill: true,
                                  onTap: () => _handleAddScanDirectory(context),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                else ...[
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(32, 0, 32, 12),
                    sliver: SliverToBoxAdapter(
                      child: Text(
                        activeExtension == null
                            ? '曲目清单 (${filteredTracks.length})'
                            : '${activeExtension.replaceFirst('.', '').toUpperCase()} 曲目 (${filteredTracks.length})',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary),
                      ),
                    ),
                  ),
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                    sliver: SliverFixedExtentList(
                      itemExtent: _localRowExtent,
                      delegate: SliverChildBuilderDelegate(
                        (context, index) {
                          final track = filteredTracks[index];
                          return RepaintBoundary(
                            child: _LocalTrackRow(
                              index: index,
                              track: track,
                              theme: theme,
                              isBatchMode: _isBatchMode,
                              isSelected: _selectedTrackIds.contains(track.id),
                              onToggleSelect: () => _toggleTrackSelection(track.id),
                            ),
                          );
                        },
                        childCount: filteredTracks.length,
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildFilterFormatChip({
    required String label,
    required bool isSelected,
    required ThemeProvider theme,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? theme.accentColor : theme.canvasColor,
          borderRadius: MellowRadii.borderPill,
          border: Border.all(
            color: isSelected
                ? theme.accentColor
                : theme.borderColor.withValues(alpha: 0.65),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
            color: isSelected ? Colors.white : theme.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _buildFormatBadge(String label, Color color, bool isDark) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.2 : 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: color),
      ),
    );
  }
}

class _LocalTrackRow extends StatelessWidget {
  final int index;
  final Track track;
  final ThemeProvider theme;
  final bool isBatchMode;
  final bool isSelected;
  final VoidCallback? onToggleSelect;

  const _LocalTrackRow({
    required this.index,
    required this.track,
    required this.theme,
    this.isBatchMode = false,
    this.isSelected = false,
    this.onToggleSelect,
  });

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, ({bool isCurrent, bool isPlaying, bool isFavorite})>(
      selector: (_, p) => (
        isCurrent: p.currentTrack?.id == track.id,
        isPlaying: p.currentTrack?.id == track.id && p.isPlaying,
        isFavorite: p.isFavorite(track.id),
      ),
      builder: (context, state, _) {
        final isCurrent = state.isCurrent;
        final isPlaying = state.isPlaying;
        final isFavorite = state.isFavorite;

        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: SoftCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            borderRadius: MellowRadii.borderR12,
            onTap: isBatchMode ? onToggleSelect : () => player.playTrack(track),
            child: Row(
              children: [
                if (isBatchMode)
                  SizedBox(
                    width: 32,
                    child: Checkbox(
                      value: isSelected,
                      activeColor: theme.accentColor,
                      onChanged: (_) => onToggleSelect?.call(),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  )
                else
                  SizedBox(
                    width: 32,
                    child: isPlaying
                        ? Icon(Icons.volume_up_rounded, color: theme.accentColor, size: 18)
                        : Text(
                            '${index + 1}'.padLeft(2, '0'),
                            style: TextStyle(fontSize: 13, color: isCurrent ? theme.accentColor : theme.textMuted),
                          ),
                  ),
                const SizedBox(width: 8),
                track.coverUrl.trim().isNotEmpty
                    ? MellowImage(
                        url: track.coverUrl,
                        width: 44,
                        height: 44,
                        borderRadius: BorderRadius.circular(8),
                      )
                    : ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          width: 44,
                          height: 44,
                          color: theme.accentColor.withValues(alpha: 0.12),
                          child: Icon(
                            Icons.music_note_rounded,
                            color: theme.accentColor,
                          ),
                        ),
                      ),
                const SizedBox(width: 14),
                Expanded(
                  flex: 3,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: isCurrent ? theme.accentColor : theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        track.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: Text(
                    track.localPath ?? track.album,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: Icon(
                        isPlaying ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded,
                        color: theme.accentColor,
                        size: 24,
                      ),
                      tooltip: isPlaying ? '暂停' : '播放',
                      onPressed: () {
                        if (isCurrent) {
                          player.togglePlay();
                        } else {
                          player.playTrack(track);
                        }
                      },
                    ),
                    IconButton(
                      icon: Icon(
                        isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                        color: isFavorite ? Colors.pink : theme.textMuted,
                        size: 18,
                      ),
                      tooltip: '红心收藏',
                      onPressed: () => player.toggleFavorite(track.id, track),
                    ),
                    IconButton(
                      icon: Icon(Icons.delete_outline_rounded, color: theme.textMuted, size: 18),
                      tooltip: '从曲库移除',
                      onPressed: () => player.removeLocalTrack(track.id),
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
}
