import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/daily_recommend_service.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../core/sources/scenario_playlist_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 移动端全能榜单 / 在线歌单 / 自建导入歌单详情页
///
/// - 使用 `CustomScrollView` + `SliverList.builder` 实现万首级长列表虚拟化；
/// - 修复分批入队起始偏移 Bug，按 `batchIds.length` 严格前进；
/// - 支持强类型 `detailArgs` 参数，并 100% 向后兼容旧 `chartName` 传参；
/// - 支持自建与导入歌单的单曲添加、移出、拖拽/按键改序、重命名与清空。
class MobileToplistDetailPage extends StatefulWidget {
  final String chartName;
  final MobilePlaylistDetailArgs? detailArgs;
  final VoidCallback onBack;

  const MobileToplistDetailPage({
    super.key,
    this.chartName = '飙升榜',
    this.detailArgs,
    required this.onBack,
  });

  @override
  State<MobileToplistDetailPage> createState() =>
      _MobileToplistDetailPageState();
}

class _MobileToplistDetailPageState extends State<MobileToplistDetailPage> {
  late MobilePlaylistDetailArgs _args;
  String _chartTitle = '官方榜单';
  String _chartId = '';
  String _coverUrl = '';
  String _playlistDesc = '';
  bool _isPlaylist = false;
  bool _isUserPlaylist = false;
  List<Track> _tracks = [];
  List<String> _allTrackIds = [];
  int _totalCount = 0;
  bool _isLoading = false;
  bool _isLoadingMore = false;
  bool _isReorderMode = false;
  String _searchFilter = '';
  int _appendSessionToken = 0;

  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _initAndLoad();
  }

  @override
  void didUpdateWidget(covariant MobileToplistDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chartName != widget.chartName ||
        oldWidget.detailArgs?.id != widget.detailArgs?.id ||
        oldWidget.detailArgs?.isUserPlaylist !=
            widget.detailArgs?.isUserPlaylist) {
      _searchController.clear();
      _searchFilter = '';
      _isReorderMode = false;
      _initAndLoad();
    }
  }

  @override
  void dispose() {
    _appendSessionToken++;
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _initAndLoad() {
    _args = widget.detailArgs ??
        MobilePlaylistDetailArgs.fromLegacyString(widget.chartName);
    _isUserPlaylist = _args.isUserPlaylist;
    _isPlaylist = !_args.isChart || _args.isUserPlaylist;
    _chartId = _args.id;
    _chartTitle = _args.title.isNotEmpty ? _args.title : '精选歌单';
    _coverUrl = _args.coverUrl;
    _playlistDesc = _args.description;
    _allTrackIds = [];
    _tracks = [];
    _totalCount = 0;

    if (_isUserPlaylist) {
      final initial = _args.initialPlaylist;
      if (initial != null) {
        _tracks = List<Track>.from(initial.tracks);
        _allTrackIds = List<String>.from(initial.allTrackIds);
        _totalCount = initial.trackCount > 0
            ? initial.trackCount
            : _tracks.length;
      }
      _isLoading = false;
      return;
    }

    if (!_args.isChart) {
      final initial = _args.initialPlaylist;
      if (initial != null && initial.tracks.isNotEmpty) {
        _tracks = List<Track>.from(initial.tracks);
        _allTrackIds = List<String>.from(initial.allTrackIds);
        _totalCount = initial.trackCount > 0
            ? initial.trackCount
            : _tracks.length;
      }
      _loadOnlinePlaylistTracks();
      return;
    }

    final initialChart = toplistTracksMap[_chartTitle];
    if (initialChart != null && initialChart.isNotEmpty) {
      _tracks = List<Track>.from(initialChart);
      _totalCount = _tracks.length;
    }
    _loadChartTracks();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_isLoading || _isLoadingMore || _isUserPlaylist) return;
    if (_allTrackIds.isEmpty || _tracks.length >= _allTrackIds.length) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 250) {
      _loadMoreTracks();
    }
  }

  void _checkAndAutoFillViewport() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _isUserPlaylist) return;
      if (_allTrackIds.isEmpty || _tracks.length >= _allTrackIds.length) return;
      if (_isLoading || _isLoadingMore) return;
      if (_scrollController.hasClients &&
          _scrollController.position.maxScrollExtent <= 100) {
        _loadMoreTracks();
      }
    });
  }

  Future<void> _loadMoreTracks() async {
    if (_isLoadingMore || _isUserPlaylist) return;
    final start = _tracks.length;
    final end = (start + 50 < _allTrackIds.length)
        ? start + 50
        : _allTrackIds.length;
    if (start >= end) return;
    setState(() => _isLoadingMore = true);
    try {
      final batchIds = _allTrackIds.sublist(start, end);
      final newTracks = await OnlineMusicService.fetchTracksByIds(
        batchIds,
        defaultCover: _coverUrl,
      );
      if (mounted) {
        final existingIds = _tracks.map((t) => t.id).toSet();
        final uniqueNew =
            newTracks.where((t) => !existingIds.contains(t.id)).toList();
        setState(() {
          _tracks.addAll(uniqueNew);
          _isLoadingMore = false;
        });
        _checkAndAutoFillViewport();
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingMore = false);
    }
  }

  Future<void> _loadAllRemainingTracks() async {
    if (_isLoadingMore ||
        _isUserPlaylist ||
        _tracks.length >= _allTrackIds.length) {
      return;
    }
    setState(() => _isLoadingMore = true);
    var offset = _tracks.length;
    try {
      while (offset < _allTrackIds.length && mounted) {
        final end = (offset + 50 < _allTrackIds.length)
            ? offset + 50
            : _allTrackIds.length;
        if (offset >= end) break;
        final batchIds = _allTrackIds.sublist(offset, end);
        // 严格按请求批长度递增偏移，防止个别下架 ID 缺失导致偏移回退或死循环
        offset += batchIds.length;
        final newTracks = await OnlineMusicService.fetchTracksByIds(
          batchIds,
          defaultCover: _coverUrl,
        );
        if (!mounted) break;
        final existingIds = _tracks.map((t) => t.id).toSet();
        final uniqueNew =
            newTracks.where((t) => !existingIds.contains(t.id)).toList();
        if (uniqueNew.isNotEmpty) {
          setState(() {
            _tracks.addAll(uniqueNew);
          });
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _isLoadingMore = false);
  }

  /// 异步分批追加剩余曲目至播放队列（修复起点偏移与并发重入去重）
  void _loadAllRemainingTracksToPlayer(
    AudioPlayerService player, {
    required int initialLoadedCount,
  }) {
    final token = ++_appendSessionToken;
    Future.microtask(() async {
      try {
        var currentOffset = initialLoadedCount;
        final queuedIds = player.playlist.map((t) => t.id).toSet();
        while (currentOffset < _allTrackIds.length &&
            token == _appendSessionToken &&
            !player.isDisposed) {
          final end = (currentOffset + 50 < _allTrackIds.length)
              ? currentOffset + 50
              : _allTrackIds.length;
          if (currentOffset >= end) break;
          final batchIds = _allTrackIds.sublist(currentOffset, end);
          // 必须按请求分批长度推进游标，防止缺损 ID 导致重复抓取
          currentOffset += batchIds.length;

          final newTracks = await OnlineMusicService.fetchTracksByIds(
            batchIds,
            defaultCover: _coverUrl,
          );
          if (token != _appendSessionToken || player.isDisposed) break;
          if (newTracks.isEmpty) continue;

          final toAppend =
              newTracks.where((t) => queuedIds.add(t.id)).toList();
          if (toAppend.isNotEmpty) {
            player.appendPlaylist(toAppend);
          }

          if (mounted) {
            final existingIds = _tracks.map((t) => t.id).toSet();
            final uiNew =
                newTracks.where((t) => !existingIds.contains(t.id)).toList();
            if (uiNew.isNotEmpty) {
              setState(() => _tracks.addAll(uiNew));
            }
          }
        }
      } catch (_) {}
    });
  }

  Future<void> _loadOnlinePlaylistTracks() async {
    setState(() => _isLoading = _tracks.isEmpty);
    final cleanId = _chartId.replaceAll('netease_', '');
    try {
      ImportedPlaylist? imported;
      if (_chartId.startsWith('scenario_') || _chartId.contains('scenario')) {
        imported = await ScenarioPlaylistService.instance
            .getScenarioPlaylistDetail(_chartId);
      }
      imported ??= await OnlineMusicService.importNeteasePlaylist(cleanId);

      if (imported != null && mounted) {
        final seen = <String>{};
        final uniqueTracks = <Track>[];
        for (final t in imported.tracks) {
          if (seen.add(t.id)) uniqueTracks.add(t);
        }
        setState(() {
          if (imported!.title.isNotEmpty) _chartTitle = imported.title;
          if (imported.coverUrl.isNotEmpty) _coverUrl = imported.coverUrl;
          if (imported.description.isNotEmpty) {
            _playlistDesc = imported.description;
          }
          if (uniqueTracks.isNotEmpty) {
            _tracks = uniqueTracks;
          }
          _allTrackIds = List.from(imported.allTrackIds);
          _totalCount = imported.trackCount > 0
              ? imported.trackCount
              : (_allTrackIds.isNotEmpty
                  ? _allTrackIds.length
                  : _tracks.length);
          _isLoading = false;
        });
        _checkAndAutoFillViewport();
      } else if (mounted) {
        setState(() {
          if (_tracks.isEmpty) {
            final fallback = getAllKnownTracks().take(15).toList();
            _tracks = fallback;
            _totalCount = fallback.length;
          }
          _isLoading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          if (_tracks.isEmpty) {
            final fallback = getAllKnownTracks().take(15).toList();
            _tracks = fallback;
            _totalCount = fallback.length;
          }
          _isLoading = false;
        });
      }
    }
  }

  Future<void> _loadChartTracks() async {
    setState(() => _isLoading = _tracks.isEmpty);
    try {
      final pl = await OnlineMusicService.fetchToplistPlaylist(_chartTitle);
      if (pl != null && mounted) {
        setState(() {
          _tracks = List.from(pl.tracks);
          _allTrackIds = List.from(pl.allTrackIds);
          _totalCount = pl.trackCount > 0
              ? pl.trackCount
              : (_allTrackIds.isNotEmpty
                  ? _allTrackIds.length
                  : _tracks.length);
          if (pl.coverUrl.isNotEmpty) _coverUrl = pl.coverUrl;
          if (pl.description.isNotEmpty) _playlistDesc = pl.description;
          _isLoading = false;
        });
        _checkAndAutoFillViewport();
        return;
      }
      final fetched = await OnlineMusicService.fetchToplistTracks(_chartTitle);
      if (mounted) {
        setState(() {
          if (fetched.isNotEmpty) {
            _tracks = fetched;
            _totalCount = fetched.length;
          }
          _isLoading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _playListAt(AudioPlayerService player, List<Track> list, int index) {
    if (list.isEmpty) return;
    final clampedIndex = index.clamp(0, list.length - 1);
    player.playPlaylist(list, startIndex: clampedIndex);
    if (!_isUserPlaylist &&
        _searchFilter.trim().isEmpty &&
        _allTrackIds.isNotEmpty &&
        _tracks.length < _allTrackIds.length) {
      _loadAllRemainingTracksToPlayer(
        player,
        initialLoadedCount: _tracks.length,
      );
    }
  }

  // --- 自建/导入歌单管理交互 ---

  Future<void> _showRenameDialog(
      BuildContext context, AudioPlayerService player, ImportedPlaylist pl) async {
    final titleCtrl = TextEditingController(text: pl.title);
    final descCtrl = TextEditingController(text: pl.description);
    try {
      await showDialog<void>(
        context: context,
        builder: (dlgCtx) => AlertDialog(
          title: const Text('编辑歌单信息'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: titleCtrl,
                  decoration: const InputDecoration(labelText: '歌单名称'),
                  autofocus: true,
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: descCtrl,
                  decoration: const InputDecoration(labelText: '歌单简介'),
                  maxLines: 2,
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dlgCtx).pop(),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () {
                player.renamePlaylist(
                  pl.id,
                  titleCtrl.text,
                  descCtrl.text.trim(),
                );
                Navigator.of(dlgCtx).pop();
              },
              child: const Text('保存'),
            ),
          ],
        ),
      );
    } finally {
      titleCtrl.dispose();
      descCtrl.dispose();
    }
  }

  Future<void> _confirmClearUserPlaylist(
      BuildContext context, AudioPlayerService player, ImportedPlaylist pl) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        title: const Text('清空歌单曲目'),
        content: Text('确定要清空歌单「${pl.title}」中的所有 ${pl.tracks.length} 首歌曲吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(true),
            child: const Text(
              '确定清空',
              style: TextStyle(color: Color(0xFFEF4444)),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      player.addImportedPlaylist(
        pl.copyWith(tracks: const [], trackCount: 0),
      );
      if (mounted) {
        setState(() => _isReorderMode = false);
      }
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text('已清空歌单「${pl.title}」')),
        );
      }
    }
  }

  Future<void> _openAddSongsSheet(
      BuildContext context, AudioPlayerService player, ImportedPlaylist pl) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AddSongsToPlaylistSheet(playlist: pl),
    );
  }

  void _reorderUserPlaylistTracks(
      AudioPlayerService player, ImportedPlaylist pl, int oldIndex, int newIndex) {
    final list = List<Track>.from(pl.tracks);
    if (oldIndex < 0 || oldIndex >= list.length) return;
    if (newIndex < 0 || newIndex >= list.length || newIndex == oldIndex) return;
    final moved = list.removeAt(oldIndex);
    list.insert(newIndex, moved);
    player.addImportedPlaylist(
      pl.copyWith(
        tracks: list,
        trackCount: list.length,
        coverUrl: list.isNotEmpty && list.first.coverUrl.isNotEmpty
            ? list.first.coverUrl
            : pl.coverUrl,
      ),
    );
  }

  void _moveTrackStep(
      AudioPlayerService player, ImportedPlaylist pl, int index, int delta) {
    final target = index + delta;
    if (target < 0 || target >= pl.tracks.length) return;
    final list = List<Track>.from(pl.tracks);
    final item = list.removeAt(index);
    list.insert(target, item);
    player.addImportedPlaylist(
      pl.copyWith(tracks: list, trackCount: list.length),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final navScope = MobileShellNavScope.maybeOf(context);
    final hasFloatingIsland = navScope?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);

    // 如果是用户自建/导入歌单，实时监听该歌单状态变更（改名/加歌/删歌/排序/清空）
    final ImportedPlaylist? liveUserPlaylist = _isUserPlaylist
        ? context.select<AudioPlayerService, ImportedPlaylist?>((p) {
            return p.importedPlaylists
                .where((item) => item.id == _chartId)
                .firstOrNull;
          })
        : null;

    if (_isUserPlaylist) {
      if (liveUserPlaylist != null) {
        _tracks = liveUserPlaylist.tracks;
        _chartTitle = liveUserPlaylist.title;
        _coverUrl = liveUserPlaylist.coverUrl;
        _playlistDesc = liveUserPlaylist.description;
        _totalCount = liveUserPlaylist.tracks.length;
      } else {
        return Scaffold(
          backgroundColor: theme.canvasColor,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: Icon(Icons.arrow_back_ios_new_rounded,
                  color: theme.textPrimary, size: 20),
              onPressed: widget.onBack,
            ),
            title: Text(_chartTitle,
                style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: theme.textPrimary,
                    fontSize: 17)),
            centerTitle: !hasFloatingIsland,
          ),
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.playlist_remove_rounded,
                    size: 48, color: theme.textMuted),
                const SizedBox(height: 12),
                Text('该歌单已被删除',
                    style: TextStyle(
                        color: theme.textSecondary, fontSize: 14)),
                const SizedBox(height: 16),
                SoftButton(
                  label: '返回资料库',
                  isActive: true,
                  isPill: true,
                  onTap: widget.onBack,
                ),
              ],
            ),
          ),
        );
      }
    }

    final totalDisplay = _totalCount > 0 ? _totalCount : _tracks.length;
    final cleanFilter = _searchFilter.trim().toLowerCase();
    final displayTracks = cleanFilter.isEmpty
        ? _tracks
        : _tracks.where((t) {
            return t.title.toLowerCase().contains(cleanFilter) ||
                t.artist.toLowerCase().contains(cleanFilter) ||
                t.album.toLowerCase().contains(cleanFilter);
          }).toList();

    final badgeLabel = _isUserPlaylist
        ? (liveUserPlaylist?.isCustom == true ? '我的自建歌单' : '已导入歌单')
        : (_isPlaylist ? '精选歌单' : '官方巅峰榜单');

    final canReorder = _isUserPlaylist &&
        _isReorderMode &&
        cleanFilter.isEmpty &&
        liveUserPlaylist != null;

    return Scaffold(
      backgroundColor: theme.canvasColor,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios_new_rounded,
              color: theme.textPrimary, size: 20),
          onPressed: widget.onBack,
        ),
        title: Text(
          _chartTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
        actions: [
          if (_isUserPlaylist && liveUserPlaylist != null) ...[
            IconButton(
              key: const Key('user_playlist_edit_info_btn'),
              tooltip: '编辑名称与简介',
              icon: Icon(Icons.edit_outlined,
                  color: theme.textPrimary, size: 20),
              onPressed: () =>
                  _showRenameDialog(context, player, liveUserPlaylist),
            ),
            if (liveUserPlaylist.tracks.isNotEmpty)
              IconButton(
                key: const Key('user_playlist_clear_btn'),
                tooltip: '清空歌单',
                icon: const Icon(Icons.delete_sweep_outlined,
                    color: Color(0xFFEF4444), size: 21),
                onPressed: () =>
                    _confirmClearUserPlaylist(context, player, liveUserPlaylist),
              ),
          ] else if (!_isUserPlaylist && !_args.isChart)
            IconButton(
              tooltip: '收藏至我的歌单',
              icon: Icon(Icons.bookmark_add_outlined,
                  color: theme.textPrimary, size: 21),
              onPressed: () {
                player.addImportedPlaylist(
                  ImportedPlaylist(
                    id: _chartId.isNotEmpty ? _chartId : _chartTitle,
                    title: _chartTitle,
                    coverUrl: _coverUrl,
                    description: _playlistDesc,
                    trackCount: _tracks.length,
                    tracks: _tracks,
                    allTrackIds: _allTrackIds,
                  ),
                );
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  SnackBar(content: Text('已将「$_chartTitle」收藏至资料库！')),
                );
              },
            ),
        ],
      ),
      body: CustomScrollView(
        controller: _scrollController,
        physics: const BouncingScrollPhysics(),
        slivers: [
          // 头部卡片 + 搜索过滤 + 播放全部 / 管理按钮栏
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SoftCard(
                    padding: const EdgeInsets.all(18),
                    child: Row(
                      children: [
                        Container(
                          width: 76,
                          height: 76,
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [Color(0xFF6366F1), Color(0xFF4F46E5)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            borderRadius: MellowRadii.borderR16,
                          ),
                          child: ClipRRect(
                            borderRadius: MellowRadii.borderR16,
                            child: _coverUrl.isNotEmpty
                                ? MellowImage(
                                    url: _coverUrl,
                                    width: 76,
                                    height: 76,
                                    fit: BoxFit.cover,
                                  )
                                : const Center(
                                    child: Icon(Icons.queue_music_rounded,
                                        color: Colors.white, size: 36),
                                  ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: theme.accentColor
                                          .withValues(alpha: 0.12),
                                      borderRadius: MellowRadii.borderPill,
                                    ),
                                    child: Text(
                                      badgeLabel,
                                      style: TextStyle(
                                        color: theme.accentColor,
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    _isUserPlaylist
                                        ? '共 $totalDisplay 首曲目'
                                        : (_isPlaylist ? '高保真音质' : '每日更新'),
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: theme.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                              Text(
                                _chartTitle,
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 16,
                                  color: theme.textPrimary,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _playlistDesc.isNotEmpty
                                    ? _playlistDesc
                                    : '全量收录 $totalDisplay 首精选歌曲',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: theme.textMuted,
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 筛选栏与播放操作栏（360dp 窄屏零溢出）
                  Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 38,
                          child: TextField(
                            controller: _searchController,
                            onChanged: (val) =>
                                setState(() => _searchFilter = val),
                            style: TextStyle(
                                fontSize: 12, color: theme.textPrimary),
                            decoration: InputDecoration(
                              hintText: '在列表中筛选歌曲/歌手...',
                              hintStyle: TextStyle(
                                  fontSize: 12, color: theme.textMuted),
                              prefixIcon: Icon(Icons.search_rounded,
                                  size: 16, color: theme.textMuted),
                              suffixIcon: _searchFilter.isNotEmpty
                                  ? IconButton(
                                      icon: Icon(Icons.close_rounded,
                                          size: 14, color: theme.textMuted),
                                      onPressed: () {
                                        _searchController.clear();
                                        setState(() => _searchFilter = '');
                                      },
                                    )
                                  : null,
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                  vertical: 8, horizontal: 10),
                              filled: true,
                              fillColor: theme.cardColor,
                              border: OutlineInputBorder(
                                borderRadius: MellowRadii.borderPill,
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SoftButton(
                        label: '播放全部',
                        icon: Icons.play_arrow_rounded,
                        isActive: true,
                        isPill: true,
                        onTap: _tracks.isEmpty
                            ? null
                            : () => _playListAt(player, _tracks, 0),
                      ),
                    ],
                  ),

                  if (_isUserPlaylist && liveUserPlaylist != null) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        SoftButton(
                          key: const Key('user_playlist_add_songs_btn'),
                          label: '添加歌曲',
                          icon: Icons.add_rounded,
                          isPill: true,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          onTap: () => _openAddSongsSheet(
                              context, player, liveUserPlaylist),
                        ),
                        if (liveUserPlaylist.tracks.length > 1)
                          SoftButton(
                            key: const Key('user_playlist_reorder_btn'),
                            label: _isReorderMode ? '完成排序' : '调整顺序',
                            icon: _isReorderMode
                                ? Icons.check_rounded
                                : Icons.swap_vert_rounded,
                            isActive: _isReorderMode,
                            isPill: true,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 6),
                            onTap: () => setState(
                                () => _isReorderMode = !_isReorderMode),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),

          if (_isLoading && _tracks.isEmpty)
            const SliverPadding(
              padding: EdgeInsets.symmetric(vertical: 48),
              sliver: SliverToBoxAdapter(
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              ),
            )
          else if (displayTracks.isEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 36, 16, bottomPad),
              sliver: SliverToBoxAdapter(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.music_off_rounded,
                          size: 40, color: theme.textMuted),
                      const SizedBox(height: 10),
                      Text(
                        _isUserPlaylist && _searchFilter.trim().isEmpty
                            ? '歌单暂无歌曲，点击上方「添加歌曲」开始收藏'
                            : '未找到相关歌曲',
                        textAlign: TextAlign.center,
                        style:
                            TextStyle(color: theme.textMuted, fontSize: 13),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (canReorder)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPad),
              sliver: SliverReorderableList(
                itemCount: displayTracks.length,
                onReorderItem: (oldIndex, newIndex) => _reorderUserPlaylistTracks(
                  player,
                  liveUserPlaylist,
                  oldIndex,
                  newIndex,
                ),
                itemBuilder: (context, idx) {
                  final t = displayTracks[idx];
                  return Container(
                    key: ValueKey('reorder_${t.id}_$idx'),
                    margin: const EdgeInsets.only(bottom: 8),
                    child: SoftCard(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 8),
                      child: Row(
                        children: [
                          ReorderableDragStartListener(
                            index: idx,
                            child: Padding(
                              padding: const EdgeInsets.only(right: 10),
                              child: Icon(Icons.drag_handle_rounded,
                                  color: theme.textMuted, size: 22),
                            ),
                          ),
                          MellowImage(
                            url: t.coverUrl,
                            width: 40,
                            height: 40,
                            borderRadius: MellowRadii.borderR8,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13.5,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                Text(
                                  t.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: theme.textMuted,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: '上移',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.arrow_upward_rounded,
                                size: 18,
                                color: idx > 0
                                    ? theme.textSecondary
                                    : theme.textMuted.withValues(alpha: 0.3)),
                            onPressed: idx > 0
                                ? () => _moveTrackStep(
                                    player, liveUserPlaylist, idx, -1)
                                : null,
                          ),
                          IconButton(
                            tooltip: '下移',
                            visualDensity: VisualDensity.compact,
                            icon: Icon(Icons.arrow_downward_rounded,
                                size: 18,
                                color: idx < displayTracks.length - 1
                                    ? theme.textSecondary
                                    : theme.textMuted.withValues(alpha: 0.3)),
                            onPressed: idx < displayTracks.length - 1
                                ? () => _moveTrackStep(
                                    player, liveUserPlaylist, idx, 1)
                                : null,
                          ),
                          IconButton(
                            tooltip: '移出歌单',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.delete_outline_rounded,
                                size: 19, color: Color(0xFFEF4444)),
                            onPressed: () => player.removeTrackFromPlaylist(
                                liveUserPlaylist.id, t.id),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              sliver: SliverList.builder(
                itemCount: displayTracks.length,
                itemBuilder: (context, idx) {
                  final t = displayTracks[idx];
                  return MobileTrackTile(
                    track: t,
                    rankIndex: idx,
                    showRankMedalColors: !_isPlaylist && !_isUserPlaylist,
                    playlistName:
                        _isUserPlaylist ? liveUserPlaylist?.title : null,
                    onRemoveFromPlaylist:
                        _isUserPlaylist && liveUserPlaylist != null
                            ? () {
                                player.removeTrackFromPlaylist(
                                    liveUserPlaylist.id, t.id);
                                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                  SnackBar(
                                    content: Text('已从「${liveUserPlaylist.title}」移出「${t.title}」'),
                                    duration: const Duration(seconds: 1),
                                  ),
                                );
                              }
                            : null,
                    onTap: () {
                      final fullIndex =
                          _tracks.indexWhere((item) => item.id == t.id);
                      if (fullIndex != -1 && cleanFilter.isEmpty) {
                        _playListAt(player, _tracks, fullIndex);
                      } else {
                        _playListAt(player, displayTracks, idx);
                      }
                    },
                  );
                },
              ),
            ),

          // 底部状态指示与统一动态安全留白
          if (!_isUserPlaylist)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, bottomPad),
              sliver: SliverToBoxAdapter(
                child: _isLoadingMore
                    ? Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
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
                            Text(
                              '正在加载更多曲目 (${_tracks.length}/$totalDisplay)...',
                              style: TextStyle(
                                  fontSize: 11.5, color: theme.textMuted),
                            ),
                          ],
                        ),
                      )
                    : (!_isLoading &&
                            _tracks.isNotEmpty &&
                            _tracks.length < totalDisplay)
                        ? Center(
                            child: Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  '已呈现 ${_tracks.length} 首 · 剩余 ${totalDisplay - _tracks.length} 首',
                                  style: TextStyle(
                                      fontSize: 11.5, color: theme.textMuted),
                                ),
                                SoftButton(
                                  label: '加载全部',
                                  icon: Icons.download_rounded,
                                  isPill: true,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 5),
                                  onTap: _loadAllRemainingTracks,
                                ),
                              ],
                            ),
                          )
                        : (_tracks.isNotEmpty && _tracks.length >= totalDisplay)
                            ? Center(
                                child: Text(
                                  '已呈现全部 $totalDisplay 首曲目',
                                  style: TextStyle(
                                      fontSize: 11.5, color: theme.textMuted),
                                ),
                              )
                            : const SizedBox.shrink(),
              ),
            )
          else if (!canReorder)
            SliverToBoxAdapter(child: SizedBox(height: bottomPad)),
        ],
      ),
    );
  }
}

