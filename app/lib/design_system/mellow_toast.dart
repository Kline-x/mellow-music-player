import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../core/audio/audio_player_service.dart';
import 'theme_provider.dart';
import 'tokens.dart';

/// 底部防遮挡避让作用域：由主脚手架向内部页面透传底栏与悬浮播放条高度，
/// 使 `showMellowToast` 精准动态抬升，彻底消灭对 MiniPlayer 与导航栏的遮挡。
class MellowToastAvoidanceScope extends InheritedWidget {
  final double bottomAvoidanceOffset;
  final bool hasBottomNav;
  final bool hasMiniPlayer;

  const MellowToastAvoidanceScope({
    super.key,
    required this.bottomAvoidanceOffset,
    required this.hasBottomNav,
    required this.hasMiniPlayer,
    required super.child,
  });

  static MellowToastAvoidanceScope? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<MellowToastAvoidanceScope>();
  }

  @override
  bool updateShouldNotify(covariant MellowToastAvoidanceScope oldWidget) {
    return bottomAvoidanceOffset != oldWidget.bottomAvoidanceOffset ||
        hasBottomNav != oldWidget.hasBottomNav ||
        hasMiniPlayer != oldWidget.hasMiniPlayer;
  }
}

class _MellowToastManager {
  static OverlayEntry? _currentEntry;

  static void dismissCurrent() {
    final entry = _currentEntry;
    _currentEntry = null;
    if (entry != null && entry.mounted) {
      try {
        entry.remove();
      } catch (_) {}
    }
  }
}

/// 全局统一温润白瓷 / 深石墨轻提示胶囊 (彻底取代易遮挡 MiniPlayer 的底部 SnackBar)
///
/// - 自动感知 [MellowToastAvoidanceScope]、屏宽、软键盘与 `AudioPlayerService` 播放条状态；
/// - 动态抬升避让 `MiniPlayer` 与底部导航栏，不阻挡下方页面手势交互；
/// - 内置随宿主生命周期自动清理的定时器，测试环境与页面销毁零 Timer 泄漏。
void showMellowToast(
  BuildContext context,
  String message, {
  Duration duration = const Duration(seconds: 2),
  IconData? icon,
  Color? accentColor,
  bool isError = false,
}) {
  if (!context.mounted) return;

  final mediaQuery = MediaQuery.maybeOf(context);
  final screenWidth = mediaQuery?.size.width ?? 390.0;
  final viewPaddingBottom = mediaQuery?.viewPadding.bottom ?? 0.0;
  final viewInsetsBottom = mediaQuery?.viewInsets.bottom ?? 0.0;

  bool hasTrack = false;
  try {
    hasTrack = context.read<AudioPlayerService>().currentTrack != null;
  } on ProviderNotFoundException {
    hasTrack = false;
  } catch (_) {
    hasTrack = false;
  }

  bool isDark = false;
  Color resolvedAccent = const Color(0xFF3B82F6);
  try {
    final theme = context.read<ThemeProvider>();
    isDark = theme.isDarkMode;
    resolvedAccent = accentColor ?? theme.accentColor;
  } on ProviderNotFoundException {
    isDark = Theme.of(context).brightness == Brightness.dark;
    resolvedAccent = accentColor ?? Theme.of(context).colorScheme.primary;
  } catch (_) {}

  final scope = MellowToastAvoidanceScope.maybeOf(context);
  final double bottomOffset;
  if (viewInsetsBottom > 0) {
    bottomOffset = viewInsetsBottom + 16.0;
  } else if (scope != null) {
    bottomOffset = scope.bottomAvoidanceOffset;
  } else if (screenWidth < 720) {
    // 移动端独立上下文兜底：有曲目时抬升至悬浮 MiniPlayer 与底栏上方
    bottomOffset = (hasTrack ? 154.0 : 84.0) + viewPaddingBottom;
  } else {
    // 桌面端：避让 78dp 底部播放 Dock
    bottomOffset = 94.0 + viewPaddingBottom;
  }

  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null || !overlay.mounted) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: duration,
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(16, 0, 16, bottomOffset),
        shape: RoundedRectangleBorder(borderRadius: MellowRadii.borderR16),
      ),
    );
    return;
  }

  _MellowToastManager.dismissCurrent();

  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (overlayCtx) => Positioned(
      left: 16,
      right: 16,
      bottom: bottomOffset,
      child: IgnorePointer(
        ignoring: true,
        child: Material(
          color: Colors.transparent,
          child: Center(
            child: _MellowToastCard(
              message: message,
              duration: duration,
              isDark: isDark,
              accentColor: isError ? const Color(0xFFEF4444) : resolvedAccent,
              icon: icon ??
                  (isError
                      ? Icons.error_outline_rounded
                      : Icons.check_circle_outline_rounded),
              onDismissed: () {
                if (_MellowToastManager._currentEntry == entry) {
                  _MellowToastManager.dismissCurrent();
                } else if (entry.mounted) {
                  try {
                    entry.remove();
                  } catch (_) {}
                }
              },
            ),
          ),
        ),
      ),
    ),
  );

  _MellowToastManager._currentEntry = entry;
  overlay.insert(entry);
}

class _MellowToastCard extends StatefulWidget {
  final String message;
  final Duration duration;
  final bool isDark;
  final Color accentColor;
  final IconData icon;
  final VoidCallback onDismissed;

  const _MellowToastCard({
    required this.message,
    required this.duration,
    required this.isDark,
    required this.accentColor,
    required this.icon,
    required this.onDismissed,
  });

  @override
  State<_MellowToastCard> createState() => _MellowToastCardState();
}

class _MellowToastCardState extends State<_MellowToastCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animController;
  late final Animation<double> _opacity;
  late final Animation<Offset> _slide;
  Timer? _dismissTimer;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: MellowDurations.fast,
      reverseDuration: MellowDurations.fast,
    );
    _opacity = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeOutCubic,
    );
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.22),
      end: Offset.zero,
    ).animate(CurvedAnimation(
      parent: _animController,
      curve: Curves.easeOutCubic,
    ));

    _animController.forward();
    final stayMs = widget.duration.inMilliseconds.clamp(600, 8000);
    _dismissTimer = Timer(Duration(milliseconds: stayMs), _beginDismiss);
  }

  Future<void> _beginDismiss() async {
    if (!mounted) return;
    try {
      await _animController.reverse();
    } catch (_) {}
    if (mounted) {
      widget.onDismissed();
    }
  }

  @override
  void dispose() {
    _dismissTimer?.cancel();
    _animController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = MellowColors.card(widget.isDark).withValues(alpha: 0.96);
    final borderColor = widget.isDark
        ? Colors.white.withValues(alpha: 0.14)
        : MellowColors.borderLight.withValues(alpha: 0.95);
    final textColor = MellowColors.textPrimary(widget.isDark);

    return FadeTransition(
      opacity: _opacity,
      child: SlideTransition(
        position: _slide,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: MellowRadii.borderPill,
              border: Border.all(color: borderColor, width: 0.9),
              boxShadow: widget.isDark
                  ? MellowShadows.floatingPillDark
                  : MellowShadows.floatingPillLight,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: widget.accentColor.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    widget.icon,
                    size: 14,
                    color: widget.accentColor,
                  ),
                ),
                const SizedBox(width: 9),
                Flexible(
                  child: Text(
                    widget.message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: textColor,
                      height: 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
