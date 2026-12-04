import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../design_system/tokens.dart';
import '../design_system/theme_provider.dart';
import '../design_system/soft_button.dart';
import '../design_system/recessed_well.dart';
import '../design_system/acoustic_mesh_glow.dart';
import '../design_system/mellow_image.dart';
import '../design_system/mellow_logo.dart';
import '../core/audio/audio_player_service.dart';
import '../core/audio/track_model.dart';
import '../core/window/desktop_floating_lyric_service.dart';
import '../views/desktop/desktop_views.dart';
import '../views/desktop/desktop_search_view.dart';
import '../views/desktop/desktop_scenario_view.dart';
import '../views/desktop/fullscreen_lyrics_view.dart';
import '../views/desktop/desktop_floating_lyric_bar.dart';
import '../views/common/modals.dart';

class _CustomCallbackIntent extends Intent {
  final VoidCallback callback;
  const _CustomCallbackIntent(this.callback);
}

/// 具有文本输入感知能力的全局快捷键管理器
/// 当焦点真正处于 EditableText / TextField 内部时，放行单键字符与方向键，
/// 彻底避免无限制向下扫描根焦点子树导致页面含未聚焦输入框时快捷键全瘫痪。
class ContextAwareShortcutManager extends ShortcutManager {
  ContextAwareShortcutManager({super.shortcuts});

  static const String rootFocusDebugLabel = 'desktop_root_focus';

  /// 精确探测当前全局焦点是否处于文本编辑输入控件自身或祖先之内
  static bool isTextInputFocused() {
    final primaryFocus = FocusManager.instance.primaryFocus;
    if (primaryFocus == null) return false;
    if (primaryFocus.debugLabel == rootFocusDebugLabel) return false;

    final ctx = primaryFocus.context;
    if (ctx == null) return false;

    // 1. 直接检查当前焦点节点所属控件是否为文本编辑控件
    if (ctx.widget is EditableText) return true;
    if (ctx is StatefulElement && ctx.state is EditableTextState) return true;

    // 2. 向上检查祖先是否包含 EditableTextState / EditableText（TextField 的 Focus 位于 EditableText 内部）
    if (ctx.findAncestorStateOfType<EditableTextState>() != null ||
        ctx.findAncestorWidgetOfExactType<EditableText>() != null) {
      return true;
    }

    return false;
  }

  @override
  KeyEventResult handleKeypress(BuildContext context, KeyEvent event) {
    if (isTextInputFocused()) {
      // 处于文本输入时，仅放行带 Ctrl / Cmd 修饰键的全局组合键 (如 Ctrl+K, Cmd+K)，
      // 其余所有单键 (空格、英文字母、方向键、回车) 100% 放行给输入法与编辑光标
      final hasModifier = HardwareKeyboard.instance.isControlPressed ||
          HardwareKeyboard.instance.isMetaPressed;
      if (!hasModifier) {
        return KeyEventResult.ignored;
      }
    }
    return super.handleKeypress(context, event);
  }
}

class ContextAwareShortcuts extends StatelessWidget {
  final Map<ShortcutActivator, VoidCallback> bindings;
  final Widget child;

  const ContextAwareShortcuts({
    super.key,
    required this.bindings,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    return Shortcuts.manager(
      manager: ContextAwareShortcutManager(
        shortcuts: <ShortcutActivator, Intent>{
          for (final entry in bindings.entries)
            entry.key: _CustomCallbackIntent(entry.value),
        },
      ),
      child: Actions(
        actions: <Type, Action<Intent>>{
          _CustomCallbackIntent: CallbackAction<_CustomCallbackIntent>(
            onInvoke: (_CustomCallbackIntent intent) => intent.callback(),
          ),
        },
        child: child,
      ),
    );
  }
}

/// 桌面端完整工作台脚手架 (DesktopScaffold)
class DesktopScaffold extends StatefulWidget {
  const DesktopScaffold({super.key});

