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

/// 官方四大核心权威榜单配置
final desktopCoreCharts = [
  {
    'title': '飙升榜',
    'desc': '近24小时全网播放量暴涨',
    'update': '每日09:00更新 · 100首',
    'badge': 'HOT',
    'gradient': const [Color(0xFFFF3366), Color(0xFFFF655B)],
    'icon': Icons.trending_up_rounded,
  },
  {
    'title': '热歌榜',
    'desc': '全平台亿级收听总榜单',
    'update': '每周四更新 · 200首',
    'badge': 'TOP',
    'gradient': const [Color(0xFFFF7A00), Color(0xFFFFB800)],
    'icon': Icons.local_fire_department_rounded,
  },
  {
    'title': '新歌榜',
    'desc': '全球华语精选新锐单曲首发',
    'update': '每日更新 · 100首',
    'badge': 'NEW',
    'gradient': const [Color(0xFF00C6FF), Color(0xFF0072FF)],
    'icon': Icons.auto_awesome_rounded,
  },
  {
    'title': '原创榜',
    'desc': '独立音乐人先锋代表作',
    'update': '每周五更新 · 50首',
    'badge': 'ORIGIN',
    'gradient': const [Color(0xFF8A2387), Color(0xFFE94057)],
    'icon': Icons.album_rounded,
  },
];

/// 3. 官方巅峰榜 (ToplistView - 接入全网实时动态榜单，CustomScrollView + SliverGrid 惰性渲染)
class DesktopToplistView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopToplistView({super.key, required this.onNavigate});

  @override
  State<DesktopToplistView> createState() => _DesktopToplistViewState();
}

class _DesktopToplistViewState extends State<DesktopToplistView> {
  final Map<String, List<Track>> _liveToplists = {};
  List<Map<String, dynamic>> _allToplists = [];
  String _selectedCategory = '全部榜单';
  bool _isLoadingAllToplists = false;
  String? _loadingChartName;

  final List<String> _categories = const [
    '全部榜单',
    '官方权威榜',
    '精选特色榜',
    '全球潮流榜',
  ];

  @override
  void initState() {
    super.initState();
    _loadLiveToplists();
    _loadAllToplists();
  }

  void _loadLiveToplists() {
    if (AudioPlayerService.isRunningInTest) {
      for (final chart in ['飙升榜', '热歌榜', '新歌榜', '原创榜']) {
        if (toplistTracksMap.containsKey(chart)) {
          _liveToplists[chart] = List.from(toplistTracksMap[chart]!);
        }
      }
      return;
    }
    for (final chart in ['飙升榜', '热歌榜', '新歌榜', '原创榜']) {
      OnlineMusicService.fetchToplistTracks(chart, limit: 20).then((tracks) {
        if (mounted && tracks.isNotEmpty) {
          setState(() {
            _liveToplists[chart] = tracks;
          });
        }
      });
    }
  }

  void _loadAllToplists() async {
    if (AudioPlayerService.isRunningInTest) return;
    setState(() => _isLoadingAllToplists = true);
    final list = await OnlineMusicService.fetchAllToplists();
    if (mounted) {
      setState(() {
        _allToplists = list;
        _isLoadingAllToplists = false;
      });
    }
  }

  List<Map<String, dynamic>> get _filteredToplists {
    if (_selectedCategory == '全部榜单') return _allToplists;
    if (_selectedCategory == '官方权威榜') {
      return _allToplists.where((c) {
        final n = c['name']?.toString() ?? '';
        return n.contains('飙升') ||
            n.contains('新歌') ||
            n.contains('热歌') ||
            n.contains('原创') ||
            n.contains('黑胶') ||
            n.contains('风向') ||
            n.contains('合伙人') ||
            n.contains('分享') ||
            n.contains('热度');
      }).toList();
    }
    if (_selectedCategory == '精选特色榜') {
      return _allToplists.where((c) {
        final n = c['name']?.toString() ?? '';
        return n.contains('电音') ||
            n.contains('说唱') ||
            n.contains('摇滚') ||
            n.contains('国风') ||
            n.contains('民谣') ||
            n.contains('ACG') ||
            n.contains('古典') ||
            n.contains('KTV') ||
            n.contains('DJ') ||
            n.contains('识曲');
      }).toList();
    }
    if (_selectedCategory == '全球潮流榜') {
      return _allToplists.where((c) {
        final n = c['name']?.toString() ?? '';
        return n.contains('Billboard') ||
            n.contains('UK') ||
            n.contains('Oricon') ||
            n.contains('欧美') ||
            n.contains('日本') ||
            n.contains('韩语') ||
            n.contains('日语') ||
            n.contains('法国') ||
            n.contains('俄语') ||
            n.contains('泰语') ||
            n.contains('Beatport');
      }).toList();
    }
    return _allToplists;
  }

