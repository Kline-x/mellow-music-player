import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/sources/daily_recommend_service.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 每日推荐二级页面 (拟物日历便签头 + 精选日推曲目，虚拟化 SliverList + 统一操作菜单)
class MobileDailyRecommendPage extends StatelessWidget {
  final VoidCallback onBack;
  const MobileDailyRecommendPage({super.key, required this.onBack});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);

    return ListenableBuilder(
      listenable: DailyRecommendService.instance,
      builder: (context, _) {
        final service = DailyRecommendService.instance;
        final tracks = service.getDailyRecommendTracks();
        final greeting = service.getGreeting();
        final dayStr = service.getFormattedDay();
        final weekdayStr = service.getFormattedWeekday();
        final monthYearStr = service.getFormattedMonthYear();
        final isLoading = service.isLoading;

        return Scaffold(
          backgroundColor: theme.canvasColor,
          appBar: AppBar(
            backgroundColor: Colors.transparent,
            elevation: 0,
            leading: IconButton(
              icon: Icon(Icons.arrow_back_ios_new_rounded,
                  color: theme.textPrimary, size: 20),
              onPressed: onBack,
            ),
            title: Text(
              '每日推荐',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: theme.textPrimary,
                fontSize: 17,
              ),
            ),
            centerTitle: !hasFloatingIsland,
            actions: [
              IconButton(
                icon: Icon(Icons.refresh_rounded,
                    color: theme.textPrimary, size: 20),
                tooltip: '刷新今日推荐',
                onPressed: () => service.getDailyRecommendTracksAsync(),
              ),
            ],
          ),
          body: CustomScrollView(
            physics: const BouncingScrollPhysics(),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 拟物日历便签头
                      SoftCard(
                        padding: const EdgeInsets.all(18),
                        child: Row(
                          children: [
                            Container(
                              width: 68,
                              height: 68,
                              decoration: BoxDecoration(
                                gradient: const LinearGradient(
                                  colors: [
                                    Color(0xFFFF3366),
                                    Color(0xFFFF655B),
                                  ],
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                ),
                                borderRadius: MellowRadii.borderR16,
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 4),
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Text(
                                        '$monthYearStr · $weekdayStr',
                                        style: const TextStyle(
                                          color: Colors.white70,
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ),
                                  Text(
                                    dayStr,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 28,
                                      fontWeight: FontWeight.w900,
                                      height: 1.1,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 7, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFFF3366)
                                            .withValues(alpha: 0.12),
                                        borderRadius: MellowRadii.borderPill,
                                      ),
                                      child: const Text(
                                        '专属声学日推 · 每日 06:00 更新',
                                        style: TextStyle(
                                          color: Color(0xFFFF3366),
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                        ),
                                        maxLines: 1,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    greeting,
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13.5,
                                      height: 1.35,
                                      color: theme.textPrimary,
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          SoftButton(
                            label: '播放全部 (${tracks.length}首)',
                            icon: Icons.play_arrow_rounded,
                            isActive: true,
                            isPill: true,
                            onTap: () {
                              if (tracks.isNotEmpty) {
                                player.playPlaylist(tracks, startIndex: 0);
                              }
                            },
                          ),
                          Text(
                            '精选专属声学曲目',
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.textMuted,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                  ),
                ),
              ),
              if (tracks.isEmpty)
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, bottomPad),
                  sliver: SliverToBoxAdapter(
                    child: SoftCard(
                      padding: const EdgeInsets.all(32),
                      child: Column(
                        children: [
                          if (isLoading)
                            CircularProgressIndicator(
                              color: theme.accentColor,
                              strokeWidth: 2.5,
                            )
                          else ...[
                            Icon(Icons.queue_music_rounded,
                                size: 48, color: theme.textMuted),
                            const SizedBox(height: 12),
                            Text(
                              '今日推荐正在精心调配中...',
                              style: TextStyle(
                                  color: theme.textSecondary, fontSize: 13.5),
                            ),
                            const SizedBox(height: 12),
                            SoftButton(
                              label: '立即抓取今日推荐',
                              icon: Icons.refresh_rounded,
                              isActive: true,
                              isPill: true,
                              onTap: () => service.getDailyRecommendTracksAsync(),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPad),
                  sliver: SliverList.builder(
                    itemCount: tracks.length,
                    itemBuilder: (context, idx) {
                      final t = tracks[idx];
                      return MobileTrackTile(
                        track: t,
                        onTap: () => player.playPlaylist(tracks, startIndex: idx),
                      );
                    },
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
