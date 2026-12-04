import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import 'mobile_nav_args.dart';

/// 巅峰排行榜二级页 (MobileToplistPage)
class MobileToplistPage extends StatefulWidget {
  final VoidCallback onBack;
  final Function(String chartName)? onSelectToplist;

  const MobileToplistPage({
    super.key,
    required this.onBack,
    this.onSelectToplist,
  });

  @override
  State<MobileToplistPage> createState() => _MobileToplistPageState();
}

class _MobileToplistPageState extends State<MobileToplistPage> {
  final charts = const ['飙升榜', '热歌榜', '新歌榜', '原创榜'];
  final Map<String, List<Track>> _liveToplists = {};
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadToplists();
  }

  Future<void> _loadToplists() async {
    await Future.wait(
      charts.map((chart) async {
        try {
          final tracks = await OnlineMusicService.fetchToplistTracks(chart);
          if (mounted && tracks.isNotEmpty) {
            setState(() {
              _liveToplists[chart] = tracks;
            });
          }
        } catch (_) {}
      }),
    );
    if (mounted) setState(() => _isLoading = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final navScope = MobileShellNavScope.maybeOf(context);
    final hasFloatingIsland = navScope?.hasFloatingDynamicIsland ?? false;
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
          '官方巅峰排行榜',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
      ),
      body: ListView.separated(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPad),
        itemCount: charts.length,
        separatorBuilder: (_, __) => const SizedBox(height: 12),
        itemBuilder: (context, idx) {
          final chartName = charts[idx];
          final chartTracks = _liveToplists[chartName] ?? const <Track>[];
          return SoftCard(
            padding: const EdgeInsets.all(16),
            onTap: () {
              if (navScope != null) {
                navScope.openPlaylistDetail(
                  MobilePlaylistDetailArgs.chart(chartName),
                );
              } else if (widget.onSelectToplist != null) {
                widget.onSelectToplist!(chartName);
              } else if (chartTracks.isNotEmpty) {
                player.playPlaylist(chartTracks, startIndex: 0);
              }
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Expanded(
                      child: Text(
                        chartName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (chartTracks.isNotEmpty) {
                          player.playPlaylist(chartTracks, startIndex: 0);
                        } else {
                          showMellowToast(
                            context,
                            '正在拉取「$chartName」曲目，请稍候...',
                            duration: const Duration(seconds: 1),
                            icon: Icons.hourglass_top_rounded,
                          );
                        }
                      },
                      child: Icon(Icons.play_circle_fill_rounded,
                          color: theme.accentColor, size: 28),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (chartTracks.isEmpty)
                  if (_isLoading)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            height: 13,
                            width: 180,
                            decoration: BoxDecoration(
                              color: theme.isDarkMode
                                  ? Colors.white.withValues(alpha: 0.08)
                                  : Colors.black.withValues(alpha: 0.05),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            height: 13,
                            width: 220,
                            decoration: BoxDecoration(
                              color: theme.isDarkMode
                                  ? Colors.white.withValues(alpha: 0.06)
                                  : Colors.black.withValues(alpha: 0.04),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Container(
                            height: 13,
                            width: 140,
                            decoration: BoxDecoration(
                              color: theme.isDarkMode
                                  ? Colors.white.withValues(alpha: 0.05)
                                  : Colors.black.withValues(alpha: 0.03),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        '暂无榜单数据',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                    )
                else
                  ...List.generate(chartTracks.length.clamp(0, 3), (i) {
                    final t = chartTracks[i];
                    return Padding(
                      padding:
                          const EdgeInsets.only(top: 2, bottom: 2, right: 12),
                      child: Text(
                        '${i + 1}. ${t.title} - ${t.artist}',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: i == 0
                              ? theme.accentColor
                              : theme.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  }),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Text(
                      chartTracks.isNotEmpty
                          ? '查看完整榜单 (${chartTracks.length}首) >'
                          : '查看完整榜单 >',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: theme.accentColor,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
