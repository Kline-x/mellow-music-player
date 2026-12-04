import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';

/// 移动端标准 Soft UI 确认框（替代原生丑陋 AlertDialog）
Future<bool?> showMobileConfirmDialog(
  BuildContext context, {
  required String title,
  required String message,
  String cancelText = '取消',
  String confirmText = '确定',
  IconData icon = Icons.help_outline_rounded,
  bool isDestructive = false,
}) {
  return showDialog<bool>(
    context: context,
    builder: (dlgCtx) => _MobileSoftConfirmDialog(
      title: title,
      message: message,
      cancelText: cancelText,
      confirmText: confirmText,
      icon: icon,
      isDestructive: isDestructive,
    ),
  );
}

/// 移动端标准 Soft UI 信息说明弹窗（替代原生丑陋 AlertDialog）
Future<void> showMobileInfoDialog(
  BuildContext context, {
  required String title,
  required String body,
  IconData icon = Icons.info_outline_rounded,
  String? secondaryActionText,
  VoidCallback? onSecondaryAction,
  String closeText = '知道了',
}) {
  return showDialog<void>(
    context: context,
    builder: (dlgCtx) => _MobileSoftInfoDialog(
      title: title,
      body: body,
      icon: icon,
      secondaryActionText: secondaryActionText,
      onSecondaryAction: onSecondaryAction,
      closeText: closeText,
    ),
  );
}

class _MobileSoftConfirmDialog extends StatelessWidget {
  final String title;
  final String message;
  final String cancelText;
  final String confirmText;
  final IconData icon;
  final bool isDestructive;

  const _MobileSoftConfirmDialog({
    required this.title,
    required this.message,
    required this.cancelText,
    required this.confirmText,
    required this.icon,
    required this.isDestructive,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final highlightColor =
        isDestructive ? const Color(0xFFEF4444) : theme.accentColor;

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: SoftCard(
          padding: const EdgeInsets.all(20),
          borderRadius: MellowRadii.borderR24,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: highlightColor.withValues(alpha: 0.14),
                      borderRadius: MellowRadii.borderR12,
                    ),
                    child: Icon(icon, color: highlightColor, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.45,
                ),
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Text(
                    message,
                    style: TextStyle(
                      fontSize: 13.5,
                      color: theme.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  Expanded(
                    child: SoftButton(
                      label: cancelText,
                      isPill: true,
                      onTap: () => Navigator.of(context).pop(false),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: SoftButton(
                      label: confirmText,
                      isActive: true,
                      isPill: true,
                      activeColor: highlightColor,
                      onTap: () => Navigator.of(context).pop(true),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MobileSoftInfoDialog extends StatelessWidget {
  final String title;
  final String body;
  final IconData icon;
  final String? secondaryActionText;
  final VoidCallback? onSecondaryAction;
  final String closeText;

  const _MobileSoftInfoDialog({
    required this.title,
    required this.body,
    required this.icon,
    this.secondaryActionText,
    this.onSecondaryAction,
    required this.closeText,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SoftCard(
          padding: const EdgeInsets.all(20),
          borderRadius: MellowRadii.borderR24,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.14),
                      borderRadius: MellowRadii.borderR12,
                    ),
                    child: Icon(icon, color: theme.accentColor, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(context).height * 0.5,
                ),
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Text(
                    body,
                    style: TextStyle(
                      fontSize: 13,
                      color: theme.textSecondary,
                      height: 1.55,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (secondaryActionText != null && onSecondaryAction != null)
                    SoftButton(
                      label: secondaryActionText,
                      isPill: true,
                      onTap: () {
                        Navigator.of(context).pop();
                        onSecondaryAction!();
                      },
                    ),
                  SoftButton(
                    label: closeText,
                    isActive: true,
                    isPill: true,
                    onTap: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
