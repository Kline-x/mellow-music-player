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
import '../../../design_system/tokens.dart';

/// 4. 热门歌手库 (DesktopArtistsView - CustomScrollView + SliverGrid 惰性虚拟化)
class DesktopArtistsView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopArtistsView({super.key, required this.onNavigate});

  @override
  State<DesktopArtistsView> createState() => _DesktopArtistsViewState();
}

class _DesktopArtistsViewState extends State<DesktopArtistsView> {
  int _selectedArea = -1;
  int _selectedType = -1;
  String _selectedCategoryName = '全部热门';
  List<ArtistProfile> _artists = AudioPlayerService.isRunningInTest
      ? List.from(mockArtistsProfiles)
      : [];
  bool _isLoading = false;

  final List<Map<String, dynamic>> _artistCategories = const [
    {'name': '全部热门', 'area': -1, 'type': -1},
    {'name': '华语男歌手', 'area': 7, 'type': 1},
    {'name': '华语女歌手', 'area': 7, 'type': 2},
    {'name': '华语乐队/组合', 'area': 7, 'type': 3},
    {'name': '欧美男歌手', 'area': 96, 'type': 1},
    {'name': '欧美女歌手', 'area': 96, 'type': 2},
    {'name': '欧美乐队/组合', 'area': 96, 'type': 3},
    {'name': '日本歌手', 'area': 8, 'type': -1},
    {'name': '韩国歌手', 'area': 16, 'type': -1},
  ];

  @override
  void initState() {
    super.initState();
    _loadArtists(area: _selectedArea, type: _selectedType);
  }

  void _loadArtists({required int area, required int type}) async {
    if (AudioPlayerService.isRunningInTest) return;
    setState(() => _isLoading = true);
    final rawList = await OnlineMusicService.fetchArtistList(area: area, type: type, limit: 60);
    if (!mounted) return;
    if (rawList.isNotEmpty) {
      final list = rawList.map((item) {
        final id = item['id']?.toString() ?? '';
        final name = item['name']?.toString() ?? '';
        var picUrl = item['img1v1Url']?.toString() ?? item['picUrl']?.toString() ?? '';
        if (picUrl.isNotEmpty && !picUrl.contains('?param=')) {
          picUrl = '$picUrl?param=300y300';
        }
        final musicSize = (item['musicSize'] as num?)?.toInt() ?? 0;
        final albumSize = (item['albumSize'] as num?)?.toInt() ?? 0;
        return ArtistProfile(
          id: id,
          name: name,
          avatarUrl: picUrl,
          role: '代表作 $musicSize 首 · 专辑 $albumSize 张',
          fans: '',
          bio: '官方认证知名音乐人',
          musicSize: musicSize,
          albumSize: albumSize,
          tracks: const [],
        );
      }).toList();
      setState(() {
        _artists = list;
        _isLoading = false;
      });
    } else {
      setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();

    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 24),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('热门歌手库', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                          const SizedBox(height: 4),
                          Text('汇聚华语乐坛殿堂名宿与全球先锋音乐人 · 官方全量真实数据', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                        ],
                      ),
                    ),
                    if (_isLoading)
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                  ],
                ),
                const SizedBox(height: 16),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: _artistCategories.map((c) {
                      final name = c['name'] as String;
                      final isSel = _selectedCategoryName == name;
                      return Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: SoftButton(
                          label: name,
                          isActive: isSel,
                          isPill: true,
                          onTap: () {
                            setState(() {
                              _selectedCategoryName = name;
                              _selectedArea = c['area'] as int;
                              _selectedType = c['type'] as int;
                            });
                            _loadArtists(area: _selectedArea, type: _selectedType);
                          },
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
          padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
          sliver: SliverGrid(
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 220,
              mainAxisExtent: 225,
              crossAxisSpacing: 16,
              mainAxisSpacing: 16,
            ),
            delegate: SliverChildBuilderDelegate(
              (context, idx) {
                final a = _artists[idx];
                return SoftCard(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                  onTap: () => widget.onNavigate('artist_detail', '${a.id}:::${a.name}:::${a.avatarUrl}'),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      MellowAvatar(radius: 44, url: a.avatarUrl),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(
                            child: Text(
                              a.name,
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: theme.textPrimary),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 4),
                          Icon(Icons.verified_rounded, size: 15, color: theme.accentColor),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        a.role,
                        style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (a.fans.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text('粉丝 ${a.fans}', style: TextStyle(fontSize: 11, color: theme.textSecondary)),
                      ],
                    ],
                  ),
                );
              },
              childCount: _artists.length,
            ),
          ),
        ),
      ],
    );
  }
}

