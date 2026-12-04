import 'dart:math' as math;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/equalizer_manager.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 2. 声学 10 频段 EQ + 重低音增强 + 3D 空间环绕实时音效控制台 (EqualizerModal)
/// 对接 EqualizerManager 全平台实时 DSP：
/// - 顶部原生 DSP 引擎状态徽标 (activeDspEngineName) 与旁路态指示
/// - 8 大声学预设 + 自定义预设胶囊横向条
/// - 10 频段参量推子 (31Hz ~ 16kHz, -12 ~ +12 dB)
/// - 重低音动态增强 (Bass Boost 0% ~ 100%) & 3D 空间环绕声场 (Spatializer 0% ~ 100%)
class EqualizerModal extends StatelessWidget {
  final bool isBottomSheet;

  const EqualizerModal({
    super.key,
    this.isBottomSheet = false,
  });

  /// 便捷展示入口：桌面端弹出居中 Dialog，移动端支持 BottomSheet 或居中 Dialog
  static Future<void> show(BuildContext context, {bool isBottomSheet = false}) {
    if (isBottomSheet) {
      return showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (_) => const EqualizerModal(isBottomSheet: true),
      );
    }
    return showDialog<void>(
      context: context,
      builder: (_) => const EqualizerModal(isBottomSheet: false),
    );
  }

  @override
  Widget build(BuildContext context) {
    EqualizerManager? providedEq;
    try {
      providedEq = context.watch<EqualizerManager>();
    } on ProviderNotFoundException {
      providedEq = null;
    }

    if (providedEq != null) {
      return _buildContent(context, providedEq);
    }

    return ListenableBuilder(
      listenable: EqualizerManager.instance,
      builder: (context, _) => _buildContent(context, EqualizerManager.instance),
    );
  }

  Widget _buildContent(BuildContext context, EqualizerManager eq) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final screenSize = MediaQuery.sizeOf(context);
    final safePadding = MediaQuery.paddingOf(context);
    final effectiveSafeBottom =
        math.max(0.0, safePadding.bottom - viewInsets.bottom);
    final maxDialogHeight = math.max(
      240.0,
      screenSize.height -
          safePadding.top -
          effectiveSafeBottom -
          viewInsets.bottom -
          40.0,
    );

    final isCompactScreen = screenSize.width < 520;
    final horizontalPad = isBottomSheet
        ? (isCompactScreen ? 14.0 : 18.0)
        : (isCompactScreen ? 14.0 : 22.0);
    final innerCard = SoftCard(
      padding: EdgeInsets.fromLTRB(
        horizontalPad,
        isBottomSheet ? 14 : (isCompactScreen ? 18 : 22),
        horizontalPad,
        isBottomSheet ? 18 : (isCompactScreen ? 18 : 22),
      ),
      borderRadius: isBottomSheet
          ? const BorderRadius.vertical(top: Radius.circular(24))
          : MellowRadii.borderR24,
      // SingleChildScrollView #0: 外层垂直安全滚动
      child: SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (isBottomSheet)
              Center(
                child: Container(
                  width: 38,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: theme.textMuted.withValues(alpha: 0.35),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

            // 头部标题栏与关闭按钮
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: theme.accentColor.withValues(alpha: 0.15),
                          borderRadius: MellowRadii.borderR12,
                        ),
                        child: Icon(Icons.tune_rounded, color: theme.accentColor, size: 22),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '声学 10 频段均衡器 (EQ)',
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.bold,
                                color: theme.textPrimary,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                            Text(
                              '多频段参量均衡 · 动态重低音 · 3D 空间声场',
                              style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SoftButton(
                  icon: Icons.close_rounded,
                  isCircle: true,
                  onTap: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 12),

            // 顶部原生 DSP 引擎实时状态徽标
            _buildDspEngineStatusBadge(eq, theme, isDark),
            const SizedBox(height: 16),

            // 预设选择胶囊 (SingleChildScrollView #1: 必须保留在索引 1，兼容既有滑屏测试)
            _EqualizerPresetBar(eq: eq, theme: theme),
            const SizedBox(height: 18),

            // 10 频段滑块流 (SingleChildScrollView #2：窄屏一屏完整排布，超极端极窄屏启用平滑滚动与渐隐指示)
            LayoutBuilder(
              builder: (context, constraints) {
                final isNarrow = constraints.maxWidth < 520;
                final wellHorizontalPad = isNarrow ? 6.0 : 12.0;
                final innerAvailableWidth =
                    math.max(120.0, constraints.maxWidth - wellHorizontalPad * 2);
                const double extremeMinBandWidth = 24.0;
                final bool needsHorizontalScroll =
                    innerAvailableWidth < extremeMinBandWidth * 10;
                final double effectiveRowWidth = needsHorizontalScroll
                    ? extremeMinBandWidth * 10
                    : innerAvailableWidth;
                final bool isCompactBand = innerAvailableWidth < 400;

                Widget bandsRow = SizedBox(
                  width: effectiveRowWidth,
                  child: Theme(
                    data: Theme.of(context).copyWith(
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: Row(
                      children: List.generate(10, (index) {
                        final freq = EqualizerManager.frequencyBands[index];
                        final gain = eq.bandGains[index];

                        return Expanded(
                          child: Column(
                            children: [
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  '${gain > 0 ? '+' : ''}${gain.toStringAsFixed(0)}',
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: isCompactBand ? 10 : 11,
                                    fontWeight: FontWeight.w600,
                                    color: gain != 0
                                        ? theme.accentColor
                                        : theme.textMuted,
                                  ),
                                ),
                              ),
                              Expanded(
                                child: RotatedBox(
                                  quarterTurns: 3,
                                  child: SliderTheme(
                                    data: SliderTheme.of(context).copyWith(
                                      trackHeight: isCompactBand ? 3.5 : 4.0,
                                      padding: EdgeInsets.zero,
                                      activeTrackColor: eq.isEnabled
                                          ? theme.accentColor
                                          : theme.textMuted
                                              .withValues(alpha: 0.5),
                                      inactiveTrackColor: isDark
                                          ? Colors.white12
                                          : Colors.black12,
                                      thumbColor: eq.isEnabled
                                          ? theme.accentColor
                                          : theme.textMuted,
                                      overlayColor: theme.accentColor
                                          .withValues(alpha: 0.15),
                                      thumbShape: RoundSliderThumbShape(
                                        enabledThumbRadius:
                                            isCompactBand ? 5.5 : 7.0,
                                      ),
                                      overlayShape: RoundSliderOverlayShape(
                                        overlayRadius:
                                            isCompactBand ? 10.0 : 16.0,
                                      ),
                                    ),
                                    child: Slider(
                                      value: gain,
                                      min: -12.0,
                                      max: 12.0,
                                      onChanged: (val) =>
                                          eq.setBandGain(index, val),
                                    ),
                                  ),
                                ),
                              ),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  freq,
                                  maxLines: 1,
                                  style: TextStyle(
                                    fontSize: isCompactBand ? 9.5 : 11,
                                    color: theme.textSecondary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      }),
                    ),
                  ),
                );

                Widget scrollBands = SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  physics: needsHorizontalScroll
                      ? const BouncingScrollPhysics()
                      : const NeverScrollableScrollPhysics(),
                  child: bandsRow,
                );

                if (needsHorizontalScroll) {
                  scrollBands = ShaderMask(
                    shaderCallback: (Rect bounds) {
                      return LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [
                          Colors.white,
                          Colors.white,
                          Colors.white.withValues(alpha: 0.12),
                        ],
                        stops: const [0.0, 0.9, 1.0],
                      ).createShader(bounds);
                    },
                    blendMode: BlendMode.dstIn,
                    child: Scrollbar(
                      thumbVisibility: true,
                      child: scrollBands,
                    ),
                  );
                }

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (needsHorizontalScroll)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6, left: 4),
                        child: Row(
                          children: [
                            Icon(Icons.swipe_left_rounded,
                                size: 14, color: theme.accentColor),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                '左右滑动调节 10 频段全部声学参数',
                                style: TextStyle(
                                    fontSize: 11, color: theme.textMuted),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    RecessedWell(
                      padding: EdgeInsets.symmetric(
                        vertical: 16,
                        horizontal: wellHorizontalPad,
                      ),
                      borderRadius: MellowRadii.borderR20,
                      child: SizedBox(
                        height: 192,
                        child: scrollBands,
                      ),
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 16),

            // 重低音动态增强 (Bass Boost) + 3D 空间环绕声场 (Spatializer)
            // 使用自研平滑线性推子，既提供顺滑 0%~100% 连续调节体验，又保持 10 频段 Material Slider 精准计数
            LayoutBuilder(
              builder: (context, constraints) {
                final isCompact = constraints.maxWidth < 520;
                final bassCard = _SoftDspEffectCard(
                  icon: Icons.speaker_group_rounded,
                  title: '重低音动态增强',
                  subtitle: 'Bass Boost · Sub-Bass 低频下潜',
                  value: eq.bassBoostStrength,
                  isDspEnabled: eq.isEnabled,
                  accentColor: const Color(0xFFEC4899),
                  theme: theme,
                  onChanged: eq.setBassBoostStrength,
                );
                final spatialCard = _SoftDspEffectCard(
                  icon: Icons.surround_sound_rounded,
                  title: '3D 空间环绕声场',
                  subtitle: 'Spatializer · M/S 声场拓宽',
                  value: eq.spatializerStrength,
                  isDspEnabled: eq.isEnabled,
                  accentColor: const Color(0xFF6366F1),
                  theme: theme,
                  onChanged: eq.setSpatializerStrength,
                );

                if (isCompact) {
                  return Column(
                    children: [
                      bassCard,
                      const SizedBox(height: 10),
                      spatialCard,
                    ],
                  );
                }

                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: bassCard),
                    const SizedBox(width: 12),
                    Expanded(child: spatialCard),
                  ],
                );
              },
            ),
            const SizedBox(height: 16),

            // 底部开启状态开关与重置按钮（全窗口仅有 1 个 Switch）
            SizedBox(
              width: double.infinity,
              child: Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Switch.adaptive(
                        value: eq.isEnabled,
                        activeTrackColor: theme.accentColor,
                        onChanged: (_) => eq.toggleEnabled(),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        eq.isEnabled ? '均衡器已启用' : '直通原声 (已旁路)',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: eq.isEnabled ? theme.textPrimary : theme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                  SoftButton(
                    label: '恢复默认 (Flat)',
                    icon: Icons.refresh_rounded,
                    onTap: () => eq.reset(),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );

    if (isBottomSheet) {
      return SafeArea(
        child: Padding(
          padding: EdgeInsets.only(bottom: viewInsets.bottom),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxDialogHeight),
            child: innerCard,
          ),
        ),
      );
    }

    return SafeArea(
      bottom: viewInsets.bottom <= 0,
      child: Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: EdgeInsets.symmetric(
          horizontal: isCompactScreen ? 10 : 16,
          vertical: isCompactScreen ? 16 : 20,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 740,
            maxHeight: maxDialogHeight,
          ),
          child: innerCard,
        ),
      ),
    );
  }

  Widget _buildDspEngineStatusBadge(EqualizerManager eq, ThemeProvider theme, bool isDark) {
    final active = eq.isEnabled;
    final engineName = eq.activeDspEngineName;
    final statusColor = active ? const Color(0xFF10B981) : Colors.amber.shade700;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: statusColor.withValues(alpha: isDark ? 0.14 : 0.1),
        borderRadius: MellowRadii.borderR12,
        border: Border.all(color: statusColor.withValues(alpha: 0.28), width: 0.8),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
              boxShadow: active
                  ? [BoxShadow(color: statusColor.withValues(alpha: 0.55), blurRadius: 6)]
                  : null,
            ),
          ),
          const SizedBox(width: 8),
          Icon(
            active ? Icons.memory_rounded : Icons.motion_photos_paused_rounded,
            size: 15,
            color: statusColor,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              active ? '$engineName · 实时生效' : '软旁路直通 · $engineName (已暂停处理)',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: active ? (isDark ? const Color(0xFF6EE7B7) : const Color(0xFF047857)) : theme.textSecondary,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// 桌面端预设横向滚轮/拖拽滚动行为：同时响应触控、鼠标左键拖拽与触控板
class _PresetHorizontalScrollBehavior extends MaterialScrollBehavior {
  const _PresetHorizontalScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.unknown,
      };
}

