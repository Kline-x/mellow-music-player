import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/local_music_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals/local_scan_wizard_modal.dart';
import '../../common/modals/modal_shell.dart';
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
  String? _selectedExtension; // null 表示全部格式
  bool _isBatchMode = false;
  final Set<String> _selectedTrackIds = {};

  Future<void> _openScanWizard(BuildContext context) async {
    await LocalScanWizardModal.show(
      context,
      onPickNativeDirectory: LocalMusicService.instance.pickMusicDirectory,
    );
  }

  Future<void> _handleScan(
      BuildContext context, AudioPlayerService player) async {
    if (_isScanning) return;
    setState(() => _isScanning = true);
    try {
      await LocalMusicService.instance.ensureAudioPermission();
      final added = await player.scanDeviceMusicDirectories();
      if (!context.mounted) return;
      showMellowToast(
        context,
        added > 0 ? '扫描完毕，新增 $added 首本地音乐' : '扫描完成，暂未在通用媒体目录中发现新增音频',
        duration: const Duration(seconds: 2),
        icon: Icons.folder_special_rounded,
      );
    } catch (e) {
      if (!context.mounted) return;
      showMellowToast(
        context,
        '扫描本地音频出错: $e',
        duration: const Duration(seconds: 2),
        isError: true,
      );
    } finally {
      if (mounted) setState(() => _isScanning = false);
    }
  }

  void _toggleTrackSelection(String trackId) {
    setState(() {
      if (_selectedTrackIds.contains(trackId)) {
        _selectedTrackIds.remove(trackId);
      } else {
        _selectedTrackIds.add(trackId);
      }
    });
  }

  Future<void> _handleBatchRemove(
    BuildContext context,
    List<Track> visibleTracks,
  ) async {
    final visibleIds = {for (final t in visibleTracks) t.id};
    final targetIds = _selectedTrackIds.intersection(visibleIds);
    if (targetIds.isEmpty) return;

    final confirmed = await MellowConfirmModal.show(
      context,
      title: '批量移除本地曲目',
      message: '确认从本地曲库移除已勾选的 ${targetIds.length} 首曲目吗？（不会删除设备中的原始音频文件）',
      confirmLabel: '确认移除',
      cancelLabel: '取消',
      isDanger: true,
    );
    if (!confirmed || !mounted) return;

    final removed =
        await LocalMusicService.instance.removeLocalTracksByIds(targetIds);
    if (!context.mounted) return;
    setState(() {
      _selectedTrackIds.removeAll(targetIds);
      if (_selectedTrackIds.isEmpty) {
        _isBatchMode = false;
      }
    });
    showMellowToast(
      context,
      '已从曲库移除 $removed 首曲目',
      icon: Icons.delete_sweep_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);

    return ListenableBuilder(
      listenable: LocalMusicService.instance,
      builder: (context, _) {
        final localTracks = context.select<AudioPlayerService, List<Track>>(
          (p) => p.localTracks,
        );

        final extCounts = <String, int>{};
        for (final t in localTracks) {
          final ext = LocalMusicService.extractTrackExtension(t);
          extCounts[ext] = (extCounts[ext] ?? 0) + 1;
        }
        final sortedExts = extCounts.keys.toList()..sort();
        final activeExtension =
            (_selectedExtension != null && extCounts.containsKey(_selectedExtension))
                ? _selectedExtension
                : null;
        final filteredTracks = activeExtension == null
            ? localTracks
            : localTracks
                .where(
                    (t) => LocalMusicService.extractTrackExtension(t) == activeExtension)
                .toList(growable: false);

        final visibleIds = {for (final t in filteredTracks) t.id};
        final selectedVisibleCount =
            _selectedTrackIds.intersection(visibleIds).length;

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
                icon: Icon(Icons.radar_rounded,
                    color: theme.accentColor, size: 22),
                tooltip: '深度扫描向导',
                onPressed: () => _openScanWizard(context),
              ),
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
                tooltip: '快速扫描设备音频',
                onPressed:
                    _isScanning ? null : () => _handleScan(context, player),
              ),
              if (filteredTracks.isNotEmpty)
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
                  onPressed: () =>
                      player.playPlaylist(filteredTracks, startIndex: 0),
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
                        padding: const EdgeInsets.all(18),
                        child: Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color:
                                    theme.accentColor.withValues(alpha: 0.15),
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
                                    '已收录 ${localTracks.length} 首曲目 · 支持 16 种无损/有损音频解码',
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
                      if (localTracks.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        // 按格式筛选胶囊条
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              _MobileFormatFilterChip(
                                label: '全部 (${localTracks.length})',
                                isSelected: activeExtension == null,
                                theme: theme,
                                onTap: () =>
                                    setState(() => _selectedExtension = null),
                              ),
                              ...sortedExts.map(
                                (ext) => Padding(
                                  padding: const EdgeInsets.only(left: 8),
                                  child: _MobileFormatFilterChip(
                                    label:
                                        '${ext.replaceFirst('.', '').toUpperCase()} (${extCounts[ext]})',
                                    isSelected: activeExtension == ext,
                                    theme: theme,
                                    onTap: () => setState(() {
                                      _selectedExtension =
                                          activeExtension == ext ? null : ext;
                                    }),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            Text(
                              activeExtension == null
                                  ? '本地曲目 (${filteredTracks.length})'
                                  : '${activeExtension.replaceFirst('.', '').toUpperCase()} 曲目 (${filteredTracks.length})',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14,
                                color: theme.textPrimary,
                              ),
                            ),
                            Wrap(
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                SoftButton(
                                  icon: _isBatchMode
                                      ? Icons.close_rounded
                                      : Icons.checklist_rounded,
                                  label: _isBatchMode ? '取消批量' : '批量管理',
                                  iconSize: 16,
                                  isPill: true,
                                  isActive: _isBatchMode,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 5),
                                  onTap: () {
                                    setState(() {
                                      _isBatchMode = !_isBatchMode;
                                      if (!_isBatchMode) {
                                        _selectedTrackIds.clear();
                                      }
                                    });
                                  },
                                ),
                                if (!_isBatchMode)
                                  SoftButton(
                                    icon: Icons.play_arrow_rounded,
                                    label: '播放全部',
                                    iconSize: 17,
                                    isPill: true,
                                    isActive: true,
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 10, vertical: 5),
                                    onTap: () => player.playPlaylist(
                                        filteredTracks,
                                        startIndex: 0),
                                  ),
                              ],
                            ),
                          ],
                        ),
                        if (_isBatchMode) ...[
                          const SizedBox(height: 10),
                          RecessedWell(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            borderRadius: MellowRadii.borderR12,
                            child: Wrap(
                              alignment: WrapAlignment.spaceBetween,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 8,
                              runSpacing: 6,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    _MobileSmallActionPill(
                                      label: '全选',
                                      theme: theme,
                                      onTap: () {
                                        setState(() {
                                          _selectedTrackIds.addAll(visibleIds);
                                        });
                                      },
                                    ),
                                    _MobileSmallActionPill(
                                      label: '反选',
                                      theme: theme,
                                      onTap: () {
                                        setState(() {
                                          for (final id in visibleIds) {
                                            if (_selectedTrackIds.contains(id)) {
                                              _selectedTrackIds.remove(id);
                                            } else {
                                              _selectedTrackIds.add(id);
                                            }
                                          }
                                        });
                                      },
                                    ),
                                  ],
                                ),
                                SoftButton(
                                  label: '移除已选 ($selectedVisibleCount)',
                                  icon: Icons.delete_outline_rounded,
                                  iconSize: 16,
                                  isPill: true,
                                  isActive: selectedVisibleCount > 0,
                                  activeColor: const Color(0xFFEF4444),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 6),
                                  onTap: selectedVisibleCount > 0
                                      ? () => _handleBatchRemove(
                                          context, filteredTracks)
                                      : null,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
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
                          '可使用深度扫描向导自选目录与后缀筛选，或智能扫描常见目录',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: theme.textMuted, fontSize: 12),
                        ),
                        const SizedBox(height: 20),
                        Wrap(
                          spacing: 10,
                          runSpacing: 10,
                          alignment: WrapAlignment.center,
                          children: [
                            SoftButton(
                              label: '深度扫描向导',
                              icon: Icons.radar_rounded,
                              isActive: true,
                              isPill: true,
                              onTap: () => _openScanWizard(context),
                            ),
                            SoftButton(
                              label: _isScanning ? '正在扫描...' : '快速扫描常见目录',
                              icon: Icons.folder_special_rounded,
                              isPill: true,
                              onTap: _isScanning
                                  ? null
                                  : () => _handleScan(context, player),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, bottomPad),
                  sliver: SliverList.builder(
                    itemCount: filteredTracks.length,
                    itemBuilder: (context, idx) {
                      final t = filteredTracks[idx];
                      final isSelected = _selectedTrackIds.contains(t.id);
                      return MobileTrackTile(
                        track: t,
                        onTap: _isBatchMode
                            ? () => _toggleTrackSelection(t.id)
                            : () => player.playPlaylist(filteredTracks,
                                startIndex: idx),
                        trailingWidget: _isBatchMode
                            ? Checkbox(
                                value: isSelected,
                                activeColor: theme.accentColor,
                                onChanged: (_) => _toggleTrackSelection(t.id),
                                visualDensity: VisualDensity.compact,
                              )
                            : null,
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

class _MobileFormatFilterChip extends StatelessWidget {
  final String label;
  final bool isSelected;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _MobileFormatFilterChip({
    required this.label,
    required this.isSelected,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: isSelected
              ? theme.accentColor
              : (theme.isDarkMode
                  ? Colors.white.withValues(alpha: 0.05)
                  : Colors.black.withValues(alpha: 0.04)),
          borderRadius: MellowRadii.borderPill,
          border: Border.all(
            color: isSelected
                ? theme.accentColor
                : theme.borderColor.withValues(alpha: 0.55),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
            color: isSelected ? Colors.white : theme.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _MobileSmallActionPill extends StatelessWidget {
  final String label;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _MobileSmallActionPill({
    required this.label,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: MellowRadii.borderPill,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: theme.accentColor.withValues(alpha: 0.12),
          borderRadius: MellowRadii.borderPill,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: theme.accentColor,
          ),
        ),
      ),
    );
  }
}
