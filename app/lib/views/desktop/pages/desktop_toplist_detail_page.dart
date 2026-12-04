import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';
import 'desktop_song_table_view.dart';
import 'desktop_toplist_page.dart';

/// 根据全量 ID 列表与首屏已解析曲目列表计算准确的已加载游标位置
int computeInitialLoadedTrackOffset(
  List<String> allTrackIds,
  List<Track> loadedTracks,
) {
  if (allTrackIds.isEmpty || loadedTracks.isEmpty) return 0;
  int maxIdx = -1;
  for (int i = loadedTracks.length - 1; i >= 0; i--) {
    final rawId = loadedTracks[i].id;
    final pureId = rawId.replaceFirst('netease_', '');
    final idx = allTrackIds.indexOf(pureId);
    if (idx != -1) {
      maxIdx = idx;
      break;
    }
    final rawIdx = allTrackIds.indexOf(rawId);
    if (rawIdx != -1) {
      maxIdx = rawIdx;
      break;
    }
  }
  final fallback = loadedTracks.length.clamp(0, allTrackIds.length);
  if (maxIdx == -1) return fallback;
  return math.max(fallback, (maxIdx + 1).clamp(0, allTrackIds.length));
}

/// 3.5. 巅峰排行榜 / 歌单详情页 (DesktopToplistDetailView)
/// 通过 DesktopSongTableView(headerSlivers/footerSlivers) 合并为单一 CustomScrollView + SliverFixedExtentList 惰性虚拟化渲染
class DesktopToplistDetailView extends StatefulWidget {
  final String chartName;
  final Function(String viewId, [String? extra]) onNavigate;

  const DesktopToplistDetailView({
    super.key,
    required this.chartName,
    required this.onNavigate,
  });

  @override
  State<DesktopToplistDetailView> createState() => _DesktopToplistDetailViewState();
}

class _DesktopToplistDetailViewState extends State<DesktopToplistDetailView> {
  String _chartId = '';
  String _chartTitle = '官方榜单';
  String _coverUrl = '';
  String _updateFreq = '每日更新';
  String _playlistDesc = '';
  String _backView = 'toplist';
  bool _isPlaylist = false;
  List<Color>? _gradient;
  IconData? _iconData;
  List<Track> _tracks = [];
  List<String> _allTrackIds = [];
  int _loadedIdOffset = 0;
  int _totalCount = 0;
  bool _isLoading = false;
  bool _isLoadingMore = false;
  int _appendSessionToken = 0;
  String _searchFilter = '';
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  bool get _hasMoreTracks =>
      _allTrackIds.isNotEmpty && _loadedIdOffset < _allTrackIds.length;

