import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/daily_recommend_service.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 2. 歌单广场 (PlaylistSquareView - 使用 CustomScrollView + SliverGrid 彻底消除 shrinkWrap 嵌套卡顿)
class DesktopPlaylistSquareView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopPlaylistSquareView({super.key, required this.onNavigate});

  @override
  State<DesktopPlaylistSquareView> createState() => _DesktopPlaylistSquareViewState();
}

class _DesktopPlaylistSquareViewState extends State<DesktopPlaylistSquareView> {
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
  bool _isLoading = false;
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
    if (_scrollController.position.pixels >= _scrollController.position.maxScrollExtent - 400) {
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
          final uniqueNew = list.where((p) => !existingIds.contains(p.id)).toList();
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

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();

    return CustomScrollView(
      controller: _scrollController,
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('歌单广场', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                        const SizedBox(height: 2),
                        Text('发现属于你的音乐磁场', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                      ],
                    ),
                    SoftButton(
                      label: '刷新广场',
                      icon: Icons.refresh_rounded,
                      isPill: true,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      onTap: () => _loadPlaylists(reset: true),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: _tags.map((tag) {
                      final isSel = _activeTag == tag;
                      return Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: SoftButton(
                          label: tag,
                          isActive: isSel,
                          isPill: true,
                          onTap: () => _switchTag(tag),
                        ),
                      );
                    }).toList(),
                  ),
                ),
                const SizedBox(height: 24),
                if (_activeTag == '精选推荐') ...[
                  SoftCard(
                    padding: const EdgeInsets.all(18),
                    borderRadius: MellowRadii.borderR20,
                    onTap: () => widget.onNavigate('daily_recommend'),
                    child: Row(
                      children: [
                        Container(
                          width: 64,
                          height: 64,
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [Color(0xFFFF3366), Color(0xFFFF655B)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            borderRadius: MellowRadii.borderR16,
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Text(
                                DailyRecommendService.instance.getFormattedWeekday(),
                                style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                              ),
                              Text(
                                DailyRecommendService.instance.getFormattedDay(),
                                style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w900, height: 1.1),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 18),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFF3366).withValues(alpha: 0.12),
                                      borderRadius: MellowRadii.borderPill,
                                    ),
                                    child: const Text('官方精选置顶', style: TextStyle(color: Color(0xFFFF3366), fontSize: 10.5, fontWeight: FontWeight.bold)),
                                  ),
                                  const SizedBox(width: 8),
                                  Text('每日 06:00 更新', style: TextStyle(color: theme.textMuted, fontSize: 11)),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Builder(builder: (context) {
                                final count = DailyRecommendService.instance.getDailyRecommendTracks().length;
                                return Text('专属声学每日推荐 · $count 首高保真单曲', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: theme.textPrimary));
                              }),
                              Text(
                                DailyRecommendService.instance.getGreeting(),
                                style: TextStyle(fontSize: 12, color: theme.textSecondary),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        SoftButton(
                          label: '进入日推歌单',
                          icon: Icons.arrow_forward_rounded,
                          isActive: true,
                          isPill: true,
                          onTap: () => widget.onNavigate('daily_recommend'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  SoftCard(
                    padding: const EdgeInsets.all(18),
                    borderRadius: MellowRadii.borderR20,
                    onTap: () => widget.onNavigate('scenarios'),
                    child: Row(
                      children: [
                        Container(
                          width: 64,
                          height: 64,
                          decoration: BoxDecoration(
                            gradient: const LinearGradient(
                              colors: [Color(0xFF6366F1), Color(0xFFA855F7)],
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                            ),
                            borderRadius: MellowRadii.borderR16,
                          ),
                          child: const Icon(Icons.auto_awesome_motion_rounded, color: Colors.white, size: 28),
                        ),
                        const SizedBox(width: 18),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF6366F1).withValues(alpha: 0.12),
                                      borderRadius: MellowRadii.borderPill,
                                    ),
                                    child: const Text('全新场景推荐', style: TextStyle(color: Color(0xFF6366F1), fontSize: 10.5, fontWeight: FontWeight.bold)),
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '结婚 · 国庆 · 新年 · 助眠 · 运动 · 露营',
                                      style: TextStyle(color: theme.textMuted, fontSize: 11),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text('场景歌单推荐与自由搜索 · 随心定制专属氛围', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                              Text(
                                '搜结婚出婚礼歌单，搜国庆出欢庆赞歌，搜新年迎新春年味，随心自由检索',
                                style: TextStyle(fontSize: 12, color: theme.textSecondary),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        SoftButton(
                          label: '探索场景歌单',
                          icon: Icons.arrow_forward_rounded,
                          isActive: true,
                          isPill: true,
                          onTap: () => widget.onNavigate('scenarios'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
              ],
            ),
          ),
        ),

        if (_isLoading && _playlists.isEmpty)
          SliverToBoxAdapter(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 60),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 32,
                      height: 32,
                      child: CircularProgressIndicator(strokeWidth: 2.5, color: theme.accentColor),
                    ),
                    const SizedBox(height: 16),
                    Text('正在加载全网精选热门歌单...', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                  ],
                ),
              ),
            ),
          )
        else if (_playlists.isEmpty)
          SliverToBoxAdapter(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 60),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.queue_music_rounded, size: 48, color: theme.textMuted),
                    const SizedBox(height: 12),
                    Text('暂未获取到歌单，点击上方刷新重试', style: TextStyle(fontSize: 14, color: theme.textMuted)),
                  ],
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 220,
                crossAxisSpacing: 16,
                mainAxisSpacing: 16,
                childAspectRatio: 0.80,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, idx) {
                  final pl = _playlists[idx];
                  final countDisplay = pl.trackCount > 0 ? '${pl.trackCount}首' : (pl.tracks.isNotEmpty ? '${pl.tracks.length}首' : '');
                  final descSuffix = countDisplay.isNotEmpty ? ' · 共$countDisplay' : '';

                  return SoftCard(
                    padding: const EdgeInsets.all(12),
                    onTap: () {
                      widget.onNavigate(
                        'playlist_detail',
                        'playlist:::${pl.id}:::${pl.title}:::${pl.coverUrl}:::${pl.desc}:::playlists',
                      );
                    },
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Stack(
                            children: [
                              MellowImage(
                                url: pl.coverUrl,
                                width: double.infinity,
                                height: double.infinity,
                                borderRadius: MellowRadii.borderR16,
                              ),
                              Positioned(
                                top: 8,
                                right: 8,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(alpha: 0.55),
                                    borderRadius: MellowRadii.borderPill,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 12),
                                      const SizedBox(width: 2),
                                      Text(
                                        pl.playCount,
                                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          pl.title,
                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: theme.textPrimary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          '${pl.desc}$descSuffix',
                          style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  );
                },
                childCount: _playlists.length,
              ),
            ),
          ),

        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 128),
            child: _isLoadingMore
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor),
                          ),
                          const SizedBox(width: 10),
                          Text('正在加载下一批热门歌单...', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                        ],
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ],
    );
  }
}
