import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../core/storage/storage_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 歌手详情二级页（真实关注持久化、透传真实 artistId 全曲分页、完整 Track 实体收藏、虚拟化长列表）
class MobileArtistDetailPage extends StatefulWidget {
  final String artistName;
  final String artistId;
  final String avatarUrl;
  final String bio;
  final VoidCallback onBack;

  const MobileArtistDetailPage({
    super.key,
    required this.artistName,
    this.artistId = '',
    this.avatarUrl = '',
    this.bio = '',
    required this.onBack,
  });

  @override
  State<MobileArtistDetailPage> createState() => _MobileArtistDetailPageState();
}

class _MobileArtistDetailPageState extends State<MobileArtistDetailPage> {
  bool _isFollowing = false;
  List<Track> _tracks = [];
  bool _isLoading = true;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  int _offset = 0;
  int _totalSongCount = 0;
  String _artistAvatar = '';
  String _artistBio = '';
  String _artistId = '';
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _loadFollowState();
    _loadTracks();
  }

  @override
  void didUpdateWidget(covariant MobileArtistDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artistName != widget.artistName ||
        oldWidget.artistId != widget.artistId) {
      _loadFollowState();
      _loadTracks();
    }
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _loadFollowState() {
    try {
      _isFollowing =
          StorageService.instance.isArtistFollowed(widget.artistName);
    } catch (_) {
      _isFollowing = false;
    }
  }

  Future<void> _toggleFollow() async {
    bool nextState = !_isFollowing;
    try {
      await StorageService.instance.toggleArtistFollow(widget.artistName);
      nextState = StorageService.instance.isArtistFollowed(widget.artistName);
    } catch (_) {
      // 未初始化 StorageService 时仅更新内存状态
    }
    if (!mounted) return;
    setState(() => _isFollowing = nextState);
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(
          nextState ? '已关注歌手「${widget.artistName}」' : '已取消关注「${widget.artistName}」',
        ),
        duration: const Duration(milliseconds: 1400),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_isLoading || _isLoadingMore || !_hasMore) return;
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 250) {
      _loadMoreTracks();
    }
  }

  Future<void> _loadTracks() async {
    final presetArtist = getArtistProfileByName(widget.artistName);
    _artistId = widget.artistId.trim().isNotEmpty
        ? widget.artistId.trim()
        : presetArtist.id;
    _artistAvatar = widget.avatarUrl.isNotEmpty
        ? widget.avatarUrl
        : presetArtist.avatarUrl;
    _artistBio =
        widget.bio.isNotEmpty ? widget.bio : presetArtist.bio;

    setState(() {
      _isLoading = true;
      _tracks = [];
      _offset = 0;
      _hasMore = true;
    });

    // 若缺少精确的在线数字 artistId（如从任意歌曲跳转过来），主动检索反查真实 ID 打通分页
    if (_artistId.isEmpty || _artistId.startsWith('artist-')) {
      try {
        final matchedArtists = await OnlineMusicService.searchOnlineArtists(
          widget.artistName,
          limit: 3,
        );
        final exact = matchedArtists
                .where((a) =>
                    a.name.trim().toLowerCase() ==
                    widget.artistName.trim().toLowerCase())
                .firstOrNull ??
            matchedArtists.firstOrNull;
        if (exact != null && exact.id.isNotEmpty) {
          _artistId = exact.id;
          if (_artistAvatar.isEmpty && exact.avatarUrl.isNotEmpty) {
            _artistAvatar = exact.avatarUrl;
          }
          if (exact.musicSize > 0) {
            _totalSongCount = exact.musicSize;
          }
        }
      } catch (_) {}
    }

    // 1. 获取歌手资料（作品总数与高清头像）
    OnlineMusicService.fetchArtistDetail(
      _artistId,
      artistName: widget.artistName,
    ).then((detail) {
      if (detail != null && mounted) {
        setState(() {
          final realId = detail['id']?.toString() ?? '';
          if (realId.isNotEmpty) _artistId = realId;
          final avatar = detail['avatarUrl']?.toString() ?? '';
          if (avatar.isNotEmpty) _artistAvatar = avatar;
          final mSize = (detail['musicSize'] as num?)?.toInt() ?? 0;
          if (mSize > 0) _totalSongCount = mSize;
          final bio = detail['briefDesc']?.toString() ?? '';
          if (bio.isNotEmpty) _artistBio = bio;
        });
      }
    });

    // 2. 首屏拉取 Top 50 代表作
    try {
      final songs = await OnlineMusicService.fetchArtistTopSongs(
        _artistId,
        artistName: widget.artistName,
      );
      if (mounted) {
        setState(() {
          _tracks = songs.isNotEmpty ? songs : List.from(presetArtist.tracks);
          if (_totalSongCount == 0) _totalSongCount = _tracks.length;
          _offset = _tracks.length;
          _isLoading = false;
          _hasMore = _tracks.length >= 50 && _artistId.isNotEmpty;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _tracks = List.from(presetArtist.tracks);
          _isLoading = false;
          _hasMore = false;
        });
      }
    }
  }

  Future<void> _loadMoreTracks() async {
    if (_isLoadingMore || !_hasMore || _artistId.isEmpty) return;
    setState(() => _isLoadingMore = true);

    try {
      final res = await OnlineMusicService.fetchArtistAllSongs(
        _artistId,
        offset: _offset,
        limit: 50,
      );
      if (mounted) {
        final newTracks = res['tracks'] as List<Track>? ?? [];
        final total = (res['total'] as num?)?.toInt() ?? 0;
        final more = res['more'] == true;

        final existingIds = _tracks.map((t) => t.id).toSet();
        final uniqueNew =
            newTracks.where((t) => !existingIds.contains(t.id)).toList();

        setState(() {
          _tracks.addAll(uniqueNew);
          if (total > 0) _totalSongCount = total;
          _offset += newTracks.length;
          _hasMore = more && newTracks.isNotEmpty;
          _isLoadingMore = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingMore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final presetArtist = getArtistProfileByName(widget.artistName);
    final avatarToUse =
        _artistAvatar.isNotEmpty ? _artistAvatar : presetArtist.avatarUrl;
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);

    // 使用 ListView.builder 保持按需虚拟化渲染，同时兼容既有测试对 ListView 类型的检查
    final int itemCount = _isLoading ? 2 : 1 + _tracks.length + 1;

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
          widget.artistName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
      ),
      body: ListView.builder(
        controller: _scrollController,
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPad),
        itemCount: itemCount,
        itemBuilder: (context, index) {
          // 0: 歌手资料头 + 作品列表标题栏
          if (index == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SoftCard(
                  padding: const EdgeInsets.all(20),
                  child: Row(
                    children: [
                      MellowAvatar(radius: 36, url: avatarToUse),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    widget.artistName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 18,
                                      fontWeight: FontWeight.bold,
                                      color: theme.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Icon(Icons.verified_rounded,
                                    size: 14, color: theme.accentColor),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              _tracks.isNotEmpty
                                  ? '已收录 ${_tracks.length} 首${_totalSongCount > _tracks.length ? " · 全量曲库 $_totalSongCount 首" : " · 官方实时榜"}'
                                  : (_artistBio.isNotEmpty
                                      ? _artistBio
                                      : presetArtist.bio),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 11.5, color: theme.textMuted),
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              children: [
                                SoftButton(
                                  key: const Key('artist_follow_button'),
                                  label: _isFollowing ? '已关注' : '+ 关注',
                                  isActive: _isFollowing,
                                  isPill: true,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 6),
                                  onTap: _toggleFollow,
                                ),
                                SoftButton(
                                  label: '播放热门',
                                  icon: Icons.play_arrow_rounded,
                                  isPill: true,
                                  isActive: true,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 6),
                                  onTap: () {
                                    if (_tracks.isNotEmpty) {
                                      player.playPlaylist(_tracks,
                                          startIndex: 0);
                                    } else if (presetArtist.tracks.isNotEmpty) {
                                      player.playPlaylist(presetArtist.tracks,
                                          startIndex: 0);
                                    } else {
                                      ScaffoldMessenger.maybeOf(context)
                                          ?.showSnackBar(
                                        const SnackBar(
                                          content: Text('正在拉取歌手代表作，请稍候...'),
                                          duration: Duration(seconds: 1),
                                          behavior: SnackBarBehavior.floating,
                                        ),
                                      );
                                    }
                                  },
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '全部作品清单',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                    if (!_isLoading)
                      Text(
                        '已呈现 ${_tracks.length} 首${_totalSongCount > _tracks.length ? " / 共 $_totalSongCount 首" : ""}',
                        style: TextStyle(
                            fontSize: 12, color: theme.textMuted),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
              ],
            );
          }

          if (_isLoading) {
            return const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: CircularProgressIndicator(),
              ),
            );
          }

          final trackIdx = index - 1;
          if (trackIdx < _tracks.length) {
            final t = _tracks[trackIdx];
            return MobileTrackTile(
              track: t,
              rankIndex: trackIdx,
              onTap: () => player.playPlaylist(_tracks, startIndex: trackIdx),
            );
          }

          // Footer 加载状态
          if (_isLoadingMore) {
            return const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 8),
                    Text(
                      '滑动加载更多歌手曲目...',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ],
                ),
              ),
            );
          }

          if (_tracks.isNotEmpty) {
            if (_hasMore) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Center(
                  child: SoftButton(
                    label: '加载更多作品',
                    icon: Icons.expand_more_rounded,
                    isPill: true,
                    onTap: _loadMoreTracks,
                  ),
                ),
              );
            }
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: Text(
                  '已加载全部 ${_tracks.length} 首作品',
                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                ),
              ),
            );
          }

          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 32),
            child: Center(
              child: Text(
                '暂无可播放作品',
                style: TextStyle(fontSize: 13, color: theme.textMuted),
              ),
            ),
          );
        },
      ),
    );
  }
}
