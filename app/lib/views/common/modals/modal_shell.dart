import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 判断音轨是否为试听曲目（如 VIP 试听片段或 iTunes 30 秒官方试听）
bool mellowIsPreviewTrack(Track track) {
  return track.isPreview || track.source.toLowerCase().contains('itunes');
}

/// 全站公共 30s 试听清晰徽标（供桌面端表格、歌词大屏及公共弹窗复用）
class MellowPreviewBadge extends StatelessWidget {
  final EdgeInsetsGeometry padding;
  final double fontSize;

  const MellowPreviewBadge({
    super.key,
    this.padding = const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
    this.fontSize = 9.5,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
          width: 0.7,
        ),
      ),
      child: Text(
        '30s 试听',
        style: TextStyle(
          color: const Color(0xFFD97706),
          fontSize: fontSize,
          fontWeight: FontWeight.bold,
          height: 1.1,
        ),
      ),
    );
  }
}

/// 计算弹窗与操作提示通用浮动 SnackBar 的底部安全边距，
/// 自动避让移动端底部导航条/MiniPlayer 与桌面端底栏播放控制条。
EdgeInsets mellowDialogSafeMargin(
  BuildContext context, {
  double horizontal = 16.0,
}) {
  final size = MediaQuery.maybeSizeOf(context);
  final viewPaddingBottom = MediaQuery.maybeViewPaddingOf(context)?.bottom ?? 0.0;
  bool hasTrack = false;
  try {
    hasTrack =
        Provider.of<AudioPlayerService?>(context, listen: false)?.currentTrack !=
            null;
  } catch (_) {}

  final isMobile = (size?.width ?? 1024) < 760;
  final double baseBottom = isMobile
      ? (hasTrack ? 152.0 : 84.0)
      : (hasTrack ? 104.0 : 96.0);
  return EdgeInsets.fromLTRB(
    horizontal,
    0,
    horizontal,
    baseBottom + viewPaddingBottom,
  );
}

/// 通用响应式防溢出弹窗外壳
/// 统一处理 SafeArea、软键盘 viewInsets 底部避让、动态最大宽高约束与内部滚动，
/// 杜绝桌面小窗与移动端软键盘弹出时的 RenderFlex overflow。
class MellowResponsiveDialogShell extends StatelessWidget {
  final double maxWidth;
  final double? maxHeight;
  final double maxHeightFactor;
  final EdgeInsets insetPadding;
  final EdgeInsets contentPadding;
  final BorderRadius? borderRadius;
  final Widget child;
  final bool scrollable;

  const MellowResponsiveDialogShell({
    super.key,
    this.maxWidth = 520,
    this.maxHeight,
    this.maxHeightFactor = 0.88,
    this.insetPadding = const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
    this.contentPadding = const EdgeInsets.all(22),
    this.borderRadius,
    required this.child,
    this.scrollable = true,
  });

  @override
  Widget build(BuildContext context) {
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final screenSize = MediaQuery.sizeOf(context);
    final safePadding = MediaQuery.paddingOf(context);
    final isKeyboardOpen = viewInsets.bottom > 0;

    // 软键盘弹出时紧凑化外边距与卡片内边距，留出最大化可视交互高度
    final effectiveInsetPadding = isKeyboardOpen
        ? EdgeInsets.symmetric(
            horizontal: math.min(insetPadding.horizontal / 2, 14.0),
            vertical: math.min(insetPadding.vertical / 2, 8.0),
          )
        : insetPadding;
    final effectiveContentPadding = isKeyboardOpen
        ? EdgeInsets.symmetric(
            horizontal: math.min(contentPadding.horizontal / 2, 16.0),
            vertical: math.min(contentPadding.vertical / 2, 14.0),
          )
        : contentPadding;

    // 软键盘开启时底部安全区已被键盘覆盖，仅计入未被键盘吞并的底部安全区，避免重复扣距
    final effectiveSafeBottom =
        math.max(0.0, safePadding.bottom - viewInsets.bottom);
    final availableHeight = math.max(
      120.0,
      screenSize.height -
          safePadding.top -
          effectiveSafeBottom -
          viewInsets.bottom -
          effectiveInsetPadding.vertical,
    );
    final resolvedMaxHeight = maxHeight != null
        ? math.min(maxHeight!, availableHeight)
        : math.min(
            isKeyboardOpen
                ? availableHeight
                : screenSize.height * maxHeightFactor,
            availableHeight,
          );

    // 移除外层冗余的 AnimatedPadding(viewInsets.bottom)，将键盘避让全权交由原生 Dialog 单次处理，
    // 彻底消除软键盘弹起时的双倍扣距压扁裁切。
    return SafeArea(
      bottom: !isKeyboardOpen,
      child: Dialog(
        backgroundColor: Colors.transparent,
        elevation: 0,
        insetPadding: effectiveInsetPadding,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: maxWidth,
            maxHeight: resolvedMaxHeight,
          ),
          child: SoftCard(
            padding: effectiveContentPadding,
            borderRadius: borderRadius ?? MellowRadii.borderR24,
            child: scrollable
                ? SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    child: child,
                  )
                : child,
          ),
        ),
      ),
    );
  }
}

