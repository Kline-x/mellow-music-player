import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../core/storage/storage_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 移动端独立全屏搜索页面
///
/// - 0 结果时严格展示清晰空态缺省页与重试提示，绝不闪回覆盖推荐热搜；
/// - 搜索输入框避让顶部居中悬浮灵动岛，确保窄屏与软键盘弹出 0 溢出；
/// - 搜索结果列表采用 ListView.builder 虚拟化并补齐 `...` 操作菜单与 `30s 试听` 徽标。
class MobileSearchPage extends StatefulWidget {
  final VoidCallback onBack;
  const MobileSearchPage({super.key, required this.onBack});

  @override
  State<MobileSearchPage> createState() => _MobileSearchPageState();
}

class _MobileSearchPageState extends State<MobileSearchPage> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  String _currentQuery = '';
  bool _isLoading = false;
  bool _hasSearched = false;
  List<Track> _searchResults = [];
  List<String> _history = [];
  int _searchToken = 0;

  // 实时搜索联想状态
  List<Track> _suggestedTracks = [];
  bool _isLoadingSuggestions = false;
  bool _showSuggestions = false;
  Timer? _debounceTimer;

  static const List<String> _hotSearches = [
    '周杰伦',
    '结婚',
    '国庆',
    '新年',
    '告五人',
    '布拉格广场',
    '陈奕迅',
    '林俊杰',
    '晴天',
    '海阔天空',
    '邓紫棋',
    '粤语经典',
  ];

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _searchController.dispose();
    _focusNode.dispose();
    super.dispose();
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
      _isLoading = true;
      _hasSearched = true;
      _currentQuery = clean;
      _searchResults = [];
    });

    try {
      await StorageService.instance.addSearchHistory(clean);
      if (!mounted || token != _searchToken) return;
      _loadHistory();
    } catch (_) {}

    try {
      final results = await OnlineMusicService.searchOnlineTracks(
        clean,
        limit: 30,
      );
      if (mounted && token == _searchToken) {
        setState(() {
          _isLoading = false;
          _searchResults = results;
        });
      }
    } catch (_) {
      if (mounted && token == _searchToken) {
        setState(() {
          _isLoading = false;
          _searchResults = [];
        });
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
      _searchResults.clear();
      _suggestedTracks.clear();
      _showSuggestions = false;
      _isLoadingSuggestions = false;
      _isLoading = false;
    });
  }

  void _onQueryChanged(String text) {
    _debounceTimer?.cancel();
    final query = text.trim();
    if (query.isEmpty) {
      setState(() {
        _suggestedTracks = [];
        _isLoadingSuggestions = false;
        _showSuggestions = false;
        _hasSearched = false;
        _currentQuery = '';
        _searchResults.clear();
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

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);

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
                              hintText: '搜索歌曲、歌手、专辑 (如布拉格广场)...',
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
                        ? (_searchResults.isNotEmpty
                            ? _buildSearchResultsList(theme, player, bottomPad)
                            : _buildZeroResultEmptyState(theme, bottomPad))
                        : _buildDiscoverKeywords(theme, bottomPad),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchResultsList(
      ThemeProvider theme, AudioPlayerService player, double bottomPad) {
    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          sliver: SliverToBoxAdapter(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '共找到 ${_searchResults.length} 首单曲',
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
          padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPad),
          sliver: SliverList.builder(
            itemCount: _searchResults.length,
            itemBuilder: (context, idx) {
              final t = _searchResults[idx];
              return MobileTrackTile(
                track: t,
                onTap: () => player.playPlaylist(_searchResults, startIndex: idx),
              );
            },
          ),
        ),
      ],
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
                      player.playPlaylist([track, ..._suggestedTracks]);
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