/// 自建/导入歌单添加歌曲弹窗（从收藏/历史/队列/日推或在线检索加入）
class _AddSongsToPlaylistSheet extends StatefulWidget {
  final ImportedPlaylist playlist;

  const _AddSongsToPlaylistSheet({required this.playlist});

  @override
  State<_AddSongsToPlaylistSheet> createState() =>
      _AddSongsToPlaylistSheetState();
}

class _AddSongsToPlaylistSheetState extends State<_AddSongsToPlaylistSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  List<Track> _onlineResults = [];
  bool _isSearching = false;
  int _searchSeq = 0;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _searchOnline(String q) async {
    final clean = q.trim();
    if (clean.isEmpty) {
      setState(() {
        _onlineResults = [];
        _isSearching = false;
      });
      return;
    }
    final token = ++_searchSeq;
    setState(() => _isSearching = true);
    try {
      final list = await OnlineMusicService.searchOnlineTracks(clean, limit: 20);
      if (mounted && token == _searchSeq) {
        setState(() {
          _onlineResults = list;
          _isSearching = false;
        });
      }
    } catch (_) {
      if (mounted && token == _searchSeq) {
        setState(() => _isSearching = false);
      }
    }
  }

  List<Track> _buildCandidateLibrary(AudioPlayerService player) {
    final seen = <String>{};
    final result = <Track>[];
    for (final t in [
      ...player.favoriteTracks,
      ...player.playlist,
      ...player.playHistory,
      ...DailyRecommendService.instance.getDailyRecommendTracks(),
      ...getAllKnownTracks(),
    ]) {
      if (seen.add(t.id)) {
        result.add(t);
      }
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.watch<AudioPlayerService>();
    final livePl = player.importedPlaylists
            .where((p) => p.id == widget.playlist.id)
            .firstOrNull ??
        widget.playlist;
    final inPlaylistIds = livePl.tracks.map((t) => t.id).toSet();

    final query = _searchCtrl.text.trim();
    final List<Track> items = query.isNotEmpty
        ? _onlineResults
        : _buildCandidateLibrary(player);

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Container(
        height: MediaQuery.sizeOf(context).height * 0.72,
        decoration: BoxDecoration(
          color: theme.cardColor,
          borderRadius: const BorderRadius.vertical(top: MellowRadii.r24),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '向「${livePl.title}」添加歌曲',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: Icon(Icons.close_rounded, color: theme.textMuted),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: TextField(
                  controller: _searchCtrl,
                  textInputAction: TextInputAction.search,
                  onSubmitted: _searchOnline,
                  onChanged: (v) {
                    if (v.trim().isEmpty) {
                      setState(() {
                        _onlineResults = [];
                        _isSearching = false;
                      });
                    }
                  },
                  decoration: InputDecoration(
                    hintText: '搜索曲名/歌手全网加歌，或下方从曲库快速挑选',
                    hintStyle:
                        TextStyle(fontSize: 12, color: theme.textMuted),
                    prefixIcon: Icon(Icons.search_rounded,
                        size: 18, color: theme.accentColor),
                    suffixIcon: TextButton(
                      onPressed: () => _searchOnline(_searchCtrl.text),
                      child: Text('搜索',
                          style: TextStyle(
                              color: theme.accentColor,
                              fontWeight: FontWeight.bold)),
                    ),
                    isDense: true,
                    filled: true,
                    fillColor: theme.canvasColor,
                    border: OutlineInputBorder(
                      borderRadius: MellowRadii.borderPill,
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: _isSearching
                    ? const Center(child: CircularProgressIndicator())
                    : items.isEmpty
                        ? Center(
                            child: Text(
                              query.isNotEmpty
                                  ? '未搜索到相关歌曲，换个词试试'
                                  : '暂无可添加曲目',
                              style: TextStyle(
                                  fontSize: 13, color: theme.textMuted),
                            ),
                          )
                        : ListView.builder(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 4),
                            itemCount: items.length,
                            itemBuilder: (context, idx) {
                              final t = items[idx];
                              final added = inPlaylistIds.contains(t.id);
                              return ListTile(
                                dense: true,
                                leading: MellowImage(
                                  url: t.coverUrl,
                                  width: 40,
                                  height: 40,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                title: Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13.5,
                                    color: theme.textPrimary,
                                  ),
                                ),
                                subtitle: Text(
                                  t.artist,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: theme.textMuted,
                                  ),
                                ),
                                trailing: SoftButton(
                                  label: added ? '已加入' : '+ 添加',
                                  isActive: !added,
                                  isPill: true,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 5),
                                  onTap: added
                                      ? null
                                      : () {
                                          player.addTrackToPlaylist(
                                              livePl.id, t);
                                        },
                                ),
                              );
                            },
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