  @override
  State<DesktopScaffold> createState() => _DesktopScaffoldState();
}

class _DesktopScaffoldState extends State<DesktopScaffold> {
  String _activeView = 'discover';
  String? _artistDetailParam;
  String? _toplistDetailParam;
  bool _isQueueOpen = false;
  bool _isFullscreenLyrics = false;
  final FocusNode _rootFocusNode = FocusNode(
    debugLabel: ContextAwareShortcutManager.rootFocusDebugLabel,
  );

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleGlobalHardwareKeyEvent);
  }

  void _toggleFloatingLyric() {
    DesktopFloatingLyricService.instance.toggleEnabled();
  }

  @override
  void dispose() {
    _rootFocusNode.dispose();
    HardwareKeyboard.instance.removeHandler(_handleGlobalHardwareKeyEvent);
    super.dispose();
  }

  bool _handleGlobalHardwareKeyEvent(KeyEvent event) {
    if (event is! KeyDownEvent) return false;
    final player = context.read<AudioPlayerService>();
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.mediaPlayPause) {
      player.togglePlay();
      return true;
    } else if (key == LogicalKeyboardKey.mediaPlay) {
      player.play();
      return true;
    } else if (key == LogicalKeyboardKey.mediaPause) {
      player.pause();
      return true;
    } else if (key == LogicalKeyboardKey.mediaTrackNext) {
      player.next();
      return true;
    } else if (key == LogicalKeyboardKey.mediaTrackPrevious) {
      player.previous();
      return true;
    } else if (key == LogicalKeyboardKey.mediaStop) {
      player.pause();
      return true;
    }
    return false;
  }

  // 浏览器级真实导航历史栈
  final List<Map<String, String?>> _history = [
    {'view': 'discover', 'extra': null}
  ];
  int _historyIndex = 0;

  void _navigateTo(String viewId, [String? extra]) {
    if (_activeView == viewId &&
        (_artistDetailParam == extra || _toplistDetailParam == extra)) {
      return;
    }
    if (_historyIndex < _history.length - 1) {
      _history.removeRange(_historyIndex + 1, _history.length);
    }
    _history.add({'view': viewId, 'extra': extra});
    _historyIndex = _history.length - 1;

    setState(() {
      _activeView = viewId;
      if (viewId == 'artist_detail') {
        _artistDetailParam = extra ?? '周杰伦';
      } else if (viewId == 'toplist_detail' || viewId == 'playlist_detail') {
        _toplistDetailParam = extra ?? '飙升榜';
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _activeView != 'search') _rootFocusNode.requestFocus();
    });
  }

  void _goBack() {
    if (_historyIndex > 0) {
      _historyIndex--;
      final item = _history[_historyIndex];
      setState(() {
        _activeView = item['view']!;
        if (item['view'] == 'artist_detail') {
          _artistDetailParam = item['extra'];
        } else if (item['view'] == 'toplist_detail' ||
            item['view'] == 'playlist_detail') {
          _toplistDetailParam = item['extra'];
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _activeView != 'search') _rootFocusNode.requestFocus();
      });
    }
  }

  void _goForward() {
    if (_historyIndex < _history.length - 1) {
      _historyIndex++;
      final item = _history[_historyIndex];
      setState(() {
        _activeView = item['view']!;
        if (item['view'] == 'artist_detail') {
          _artistDetailParam = item['extra'];
        } else if (item['view'] == 'toplist_detail' ||
            item['view'] == 'playlist_detail') {
          _toplistDetailParam = item['extra'];
        }
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _activeView != 'search') _rootFocusNode.requestFocus();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    final shortcuts = <ShortcutActivator, VoidCallback>{
      // 1. 空格播放 / 暂停
      const SingleActivator(LogicalKeyboardKey.space): () =>
          player.togglePlay(),
      // 2. 全局搜索 (Ctrl+K / Cmd+K)
      const SingleActivator(LogicalKeyboardKey.keyK, control: true): () {
        _navigateTo('search');
      },
      const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () {
        _navigateTo('search');
      },
      // 3. 快退 5 秒 / 快进 5 秒，及 Cmd/Ctrl + 左右方向键切歌
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
        player.seek(player.currentPosition - const Duration(seconds: 5));
      },
      const SingleActivator(LogicalKeyboardKey.arrowRight): () {
        player.seek(player.currentPosition + const Duration(seconds: 5));
      },
      const SingleActivator(LogicalKeyboardKey.arrowLeft, control: true): () =>
          player.previous(),
      const SingleActivator(LogicalKeyboardKey.arrowLeft, meta: true): () =>
          player.previous(),
      const SingleActivator(LogicalKeyboardKey.arrowRight, control: true): () =>
          player.next(),
      const SingleActivator(LogicalKeyboardKey.arrowRight, meta: true): () =>
          player.next(),
      // 4. 音量调节
      const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
          player.setVolume(player.volume + 0.05),
      const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
          player.setVolume(player.volume - 0.05),
      // 5. 静音切换
      const SingleActivator(LogicalKeyboardKey.keyM): () => player.toggleMute(),
      // 6. 巨幕全屏歌词
      const SingleActivator(LogicalKeyboardKey.keyL): () {
        setState(() => _isFullscreenLyrics = !_isFullscreenLyrics);
      },
      // 7. 待播队列抽屉
      const SingleActivator(LogicalKeyboardKey.keyQ): () {
        setState(() => _isQueueOpen = !_isQueueOpen);
      },
      // 8. ESC 退出全屏或抽屉
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (_isFullscreenLyrics) {
          setState(() => _isFullscreenLyrics = false);
        } else if (_isQueueOpen) {
          setState(() => _isQueueOpen = false);
        }
      },
      // 9. 硬件多媒体按键直通绑定
      const SingleActivator(LogicalKeyboardKey.mediaPlayPause): () =>
          player.togglePlay(),
      const SingleActivator(LogicalKeyboardKey.mediaPlay): () => player.play(),
      const SingleActivator(LogicalKeyboardKey.mediaPause): () => player.pause(),
      const SingleActivator(LogicalKeyboardKey.mediaTrackNext): () =>
          player.next(),
      const SingleActivator(LogicalKeyboardKey.mediaTrackPrevious): () =>
          player.previous(),
      const SingleActivator(LogicalKeyboardKey.mediaStop): () => player.pause(),
      const SingleActivator(LogicalKeyboardKey.audioVolumeMute): () =>
          player.toggleMute(),
      const SingleActivator(LogicalKeyboardKey.audioVolumeUp): () =>
          player.setVolume(player.volume + 0.05),
      const SingleActivator(LogicalKeyboardKey.audioVolumeDown): () =>
          player.setVolume(player.volume - 0.05),
      // 10. 桌面悬浮动效歌词显隐切换 (Ctrl+D / Cmd+D)
      const SingleActivator(LogicalKeyboardKey.keyD, control: true):
          _toggleFloatingLyric,
      const SingleActivator(LogicalKeyboardKey.keyD, meta: true):
          _toggleFloatingLyric,
    };

    return ContextAwareShortcuts(
      bindings: shortcuts,
      child: Focus(
        focusNode: _rootFocusNode,
        autofocus: true,
        child: Scaffold(
          backgroundColor: theme.canvasColor,
          body: Stack(
            fit: StackFit.expand,
            children: [
              // 1. 全局声学弥散流体光晕背景
              const Positioned.fill(child: AcousticMeshGlow()),

              // 2. 主体工作台三栏布局
              Positioned.fill(
                child: Column(
                  children: [
                    // 顶部拟物标题栏 (TitleBar)
                    _buildTitleBar(context, theme),

                    // 主体区域：左侧微凹胶囊侧边栏 + 中央页面插槽
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, mainConstraints) {
                          final isCompactSidebar =
                              mainConstraints.maxWidth < 1040;
                          return Row(
                            children: [
                              // 左侧侧边栏 (自适应宽屏全展开 / 紧凑屏图标坞)
                              _buildSidebar(context, theme,
                                  isCompact: isCompactSidebar),

                              // 中央工作区
                              Expanded(
                                child: ClipRRect(
                                  child: _buildCurrentView(),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),

                    // 底部签名级悬浮播放底栏 (已抽离为独立局部订阅组件)
                    DesktopBottomPlayerDock(
                      isFullscreenLyrics: _isFullscreenLyrics,
                      isQueueOpen: _isQueueOpen,
                      onOpenFullscreenLyrics: () =>
                          setState(() => _isFullscreenLyrics = true),
                      onToggleQueue: () =>
                          setState(() => _isQueueOpen = !_isQueueOpen),
                    ),
                  ],
                ),
              ),

              // 3. 右侧滑出的待播队列抽屉
              if (_isQueueOpen)
                Positioned(
                  top: 54,
                  bottom: 96,
                  right: 16,
                  child: PlaybackQueueView(
                    onClose: () => setState(() => _isQueueOpen = false),
                  ),
                ),

              // 4. 独立局部订阅的播放异常提示横幅
              const Positioned(
                top: 58,
                left: 16,
                right: 16,
                child: _DesktopPlaybackNoticeBanner(),
              ),

              // 5. 桌面悬浮歌词：macOS / Windows 交由独立原生顶层窗口承载并静默推送；
              //    仅在无独立原生歌词窗的平台（如 Linux / 通用测试）于 Stack 内渲染内嵌条。
              const Positioned(
                top: 0,
                left: 0,
                width: 0,
                height: 0,
                child: _NativeFloatingLyricSyncBridge(),
              ),
              Positioned.fill(
                child: ListenableBuilder(
                  listenable: DesktopFloatingLyricService.instance,
                  builder: (context, _) {
                    final lyricService = DesktopFloatingLyricService.instance;
                    if (!lyricService.isEnabled ||
                        lyricService.hasNativeFloatingWindow) {
                      return const IgnorePointer(child: SizedBox.shrink());
                    }
                    return DesktopFloatingLyricBar(
                      onClose: _toggleFloatingLyric,
                    );
                  },
                ),
              ),

              // 6. 巨幕沉浸动效大屏歌词覆盖层
              if (_isFullscreenLyrics)
                Positioned.fill(
                  child: DesktopFullscreenLyricsView(
                    onClose: () => setState(() => _isFullscreenLyrics = false),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  // 顶部现代桌面沉浸应用栏 (集成交通灯避让、品牌标识、路由导航栈与全局即时搜索)
  Widget _buildTitleBar(BuildContext context, ThemeProvider theme) {
    final isDark = theme.isDarkMode;
    final isMac = Theme.of(context).platform == TargetPlatform.macOS;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 960;
        final leftPadding = isMac ? 78.0 : (isCompact ? 12.0 : 20.0);
        return Container(
          height: 56,
          decoration: BoxDecoration(
            color: MellowColors.canvas(isDark).withValues(alpha: 0.85),
            border: Border(
              bottom: BorderSide(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.06)
                    : Colors.black.withValues(alpha: 0.04),
                width: 0.5,
              ),
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: (_) {
                    if (!kIsWeb && (Platform.isMacOS || Platform.isWindows)) {
                      const MethodChannel('com.kline.mellow_music/window')
                          .invokeMethod('startDrag')
                          .catchError((_) => null);
                    }
                  },
                ),
              ),
              Padding(
                padding: EdgeInsets.only(
                  left: leftPadding,
                  right: isCompact ? 12 : 20,
                ),
                child: Row(
                  children: [
              // 品牌与路由导航
              Row(
                children: [
                  const MellowBrandLogo(
                    size: 28,
                    borderRadius: 8,
                    showGlow: true,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    isCompact ? '润音' : 'Mellow Music · 润音',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                      color: theme.textPrimary,
                      letterSpacing: 0.5,
                    ),
                  ),
                  SizedBox(width: isCompact ? 10 : 18),
                  // 路由前进后退按钮 (真实多级导航栈)
                  Row(
                    children: [
                      SoftButton(
                        icon: Icons.chevron_left_rounded,
                        iconSize: 20,
                        tooltip: _historyIndex > 0 ? '后退' : '无更早历史',
                        isCircle: true,
                        padding: const EdgeInsets.all(6),
                        onTap: _historyIndex > 0 ? _goBack : null,
                      ),
                      const SizedBox(width: 4),
                      SoftButton(
                        icon: Icons.chevron_right_rounded,
                        iconSize: 20,
                        tooltip: _historyIndex < _history.length - 1
                            ? '前进'
                            : '无前进历史',
                        isCircle: true,
                        padding: const EdgeInsets.all(6),
                        onTap: _historyIndex < _history.length - 1
                            ? _goForward
                            : null,
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(width: 10),

              // 居中/全局全网即时搜索栏（场景页保持保留，避免标题栏两侧按钮位移）
              if (_activeView != 'search')
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: constraints.maxWidth < 900 ? 180 : 380,
                      ),
                      child: GestureDetector(
                        onTap: () => _navigateTo('search'),
                        child: RecessedWell(
                          height: 38,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          borderRadius: MellowRadii.borderPill,
                          child: Row(
                            children: [
                              Icon(Icons.search_rounded,
                                  size: 18, color: theme.accentColor),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  isCompact
                                      ? '搜索歌曲/歌手...'
                                      : '即时搜索全网歌曲、歌手、专辑...',
                                  style: TextStyle(
                                      fontSize: 12.5, color: theme.textMuted),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (constraints.maxWidth >= 860) ...[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? Colors.white10
                                        : Colors.black.withValues(alpha: 0.06),
                                    borderRadius: MellowRadii.borderR8,
                                  ),
                                  child: Text(
                                    (!kIsWeb && Platform.isMacOS)
                                        ? '⌘K'
                                        : 'Ctrl+K',
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: theme.textSecondary,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              else
                const Spacer(),
              const SizedBox(width: 10),

              // 右侧专业工具集
              Row(
                children: [
                  SoftButton(
                    icon: Icons.queue_music_rounded,
                    label: isCompact ? null : '导入歌单',
                    tooltip: '导入外部歌单',
                    isPill: !isCompact,
                    isCircle: isCompact,
                    padding: EdgeInsets.symmetric(
                        horizontal: isCompact ? 8 : 12, vertical: 7),
                    onTap: () => showDialog(
                      context: context,
                      builder: (_) => const ImportPlaylistModal(),
                    ),
                  ),
                  if (!isCompact) ...[
                    const SizedBox(width: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.05)
                            : Colors.black.withValues(alpha: 0.04),
                        borderRadius: MellowRadii.borderPill,
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.08)
                              : Colors.black.withValues(alpha: 0.04),
                          width: 0.5,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: AccentColorType.values.map((type) {
                          final isCurrent = theme.accentType == type;
                          final color = type.getColor(isDark);
                          return MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: () => theme.setAccentType(type),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 180),
                                margin:
                                    const EdgeInsets.symmetric(horizontal: 3),
                                padding: EdgeInsets.all(isCurrent ? 2 : 0),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  // 亮色模式双层高对比外环防隐身
                                  border: isCurrent
                                      ? Border.all(
                                          color: isDark
                                              ? Colors.white
                                                  .withValues(alpha: 0.92)
                                              : color.withValues(alpha: 0.92),
                                          width: 1.6,
                                        )
                                      : null,
                                ),
                                child: Container(
                                  width: isCurrent ? 14 : 12,
                                  height: isCurrent ? 14 : 12,
                                  decoration: BoxDecoration(
                                    color: color,
                                    shape: BoxShape.circle,
                                    border: isCurrent
                                        ? Border.all(
                                            color: Colors.white,
                                            width: 1.4,
                                          )
                                        : null,
                                    boxShadow: isCurrent
                                        ? [
                                            BoxShadow(
                                              color:
                                                  color.withValues(alpha: 0.45),
                                              blurRadius: 6,
                                              offset: const Offset(0, 1),
                                            )
                                          ]
                                        : null,
                                  ),
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
              ),
            ],
          ),
        );
      },
    );
  }

  // 左侧现代化自适应侧边栏
  Widget _buildSidebar(BuildContext context, ThemeProvider theme,
      {bool isCompact = false}) {
    final isDark = theme.isDarkMode;
    return Container(
      width: isCompact ? 68 : 210,
      decoration: BoxDecoration(
        color: MellowColors.card(isDark).withValues(alpha: 0.35),
        border: Border(
          right: BorderSide(
            color: isDark
                ? Colors.white.withValues(alpha: 0.05)
                : Colors.black.withValues(alpha: 0.04),
            width: 0.5,
          ),
        ),
      ),
      child: ListView(
        padding:
            EdgeInsets.fromLTRB(isCompact ? 8 : 12, 12, isCompact ? 8 : 12, 0),
        children: [
          if (!isCompact) _buildNavGroupTitle('在线音乐', isDark),
          _buildNavItem('discover', '发现音乐', Icons.explore_rounded,
              isCompact: isCompact),
          _buildNavItem('search', '全网搜索', Icons.search_rounded,
              isCompact: isCompact),
          _buildNavItem('playlists', '歌单广场', Icons.queue_music_rounded,
              isCompact: isCompact),
          _buildNavItem('scenarios', '场景歌单', Icons.auto_awesome_motion_rounded,
              isCompact: isCompact),
          _buildNavItem('toplist', '巅峰榜单', Icons.leaderboard_rounded,
              isCompact: isCompact),
          _buildNavItem('artists', '热门歌手', Icons.people_alt_rounded,
              isCompact: isCompact),
          _buildNavItem('podcast', '声音电台', Icons.radio_rounded,
              isCompact: isCompact),
          const SizedBox(height: 12),
          if (!isCompact) _buildNavGroupTitle('我的资料库', isDark),
          _buildNavItem('favorite', '我喜欢的音乐', Icons.favorite_rounded,
              isCompact: isCompact),
          _buildNavItem('imported', '导入与自建歌单', Icons.library_music_rounded,
              isCompact: isCompact),
          _buildNavItem('history', '播放历史', Icons.history_rounded,
              isCompact: isCompact),
          _buildNavItem('local', '本地与下载', Icons.folder_special_rounded,
              isCompact: isCompact),
          const SizedBox(height: 12),
          if (!isCompact) _buildNavGroupTitle('系统与生态', isDark),
          _buildNavItem('sync', '多端同步中心', Icons.cloud_sync_rounded,
              isCompact: isCompact),
          _buildNavItem('sources', 'LX 音源管理', Icons.integration_instructions_rounded,
              isCompact: isCompact),
          _buildNavItem('settings', '个性化设置', Icons.tune_rounded,
              isCompact: isCompact),
          const Padding(padding: EdgeInsets.only(bottom: 28)),
        ],
      ),
    );
  }

  Widget _buildNavGroupTitle(String title, bool isDark) {
    return Padding(
      padding: const EdgeInsets.only(left: 14, top: 4, bottom: 6),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: isDark ? Colors.white54 : const Color(0xFF64748B),
          letterSpacing: 0.6,
        ),
      ),
    );
  }

  bool _isNavItemSelected(String navId) {
    if (_activeView == navId) return true;
    if (navId == 'discover') {
      return _activeView == 'daily_recommend';
    }
    if (navId == 'toplist') {
      return _activeView == 'toplist_detail';
    }
    if (navId == 'playlists') {
      return _activeView == 'playlist_detail';
    }
    if (navId == 'artists') {
      return _activeView == 'artist_detail';
    }
    return false;
  }

  Widget _buildNavItem(String id, String label, IconData icon,
      {bool isCompact = false}) {
    final isSelected = _isNavItemSelected(id);
    return _DesktopSidebarNavItem(
      id: id,
      label: label,
      icon: icon,
      isSelected: isSelected,
      isCompact: isCompact,
      onTap: () => _navigateTo(id),
    );
  }

  // 当前激活主页面
  Widget _buildCurrentView() {
    switch (_activeView) {
      case 'discover':
        return DesktopDiscoverView(onNavigate: _navigateTo);
      case 'search':
        return DesktopSearchView(onNavigate: _navigateTo);
      case 'playlists':
        return DesktopPlaylistSquareView(onNavigate: _navigateTo);
      case 'scenarios':
        return DesktopScenarioPlaylistView(onNavigate: _navigateTo);
      case 'toplist':
        return DesktopToplistView(onNavigate: _navigateTo);
      case 'toplist_detail':
      case 'playlist_detail':
        return DesktopToplistDetailView(
          key: ValueKey(_toplistDetailParam),
          chartName: _toplistDetailParam ?? '飙升榜',
          onNavigate: _navigateTo,
        );
      case 'daily_recommend':
        return DesktopDailyRecommendView(onNavigate: _navigateTo);
      case 'artists':
        return DesktopArtistsView(onNavigate: _navigateTo);
      case 'artist_detail':
        return DesktopArtistDetailView(
          key: ValueKey(_artistDetailParam),
          artistName: _artistDetailParam ?? '巫娜',
          onNavigate: _navigateTo,
        );
      case 'podcast':
        return DesktopPodcastView(onNavigate: _navigateTo);
      case 'favorite':
        return DesktopFavoriteView(onNavigate: _navigateTo);
      case 'imported':
        return DesktopImportedPlaylistsView(onNavigate: _navigateTo);
      case 'history':
        return DesktopHistoryView(onNavigate: _navigateTo);
      case 'local':
        return DesktopLocalMusicView(onNavigate: _navigateTo);
      case 'settings':
        return DesktopSettingsView(onNavigate: _navigateTo);
      case 'sources':
        return DesktopSourceManagerView(onNavigate: _navigateTo);
      case 'sync':
        return DesktopSyncView(onNavigate: _navigateTo);
      default:
        return DesktopDiscoverView(onNavigate: _navigateTo);
    }
  }
}

/// 独立局部订阅：异常提示横幅，绝不引起桌面根脚手架重建（自适应亮暗柔和警示卡）
class _DesktopPlaybackNoticeBanner extends StatelessWidget {
  const _DesktopPlaybackNoticeBanner();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final warningColor =
        isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706);

    return Selector<AudioPlayerService, String?>(
      selector: (_, p) => p.playbackNotice,
      builder: (context, notice, _) {
        if (notice == null || notice.isEmpty) {
          return const IgnorePointer(child: SizedBox.shrink());
        }
        final player = context.read<AudioPlayerService>();
        return Center(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 580),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: MellowColors.card(isDark).withValues(alpha: 0.96),
              borderRadius: MellowRadii.borderPill,
              border: Border.all(
                color: warningColor.withValues(alpha: isDark ? 0.42 : 0.48),
                width: 0.9,
              ),
              boxShadow: isDark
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
                    color: warningColor.withValues(alpha: 0.14),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.info_outline_rounded,
                    color: warningColor,
                    size: 14,
                  ),
                ),
                const SizedBox(width: 9),
                Flexible(
                  child: Text(
                    notice,
                    style: TextStyle(
                      color: theme.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w500,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 10),
                GestureDetector(
                  onTap: () => player.clearPlaybackNotice(),
                  child: Icon(
                    Icons.close_rounded,
                    color: theme.textMuted,
                    size: 16,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 零渲染桥接器：仅在 macOS / Windows 启用了原生独立歌词小窗时，
/// 监听曲目与当前行切换并按需推送歌词（依赖服务层幂等去重，零多余通道调用）
class _NativeFloatingLyricSyncBridge extends StatelessWidget {
  const _NativeFloatingLyricSyncBridge();

  void _pushLyricSnapshot(Track? track, Duration pos) {
    String currentLine = '♪ Mellow Music · 润音 ♪';
    String nextLine = track != null
        ? (track.artist.isNotEmpty
            ? '${track.title} - ${track.artist}'
            : track.title)
        : '暂无播放曲目，请在主界面点播';

    if (track != null && track.lyrics.isNotEmpty) {
      int activeIndex = -1;
      for (int i = 0; i < track.lyrics.length; i++) {
        if (pos >= track.lyrics[i].time) {
          activeIndex = i;
        } else {
          break;
        }
      }
      if (activeIndex != -1) {
        currentLine = track.lyrics[activeIndex].text;
        nextLine = activeIndex + 1 < track.lyrics.length
            ? track.lyrics[activeIndex + 1].text
            : '··· 尾奏 ···';
      } else {
        currentLine = track.lyrics.first.text;
        if (track.lyrics.length > 1) {
          nextLine = track.lyrics[1].text;
        }
      }
    }

    DesktopFloatingLyricService.instance.updateLyric(
      currentLine: currentLine,
      nextLine: nextLine,
      track: track,
    );
  }

  @override
  Widget build(BuildContext context) {
    final service = DesktopFloatingLyricService.instance;
    if (!service.hasNativeFloatingWindow) {
      return const SizedBox.shrink();
    }
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        if (!service.isEnabled) return const SizedBox.shrink();
        final player = context.read<AudioPlayerService>();
        return Selector<AudioPlayerService, (Track?, int, bool)>(
          selector: (_, p) => (
            p.currentTrack,
            p.currentTrack?.lyrics.length ?? 0,
            service.lockscreenLyricEnabled,
          ),
          builder: (context, snapshot, _) {
            final track = snapshot.$1;
            return ValueListenableBuilder<Duration>(
              valueListenable: player.positionListenable,
              builder: (context, pos, _) {
                _pushLyricSnapshot(track, pos);
                return const SizedBox.shrink();
              },
            );
          },
        );
      },
    );
  }
}

/// 独立抽离的桌面底部播放控制栏 (DesktopBottomPlayerDock)
/// 使用精确 Selector 与高频 ValueListenableBuilder 彻底隔离 5~10Hz 进度更新重绘范围
class DesktopBottomPlayerDock extends StatelessWidget {
  final bool isFullscreenLyrics;
  final bool isQueueOpen;
  final VoidCallback onOpenFullscreenLyrics;
  final VoidCallback onToggleQueue;

  const DesktopBottomPlayerDock({
    super.key,
    required this.isFullscreenLyrics,
    required this.isQueueOpen,
    required this.onOpenFullscreenLyrics,
    required this.onToggleQueue,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final screenWidth = MediaQuery.sizeOf(context).width;

    return Container(
      height: 78,
      padding: EdgeInsets.symmetric(
          horizontal: screenWidth < 900 ? 12 : 24, vertical: 6),
      decoration: BoxDecoration(
        color: MellowColors.card(isDark).withValues(alpha: 0.96),
        border: Border(
          top: BorderSide(
            color: isDark
                ? Colors.white.withValues(alpha: 0.08)
                : MellowColors.borderLight.withValues(alpha: 0.85),
            width: 0.8,
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.04),
            blurRadius: 20,
            offset: const Offset(0, -4),
          ),
          if (!isDark)
            BoxShadow(
              color: Colors.white.withValues(alpha: 0.8),
              blurRadius: 0,
              offset: const Offset(0, -1),
            ),
        ],
      ),
      child: Row(
        children: [
          // 1. 左侧：低频曲目信息区
          _DockTrackInfo(
            screenWidth: screenWidth,
            onOpenFullscreenLyrics: onOpenFullscreenLyrics,
          ),

          // 2. 中央：低频播控按键 + 高频隔离进度条
          Expanded(
            child: Padding(
              padding: EdgeInsets.symmetric(
                  horizontal: screenWidth < 900 ? 6 : 20),
              child: const Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _DockPlayControls(),
                  SizedBox(height: 2),
                  _DockProgressBar(),
                ],
              ),
            ),
          ),

          // 3. 右侧：音效、定时、歌词开关、队列与音量微调
          _DockRightTools(
            screenWidth: screenWidth,
            isFullscreenLyrics: isFullscreenLyrics,
            isQueueOpen: isQueueOpen,
            onOpenFullscreenLyrics: onOpenFullscreenLyrics,
            onToggleQueue: onToggleQueue,
          ),
        ],
      ),
    );
  }
}

class _DockTrackInfo extends StatelessWidget {
  final double screenWidth;
  final VoidCallback onOpenFullscreenLyrics;

  const _DockTrackInfo({
    required this.screenWidth,
    required this.onOpenFullscreenLyrics,
  });

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService,
        (Track?, String?, String?, String?, bool, String, bool)>(
      selector: (_, p) {
        final t = p.currentTrack;
        return (
          t,
          t?.title,
          t?.source,
          t?.coverUrl,
          t != null ? p.isFavorite(t.id) : false,
          p.actualQualityLabel,
          t != null &&
              (t.isPreview || t.source.toLowerCase().contains('itunes')),
        );
      },
      builder: (context, data, _) {
        final track = data.$1;
        final isFav = data.$5;
        final qualityLabel = data.$6;
        final isPreview = data.$7;

        return SizedBox(
          width: screenWidth < 900 ? 220 : 280,
          child: track == null
              ? Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Container(
                        width: 48,
                        height: 48,
                        color: theme.accentColor.withValues(alpha: 0.1),
                        child: Icon(Icons.music_note_rounded,
                            size: 24, color: theme.accentColor),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            '润音 · 暂无播放曲目',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 13.5,
                              color: theme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '点击全网搜索开启真实音乐',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11.5, color: theme.textMuted),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              : Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: GestureDetector(
                        onTap: onOpenFullscreenLyrics,
                        child: MellowImage(
                          url: track.coverUrl,
                          width: 48,
                          height: 48,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  track.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13.5,
                                    color: theme.textPrimary,
                                  ),
                                ),
                              ),
                              if (isPreview) ...[
                                const SizedBox(width: 5),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 5, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF59E0B)
                                        .withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: const Color(0xFFF59E0B)
                                          .withValues(alpha: 0.45),
                                      width: 0.6,
                                    ),
                                  ),
                                  child: const Text(
                                    '试听',
                                    style: TextStyle(
                                      fontSize: 9,
                                      fontWeight: FontWeight.bold,
                                      color: Color(0xFFD97706),
                                      height: 1.1,
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(width: 6),
                              GestureDetector(
                                onTap: () =>
                                    player.toggleFavorite(track.id, track),
                                child: Icon(
                                  isFav
                                      ? Icons.favorite_rounded
                                      : Icons.favorite_border_rounded,
                                  size: 18,
                                  color: isFav
                                      ? const Color(0xFFEF4444)
                                      : theme.textMuted,
                                ),
                              ),
                              const SizedBox(width: 6),
                              GestureDetector(
                                onTap: () => showDialog(
                                  context: context,
                                  builder: (_) =>
                                      AddToPlaylistModal(track: track),
                                ),
                                child: Tooltip(
                                  message: '收录到歌单',
                                  child: Icon(
                                    Icons.playlist_add_rounded,
                                    size: 19,
                                    color: theme.textMuted,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  '${track.artist} · ${track.album}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 11.5,
                                      color: theme.textSecondary),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Tooltip(
                                message:
                                    '当前音源：${AudioPlayerService.formatSourceDisplayName(track.source)} (点击主动换源)',
                                child: GestureDetector(
                                  onTap: () => showDialog(
                                    context: context,
                                    builder: (_) =>
                                        SourceSwitcherModal(track: track),
                                  ),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 5, vertical: 1),
                                    decoration: BoxDecoration(
                                      color: theme.accentColor
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(4),
                                      border: Border.all(
                                        color: theme.accentColor
                                            .withValues(alpha: 0.35),
                                        width: 0.6,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          AudioPlayerService
                                              .formatSourceDisplayName(
                                                  track.source),
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: FontWeight.bold,
                                            color: theme.accentColor,
                                          ),
                                        ),
                                        const SizedBox(width: 2),
                                        Icon(Icons.swap_horiz_rounded,
                                            size: 10, color: theme.accentColor),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              if (screenWidth >= 860) ...[
                                const SizedBox(width: 5),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 5, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? Colors.white.withValues(alpha: 0.08)
                                        : Colors.black.withValues(alpha: 0.05),
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(
                                      color: isDark
                                          ? Colors.white.withValues(alpha: 0.15)
                                          : Colors.black
                                              .withValues(alpha: 0.12),
                                      width: 0.5,
                                    ),
                                  ),
                                  child: Text(
                                    qualityLabel,
                                    style: TextStyle(
                                      fontSize: 9.0,
                                      fontWeight: FontWeight.w600,
                                      color: qualityLabel.contains('Hi-Res')
                                          ? const Color(0xFFF59E0B)
                                          : (qualityLabel.contains('SQ')
                                              ? const Color(0xFF10B981)
                                              : theme.textMuted),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }
}

class _DockPlayControls extends StatelessWidget {
  const _DockPlayControls();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isMac = Theme.of(context).platform == TargetPlatform.macOS;

    return Selector<AudioPlayerService, (PlaybackMode, bool, bool)>(
      selector: (_, p) => (p.playbackMode, p.isPlaying, p.isLoadingTrack),
      builder: (context, state, _) {
        final mode = state.$1;
        final isPlaying = state.$2;
        final isLoadingTrack = state.$3;

        return FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                icon: Icon(
                  mode == PlaybackMode.singleLoop
                      ? Icons.repeat_one_rounded
                      : (mode == PlaybackMode.shuffle
                          ? Icons.shuffle_rounded
                          : Icons.repeat_rounded),
                  size: 18,
                ),
                color: mode == PlaybackMode.sequence
                    ? theme.textMuted
                    : theme.accentColor,
                tooltip: mode.label,
                onPressed: () => player.cyclePlaybackMode(),
                visualDensity: VisualDensity.compact,
              ),
              const SizedBox(width: 10),
              IconButton(
                icon: const Icon(Icons.skip_previous_rounded, size: 22),
                color: theme.textPrimary,
                tooltip: '上一首 (${isMac ? "⌘←" : "Ctrl+←"})',
                onPressed: () => player.previous(),
                visualDensity: VisualDensity.compact,
              ),
              const SizedBox(width: 10),
              GestureDetector(
                onTap: () => player.togglePlay(),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [
                        theme.accentColor,
                        theme.accentColor.withValues(alpha: 0.88),
                      ],
                    ),
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: theme.accentColor.withValues(alpha: 0.42),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: isLoadingTrack
                      ? const Center(
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2.2,
                              valueColor:
                                  AlwaysStoppedAnimation<Color>(Colors.white),
                            ),
                          ),
                        )
                      : Icon(
                          isPlaying
                              ? Icons.pause_rounded
                              : Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 23,
                        ),
                ),
              ),
              const SizedBox(width: 10),
              IconButton(
                icon: const Icon(Icons.skip_next_rounded, size: 22),
                color: theme.textPrimary,
                tooltip: '下一首 (${isMac ? "⌘→" : "Ctrl+→"})',
                onPressed: () => player.next(),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
        );
      },
    );
  }
}

class _DockProgressBar extends StatefulWidget {
  const _DockProgressBar();

  @override
  State<_DockProgressBar> createState() => _DockProgressBarState();
}

class _DockProgressBarState extends State<_DockProgressBar> {
  double? _dragPositionMs;

  String _formatSeconds(int totalSec) {
    final safe = max(0, totalSec);
    final m = (safe ~/ 60).toString().padLeft(2, '0');
    final s = (safe % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  Widget _buildSliderRow(
    BuildContext context,
    AudioPlayerService player,
    ThemeProvider theme,
    Track? track,
    Duration currentPosition,
    Duration totalDuration,
  ) {
    final isDark = theme.isDarkMode;
    final effectiveDuration = totalDuration > Duration.zero
        ? totalDuration
        : (track?.duration ?? Duration.zero);
    final maxMs = max(1.0, effectiveDuration.inMilliseconds.toDouble());
    final currentMs = _dragPositionMs ?? currentPosition.inMilliseconds.toDouble();

    return Row(
      children: [
        Text(
          _formatSeconds((currentMs / 1000).toInt()),
          style: TextStyle(
            fontSize: 10.5,
            color: theme.textMuted,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: SizedBox(
            height: 16,
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3.0,
                activeTrackColor: theme.accentColor,
                inactiveTrackColor: isDark ? Colors.white12 : Colors.black12,
                thumbColor: theme.accentColor,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 4.5),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 8),
              ),
              child: Slider(
                value: track == null ? 0.0 : currentMs.clamp(0.0, maxMs),
                max: maxMs,
                onChanged: track == null
                    ? null
                    : (val) => setState(() => _dragPositionMs = val),
                onChangeEnd: track == null
                    ? null
                    : (val) {
                        player.seek(Duration(milliseconds: val.toInt()));
                        setState(() => _dragPositionMs = null);
                      },
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          track != null
              ? _formatSeconds(effectiveDuration.inSeconds)
              : '00:00',
          style: TextStyle(
            fontSize: 10.5,
            color: theme.textMuted,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return Selector<AudioPlayerService, (Track?, Duration)>(
      selector: (_, p) => (p.currentTrack, p.duration),
      builder: (context, trackInfo, _) {
        final track = trackInfo.$1;
        final totalDuration = trackInfo.$2;
        return ValueListenableBuilder<Duration>(
          valueListenable: player.positionListenable,
          builder: (context, pos, _) => _buildSliderRow(
            context,
            player,
            theme,
            track,
            pos,
            totalDuration,
          ),
        );
      },
    );
  }
}

class _DockRightTools extends StatelessWidget {
  final double screenWidth;
  final bool isFullscreenLyrics;
  final bool isQueueOpen;
  final VoidCallback onOpenFullscreenLyrics;
  final VoidCallback onToggleQueue;

  const _DockRightTools({
    required this.screenWidth,
    required this.isFullscreenLyrics,
    required this.isQueueOpen,
    required this.onOpenFullscreenLyrics,
    required this.onToggleQueue,
  });

  Widget _buildSleepButton(
    BuildContext context,
    ThemeProvider theme,
    int? sleepMinutes,
    int remainingSeconds,
  ) {
    return IconButton(
      icon: const Icon(Icons.hourglass_bottom_rounded, size: 17),
      color: sleepMinutes != null ? theme.accentColor : theme.textSecondary,
      tooltip: sleepMinutes != null
          ? '睡眠定时进行中 (${remainingSeconds ~/ 60}分)'
          : '设置睡眠定时器',
      visualDensity: VisualDensity.compact,
      onPressed: () => showDialog(
        context: context,
        builder: (_) => const SleepTimerModal(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final player = context.read<AudioPlayerService>();
    final shortcutKey =
        Theme.of(context).platform == TargetPlatform.macOS ? '⌘D' : 'Ctrl+D';

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (screenWidth >= 960) ...[
          IconButton(
            icon: const Icon(Icons.tune_rounded, size: 17),
            color: theme.textSecondary,
            tooltip: '10 频段专业声学 EQ',
            visualDensity: VisualDensity.compact,
            onPressed: () => showDialog(
              context: context,
              builder: (_) => const EqualizerModal(),
            ),
          ),
          Selector<AudioPlayerService, (int?, int)>(
            selector: (_, p) =>
                (p.sleepTimerMinutes, p.sleepTimerRemainingSeconds),
            builder: (context, sleepInfo, _) {
              return ValueListenableBuilder<Duration?>(
                valueListenable: player.sleepRemainingListenable,
                builder: (context, rem, _) => _buildSleepButton(
                  context,
                  theme,
                  sleepInfo.$1,
                  rem?.inSeconds ?? sleepInfo.$2,
                ),
              );
            },
          ),
          Container(
            width: 0.8,
            height: 14,
            margin: const EdgeInsets.symmetric(horizontal: 4),
            color: isDark ? Colors.white12 : Colors.black12,
          ),
        ] else ...[
          Selector<AudioPlayerService, (int?, int)>(
            selector: (_, p) =>
                (p.sleepTimerMinutes, p.sleepTimerRemainingSeconds),
            builder: (context, sleepInfo, _) {
              final hasTimer = sleepInfo.$1 != null;
              final remSec = sleepInfo.$2;
              return PopupMenuButton<String>(
                tooltip: '更多声学工具',
                padding: EdgeInsets.zero,
                color: theme.cardColor,
                shape: RoundedRectangleBorder(
                  borderRadius: MellowRadii.borderR12,
                ),
                icon: Icon(
                  Icons.more_horiz_rounded,
                  size: 18,
                  color: hasTimer ? theme.accentColor : theme.textSecondary,
                ),
                onSelected: (value) {
                  if (value == 'eq') {
                    showDialog(
                      context: context,
                      builder: (_) => const EqualizerModal(),
                    );
                  } else if (value == 'sleep') {
                    showDialog(
                      context: context,
                      builder: (_) => const SleepTimerModal(),
                    );
                  }
                },
                itemBuilder: (ctx) => [
                  PopupMenuItem<String>(
                    value: 'eq',
                    child: Row(
                      children: [
                        Icon(
                          Icons.tune_rounded,
                          size: 17,
                          color: theme.textPrimary,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          '10 频段专业声学 EQ',
                          style: TextStyle(
                            fontSize: 13,
                            color: theme.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'sleep',
                    child: Row(
                      children: [
                        Icon(
                          Icons.hourglass_bottom_rounded,
                          size: 17,
                          color: hasTimer
                              ? theme.accentColor
                              : theme.textPrimary,
                        ),
                        const SizedBox(width: 10),
                        Text(
                          hasTimer
                              ? '睡眠定时进行中 (${remSec ~/ 60}分)'
                              : '睡眠定时器',
                          style: TextStyle(
                            fontSize: 13,
                            color: hasTimer
                                ? theme.accentColor
                                : theme.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ],
        IconButton(
          icon: const Icon(Icons.lyrics_rounded, size: 17),
          color:
              isFullscreenLyrics ? theme.accentColor : theme.textSecondary,
          tooltip: isFullscreenLyrics ? '退出巨幕全屏歌词 (L)' : '展开巨幕全屏歌词 (L)',
          visualDensity: VisualDensity.compact,
          onPressed: onOpenFullscreenLyrics,
        ),
        ListenableBuilder(
          listenable: DesktopFloatingLyricService.instance,
          builder: (context, _) {
            final enabled = DesktopFloatingLyricService.instance.isEnabled;
            return IconButton(
              icon: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                width: 21,
                height: 19,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: enabled
                      ? theme.accentColor.withValues(alpha: 0.16)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(5.5),
                  border: Border.all(
                    color: enabled
                        ? theme.accentColor
                        : theme.textSecondary.withValues(alpha: 0.72),
                    width: 1.3,
                  ),
                ),
                child: Text(
                  '词',
                  style: TextStyle(
                    fontSize: 10.5,
                    height: 1.05,
                    fontWeight: FontWeight.w800,
                    color: enabled ? theme.accentColor : theme.textSecondary,
                  ),
                ),
              ),
              tooltip: enabled
                  ? '关闭桌面歌词 ($shortcutKey)'
                  : '开启桌面歌词 ($shortcutKey)',
              visualDensity: VisualDensity.compact,
              onPressed: () =>
                  DesktopFloatingLyricService.instance.toggleEnabled(),
            );
          },
        ),
        IconButton(
          icon: const Icon(Icons.queue_music_rounded, size: 17),
          color: isQueueOpen ? theme.accentColor : theme.textSecondary,
          tooltip: '待播队列 (Q)',
          visualDensity: VisualDensity.compact,
          onPressed: onToggleQueue,
        ),
        Container(
          width: 0.8,
          height: 14,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          color: isDark ? Colors.white12 : Colors.black12,
        ),
        Selector<AudioPlayerService, double>(
          selector: (_, p) => p.volume,
          builder: (context, volume, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tooltip(
                message: volume == 0 ? '取消静音 (M)' : '静音 (M)',
                child: GestureDetector(
                  onTap: () => player.toggleMute(),
                  child: Icon(
                    volume == 0
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    size: 17,
                    color: theme.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              SizedBox(
                width: screenWidth < 920 ? 54 : 76,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2.8,
                    activeTrackColor: theme.accentColor,
                    inactiveTrackColor:
                        isDark ? Colors.white12 : Colors.black12,
                    thumbColor: theme.accentColor,
                    thumbShape:
                        const RoundSliderThumbShape(enabledThumbRadius: 4.0),
                  ),
                  child: Slider(
                    value: volume.clamp(0.0, 1.0),
                    onChanged: (v) => player.setVolume(v),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 专为桌面端打造的轻灵现代侧栏导航项
class _DesktopSidebarNavItem extends StatefulWidget {
  final String id;
  final String label;
  final IconData icon;
  final bool isSelected;
  final bool isCompact;
  final VoidCallback onTap;

  const _DesktopSidebarNavItem({
    required this.id,
    required this.label,
    required this.icon,
    required this.isSelected,
    this.isCompact = false,
    required this.onTap,
  });

  @override
  State<_DesktopSidebarNavItem> createState() => _DesktopSidebarNavItemState();
}

class _DesktopSidebarNavItemState extends State<_DesktopSidebarNavItem> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    Color bgColor;
    Color fgColor;
    List<BoxShadow>? shadows;

    if (widget.isSelected) {
      bgColor = theme.accentColor;
      fgColor = Colors.white;
      shadows = [
        BoxShadow(
          color: theme.accentColor.withValues(alpha: 0.35),
          offset: const Offset(0, 3),
          blurRadius: 10,
        ),
      ];
    } else if (_isHovered) {
      bgColor = isDark
          ? Colors.white.withValues(alpha: 0.08)
          : Colors.black.withValues(alpha: 0.04);
      fgColor = theme.textPrimary;
      shadows = null;
    } else {
      bgColor = Colors.transparent;
      fgColor = isDark ? Colors.white70 : const Color(0xFF475569);
      shadows = null;
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _isHovered = true),
        onExit: (_) => setState(() => _isHovered = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            padding: EdgeInsets.symmetric(
                horizontal: widget.isCompact ? 8 : 14, vertical: 8.5),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: MellowRadii.borderPill,
              boxShadow: shadows,
            ),
            child: widget.isCompact
                ? Tooltip(
                    message: widget.label,
                    child: Center(
                      child: Icon(
                        widget.icon,
                        size: 20,
                        color: fgColor,
                      ),
                    ),
                  )
                : Row(
                    children: [
                      Icon(
                        widget.icon,
                        size: 18,
                        color: fgColor,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          widget.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: widget.isSelected
                                ? FontWeight.w600
                                : FontWeight.w500,
                            color: fgColor,
                            letterSpacing: -0.2,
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