  void _playChart(Map<String, dynamic> c) async {
    final chartId = c['id']?.toString() ?? '';
    final chartName = c['name']?.toString() ?? '排行榜';
    final player = context.read<AudioPlayerService>();

    if (_liveToplists.containsKey(chartName) && _liveToplists[chartName]!.isNotEmpty) {
      player.playPlaylist(_liveToplists[chartName]!, startIndex: 0);
      return;
    }

    setState(() => _loadingChartName = chartName);
    final tracks = await OnlineMusicService.fetchToplistTracks(chartId.isNotEmpty ? chartId : chartName);
    if (mounted) {
      setState(() => _loadingChartName = null);
      if (tracks.isNotEmpty) {
        setState(() {
          _liveToplists[chartName] = tracks;
        });
        player.playPlaylist(tracks, startIndex: 0);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final coreCharts = desktopCoreCharts;
    final filteredList = _filteredToplists;

    return LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = (constraints.maxWidth - 64).clamp(240.0, 2400.0);
        final crossAxisCount = contentWidth >= 1400
            ? 4
            : (contentWidth >= 760 ? 2 : 1);
        const cardHeight = 180.0;
        const coverSize = 156.0;

        return CustomScrollView(
          physics: const BouncingScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 24, 32, 20),
              sliver: SliverToBoxAdapter(
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 16,
                  runSpacing: 12,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('官方巅峰排行榜', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                        const SizedBox(height: 4),
                        Text('汇聚全网多源权威数据，实时追踪流行脉搏', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                      ],
                    ),
                    SoftButton(
                      label: '播放全部榜单',
                      icon: Icons.play_arrow_rounded,
                      isActive: true,
                      isPill: true,
                      onTap: () {
                        final allTracks = <Track>[];
                        final ids = <String>{};
                        for (final c in ['飙升榜', '热歌榜', '新歌榜', '原创榜']) {
                          final list = _liveToplists[c] ?? toplistTracksMap[c] ?? [];
                          for (final t in list) {
                            if (ids.add(t.id)) allTracks.add(t);
                          }
                        }
                        if (allTracks.isNotEmpty) {
                          player.playPlaylist(allTracks);
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),

            // 1. 四大核心官方权威榜单 (SliverGrid)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: crossAxisCount,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                  mainAxisExtent: cardHeight,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, idx) {
                    final c = coreCharts[idx];
                    final gradientColors = c['gradient'] as List<Color>;
                    final iconData = c['icon'] as IconData;
                    final chartTitle = c['title'] as String;
                    final chartTracks = _liveToplists[chartTitle] ??
                        (AudioPlayerService.isRunningInTest ? (toplistTracksMap[chartTitle] ?? const <Track>[]) : const <Track>[]);

                    return SoftCard(
                      padding: const EdgeInsets.all(12),
                      borderRadius: MellowRadii.borderR20,
                      onTap: () => widget.onNavigate('toplist_detail', chartTitle),
                      child: Row(
                        children: [
                          Container(
                            width: coverSize,
                            height: coverSize,
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                colors: gradientColors,
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                              ),
                              borderRadius: MellowRadii.borderR16,
                              boxShadow: [
                                BoxShadow(
                                  color: gradientColors[0].withValues(alpha: 0.35),
                                  blurRadius: 14,
                                  offset: const Offset(0, 6),
                                ),
                              ],
                            ),
                            child: Stack(
                              children: [
                                Positioned(
                                  right: -8,
                                  bottom: -8,
                                  child: Icon(iconData, size: 76, color: Colors.white.withValues(alpha: 0.16)),
                                ),
                                Padding(
                                  padding: const EdgeInsets.all(12),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: Colors.white.withValues(alpha: 0.25),
                                          borderRadius: MellowRadii.borderPill,
                                        ),
                                        child: Text(
                                          c['badge'] as String,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.bold,
                                            letterSpacing: 0.8,
                                          ),
                                        ),
                                      ),
                                      Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            c['title'] as String,
                                            style: const TextStyle(
                                              fontSize: 19,
                                              fontWeight: FontWeight.w900,
                                              color: Colors.white,
                                              letterSpacing: 1,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            c['update'] as String,
                                            style: TextStyle(fontSize: 10.5, color: Colors.white.withValues(alpha: 0.85)),
                                          ),
                                        ],
                                      ),
                                      Align(
                                        alignment: Alignment.bottomRight,
                                        child: GestureDetector(
                                          onTap: () {
                                            if (chartTracks.isNotEmpty) {
                                              player.playPlaylist(chartTracks, startIndex: 0);
                                            }
                                          },
                                          child: Container(
                                            width: 32,
                                            height: 32,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: Colors.white.withValues(alpha: 0.95),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: Colors.black.withValues(alpha: 0.2),
                                                  blurRadius: 8,
                                                  offset: const Offset(0, 2),
                                                ),
                                              ],
                                            ),
                                            child: Icon(Icons.play_arrow_rounded, color: gradientColors[0], size: 20),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: List.generate(chartTracks.length.clamp(0, 5), (i) {
                                final t = chartTracks[i];
                                final rank = i + 1;
                                final Color rankColor = rank == 1
                                    ? const Color(0xFFFFB800)
                                    : rank == 2
                                        ? const Color(0xFF94A3B8)
                                        : rank == 3
                                            ? const Color(0xFFCD7F32)
                                            : theme.textMuted;

                                return InkWell(
                                  onTap: () => player.playPlaylist(chartTracks, startIndex: i),
                                  borderRadius: BorderRadius.circular(6),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                                    child: Row(
                                      children: [
                                        SizedBox(
                                          width: 18,
                                          child: Text(
                                            '$rank',
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: rank <= 3 ? FontWeight.w900 : FontWeight.bold,
                                              color: rankColor,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        Expanded(
                                          flex: 6,
                                          child: Text(
                                            t.title,
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: rank <= 3 ? FontWeight.w600 : FontWeight.normal,
                                              color: theme.textPrimary,
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Flexible(
                                          flex: 4,
                                          child: Text(
                                            t.artist,
                                            style: TextStyle(fontSize: 11, color: theme.textMuted),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        Icon(
                                          Icons.play_circle_fill_rounded,
                                          size: 15,
                                          color: theme.accentColor.withValues(alpha: 0.65),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              }),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                  childCount: coreCharts.length,
                ),
              ),
            ),

            // 2. 全量 60+ 权威与特色榜单分区头部
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 36, 32, 20),
              sliver: SliverToBoxAdapter(
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 16,
                  runSpacing: 12,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '全网官方权威与特色榜单 (${filteredList.length})',
                          style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: theme.textPrimary),
                        ),
                        const SizedBox(height: 4),
                        Text('点击任意榜单立即加载并直接播放', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                      ],
                    ),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: _categories.map((cat) {
                          final isSel = _selectedCategory == cat;
                          return Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: SoftButton(
                              label: cat,
                              isActive: isSel,
                              isPill: true,
                              onTap: () => setState(() => _selectedCategory = cat),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            if (_isLoadingAllToplists && filteredList.isEmpty)
              const SliverToBoxAdapter(
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.all(48.0),
                    child: CircularProgressIndicator(),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
                sliver: SliverGrid(
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 210,
                    crossAxisSpacing: 16,
                    mainAxisSpacing: 16,
                    childAspectRatio: 0.78,
                  ),
                  delegate: SliverChildBuilderDelegate(
                    (context, idx) {
                      final c = filteredList[idx];
                      final name = c['name']?.toString() ?? '官方榜单';
                      final cover = c['coverImgUrl']?.toString() ?? '';
                      final freq = c['updateFrequency']?.toString() ?? '每日更新';
                      final isCurrentLoading = _loadingChartName == name;

                      return SoftCard(
                        padding: const EdgeInsets.all(10),
                        borderRadius: MellowRadii.borderR16,
                        onTap: () {
                          final id = c['id']?.toString() ?? '';
                          widget.onNavigate('toplist_detail', '$id:::$name:::$cover:::$freq');
                        },
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Stack(
                                children: [
                                  Positioned.fill(
                                    child: ClipRRect(
                                      borderRadius: MellowRadii.borderR12,
                                      child: MellowImage(
                                        url: cover,
                                        width: double.infinity,
                                        height: double.infinity,
                                        fit: BoxFit.cover,
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    top: 6,
                                    right: 6,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(alpha: 0.6),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        freq,
                                        style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w500),
                                      ),
                                    ),
                                  ),
                                  Positioned(
                                    bottom: 6,
                                    right: 6,
                                    child: GestureDetector(
                                      onTap: () => _playChart(c),
                                      child: Container(
                                        width: 32,
                                        height: 32,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: theme.accentColor,
                                          boxShadow: [
                                            BoxShadow(
                                              color: Colors.black.withValues(alpha: 0.25),
                                              blurRadius: 6,
                                            ),
                                          ],
                                        ),
                                        child: isCurrentLoading
                                            ? const Padding(
                                                padding: EdgeInsets.all(8),
                                                child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                                              )
                                            : const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 20),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              name,
                              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.bold, color: theme.textPrimary),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 2),
                            Text(
                              freq,
                              style: TextStyle(fontSize: 11, color: theme.textMuted),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      );
                    },
                    childCount: filteredList.length,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
