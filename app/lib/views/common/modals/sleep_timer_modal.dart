import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import 'modal_shell.dart';

/// 3. 睡眠定时器弹窗 (Sleep Timer Modal)
/// 接入 AudioPlayerService.sleepRemainingListenable 实现每秒精准倒计时而不触发全树重建。
class SleepTimerModal extends StatelessWidget {
  const SleepTimerModal({super.key});

  static const List<int> _minutesOptions = [15, 30, 45, 60, 90, 120];

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return MellowResponsiveDialogShell(
      maxWidth: 400,
      contentPadding: const EdgeInsets.all(24),
      child: Selector<AudioPlayerService, ({int? sleepMinutes, bool pauseAfterCurrent})>(
        selector: (_, p) => (
          sleepMinutes: p.sleepTimerMinutes,
          pauseAfterCurrent: p.pauseAfterCurrent,
        ),
        builder: (context, timerState, _) {
          final hasActiveTimer = timerState.sleepMinutes != null;

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MellowDialogHeader(
                icon: Icons.bedtime_rounded,
                title: '睡眠定时器',
                theme: theme,
                onClose: () => Navigator.of(context).pop(),
              ),
              const SizedBox(height: 16),

              if (hasActiveTimer) ...[
                RecessedWell(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: [
                      const Icon(Icons.hourglass_bottom_rounded, color: Colors.green, size: 22),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              timerState.pauseAfterCurrent ? '播完即停已启用' : '倒计时进行中',
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
                            ),
                            if (timerState.pauseAfterCurrent)
                              Text(
                                '将在当前曲目播放完成后自动停止',
                                style: TextStyle(fontSize: 12, color: theme.textSecondary),
                              )
                            else
                              ValueListenableBuilder<Duration?>(
                                valueListenable: player.sleepRemainingListenable,
                                builder: (context, durationVal, _) {
                                  final remaining = durationVal?.inSeconds ?? player.sleepTimerRemainingSeconds;
                                  return Text(
                                    '剩余 ${remaining ~/ 60} 分 ${remaining % 60} 秒后停止播放',
                                    style: TextStyle(fontSize: 12, color: theme.textSecondary),
                                  );
                                },
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      SoftButton(
                        label: '取消',
                        onTap: () => player.cancelSleepTimer(),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],

              Text(
                '选择关闭时间',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: theme.textSecondary),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: _minutesOptions.map((mins) {
                  final isCurrent = timerState.sleepMinutes == mins && !timerState.pauseAfterCurrent;
                  return SoftButton(
                    label: '$mins 分钟',
                    isActive: isCurrent,
                    isPill: true,
                    onTap: () {
                      player.startSleepTimer(mins);
                      Navigator.of(context).pop();
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              SoftCard(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                borderRadius: MellowRadii.borderR16,
                onTap: () {
                  player.startSleepTimer(999, pauseAfterCurrentSong: true);
                  Navigator.of(context).pop();
                },
                child: Row(
                  children: [
                    Icon(Icons.music_note_rounded, size: 20, color: theme.accentColor),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '播放完当前曲目后停止',
                        style: TextStyle(fontSize: 13.5, color: theme.textPrimary),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