/// 粘性头尾弹窗布局：固定顶部 Header 与底部操作栏，中间内容在矮屏或软键盘态下紧凑自适应滚动，
/// 确保标题与提交/取消按钮始终完整停留在可视高度内可点击。
class MellowStickyDialogLayout extends StatelessWidget {
  final Widget header;
  final Widget body;
  final Widget? footer;
  final double spacing;
  final double compactSpacing;

  const MellowStickyDialogLayout({
    super.key,
    required this.header,
    required this.body,
    this.footer,
    this.spacing = 16,
    this.compactSpacing = 10,
  });

  @override
  Widget build(BuildContext context) {
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final gap = isKeyboardOpen ? compactSpacing : spacing;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        header,
        SizedBox(height: gap),
        Flexible(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            child: body,
          ),
        ),
        if (footer != null) ...[
          SizedBox(height: gap),
          footer!,
        ],
      ],
    );
  }
}

/// 通用弹窗头部标题栏（图标 + 标题/副标题 + 关闭按钮），全面使用 Flexible/Expanded 防窄屏溢出
class MellowDialogHeader extends StatelessWidget {
  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final ThemeProvider theme;
  final VoidCallback onClose;
  final bool circleIconBackground;

  const MellowDialogHeader({
    super.key,
    required this.icon,
    this.iconColor,
    required this.title,
    this.subtitle,
    required this.theme,
    required this.onClose,
    this.circleIconBackground = false,
  });

  @override
  Widget build(BuildContext context) {
    final effectiveColor = iconColor ?? theme.accentColor;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: effectiveColor.withValues(alpha: 0.15),
            shape: circleIconBackground ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: circleIconBackground ? null : MellowRadii.borderR12,
          ),
          child: Icon(icon, color: effectiveColor, size: 22),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 17.5,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!,
                  style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: 6),
        IconButton(
          icon: Icon(Icons.close_rounded, color: theme.textMuted, size: 20),
          tooltip: '关闭',
          onPressed: onClose,
          visualDensity: VisualDensity.compact,
        ),
      ],
    );
  }
}

/// 标准化 Modern Soft UI 确认弹窗，统一替代原生 AlertDialog
class MellowConfirmModal extends StatelessWidget {
  final String title;
  final String message;
  final String confirmLabel;
  final String cancelLabel;
  final IconData icon;
  final Color? confirmColor;
  final bool isDanger;

  const MellowConfirmModal({
    super.key,
    required this.title,
    required this.message,
    this.confirmLabel = '确认',
    this.cancelLabel = '取消',
    this.icon = Icons.help_outline_rounded,
    this.confirmColor,
    this.isDanger = false,
  });

  static Future<bool> show(
    BuildContext context, {
    required String title,
    required String message,
    String confirmLabel = '确认',
    String cancelLabel = '取消',
    IconData? icon,
    Color? confirmColor,
    bool isDanger = false,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (_) => MellowConfirmModal(
        title: title,
        message: message,
        confirmLabel: confirmLabel,
        cancelLabel: cancelLabel,
        icon: icon ??
            (isDanger
                ? Icons.warning_amber_rounded
                : Icons.help_outline_rounded),
        confirmColor: confirmColor,
        isDanger: isDanger,
      ),
    );
    return result == true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final resolvedColor = confirmColor ??
        (isDanger ? const Color(0xFFEF4444) : theme.accentColor);

    return MellowResponsiveDialogShell(
      maxWidth: 420,
      scrollable: false,
      contentPadding: const EdgeInsets.all(22),
      child: MellowStickyDialogLayout(
        spacing: 14,
        compactSpacing: 10,
        header: MellowDialogHeader(
          icon: icon,
          iconColor: resolvedColor,
          title: title,
          theme: theme,
          onClose: () => Navigator.of(context).pop(false),
        ),
        body: Text(
          message,
          style: TextStyle(
            fontSize: 13.5,
            height: 1.5,
            color: theme.textSecondary,
          ),
        ),
        footer: Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              SoftButton(
                label: cancelLabel,
                onTap: () => Navigator.of(context).pop(false),
              ),
              SoftButton(
                label: confirmLabel,
                isActive: true,
                activeColor: resolvedColor,
                isPill: true,
                onTap: () => Navigator.of(context).pop(true),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
