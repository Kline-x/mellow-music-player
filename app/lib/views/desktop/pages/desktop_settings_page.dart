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

/// 10. 个性化设置中心 (SettingsView)
class DesktopSettingsView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopSettingsView({super.key, required this.onNavigate});

  @override
  State<DesktopSettingsView> createState() => _DesktopSettingsViewState();
}

class _DesktopSettingsViewState extends State<DesktopSettingsView> {
  late bool _minimizeToTray;
  bool _isCheckingUpdate = false;
  AudioQuality? _applyingQuality;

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

  @override
  void initState() {
    super.initState();
    _minimizeToTray = WindowsTrayService.instance.minimizeToTray;
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final isWin = !kIsWeb && Platform.isWindows;
    final isMac = !kIsWeb && Platform.isMacOS;
    final shortcutLabel = isMac ? '⌘D' : 'Ctrl+D';
    final versionName = VersionCheckService().currentVersionName;

    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 128),
          sliver: SliverList(
            delegate: SliverChildListDelegate([
              Text('个性化与系统设置', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: theme.textPrimary)),
              const SizedBox(height: 20),

              // 1. 外观模式
              SoftCard(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('外观与主题质感', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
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
                        const SizedBox(width: 12),
                        Expanded(
                          child: SoftButton(
                            label: '温润白瓷 (Light)',
                            icon: Icons.light_mode_rounded,
                            isActive: theme.appThemeMode == AppThemeMode.light,
                            onTap: () => theme.setThemeMode(AppThemeMode.light),
                          ),
                        ),
                        const SizedBox(width: 12),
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
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // 2. 声学强调色
              SoftCard(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('声学柔光强调色', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: AccentColorType.values.map((type) {
                        final isSelected = theme.accentType == type;
                        return GestureDetector(
                          onTap: () => theme.setAccentType(type),
                          child: Column(
                            children: [
                              Container(
                                width: 44,
                                height: 44,
                                padding: EdgeInsets.all(isSelected ? 2.5 : 0),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: isSelected
                                      ? Border.all(
                                          // 亮色模式下外环改用深对比色防止浅底白边隐形
                                          color: isDark
                                              ? Colors.white
                                              : theme.textPrimary
                                                  .withValues(alpha: 0.78),
                                          width: 2.2,
                                        )
                                      : null,
                                ),
                                child: Container(
                                  decoration: BoxDecoration(
                                    color: type.getColor(isDark),
                                    shape: BoxShape.circle,
                                    border: isSelected && !isDark
                                        ? Border.all(
                                            color: Colors.white,
                                            width: 1.5,
                                          )
                                        : null,
                                    boxShadow: [
                                      BoxShadow(
                                        color: type
                                            .getColor(isDark)
                                            .withValues(alpha: 0.4),
                                        blurRadius: 10,
                                      ),
                                    ],
                                  ),
                                  child: isSelected
                                      ? const Icon(
                                          Icons.check,
                                          color: Colors.white,
                                          size: 20,
                                        )
                                      : null,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(type.label, style: TextStyle(fontSize: 11.5, color: theme.textSecondary)),
                            ],
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // 3. 弥散光晕浓度
              SoftCard(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('动态声学弥散光晕浓度', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                        Text('${(theme.glowIntensity * 100).toInt()}%', style: TextStyle(fontWeight: FontWeight.bold, color: theme.accentColor)),
                      ],
                    ),
                    Slider(
                      value: theme.glowIntensity,
                      min: 0.0,
                      max: 1.0,
                      activeColor: theme.accentColor,
                      onChanged: (v) => theme.setGlowIntensity(v),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // 3.5. 声学默认音质与数据源
              Builder(
                builder: (context) {
                  final player = _tryReadPlayer(context);
                  return ListenableBuilder(
                    listenable: Listenable.merge([
                      LxSourceEngine.instance,
                      if (player != null) player,
                    ]),
                    builder: (context, _) {
                      final engine = LxSourceEngine.instance;
                      final activeSourceName =
                          AudioPlayerService.formatSourceDisplayName(
                        engine.activeSourceId,
                      );
                      final outputQualityLabel = player?.actualQualityLabel ??
                          engine.preferredQuality.displayName;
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
                                final isSelected =
                                    engine.preferredQuality == quality;
                                final isLoadingThis =
                                    _applyingQuality == quality;
                                return GestureDetector(
                                  onTap: _applyingQuality != null
                                      ? null
                                      : () => _selectPreferredQuality(
                                            quality,
                                            player,
                                          ),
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
                                            : theme.accentColor
                                                .withValues(alpha: 0.08),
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
                                                valueColor:
                                                    AlwaysStoppedAnimation<
                                                        Color>(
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
                },
              ),
              const SizedBox(height: 16),

              // 4. 系统托盘与常驻设置（仅桌面原生端可见，Web 端自动隐藏）
              if (!kIsWeb) ...[
                SoftCard(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Flexible(
                            child: Text('系统托盘与常驻后台', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.15),
                              borderRadius: MellowRadii.borderPill,
                            ),
                            child: Text('桌面原生集成', style: TextStyle(color: theme.accentColor, fontSize: 11, fontWeight: FontWeight.bold)),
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
                                Text('关闭主窗口时最小化至系统托盘', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                                const SizedBox(height: 4),
                                Text('关闭主窗口时不退出程序，在系统状态栏/任务栏托盘保持后台静默播放与快捷播控菜单', style: TextStyle(fontSize: 12, color: theme.textMuted)),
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
                ),
                const SizedBox(height: 16),
              ],

              // 5. 桌面悬浮动效歌词与系统级穿透置顶
              ListenableBuilder(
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
                              child: Text('桌面悬浮歌词与置顶穿透', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                              decoration: BoxDecoration(
                                color: theme.accentColor.withValues(alpha: 0.15),
                                borderRadius: MellowRadii.borderPill,
                              ),
                              child: Text(
                                platformBadge,
                                style: TextStyle(color: theme.accentColor, fontSize: 11, fontWeight: FontWeight.bold),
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
                                  Text('开启桌面悬浮动效歌词', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                                  const SizedBox(height: 4),
                                  Text('在桌面上浮动显示现代柔光质感双行歌词，支持鼠标拖拽与微控手柄 ($shortcutLabel)', style: TextStyle(fontSize: 12, color: theme.textMuted)),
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
                                  Text('锁屏与系统媒体中心实时歌词', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                                  const SizedBox(height: 4),
                                  Text(lockscreenHint, style: TextStyle(fontSize: 12, color: theme.textMuted)),
                                ],
                              ),
                            ),
                            Switch.adaptive(
                              key: const Key('desktop_lockscreen_lyric_switch'),
                              value: lyricService.lockscreenLyricEnabled,
                              onChanged: (val) => lyricService.setLockscreenLyricEnabled(val),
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
                                    Text('主窗口始终置顶 (Always on Top)', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                                    const SizedBox(height: 4),
                                    Text('固定播放器窗口于屏幕最上层显示，避免被其他程序遮挡$pinTechHint', style: TextStyle(fontSize: 12, color: theme.textMuted)),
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
                                    Text('锁定歌词与鼠标点击穿透 (Click-Through)', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                                    const SizedBox(height: 4),
                                    Text('锁定后歌词小组件进入半透明状态，鼠标点击直接透传到底层游戏或网页$clickThroughTechHint', style: TextStyle(fontSize: 12, color: theme.textMuted)),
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
                                Text('歌词字号档位', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                                const SizedBox(height: 4),
                                Text('缩放桌面悬浮歌词的字号大小', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                              ],
                            ),
                            Wrap(
                              spacing: 8,
                              children: [
                                {'id': 'normal', 'label': '标准'},
                                {'id': 'large', 'label': '放大'},
                                {'id': 'xlarge', 'label': '超大'},
                              ].map((item) {
                                final isSelected = lyricService.fontSizeLevel == item['id'];
                                return GestureDetector(
                                  onTap: () => lyricService.setFontSizeLevel(item['id']!),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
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
                                        fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                        color: isSelected ? Colors.white : theme.textPrimary,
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
              ),
              const SizedBox(height: 16),

              // 6. 桌面全局键盘快捷键指南
              SoftCard(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('桌面端全局键盘快捷键', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.15),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text('全局就绪', style: TextStyle(color: theme.accentColor, fontSize: 11, fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        _buildShortcutChip('空格 Space', '播放 / 暂停', theme),
                        _buildShortcutChip(isMac ? '⌘ + K' : 'Ctrl + K', '全网即时搜索', theme),
                        _buildShortcutChip(isMac ? '⌘ + D' : 'Ctrl + D', '桌面悬浮歌词', theme),
                        _buildShortcutChip('← / →', '快退 / 快进 5 秒', theme),
                        _buildShortcutChip('↑ / ↓', '音量微调 ±5%', theme),
                        _buildShortcutChip('M', '一键静音切换', theme),
                        _buildShortcutChip('L', '巨幕动效歌词', theme),
                        _buildShortcutChip('Q', '待播队列抽屉', theme),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // 7. 软件版本与在线更新 (Online Update)
              SoftCard(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Text('软件版本与在线更新', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.15),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            'v$versionName 稳定版',
                            style: TextStyle(color: theme.accentColor, fontSize: 11, fontWeight: FontWeight.bold),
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
                              Text('Mellow Music (润音) - Modern Soft UI 音乐播放器', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: theme.textPrimary)),
                              const SizedBox(height: 4),
                              Text('支持多镜像加速、SHA256 完整性校验与无损覆盖升级', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                            ],
                          ),
                        ),
                        const SizedBox(width: 16),
                        SoftButton(
                          label: _isCheckingUpdate ? '正在检查...' : '检查新版本',
                          icon: _isCheckingUpdate ? Icons.hourglass_top_rounded : Icons.system_update_rounded,
                          isPill: true,
                          onTap: _isCheckingUpdate ? null : () => _checkUpdate(),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // 8. 局域网双轨控歌 HTTP API 服务卡片
              const RemoteApiSettingsCard(),
            ]),
          ),
        ),
      ],
    );
  }

  Widget _buildShortcutChip(String keyStr, String label, ThemeProvider theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.canvasColor.withValues(alpha: 0.7),
        borderRadius: MellowRadii.borderR8,
        border: Border.all(
          color: theme.isDarkMode ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.04),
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
                color: theme.isDarkMode ? Colors.white.withValues(alpha: 0.1) : Colors.black.withValues(alpha: 0.06),
                width: 0.5,
              ),
            ),
            child: Text(
              keyStr,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: theme.accentColor),
            ),
          ),
          const SizedBox(width: 8),
          Text(label, style: TextStyle(fontSize: 11.5, color: theme.textSecondary)),
        ],
      ),
    );
  }
}
