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
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';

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

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  bool get _isApple =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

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
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            const SnackBar(
              content: Text('未获得系统通知授权，可点击「系统设置」手动开启媒体通知权限'),
            ),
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
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          const SnackBar(content: Text('当前环境无法拉起系统通知设置面板')),
        );
      }
    }
  }

  void _showIslandGuideDialog(BuildContext context) {
    final theme = context.read<ThemeProvider>();
    showDialog<void>(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        title: const Text('系统灵动岛 / 超级岛开启指南'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '1. 小米澎湃 OS（HyperOS 超级岛）：\n'
                '• 开启本应用「通知权限」及「锁屏通知 / 焦点通知」权限；\n'
                '• 播放音乐并按返回键或切换后台，即可实时触发澎湃焦点超级岛胶囊与歌词联动。\n\n'
                '2. vivo OriginOS（原子岛）/ ColorOS（流体云）：\n'
                '• 确保「允许通知」处于开启状态，并在多任务栏为润音加锁防后台清理。\n\n'
                '3. Apple iOS（Dynamic Island）：\n'
                '• 系统原生自动接入 MediaSession / Now Playing 控制中心与灵动岛显示。',
                style: TextStyle(
                  fontSize: 13,
                  color: theme.textSecondary,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
        actions: [
          if (_isAndroid)
            TextButton(
              onPressed: () {
                Navigator.of(dlgCtx).pop();
                _openNotificationSettings();
              },
              child: const Text('前往系统设置'),
            ),
          TextButton(
            onPressed: () => Navigator.of(dlgCtx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final bool granted = _hasNotificationPermission == true;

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
        statusTitle = '系统通知权限未开启（超级岛受限）';
        statusDesc = '需授权通知权限，才可在退后台时显示超级岛与锁屏控制';
        statusColor = const Color(0xFFF59E0B);
      } else {
        statusTitle = '系统媒体控制通道已就绪';
        statusDesc = '点击右侧「检测」可重新核验系统通知权限状态';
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

    return Container(
      key: const Key('profile_system_island_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.cardColor.withValues(alpha: theme.isDarkMode ? 0.6 : 0.9),
        borderRadius: MellowRadii.borderR16,
        border: Border.all(
          color: statusColor.withValues(alpha: 0.3),
          width: 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  granted || _isApple
                      ? Icons.verified_user_rounded
                      : Icons.notifications_active_rounded,
                  color: statusColor,
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      statusTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      statusDesc,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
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
                  isPill: true,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  onTap: _openNotificationSettings,
                ),
              if (_isAndroid)
                SoftButton(
                  label: '重新检测',
                  icon: Icons.refresh_rounded,
                  isPill: true,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                  onTap: _checking ? null : _refreshPermissionStatus,
                ),
              SoftButton(
                label: '查看上岛指南',
                icon: Icons.help_outline_rounded,
                isPill: true,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                onTap: () => _showIslandGuideDialog(context),
              ),
            ],
          ),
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
                onTap: () {
                  engine.setPreferredQuality(q);
                  setState(() {});
                  Navigator.of(context).pop();
                },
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
                    if (current == q)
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
        final sources = engine.sources;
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
                    final src = sources[idx];
                    final isActive = src.id == activeId;
                    return SoftCard(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      color: isActive
                          ? theme.accentColor.withValues(alpha: 0.1)
                          : null,
                      onTap: () {
                        if (!src.isEnabled) {
                          engine.setSourceEnabled(src.id, true);
                        }
                        engine.setActiveSource(src.id);
                      },
                      child: Row(
                        children: [
                          Icon(
                            isActive
                                ? Icons.radio_button_checked_rounded
                                : Icons.radio_button_unchecked_rounded,
                            color:
                                isActive ? theme.accentColor : theme.textMuted,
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
                                        color: theme.borderColor
                                            .withValues(alpha: 0.4),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        src.isBuiltIn ? '内置' : '自定义',
                                        style: TextStyle(
                                          fontSize: 9.5,
                                          color: theme.textSecondary,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  src.description.isNotEmpty
                                      ? src.description
                                      : 'v${src.version} · ${src.author}',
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
                          Switch(
                            value: src.isEnabled,
                            activeThumbColor: theme.accentColor,
                            onChanged: (val) =>
                                engine.setSourceEnabled(src.id, val),
                          ),
                        ],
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
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger?.showSnackBar(
    const SnackBar(
      content: Text('正在与 WebDAV 云端同步曲库快照...'),
      duration: Duration(seconds: 2),
    ),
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
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            'WebDAV 同步成功！合并 ${res.snapshot!.favorites.length} 首红心、${res.snapshot!.playlists.length} 个歌单',
          ),
        ),
      );
    } else {
      messenger?.hideCurrentSnackBar();
      messenger?.showSnackBar(
        SnackBar(content: Text('WebDAV 同步失败: ${res.message}')),
      );
    }
  } finally {
    service.dispose();
  }
}
