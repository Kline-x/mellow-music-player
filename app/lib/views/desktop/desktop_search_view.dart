import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../design_system/tokens.dart';
import '../../design_system/theme_provider.dart';
import '../../design_system/soft_card.dart';
import '../../design_system/soft_button.dart';
import '../../design_system/recessed_well.dart';
import '../../design_system/mellow_image.dart';
import '../../core/audio/audio_player_service.dart';
import '../../core/audio/track_model.dart';
import '../../core/sources/online_music_service.dart';
import '../../core/storage/storage_service.dart';
import '../common/modals.dart';
import 'pages/desktop_song_table_view.dart';

/// 桌面端独立全屏搜索主视图 (DesktopSearchView)
/// 使用 ListView.builder (SliverChildBuilderDelegate) 对单曲结果实行惰性虚拟化渲染
class DesktopSearchView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  final String? initialQuery;

  const DesktopSearchView({
    super.key,
    required this.onNavigate,
    this.initialQuery,
  });

  @override
  State<DesktopSearchView> createState() => _DesktopSearchViewState();
}

class _DesktopSearchViewState extends State<DesktopSearchView> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();

  String _currentQuery = '';
  bool _isLoading = false;
  List<Track> _searchResults = [];
  List<ImportedPlaylist> _playlistResults = [];
  List<ArtistProfile> _artistResults = [];
  bool _isLoadingPlaylists = false;
  bool _isLoadingArtists = false;
  int _songPage = 1;
  bool _isLoadingMoreSongs = false;
  bool _hasMoreSongs = true;
  String _activeCategory = 'songs'; // 'songs', 'playlists', 'artists'
  List<String> _history = [];
  int _searchSessionToken = 0;

  // 搜索即时联想状态
  List<Track> _suggestedTracks = [];
  bool _isLoadingSuggestions = false;
  bool _showSuggestions = false;
  Timer? _debounceTimer;
  int _suggestSessionToken = 0;

  final List<Map<String, String>> _hotSearches = [
    {'title': '周杰伦', 'badge': 'HOT 1'},
    {'title': '结婚', 'badge': '场景 2'},
    {'title': '国庆', 'badge': '场景 3'},
    {'title': '新年', 'badge': '场景 4'},
    {'title': '告五人', 'badge': '5'},
    {'title': '布拉格广场', 'badge': '6'},
    {'title': '陈奕迅', 'badge': '7'},
    {'title': '林俊杰', 'badge': '8'},
    {'title': '晴天', 'badge': '9'},
    {'title': '纯音白噪', 'badge': '10'},
  ];

  @override
  void initState() {
    super.initState();
    _loadHistory();
    _scrollController.addListener(_onScroll);
    if (widget.initialQuery != null && widget.initialQuery!.trim().isNotEmpty) {
      _searchController.text = widget.initialQuery!.trim();
      _executeSearch(widget.initialQuery!.trim());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && (widget.initialQuery == null || widget.initialQuery!.trim().isEmpty)) {
        _focusNode.requestFocus();
      }
    });
  }

  void _onScroll() {
    if (_scrollController.hasClients &&
        _scrollController.position.pixels >=
            _scrollController.position.maxScrollExtent - 280) {
      if (!_isLoadingMoreSongs &&
          _hasMoreSongs &&
          _activeCategory == 'songs' &&
          !_isLoading &&
          _searchResults.isNotEmpty) {
        _loadMoreSongs();
      }
    }
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    _focusNode.unfocus();
    _focusNode.dispose();
    super.dispose();
  }

  void _loadHistory() {
    setState(() {
      _history = StorageService.instance.getSearchHistory();
    });
  }

  Future<void> _executeSearch(String query) async {
    _debounceTimer?.cancel();
    _suggestSessionToken++;
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) {
      if (_showSuggestions || _isLoadingSuggestions) {
        setState(() {
          _showSuggestions = false;
          _isLoadingSuggestions = false;
        });
      }
      return;
    }

    // 搜索提交后释放输入框焦点，便于用户直接使用空格/方向键控播
    if (_focusNode.hasFocus) {
      _focusNode.unfocus();
    }

    final token = ++_searchSessionToken;

    setState(() {
      _showSuggestions = false;
      _isLoadingSuggestions = false;
      _suggestedTracks = [];
      _isLoading = true;
      _currentQuery = cleanQuery;
      _songPage = 1;
      _hasMoreSongs = true;
      _playlistResults = [];
      _artistResults = [];
    });

    await StorageService.instance.addSearchHistory(cleanQuery);
    if (!mounted || token != _searchSessionToken) return;
    _loadHistory();

    try {
      final tracksFuture =
          OnlineMusicService.searchOnlineTracks(cleanQuery, page: 1, limit: 35);
      final playlistsFuture =
          OnlineMusicService.searchOnlinePlaylists(cleanQuery, limit: 20);
      final artistsFuture =
          OnlineMusicService.searchOnlineArtists(cleanQuery, limit: 20);

      final res =
          await Future.wait([tracksFuture, playlistsFuture, artistsFuture]);

      if (mounted && token == _searchSessionToken) {
        setState(() {
          _isLoading = false;
          _searchResults = res[0] as List<Track>;
          _playlistResults = res[1] as List<ImportedPlaylist>;
          _artistResults = res[2] as List<ArtistProfile>;
        });
      }
    } catch (e) {
      debugPrint('[DesktopSearchView] 搜索网络异常: $e');
      if (mounted && token == _searchSessionToken) {
        setState(() {
          _isLoading = false;
          _hasMoreSongs = false;
        });
      }
    }
  }

  Future<void> _loadMoreSongs() async {
    if (_isLoadingMoreSongs || !_hasMoreSongs || _currentQuery.isEmpty) return;
    final token = _searchSessionToken;
    setState(() => _isLoadingMoreSongs = true);

    try {
      final nextPage = _songPage + 1;
      final more = await OnlineMusicService.searchOnlineTracks(_currentQuery,
          page: nextPage, limit: 30);
      if (mounted && token == _searchSessionToken) {
        setState(() {
          _isLoadingMoreSongs = false;
          _songPage = nextPage;
          if (more.isEmpty) {
            _hasMoreSongs = false;
          } else {
            _searchResults = OnlineMusicService.dedupeByTitleArtist(
                [..._searchResults, ...more]);
          }
        });
      }
    } catch (_) {
      if (mounted && token == _searchSessionToken) {
        setState(() => _isLoadingMoreSongs = false);
      }
    }
  }

  Future<void> _fetchPlaylistsOnly(String query) async {
    setState(() => _isLoadingPlaylists = true);
    try {
      final res =
          await OnlineMusicService.searchOnlinePlaylists(query, limit: 20);
      if (mounted) {
        setState(() {
          _isLoadingPlaylists = false;
          _playlistResults = res;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingPlaylists = false);
    }
  }

  Future<void> _fetchArtistsOnly(String query) async {
    setState(() => _isLoadingArtists = true);
    try {
      final res =
          await OnlineMusicService.searchOnlineArtists(query, limit: 20);
      if (mounted) {
        setState(() {
          _isLoadingArtists = false;
          _artistResults = res;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingArtists = false);
    }
  }

  void _clearSearch() {
    _debounceTimer?.cancel();
    _searchSessionToken++;
    _suggestSessionToken++;
    _searchController.clear();
    setState(() {
      _currentQuery = '';
      _searchResults = [];
      _playlistResults = [];
      _artistResults = [];
      _suggestedTracks = [];
      _showSuggestions = false;
      _isLoadingSuggestions = false;
      _isLoading = false;
    });
    _focusNode.requestFocus();
  }

  void _onQueryChanged(String text) {
    _debounceTimer?.cancel();
    final query = text.trim();
    if (query.isEmpty) {
      _suggestSessionToken++;
      setState(() {
        _suggestedTracks = [];
        _isLoadingSuggestions = false;
        _showSuggestions = false;
      });
      return;
    }

    final lower = query.toLowerCase();
    final localMatches = getAllKnownTracks().where((t) {
      return t.title.toLowerCase().contains(lower) ||
          t.artist.toLowerCase().contains(lower) ||
          t.album.toLowerCase().contains(lower);
    }).take(6).toList();

    setState(() {
      _showSuggestions = true;
      _isLoadingSuggestions = true;
      if (localMatches.isNotEmpty) {
        _suggestedTracks = localMatches;
      }
    });

    final token = ++_suggestSessionToken;
    _debounceTimer = Timer(const Duration(milliseconds: 250), () async {
      try {
        final onlineResults =
            await OnlineMusicService.searchOnlineTracks(query, limit: 6);
        if (!mounted || token != _suggestSessionToken) return;

        final merged = <Track>[];
        final seen = <String>{};
        for (final t in [...onlineResults, ...localMatches]) {
          final key =
              '${t.title.trim().toLowerCase()}_${t.artist.trim().toLowerCase()}';
          if (seen.add(key)) {
            merged.add(t);
            if (merged.length >= 6) break;
          }
        }

        setState(() {
          _suggestedTracks = merged;
          _isLoadingSuggestions = false;
        });
      } catch (_) {
        if (mounted && token == _suggestSessionToken) {
          setState(() {
            _isLoadingSuggestions = false;
          });
        }
      }
    });
  }

  void _appendSearchResultsToQueue(
      BuildContext context, AudioPlayerService player) {
    final existingIds = player.playlist.map((t) => t.id).toSet();
    final newTracks =
        _searchResults.where((t) => !existingIds.contains(t.id)).toList();
    if (newTracks.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('搜索结果中的歌曲已在当前播放队列中'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    player.appendPlaylist(newTracks);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已将 ${newTracks.length} 首歌曲加入播放队列'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    final hasResults = _searchResults.isNotEmpty ||
        _playlistResults.isNotEmpty ||
        _artistResults.isNotEmpty;

    return Scrollbar(
      controller: _scrollController,
      thumbVisibility: false,
      child: CustomScrollView(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(32, 24, 32, 0),
            sliver: SliverToBoxAdapter(
              child: _buildSearchHeaderAndInput(theme, player, isDark),
            ),
          ),
          if (_isLoading)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
              sliver: SliverToBoxAdapter(
                child: _buildLoadingState(theme),
              ),
            )
          else if (_currentQuery.isNotEmpty && hasResults) ...[
            if (_activeCategory == 'songs') ...[
              if (_searchResults.isEmpty)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                  sliver: SliverToBoxAdapter(
                    child: _buildEmptySongsCategory(theme),
                  ),
                )
              else ...[
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  sliver: SliverToBoxAdapter(
                    child: _buildSongsTableHeaderSection(theme, player, isDark),
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  sliver: SliverList.builder(
                    itemCount: _searchResults.length,
                    itemBuilder: (context, songIndex) {
                      final track = _searchResults[songIndex];
                      return RepaintBoundary(
                        child: _buildSongRow(
                            context, theme, player, track, songIndex),
                      );
                    },
                  ),
                ),
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                  sliver: SliverToBoxAdapter(
                    child: _buildSongsFooterSection(theme),
                  ),
                ),
              ],
            ] else if (_activeCategory == 'playlists') ...[
              ..._buildPlaylistsResultsSlivers(theme),
            ] else if (_activeCategory == 'artists') ...[
              ..._buildArtistsResultsSlivers(theme),
            ],
          ] else if (_currentQuery.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
              sliver: SliverToBoxAdapter(
                child: _buildEmptyResultsView(theme),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
              sliver: SliverToBoxAdapter(
                child: _buildPreSearchView(theme),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSearchHeaderAndInput(
      ThemeProvider theme, AudioPlayerService player, bool isDark) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 1. 顶部大标题与分类胶囊 (使用 Wrap 防止窄视口溢出)
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 16,
          runSpacing: 12,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '全网音乐搜索',
                  style: TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.bold,
                    color: theme.textPrimary,
                    letterSpacing: -0.5,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '聚合主流高保真流媒体音轨 · 原声即点即播',
                  style: TextStyle(fontSize: 13, color: theme.textMuted),
                ),
              ],
            ),
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.05)
                    : Colors.black.withValues(alpha: 0.04),
                borderRadius: MellowRadii.borderPill,
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.08)
                      : Colors.black.withValues(alpha: 0.04),
                  width: 0.5,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildCategoryTab('songs', '单曲', Icons.music_note_rounded),
                  _buildCategoryTab(
                      'playlists', '歌单', Icons.queue_music_rounded),
                  _buildCategoryTab('artists', '歌手', Icons.person_rounded),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),

        // 2. 核心大输入框 (Neumorphic Soft Well)
        RecessedWell(
          borderRadius: MellowRadii.borderR24,
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 6),
          child: Row(
            children: [
              Icon(Icons.search_rounded, size: 22, color: theme.accentColor),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _searchController,
                  focusNode: _focusNode,
                  autofocus: widget.initialQuery == null,
                  keyboardType: TextInputType.text,
                  enableInteractiveSelection: true,
                  style: TextStyle(
                    fontSize: 15,
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w500,
                  ),
                  decoration: InputDecoration(
                    hintText: '输入歌曲名、歌手、专辑 (例如：布拉格广场、周杰伦、海阔天空)...',
                    hintStyle: TextStyle(fontSize: 14, color: theme.textMuted),
                    border: InputBorder.none,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  onChanged: _onQueryChanged,
                  onSubmitted: _executeSearch,
                  textInputAction: TextInputAction.search,
                ),
              ),
              if (_searchController.text.isNotEmpty)
                IconButton(
                  icon: Icon(Icons.clear_rounded,
                      size: 18, color: theme.textMuted),
                  splashRadius: 18,
                  onPressed: _clearSearch,
                ),
              const SizedBox(width: 8),
              SoftButton(
                label: '搜索',
                icon: Icons.arrow_forward_rounded,
                isActive: true,
                isPill: true,
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                onTap: () => _executeSearch(_searchController.text),
              ),
            ],
          ),
        ),

        // 实时歌曲联想提示
        if (_showSuggestions &&
            (_suggestedTracks.isNotEmpty || _isLoadingSuggestions)) ...[
          const SizedBox(height: 12),
          _buildSearchSuggestions(theme, player),
        ],
        const SizedBox(height: 20),
      ],
    );
  }

  Widget _buildSongsTableHeaderSection(
      ThemeProvider theme, AudioPlayerService player, bool isDark) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final showAlbum = constraints.maxWidth >= 740;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 16,
              runSpacing: 10,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        '搜索「$_currentQuery」',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: theme.accentColor.withValues(alpha: 0.15),
                        borderRadius: MellowRadii.borderPill,
                      ),
                      child: Text(
                        '${_searchResults.length} 首高保真单曲',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: theme.accentColor,
                        ),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    SoftButton(
                      label: '播放全部',
                      icon: Icons.play_arrow_rounded,
                      isActive: true,
                      isPill: true,
                      onTap: () {
                        if (_searchResults.isNotEmpty) {
                          player.playPlaylist(_searchResults, startIndex: 0);
                        }
                      },
                    ),
                    SoftButton(
                      label: '加入待播队列',
                      icon: Icons.queue_music_rounded,
                      isPill: true,
                      onTap: () => _appendSearchResultsToQueue(context, player),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 18),

            // 结果列表表头（严格与数据行宽度一一对齐：36 + 58 + 标题 + 歌手 + [专辑] + 56 + 96）
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  SizedBox(
                    width: 36,
                    child: Text('#',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.textMuted)),
                  ),
                  const SizedBox(width: 58), // 对齐 44 封面 + 14 间距
                  Expanded(
                    flex: showAlbum ? 4 : 6,
                    child: Text('歌曲标题',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.textMuted)),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: showAlbum ? 3 : 4,
                    child: Text('歌手',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.textMuted)),
                  ),
                  if (showAlbum) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      flex: 3,
                      child: Text('专辑',
                          style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: theme.textMuted)),
                    ),
                  ],
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 56,
                    child: Text('时长',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.textMuted)),
                  ),
                  const SizedBox(width: 128), // 对齐操作按钮区
                ],
              ),
            ),
            Divider(
              height: 1,
              thickness: 0.5,
              color: isDark
                  ? Colors.white.withValues(alpha: 0.05)
                  : Colors.black.withValues(alpha: 0.04),
            ),
            const SizedBox(height: 8),
          ],
        );
      },
    );
  }

  Widget _buildSongRow(
    BuildContext context,
    ThemeProvider theme,
    AudioPlayerService player,
    Track track,
    int index,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final showAlbum = constraints.maxWidth >= 740;
        final showBadges = constraints.maxWidth >= 560;

        return Selector<AudioPlayerService, (bool, bool)>(
          selector: (_, p) => (
            p.currentTrack?.id == track.id && p.isPlaying,
            p.isFavorite(track.id),
          ),
          builder: (context, rowState, _) {
            final isPlayingCurrent = rowState.$1;
            final isFav = rowState.$2;
            final isPreview = mellowIsPreviewTrack(track);

            return Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onSecondaryTapDown: (details) async {
                  final overlay = Overlay.of(context).context.findRenderObject()
                      as RenderBox?;
                  if (overlay == null) return;
                  final selected = await showMenu<String>(
                    context: context,
                    color: theme.cardColor,
                    shape: RoundedRectangleBorder(
                        borderRadius: MellowRadii.borderR12),
                    position: RelativeRect.fromRect(
                      Rect.fromLTWH(details.globalPosition.dx,
                          details.globalPosition.dy, 0, 0),
                      Offset.zero & overlay.size,
                    ),
                    items: buildDesktopTrackMenuItems(
                      theme: theme,
                      isFavorite: isFav,
                    ),
                  );
                  if (selected != null && context.mounted) {
                    if (_focusNode.hasFocus) _focusNode.unfocus();
                    handleDesktopTrackMenuAction(
                      context,
                      action: selected,
                      player: player,
                      track: track,
                    );
                  }
                },
                child: SoftCard(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  borderRadius: MellowRadii.borderR12,
                  onTap: () {
                    if (_focusNode.hasFocus) _focusNode.unfocus();
                    player.playTrack(track);
                  },
                  child: Row(
                    children: [
                      // 序号 (36px)
                      SizedBox(
                        width: 36,
                        child: isPlayingCurrent
                            ? Icon(Icons.volume_up_rounded,
                                size: 16, color: theme.accentColor)
                            : Text(
                                (index + 1).toString().padLeft(2, '0'),
                                style: TextStyle(
                                  fontSize: 12,
                                  color: theme.textMuted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                      ),
                      // 封面 (44px + 14px = 58px)
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: MellowImage(
                          url: track.coverUrl,
                          width: 44,
                          height: 44,
                        ),
                      ),
                      const SizedBox(width: 14),
                      // 标题与徽章（窄视口自动收起冗余徽章且严格不溢出，试听徽标始终清晰可见）
                      Expanded(
                        flex: showAlbum ? 4 : 6,
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                track.title,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: isPlayingCurrent
                                      ? theme.accentColor
                                      : theme.textPrimary,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (isPreview) ...[
                              const SizedBox(width: 6),
                              const MellowPreviewBadge(),
                            ],
                            if (showBadges) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 1),
                                decoration: BoxDecoration(
                                  border: Border.all(
                                    color:
                                        theme.accentColor.withValues(alpha: 0.5),
                                    width: 0.8,
                                  ),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  track.source.contains('flac') ? 'SQ' : 'HQ',
                                  style: TextStyle(
                                    fontSize: 9,
                                    fontWeight: FontWeight.bold,
                                    color: theme.accentColor,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 1),
                                decoration: BoxDecoration(
                                  color:
                                      theme.accentColor.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  AudioPlayerService.formatSourceDisplayName(
                                      track.source),
                                  style: TextStyle(
                                    fontSize: 8.5,
                                    color: theme.accentColor,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      // 歌手
                      Expanded(
                        flex: showAlbum ? 3 : 4,
                        child: Text(
                          track.artist,
                          style: TextStyle(
                              fontSize: 13, color: theme.textSecondary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      // 专辑
                      if (showAlbum) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          flex: 3,
                          child: Text(
                            track.album,
                            style: TextStyle(
                                fontSize: 12.5, color: theme.textMuted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                      const SizedBox(width: 8),
                      // 时长 (56px)
                      SizedBox(
                        width: 56,
                        child: Text(
                          '${track.duration.inMinutes.remainder(60).toString().padLeft(2, '0')}:${track.duration.inSeconds.remainder(60).toString().padLeft(2, '0')}',
                          style:
                              TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ),
                      // 操作按钮群 (固定 128px，严格对齐表头)
                      SizedBox(
                        width: 128,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            Tooltip(
                              message: '下一首播放',
                              child: GestureDetector(
                                onTap: () => desktopInsertTrackAsPlayNext(
                                    context, player, track),
                                child: Icon(Icons.playlist_play_rounded,
                                    size: 20, color: theme.textMuted),
                              ),
                            ),
                            const SizedBox(width: 10),
                            GestureDetector(
                              onTap: () =>
                                  player.toggleFavorite(track.id, track),
                              child: Icon(
                                isFav
                                    ? Icons.favorite_rounded
                                    : Icons.favorite_border_rounded,
                                size: 18,
                                color: isFav
                                    ? const Color(0xFFEF4444)
                                    : theme.textMuted,
                              ),
                            ),
                            const SizedBox(width: 10),
                            GestureDetector(
                              onTap: () {
                                showDialog(
                                  context: context,
                                  builder: (_) =>
                                      AddToPlaylistModal(track: track),
                                );
                              },
                              child: Icon(Icons.playlist_add_rounded,
                                  size: 20, color: theme.textMuted),
                            ),
                            const SizedBox(width: 10),
                            GestureDetector(
                              onTap: () => player.playTrack(track),
                              child: Container(
                                padding: const EdgeInsets.all(5),
                                decoration: BoxDecoration(
                                  color:
                                      theme.accentColor.withValues(alpha: 0.15),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  isPlayingCurrent
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  size: 16,
                                  color: theme.accentColor,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildSongsFooterSection(ThemeProvider theme) {
    if (_hasMoreSongs && _searchResults.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 20),
        child: Center(
          child: SoftButton(
            label: _isLoadingMoreSongs
                ? '正在拉取更多高品质单曲...'
                : '加载更多歌曲 (已呈现 ${_searchResults.length} 首)',
            icon: _isLoadingMoreSongs
                ? Icons.hourglass_top_rounded
                : Icons.expand_more_rounded,
            isPill: true,
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
            onTap: _isLoadingMoreSongs ? null : _loadMoreSongs,
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Center(
        child: Text(
          '已为您呈现全部 ${_searchResults.length} 首相关高保真单曲',
          style: TextStyle(fontSize: 12, color: theme.textMuted),
        ),
      ),
    );
  }

  Widget _buildEmptySongsCategory(ThemeProvider theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 40),
        child: Column(
          children: [
            Icon(Icons.music_off_rounded, size: 48, color: theme.textMuted),
            const SizedBox(height: 12),
            Text('未找到相关单曲，请尝试其它关键词',
                style: TextStyle(color: theme.textMuted, fontSize: 13)),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchSuggestions(
      ThemeProvider theme, AudioPlayerService player) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      child: SoftCard(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        borderRadius: MellowRadii.borderR20,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome_rounded,
                    size: 16, color: theme.accentColor),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '为你联想相关歌曲 (输入即搜 · 即点即播)',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                      color: theme.accentColor,
                      letterSpacing: 0.5,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_isLoadingSuggestions) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: theme.accentColor),
                  ),
                ],
                const Spacer(),
                GestureDetector(
                  onTap: () => setState(() => _showSuggestions = false),
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(Icons.close_rounded,
                        size: 16, color: theme.textMuted),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ..._suggestedTracks
                .map((track) => _buildSuggestionItem(theme, player, track)),
            const Divider(height: 14),
            InkWell(
              onTap: () => _executeSearch(_searchController.text),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                child: Row(
                  children: [
                    Icon(Icons.search_rounded,
                        size: 15, color: theme.textMuted),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '按回车查看「${_searchController.text.trim()}」的全部搜索结果',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: theme.accentColor.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text('Enter ↵',
                          style: TextStyle(
                              fontSize: 10,
                              color: theme.accentColor,
                              fontWeight: FontWeight.bold)),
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

  Widget _buildSuggestionItem(
      ThemeProvider theme, AudioPlayerService player, Track track) {
    final query = _searchController.text.trim();
    return InkWell(
      onTap: () {
        _searchController.text = track.title;
        _searchController.selection =
            TextSelection.fromPosition(TextPosition(offset: track.title.length));
        _executeSearch(track.title);
      },
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: MellowImage(
                url: track.coverUrl,
                width: 38,
                height: 38,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _buildHighlightedText(
                      track.title, query, theme.textPrimary, theme.accentColor),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          track.artist,
                          style:
                              TextStyle(fontSize: 11.5, color: theme.textMuted),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (track.source.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            track.source.contains('flac') ? 'FLAC' : 'HQ',
                            style: TextStyle(
                                fontSize: 9,
                                color: theme.accentColor,
                                fontWeight: FontWeight.bold),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            Tooltip(
              message: '即点即播',
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  onTap: () {
                    _debounceTimer?.cancel();
                    _suggestSessionToken++;
                    if (_focusNode.hasFocus) _focusNode.unfocus();
                    setState(() {
                      _showSuggestions = false;
                      _isLoadingSuggestions = false;
                    });
                    player.playTrack(track);
                  },
                  borderRadius: BorderRadius.circular(20),
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: theme.accentColor.withValues(alpha: 0.12),
                    ),
                    child: Icon(Icons.play_arrow_rounded,
                        size: 20, color: theme.accentColor),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHighlightedText(
      String text, String query, Color normalColor, Color highlightColor) {
    if (query.isEmpty) {
      return Text(text,
          style: TextStyle(
              fontSize: 13.5, fontWeight: FontWeight.w600, color: normalColor),
          maxLines: 1,
          overflow: TextOverflow.ellipsis);
    }
    final lowerText = text.toLowerCase();
    final lowerQuery = query.toLowerCase();
    final index = lowerText.indexOf(lowerQuery);
    if (index == -1) {
      return Text(text,
          style: TextStyle(
              fontSize: 13.5, fontWeight: FontWeight.w600, color: normalColor),
          maxLines: 1,
          overflow: TextOverflow.ellipsis);
    }

    final before = text.substring(0, index);
    final match = text.substring(index, index + query.length);
    final after = text.substring(index + query.length);

    return RichText(
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        style: TextStyle(
            fontSize: 13.5, fontWeight: FontWeight.w600, color: normalColor),
        children: [
          TextSpan(text: before),
          TextSpan(
              text: match,
              style: TextStyle(
                  color: highlightColor, fontWeight: FontWeight.w900)),
          TextSpan(text: after),
        ],
      ),
    );
  }

  Widget _buildCategoryTab(String id, String label, IconData icon) {
    final theme = context.watch<ThemeProvider>();
    final isSelected = _activeCategory == id;

    return GestureDetector(
      onTap: () {
        setState(() => _activeCategory = id);
        if (_currentQuery.isNotEmpty) {
          if (id == 'playlists' &&
              _playlistResults.isEmpty &&
              !_isLoadingPlaylists) {
            _fetchPlaylistsOnly(_currentQuery);
          } else if (id == 'artists' &&
              _artistResults.isEmpty &&
              !_isLoadingArtists) {
            _fetchArtistsOnly(_currentQuery);
          }
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected ? theme.accentColor : Colors.transparent,
          borderRadius: MellowRadii.borderPill,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 14,
              color: isSelected ? Colors.white : theme.textSecondary,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                color: isSelected ? Colors.white : theme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLoadingState(ThemeProvider theme) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 80),
      alignment: Alignment.center,
      child: Column(
        children: [
          CircularProgressIndicator(
            strokeWidth: 3,
            valueColor: AlwaysStoppedAnimation<Color>(theme.accentColor),
          ),
          const SizedBox(height: 18),
          Text(
            '正在全网跨音源检索「$_currentQuery」高保真音轨...',
            style: TextStyle(
                fontSize: 14,
                color: theme.textSecondary,
                fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          Text(
            '支持自动换源、原声流媒体解析与 LRC 动态歌词联动',
            style: TextStyle(fontSize: 12, color: theme.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyResultsView(ThemeProvider theme) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 60),
      alignment: Alignment.center,
      child: Column(
        children: [
          Icon(Icons.search_off_rounded,
              size: 56, color: theme.textMuted.withValues(alpha: 0.6)),
          const SizedBox(height: 16),
          Text(
            '未找到与「$_currentQuery」相关的曲目',
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: theme.textPrimary),
          ),
          const SizedBox(height: 8),
          Text(
            '请检查输入拼写，或尝试使用更简短的关键词、歌手名重新检索',
            style: TextStyle(fontSize: 13, color: theme.textMuted),
          ),
        ],
      ),
    );
  }

  Widget _buildPreSearchView(ThemeProvider theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_history.isNotEmpty) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(Icons.history_rounded,
                      size: 18, color: theme.accentColor),
                  const SizedBox(width: 8),
                  Text(
                    '历史搜索',
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary),
                  ),
                ],
              ),
              GestureDetector(
                onTap: () async {
                  await StorageService.instance.clearSearchHistory();
                  _loadHistory();
                },
                child: Text(
                  '清空历史',
                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: _history.map((keyword) {
              return SoftCard(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                borderRadius: MellowRadii.borderPill,
                onTap: () {
                  _searchController.text = keyword;
                  _executeSearch(keyword);
                },
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      keyword,
                      style:
                          TextStyle(fontSize: 12.5, color: theme.textPrimary),
                    ),
                    const SizedBox(width: 6),
                    GestureDetector(
                      onTap: () async {
                        await StorageService.instance
                            .removeSearchHistory(keyword);
                        _loadHistory();
                      },
                      child: Icon(Icons.close_rounded,
                          size: 14, color: theme.textMuted),
                    ),
                  ],
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 32),
        ],
        Row(
          children: [
            const Icon(Icons.local_fire_department_rounded,
                size: 18, color: Color(0xFFFF5252)),
            const SizedBox(width: 8),
            Text(
              '热门搜索 · 流行探索',
              style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: _hotSearches.map((item) {
            final title = item['title']!;
            final badge = item['badge']!;
            final isTop = badge.startsWith('HOT');

            return SoftCard(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              borderRadius: MellowRadii.borderPill,
              onTap: () {
                _searchController.text = title;
                _executeSearch(title);
              },
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 6, vertical: 1.5),
                    margin: const EdgeInsets.only(right: 6),
                    decoration: BoxDecoration(
                      color: isTop
                          ? const Color(0xFFFF5252).withValues(alpha: 0.15)
                          : theme.borderColor.withValues(alpha: 0.3),
                      borderRadius: MellowRadii.borderPill,
                    ),
                    child: Text(
                      badge,
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.bold,
                        color:
                            isTop ? const Color(0xFFFF5252) : theme.textMuted,
                      ),
                    ),
                  ),
                  Text(
                    title,
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight:
                            isTop ? FontWeight.w600 : FontWeight.normal,
                        color: theme.textPrimary),
                  ),
                ],
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 36),
        Text(
          '推荐分类专区',
          style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.bold,
              color: theme.textPrimary),
        ),
        const SizedBox(height: 14),
        LayoutBuilder(
          builder: (context, constraints) {
            final cards = [
              _buildGenreCard(theme, '华语流行', '周杰伦、陈奕迅、孙燕姿',
                  const [Color(0xFF6366F1), Color(0xFF8B5CF6)]),
              _buildGenreCard(theme, '摇滚现场', 'Beyond、新裤子、草东',
                  const [Color(0xFFEF4444), Color(0xFFF97316)]),
              _buildGenreCard(theme, '唯美古风', '巫娜、琴筝合奏、山水静心',
                  const [Color(0xFF10B981), Color(0xFF059669)]),
              _buildGenreCard(theme, '治愈民谣', '告五人、房东的猫、赵雷',
                  const [Color(0xFF0EA5E9), Color(0xFF3B82F6)]),
            ];
            if (constraints.maxWidth < 720) {
              return Column(
                children: [
                  Row(
                    children: [
                      Expanded(child: cards[0]),
                      const SizedBox(width: 12),
                      Expanded(child: cards[1]),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(child: cards[2]),
                      const SizedBox(width: 12),
                      Expanded(child: cards[3]),
                    ],
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: cards[0]),
                const SizedBox(width: 14),
                Expanded(child: cards[1]),
                const SizedBox(width: 14),
                Expanded(child: cards[2]),
                const SizedBox(width: 14),
                Expanded(child: cards[3]),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildGenreCard(
      ThemeProvider theme, String title, String sub, List<Color> colors) {
    final isDark = theme.isDarkMode;
    final primaryColor = colors.first;
    return GestureDetector(
      onTap: () {
        _searchController.text = title;
        _executeSearch(title);
      },
      child: Container(
        height: 84,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: isDark
              ? primaryColor.withValues(alpha: 0.16)
              : primaryColor.withValues(alpha: 0.08),
          borderRadius: MellowRadii.borderR16,
          border: Border.all(
            color: isDark
                ? primaryColor.withValues(alpha: 0.28)
                : primaryColor.withValues(alpha: 0.2),
            width: 0.8,
          ),
          boxShadow: [
            BoxShadow(
              color: primaryColor.withValues(alpha: isDark ? 0.12 : 0.06),
              blurRadius: 10,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: primaryColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : const Color(0xFF1E293B),
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              sub,
              style: TextStyle(
                fontSize: 11.5,
                color: isDark ? Colors.white60 : const Color(0xFF64748B),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildPlaylistsResultsSlivers(ThemeProvider theme) {
    if (_isLoadingPlaylists) {
      return [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 40, 32, 128),
          sliver: SliverToBoxAdapter(
            child: Center(
              child: CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation(theme.accentColor)),
            ),
          ),
        ),
      ];
    }

    if (_playlistResults.isEmpty) {
      return [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 40, 32, 128),
          sliver: SliverToBoxAdapter(
            child: Center(
              child: Column(
                children: [
                  Icon(Icons.queue_music_rounded,
                      size: 48, color: theme.textMuted),
                  const SizedBox(height: 12),
                  Text('未找到相关公开歌单',
                      style: TextStyle(color: theme.textMuted, fontSize: 13)),
                ],
              ),
            ),
          ),
        ),
      ];
    }

    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(32, 0, 32, 16),
        sliver: SliverToBoxAdapter(
          child: Row(
            children: [
              Text(
                '相关歌单',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: theme.textPrimary),
              ),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.15),
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Text(
                  '${_playlistResults.length} 个公开歌单',
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: theme.accentColor),
                ),
              ),
            ],
          ),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
        sliver: SliverGrid(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 215,
            mainAxisExtent: 248,
            crossAxisSpacing: 16,
            mainAxisSpacing: 16,
          ),
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final pl = _playlistResults[index];
              return SoftCard(
                padding: const EdgeInsets.all(12),
                borderRadius: MellowRadii.borderR16,
                onTap: () {
                  widget.onNavigate(
                    'playlist_detail',
                    'playlist:::${pl.id}:::${pl.title}:::${pl.coverUrl}:::${pl.description}:::search',
                  );
                },
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: MellowImage(
                          url: pl.coverUrl,
                          width: double.infinity,
                          height: double.infinity,
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      pl.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${pl.trackCount} 首歌曲 · ${pl.description}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                    ),
                  ],
                ),
              );
            },
            childCount: _playlistResults.length,
          ),
        ),
      ),
    ];
  }

  List<Widget> _buildArtistsResultsSlivers(ThemeProvider theme) {
    if (_isLoadingArtists) {
      return [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 40, 32, 128),
          sliver: SliverToBoxAdapter(
            child: Center(
              child: CircularProgressIndicator(
                  valueColor: AlwaysStoppedAnimation(theme.accentColor)),
            ),
          ),
        ),
      ];
    }

    if (_artistResults.isEmpty) {
      return [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 40, 32, 128),
          sliver: SliverToBoxAdapter(
            child: Center(
              child: Column(
                children: [
                  Icon(Icons.person_off_rounded,
                      size: 48, color: theme.textMuted),
                  const SizedBox(height: 12),
                  Text('未找到相关歌手档案',
                      style: TextStyle(color: theme.textMuted, fontSize: 13)),
                ],
              ),
            ),
          ),
        ),
      ];
    }

    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(32, 0, 32, 16),
        sliver: SliverToBoxAdapter(
          child: Row(
            children: [
              Text(
                '相关歌手',
                style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: theme.textPrimary),
              ),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.15),
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Text(
                  '${_artistResults.length} 位歌手',
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: theme.accentColor),
                ),
              ),
            ],
          ),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
        sliver: SliverGrid(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 195,
            mainAxisExtent: 232,
            crossAxisSpacing: 16,
            mainAxisSpacing: 16,
          ),
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final a = _artistResults[index];
              return SoftCard(
                padding: const EdgeInsets.all(16),
                borderRadius: MellowRadii.borderR16,
                onTap: () => widget.onNavigate('artist_detail', a.name),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    ClipOval(
                      child: MellowImage(
                        url: a.avatarUrl,
                        width: 88,
                        height: 88,
                        fit: BoxFit.cover,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      a.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${a.musicSize} 首单曲 · ${a.albumSize} 专辑',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                    ),
                    const SizedBox(height: 10),
                    SoftButton(
                      label: '进入歌手页',
                      icon: Icons.arrow_forward_rounded,
                      isPill: true,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 5),
                      onTap: () => widget.onNavigate('artist_detail', a.name),
                    ),
                  ],
                ),
              );
            },
            childCount: _artistResults.length,
          ),
        ),
      ),
    ];
  }
}
