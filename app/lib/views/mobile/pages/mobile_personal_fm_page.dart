import 'dart:math';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/daily_recommend_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';
import '../widgets/mobile_track_tile.dart';
import 'mobile_nav_args.dart';

/// 私人漫游 FM 二级页面（黑胶大碟、播放/暂停、真实屏蔽黑名单、红心收藏实体、Next 漫游切歌）
class MobilePersonalFMPage extends StatefulWidget {
  final VoidCallback onBack;
  const MobilePersonalFMPage({super.key, required this.onBack});

  @override
  State<MobilePersonalFMPage> createState() => _MobilePersonalFMPageState();
}

class _MobilePersonalFMPageState extends State<MobilePersonalFMPage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _rotationController;
  double? _dragPositionMs;
  bool _isForeground = true;
  bool _isTickerEnabled = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 20),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _isTickerEnabled = TickerMode.valuesOf(context).enabled;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isForeground = state == AppLifecycleState.resumed;
    if (!_isForeground && _rotationController.isAnimating) {
      _rotationController.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _rotationController.dispose();
    super.dispose();
  }

  void _syncDiscRotation(bool isPlaying) {
    if (isPlaying && _isForeground && _isTickerEnabled) {
      if (!_rotationController.isAnimating) _rotationController.repeat();
    } else {
      if (_rotationController.isAnimating) _rotationController.stop();
    }
  }

  String _formatDurationMs(int ms) {
    final totalSec = max(0, ms ~/ 1000);
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Future<void> _handleBlockAndSkip(
      BuildContext context, AudioPlayerService player, Track track) async {
    player.blockTrack(track.id);
    if (!context.mounted) return;
    showMellowToast(
      context,
      '已将「${track.title}」加入屏蔽黑名单，后续不再推荐',
      icon: Icons.block_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;

    return Selector<
        AudioPlayerService,
        ({
          Track? track,
          bool isPlaying,
          bool isLoadingTrack,
          bool isFav,
          int durationMs,
        })>(
      selector: (_, p) {
        final t = p.currentTrack;
        return (
          track: t,
          isPlaying: p.isPlaying,
          isLoadingTrack: p.isLoadingTrack,
          isFav: t != null && p.isFavorite(t.id),
          durationMs: p.duration.inMilliseconds,
        );
      },
      builder: (context, snap, _) {
        final track = snap.track;
        if (track == null) {
          _syncDiscRotation(false);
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
                '私人漫游 FM',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                  fontSize: 17,
                ),
              ),
              centerTitle: !hasFloatingIsland,
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.radio_rounded, size: 54, color: theme.textMuted),
                    const SizedBox(height: 16),
                    Text(
                      '漫游雷达待命中',
                      style: TextStyle(
                        color: theme.textSecondary,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '轻触开启你的专属音乐旅程',
                      style: TextStyle(color: theme.textMuted, fontSize: 13),
                    ),
                    const SizedBox(height: 20),
                    SoftButton(
                      label: '开启漫游',
                      icon: Icons.play_arrow_rounded,
                      isPill: true,
                      isActive: true,
                      onTap: () async {
                        final list = await DailyRecommendService.instance
                            .getDailyRecommendTracksAsync();
                        final unblocked = list
                            .where((t) => !player.isTrackBlocked(t.id))
                            .toList();
                        if (unblocked.isNotEmpty) {
                          player.playPlaylist(unblocked, startIndex: 0);
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        _syncDiscRotation(snap.isPlaying && !snap.isLoadingTrack);
        final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
        final isDark = theme.isDarkMode;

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
              '私人漫游 FM',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: theme.textPrimary,
                fontSize: 17,
              ),
            ),
            centerTitle: !hasFloatingIsland,
            actions: [
              IconButton(
                key: const Key('fm_switch_source_button'),
                tooltip: '切换音源 (${AudioPlayerService.formatSourceDisplayName(track.source)})',
                icon: Icon(Icons.swap_calls_rounded,
                    color: theme.textPrimary, size: 21),
                onPressed: () => showDialog(
                  context: context,
                  builder: (_) => SourceSwitcherModal(track: track),
                ),
              ),
              IconButton(
                key: const Key('fm_add_to_playlist_button'),
                tooltip: '收藏至歌单',
                icon: Icon(Icons.bookmark_add_outlined,
                    color: theme.textPrimary, size: 21),
                onPressed: () => showDialog(
                  context: context,
                  builder: (_) => AddToPlaylistModal(track: track),
                ),
              ),
            ],
          ),
          body: LayoutBuilder(
            builder: (context, constraints) {
              final discSize =
                  min(248.0, max(168.0, constraints.maxHeight * 0.38));
              final innerCoverSize = discSize * 0.42;

              return SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(24, 12, 24, 32 + bottomInset),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: max(0.0, constraints.maxHeight - 44 - bottomInset),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      // 旋转黑胶大碟
                      RepaintBoundary(
                        child: AnimatedBuilder(
                          animation: _rotationController,
                          builder: (context, child) {
                            return Transform.rotate(
                              angle: _rotationController.value * 2 * pi,
                              child: child,
                            );
                          },
                          child: Container(
                            width: discSize,
                            height: discSize,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFF151515),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.35),
                                  blurRadius: 30,
                                  offset: const Offset(0, 10),
                                ),
                              ],
                              border: Border.all(
                                color: const Color(0xFF282828),
                                width: 5,
                              ),
                            ),
                            child: Center(
                              child: MellowImage(
                                url: track.coverUrl,
                                width: innerCoverSize,
                                height: innerCoverSize,
                                borderRadius: MellowRadii.borderPill,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 28),

                      // 歌名 + 试听徽标（加安全边距防裁剪）
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Flexible(
                              child: Text(
                                track.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 21,
                                  fontWeight: FontWeight.bold,
                                  color: theme.textPrimary,
                                ),
                              ),
                            ),
                            if (isPreviewTrack(track)) ...[
                              const SizedBox(width: 8),
                              const MobilePreviewBadge(),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Text(
                          track.album.isNotEmpty
                              ? '${track.artist} · ${track.album}'
                              : track.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13.5,
                            color: theme.textSecondary,
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),

                      // 实时高亮单行歌词预览
                      ValueListenableBuilder<String>(
                        valueListenable: player.currentLyricLineListenable,
                        builder: (context, line, _) {
                          if (line.trim().isEmpty) {
                            return const SizedBox(height: 18);
                          }
                          return Text(
                            line.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: theme.accentColor,
                              fontWeight: FontWeight.w500,
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 16),

                      // 基于 positionListenable 的局部实时进度条与时间展示
                      ValueListenableBuilder<Duration>(
                        valueListenable: player.positionListenable,
                        builder: (context, pos, _) {
                          final totalMs = max(1, snap.durationMs);
                          final currentMs = (_dragPositionMs ??
                                  pos.inMilliseconds.toDouble())
                              .clamp(0.0, totalMs.toDouble());
                          return Column(
                            children: [
                              SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight: 3.6,
                                  activeTrackColor: theme.accentColor,
                                  inactiveTrackColor: isDark
                                      ? Colors.white12
                                      : Colors.black12,
                                  thumbColor: theme.accentColor,
                                  thumbShape: const RoundSliderThumbShape(
                                      enabledThumbRadius: 5.5),
                                  overlayShape: const RoundSliderOverlayShape(
                                      overlayRadius: 12),
                                ),
                                child: Slider(
                                  key: const Key('fm_progress_slider'),
                                  value: currentMs,
                                  max: totalMs.toDouble(),
                                  onChanged: (val) =>
                                      setState(() => _dragPositionMs = val),
                                  onChangeEnd: (val) {
                                    player.seek(
                                        Duration(milliseconds: val.toInt()));
                                    setState(() => _dragPositionMs = null);
                                  },
                                ),
                              ),
                              Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                child: Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      _formatDurationMs(currentMs.toInt()),
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: theme.textMuted,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures()
                                        ],
                                      ),
                                    ),
                                    Text(
                                      snap.durationMs > 0
                                          ? _formatDurationMs(snap.durationMs)
                                          : track.formattedDuration,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: theme.textMuted,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures()
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: 18),

                      // FM 核心四维控制（窄屏自适应 0 溢出）：屏蔽拉黑 / 喜欢收藏 / 播放暂停 / Next 漫游
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            SoftButton(
                              key: const Key('fm_block_button'),
                              icon: Icons.block_rounded,
                              tooltip: '屏蔽此曲并跳过（不再推荐）',
                              iconSize: 22,
                              isCircle: true,
                              padding: const EdgeInsets.all(14),
                              onTap: () =>
                                  _handleBlockAndSkip(context, player, track),
                            ),
                            const SizedBox(width: 18),
                            SoftButton(
                              key: const Key('fm_fav_button'),
                              icon: snap.isFav
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              tooltip: '红心收藏',
                              iconSize: 24,
                              isCircle: true,
                              padding: const EdgeInsets.all(14),
                              activeColor: Colors.pink,
                              isActive: snap.isFav,
                              onTap: () =>
                                  player.toggleFavorite(track.id, track),
                            ),
                            const SizedBox(width: 18),
                            SoftButton(
                              key: const Key('fm_play_pause_button'),
                              icon: snap.isLoadingTrack
                                  ? null
                                  : (snap.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded),
                              tooltip: snap.isLoadingTrack
                                  ? '加载中'
                                  : (snap.isPlaying ? '暂停' : '恢复播放'),
                              iconSize: 30,
                              isCircle: true,
                              isActive: true,
                              padding: const EdgeInsets.all(18),
                              onTap: () => player.togglePlay(),
                              child: snap.isLoadingTrack
                                  ? const SizedBox(
                                      width: 26,
                                      height: 26,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.4,
                                        valueColor:
                                            AlwaysStoppedAnimation<Color>(
                                                Colors.white),
                                      ),
                                    )
                                  : null,
                            ),
                            const SizedBox(width: 18),
                            SoftButton(
                              key: const Key('fm_next_button'),
                              icon: Icons.skip_next_rounded,
                              tooltip: '下一首漫游',
                              iconSize: 26,
                              isCircle: true,
                              padding: const EdgeInsets.all(14),
                              onTap: () => player.next(),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}
