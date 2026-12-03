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
import 'mobile_nav_args.dart';
import 'mobile_playlist_detail_page.dart';

/// 歌单广场二级页 (MobilePlaylistSquarePage - 统一收口壳内保活详情栈)
class MobilePlaylistSquarePage extends StatefulWidget {
  final VoidCallback onBack;
  final VoidCallback? onOpenScenarios;
  final void Function(MobilePlaylistDetailArgs args)? onOpenPlaylistDetail;

  const MobilePlaylistSquarePage({
    super.key,
    required this.onBack,
    this.onOpenScenarios,
    this.onOpenPlaylistDetail,
  });

  @override
  State<MobilePlaylistSquarePage> createState() =>
      _MobilePlaylistSquarePageState();
}

class _MobilePlaylistSquarePageState extends State<MobilePlaylistSquarePage> {
  String _activeTag = '精选推荐';
  final List<String> _tags = const [
    '精选推荐',
    '华语流行',
    '沉静治愈',
    '古风雅乐',
    '经典粤语',
    '深夜爵士',
    '轻音乐',
    '摇滚',
    'ACG 动漫',
    '民谣',
  ];
  final ScrollController _scrollController = ScrollController();
  List<SquarePlaylist> _playlists = [];
  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  int _offset = 0;
  static const int _limit = 30;
  int _requestToken = 0;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _loadPlaylists(reset: true);
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_isLoading || _isLoadingMore || !_hasMore) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 300) {
      _loadPlaylists(reset: false);
    }
  }

  Future<void> _loadPlaylists({required bool reset}) async {
    if (reset) {
      setState(() {
        _isLoading = true;
        _hasMore = true;
        _offset = 0;
        _playlists = [];
      });
    } else {
      if (_isLoadingMore || !_hasMore) return;
      setState(() => _isLoadingMore = true);
    }

    final currentToken = ++_requestToken;
    final currentOffset = reset ? 0 : _offset;

    try {
      final list = await OnlineMusicService.fetchTopPlaylists(
        cat: _activeTag,
        offset: currentOffset,
        limit: _limit,
      );

      if (!mounted || currentToken != _requestToken) return;

      setState(() {
        if (reset) {
          _playlists = list;
          _isLoading = false;
        } else {
          final existingIds = _playlists.map((p) => p.id).toSet();
          final uniqueNew =
              list.where((p) => !existingIds.contains(p.id)).toList();
          _playlists.addAll(uniqueNew);
          _isLoadingMore = false;
        }
        _offset = _playlists.length;
        _hasMore = list.length >= _limit;
      });
    } catch (_) {
      if (mounted && currentToken == _requestToken) {
        setState(() {
          _isLoading = false;
          _isLoadingMore = false;
        });
      }
    }
  }

  void _switchTag(String tag) {
    if (_activeTag == tag) return;
    setState(() => _activeTag = tag);
    _loadPlaylists(reset: true);
  }

  void _openDetail(BuildContext context, SquarePlaylist pl) {
    final args = MobilePlaylistDetailArgs.squarePlaylist(pl);
    if (widget.onOpenPlaylistDetail != null) {
      widget.onOpenPlaylistDetail!(args);
      return;
    }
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
          '歌单广场',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
        actions: [
          if (widget.onOpenScenarios != null)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: GestureDetector(
                onTap: widget.onOpenScenarios,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF6366F1).withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFF6366F1).withValues(alpha: 0.4),
                      width: 0.8,
                    ),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.auto_awesome_motion_rounded,
                          size: 13, color: Color(0xFF6366F1)),
                      SizedBox(width: 4),
                      Text(
                        '场景歌单',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF6366F1),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
      body: _isLoading && _playlists.isEmpty
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : CustomScrollView(
              controller: _scrollController,
              physics: const BouncingScrollPhysics(),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (widget.onOpenScenarios != null) ...[
                          GestureDetector(
                            onTap: widget.onOpenScenarios,
                            child: Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                gradient: const LinearGradient(
                                  colors: [
                                    Color(0xFF6366F1),
                                    Color(0xFFA855F7),
                                  ],
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                ),
                                borderRadius: BorderRadius.circular(16),
                                boxShadow: [
                                  BoxShadow(
                                    color: const Color(0xFF6366F1)
                                        .withValues(alpha: 0.28),
                                    blurRadius: 12,
                                    offset: const Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(10),
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.white.withValues(alpha: 0.25),
                                      borderRadius: BorderRadius.circular(12),
                                    ),
                                    child: const Icon(
                                      Icons.auto_awesome_motion_rounded,
                                      color: Colors.white,
                                      size: 22,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        const Text(
                                          '场景歌单推荐 · 自由探索',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 13.5,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          '搜结婚、国庆、新年、助眠、自驾，定制专属氛围',
                                          style: TextStyle(
                                            color: Colors.white
                                                .withValues(alpha: 0.85),
                                            fontSize: 11,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ],
                                    ),
                                  ),
                                  const Icon(Icons.arrow_forward_ios_rounded,
                                      color: Colors.white, size: 14),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                        ],
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: _tags.map((tag) {
                              final isSel = _activeTag == tag;
                              return Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: SoftButton(
                                  label: tag,
                                  isActive: isSel,
                                  isPill: true,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 7),
                                  onTap: () => _switchTag(tag),
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, _isLoadingMore ? 12 : bottomPad),
                  sliver: SliverGrid.builder(
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      crossAxisSpacing: 12,
                      mainAxisSpacing: 12,
                      childAspectRatio: 0.84,
                    ),
                    itemCount: _playlists.length,
                    itemBuilder: (context, idx) {
                      final pl = _playlists[idx];
                      final countDisplay = pl.trackCount > 0
                          ? '${pl.trackCount}首'
                          : (pl.tracks.isNotEmpty
                              ? '${pl.tracks.length}首'
                              : '');

                      return SoftCard(
                        padding: const EdgeInsets.all(10),
                        onTap: () => _openDetail(context, pl),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Stack(
                                children: [
                                  Positioned.fill(
                                    child: MellowImage(
                                      url: pl.coverUrl,
                                      width: double.infinity,
                                      height: double.infinity,
                                      borderRadius: MellowRadii.borderR12,
                                    ),
                                  ),
                                  Positioned(
                                    top: 6,
                                    right: 6,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.black
                                            .withValues(alpha: 0.55),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(Icons.play_arrow_rounded,
                                              color: Colors.white, size: 11),
                                          const SizedBox(width: 2),
                                          Text(
                                            pl.playCount,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    bottom: 6,
                                    right: 6,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () async {
                                        ScaffoldMessenger.maybeOf(context)
                                            ?.showSnackBar(
                                          SnackBar(
                                            content:
                                                Text('正在播放歌单「${pl.title}」...'),
                                            duration: const Duration(
                                                milliseconds: 1200),
                                            behavior: SnackBarBehavior.floating,
                                          ),
                                        );
                                        if (pl.tracks.isNotEmpty) {
                                          player.playPlaylist(pl.tracks,
                                              startIndex: 0);
                                          return;
                                        }
                                        final detail = await OnlineMusicService
                                            .importNeteasePlaylist(pl.id);
                                        if (detail != null &&
                                            detail.tracks.isNotEmpty) {
                                          player.playPlaylist(detail.tracks,
                                              startIndex: 0);
                                        } else {
                                          final fallback = getAllKnownTracks();
                                          if (fallback.isNotEmpty) {
                                            player.playPlaylist(fallback,
                                                startIndex: 0);
                                          }
                                        }
                                      },
                                      child: Container(
                                        width: 28,
                                        height: 28,
                                        decoration: BoxDecoration(
                                          color: theme.accentColor,
                                          shape: BoxShape.circle,
                                        ),
                                        child: const Icon(
                                            Icons.play_arrow_rounded,
                                            color: Colors.white,
                                            size: 18),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              pl.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                                color: theme.textPrimary,
                              ),
                            ),
                            Text(
                              pl.desc.isNotEmpty
                                  ? pl.desc
                                  : (countDisplay.isNotEmpty
                                      ? '共$countDisplay精选曲目'
                                      : '全网精选热门歌单'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 11, color: theme.textMuted),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                if (_isLoadingMore)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(16, 12, 16, bottomPad),
                    sliver: SliverToBoxAdapter(
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: theme.accentColor,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '正在加载更多热门歌单...',
                              style: TextStyle(
                                  fontSize: 12, color: theme.textMuted),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}
