import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 6. 声音电台 (PodcastView - 使用 CustomScrollView + SliverGrid 消除 shrinkWrap，去除整页 watch)
class DesktopPodcastView extends StatelessWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopPodcastView({super.key, required this.onNavigate});

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final radios = presetRadioStations;

    RadioStation resolveStation(String stationId, int fallbackIndex) {
      for (final station in radios) {
        if (station.id == stationId) return station;
      }
      return radios[fallbackIndex % radios.length];
    }

    final soundscapes = [
      {
        'station': radios.isNotEmpty ? resolveStation('radio-2', 0) : null,
        'title': '森林夜雨 · 纯净白噪音',
        'desc': '绵绵细雨沉浸式立体声助眠白噪音',
        'tag': '深度睡眠',
        'icon': Icons.water_drop_rounded,
        'color': const Color(0xFF0284C7),
      },
      {
        'station': radios.isNotEmpty ? resolveStation('radio-6', 1) : null,
        'title': '冬夜壁炉 · 林间细雨',
        'desc': '温暖壁炉柴火劈啪与林间风声细雨',
        'tag': '沉浸阅读',
        'icon': Icons.local_fire_department_rounded,
        'color': const Color(0xFFEA580C),
      },
      {
        'station': radios.isNotEmpty ? resolveStation('radio-5', 2) : null,
        'title': '海岸潮汐 · 听涛声景',
        'desc': '海浪拍岸与海鸥伴随的沉浸式专注声场',
        'tag': '自然专注',
        'icon': Icons.waves_rounded,
        'color': const Color(0xFF4F46E5),
      },
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final contentWidth = (constraints.maxWidth - 64).clamp(240.0, 2000.0);
        final soundscapeCrossAxisCount = (contentWidth / 300).floor().clamp(1, 3);

        return CustomScrollView(
          physics: const BouncingScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 24, 32, 20),
              sliver: SliverToBoxAdapter(
                child: Text('声音电台专区', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: theme.textPrimary)),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              sliver: SliverGrid(
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 380,
                  mainAxisExtent: 96,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, idx) {
                    final r = radios[idx];
                    return SoftCard(
                      padding: const EdgeInsets.all(12),
                      onTap: () => player.playTrack(r.track),
                      child: Row(
                        children: [
                          MellowImage(url: r.coverUrl, width: 72, height: 72, borderRadius: MellowRadii.borderR16),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  r.title,
                                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: theme.textPrimary),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  r.sub,
                                  style: TextStyle(fontSize: 12, color: theme.textMuted),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  r.listeners,
                                  style: TextStyle(fontSize: 11, color: theme.accentColor, fontWeight: FontWeight.w500),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          Icon(Icons.radio_rounded, color: theme.accentColor, size: 26),
                        ],
                      ),
                    );
                  },
                  childCount: radios.length,
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 32, 32, 14),
              sliver: SliverToBoxAdapter(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(
                        '自然声景与专注空间',
                        style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: theme.textPrimary),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text('纯净声学采样 · 无缝沉浸循环', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 0, 32, 120),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: soundscapeCrossAxisCount,
                  mainAxisExtent: 110,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, idx) {
                    final sc = soundscapes[idx];
                    final col = sc['color'] as Color;
                    final station = sc['station'] as RadioStation?;
                    return SoftCard(
                      padding: const EdgeInsets.all(16),
                      onTap: () {
                        if (station != null) {
                          player.playTrack(station.track);
                        }
                      },
                      child: Row(
                        children: [
                          Container(
                            width: 52,
                            height: 52,
                            decoration: BoxDecoration(
                              color: col.withValues(alpha: 0.15),
                              borderRadius: MellowRadii.borderR16,
                            ),
                            child: Icon(sc['icon'] as IconData, color: col, size: 28),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  sc['title'] as String,
                                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: theme.textPrimary),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  sc['desc'] as String,
                                  style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: col.withValues(alpha: 0.12),
                                    borderRadius: MellowRadii.borderPill,
                                  ),
                                  child: Text(
                                    sc['tag'] as String,
                                    style: TextStyle(fontSize: 10, color: col, fontWeight: FontWeight.bold),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                  childCount: soundscapes.length,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
