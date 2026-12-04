import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/equalizer_manager.dart';
import '../../../core/storage/storage_service.dart';
import '../../../core/sync/lan_sync_service.dart';
import '../../../core/sync/sync_data_model.dart';
import '../../../core/sync/webdav_sync_service.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';

/// 12. 多端协同与云端同步中心 (DesktopSyncView)
/// 去除无谓整页 `context.watch<AudioPlayerService>()`，改用精确 `Selector` 订阅指标数，
/// 并在设备列表中采用 `SliverList.builder` 虚拟化。
class DesktopSyncView extends StatefulWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopSyncView({super.key, required this.onNavigate});

  @override
  State<DesktopSyncView> createState() => _DesktopSyncViewState();
}

class _DesktopSyncViewState extends State<DesktopSyncView> {
  WebDavConfig? _config;
  bool _isSyncing = false;
  String _statusMessage = '空闲就绪';

  final LanSyncService _lanService = LanSyncService.instance;
  StreamSubscription<SyncSnapshot>? _lanSnapshotSub;
  bool _isScanningLan = false;
  String? _pushingDeviceId;
  String? _lanLocalIp;
  int _lanLocalPort = 23332;
  List<LanDevice> _discoveredDevices = [];

  @override
  void initState() {
    super.initState();
    _loadConfig();
    _initLanSync();
  }

  @override
  void dispose() {
    _lanSnapshotSub?.cancel();
    super.dispose();
  }

