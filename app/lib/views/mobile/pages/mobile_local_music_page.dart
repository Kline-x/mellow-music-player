import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/theme_provider.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 本地与离线曲库二级页 (MobileLocalMusicPage)
class MobileLocalMusicPage extends StatefulWidget {
  final VoidCallback onBack;
  const MobileLocalMusicPage({super.key, required this.onBack});

  @override
  State<MobileLocalMusicPage> createState() => _MobileLocalMusicPageState();
}

class _MobileLocalMusicPageState extends State<MobileLocalMusicPage> {
  bool _isScanning = false;

  Future<void> _handleScan(
      BuildContext context, AudioPlayerService player) async {
    if (_isScanning) return;
    setState(() => _isScanning = true);
    try {
      final added = await player.scanDeviceMusicDirectories();
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            added > 0 ? '扫描完毕，新增 $added 首本地音乐' : '扫描完成，暂未在通用媒体目录中发现新增音频',
            style: const TextStyle(fontSize: 13),
          ),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 85),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('扫描本地音频出错: $e'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 85),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      );
    } finally {
      if (mounted) setState(() => _isScanning = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final localTracks = context.select<AudioPlayerService, List<Track>>(
      (p) => p.localTracks,
    );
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
          '本地与离线曲库',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
        actions: [
          IconButton(
            icon: _isScanning
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      valueColor: AlwaysStoppedAnimation(theme.accentColor),
                    ),
                  )
                : Icon(Icons.refresh_rounded,
                    color: theme.accentColor, size: 22),
            tooltip: '扫描设备音频',
            onPressed: _isScanning ? null : () => _handleScan(context, player),
          ),
          if (localTracks.isNotEmpty)
            TextButton.icon(
              icon: Icon(Icons.play_circle_fill_rounded,
                  size: 18, color: theme.accentColor),
              label: Text(
                '播放全部',
                style: TextStyle(
                  color: theme.accentColor,
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                ),
              ),
              onPressed: () => player.playLocalMusic(),
            ),
        ],
      ),
      body: CustomScrollView(
        physics: const BouncingScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  RecessedWell(
                    padding: const EdgeInsets.all(20),
                    child: Row(
                      children: [
                        Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.15),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(Icons.audio_file_rounded,
                              size: 24, color: theme.accentColor),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '设备离线音频库',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: theme.textPrimary,
                                  fontSize: 15,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                '已收录 ${localTracks.length} 首曲目 · 物理声卡直出回放',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 12, color: theme.textMuted),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (localTracks.isNotEmpty)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '本地曲目 (${localTracks.length})',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                            color: theme.textPrimary,
                          ),
                        ),
                        SoftButton(
                          icon: Icons.play_arrow_rounded,
                          label: '播放全部',
                          isPill: true,
                          isActive: true,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          onTap: () =>
                              player.playPlaylist(localTracks, startIndex: 0),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
          if (localTracks.isEmpty)
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 20, 16, bottomPad),
              sliver: SliverToBoxAdapter(
                child: Column(
                  children: [
                    Icon(
                      Icons.music_off_rounded,
                      size: 48,
                      color: theme.textMuted.withValues(alpha: 0.5),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      '暂无本地音乐',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                        fontSize: 15,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '可将音频放入设备的 Music 目录，或点击下方按钮检索',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: theme.textMuted, fontSize: 12),
                    ),
                    const SizedBox(height: 20),
                    SoftButton(
                      label: _isScanning ? '正在扫描设备音频...' : '智能扫描设备本地曲库',
                      icon: Icons.radar_rounded,
                      isActive: true,
                      isPill: true,
                      onTap: _isScanning
                          ? null
                          : () => _handleScan(context, player),
                    ),
                  ],
                ),
              ),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPad),
              sliver: SliverList.builder(
                itemCount: localTracks.length,
                itemBuilder: (context, idx) {
                  final t = localTracks[idx];
                  return MobileTrackTile(
                    track: t,
                    onTap: () => player.playPlaylist(localTracks, startIndex: idx),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
