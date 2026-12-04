import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../core/storage/storage_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_artist_detail_page.dart';
import 'mobile_nav_args.dart';
import 'mobile_playlist_detail_page.dart';

/// 移动端独立全屏搜索页面（对标桌面端：单曲/歌手/歌单三分类 + 单曲触底分页 + 真实音乐热搜）
///
/// - 0 结果时严格展示清晰空态缺省页与重试提示，绝不闪回覆盖推荐热搜；
/// - 搜索输入框避让顶部居中悬浮灵动岛，确保窄屏与软键盘弹出 0 溢出；
/// - 支持「单曲 / 歌手 / 歌单」三分类切换与单曲列表触底 `loadMore` 分页加载。
class MobileSearchPage extends StatefulWidget {
  final VoidCallback onBack;
  const MobileSearchPage({super.key, required this.onBack});

  @override
  State<MobileSearchPage> createState() => _MobileSearchPageState();
}

class _MobileSearchPageState extends State<MobileSearchPage> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();

  String _currentQuery = '';
  String _activeCategory = 'songs'; // 'songs' | 'artists' | 'playlists'
  bool _isLoading = false;
  bool _hasSearched = false;
  List<Track> _searchResults = [];
  List<ArtistProfile> _artistResults = [];
  List<ImportedPlaylist> _playlistResults = [];
  bool _isLoadingArtists = false;
  bool _isLoadingPlaylists = false;
  int _songPage = 1;
  bool _isLoadingMoreSongs = false;
  bool _hasMoreSongs = true;

  List<String> _history = [];
  int _searchToken = 0;

  // 实时搜索联想状态
  List<Track> _suggestedTracks = [];
  bool _isLoadingSuggestions = false;
  bool _showSuggestions = false;
  Timer? _debounceTimer;

  // 播放异常 Toast 监听状态
  AudioPlayerService? _playerService;
  String? _lastShownNotice;
  bool _isPageActive = true;

  static const List<String> _hotSearches = [
    '周杰伦',
    '陈奕迅',
    '林俊杰',
    '邓紫棋',
    '告五人',
    '布拉格广场',
    '晴天',
    '海阔天空',
    '稻香',
    '七里香',
    '夜的第七章',
    '粤语经典',
  ];

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _loadHistory();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isPageActive = TickerMode.valuesOf(context).enabled;
    try {
      final player = context.read<AudioPlayerService>();
      if (!identical(_playerService, player)) {
        _playerService?.removeListener(_onPlayerNoticeChanged);
        _playerService = player;
        _lastShownNotice = player.playbackNotice;
        player.addListener(_onPlayerNoticeChanged);
      }
    } on ProviderNotFoundException {
      // 允许无 AudioPlayerService 的独立测试构建
    } catch (_) {}
  }

  void _onPlayerNoticeChanged() {
    final notice = _playerService?.playbackNotice;
    if (notice == null || notice.isEmpty) {
      _lastShownNotice = null;
      return;
    }
    if (notice == _lastShownNotice || !_isPageActive || !mounted) {
      return;
    }
    _lastShownNotice = notice;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isPageActive) return;
      final isErr = notice.contains('失败') ||
          notice.contains('异常') ||
          notice.contains('无可用') ||
          notice.contains('屏蔽');
      showMellowToast(
        context,
        notice,
        icon: isErr ? Icons.error_outline_rounded : Icons.info_outline_rounded,
        isError: isErr,
      );
    });
  }

  @override
  void dispose() {
    _playerService?.removeListener(_onPlayerNoticeChanged);
    _debounceTimer?.cancel();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _searchController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_activeCategory != 'songs') return;
    if (_isLoading || _isLoadingMoreSongs || !_hasMoreSongs) return;
    if (_searchResults.isEmpty || _currentQuery.isEmpty) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 240) {
      _loadMoreSongs();
    }
  }

  void _loadHistory() {
    try {
      setState(() {
        _history = StorageService.instance.getSearchHistory();
      });
    } catch (_) {}
  }

  Future<void> _executeSearch(String query) async {
    _debounceTimer?.cancel();
    _focusNode.unfocus();
    final clean = query.trim();
    if (clean.isEmpty) return;

    final token = ++_searchToken;

    setState(() {
      _showSuggestions = false;
      _isLoadingSuggestions = false;
      _suggestedTracks = [];
      _isLoading = true;
      _hasSearched = true;
      _currentQuery = clean;
      _songPage = 1;
      _hasMoreSongs = true;
      _isLoadingMoreSongs = false;
      _searchResults = [];
      _artistResults = [];
      _playlistResults = [];
    });

    try {
      await StorageService.instance.addSearchHistory(clean);
      if (!mounted || token != _searchToken) return;
      _loadHistory();
    } catch (_) {}

    try {
      final tracksFuture = OnlineMusicService.searchOnlineTracks(
        clean,
        page: 1,
        limit: 30,
      );
      final artistsFuture = OnlineMusicService.searchOnlineArtists(
        clean,
        limit: 20,
      );
      final playlistsFuture = OnlineMusicService.searchOnlinePlaylists(
        clean,
        limit: 20,
      );

      final res =
          await Future.wait([tracksFuture, artistsFuture, playlistsFuture]);
      if (mounted && token == _searchToken) {
        final tracks = res[0] as List<Track>;
        setState(() {
          _isLoading = false;
          _searchResults = tracks;
          _artistResults = res[1] as List<ArtistProfile>;
          _playlistResults = res[2] as List<ImportedPlaylist>;
          _hasMoreSongs = tracks.length >= 20;
        });
      }
    } catch (_) {
      if (mounted && token == _searchToken) {
        setState(() {
          _isLoading = false;
          _hasMoreSongs = false;
          _searchResults = [];
          _artistResults = [];
          _playlistResults = [];
        });
      }
    }
  }

  Future<void> _loadMoreSongs() async {
    if (_isLoadingMoreSongs || !_hasMoreSongs || _currentQuery.isEmpty) return;
    final token = _searchToken;
    setState(() => _isLoadingMoreSongs = true);

    try {
      final nextPage = _songPage + 1;
      final more = await OnlineMusicService.searchOnlineTracks(
        _currentQuery,
        page: nextPage,
        limit: 30,
      );
      if (!mounted || token != _searchToken) return;
      setState(() {
        _isLoadingMoreSongs = false;
        _songPage = nextPage;
        if (more.isEmpty) {
          _hasMoreSongs = false;
        } else {
          final beforeLen = _searchResults.length;
          _searchResults = OnlineMusicService.dedupeByTitleArtist(
              [..._searchResults, ...more]);
          if (_searchResults.length == beforeLen || more.length < 10) {
            _hasMoreSongs = false;
          }
        }
      });
    } catch (_) {
      if (mounted && token == _searchToken) {
        setState(() => _isLoadingMoreSongs = false);
      }
    }
  }

  Future<void> _fetchArtistsOnly(String query) async {
    final token = _searchToken;
    setState(() => _isLoadingArtists = true);
    try {
      final res =
          await OnlineMusicService.searchOnlineArtists(query, limit: 20);
      if (mounted && token == _searchToken) {
        setState(() {
          _artistResults = res;
          _isLoadingArtists = false;
        });
      }
    } catch (_) {
      if (mounted && token == _searchToken) {
        setState(() => _isLoadingArtists = false);
      }
    }
  }

  Future<void> _fetchPlaylistsOnly(String query) async {
    final token = _searchToken;
    setState(() => _isLoadingPlaylists = true);
    try {
      final res =
          await OnlineMusicService.searchOnlinePlaylists(query, limit: 20);
      if (mounted && token == _searchToken) {
        setState(() {
          _playlistResults = res;
          _isLoadingPlaylists = false;
        });
      }
    } catch (_) {
      if (mounted && token == _searchToken) {
        setState(() => _isLoadingPlaylists = false);
      }
    }
  }

  void _switchCategory(String category) {
    if (_activeCategory == category) return;
    setState(() => _activeCategory = category);
    if (_currentQuery.isNotEmpty) {
      if (category == 'artists' &&
          _artistResults.isEmpty &&
          !_isLoadingArtists) {
        _fetchArtistsOnly(_currentQuery);
      } else if (category == 'playlists' &&
          _playlistResults.isEmpty &&
          !_isLoadingPlaylists) {
        _fetchPlaylistsOnly(_currentQuery);
      }
    }
  }

  void _clearSearch() {
    _debounceTimer?.cancel();
    _searchToken++;
    _searchController.clear();
    setState(() {
      _currentQuery = '';
      _hasSearched = false;
      _songPage = 1;
      _hasMoreSongs = true;
      _isLoadingMoreSongs = false;
      _searchResults = [];
      _artistResults = [];
      _playlistResults = [];
      _suggestedTracks = [];
      _showSuggestions = false;
      _isLoadingSuggestions = false;
      _isLoading = false;
    });
  }

  void _onQueryChanged(String text) {
    _debounceTimer?.cancel();
    final query = text.trim();
    if (query.isEmpty) {
      _searchToken++;
      setState(() {
        _suggestedTracks = [];
        _isLoadingSuggestions = false;
        _showSuggestions = false;
        _hasSearched = false;
        _currentQuery = '';
        _searchResults = [];
        _artistResults = [];
        _playlistResults = [];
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
      _suggestedTracks = localMatches;
    });

    final token = ++_searchToken;
    _debounceTimer = Timer(const Duration(milliseconds: 250), () async {
      try {
        final onlineResults =
            await OnlineMusicService.searchOnlineTracks(query, limit: 6);
        if (!mounted || token != _searchToken) return;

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
        if (mounted && token == _searchToken) {
          setState(() {
            _isLoadingSuggestions = false;
          });
        }
      }
    });
  }

  void _openArtist(BuildContext context, ArtistProfile artist) {
    final navScope = MobileShellNavScope.maybeOf(context);
    if (navScope != null) {
      navScope.openArtist(
        artistId: artist.id,
        artistName: artist.name,
        avatarUrl: artist.avatarUrl,
        bio: artist.bio,
      );
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobileArtistDetailPage(
          artistName: artist.name,
          artistId: artist.id,
          avatarUrl: artist.avatarUrl,
          bio: artist.bio,
          onBack: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  void _openPlaylist(BuildContext context, ImportedPlaylist playlist) {
    final args = MobilePlaylistDetailArgs.onlinePlaylist(playlist);
    final navScope = MobileShellNavScope.maybeOf(context);
    if (navScope != null) {
      navScope.openPlaylistDetail(args);
      return;
    }
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MobileToplistDetailPage(
          detailArgs: args,
          onBack: () => Navigator.of(context).pop(),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);
    final hasAnyResults = _searchResults.isNotEmpty ||
        _artistResults.isNotEmpty ||
        _playlistResults.isNotEmpty;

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
          '全网搜索',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
      ),
      body: Column(
        children: [
          // 独立搜索输入行（完全处于顶部悬浮灵动岛下方，零遮挡、零溢出）
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
            child: Row(
              children: [
                Expanded(
                  child: RecessedWell(
                    height: 42,
                    borderRadius: MellowRadii.borderPill,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      children: [
                        Icon(Icons.search_rounded,
                            size: 18, color: theme.accentColor),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            key: const Key('mobile_search_input'),
                            controller: _searchController,
                            focusNode: _focusNode,
                            autofocus: true,
                            style: TextStyle(
                                fontSize: 13.5, color: theme.textPrimary),
                            decoration: InputDecoration(
                              hintText: '搜索歌曲、歌手、专辑...',
                              hintStyle: TextStyle(
                                  fontSize: 12.5, color: theme.textMuted),
                              border: InputBorder.none,
                              isDense: true,
                              contentPadding:
                                  const EdgeInsets.symmetric(vertical: 8),
                            ),
                            onChanged: _onQueryChanged,
                            onSubmitted: _executeSearch,
                            textInputAction: TextInputAction.search,
                          ),
                        ),
                        if (_searchController.text.isNotEmpty)
                          GestureDetector(
                            onTap: _clearSearch,
                            child: Padding(
                              padding: const EdgeInsets.all(4),
                              child: Icon(Icons.close_rounded,
                                  size: 16, color: theme.textMuted),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                SoftButton(
                  key: const Key('mobile_search_submit_btn'),
                  label: '搜索',
                  isActive: true,
                  isPill: true,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  onTap: () => _executeSearch(_searchController.text),
                ),
              ],
            ),
          ),

          // 三分类切换栏（已提交搜索且非 0 结果态时展示）
          if (_hasSearched && _currentQuery.isNotEmpty && !_isLoading && hasAnyResults)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: _buildCategoryBar(theme),
            ),

          Expanded(
            child: _isLoading
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        CircularProgressIndicator(
                          strokeWidth: 3,
                          valueColor:
                              AlwaysStoppedAnimation<Color>(theme.accentColor),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          '正在检索全网高保真音频...',
                          style: TextStyle(
                              fontSize: 13, color: theme.textMuted),
                        ),
                      ],
                    ),
                  )
                : _showSuggestions &&
                        (_suggestedTracks.isNotEmpty || _isLoadingSuggestions)
                    ? _buildMobileSuggestions(theme, player, bottomPad)
                    : (_hasSearched && _currentQuery.isNotEmpty)
                        ? (hasAnyResults
                            ? _buildCategorizedResults(theme, player, bottomPad)
                            : _buildZeroResultEmptyState(theme, bottomPad))
                        : _buildDiscoverKeywords(theme, bottomPad),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryBar(ThemeProvider theme) {
    final isDark = theme.isDarkMode;
    final items = [
      (id: 'songs', label: '单曲', icon: Icons.music_note_rounded),
      (id: 'artists', label: '歌手', icon: Icons.person_rounded),
      (id: 'playlists', label: '歌单', icon: Icons.queue_music_rounded),
    ];

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: isDark
            ? Colors.white.withValues(alpha: 0.05)
            : MellowColors.recessedLight,
        borderRadius: MellowRadii.borderPill,
        border: Border.all(
          color: theme.borderColor.withValues(alpha: 0.65),
          width: 0.8,
        ),
      ),
      child: Row(
        children: items.map((item) {
          final isSel = _activeCategory == item.id;
          return Expanded(
            child: GestureDetector(
              key: Key('mobile_search_tab_${item.id}'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _switchCategory(item.id),
              child: AnimatedContainer(
                duration: MellowDurations.fast,
                padding: const EdgeInsets.symmetric(vertical: 7),
                decoration: BoxDecoration(
                  color: isSel ? theme.accentColor : Colors.transparent,
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      item.icon,
                      size: 14,
                      color: isSel ? Colors.white : theme.textSecondary,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      item.label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: isSel ? FontWeight.bold : FontWeight.w500,
                        color: isSel ? Colors.white : theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }

  Widget _buildCategorizedResults(
      ThemeProvider theme, AudioPlayerService player, double bottomPad) {
    switch (_activeCategory) {
      case 'artists':
        return _buildArtistsResultsList(theme, bottomPad);
      case 'playlists':
        return _buildPlaylistsResultsList(theme, bottomPad);
      case 'songs':
      default:
        return _buildSearchResultsList(theme, player, bottomPad);
    }
  }

  Widget _buildSearchResultsList(
      ThemeProvider theme, AudioPlayerService player, double bottomPad) {
    if (_searchResults.isEmpty) {
      return Center(
        child: Text(
          '暂无匹配单曲，可切换「歌手」或「歌单」查看',
          style: TextStyle(fontSize: 13, color: theme.textMuted),
        ),
      );
    }
    return CustomScrollView(
      controller: _scrollController,
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          sliver: SliverToBoxAdapter(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '已检索 ${_searchResults.length} 首单曲',
                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                ),
                GestureDetector(
                  onTap: () => player.playPlaylist(_searchResults, startIndex: 0),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.12),
                      borderRadius: MellowRadii.borderPill,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.play_arrow_rounded,
                            size: 16, color: theme.accentColor),
                        const SizedBox(width: 4),
                        Text(
                          '播放全部',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.accentColor,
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
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverList.builder(
            itemCount: _searchResults.length,
            itemBuilder: (context, idx) {
              final t = _searchResults[idx];
              return MobileTrackTile(
                track: t,
                onTap: () => player.playTrack(t),
              );
            },
          ),
        ),
        SliverPadding(
          padding: EdgeInsets.fromLTRB(16, 10, 16, bottomPad),
          sliver: SliverToBoxAdapter(
            child: _isLoadingMoreSongs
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
                          '正在加载更多单曲...',
                          style:
                              TextStyle(fontSize: 11.5, color: theme.textMuted),
                        ),
                      ],
                    ),
                  )
                : (!_hasMoreSongs
                    ? Center(
                        child: Text(
                          '已呈现全部 ${_searchResults.length} 首单曲',
                          style:
                              TextStyle(fontSize: 11.5, color: theme.textMuted),
                        ),
                      )
                    : Center(
                        child: SoftButton(
                          label: '加载更多单曲',
                          icon: Icons.expand_more_rounded,
                          isPill: true,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 6),
                          onTap: _loadMoreSongs,
                        ),
                      )),
          ),
        ),
      ],
    );
  }

  Widget _buildArtistsResultsList(ThemeProvider theme, double bottomPad) {
    if (_isLoadingArtists) {
      return Center(
        child: CircularProgressIndicator(
          strokeWidth: 2.5,
          valueColor: AlwaysStoppedAnimation<Color>(theme.accentColor),
        ),
      );
    }
    if (_artistResults.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.person_off_rounded, size: 42, color: theme.textMuted),
            const SizedBox(height: 10),
            Text(
              '未找到与「$_currentQuery」相关的歌手',
              style: TextStyle(fontSize: 13, color: theme.textMuted),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(16, 4, 16, bottomPad),
      itemCount: _artistResults.length,
      itemBuilder: (context, idx) {
        final artist = _artistResults[idx];
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: SoftCard(
            padding: const EdgeInsets.all(12),
            borderRadius: MellowRadii.borderR16,
            onTap: () => _openArtist(context, artist),
            child: Row(
              children: [
                MellowAvatar(radius: 26, url: artist.avatarUrl),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        artist.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        '${artist.musicSize} 首单曲 · ${artist.albumSize} 张专辑',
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
                Icon(Icons.chevron_right_rounded,
                    color: theme.textMuted, size: 20),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildPlaylistsResultsList(ThemeProvider theme, double bottomPad) {
    if (_isLoadingPlaylists) {
      return Center(
        child: CircularProgressIndicator(
          strokeWidth: 2.5,
          valueColor: AlwaysStoppedAnimation<Color>(theme.accentColor),
        ),
      );
    }
    if (_playlistResults.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.queue_music_rounded, size: 42, color: theme.textMuted),
            const SizedBox(height: 10),
            Text(
              '未找到与「$_currentQuery」相关的歌单',
              style: TextStyle(fontSize: 13, color: theme.textMuted),
            ),
          ],
        ),
      );
    }

    return GridView.builder(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(16, 4, 16, bottomPad),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
        childAspectRatio: 0.80,
      ),
      itemCount: _playlistResults.length,
      itemBuilder: (context, idx) {
        final pl = _playlistResults[idx];
        return SoftCard(
          padding: const EdgeInsets.all(10),
          borderRadius: MellowRadii.borderR16,
          onTap: () => _openPlaylist(context, pl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: MellowRadii.borderR12,
                  child: MellowImage(
                    url: pl.coverUrl,
                    width: double.infinity,
                    height: double.infinity,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                pl.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                pl.trackCount > 0
                    ? '${pl.trackCount} 首 · ${pl.description}'
                    : (pl.description.isNotEmpty ? pl.description : '公开精选歌单'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: theme.textMuted),
              ),
            ],
          ),
        );
      },
    );
  }

  /// 明确的 0 结果空态缺省页（严禁闪回热搜和历史列表）
  Widget _buildZeroResultEmptyState(ThemeProvider theme, double bottomPad) {
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(24, 36, 24, bottomPad),
      child: Center(
        key: const Key('mobile_search_empty_state'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: theme.accentColor.withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.search_off_rounded,
                size: 36,
                color: theme.accentColor,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '未找到与「$_currentQuery」相关的歌曲',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.bold,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '请检查关键词拼写、缩短词组，或切换聚合音源后重试',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: theme.textMuted,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                SoftButton(
                  key: const Key('mobile_search_retry_btn'),
                  label: '重新搜索',
                  icon: Icons.refresh_rounded,
                  isActive: true,
                  isPill: true,
                  onTap: () => _executeSearch(_currentQuery),
                ),
                SoftButton(
                  label: '返回热搜',
                  icon: Icons.local_fire_department_rounded,
                  isPill: true,
                  onTap: _clearSearch,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDiscoverKeywords(ThemeProvider theme, double bottomPad) {
    return ListView(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPad),
      children: [
        if (_history.isNotEmpty) ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '历史搜索',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
              GestureDetector(
                onTap: () async {
                  await StorageService.instance.clearSearchHistory();
                  _loadHistory();
                },
                child: Text(
                  '清空',
                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _history
                .map(
                  (h) => SoftCard(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    borderRadius: MellowRadii.borderPill,
                    onTap: () {
                      _searchController.text = h;
                      _executeSearch(h);
                    },
                    child: Text(
                      h,
                      style: TextStyle(fontSize: 12, color: theme.textPrimary),
                    ),
                  ),
                )
                .toList(),
          ),
          const SizedBox(height: 24),
        ],
        Text(
          '全网热门搜索',
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
          ),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: _hotSearches
              .map(
                (h) => SoftCard(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  borderRadius: MellowRadii.borderPill,
                  onTap: () {
                    _searchController.text = h;
                    _executeSearch(h);
                  },
                  child: Text(
                    h,
                    style: TextStyle(fontSize: 12, color: theme.textPrimary),
                  ),
                ),
              )
              .toList(),
        ),
      ],
    );
  }

  Widget _buildMobileSuggestions(
      ThemeProvider theme, AudioPlayerService player, double bottomPad) {
    return ListView(
      physics: const BouncingScrollPhysics(),
      padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPad),
      children: [
        Row(
          children: [
            Icon(Icons.auto_awesome_rounded,
                size: 16, color: theme.accentColor),
            const SizedBox(width: 8),
            Text(
              '为你联想相关歌曲 (即点即播)',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.bold,
                color: theme.accentColor,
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
              child: Icon(Icons.close_rounded,
                  size: 16, color: theme.textMuted),
            ),
          ],
        ),
        const SizedBox(height: 12),
        ..._suggestedTracks.map((track) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SoftCard(
              padding: const EdgeInsets.all(10),
              borderRadius: MellowRadii.borderR16,
              onTap: () {
                _searchController.text = track.title;
                _searchController.selection = TextSelection.fromPosition(
                    TextPosition(offset: track.title.length));
                _executeSearch(track.title);
              },
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: MellowImage(
                      url: track.coverUrl,
                      width: 42,
                      height: 42,
                      fit: BoxFit.cover,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                track.title,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                  color: theme.textPrimary,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (isPreviewTrack(track)) ...[
                              const SizedBox(width: 6),
                              const MobilePreviewBadge(),
                            ],
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          track.artist,
                          style:
                              TextStyle(fontSize: 12, color: theme.textMuted),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _focusNode.unfocus();
                      setState(() => _showSuggestions = false);
                      player.playTrack(track);
                    },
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
                  IconButton(
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 32, minHeight: 32),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.more_horiz_rounded,
                        size: 19, color: theme.textMuted),
                    onPressed: () =>
                        showMobileTrackActionSheet(context, track),
                  ),
                ],
              ),
            ),
          );
        }),
      ],
    );
  }
}
