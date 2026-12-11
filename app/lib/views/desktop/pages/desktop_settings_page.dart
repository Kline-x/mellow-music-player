import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/windows_tray_service.dart';
import '../../../core/services/version_check_service.dart';
import '../../../core/sources/lx_script_sandbox.dart';
import '../../../core/sources/lx_source_model.dart';
import '../../../core/window/desktop_floating_lyric_service.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/remote_api_settings_card.dart';
import '../../common/update_dialog.dart';

class _DesktopSettingsEntry {
  final String id;
  final String category;
  final String searchKeywords;
  final Widget Function() builder;

  const _DesktopSettingsEntry({
    required this.id,
    required this.category,
    required this.searchKeywords,
    required this.builder,
  });
}

/// 10. 个性化设置中心 (SettingsView)
class DesktopSettingsView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopSettingsView({super.key, required this.onNavigate});

  @override
  State<DesktopSettingsView> createState() => _DesktopSettingsViewState();
}

class _DesktopSettingsViewState extends State<DesktopSettingsView> {
  static const List<String> _categories = [
    '全部',
    '外观与主题',
    '播放与音源',
    '歌词与窗口',
    '高级与远程 API',
    '关于与更新',
  ];

  late final TextEditingController _searchController;
  late final ScrollController _scrollController;
  late bool _minimizeToTray;