/// 声学预设横向选择条：支持鼠标拖拽、动态左右羽化与滚动引导按钮，避免边缘预设硬截断
class _EqualizerPresetBar extends StatefulWidget {
  final EqualizerManager eq;
  final ThemeProvider theme;

  const _EqualizerPresetBar({
    required this.eq,
    required this.theme,
  });

  @override
  State<_EqualizerPresetBar> createState() => _EqualizerPresetBarState();
}

class _EqualizerPresetBarState extends State<_EqualizerPresetBar> {
  final ScrollController _scrollController = ScrollController();
  bool _canScrollLeft = false;
  bool _canScrollRight = true;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_syncScrollHints);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncScrollHints());
  }

  @override
  void dispose() {
    _scrollController.removeListener(_syncScrollHints);
    _scrollController.dispose();
    super.dispose();
  }

  void _syncScrollHints() {
    if (!mounted || !_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final nextLeft = pos.pixels > 4.0;
    final nextRight = pos.maxScrollExtent > 4.0 &&
        pos.pixels < (pos.maxScrollExtent - 4.0);
    if (nextLeft != _canScrollLeft || nextRight != _canScrollRight) {
      setState(() {
        _canScrollLeft = nextLeft;
        _canScrollRight = nextRight;
      });
    }
  }

  void _scrollBy(double delta) {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final target =
        (pos.pixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _scrollController.animateTo(
      target,
      duration: MellowDurations.normal,
      curve: MellowDurations.smooth,
    );
  }

  Widget _buildArrowButton({
    required IconData icon,
    required String tooltip,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    final theme = widget.theme;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: MellowRadii.borderPill,
        child: AnimatedContainer(
          duration: MellowDurations.fast,
          width: 26,
          height: 30,
          decoration: BoxDecoration(
            color: enabled
                ? theme.cardColor
                : theme.cardColor.withValues(alpha: 0.35),
            borderRadius: MellowRadii.borderPill,
            border: Border.all(
              color: enabled
                  ? theme.borderColor.withValues(alpha: 0.7)
                  : theme.borderColor.withValues(alpha: 0.25),
              width: 0.9,
            ),
          ),
          child: Icon(
            icon,
            size: 16,
            color: enabled
                ? theme.accentColor
                : theme.textMuted.withValues(alpha: 0.4),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final eq = widget.eq;
    final leftColor =
        _canScrollLeft ? Colors.white.withValues(alpha: 0.08) : Colors.white;
    final rightColor =
        _canScrollRight ? Colors.white.withValues(alpha: 0.08) : Colors.white;

    return Row(
      children: [
        _buildArrowButton(
          icon: Icons.chevron_left_rounded,
          tooltip: '向左浏览预设',
          enabled: _canScrollLeft,
          onTap: () => _scrollBy(-180),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (_) {
              WidgetsBinding.instance.addPostFrameCallback((_) => _syncScrollHints());
              return false;
            },
            child: ShaderMask(
              shaderCallback: (Rect bounds) {
                return LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [
                    leftColor,
                    Colors.white,
                    Colors.white,
                    rightColor,
                  ],
                  stops: const [0.0, 0.05, 0.94, 1.0],
                ).createShader(bounds);
              },
              blendMode: BlendMode.dstIn,
              child: ScrollConfiguration(
                behavior: const _PresetHorizontalScrollBehavior(),
                child: SingleChildScrollView(
                  controller: _scrollController,
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    children: EqualizerPreset.values.map((preset) {
                      final isSelected = eq.currentPreset == preset;
                      return Padding(
                        padding: EdgeInsets.only(
                          right: preset == EqualizerPreset.values.last ? 0 : 8,
                        ),
                        child: SoftButton(
                          label: preset.label,
                          isActive: isSelected,
                          isPill: true,
                          onTap: () => eq.applyPreset(preset),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        _buildArrowButton(
          icon: Icons.chevron_right_rounded,
          tooltip: '向右浏览预设',
          enabled: _canScrollRight,
          onTap: () => _scrollBy(180),
        ),
      ],
    );
  }
}

/// 音效扩展能力卡片：封装图标、百分比徽章及平滑交互式线性推子
class _SoftDspEffectCard extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final double value;
  final bool isDspEnabled;
  final Color accentColor;
  final ThemeProvider theme;
  final ValueChanged<double> onChanged;

  const _SoftDspEffectCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.isDspEnabled,
    required this.accentColor,
    required this.theme,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveColor = isDspEnabled ? accentColor : theme.textMuted;
    final percentText = '${(value * 100).round()}%';

    return RecessedWell(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      borderRadius: MellowRadii.borderR16,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: effectiveColor.withValues(alpha: 0.14),
                  borderRadius: MellowRadii.borderR8,
                ),
                child: Icon(icon, size: 16, color: effectiveColor),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      subtitle,
                      style: TextStyle(fontSize: 10.5, color: theme.textMuted),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: effectiveColor.withValues(alpha: 0.14),
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Text(
                  percentText,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                    color: effectiveColor,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _SoftAcousticFader(
            value: value,
            activeColor: effectiveColor,
            inactiveColor: theme.isDarkMode ? Colors.white12 : Colors.black12,
            label: title,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }
}

/// 自研 Modern Soft UI 声学线性推子 (0.0 ~ 1.0)
/// 支持点按跳转、水平拖动以及无障碍语义，不引入额外的 Material Slider 节点。
class _SoftAcousticFader extends StatelessWidget {
  final double value;
  final Color activeColor;
  final Color inactiveColor;
  final String label;
  final ValueChanged<double> onChanged;

  const _SoftAcousticFader({
    required this.value,
    required this.activeColor,
    required this.inactiveColor,
    required this.label,
    required this.onChanged,
  });

  void _updateFromLocalOffset(double localDx, double maxWidth) {
    if (maxWidth <= 0) return;
    final normalized = (localDx / maxWidth).clamp(0.0, 1.0);
    onChanged(normalized);
  }

  @override
  Widget build(BuildContext context) {
    final clamped = value.clamp(0.0, 1.0);
    final inc = (clamped + 0.05).clamp(0.0, 1.0);
    final dec = (clamped - 0.05).clamp(0.0, 1.0);

    return Semantics(
      label: label,
      slider: true,
      value: '${(clamped * 100).round()}%',
      increasedValue: '${(inc * 100).round()}%',
      decreasedValue: '${(dec * 100).round()}%',
      onIncrease: () => onChanged(inc),
      onDecrease: () => onChanged(dec),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          const thumbSize = 14.0;
          final usableWidth = math.max(1.0, width - thumbSize);
          final thumbLeft = clamped * usableWidth;

          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (details) => _updateFromLocalOffset(details.localPosition.dx, width),
              onHorizontalDragStart: (details) => _updateFromLocalOffset(details.localPosition.dx, width),
              onHorizontalDragUpdate: (details) => _updateFromLocalOffset(details.localPosition.dx, width),
              child: SizedBox(
                height: 24,
                width: double.infinity,
                child: Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    // 底部轨道
                    Container(
                      height: 5,
                      width: double.infinity,
                      decoration: BoxDecoration(
                        color: inactiveColor,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    // 激活进度轨道
                    Container(
                      height: 5,
                      width: math.max(thumbSize * 0.5, thumbLeft + thumbSize * 0.5),
                      decoration: BoxDecoration(
                        color: activeColor,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                    // 圆形高光推子钮
                    Positioned(
                      left: thumbLeft,
                      child: Container(
                        width: thumbSize,
                        height: thumbSize,
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                          border: Border.all(color: activeColor, width: 2.5),
                          boxShadow: [
                            BoxShadow(
                              color: activeColor.withValues(alpha: 0.35),
                              blurRadius: 6,
                              offset: const Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