  @override
  void dispose() {
    _appendSessionToken++;
    _searchController.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _parseParamsAndLoad();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_isLoading || _isLoadingMore || !_hasMoreTracks) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 300) {
      _loadMoreTracks();
    }
  }

  void _checkAndAutoFillViewport() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_isLoading || _isLoadingMore || !_hasMoreTracks) return;
      if (_scrollController.hasClients &&
          _scrollController.position.maxScrollExtent <= 100) {
        _loadMoreTracks();
      }
    });
  }

  Future<void> _loadMoreTracks() async {
    if (_isLoadingMore || !_hasMoreTracks) return;
    final start = _loadedIdOffset;
    final end = (start + 50 < _allTrackIds.length)
        ? start + 50
        : _allTrackIds.length;
    if (start >= end) return;
    final batchIds = _allTrackIds.sublist(start, end);
    if (batchIds.isEmpty) return;

    setState(() => _isLoadingMore = true);
    try {
      final newTracks = await OnlineMusicService.fetchTracksByIds(
        batchIds,
        defaultCover: _coverUrl,
      );
      if (!mounted) return;
      // 引入独立游标并严格按请求 batchIds.length 递增，防下架灰歌引起回退或死循环
      _loadedIdOffset = start + batchIds.length;
      final existingIds = _tracks.map((t) => t.id).toSet();
      final uniqueNew =
          newTracks.where((t) => !existingIds.contains(t.id)).toList();
      setState(() {
        _tracks.addAll(uniqueNew);
        _isLoadingMore = false;
      });
      if (newTracks.isNotEmpty) {
        _checkAndAutoFillViewport();
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingMore = false);
    }
  }

  Future<void> _loadAllRemainingTracks() async {
    if (_isLoadingMore || !_hasMoreTracks) return;
    setState(() => _isLoadingMore = true);
    var offset = _loadedIdOffset;
    try {
      while (offset < _allTrackIds.length && mounted) {
        final end = (offset + 50 < _allTrackIds.length)
            ? offset + 50
            : _allTrackIds.length;
        if (offset >= end) break;
        final batchIds = _allTrackIds.sublist(offset, end);
        if (batchIds.isEmpty) break;
        offset += batchIds.length;
        final newTracks = await OnlineMusicService.fetchTracksByIds(
          batchIds,
          defaultCover: _coverUrl,
        );
        if (!mounted) break;
        _loadedIdOffset = offset;
        if (newTracks.isEmpty) {
          // 空批次立即中断，防止全灰歌或服务端无数据返回时无效轮询
          break;
        }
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

  void _loadAllRemainingTracksToPlayer(AudioPlayerService player) {
    final token = ++_appendSessionToken;
    final startOffset = _loadedIdOffset;
    Future.microtask(() async {
      try {
        var currentOffset = startOffset;
        final queuedIds = player.playlist.map((t) => t.id).toSet();
        while (currentOffset < _allTrackIds.length &&
            token == _appendSessionToken &&
            !player.isDisposed) {
          final end = (currentOffset + 50 < _allTrackIds.length)
              ? currentOffset + 50
              : _allTrackIds.length;
          if (currentOffset >= end) break;
          final batchIds = _allTrackIds.sublist(currentOffset, end);
          if (batchIds.isEmpty) break;
          currentOffset += batchIds.length;
          final newTracks = await OnlineMusicService.fetchTracksByIds(
            batchIds,
            defaultCover: _coverUrl,
          );
          if (token != _appendSessionToken || player.isDisposed) break;
          if (mounted && currentOffset > _loadedIdOffset) {
            _loadedIdOffset = currentOffset;
          }
          if (newTracks.isEmpty) {
            break;
          }
          final toAppend = newTracks.where((t) => queuedIds.add(t.id)).toList();
          if (toAppend.isNotEmpty) {
            player.appendPlaylist(toAppend);
          }
          if (mounted) {
            final existingIds = _tracks.map((t) => t.id).toSet();
            final uniqueNew =
                newTracks.where((t) => !existingIds.contains(t.id)).toList();
            if (uniqueNew.isNotEmpty) {
              setState(() => _tracks.addAll(uniqueNew));
            }
          }
        }
      } catch (_) {}
    });
  }

  @override
  void didUpdateWidget(DesktopToplistDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chartName != widget.chartName) {
      _parseParamsAndLoad();
    }
  }

  void _parseParamsAndLoad() {
    _appendSessionToken++;
    _allTrackIds = [];
    _loadedIdOffset = 0;
    _isLoadingMore = false;
    final raw = widget.chartName;
    if (raw.startsWith('playlist:::')) {
      final parts = raw.split(':::');
      _isPlaylist = true;
      _chartId = parts.length > 1 ? parts[1] : '';
      _chartTitle = parts.length > 2 ? parts[2] : '精选歌单';
      _coverUrl = parts.length > 3 ? parts[3] : '';
      _playlistDesc = parts.length > 4 ? parts[4] : '';
      _backView = parts.length > 5 ? parts[5] : 'playlists';
      _updateFreq = '高保真精选';
      _gradient = const [Color(0xFF6366F1), Color(0xFFA855F7)];
      _iconData = Icons.queue_music_rounded;
      _loadPlaylistTracks();
      return;
    }

    _isPlaylist = false;
    _backView = 'toplist';
    if (raw.contains(':::')) {
      final parts = raw.split(':::');
      _chartId = parts[0];
      _chartTitle = parts.length > 1 ? parts[1] : '官方榜单';
      _coverUrl = parts.length > 2 ? parts[2] : '';
      _updateFreq = parts.length > 3 ? parts[3] : '每日更新';
    } else {
      _chartTitle = raw;
      _chartId = '';
    }

    final match = desktopCoreCharts.firstWhere(
      (c) => c['title'] == _chartTitle,
      orElse: () => <String, Object>{},
    );
    if (match.isNotEmpty) {
      _gradient = match['gradient'] as List<Color>?;
      _iconData = match['icon'] as IconData?;
      _updateFreq = match['update'] as String? ?? _updateFreq;
    } else {
      _gradient = const [Color(0xFF6366F1), Color(0xFF4F46E5)];
      _iconData = Icons.leaderboard_rounded;
    }

    final initial = toplistTracksMap[_chartTitle];
    if (initial != null && initial.isNotEmpty) {
      _tracks = List.from(initial);
      _totalCount = _tracks.length;
    } else {
      _tracks = [];
      _totalCount = 0;
    }

    _loadTracks();
  }

  Future<void> _loadPlaylistTracks() async {
    setState(() => _isLoading = true);
    final cleanId = _chartId.replaceAll('netease_', '');
    try {
      final imported = await OnlineMusicService.importNeteasePlaylist(cleanId);
      if (imported != null && mounted) {
        final seen = <String>{};
        final uniqueTracks = <Track>[];
        for (final t in imported.tracks) {
          if (seen.add(t.id)) uniqueTracks.add(t);
        }
        setState(() {
          if (imported.title.isNotEmpty) _chartTitle = imported.title;
          if (imported.coverUrl.isNotEmpty) _coverUrl = imported.coverUrl;
          if (imported.description.isNotEmpty) _playlistDesc = imported.description;
          _tracks = uniqueTracks;
          _allTrackIds = List.from(imported.allTrackIds);
          _loadedIdOffset =
              computeInitialLoadedTrackOffset(_allTrackIds, _tracks);
          _totalCount = imported.trackCount > 0
              ? imported.trackCount
              : (_allTrackIds.isNotEmpty ? _allTrackIds.length : _tracks.length);
          _isLoading = false;
        });
        _checkAndAutoFillViewport();
      } else if (mounted) {
        final fallback = getAllKnownTracks().take(15).toList();
        setState(() {
          if (_tracks.isEmpty) {
            _tracks = fallback;
            _totalCount = fallback.length;
          }
          _isLoading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        final fallback = getAllKnownTracks().take(15).toList();
        setState(() {
          if (_tracks.isEmpty) {
            _tracks = fallback;
            _totalCount = fallback.length;
          }
          _isLoading = false;
        });
      }
    }
  }

  Future<void> _loadTracks() async {
    setState(() => _isLoading = _tracks.isEmpty);
    try {
      final targetKey = _chartId.isNotEmpty ? _chartId : _chartTitle;
      final pl = await OnlineMusicService.fetchToplistPlaylist(targetKey);
      if (pl != null && mounted) {
        setState(() {
          _tracks = List.from(pl.tracks);
          _allTrackIds = List.from(pl.allTrackIds);
          _loadedIdOffset =
              computeInitialLoadedTrackOffset(_allTrackIds, _tracks);
          _totalCount = pl.trackCount > 0
              ? pl.trackCount
              : (_allTrackIds.isNotEmpty ? _allTrackIds.length : _tracks.length);
          if (pl.coverUrl.isNotEmpty) _coverUrl = pl.coverUrl;
          if (pl.description.isNotEmpty) _playlistDesc = pl.description;
          _isLoading = false;
        });
        _checkAndAutoFillViewport();
        return;
      }
      final fetched = await OnlineMusicService.fetchToplistTracks(targetKey);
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

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    final displayTracks = _searchFilter.trim().isEmpty
        ? _tracks
        : _tracks.where((t) {
            final q = _searchFilter.trim().toLowerCase();
            return t.title.toLowerCase().contains(q) || t.artist.toLowerCase().contains(q) || t.album.toLowerCase().contains(q);
          }).toList();

    String backLabel = '返回巅峰榜单';
    if (_isPlaylist) {
      if (_backView == 'scenarios') {
        backLabel = '返回场景歌单';
      } else if (_backView == 'search') {
        backLabel = '返回搜索';
      } else if (_backView == 'imported') {
        backLabel = '返回导入与自建歌单';
      } else {
        backLabel = '返回歌单广场';
      }
    }

    final totalDisplay = _totalCount > 0 ? _totalCount : _tracks.length;

    return Material(
      color: Colors.transparent,
      child: DesktopSongTableView(
        scrollController: _scrollController,
        padding: const EdgeInsets.fromLTRB(32, 20, 32, 128),
        tracks: displayTracks,
        isToplistRank: !_isPlaylist,
        onIndexTap: (idx) {
          player.playPlaylist(displayTracks, startIndex: idx);
        },
        emptyMessage: _isLoading
            ? (_isPlaylist ? '正在加载曲目...' : '正在加载榜单全量歌曲...')
            : (_isPlaylist ? '未找到相关歌曲' : '未找到相关榜单曲目'),
        headerSlivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 顶部返回按钮与层级导航
                InkWell(
                  onTap: () => widget.onNavigate(_backView),
                  borderRadius: BorderRadius.circular(20),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SoftButton(
                          icon: Icons.arrow_back_rounded,
                          isCircle: true,
                          onTap: () => widget.onNavigate(_backView),
                        ),
                        const SizedBox(width: 12),
                        Text(backLabel, style: TextStyle(color: theme.textSecondary, fontSize: 14, fontWeight: FontWeight.w500)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 18),

                // 榜单/歌单 Header Banner
                SoftCard(
                  padding: const EdgeInsets.all(24),
                  borderRadius: MellowRadii.borderR24,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Container(
                        width: 156,
                        height: 156,
                        decoration: BoxDecoration(
                          gradient: _coverUrl.isEmpty && _gradient != null
                              ? LinearGradient(
                                  colors: _gradient!,
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                )
                              : null,
                          borderRadius: MellowRadii.borderR20,
                          boxShadow: [
                            BoxShadow(
                              color: (_gradient != null ? _gradient![0] : theme.accentColor).withValues(alpha: 0.35),
                              blurRadius: 18,
                              offset: const Offset(0, 8),
                            ),
                          ],
                        ),
                        child: ClipRRect(
                          borderRadius: MellowRadii.borderR20,
                          child: _coverUrl.isNotEmpty
                              ? MellowImage(
                                  url: _coverUrl,
                                  width: 156,
                                  height: 156,
                                  fit: BoxFit.cover,
                                )
                              : Stack(
                                  children: [
                                    Positioned(
                                      right: -10,
                                      bottom: -10,
                                      child: Icon(_iconData ?? Icons.leaderboard_rounded, size: 84, color: Colors.white.withValues(alpha: 0.18)),
                                    ),
                                    Center(
                                      child: Column(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          Icon(_iconData ?? Icons.leaderboard_rounded, size: 40, color: Colors.white),
                                          const SizedBox(height: 6),
                                          Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 8),
                                            child: Text(
                                              _chartTitle,
                                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 16),
                                              textAlign: TextAlign.center,
                                              maxLines: 2,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                        ),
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
                                    color: theme.accentColor.withValues(alpha: 0.14),
                                    borderRadius: MellowRadii.borderPill,
                                  ),
                                  child: Text(
                                    _isPlaylist ? '场景精选歌单' : '官方权威排行榜',
                                    style: TextStyle(color: theme.accentColor, fontSize: 11, fontWeight: FontWeight.bold),
                                  ),
                                ),
                                Text(
                                  _updateFreq,
                                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Text(
                              _chartTitle,
                              style: TextStyle(
                                fontSize: 26,
                                fontWeight: FontWeight.w900,
                                color: theme.textPrimary,
                                letterSpacing: -0.5,
                              ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _playlistDesc.isNotEmpty
                                  ? _playlistDesc
                                  : '权威大数据实时聚合，收录全量 $totalDisplay 首精选好歌 · 每日同步刷新',
                              style: TextStyle(fontSize: 13, color: theme.textSecondary),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 18),
                            Wrap(
                              spacing: 12,
                              runSpacing: 10,
                              children: [
                                SoftButton(
                                  label: '播放全部 ($totalDisplay首)',
                                  icon: Icons.play_arrow_rounded,
                                  isActive: true,
                                  isPill: true,
                                  padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                                  onTap: () {
                                    if (_tracks.isNotEmpty) {
                                      player.playPlaylist(_tracks, startIndex: 0);
                                      if (_hasMoreTracks) {
                                        _loadAllRemainingTracksToPlayer(player);
                                      }
                                    }
                                  },
                                ),
                                SoftButton(
                                  label: '添加到播放列表',
                                  icon: Icons.playlist_add_rounded,
                                  isPill: true,
                                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                                  onTap: () {
                                    if (_tracks.isNotEmpty) {
                                      player.appendPlaylist(_tracks);
                                      if (_hasMoreTracks) {
                                        _loadAllRemainingTracksToPlayer(player);
                                      }
                                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                        SnackBar(
                                          content: Text('已添加 $_totalCount 首歌单曲目到播放列表'),
                                          behavior: SnackBarBehavior.floating,
                                          margin: mellowDialogSafeMargin(context),
                                          duration: const Duration(seconds: 2),
                                        ),
                                      );
                                    }
                                  },
                                ),
                                if (_isPlaylist)
                                  SoftButton(
                                    label: '收藏到我的歌单',
                                    icon: Icons.bookmark_add_rounded,
                                    isPill: true,
                                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                                    onTap: () {
                                      final targetId = _chartId.isNotEmpty ? _chartId : _chartTitle;
                                      player.addImportedPlaylist(
                                        ImportedPlaylist(
                                          id: targetId,
                                          title: _chartTitle,
                                          coverUrl: _coverUrl,
                                          description: _playlistDesc,
                                          trackCount: totalDisplay,
                                          tracks: List.of(_tracks),
                                          allTrackIds: List.of(_allTrackIds),
                                        ),
                                      );
                                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                                        SnackBar(
                                          content: Text('已将「$_chartTitle」(共 $totalDisplay 首) 完整收藏至资料库！'),
                                          behavior: SnackBarBehavior.floating,
                                          margin: mellowDialogSafeMargin(context),
                                          duration: const Duration(seconds: 2),
                                        ),
                                      );
                                    },
                                  ),
                                if (_isLoading)
                                  const Padding(
                                    padding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                                    child: SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(strokeWidth: 2),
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

                // 歌曲列表区域与即时搜索筛选（Wrap/Expanded 适配极窄小窗）
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        _searchFilter.isEmpty
                            ? (_isPlaylist ? '歌曲列表 (已呈现 ${_tracks.length} 首 · 共 $totalDisplay 首)' : '榜单歌曲列表 (${displayTracks.length})')
                            : '筛选结果 (${displayTracks.length})',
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
                        controller: _searchController,
                        onChanged: (val) => setState(() => _searchFilter = val),
                        style: TextStyle(fontSize: 12, color: theme.textPrimary),
                        decoration: InputDecoration(
                          hintText: _isPlaylist ? '在列表中筛选歌曲/歌手...' : '在榜单内筛选歌曲/歌手...',
                          hintStyle: TextStyle(fontSize: 12, color: theme.textMuted),
                          prefixIcon: Icon(Icons.search_rounded, size: 16, color: theme.textMuted),
                          suffixIcon: _searchFilter.isNotEmpty
                              ? IconButton(
                                  icon: Icon(Icons.close_rounded, size: 14, color: theme.textMuted),
                                  tooltip: '清空筛选',
                                  onPressed: () {
                                    _searchController.clear();
                                    setState(() => _searchFilter = '');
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
          if (_isLoadingMore)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '正在懒加载更多曲目... (已呈现 ${_tracks.length} / $totalDisplay 首)',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (!_isLoadingMore && _tracks.isNotEmpty && _hasMoreTracks)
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
                        '已加载 ${_tracks.length} 首 · 还有 ${_allTrackIds.length - _loadedIdOffset} 首待加载',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                      SoftButton(
                        label: '立即加载全部',
                        icon: Icons.download_rounded,
                        isPill: true,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                        onTap: _loadAllRemainingTracks,
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (_tracks.isNotEmpty && !_hasMoreTracks)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Center(
                  child: Text(
                    _tracks.length >= totalDisplay
                        ? '已加载全部 $totalDisplay 首曲目'
                        : '已加载全部 ${_tracks.length} 首可播曲目（共 $totalDisplay 首）',
                    style: TextStyle(fontSize: 12, color: theme.textMuted),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
