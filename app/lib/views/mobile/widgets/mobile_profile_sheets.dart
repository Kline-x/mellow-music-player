import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/equalizer_manager.dart';
import '../../../core/sources/lx_script_sandbox.dart';
import '../../../core/sources/lx_source_model.dart';
import '../../../core/storage/storage_service.dart';
import '../../../core/sync/sync_data_model.dart';
import '../../../core/sync/webdav_sync_service.dart';
import '../../../core/window/desktop_floating_lyric_service.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';
import '../../common/remote_api_settings_card.dart';
import 'mobile_confirm_dialog.dart';

/// 系统灵动岛 / 澎湃超级岛 / 原子岛权限检测与一键设置卡片
class MobileSystemIslandStatusCard extends StatefulWidget {
  const MobileSystemIslandStatusCard({super.key});

  @override
  State<MobileSystemIslandStatusCard> createState() =>
      _MobileSystemIslandStatusCardState();
}

class _MobileSystemIslandStatusCardState
    extends State<MobileSystemIslandStatusCard> with WidgetsBindingObserver {
  static const MethodChannel _androidAudioChannel =
      MethodChannel('com.kline.mellow_music/android_audio');

  bool _checking = false;
  bool? _hasNotificationPermission;
  bool _togglingGlobalIsland = false;

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get _isApple =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  AudioPlayerService? _tryReadPlayer(BuildContext context) {
    try {
      return context.read<AudioPlayerService>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_isAndroid) {
      _refreshPermissionStatus();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _isAndroid) {
      _refreshPermissionStatus();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _refreshPermissionStatus() async {
    if (!_isAndroid) return;
    if (mounted) setState(() => _checking = true);
    bool? granted;
    try {
      granted = await _androidAudioChannel
          .invokeMethod<bool>('hasNotificationPermission');
    } catch (_) {
      granted = null;
    }
    if (mounted) {
      final player = _tryReadPlayer(context);
      if (player != null) {
        try {
          await player.refreshGlobalIslandStatus();
        } catch (_) {}
      }
    }
    if (mounted) {
      setState(() {
        _hasNotificationPermission = granted;
        _checking = false;
      });
    }
  }

  Future<void> _requestPermission() async {
    if (!_isAndroid) return;
    try {
      final granted = await _androidAudioChannel
          .invokeMethod<bool>('requestNotificationPermission');
      if (mounted) {
        setState(() => _hasNotificationPermission = granted);
        if (granted != true) {
          showMellowToast(
            context,
            '未获得系统通知授权，可点击「系统设置」手动开启媒体通知权限',
            icon: Icons.notifications_none_rounded,
          );
        }
      }
    } catch (_) {
      await _openNotificationSettings();
    }
  }

  Future<void> _openNotificationSettings() async {
    try {
      await _androidAudioChannel.invokeMethod<bool>('openNotificationSettings');
    } catch (_) {
      if (mounted) {
        showMellowToast(
          context,
          '当前环境无法拉起系统通知设置面板',
          icon: Icons.settings_outlined,
        );
      }
    }
  }

  void _showIslandGuideDialog(BuildContext context) {
    showMobileInfoDialog(
      context,
      title: '系统灵动岛 / 原子岛开启指南',
      icon: Icons.help_outline_rounded,
      body: '1. vivo / iQOO（OriginOS 原子岛）：\n'
          '• 直接开启本卡片内的「跨应用全局悬浮原子岛（实时歌词胶囊）」开关并授予悬浮窗权限，即可免 Root 突破系统白名单限制，在桌面、微信等任意应用顶部实时弹出黑曜歌词胶囊（收起态直接滚动显示当前实时歌词，前奏/无词自动回退歌名，轻触展开完整播控大卡，切回润音前台自动隐身防重影）；\n'
          '• 原生系统补充：也可打开「设置 -> 通知与状态栏 -> 原子岛 -> 开启原子随身听」并保持通知权限开启，锁屏与控制中心可正常控歌。\n\n'
          '2. OPPO / 一加 / 真我（ColorOS 流体云）：\n'
          '• 打开「设置 -> 通知与状态栏 -> 流体云」，开启媒体开关，并允许应用通知与后台运行（原生流体云生效机型全局胶囊默认关闭防双岛重叠，如需顶部胶囊看词可手动开启）。\n\n'
          '3. 荣耀（MagicOS 灵动胶囊）：\n'
          '• 打开「设置 -> 通知和状态栏 -> 灵动胶囊」，开启媒体胶囊与通知权限。\n\n'
          '4. 小米 / Redmi（HyperOS 超级岛）：\n'
          '• 打开「设置 -> 通知与状态栏 -> 焦点通知 / 超级岛」，开启焦点通知权限；建议将润音省电策略设为无限制（高电量后台保活），退后台即可触发超级岛（原生超级岛生效机型全局胶囊默认关闭防双岛重叠，如需顶部胶囊看词也可手动开启）。\n\n'
          '5. iPhone（iOS 灵动岛）：\n'
          '• 锁屏或退后台自动接入系统灵动岛与控制中心，支持轻按/长按展开控制。',
      secondaryActionText: _isAndroid ? '前往系统设置' : null,
      onSecondaryAction: _isAndroid ? _openNotificationSettings : null,
    );
  }

  Future<void> _toggleGlobalIslandOverlay(
    AudioPlayerService? player,
    bool value,
  ) async {
    if (_togglingGlobalIsland) return;
    if (player == null) {
      showMellowToast(
        context,
        '请在播放服务初始化完成后切换全局悬浮原子岛',
        icon: Icons.info_outline_rounded,
      );
      return;
    }
    setState(() => _togglingGlobalIsland = true);
    bool ok = false;
    try {
      ok = await player.setGlobalIslandOverlayEnabled(value);
    } catch (e) {
      debugPrint('切换跨应用全局悬浮原子岛异常: $e');
      ok = false;
    } finally {
      if (mounted) {
        setState(() => _togglingGlobalIsland = false);
      }
    }
    if (!mounted) return;
    if (value && !ok) {
      showMellowToast(
        context,
        player.hasOverlayPermission
            ? '跨应用全局悬浮原子岛开启失败，请重试或检查后台弹出权限'
            : '尚未授予「在其他应用上层显示」悬浮窗权限，请在系统设置开启后返回润音',
        icon: Icons.layers_outlined,
      );
    } else if (value && ok) {
      showMellowToast(
        context,
        '已开启跨应用全局悬浮原子岛，切至桌面或其他应用自动悬浮',
        icon: Icons.check_circle_rounded,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = _tryReadPlayer(context);
    if (player == null) {
      return _buildCard(context, theme, null);
    }
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) => _buildCard(context, theme, player),
    );
  }

  Widget _buildCard(
    BuildContext context,
    ThemeProvider theme,
    AudioPlayerService? player,
  ) {
    final bool granted = _hasNotificationPermission == true;
    final bool isPermissionMissing =
        _isAndroid && !_checking && _hasNotificationPermission == false;
    final Color warningOrange =
        theme.isDarkMode ? const Color(0xFFFB923C) : const Color(0xFFEA580C);

    final bool isVivoFamily = player?.isVivoFamilyDevice ?? false;
    final bool globalOverlayEnabled =
        player?.globalIslandOverlayEnabled ?? false;
    final bool hasOverlayPerm = player?.hasOverlayPermission ?? false;

    final String statusTitle;
    final String statusDesc;
    final Color statusColor;

    if (_isAndroid) {
      if (_checking) {
        statusTitle = '正在检测系统通知与超级岛通道...';
        statusDesc = '校验 Android POST_NOTIFICATIONS 与前台媒体会话状态';
        statusColor = theme.accentColor;
      } else if (_hasNotificationPermission == true) {
        statusTitle = '系统通知与超级岛权限：已授权';
        statusDesc = '已接入澎湃超级岛 / 原子岛焦点媒体通知，退后台可保活上岛';
        statusColor = const Color(0xFF10B981);
      } else if (_hasNotificationPermission == false) {
        statusTitle = '未授予系统通知权限，原子岛/流体云/超级岛无法显示，请点击授权';
        statusDesc = '缺少通知权限将无法推送系统媒体通知，请点击下方「申请权限」或「前往设置」开启';
        statusColor = warningOrange;
      } else {
        statusTitle = '系统媒体通知权限状态待检测';
        statusDesc = '点击下方「重新检测」核验系统通知权限状态';
        statusColor = theme.accentColor;
      }
    } else if (_isApple) {
      statusTitle = '系统灵动岛 / 控制中心已对接';
      statusDesc = '已接入 MPNowPlayingInfoCenter，播放时自动同步锁屏与岛屿';
      statusColor = const Color(0xFF10B981);
    } else {
      statusTitle = '系统超级岛 / 原子岛兼容状态';
      statusDesc = '当前非 Android 移动终端；真机运行自动检测系统媒体通知权限';
      statusColor = theme.accentColor;
    }

    final bool compactGrantedLayout =
        !isPermissionMissing && (_isApple || granted || !_isAndroid);

    return Container(
      key: const Key('profile_system_island_card'),
      padding: EdgeInsets.all(compactGrantedLayout ? 11 : 14),
      decoration: BoxDecoration(
        color: isPermissionMissing
            ? statusColor.withValues(alpha: theme.isDarkMode ? 0.1 : 0.06)
            : theme.cardColor.withValues(alpha: theme.isDarkMode ? 0.6 : 0.9),
        borderRadius: MellowRadii.borderR16,
        border: Border.all(
          color: statusColor.withValues(alpha: isPermissionMissing ? 0.55 : 0.3),
          width: isPermissionMissing ? 1.1 : 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: EdgeInsets.all(compactGrantedLayout ? 7 : 8),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  granted || _isApple
                      ? Icons.verified_user_rounded
                      : (isPermissionMissing
                          ? Icons.warning_amber_rounded
                          : Icons.notifications_active_rounded),
                  color: statusColor,
                  size: compactGrantedLayout ? 18 : 20,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      statusTitle,
                      maxLines: compactGrantedLayout ? 1 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: compactGrantedLayout ? 12.5 : 13,
                        color: isPermissionMissing
                            ? statusColor
                            : theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      statusDesc,
                      maxLines: compactGrantedLayout ? 1 : 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              if (compactGrantedLayout && !_isAndroid) ...[
                const SizedBox(width: 8),
                SoftButton(
                  label: '上岛指南',
                  icon: Icons.help_outline_rounded,
                  iconSize: 14,
                  isPill: true,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  onTap: () => _showIslandGuideDialog(context),
                ),
              ],
            ],
          ),
          if (!compactGrantedLayout || _isAndroid) ...[
            SizedBox(height: compactGrantedLayout ? 8 : 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (_isAndroid && _hasNotificationPermission != true)
                  SoftButton(
                    key: const Key('system_island_request_perm_btn'),
                    label: '申请权限',
                    icon: Icons.security_rounded,
                    isActive: true,
                    isPill: true,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    onTap: _requestPermission,
                  ),
                if (_isAndroid)
                  SoftButton(
                    key: const Key('system_island_open_settings_btn'),
                    label: '前往设置',
                    icon: Icons.settings_outlined,
                    iconSize: compactGrantedLayout ? 14 : 16,
                    isPill: true,
                    padding: EdgeInsets.symmetric(
                      horizontal: compactGrantedLayout ? 9 : 10,
                      vertical: compactGrantedLayout ? 4 : 5,
                    ),
                    onTap: _openNotificationSettings,
                  ),
                if (_isAndroid)
                  SoftButton(
                    key: const Key('system_island_recheck_btn'),
                    label: '重新检测',
                    icon: Icons.refresh_rounded,
                    iconSize: compactGrantedLayout ? 14 : 16,
                    isPill: true,
                    padding: EdgeInsets.symmetric(
                      horizontal: compactGrantedLayout ? 9 : 10,
                      vertical: compactGrantedLayout ? 4 : 5,
                    ),
                    onTap: _checking ? null : _refreshPermissionStatus,
                  ),
                SoftButton(
                  label: '查看上岛指南',
                  icon: Icons.help_outline_rounded,
                  iconSize: compactGrantedLayout ? 14 : 16,
                  isPill: true,
                  padding: EdgeInsets.symmetric(
                    horizontal: compactGrantedLayout ? 9 : 10,
                    vertical: compactGrantedLayout ? 4 : 5,
                  ),
                  onTap: () => _showIslandGuideDialog(context),
                ),
              ],
            ),
          ],
          if (_isAndroid) ...[
            SizedBox(height: compactGrantedLayout ? 8 : 12),
            Container(
              key: const Key('global_island_overlay_switch_row'),
              padding: EdgeInsets.symmetric(
                horizontal: compactGrantedLayout ? 10 : 12,
                vertical: compactGrantedLayout ? 8 : 10,
              ),
              decoration: BoxDecoration(
                color: (isVivoFamily || globalOverlayEnabled)
                    ? theme.accentColor
                        .withValues(alpha: theme.isDarkMode ? 0.1 : 0.06)
                    : theme.canvasColor
                        .withValues(alpha: theme.isDarkMode ? 0.45 : 0.65),
                borderRadius: MellowRadii.borderR12,
                border: Border.all(
                  color: (isVivoFamily || globalOverlayEnabled)
                      ? theme.accentColor.withValues(alpha: 0.32)
                      : theme.borderColor.withValues(alpha: 0.45),
                  width: 0.85,
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(9),
                    ),
                    child: Icon(
                      Icons.picture_in_picture_alt_rounded,
                      color: theme.accentColor,
                      size: 18,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              '跨应用全局悬浮原子岛（实时歌词胶囊）',
                              style: TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                                color: theme.textPrimary,
                              ),
                            ),
                            if (isVivoFamily)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 1.5),
                                decoration: BoxDecoration(
                                  color: theme.accentColor,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: const Text(
                                  'vivo / iQOO 专享推荐',
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.bold,
                                    color: Colors.white,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          isVivoFamily
                              ? '突破系统包名白名单限制，退回桌面或切换微信时在顶部自动弹出『实时歌词胶囊岛』，轻触展开完整播控大卡（前台自动隐身不重影）'
                              : '退回桌面或其他应用时在顶部悬浮展示『实时歌词胶囊岛』（小米超级岛/流体云等原生岛已生效机型默认关闭防双岛重叠，如需顶部胶囊看词可手动开启）',
                          maxLines: compactGrantedLayout ? 2 : 4,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.32,
                            color: theme.textMuted,
                          ),
                        ),
                        if (player != null && !hasOverlayPerm) ...[
                          const SizedBox(height: 3),
                          Text(
                            '开启需授予「在其他应用上层显示」悬浮窗权限',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w500,
                              color: warningOrange,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  Switch(
                    key: const Key('global_island_overlay_switch'),
                    value: globalOverlayEnabled,
                    onChanged: _togglingGlobalIsland
                        ? null
                        : (val) => _toggleGlobalIslandOverlay(player, val),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 移动端音质偏好选择底部弹层
Future<void> showMobileQualityPickerSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (_) => const _MobileQualityPickerSheet(),
  );
}

class _MobileQualityPickerSheet extends StatefulWidget {
  const _MobileQualityPickerSheet();

  @override
  State<_MobileQualityPickerSheet> createState() =>
      _MobileQualityPickerSheetState();
}

class _MobileQualityPickerSheetState extends State<_MobileQualityPickerSheet> {
  AudioQuality? _applyingQuality;

  AudioPlayerService? _tryReadPlayer(BuildContext context) {
    try {
      return context.read<AudioPlayerService>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  Future<void> _selectQuality(AudioQuality q) async {
    if (_applyingQuality != null) return;
    final navigator = Navigator.of(context);
    final player = _tryReadPlayer(context);
    setState(() => _applyingQuality = q);
    bool ok = true;
    try {
      if (player != null) {
        ok = await player.applyPreferredQuality(q);
      } else {
        LxSourceEngine.instance.setPreferredQuality(q);
      }
    } catch (e) {
      debugPrint('设置默认音质失败: $e');
      ok = false;
    } finally {
      if (mounted) {
        setState(() => _applyingQuality = null);
      }
    }
    if (!mounted) return;
    final hasOnlinePlaying = player != null &&
        player.currentTrack != null &&
        (player.currentTrack!.localPath == null ||
            player.currentTrack!.localPath!.isEmpty);
    showMellowToast(
      context,
      ok
          ? (hasOnlinePlaying
              ? '默认音质已设为「${q.displayName}」 · 当前输出：${player.actualQualityLabel}'
              : '默认音质已设为「${q.displayName}」')
          : '默认音质已保存为「${q.displayName}」，当前曲目暂未返回更高音质流',
      icon: Icons.high_quality_rounded,
    );
    navigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final engine = LxSourceEngine.instance;
    final current = engine.preferredQuality;
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;

    return Container(
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: const BorderRadius.vertical(top: MellowRadii.r24),
      ),
      padding: EdgeInsets.fromLTRB(18, 16, 18, 16 + bottomInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '默认在线音质偏好',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
              IconButton(
                icon: Icon(Icons.close_rounded, color: theme.textMuted),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 8),
          for (final q in AudioQuality.values.reversed)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SoftCard(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                color: current == q
                    ? theme.accentColor.withValues(alpha: 0.12)
                    : null,
                onTap: _applyingQuality != null ? null : () => _selectQuality(q),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            q.displayName,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: current == q
                                  ? theme.accentColor
                                  : theme.textPrimary,
                            ),
                          ),
                          Text(
                            '优先解析 ${q.label} (${q.bitrate}kbps)，不可用时自动平滑降级',
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_applyingQuality == q)
                      SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: theme.accentColor,
                        ),
                      )
                    else if (current == q)
                      Icon(Icons.check_circle_rounded,
                          color: theme.accentColor, size: 20),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 移动端数据源管理底部弹层（切换默认音源、启停脚本、导入与查看脚本）
Future<void> showMobileSourceManagerSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (_) => const _MobileSourceManagerSheet(),
  );
}

class _MobileSourceManagerSheet extends StatelessWidget {
  const _MobileSourceManagerSheet();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final engine = LxSourceEngine.instance;
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;

    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final sources = engine.visibleSources;
        final activeId = engine.activeSourceId;
        return Container(
          height: MediaQuery.sizeOf(context).height * 0.72,
          decoration: BoxDecoration(
            color: theme.cardColor,
            borderRadius: const BorderRadius.vertical(top: MellowRadii.r24),
          ),
          padding: EdgeInsets.fromLTRB(18, 16, 18, 12 + bottomInset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '数据源与解析脚本管理',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: theme.textPrimary,
                          ),
                        ),
                        Text(
                          '当前主源: ${AudioPlayerService.formatSourceDisplayName(activeId)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: theme.textMuted,
                          ),
                        ),
                      ],
                    ),
                  ),
                  SoftButton(
                    label: '导入脚本',
                    icon: Icons.add_rounded,
                    isActive: true,
                    isPill: true,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    onTap: () {
                      showDialog(
                        context: context,
                        builder: (_) => const ImportScriptSourceModal(),
                      );
                    },
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    icon: Icon(Icons.close_rounded, color: theme.textMuted),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Expanded(
                child: ListView.separated(
                  itemCount: sources.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (context, idx) {
                    const builtinPlaceholderIds = <String>{
                      'lx_default_aggregate',
                      'lx_sixyin',
                      'lx_huibq',
                      'lx_ikun',
                    };
                    final src = sources[idx];
                    final isActive = src.id == activeId;
                    final driver = engine.getDriver(src.id);
                    final isPlaceholder = driver is LxCustomScriptDriver
                        ? driver.isTemplatePlaceholder
                        : src.isTemplatePlaceholder;
                    final isBundledReal =
                        LxSourceEngine.bundledRealScriptIds.contains(src.id);
                    final isCustom = !src.isBuiltIn &&
                        !builtinPlaceholderIds.contains(src.id) &&
                        !isBundledReal;
                    final isSandboxActive = driver is LxCustomScriptDriver &&
                        !isPlaceholder &&
                        (driver.isSandboxInited ||
                            driver.endpoint != null ||
                            driver.config != null ||
                            !src.isTemplatePlaceholder);
                    final String badgeText;
                    final Color badgeBg;
                    final Color badgeFg;
                    if (isPlaceholder) {
                      badgeText = '未配端点 · 模板';
                      badgeBg = Colors.amber.withValues(alpha: 0.16);
                      badgeFg = theme.isDarkMode
                          ? const Color(0xFFFBBF24)
                          : const Color(0xFFD97706);
                    } else if (src.id == 'lx_official_builtin') {
                      badgeText = '官方直连';
                      badgeBg = theme.accentColor.withValues(alpha: 0.14);
                      badgeFg = theme.accentColor;
                    } else if (isBundledReal) {
                      badgeText = isSandboxActive ? '内置 · JS 沙箱' : '内置落雪源';
                      badgeBg = const Color(0xFF10B981).withValues(alpha: 0.14);
                      badgeFg = theme.isDarkMode
                          ? const Color(0xFF34D399)
                          : const Color(0xFF059669);
                    } else if (isCustom) {
                      badgeText = isSandboxActive ? 'JS 沙箱' : '自定义';
                      badgeBg = theme.accentColor.withValues(alpha: 0.14);
                      badgeFg = theme.accentColor;
                    } else {
                      badgeText = '内置';
                      badgeBg = theme.borderColor.withValues(alpha: 0.4);
                      badgeFg = theme.textSecondary;
                    }

                    return Opacity(
                      opacity: isPlaceholder ? 0.68 : 1.0,
                      child: SoftCard(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                        color: isActive
                            ? theme.accentColor.withValues(alpha: 0.1)
                            : null,
                        onTap: () {
                          if (isPlaceholder) {
                            showMellowToast(
                              context,
                              '该项为空白模板占位，请先点击右上角「导入脚本」加载真实音源',
                              isError: true,
                            );
                            return;
                          }
                          if (!src.isEnabled) {
                            engine.setSourceEnabled(src.id, true);
                          }
                          engine.setActiveSource(src.id);
                          showMellowToast(
                            context,
                            '已切换主音源为「${src.name}」',
                            icon: Icons.check_circle_rounded,
                          );
                        },
                        child: Row(
                          children: [
                            Icon(
                              isActive
                                  ? Icons.radio_button_checked_rounded
                                  : Icons.radio_button_unchecked_rounded,
                              color: isActive
                                  ? theme.accentColor
                                  : theme.textMuted,
                              size: 20,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          src.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 13.5,
                                            color: isActive
                                                ? theme.accentColor
                                                : theme.textPrimary,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 5, vertical: 1),
                                        decoration: BoxDecoration(
                                          color: badgeBg,
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          badgeText,
                                          style: TextStyle(
                                            fontSize: 9.5,
                                            fontWeight: isPlaceholder ||
                                                    isCustom ||
                                                    src.id ==
                                                        'lx_official_builtin'
                                                ? FontWeight.w600
                                                : FontWeight.normal,
                                            color: badgeFg,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    src.description.isNotEmpty
                                        ? src.description
                                        : '${src.displayVersion} · ${src.author}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: theme.textMuted,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: '查看脚本信息',
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                  minWidth: 32, minHeight: 32),
                              icon: Icon(Icons.code_rounded,
                                  size: 18, color: theme.textMuted),
                              onPressed: () {
                                showDialog(
                                  context: context,
                                  builder: (_) =>
                                      ViewScriptSourceModal(metadata: src),
                                );
                              },
                            ),
                            if (isCustom)
                              IconButton(
                                key: Key('mobile_delete_source_${src.id}'),
                                tooltip: '卸载自定义音源',
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 32, minHeight: 32),
                                icon: const Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                  color: Color(0xFFEF4444),
                                ),
                                onPressed: () async {
                                  final confirmed =
                                      await showMobileConfirmDialog(
                                    context,
                                    title: '卸载自定义音源',
                                    message:
                                        '确定卸载「${src.name}」？卸载后将从本地存储永久移除该解析脚本。',
                                    confirmText: '卸载',
                                    icon: Icons.delete_outline_rounded,
                                    isDestructive: true,
                                  );
                                  if (confirmed == true) {
                                    engine.unregisterDriver(src.id);
                                    if (context.mounted) {
                                      showMellowToast(
                                        context,
                                        '已卸载自定义音源「${src.name}」',
                                        icon: Icons.delete_outline_rounded,
                                      );
                                    }
                                  }
                                },
                              ),
                            Switch(
                              value: src.isEnabled,
                              onChanged: (val) =>
                                  engine.setSourceEnabled(src.id, val),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 一键执行 WebDAV 双向同步辅助方法
Future<void> triggerMobileWebDavQuickSync(BuildContext context) async {
  WebDavConfig? config;
  try {
    config = StorageService.instance.getWebDavConfig();
  } catch (_) {}

  if (config == null || !config.isConfigured) {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => WebDavConfigModal(initialConfig: config),
    );
    return;
  }

  final player = context.read<AudioPlayerService>();
  final eq = context.read<EqualizerManager>();
  showMellowToast(
    context,
    '正在与 WebDAV 云端同步曲库快照...',
    duration: const Duration(seconds: 2),
    icon: Icons.cloud_sync_rounded,
  );

  final service = WebDavSyncService(config: config);
  try {
    final local = SyncSnapshot.createFromAppState(player: player, eqManager: eq);
    final res = await service.sync(local);
    if (res.isSuccess && res.snapshot != null) {
      await SyncSnapshot.applyToAppState(
        res.snapshot!,
        player: player,
        eqManager: eq,
      );
      if (context.mounted) {
        showMellowToast(
          context,
          'WebDAV 同步成功！合并 ${res.snapshot!.favorites.length} 首红心、${res.snapshot!.playlists.length} 个歌单',
          icon: Icons.cloud_done_rounded,
        );
      }
    } else {
      if (context.mounted) {
        showMellowToast(
          context,
          'WebDAV 同步失败: ${res.message}',
          isError: true,
        );
      }
    }
  } finally {
    service.dispose();
  }
}

/// 移动端「桌面悬浮与锁屏歌词」二级设置弹层
Future<void> showMobileFloatingLyricSettingsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (_) => const _MobileFloatingLyricSettingsSheet(),
  );
}

class _MobileFloatingLyricSettingsSheet extends StatelessWidget {
  const _MobileFloatingLyricSettingsSheet();

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.82;

    return ListenableBuilder(
      listenable: DesktopFloatingLyricService.instance,
      builder: (context, _) {
        final lyricService = DesktopFloatingLyricService.instance;
        return Container(
          constraints: BoxConstraints(maxHeight: maxHeight),
          decoration: BoxDecoration(
            color: theme.cardColor,
            borderRadius: const BorderRadius.vertical(top: MellowRadii.r24),
          ),
          padding: EdgeInsets.fromLTRB(18, 12, 18, 16 + bottomInset),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: theme.borderColor,
                    borderRadius: MellowRadii.borderPill,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            '桌面悬浮与锁屏歌词',
                            maxLines: 1,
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
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.14),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            '全端同步',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.bold,
                              color: theme.accentColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close_rounded, color: theme.textMuted),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Flexible(
                child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildSwitchRow(
                        theme,
                        switchKey: const Key('profile_floating_lyric_switch'),
                        title: '开启桌面悬浮歌词',
                        subtitle: '在系统桌面置顶显示双行悬浮歌词，支持微控切歌与拖拽定位',
                        value: lyricService.isEnabled,
                        onChanged: (val) => lyricService.setEnabled(val),
                      ),
                      const Divider(height: 18),
                      _buildSwitchRow(
                        theme,
                        switchKey:
                            const Key('profile_floating_lyric_lock_switch'),
                        title: '锁定歌词触摸穿透',
                        subtitle: '锁定后悬浮歌词进入半透明模式，触摸手势直接穿透到底层应用',
                        value: lyricService.isLocked,
                        onChanged: (val) => lyricService.setLocked(val),
                      ),
                      const Divider(height: 18),
                      Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '悬浮歌词字号档位',
                                style: TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                  color: theme.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '按场景调节桌面双行歌词大小',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: theme.textMuted,
                                ),
                              ),
                            ],
                          ),
                          Wrap(
                            spacing: 8,
                            children: const [
                              (id: 'normal', label: '标准'),
                              (id: 'large', label: '放大'),
                              (id: 'xlarge', label: '超大'),
                            ].map((item) {
                              final isSelected =
                                  lyricService.fontSizeLevel == item.id;
                              return GestureDetector(
                                onTap: () =>
                                    lyricService.setFontSizeLevel(item.id),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isSelected
                                        ? theme.accentColor
                                        : theme.accentColor
                                            .withValues(alpha: 0.08),
                                    borderRadius: MellowRadii.borderPill,
                                  ),
                                  child: Text(
                                    item.label,
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: isSelected
                                          ? FontWeight.bold
                                          : FontWeight.normal,
                                      color: isSelected
                                          ? Colors.white
                                          : theme.textPrimary,
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                        ],
                      ),
                      const Divider(height: 18),
                      _buildSwitchRow(
                        theme,
                        switchKey: const Key('profile_lockscreen_lyric_switch'),
                        title: '开启锁屏与车载蓝牙实时歌词',
                        subtitle: '播放时同步推送当前歌词至锁屏媒体通知栏与车载蓝牙屏幕',
                        value: lyricService.lockscreenLyricEnabled,
                        onChanged: (val) =>
                            lyricService.setLockscreenLyricEnabled(val),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSwitchRow(
    ThemeProvider theme, {
    required Key switchKey,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13.5,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(fontSize: 11, color: theme.textMuted),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        Switch.adaptive(
          key: switchKey,
          value: value,
          onChanged: onChanged,
        ),
      ],
    );
  }
}

/// 移动端「局域网远程控制 API」二级设置弹层
Future<void> showMobileRemoteApiSettingsSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    isScrollControlled: true,
    builder: (sheetCtx) {
      final theme = sheetCtx.watch<ThemeProvider>();
      final viewInsets = MediaQuery.viewInsetsOf(sheetCtx).bottom;
      final bottomPad = MediaQuery.viewPaddingOf(sheetCtx).bottom;
      final maxHeight = MediaQuery.sizeOf(sheetCtx).height * 0.86;

      return Padding(
        padding: EdgeInsets.only(bottom: viewInsets),
        child: Container(
          constraints: BoxConstraints(maxHeight: maxHeight),
          decoration: BoxDecoration(
            color: theme.canvasColor,
            borderRadius: const BorderRadius.vertical(top: MellowRadii.r24),
          ),
          padding: EdgeInsets.fromLTRB(16, 12, 16, 14 + bottomPad),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: theme.borderColor,
                    borderRadius: MellowRadii.borderPill,
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '局域网远程控制 API',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(Icons.close_rounded, color: theme.textMuted),
                    onPressed: () => Navigator.of(sheetCtx).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Flexible(
                child: SingleChildScrollView(
                  physics: BouncingScrollPhysics(),
                  child: RemoteApiSettingsCard(collapsible: false),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