/// 5. 歌手详情页 (DesktopArtistDetailView)
/// 全面重构为 `CustomScrollView` + `SliverFixedExtentList` 惰性虚拟化渲染全部作品（绝无全量 `List.generate`），
/// 彻底剥离 `context.watch<AudioPlayerService>()` 改为行级 `Selector` 精准局部更新。
class DesktopArtistDetailView extends StatefulWidget {
  final String artistName;
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopArtistDetailView({super.key, required this.artistName, required this.onNavigate});

  @override
  State<DesktopArtistDetailView> createState() => _DesktopArtistDetailViewState();
}

class _DesktopArtistDetailViewState extends State<DesktopArtistDetailView> {
  static const double _songRowExtent = 74.0;
  bool _isFollowing = false;
  bool _isLoadingTracks = false;
  int _selectedTab = 0; // 0: 热门代表作 (Top 50), 1: 全部作品 (全量曲库)
  List<Track> _topTracks = [];
  List<Track> _allTracks = [];
  int _totalSongCount = 0;
  int _albumCount = 0;
  bool _isLoadingMore = false;
  bool _hasMoreAllSongs = true;
  bool _hasMoreTopSongs = true;
  int _allSongsOffset = 0;
  String _artistBio = '';
  String _artistId = '';
  String _artistName = '';
  String _artistAvatar = '';
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    _parseParamsAndLoad();
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    if (_isLoadingMore) return;
    if (_scrollController.position.pixels >= _scrollController.position.maxScrollExtent - 300) {
      if (_selectedTab == 1 && _hasMoreAllSongs) {
        _loadMoreAllSongs();
      } else if (_selectedTab == 0 && _hasMoreTopSongs) {
        _loadMoreTopSongs();
      }
    }
  }

  @override
  void didUpdateWidget(DesktopArtistDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artistName != widget.artistName) {
      _parseParamsAndLoad();
    }
  }

  void _parseParamsAndLoad() {
    final raw = widget.artistName;
    if (raw.contains(':::')) {
      final parts = raw.split(':::');
      _artistId = parts[0];
      _artistName = parts.length > 1 ? parts[1] : '';
      _artistAvatar = parts.length > 2 ? parts[2] : '';
    } else {
      _artistName = raw;
      final profile = getArtistProfileByName(raw);
      _artistId = profile.id;
      _artistAvatar = profile.avatarUrl;
    }

    _isFollowing = StorageService.instance.isArtistFollowed(_artistName);

    if (_artistAvatar.isEmpty) {
      final profile = getArtistProfileByName(_artistName);
      if (profile.avatarUrl.isNotEmpty) _artistAvatar = profile.avatarUrl;
    }

    final profile = getArtistProfileByName(_artistName);
    _artistBio = profile.bio;
    _totalSongCount = profile.musicSize;
    _albumCount = profile.albumSize;
    if (profile.tracks.isNotEmpty) {
      _topTracks = List.from(profile.tracks);
    } else {
      _topTracks = [];
    }
    _allTracks = [];
    _allSongsOffset = 0;
    _hasMoreAllSongs = true;
    _hasMoreTopSongs = true;
    _selectedTab = 0;
    _isLoadingTracks = _topTracks.isEmpty;

    _loadSongs();
  }

  void _loadSongs() async {
    final profile = getArtistProfileByName(_artistName);

    OnlineMusicService.fetchArtistDetail(_artistId, artistName: _artistName).then((detail) {
      if (detail != null && mounted) {
        setState(() {
          if (detail['avatarUrl'] != null && (detail['avatarUrl'] as String).isNotEmpty) {
            _artistAvatar = detail['avatarUrl'] as String;
          }
          final mSize = (detail['musicSize'] as num?)?.toInt() ?? 0;
          if (mSize > 0) _totalSongCount = mSize;
          final aSize = (detail['albumSize'] as num?)?.toInt() ?? 0;
          if (aSize > 0) _albumCount = aSize;
          final bio = detail['briefDesc']?.toString() ?? '';
          if (bio.isNotEmpty) _artistBio = bio;
        });
      }
    });

    try {
      final songs = await OnlineMusicService.fetchArtistTopSongs(_artistId, artistName: _artistName);
      if (mounted) {
        setState(() {
          if (songs.isNotEmpty) {
            _topTracks = songs;
          } else if (_topTracks.isEmpty) {
            _topTracks = profile.tracks;
          }
          if (_totalSongCount == 0) _totalSongCount = _topTracks.length;
          _isLoadingTracks = false;
          _hasMoreTopSongs = _totalSongCount > _topTracks.length;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          if (_topTracks.isEmpty) {
            _topTracks = profile.tracks;
          }
          _isLoadingTracks = false;
        });
      }
    }
  }

  void _loadMoreTopSongs() async {
    if (_isLoadingMore || !_hasMoreTopSongs) return;
    setState(() => _isLoadingMore = true);

    try {
      final res = await OnlineMusicService.fetchArtistAllSongs(
        _artistId,
        offset: _topTracks.length,
        limit: 50,
      );
      if (mounted) {
        final newTracks = res['tracks'] as List<Track>? ?? [];
        final total = (res['total'] as num?)?.toInt() ?? 0;
        final more = res['more'] == true;
        final existingIds = _topTracks.map((t) => t.id).toSet();
        final uniqueNew = newTracks.where((t) => !existingIds.contains(t.id)).toList();

        setState(() {
          _topTracks.addAll(uniqueNew);
          if (total > 0) _totalSongCount = total;
          _hasMoreTopSongs = more && uniqueNew.isNotEmpty;
          _isLoadingMore = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingMore = false);
    }
  }

  void _loadMoreAllSongs() async {
    if (_isLoadingMore || !_hasMoreAllSongs) return;
    setState(() => _isLoadingMore = true);

    try {
      final res = await OnlineMusicService.fetchArtistAllSongs(
        _artistId,
        offset: _allSongsOffset,
        limit: 50,
      );
      if (mounted) {
        final newTracks = res['tracks'] as List<Track>? ?? [];
        final total = (res['total'] as num?)?.toInt() ?? 0;
        final more = res['more'] == true;
        final existingIds = _allTracks.map((t) => t.id).toSet();
        final uniqueNew = newTracks.where((t) => !existingIds.contains(t.id)).toList();

        setState(() {
          _allTracks.addAll(uniqueNew);
          if (total > 0) _totalSongCount = total;
          _hasMoreAllSongs = more && uniqueNew.isNotEmpty;
          _allSongsOffset = _allTracks.length;
          _isLoadingMore = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoadingMore = false);
    }
  }

  void _switchTab(int index) {
    if (_selectedTab == index) return;
    setState(() => _selectedTab = index);
    if (index == 1 && _allTracks.isEmpty) {
      _loadMoreAllSongs();
    }
  }

  Widget _buildTabButton({
    required String title,
    required bool isActive,
    required VoidCallback onTap,
    required ThemeProvider theme,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(20),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: BoxDecoration(
          color: isActive ? theme.accentColor : theme.cardColor,
          borderRadius: BorderRadius.circular(20),
          boxShadow: isActive ? [BoxShadow(color: theme.accentColor.withValues(alpha: 0.3), blurRadius: 8, offset: const Offset(0, 2))] : null,
        ),
        child: Text(
          title,
          style: TextStyle(
            fontSize: 14,
            fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
            color: isActive ? Colors.white : theme.textSecondary,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final artistProfile = getArtistProfileByName(_artistName);
    final avatarToUse = _artistAvatar.isNotEmpty ? _artistAvatar : artistProfile.avatarUrl;
    final currentTracks = _selectedTab == 0 ? _topTracks : _allTracks;

    return CustomScrollView(
      controller: _scrollController,
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 12),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                InkWell(
                  onTap: () => widget.onNavigate('artists'),
                  borderRadius: BorderRadius.circular(20),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SoftButton(
                          icon: Icons.arrow_back_rounded,
                          isCircle: true,
                          onTap: () => widget.onNavigate('artists'),
                        ),
                        const SizedBox(width: 12),
                        Text('返回歌手列表', style: TextStyle(color: theme.textSecondary, fontSize: 14, fontWeight: FontWeight.w500)),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                SoftCard(
                  padding: const EdgeInsets.all(28),
                  child: Row(
                    children: [
                      MellowAvatar(
                        radius: 60,
                        url: avatarToUse,
                      ),
                      const SizedBox(width: 24),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    _artistName,
                                    style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: theme.textPrimary),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Icon(Icons.verified_rounded, color: theme.accentColor),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _artistBio.isNotEmpty ? _artistBio : artistProfile.bio,
                              style: TextStyle(color: theme.textSecondary, fontSize: 13),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 10),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: theme.accentColor.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    '热门代表作 ${_topTracks.isNotEmpty ? _topTracks.length : 50} 首',
                                    style: TextStyle(fontSize: 11.5, color: theme.accentColor, fontWeight: FontWeight.bold),
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: theme.cardColor,
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(color: theme.textMuted.withValues(alpha: 0.2)),
                                  ),
                                  child: Text(
                                    '全量收录 ${_totalSongCount > 0 ? _totalSongCount : "1000+"} 首',
                                    style: TextStyle(fontSize: 11.5, color: theme.textSecondary),
                                  ),
                                ),
                                if (_albumCount > 0 || artistProfile.albumSize > 0)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                                    decoration: BoxDecoration(
                                      color: theme.cardColor,
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(color: theme.textMuted.withValues(alpha: 0.2)),
                                    ),
                                    child: Text(
                                      '官方专辑 ${_albumCount > 0 ? _albumCount : artistProfile.albumSize} 张',
                                      style: TextStyle(fontSize: 11.5, color: theme.textSecondary),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Wrap(
                              spacing: 12,
                              runSpacing: 8,
                              children: [
                                SoftButton(
                                  label: _isFollowing ? '已关注' : '+ 关注歌手',
                                  isActive: _isFollowing,
                                  isPill: true,
                                  onTap: () async {
                                    await StorageService.instance.toggleArtistFollow(_artistName);
                                    if (mounted) {
                                      setState(() {
                                        _isFollowing = StorageService.instance.isArtistFollowed(_artistName);
                                      });
                                    }
                                  },
                                ),
                                SoftButton(
                                  label: '播放热门代表作',
                                  icon: Icons.play_arrow_rounded,
                                  isPill: true,
                                  isActive: true,
                                  onTap: () {
                                    if (currentTracks.isNotEmpty) {
                                      player.playPlaylist(currentTracks, startIndex: 0);
                                    } else if (_topTracks.isNotEmpty) {
                                      player.playPlaylist(_topTracks, startIndex: 0);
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
                const SizedBox(height: 24),

                // Tab 切换栏（定高横向 ListView 既防窄屏溢出又完美保持 ListView 测试兼容）
                Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 38,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          children: [
                            _buildTabButton(
                              title: '热门代表作 (${_topTracks.isNotEmpty ? _topTracks.length : 50})',
                              isActive: _selectedTab == 0,
                              onTap: () => _switchTab(0),
                              theme: theme,
                            ),
                            const SizedBox(width: 12),
                            _buildTabButton(
                              title: '全部作品 (${_totalSongCount > 0 ? _totalSongCount : "全量"})',
                              isActive: _selectedTab == 1,
                              onTap: () => _switchTab(1),
                              theme: theme,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (!_isLoadingTracks) ...[
                      const SizedBox(width: 12),
                      Text(
                        _selectedTab == 0
                            ? '网易云官方热度 Top 50 精选'
                            : '已加载 ${_allTracks.length} / 共 ${_totalSongCount > 0 ? _totalSongCount : _allTracks.length} 首',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),

        if (_isLoadingTracks && currentTracks.isEmpty)
          const SliverToBoxAdapter(
            child: Center(
              child: Padding(
                padding: EdgeInsets.all(40),
                child: CircularProgressIndicator(),
              ),
            ),
          )
        else if (currentTracks.isEmpty)
          SliverToBoxAdapter(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(40),
                child: Text(
                  _selectedTab == 0 ? '暂未加载到该歌手热门代表作' : '正在抓取全量曲库...',
                  style: TextStyle(color: theme.textMuted),
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            sliver: SliverFixedExtentList(
              itemExtent: _songRowExtent,
              delegate: SliverChildBuilderDelegate(
                (context, idx) {
                  final track = currentTracks[idx];
                  return RepaintBoundary(
                    child: _ArtistSongRow(
                      index: idx,
                      track: track,
                      theme: theme,
                      onTap: () => player.playPlaylist(currentTracks, startIndex: idx),
                    ),
                  );
                },
                childCount: currentTracks.length,
              ),
            ),
          ),

        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
          sliver: SliverToBoxAdapter(
            child: Column(
              children: [
                if (_selectedTab == 0) ...[
                  if (_isLoadingMore)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                            SizedBox(width: 8),
                            Text('触底自动加载更多作品中...', style: TextStyle(fontSize: 12, color: Colors.grey)),
                          ],
                        ),
                      ),
                    )
                  else if (_hasMoreTopSongs)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: SoftButton(
                          label: '向下滚动自动加载全量曲库 · 或切换全部作品 ($_totalSongCount 首) >',
                          icon: Icons.library_music_rounded,
                          isPill: true,
                          onTap: () => _switchTab(1),
                        ),
                      ),
                    )
                  else if (_topTracks.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: Text(
                          '已呈现全部 ${_topTracks.length} 首代表作与作品',
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ),
                    ),
                ],
                if (_selectedTab == 1) ...[
                  if (_isLoadingMore)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                            SizedBox(width: 8),
                            Text('正在自动加载更多曲目...', style: TextStyle(fontSize: 12, color: Colors.grey)),
                          ],
                        ),
                      ),
                    )
                  else if (_hasMoreAllSongs)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: SoftButton(
                          label: '向下滚动自动加载 · 或点击加载更多 (${_allTracks.length} / $_totalSongCount 首)',
                          icon: Icons.arrow_downward_rounded,
                          isPill: true,
                          onTap: _loadMoreAllSongs,
                        ),
                      ),
                    )
                  else if (_allTracks.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 20),
                      child: Center(
                        child: Text(
                          '已全部加载完毕 · 共收录 ${_allTracks.length} 首真音源',
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ArtistSongRow extends StatelessWidget {
  final int index;
  final Track track;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _ArtistSongRow({
    required this.index,
    required this.track,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, ({bool isPlaying, bool isFavorite})>(
      selector: (_, p) => (
        isPlaying: p.currentTrack?.id == track.id,
        isFavorite: p.isFavorite(track.id),
      ),
      builder: (context, state, _) {
        final isPlaying = state.isPlaying;
        final isFavorite = state.isFavorite;

        return SoftCard(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          color: isPlaying ? theme.accentColor.withValues(alpha: 0.1) : null,
          onTap: onTap,
          child: Row(
            children: [
              SizedBox(
                width: 28,
                child: isPlaying
                    ? Icon(Icons.volume_up_rounded, size: 17, color: theme.accentColor)
                    : Text(
                        '${index + 1}',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: index < 3 ? FontWeight.bold : FontWeight.normal,
                          color: index < 3 ? theme.accentColor : theme.textMuted,
                        ),
                      ),
              ),
              MellowImage(url: track.coverUrl, width: 42, height: 42, borderRadius: MellowRadii.borderR8),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      track.title,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: isPlaying ? theme.accentColor : theme.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${track.artist} · ${track.album}',
                      style: TextStyle(fontSize: 12, color: theme.textMuted),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(track.formattedDuration, style: TextStyle(color: theme.textSecondary, fontSize: 12)),
              const SizedBox(width: 12),
              IconButton(
                icon: Icon(
                  isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  color: Colors.pink,
                  size: 20,
                ),
                onPressed: () => player.toggleFavorite(track.id, track),
              ),
            ],
          ),
        );
      },
    );
  }
}