  String _selectedCategory = '全部';
  String _searchQuery = '';
  bool _shortcutsExpanded = false;
  bool _isCheckingUpdate = false;
  AudioQuality? _applyingQuality;

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController();
    _scrollController = ScrollController();
    _minimizeToTray = WindowsTrayService.instance.minimizeToTray;
  }

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  AudioPlayerService? _tryReadPlayer(BuildContext context) {
    try {
      return context.read<AudioPlayerService>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  Future<void> _selectPreferredQuality(
    AudioQuality quality,
    AudioPlayerService? player,
  ) async {
    if (_applyingQuality != null) return;
    setState(() => _applyingQuality = quality);
    try {
      if (player != null) {
        await player.applyPreferredQuality(quality);
      } else {
        LxSourceEngine.instance.setPreferredQuality(quality);
      }
    } finally {
      if (mounted) {
        setState(() => _applyingQuality = null);
      }
    }
  }

  Future<void> _checkUpdate({bool forceMock = false}) async {
    if (_isCheckingUpdate) return;
    setState(() => _isCheckingUpdate = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final service = VersionCheckService();
      final newVersion = await service.checkLatestVersion(forceMock: forceMock);
      if (!mounted) return;
      if (newVersion != null) {
        await UpdateDialog.show(context, newVersion);
      } else {
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(
            content: Text('已是最新版本 (v${service.currentVersionName})'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(
            content: Text('检查更新失败: $e'),
            backgroundColor: Colors.redAccent,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isCheckingUpdate = false);
      }
    }
  }

  void _selectCategory(String category) {
    if (_selectedCategory == category) return;
    setState(() => _selectedCategory = category);
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  void _clearSearch() {
    _searchController.clear();
    setState(() => _searchQuery = '');
  }

  bool _matchesQuery(String corpus, String query) {
    final trimmed = query.trim().toLowerCase();
    if (trimmed.isEmpty) return true;
    final tokens = trimmed.split(RegExp(r'\s+')).where((t) => t.isNotEmpty);
    final lowerCorpus = corpus.toLowerCase();
    for (final token in tokens) {
      if (!lowerCorpus.contains(token)) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final isWin = !kIsWeb && Platform.isWindows;
    final isMac = !kIsWeb && Platform.isMacOS;
    final shortcutLabel = isMac ? '⌘D' : 'Ctrl+D';
    final versionName = VersionCheckService().currentVersionName;

    final entries = <_DesktopSettingsEntry>[
      _DesktopSettingsEntry(
        id: 'appearance',
        category: '外观与主题',
        searchKeywords:
            '外观与主题质感 跟随系统 Auto 温润白瓷 Light 深石墨夜间 Dark 声学柔光强调色 颜色 主题 亮色 暗色 夜间 动态声学弥散光晕浓度 透明度 渐变 光晕 ${AccentColorType.values.map((e) => e.label).join(' ')}',
        builder: () => _buildAppearanceCard(theme, isDark),
      ),
      _DesktopSettingsEntry(
        id: 'audio_quality_source',
        category: '播放与音源',
        searchKeywords:
            '声学默认音质与数据源 音质 音源 管理音源 无损 flac hi-res 极高 标准 当前主音源 当前输出音质 ${AudioQuality.values.map((q) => '${q.label} ${q.displayName}').join(' ')}',
        builder: () => _buildAudioQualitySourceCard(theme),
      ),
      if (!kIsWeb)
        _DesktopSettingsEntry(
          id: 'tray',
          category: '歌词与窗口',
          searchKeywords:
              '系统托盘与常驻后台 桌面原生集成 关闭主窗口时最小化至系统托盘 后台静默播放 任务栏 状态栏 托盘 窗口',
          builder: () => _buildSystemTrayCard(theme),
        ),
      _DesktopSettingsEntry(
        id: 'floating_lyric',
        category: '歌词与窗口',
        searchKeywords:
            '桌面悬浮歌词与置顶穿透 开启桌面悬浮动效歌词 锁屏与系统媒体中心实时歌词 主窗口始终置顶 Always on Top 锁定歌词与鼠标点击穿透 Click-Through 歌词字号档位 标准 放大 超大 悬浮歌词 置顶 穿透 锁屏 $shortcutLabel',
        builder: () => _buildFloatingLyricCard(
          theme,
          isWin: isWin,
          isMac: isMac,
          shortcutLabel: shortcutLabel,
        ),
      ),
      _DesktopSettingsEntry(
        id: 'shortcuts',
        category: '高级与远程 API',
        searchKeywords:
            '桌面端全局键盘快捷键 全局就绪 空格 Space 播放 暂停 Cmd+K Ctrl+K 全网即时搜索 Cmd+D Ctrl+D 桌面悬浮歌词 快退 快进 音量微调 M 一键静音 L 巨幕动效歌词 Q 待播队列抽屉 快捷键',
        builder: () => _buildShortcutsCard(theme, isMac: isMac),
      ),
      _DesktopSettingsEntry(
        id: 'remote_api',
        category: '高级与远程 API',
        searchKeywords:
            '局域网远程控制 API 双轨协议 语音技能发现 超低延迟控歌 启用局域网控歌 HTTP 服务 局域网接入地址 监听端口 访问令牌 Token 鉴权 请求调试日志 端口 远程控制 OpenClaw',
        builder: () => const RemoteApiSettingsCard(
          collapsible: true,
          initiallyExpanded: false,
        ),
      ),
      _DesktopSettingsEntry(
        id: 'about_update',
        category: '关于与更新',
        searchKeywords:
            '软件版本与在线更新 v$versionName 稳定版 Mellow Music 润音 Modern Soft UI 检查新版本 多镜像加速 SHA256 关于 版本 更新',
        builder: () => _buildUpdateCard(theme, versionName),
      ),
    ];

    final visibleEntries = entries.where((entry) {
      final matchesCategory =
          _selectedCategory == '全部' || entry.category == _selectedCategory;
      if (!matchesCategory) return false;
      return _matchesQuery(entry.searchKeywords, _searchQuery);
    }).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildStickyTopHeader(theme, isDark),
        Expanded(
          child: CustomScrollView(
            controller: _scrollController,
            physics: const BouncingScrollPhysics(),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(32, 16, 32, 128),
                sliver: visibleEntries.isEmpty
                    ? SliverToBoxAdapter(
                        child: _buildEmptySearchState(theme, isDark),
                      )
                    : SliverList.separated(
                        itemCount: visibleEntries.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 16),
                        itemBuilder: (context, index) =>
                            visibleEntries[index].builder(),
                      ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildStickyTopHeader(ThemeProvider theme, bool isDark) {
    return Container(
      padding: const EdgeInsets.fromLTRB(32, 20, 32, 12),
      decoration: BoxDecoration(
        color: theme.canvasColor.withValues(alpha: isDark ? 0.94 : 0.96),
        border: Border(
          bottom: BorderSide(
            color: MellowColors.borderSubtle(isDark),
            width: 0.8,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              final narrow = constraints.maxWidth < 580;
              final titleWidget = Text(
                '个性化与系统设置',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              );
              final searchBox = ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: narrow ? double.infinity : 310,
                ),
                child: _buildSearchField(theme, isDark),
              );
              if (narrow) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    titleWidget,
                    const SizedBox(height: 10),
                    searchBox,
                  ],
                );
              }
              return Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Flexible(child: titleWidget),
                  const SizedBox(width: 16),
                  SizedBox(width: 300, child: searchBox),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _categories.map((cat) {
              final isSelected = _selectedCategory == cat;
              return SoftButton(
                key: Key('desktop_settings_cat_$cat'),
                label: cat,
                isActive: isSelected,
                isPill: true,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 7,
                ),
                onTap: () => _selectCategory(cat),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchField(ThemeProvider theme, bool isDark) {
    return Container(
      height: 38,
      decoration: BoxDecoration(
        color: MellowColors.recessed(isDark),
        borderRadius: MellowRadii.borderPill,
        border: Border.all(
          color: MellowColors.border(isDark).withValues(alpha: 0.75),
          width: 0.8,
        ),
      ),
      child: TextField(
        key: const Key('desktop_settings_search_field'),
        controller: _searchController,
        onChanged: (value) => setState(() => _searchQuery = value),
        style: TextStyle(
          fontSize: 13,
          color: theme.textPrimary,
        ),
        decoration: InputDecoration(
          isDense: true,
          border: InputBorder.none,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 18,
            color: theme.accentColor,
          ),
          prefixIconConstraints:
              const BoxConstraints(minWidth: 36, minHeight: 36),
          hintText: '搜索设置项、音质、歌词、API...',
          hintStyle: TextStyle(
            fontSize: 12.5,
            color: theme.textMuted,
          ),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  key: const Key('desktop_settings_clear_search_btn'),
                  tooltip: '清空搜索',
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    Icons.close_rounded,
                    size: 16,
                    color: theme.textMuted,
                  ),
                  onPressed: _clearSearch,
                )
              : null,
          suffixIconConstraints:
              const BoxConstraints(minWidth: 34, minHeight: 34),
        ),
      ),
    );
  }

  Widget _buildEmptySearchState(ThemeProvider theme, bool isDark) {
    return SoftCard(
      key: const Key('desktop_settings_empty_state'),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                color: theme.accentColor.withValues(alpha: 0.12),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.search_off_rounded,
                size: 26,
                color: theme.accentColor,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '未找到匹配的设置项',
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.bold,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              _selectedCategory == '全部'
                  ? '没有与「${_searchQuery.trim()}」相关的配置项，可尝试更换关键词'
                  : '「$_selectedCategory」分类下无与「${_searchQuery.trim()}」匹配的配置项',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: theme.textMuted,
              ),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                if (_searchQuery.isNotEmpty)
                  SoftButton(
                    key: const Key('desktop_settings_empty_clear_btn'),
                    label: '清空搜索',
                    icon: Icons.refresh_rounded,
                    isActive: true,
                    isPill: true,
                    onTap: _clearSearch,
                  ),
                if (_selectedCategory != '全部')
                  SoftButton(
                    key: const Key('desktop_settings_empty_all_btn'),
                    label: '查看全部设置',
                    icon: Icons.apps_rounded,
                    isPill: true,
                    onTap: () => _selectCategory('全部'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 1. 合并「外观模式」「声学柔光强调色」「动态声学弥散光晕浓度」为紧凑综合卡
  Widget _buildAppearanceCard(ThemeProvider theme, bool isDark) {
    return SoftCard(
      key: const Key('desktop_settings_appearance_card'),
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.palette_rounded, size: 18, color: theme.accentColor),
              const SizedBox(width: 8),
              Text(
                '外观与主题质感',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: SoftButton(
                  label: '跟随系统 (Auto)',
                  icon: Icons.brightness_auto_rounded,
                  isActive: theme.appThemeMode == AppThemeMode.system,
                  onTap: () => theme.setThemeMode(AppThemeMode.system),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SoftButton(
                  label: '温润白瓷 (Light)',
                  icon: Icons.light_mode_rounded,
                  isActive: theme.appThemeMode == AppThemeMode.light,
                  onTap: () => theme.setThemeMode(AppThemeMode.light),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SoftButton(
                  label: '深石墨夜间 (Dark)',
                  icon: Icons.dark_mode_rounded,
                  isActive: theme.appThemeMode == AppThemeMode.dark,
                  onTap: () => theme.setThemeMode(AppThemeMode.dark),
                ),
              ),
            ],
          ),
          const Divider(height: 22),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '声学柔光强调色',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
              Text(
                theme.accentType.label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: theme.accentColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: AccentColorType.values.map((type) {
              final isSelected = theme.accentType == type;
              final swatchColor = type.getColor(isDark);
              return Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => theme.setAccentType(type),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        padding: EdgeInsets.all(isSelected ? 2.2 : 0),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: isSelected
                              ? Border.all(
                                  // 亮色模式下外环改用深对比色防止浅底白边隐形
                                  color: isDark
                                      ? Colors.white
                                      : theme.textPrimary
                                          .withValues(alpha: 0.78),
                                  width: 2.0,
                                )
                              : null,
                        ),
                        child: Container(
                          decoration: BoxDecoration(
                            color: swatchColor,
                            shape: BoxShape.circle,
                            border: isSelected && !isDark
                                ? Border.all(
                                    color: Colors.white,
                                    width: 1.4,
                                  )
                                : null,
                            boxShadow: [
                              BoxShadow(
                                color: swatchColor.withValues(alpha: 0.36),
                                blurRadius: 8,
                              ),
                            ],
                          ),
                          child: isSelected
                              ? const Icon(
                                  Icons.check,
                                  color: Colors.white,
                                  size: 17,
                                )
                              : null,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        type.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight:
                              isSelected ? FontWeight.bold : FontWeight.normal,
                          color: isSelected
                              ? theme.accentColor
                              : theme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
          const Divider(height: 22),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '动态声学弥散光晕浓度',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
              Text(
                '${(theme.glowIntensity * 100).toInt()}%',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: theme.accentColor,
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 4,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: Slider(
              value: theme.glowIntensity,
              min: 0.0,
              max: 1.0,
              activeColor: theme.accentColor,
              onChanged: (v) => theme.setGlowIntensity(v),
            ),
          ),
        ],
      ),
    );
  }

  /// 2. 声学默认音质与数据源
  Widget _buildAudioQualitySourceCard(ThemeProvider theme) {
    final player = _tryReadPlayer(context);
    return ListenableBuilder(
      listenable: Listenable.merge([
        LxSourceEngine.instance,
        if (player != null) player,
      ]),
      builder: (context, _) {
        final engine = LxSourceEngine.instance;
        final activeSourceName = AudioPlayerService.formatSourceDisplayName(
          engine.activeSourceId,
        );
        final outputQualityLabel =
            player?.actualQualityLabel ?? engine.preferredQuality.displayName;
        return SoftCard(
          key: const Key('settings_audio_quality_source_card'),
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.high_quality_rounded,
                          size: 18,
                          color: theme.accentColor,
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '声学默认音质与数据源',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: theme.textPrimary,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  SoftButton(
                    key: const Key('settings_manage_sources_btn'),
                    label: '管理音源 ->',
                    icon: Icons.extension_rounded,
                    isPill: true,
                    onTap: () => widget.onNavigate('sources'),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: AudioQuality.values.map((quality) {
                  final isSelected = engine.preferredQuality == quality;
                  final isLoadingThis = _applyingQuality == quality;
                  return GestureDetector(
                    onTap: _applyingQuality != null
                        ? null
                        : () => _selectPreferredQuality(quality, player),
                    child: MouseRegion(
                      cursor: _applyingQuality != null
                          ? SystemMouseCursors.basic
                          : SystemMouseCursors.click,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: isSelected
                              ? theme.accentColor
                              : theme.accentColor.withValues(alpha: 0.08),
                          borderRadius: MellowRadii.borderPill,
                          border: Border.all(
                            color: isSelected
                                ? theme.accentColor
                                : Colors.transparent,
                            width: 1.5,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (isLoadingThis) ...[
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    isSelected
                                        ? Colors.white
                                        : theme.accentColor,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                            ] else if (isSelected) ...[
                              const Icon(
                                Icons.check_circle_rounded,
                                size: 14,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 4),
                            ],
                            Text(
                              '${quality.label} · ${quality.displayName.split(' ').last}',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: isSelected
                                    ? FontWeight.bold
                                    : FontWeight.w500,
                                color: isSelected
                                    ? Colors.white
                                    : theme.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 14),
              RecessedWell(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                borderRadius: MellowRadii.borderR12,
                child: Wrap(
                  spacing: 18,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '当前主音源：',
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.textMuted,
                          ),
                        ),
                        Text(
                          activeSourceName,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.accentColor,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '当前输出音质：',
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.textMuted,
                          ),
                        ),
                        Text(
                          outputQualityLabel,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: theme.textPrimary,
                          ),
                        ),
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

  /// 3. 系统托盘与常驻设置
  Widget _buildSystemTrayCard(ThemeProvider theme) {
    return SoftCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  '系统托盘与常驻后台',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.15),
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Text(
                  '桌面原生集成',
                  style: TextStyle(
                    color: theme.accentColor,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '关闭主窗口时最小化至系统托盘',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '关闭主窗口时不退出程序，在系统状态栏/任务栏托盘保持后台静默播放与快捷播控菜单',
                      style: TextStyle(fontSize: 12, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(
                value: _minimizeToTray,
                onChanged: (val) async {
                  setState(() {
                    _minimizeToTray = val;
                  });
                  await WindowsTrayService.instance.setMinimizeToTray(val);
                },
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 4. 桌面悬浮动效歌词与系统级穿透置顶（严格保持既有用例文本与 Key 兼容）
  Widget _buildFloatingLyricCard(
    ThemeProvider theme, {
    required bool isWin,
    required bool isMac,
    required String shortcutLabel,
  }) {
    return ListenableBuilder(
      listenable: DesktopFloatingLyricService.instance,
      builder: (context, _) {
        final lyricService = DesktopFloatingLyricService.instance;
        final platformBadge = isWin
            ? 'Win32 原生置顶 / 穿透'
            : (isMac ? 'macOS NSPanel 原生置顶/穿透' : '桌面动效视窗');
        final pinTechHint = isWin
            ? ' (Win32 HWND_TOPMOST)'
            : (isMac ? ' (macOS NSWindow.floating)' : '');
        final clickThroughTechHint = isWin
            ? ' (Win32 WS_EX_TRANSPARENT)'
            : (isMac ? ' (macOS NSPanel.ignoresMouseEvents)' : '');
        final lockscreenHint = isMac
            ? '播放时同步推送当前歌词至 macOS 控制中心与锁屏媒体卡片'
            : (isWin
                ? '播放时同步推送当前歌词至 Windows 系统媒体控制中心 (SMTC)'
                : '播放时同步推送当前歌词至系统媒体中心与锁屏控制栏');

        return SoftCard(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      '桌面悬浮歌词与置顶穿透',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.15),
                      borderRadius: MellowRadii.borderPill,
                    ),
                    child: Text(
                      platformBadge,
                      style: TextStyle(
                        color: theme.accentColor,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '开启桌面悬浮动效歌词',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: theme.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '在桌面上浮动显示现代柔光质感双行歌词，支持鼠标拖拽与微控手柄 ($shortcutLabel)',
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ],
                    ),
                  ),
                  Switch.adaptive(
                    value: lyricService.isEnabled,
                    onChanged: (val) => lyricService.setEnabled(val),
                  ),
                ],
              ),
              const Divider(height: 20),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '锁屏与系统媒体中心实时歌词',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: theme.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          lockscreenHint,
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ],
                    ),
                  ),
                  Switch.adaptive(
                    key: const Key('desktop_lockscreen_lyric_switch'),
                    value: lyricService.lockscreenLyricEnabled,
                    onChanged: (val) =>
                        lyricService.setLockscreenLyricEnabled(val),
                  ),
                ],
              ),
              if (!kIsWeb) ...[
                const Divider(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '主窗口始终置顶 (Always on Top)',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: theme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '固定播放器窗口于屏幕最上层显示，避免被其他程序遮挡$pinTechHint',
                            style:
                                TextStyle(fontSize: 12, color: theme.textMuted),
                          ),
                        ],
                      ),
                    ),
                    Switch.adaptive(
                      value: lyricService.isAlwaysOnTop,
                      onChanged: (val) => lyricService.setAlwaysOnTop(val),
                    ),
                  ],
                ),
                const Divider(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '锁定歌词与鼠标点击穿透 (Click-Through)',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: theme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '锁定后歌词小组件进入半透明状态，鼠标点击直接透传到底层游戏或网页$clickThroughTechHint',
                            style:
                                TextStyle(fontSize: 12, color: theme.textMuted),
                          ),
                        ],
                      ),
                    ),
                    Switch.adaptive(
                      value: lyricService.isLocked,
                      onChanged: (val) => lyricService.setLocked(val),
                    ),
                  ],
                ),
              ],
              const Divider(height: 20),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 10,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '歌词字号档位',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '缩放桌面悬浮歌词的字号大小',
                        style: TextStyle(fontSize: 12, color: theme.textMuted),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    children: [
                      {'id': 'normal', 'label': '标准'},
                      {'id': 'large', 'label': '放大'},
                      {'id': 'xlarge', 'label': '超大'},
                    ].map((item) {
                      final isSelected =
                          lyricService.fontSizeLevel == item['id'];
                      return GestureDetector(
                        onTap: () => lyricService.setFontSizeLevel(item['id']!),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: isSelected
                                ? theme.accentColor
                                : theme.accentColor.withValues(alpha: 0.08),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            item['label']!,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: isSelected
                                  ? FontWeight.bold
                                  : FontWeight.normal,
                              color:
                                  isSelected ? Colors.white : theme.textPrimary,
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  /// 5. 桌面端全局键盘快捷键指南（默认紧凑折叠态，单行 4 个高频键，点击展开全部 8 个）
  Widget _buildShortcutsCard(ThemeProvider theme, {required bool isMac}) {
    final primaryShortcuts = <(String, String)>[
      ('空格 Space', '播放 / 暂停'),
      (isMac ? '⌘ + K' : 'Ctrl + K', '全网即时搜索'),
      (isMac ? '⌘ + D' : 'Ctrl + D', '桌面悬浮歌词'),
      ('← / →', '快退 / 快进 5 秒'),
    ];
    final extraShortcuts = <(String, String)>[
      ('↑ / ↓', '音量微调 ±5%'),
      ('M', '一键静音切换'),
      ('L', '巨幕动效歌词'),
      ('Q', '待播队列抽屉'),
    ];

    final searchHitsExtra = _searchQuery.trim().isNotEmpty &&
        extraShortcuts.any(
          (item) => _matchesQuery('${item.$1} ${item.$2}', _searchQuery),
        );
    final showAll = _shortcutsExpanded || searchHitsExtra;
    final items = showAll
        ? [...primaryShortcuts, ...extraShortcuts]
        : primaryShortcuts;

    return SoftCard(
      key: const Key('desktop_shortcuts_card'),
      padding: const EdgeInsets.all(20),
      child: AnimatedSize(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          '桌面端全局键盘快捷键',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: theme.accentColor.withValues(alpha: 0.15),
                          borderRadius: MellowRadii.borderPill,
                        ),
                        child: Text(
                          '全局就绪',
                          style: TextStyle(
                            color: theme.accentColor,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                SoftButton(
                  key: const Key('desktop_shortcuts_toggle_btn'),
                  label: showAll ? '收起' : '展开全部 (8)',
                  icon: showAll
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  iconSize: 15,
                  isPill: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  onTap: () => setState(
                    () => _shortcutsExpanded = !_shortcutsExpanded,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: items
                  .map((item) => _buildShortcutChip(item.$1, item.$2, theme))
                  .toList(),
            ),
          ],
        ),
      ),
    );
  }

  /// 6. 软件版本与在线更新
  Widget _buildUpdateCard(ThemeProvider theme, String versionName) {
    return SoftCard(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  '软件版本与在线更新',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                decoration: BoxDecoration(
                  color: theme.accentColor.withValues(alpha: 0.15),
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Text(
                  'v$versionName 稳定版',
                  style: TextStyle(
                    color: theme.accentColor,
                    fontSize: 11,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Mellow Music (润音) - Modern Soft UI 音乐播放器',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '支持多镜像加速、SHA256 完整性校验与无损覆盖升级',
                      style: TextStyle(fontSize: 12, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              SoftButton(
                label: _isCheckingUpdate ? '正在检查...' : '检查新版本',
                icon: _isCheckingUpdate
                    ? Icons.hourglass_top_rounded
                    : Icons.system_update_rounded,
                isPill: true,
                onTap: _isCheckingUpdate ? null : () => _checkUpdate(),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildShortcutChip(String keyStr, String label, ThemeProvider theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.canvasColor.withValues(alpha: 0.7),
        borderRadius: MellowRadii.borderR8,
        border: Border.all(
          color: theme.isDarkMode
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.black.withValues(alpha: 0.04),
          width: 0.5,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: theme.cardColor,
              borderRadius: BorderRadius.circular(4),
              border: Border.all(
                color: theme.isDarkMode
                    ? Colors.white.withValues(alpha: 0.1)
                    : Colors.black.withValues(alpha: 0.06),
                width: 0.5,
              ),
            ),
            child: Text(
              keyStr,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.bold,
                color: theme.accentColor,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            label,
            style: TextStyle(fontSize: 11.5, color: theme.textSecondary),
          ),
        ],
      ),
    );
  }
}
