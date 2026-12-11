import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../core/audio/audio_player_service.dart';
import 'theme_provider.dart';

/// 动态声学流体径向弥散光晕背景
/// 采用零实时模糊开销的 RadialGradient 多层叠加，并结合生命周期、TickerMode、
/// 播放状态与光晕强度实现毫秒级按需冻结，保证空闲态零帧重绘功耗。
class AcousticMeshGlow extends StatefulWidget {
  final Widget? child;
  final List<Color>? colors;
  final double? customIntensity;
  final bool enableAnimation;

  const AcousticMeshGlow({
    super.key,
    this.child,
    this.colors,
    this.customIntensity,
    this.enableAnimation = true,
  });

  @override
  State<AcousticMeshGlow> createState() => _AcousticMeshGlowState();
}

class _AcousticMeshGlowState extends State<AcousticMeshGlow>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final AnimationController _controller;

  bool _isAppActive = true;
  bool _lastIsPlaying = false;
  bool _lastTickerEnabled = true;
  double _lastIntensity = 0.65;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _isAppActive = _isLifecycleActive(WidgetsBinding.instance.lifecycleState);
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    );
  }

  bool _isLifecycleActive(AppLifecycleState? state) {
    // 测试环境下 lifecycleState 可能为 null，默认视作活跃，仅在退后台/失焦时冻结
    return state == null || state == AppLifecycleState.resumed;
  }

  bool get _shouldAnimate =>
      widget.enableAnimation &&
      _isAppActive &&
      _lastIsPlaying &&
      _lastTickerEnabled &&
      _lastIntensity > 0.01 &&
      !(!kIsWeb &&
          defaultTargetPlatform == TargetPlatform.windows &&
          !AudioPlayerService.isRunningInTest);

  void _syncAnimationState() {
    if (!mounted) return;
    final shouldAnimate = _shouldAnimate;
    if (shouldAnimate && !_controller.isAnimating) {
      // AnimationController.repeat 从当前 _value 平滑接续，避免重置跳变
      _controller.repeat(reverse: true);
    } else if (!shouldAnimate && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = _isLifecycleActive(state);
    if (active != _isAppActive) {
      _isAppActive = active;
      _syncAnimationState();
    }
  }

  @override
  void didUpdateWidget(covariant AcousticMeshGlow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enableAnimation != widget.enableAnimation ||
        oldWidget.customIntensity != widget.customIntensity) {
      if (widget.customIntensity != null) {
        _lastIntensity = widget.customIntensity!.clamp(0.0, 1.0);
      }
      _syncAnimationState();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 仅订阅播放布尔态，杜绝进度等高频字段导致整棵背景树重建
    bool isPlaying = false;
    try {
      isPlaying = context.select<AudioPlayerService, bool>((p) => p.isPlaying);
    } on ProviderNotFoundException {
      isPlaying = false;
    }

    // 仅订阅光晕所需的强度与强调色
    double themeIntensity = 0.65;
    Color accent = const Color(0xFF3B82F6);
    try {
      final themeGlow = context.select<ThemeProvider, (double, Color)>(
        (t) => (t.glowIntensity, t.accentColor),
      );
      themeIntensity = themeGlow.$1;
      accent = themeGlow.$2;
    } on ProviderNotFoundException {
      // 独立预览场景无 ThemeProvider 时安全回退默认声学强调色
    }

    final bool tickerEnabled = TickerMode.valuesOf(context).enabled;
    final double intensity =
        (widget.customIntensity ?? themeIntensity).clamp(0.0, 1.0);

    _lastIsPlaying = isPlaying;
    _lastTickerEnabled = tickerEnabled;
    _lastIntensity = intensity;
    _syncAnimationState();

    // 默认提取 3 处声学色
    final baseColors = widget.colors ??
        [
          accent.withValues(alpha: 0.45 * intensity),
          const Color(0xFF8B5CF6).withValues(alpha: 0.35 * intensity),
          const Color(0xFFEC4899).withValues(alpha: 0.30 * intensity),
        ];

    final Widget glowLayer = intensity <= 0.01
        ? const SizedBox.shrink()
        : IgnorePointer(
            child: FittedBox(
              fit: BoxFit.fill,
              child: SizedBox(
                width: 320,
                height: 180,
                child: RepaintBoundary(
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (context, _) {
                      final q = (_controller.value * 180).round() / 180.0;
                      return CustomPaint(
                        painter: _MeshGlowPainter(
                          colors: baseColors,
                          progress: q,
                          intensity: intensity,
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );

    return Stack(
      children: [
        Positioned.fill(child: glowLayer),
        if (widget.child != null) RepaintBoundary(child: widget.child!),
      ],
    );
  }
}

class _MeshGlowPainter extends CustomPainter {
  final List<Color> colors;
  final double progress;
  final double intensity;

  _MeshGlowPainter({
    required this.colors,
    required this.progress,
    required this.intensity,
  });

  static const List<double> _radialStops = [0.0, 0.32, 0.68, 1.0];

  void _drawRadialOrb(
    Canvas canvas, {
    required Offset center,
    required double radius,
    required Color baseColor,
  }) {
    if (radius <= 0 || baseColor.a <= 0.001) return;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final gradient = RadialGradient(
      colors: [
        baseColor,
        baseColor.withValues(alpha: baseColor.a * 0.52),
        baseColor.withValues(alpha: baseColor.a * 0.14),
        baseColor.withValues(alpha: 0.0),
      ],
      stops: _radialStops,
    );
    final paint = Paint()..shader = gradient.createShader(rect);
    canvas.drawCircle(center, radius, paint);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (intensity <= 0.01 || size.isEmpty || colors.isEmpty) return;

    final double baseSpan = math.max(size.width, size.shortestSide * 0.9);
    final Color c1 = colors[0];
    final Color c2 = colors.length > 1 ? colors[1] : colors[0];
    final Color c3 = colors.length > 2 ? colors[2] : colors[0];

    // 缓慢漂移轨迹 + 多层零模糊径向弥散光斑
    final dx1 = size.width * (0.25 + 0.1 * progress);
    final dy1 = size.height * (0.2 + 0.08 * (1.0 - progress));
    _drawRadialOrb(
      canvas,
      center: Offset(dx1, dy1),
      radius: math.max(baseSpan * 0.54, 180.0),
      baseColor: c1,
    );

    final dx2 = size.width * (0.75 - 0.12 * progress);
    final dy2 = size.height * (0.35 + 0.1 * progress);
    _drawRadialOrb(
      canvas,
      center: Offset(dx2, dy2),
      radius: math.max(baseSpan * 0.48, 160.0),
      baseColor: c2,
    );

    final dx3 = size.width * (0.5 + 0.15 * (progress - 0.5));
    final dy3 = size.height * (0.8 - 0.1 * progress);
    _drawRadialOrb(
      canvas,
      center: Offset(dx3, dy3),
      radius: math.max(baseSpan * 0.58, 200.0),
      baseColor: c3,
    );
  }

  @override
  bool shouldRepaint(covariant _MeshGlowPainter oldDelegate) {
    return oldDelegate.progress != progress ||
        oldDelegate.intensity != intensity ||
        !listEquals(oldDelegate.colors, colors);
  }
}
