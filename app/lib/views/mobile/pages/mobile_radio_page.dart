import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 声音电台二级页 (MobileRadioPage)
class MobileRadioPage extends StatelessWidget {
  final VoidCallback onBack;
  const MobileRadioPage({super.key, required this.onBack});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final radios = presetRadioStations;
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
          onPressed: onBack,
        ),
        title: Text(
          '声音电台',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: TextButton.icon(
              onPressed: () {
                final allTracks = radios.map((e) => e.track).toList();
                if (allTracks.isNotEmpty) {
                  player.playPlaylist(allTracks, startIndex: 0);
                }
              },
              icon: Icon(Icons.play_arrow_rounded,
                  color: theme.accentColor, size: 18),
              label: Text(
                '播放全部',
                style: TextStyle(
                  color: theme.accentColor,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        ],
      ),
      body: ListView.separated(
        physics: const BouncingScrollPhysics(),
        padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPad),
        itemCount: radios.length,
        separatorBuilder: (_, __) => const SizedBox(height: 12),
        itemBuilder: (context, idx) {
          final r = radios[idx];
          final allTracks = radios.map((e) => e.track).toList();
          return SoftCard(
            padding: const EdgeInsets.all(16),
            onTap: () => player.playPlaylist(allTracks, startIndex: idx),
            child: Row(
              children: [
                MellowImage(
                  url: r.coverUrl,
                  width: 48,
                  height: 48,
                  borderRadius: MellowRadii.borderR12,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        r.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 15,
                          color: theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        r.sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        r.listeners,
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.accentColor,
                        ),
                      ),
                    ],
                  ),
                ),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => player.playPlaylist(allTracks, startIndex: idx),
                  child: Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(Icons.play_arrow_rounded,
                        color: theme.accentColor, size: 22),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  padding: EdgeInsets.zero,
                  constraints:
                      const BoxConstraints(minWidth: 32, minHeight: 32),
                  visualDensity: VisualDensity.compact,
                  tooltip: '更多操作',
                  icon: Icon(Icons.more_horiz_rounded,
                      color: theme.textMuted, size: 20),
                  onPressed: () =>
                      showMobileTrackActionSheet(context, r.track),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