  Future<void> _initLanSync() async {
    try {
      final port = await _lanService.ensureServerRunning();
      final ip = await LanSyncService.getLocalIPv4();
      if (mounted) {
        setState(() {
          _lanLocalIp = ip;
          _lanLocalPort = port;
        });
      }
    } catch (_) {}

    _lanSnapshotSub = _lanService.onSnapshotReceived.listen((incoming) async {
      if (!mounted) return;
      final player = context.read<AudioPlayerService>();
      final eq = EqualizerManager.instance;
      final local = SyncSnapshot.createFromAppState(player: player, eqManager: eq);
      final merged = local.merge(incoming);
      await SyncSnapshot.applyToAppState(merged, player: player, eqManager: eq);
      if (mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '收到局域网设备无线快照！已智能合并 ${merged.activeFavoritesCount} 首红心、${merged.activePlaylistsCount} 个歌单',
            ),
            backgroundColor: Colors.teal.shade700,
            behavior: SnackBarBehavior.floating,
            margin: mellowDialogSafeMargin(context),
          ),
        );
        setState(() {});
      }
    });
  }

  Future<void> _scanLanDevices() async {
    if (_isScanningLan) return;
    setState(() => _isScanningLan = true);
    try {
      final ip = _lanLocalIp ?? await LanSyncService.getLocalIPv4();
      final subnet = LanSyncService.getSubnetPrefix(ip);
      final list = await _lanService.scanNetwork(subnet, port: _lanLocalPort);
      if (mounted) {
        setState(() {
          _discoveredDevices = list;
          _isScanningLan = false;
        });
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(list.isEmpty
                ? '扫描完成，当前网段暂未发现其他 Mellow/LX 节点'
                : '扫描完成，发现 ${list.length} 台在线协同节点'),
            backgroundColor: list.isNotEmpty ? Colors.teal.shade700 : Colors.blueGrey,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isScanningLan = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('局域网扫描出错: $e'), backgroundColor: Colors.redAccent),
        );
      }
    }
  }

  void _openLanPairingModal() {
    showDialog(
      context: context,
      builder: (ctx) => const LanPairingModal(),
    );
  }

  Future<void> _pushToLanDevice(LanDevice device) async {
    setState(() => _pushingDeviceId = device.id);
    final messenger = ScaffoldMessenger.of(context);
    final safeMargin = mellowDialogSafeMargin(context);
    try {
      final player = context.read<AudioPlayerService>();
      final eq = EqualizerManager.instance;
      final snap = SyncSnapshot.createFromAppState(player: player, eqManager: eq);
      final res = await pushSnapshotToLanDeviceWithPairing(
        context,
        lanService: _lanService,
        device: device,
        snapshot: snap,
      );
      if (!mounted || res.cancelled) return;
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(res.message),
          backgroundColor: res.success ? Colors.teal.shade700 : Colors.redAccent,
          behavior: SnackBarBehavior.floating,
          margin: safeMargin,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _pushingDeviceId = null);
      }
    }
  }

  void _loadConfig() {
    setState(() {
      _config = StorageService.instance.getWebDavConfig();
    });
  }

  Future<void> _openWebDavConfig() async {
    await showDialog(
      context: context,
      builder: (ctx) => WebDavConfigModal(
        initialConfig: _config,
        onSave: (savedCfg) {
          setState(() {
            _config = savedCfg;
            _statusMessage = 'WebDAV 配置已保存';
          });
        },
      ),
    );
  }

  Future<void> _triggerUpload() async {
    if (_config == null || !_config!.isConfigured) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('请先配置 WebDAV 私有云盘服务器参数'),
          behavior: SnackBarBehavior.floating,
          margin: mellowDialogSafeMargin(context),
        ),
      );
      _openWebDavConfig();
      return;
    }

    setState(() {
      _isSyncing = true;
      _statusMessage = '正在执行双向安全同步（拉取合并 -> 上传云端）...';
    });

    final player = context.read<AudioPlayerService>();
    final eq = EqualizerManager.instance;
    final messenger = ScaffoldMessenger.of(context);
    final safeMargin = mellowDialogSafeMargin(context);
    final localSnapshot =
        SyncSnapshot.createFromAppState(player: player, eqManager: eq);

    final service = WebDavSyncService(config: _config!);
    late final WebDavSyncResult result;
    try {
      result = await service.sync(localSnapshot);
    } finally {
      service.dispose();
    }

    if (!mounted) return;

    if (result.isSuccess) {
      final synced = result.snapshot ?? localSnapshot;
      await SyncSnapshot.applyToAppState(
        synced,
        player: player,
        eqManager: eq,
      );
      if (!mounted) return;
      final now = DateTime.now();
      setState(() {
        _isSyncing = false;
        _statusMessage =
            '双向云端同步完成 (${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')})';
      });
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '双向云端同步成功！现保留 ${synced.activeFavoritesCount} 首红心、${synced.activePlaylistsCount} 个歌单',
          ),
          backgroundColor: Colors.teal.shade700,
          behavior: SnackBarBehavior.floating,
          margin: safeMargin,
        ),
      );
    } else {
      setState(() {
        _isSyncing = false;
        _statusMessage = '云端双向同步失败: ${result.error}';
      });
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('云端同步失败: ${result.error}'),
          backgroundColor: Colors.redAccent,
          behavior: SnackBarBehavior.floating,
          margin: safeMargin,
        ),
      );
    }
  }

  Future<void> _triggerForceOverwriteUpload() async {
    if (_config == null || !_config!.isConfigured) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('请先配置 WebDAV 私有云盘服务器参数'),
          behavior: SnackBarBehavior.floating,
          margin: mellowDialogSafeMargin(context),
        ),
      );
      _openWebDavConfig();
      return;
    }

    final confirmed = await MellowConfirmModal.show(
      context,
      title: '危险操作：强制覆盖云端快照？',
      message:
          '该高级动作将跳过云端拉取合并，直接以本机当前数据单向强制覆盖 WebDAV 云端备份文件。若其他设备已向云端备份了新红心或歌单，将被直接覆写。是否继续？',
      confirmLabel: '确认强制覆盖',
      icon: Icons.warning_amber_rounded,
      isDanger: true,
    );
    if (!confirmed || !mounted) return;

    setState(() {
      _isSyncing = true;
      _statusMessage = '正在以本地快照单向强制覆盖云端...';
    });

    final player = context.read<AudioPlayerService>();
    final eq = EqualizerManager.instance;
    final messenger = ScaffoldMessenger.of(context);
    final safeMargin = mellowDialogSafeMargin(context);
    final snapshot =
        SyncSnapshot.createFromAppState(player: player, eqManager: eq);

    final result =
        await WebDavSyncService.uploadSnapshotDirect(_config!, snapshot);

    if (!mounted) return;
    setState(() => _isSyncing = false);

    if (result.isSuccess) {
      final now = DateTime.now();
      setState(() {
        _statusMessage =
            '云端强制覆盖完成 (${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')})';
      });
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '已强制覆盖云端备份！(${snapshot.activeFavoritesCount} 首红心、${snapshot.activePlaylistsCount} 个歌单)',
          ),
          backgroundColor: Colors.teal.shade700,
          behavior: SnackBarBehavior.floating,
          margin: safeMargin,
        ),
      );
    } else {
      setState(() {
        _statusMessage = '云端覆盖失败: ${result.error}';
      });
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(
        SnackBar(
          content: Text('覆盖失败: ${result.error}'),
          backgroundColor: Colors.redAccent,
          behavior: SnackBarBehavior.floating,
          margin: safeMargin,
        ),
      );
    }
  }

  Future<void> _triggerRestore() async {
    if (_config == null || !_config!.isConfigured) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先配置 WebDAV 私有云盘服务器参数')),
      );
      _openWebDavConfig();
      return;
    }

    setState(() {
      _isSyncing = true;
      _statusMessage = '正在连接云端拉取备份数据...';
    });

    final result = await WebDavSyncService.downloadSnapshotDirect(_config!);

    if (!mounted) return;

    if (!result.isSuccess || result.data == null) {
      setState(() {
        _isSyncing = false;
        _statusMessage = '云端拉取失败: ${result.error ?? '未在云盘找到备份快照'}';
      });
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('拉取失败: ${result.error ?? '云端尚未存在备份快照'}'),
          backgroundColor: Colors.redAccent,
        ),
      );
      return;
    }

    final remoteSnapshot = result.data!;
    final player = context.read<AudioPlayerService>();
    final eq = EqualizerManager.instance;
    final localSnapshot = SyncSnapshot.createFromAppState(player: player, eqManager: eq);

    final mergedSnapshot = localSnapshot.merge(remoteSnapshot);
    await SyncSnapshot.applyToAppState(mergedSnapshot, player: player, eqManager: eq);

    final now = DateTime.now();
    if (!mounted) return;
    setState(() {
      _isSyncing = false;
      _statusMessage = '云端恢复并合并成功 (${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')})';
    });

    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '云端数据恢复完成！现保留 ${mergedSnapshot.activeFavoritesCount} 首红心收藏、${mergedSnapshot.activePlaylistsCount} 个歌单及 10 频段 EQ 设置',
        ),
        backgroundColor: Colors.teal.shade700,
        behavior: SnackBarBehavior.floating,
        margin: mellowDialogSafeMargin(context),
      ),
    );
  }

  void _openExportModal() {
    showDialog(
      context: context,
      builder: (ctx) => const ExportSnapshotModal(),
    );
  }

  void _openImportModal() {
    showDialog(
      context: context,
      builder: (ctx) => const ImportSnapshotModal(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isWebDavConfigured = _config?.isConfigured ?? false;

    return CustomScrollView(
      physics: const BouncingScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(32, 24, 32, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                LayoutBuilder(
                  builder: (context, constraints) {
                    final isCompact = constraints.maxWidth < 760;
                    final titleWidget = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('多端协同与云端同步中心', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                        const SizedBox(height: 4),
                        Text('支持 WebDAV 私有云盘实时双向热备，与免网络环境全量 JSON 快照流转', style: TextStyle(fontSize: 13, color: theme.textMuted)),
                      ],
                    );
                    final actionsWidget = Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        SoftButton(
                          label: '离线快照迁移',
                          icon: Icons.swap_horiz_rounded,
                          onTap: _openExportModal,
                        ),
                        SoftButton(
                          label: _isSyncing ? '同步传输中...' : '立即云端备份',
                          icon: Icons.cloud_upload_rounded,
                          isActive: true,
                          isPill: true,
                          onTap: _isSyncing ? null : _triggerUpload,
                        ),
                      ],
                    );

                    if (isCompact) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          titleWidget,
                          const SizedBox(height: 14),
                          actionsWidget,
                        ],
                      );
                    }

                    return Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(child: titleWidget),
                        const SizedBox(width: 16),
                        actionsWidget,
                      ],
                    );
                  },
                ),
                const SizedBox(height: 24),

                // 数据健康度指标卡（局部 Selector 仅订阅 3 个统计值）
                Selector<AudioPlayerService, ({int favCount, int playlistCount, int historyCount})>(
                  selector: (_, p) => (
                    favCount: p.favoriteTracks.length,
                    playlistCount: p.importedPlaylists.length,
                    historyCount: p.playHistory.length,
                  ),
                  builder: (context, counts, _) {
                    return Row(
                      children: [
                        Expanded(
                          child: SoftCard(
                            padding: const EdgeInsets.all(20),
                            borderRadius: MellowRadii.borderR20,
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: Colors.pink.withValues(alpha: 0.15),
                                    borderRadius: MellowRadii.borderR12,
                                  ),
                                  child: const Icon(Icons.favorite_rounded, color: Colors.pink, size: 26),
                                ),
                                const SizedBox(width: 14),
                                Flexible(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text('${counts.favCount} 首', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                      Text('本地红心收藏', style: TextStyle(fontSize: 12, color: theme.textMuted), overflow: TextOverflow.ellipsis),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: SoftCard(
                            padding: const EdgeInsets.all(20),
                            borderRadius: MellowRadii.borderR20,
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: theme.accentColor.withValues(alpha: 0.15),
                                    borderRadius: MellowRadii.borderR12,
                                  ),
                                  child: Icon(Icons.queue_music_rounded, color: theme.accentColor, size: 26),
                                ),
                                const SizedBox(width: 14),
                                Flexible(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text('${counts.playlistCount} 个', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                      Text('自建与导入歌单', style: TextStyle(fontSize: 12, color: theme.textMuted), overflow: TextOverflow.ellipsis),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: SoftCard(
                            padding: const EdgeInsets.all(20),
                            borderRadius: MellowRadii.borderR20,
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: Colors.amber.withValues(alpha: 0.15),
                                    borderRadius: MellowRadii.borderR12,
                                  ),
                                  child: const Icon(Icons.history_rounded, color: Colors.amber, size: 26),
                                ),
                                const SizedBox(width: 14),
                                Flexible(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text('${counts.historyCount} 条', style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                      Text('播放足迹历史', style: TextStyle(fontSize: 12, color: theme.textMuted), overflow: TextOverflow.ellipsis),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 24),

                // 模块 1: WebDAV 云端备份与还原
                SoftCard(
                  padding: const EdgeInsets.all(24),
                  borderRadius: MellowRadii.borderR24,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final isCompact = constraints.maxWidth < 840;
                          final leftWidget = Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: theme.accentColor.withValues(alpha: 0.15),
                                  borderRadius: MellowRadii.borderR12,
                                ),
                                child: Icon(Icons.cloud_sync_rounded, color: theme.accentColor, size: 24),
                              ),
                              const SizedBox(width: 12),
                              Flexible(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('WebDAV 私有云盘热备', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                    Text('兼容标准 WebDAV 协议（坚果云、Nextcloud、群晖 NAS、Alist 等）', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                                  ],
                                ),
                              ),
                            ],
                          );

                          final rightWidget = Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                decoration: BoxDecoration(
                                  color: isWebDavConfigured ? Colors.green.withValues(alpha: 0.15) : Colors.grey.withValues(alpha: 0.15),
                                  borderRadius: MellowRadii.borderPill,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      isWebDavConfigured ? Icons.check_circle_rounded : Icons.info_outline_rounded,
                                      size: 14,
                                      color: isWebDavConfigured ? Colors.green : Colors.grey,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      isWebDavConfigured ? '已配置就绪' : '待配置',
                                      style: TextStyle(
                                        color: isWebDavConfigured ? Colors.green : Colors.grey,
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              SoftButton(
                                label: '配置服务器',
                                icon: Icons.tune_rounded,
                                onTap: _openWebDavConfig,
                              ),
                            ],
                          );

                          if (isCompact) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                leftWidget,
                                const SizedBox(height: 12),
                                rightWidget,
                              ],
                            );
                          }

                          return Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(child: leftWidget),
                              const SizedBox(width: 16),
                              rightWidget,
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: 20),
                      RecessedWell(
                        padding: const EdgeInsets.all(16),
                        borderRadius: MellowRadii.borderR16,
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text('云端端点: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                                      Flexible(
                                        child: Text(
                                          isWebDavConfigured ? _config!.serverUrl : '未设置云端服务器端点',
                                          style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textPrimary),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Wrap(
                                    spacing: 16,
                                    runSpacing: 4,
                                    children: [
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text('绑定账号: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                                          Text(
                                            isWebDavConfigured ? _config!.username : '未绑定',
                                            style: TextStyle(fontSize: 12.5, color: theme.textSecondary),
                                          ),
                                        ],
                                      ),
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text('当前状态: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                                          Text(
                                            _statusMessage,
                                            style: TextStyle(fontSize: 12.5, color: theme.accentColor, fontWeight: FontWeight.w600),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 16),
                            Wrap(
                              spacing: 10,
                              runSpacing: 8,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                SoftButton(
                                  label: '从云端恢复',
                                  icon: Icons.cloud_download_rounded,
                                  isPill: true,
                                  onTap: _isSyncing ? null : _triggerRestore,
                                ),
                                SoftButton(
                                  label: '强制覆盖云端',
                                  icon: Icons.upload_file_rounded,
                                  tooltip: '高级操作：跳过合并，直接以本地数据单向覆盖云端快照',
                                  isPill: true,
                                  onTap: _isSyncing ? null : _triggerForceOverwriteUpload,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),

                // 模块 2: 离线快照迁移与灾备
                SoftCard(
                  padding: const EdgeInsets.all(24),
                  borderRadius: MellowRadii.borderR24,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final isCompact = constraints.maxWidth < 840;
                      final leftWidget = Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.amber.withValues(alpha: 0.15),
                              borderRadius: MellowRadii.borderR12,
                            ),
                            child: const Icon(Icons.file_copy_rounded, color: Colors.amber, size: 24),
                          ),
                          const SizedBox(width: 12),
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('离线快照迁移与灾备（无网络环境）', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                Text('将收藏、自建歌单、历史足迹及 10 频段 EQ 导为 JSON 纯文本，秒级还原与合并', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                              ],
                            ),
                          ),
                        ],
                      );

                      final rightWidget = Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          SoftButton(
                            label: '导出快照 JSON',
                            icon: Icons.file_upload_outlined,
                            onTap: _openExportModal,
                          ),
                          SoftButton(
                            label: '导入快照合并',
                            icon: Icons.file_download_outlined,
                            onTap: _openImportModal,
                          ),
                        ],
                      );

                      if (isCompact) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            leftWidget,
                            const SizedBox(height: 12),
                            rightWidget,
                          ],
                        );
                      }

                      return Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(child: leftWidget),
                          const SizedBox(width: 16),
                          rightWidget,
                        ],
                      );
                    },
                  ),
                ),
                const SizedBox(height: 24),

                // 模块 3: 局域网近场协同流转
                SoftCard(
                  padding: const EdgeInsets.all(24),
                  borderRadius: MellowRadii.borderR24,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final isCompact = constraints.maxWidth < 1020;
                          final titleWidget = Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: Colors.indigoAccent.withValues(alpha: 0.15),
                                  borderRadius: MellowRadii.borderR12,
                                ),
                                child: const Icon(Icons.hub_rounded, color: Colors.indigoAccent, size: 24),
                              ),
                              const SizedBox(width: 12),
                              Flexible(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('局域网近场设备协同 (LAN P2P)', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: theme.textPrimary)),
                                    Text('同一 Wi-Fi 局域网下免公网服务器，自动发现与双向近场快传', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                                  ],
                                ),
                              ),
                            ],
                          );

                          final actionsWidget = Wrap(
                            spacing: 10,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                decoration: BoxDecoration(
                                  color: Colors.teal.withValues(alpha: 0.15),
                                  borderRadius: MellowRadii.borderPill,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.wifi_tethering_rounded, size: 14, color: Colors.teal),
                                    const SizedBox(width: 5),
                                    Text(
                                      '本机 · ${_lanService.localOsName} (${_lanService.localDeviceTypeName}) : ${_lanLocalIp ?? '127.0.0.1'}:$_lanLocalPort',
                                      style: const TextStyle(color: Colors.teal, fontSize: 11.5, fontWeight: FontWeight.bold),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                              SoftButton(
                                label: '配对码与手动直连',
                                icon: Icons.qr_code_rounded,
                                onTap: _openLanPairingModal,
                              ),
                              SoftButton(
                                label: _isScanningLan ? '正在雷达扫描...' : '扫描局域网节点',
                                icon: Icons.radar_rounded,
                                isActive: true,
                                isPill: true,
                                onTap: _isScanningLan ? null : _scanLanDevices,
                              ),
                            ],
                          );

                          if (isCompact) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                titleWidget,
                                const SizedBox(height: 14),
                                actionsWidget,
                              ],
                            );
                          }

                          return Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(child: titleWidget),
                              const SizedBox(width: 16),
                              actionsWidget,
                            ],
                          );
                        },
                      ),
                      const SizedBox(height: 20),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            '在线协同节点 (${_discoveredDevices.length})',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: theme.textPrimary),
                          ),
                          if (_lanService.serverAuthKey.isNotEmpty)
                            Text(
                              '本机配对密钥: ${_lanService.serverAuthKey}',
                              style: TextStyle(fontSize: 11.5, color: theme.textMuted, fontFamily: 'monospace'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),

                      if (_discoveredDevices.isEmpty)
                        RecessedWell(
                          padding: const EdgeInsets.all(20),
                          borderRadius: MellowRadii.borderR16,
                          child: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: theme.accentColor.withValues(alpha: 0.12),
                                  borderRadius: MellowRadii.borderR12,
                                ),
                                child: Icon(Icons.wifi_find_rounded, color: theme.accentColor, size: 28),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '近场广播监听已启动，等待同网段设备连接',
                                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: theme.textPrimary),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '当前节点开放局域网 P2P 快照协议通道（${_lanLocalIp ?? '127.0.0.1'}:$_lanLocalPort）。点击右上角「扫描局域网节点」雷达探测，或使用「配对码与手动直连」扫码投送。',
                                      style: TextStyle(fontSize: 12, color: theme.textMuted, height: 1.4),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        )
                      else
                        Column(
                          children: [
                            for (final dev in _discoveredDevices)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: SoftCard(
                                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                                  borderRadius: MellowRadii.borderR16,
                                  child: Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.all(10),
                                        decoration: BoxDecoration(
                                          color: dev.osBrandColor.withValues(alpha: 0.14),
                                          borderRadius: MellowRadii.borderR12,
                                        ),
                                        child: Icon(
                                          dev.deviceIcon,
                                          color: dev.osBrandColor,
                                          size: 26,
                                        ),
                                      ),
                                      const SizedBox(width: 14),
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
                                                  dev.name,
                                                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5, color: theme.textPrimary),
                                                ),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: dev.osBrandColor.withValues(alpha: 0.16),
                                                    borderRadius: MellowRadii.borderPill,
                                                    border: Border.all(
                                                      color: dev.osBrandColor.withValues(alpha: 0.35),
                                                      width: 0.6,
                                                    ),
                                                  ),
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        dev.displayOsName == 'Windows'
                                                            ? Icons.window_rounded
                                                            : (dev.displayOsName == 'macOS'
                                                                ? Icons.apple_rounded
                                                                : (dev.displayOsName == 'Android'
                                                                    ? Icons.android_rounded
                                                                    : Icons.devices_rounded)),
                                                        size: 11,
                                                        color: dev.osBrandColor,
                                                      ),
                                                      const SizedBox(width: 3.5),
                                                      Text(
                                                        dev.displayOsName,
                                                        style: TextStyle(
                                                          fontSize: 10.5,
                                                          fontWeight: FontWeight.bold,
                                                          color: dev.osBrandColor,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: theme.canvasColor,
                                                    borderRadius: MellowRadii.borderPill,
                                                    border: Border.all(
                                                      color: theme.isDarkMode ? Colors.white.withValues(alpha: 0.08) : Colors.black.withValues(alpha: 0.06),
                                                      width: 0.5,
                                                    ),
                                                  ),
                                                  child: Text(
                                                    dev.displayDeviceTypeName,
                                                    style: TextStyle(fontSize: 10, color: theme.textMuted),
                                                  ),
                                                ),
                                                Container(
                                                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                                                  decoration: BoxDecoration(
                                                    color: theme.canvasColor,
                                                    borderRadius: MellowRadii.borderPill,
                                                  ),
                                                  child: Text(
                                                    'v${dev.version}',
                                                    style: TextStyle(fontSize: 10, color: theme.textMuted.withValues(alpha: 0.8)),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 5),
                                            Text(
                                              '端点: ${dev.ip}:${dev.port} · 节点ID: ${dev.id}',
                                              style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      SoftButton(
                                        label: _pushingDeviceId == dev.id ? '正在投送...' : '无线投送曲库',
                                        icon: Icons.send_rounded,
                                        isActive: true,
                                        isPill: true,
                                        onTap: _pushingDeviceId != null ? null : () => _pushToLanDevice(dev),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 128),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
