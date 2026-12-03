import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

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
    final availableHeight = math.max(
      240.0,
      screenSize.height - safePadding.vertical - viewInsets.bottom - insetPadding.vertical,
    );
    final resolvedMaxHeight = maxHeight != null
        ? math.min(maxHeight!, availableHeight)
        : math.min(screenSize.height * maxHeightFactor, availableHeight);

    return SafeArea(
      child: AnimatedPadding(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOut,
        padding: EdgeInsets.only(bottom: viewInsets.bottom),
        child: Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          insetPadding: insetPadding,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: maxWidth,
              maxHeight: resolvedMaxHeight,
            ),
            child: SoftCard(
              padding: contentPadding,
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
      ),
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
