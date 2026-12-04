import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import 'modal_shell.dart';

/// 8. WebDAV 云端服务器配置对话框 (WebDavConfigModal)
class WebDavConfigModal extends StatefulWidget {
  final Function(WebDavConfig savedConfig)? onSave;
  final VoidCallback? onSaved;
  final WebDavConfig? initialConfig;

  const WebDavConfigModal({
    super.key,
    this.onSave,
    this.onSaved,
    this.initialConfig,
  });

  @override
  State<WebDavConfigModal> createState() => _WebDavConfigModalState();
}

class _WebDavConfigModalState extends State<WebDavConfigModal> {
  late final TextEditingController _serverCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _passCtrl;
  late final TextEditingController _dirCtrl;
  final FocusNode _serverFocus = FocusNode();
  final FocusNode _userFocus = FocusNode();
  final FocusNode _passFocus = FocusNode();
  final FocusNode _dirFocus = FocusNode();
  bool _isTesting = false;
  String? _testMessage;
  bool? _testSuccess;
  bool _obscurePassword = true;

  @override
  void initState() {
    super.initState();
    final saved = widget.initialConfig ?? StorageService.instance.getWebDavConfig();
    _serverCtrl = TextEditingController(text: saved?.serverUrl ?? 'https://dav.jianguoyun.com/dav/');
    _userCtrl = TextEditingController(text: saved?.username ?? '');
    _passCtrl = TextEditingController(text: saved?.password ?? '');
    _dirCtrl = TextEditingController(text: saved?.remoteDirectory ?? '/mellow_music/');
  }

  @override
  void dispose() {
    _serverCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    _dirCtrl.dispose();
    _serverFocus.dispose();
    _userFocus.dispose();
    _passFocus.dispose();
    _dirFocus.dispose();
    super.dispose();
  }

  WebDavConfig _buildConfig() {
    return WebDavConfig(
      serverUrl: _serverCtrl.text.trim(),
      username: _userCtrl.text.trim(),
      password: _passCtrl.text.trim(),
      remoteDirectory: _dirCtrl.text.trim().isEmpty ? '/mellow_music/' : _dirCtrl.text.trim(),
    );
  }

  Future<void> _testConnection() async {
    final config = _buildConfig();
    if (config.serverUrl.isEmpty || config.username.isEmpty || config.password.isEmpty) {
      setState(() {
        _testSuccess = false;
        _testMessage = '请完整填写服务器地址、账号和密码/授权码';
      });
      return;
    }

    setState(() {
      _isTesting = true;
      _testMessage = '正在测试连接与鉴权...';
      _testSuccess = null;
    });

    final service = WebDavSyncService(config: config);
    try {
      final ok = await service.testConnection();
      if (!mounted) return;

      setState(() {
        _isTesting = false;
        _testSuccess = ok;
        _testMessage = ok
            ? 'WebDAV 服务器连接成功，授权有效！'
            : (service.errorMessage ?? '连接失败，请检查地址或密码');
      });
    } finally {
      service.dispose();
    }
  }

  Future<void> _saveConfig() async {
    final config = _buildConfig();
    await StorageService.instance.saveWebDavConfig(config);
    widget.onSave?.call(config);
    widget.onSaved?.call();
    if (mounted) {
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('WebDAV 云端服务器配置已保存！')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return MellowResponsiveDialogShell(
      maxWidth: 480,
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: MellowStickyDialogLayout(
        spacing: 16,
        compactSpacing: 10,
        header: MellowDialogHeader(
          icon: Icons.cloud_sync_rounded,
          title: '配置 WebDAV 私有云盘',
          subtitle: '跨设备热备与多端同步',
          theme: theme,
          onClose: () => Navigator.of(context).pop(),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 快捷填充芯片（Wrap 弹性换行防窄屏溢出）
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('推荐服务商: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                GestureDetector(
                  onTap: () {
                    setState(() {
                      _serverCtrl.text = 'https://dav.jianguoyun.com/dav/';
                    });
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: theme.accentColor.withValues(alpha: 0.12),
                      borderRadius: MellowRadii.borderPill,
                    ),
                    child: Text('坚果云 WebDAV', style: TextStyle(fontSize: 11, color: theme.accentColor, fontWeight: FontWeight.bold)),
                  ),
                ),
                GestureDetector(
                  onTap: () {
                    setState(() {
                      _serverCtrl.text = 'https://your-nextcloud.com/remote.php/dav/files/user/';
                    });
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: isDark ? Colors.white10 : Colors.black.withValues(alpha: 0.05),
                      borderRadius: MellowRadii.borderPill,
                    ),
                    child: Text('Nextcloud / 自建', style: TextStyle(fontSize: 11, color: theme.textSecondary)),
                  ),
                ),
              ],
            ),
            SizedBox(height: isKeyboardOpen ? 10 : 14),

            Text('服务器端点 URL', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _serverCtrl,
                focusNode: _serverFocus,
                scrollPadding: const EdgeInsets.only(bottom: 120),
                style: TextStyle(color: theme.textPrimary, fontSize: 13),
                decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: 'https://dav.jianguoyun.com/dav/'),
              ),
            ),
            const SizedBox(height: 10),

            Text('账号 / 邮箱', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _userCtrl,
                focusNode: _userFocus,
                scrollPadding: const EdgeInsets.only(bottom: 120),
                style: TextStyle(color: theme.textPrimary, fontSize: 13),
                decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: 'username@example.com'),
              ),
            ),
            const SizedBox(height: 10),

            Text('应用密码 / Token', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _passCtrl,
                      focusNode: _passFocus,
                      obscureText: _obscurePassword,
                      scrollPadding: const EdgeInsets.only(bottom: 120),
                      style: TextStyle(color: theme.textPrimary, fontSize: 13),
                      decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: '第三方应用授权密码'),
                    ),
                  ),
                  IconButton(
                    icon: Icon(_obscurePassword ? Icons.visibility_off_rounded : Icons.visibility_rounded, size: 18, color: theme.textMuted),
                    onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),

            Text('备份子目录 (选填)', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _dirCtrl,
                focusNode: _dirFocus,
                scrollPadding: const EdgeInsets.only(bottom: 120),
                style: TextStyle(color: theme.textPrimary, fontSize: 13),
                decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: '/mellow_music/'),
              ),
            ),

            if (_testMessage != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: (_testSuccess == true
                          ? const Color(0xFF10B981)
                          : (_testSuccess == false ? const Color(0xFFEF4444) : theme.accentColor))
                      .withValues(alpha: 0.12),
                  borderRadius: MellowRadii.borderR8,
                ),
                child: Row(
                  children: [
                    if (_isTesting)
                      SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor))
                    else
                      Icon(
                        _testSuccess == true ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                        size: 16,
                        color: _testSuccess == true ? const Color(0xFF10B981) : const Color(0xFFEF4444),
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _testMessage!,
                        style: TextStyle(
                          fontSize: 12,
                          color: _testSuccess == true
                              ? const Color(0xFF10B981)
                              : (_testSuccess == false ? const Color(0xFFEF4444) : theme.accentColor),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        footer: SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 8,
            children: [
              SoftButton(
                label: _isTesting ? '正在测试...' : '测试连接',
                icon: Icons.network_check_rounded,
                onTap: _isTesting ? null : _testConnection,
              ),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  SoftButton(
                    label: '取消',
                    onTap: () => Navigator.of(context).pop(),
                  ),
                  SoftButton(
                    label: '保存配置',
                    icon: Icons.save_rounded,
                    isActive: true,
                    onTap: _saveConfig,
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

/// 9. 离线快照导出对话框 (ExportSnapshotModal)
class ExportSnapshotModal extends StatefulWidget {
  const ExportSnapshotModal({super.key});

  @override
  State<ExportSnapshotModal> createState() => _ExportSnapshotModalState();
}

class _ExportSnapshotModalState extends State<ExportSnapshotModal> {
  final ScrollController _scrollController = ScrollController();
  late final SyncSnapshot _snapshot;
  late final String _jsonStr;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      final player = context.read<AudioPlayerService>();
      final eq = context.read<EqualizerManager?>() ?? EqualizerManager.instance;
      _snapshot = SyncSnapshot.createFromAppState(player: player, eqManager: eq);
      _jsonStr = const JsonEncoder.withIndent('  ').convert(_snapshot.toJson());
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final screenH = MediaQuery.sizeOf(context).height;

    return MellowResponsiveDialogShell(
      maxWidth: 520,
      maxHeight: math.min(560, screenH * 0.86),
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MellowDialogHeader(
            icon: Icons.file_upload_outlined,
            title: '导出离线曲库快照',
            subtitle: '跨设备冷备份与零网络迁移',
            theme: theme,
            onClose: () => Navigator.of(context).pop(),
          ),
          const SizedBox(height: 16),

          // 数据摘要胶囊（Wrap 防窄屏溢出）
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _buildSummaryBadge('收藏 ${_snapshot.activeFavoritesCount} 首', theme),
              _buildSummaryBadge('歌单 ${_snapshot.activePlaylistsCount} 个', theme),
              _buildSummaryBadge('足迹 ${_snapshot.history.length} 条', theme),
              _buildSummaryBadge('EQ ${_snapshot.equalizer.presetName}', theme),
            ],
          ),
          const SizedBox(height: 14),

          Expanded(
            child: RecessedWell(
              padding: const EdgeInsets.all(12),
              borderRadius: MellowRadii.borderR12,
              child: SingleChildScrollView(
                controller: _scrollController,
                child: SelectableText(
                  _jsonStr,
                  style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: theme.textSecondary),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),

          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                SoftButton(
                  label: '关闭',
                  onTap: () => Navigator.of(context).pop(),
                ),
                SoftButton(
                  label: '一键复制快照 JSON',
                  icon: Icons.copy_rounded,
                  isActive: true,
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: _jsonStr));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('曲库快照 JSON 已复制到剪贴板！可发送至新设备直接导入。')),
                      );
                    }
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryBadge(String label, ThemeProvider theme) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.accentColor.withValues(alpha: 0.12),
        borderRadius: MellowRadii.borderPill,
      ),
      child: Text(label, style: TextStyle(fontSize: 11, color: theme.accentColor, fontWeight: FontWeight.bold)),
    );
  }
}

/// 10. 离线快照导入对话框 (ImportSnapshotModal)
class ImportSnapshotModal extends StatefulWidget {
  final VoidCallback? onImported;
  const ImportSnapshotModal({super.key, this.onImported});

  @override
  State<ImportSnapshotModal> createState() => _ImportSnapshotModalState();
}

class _ImportSnapshotModalState extends State<ImportSnapshotModal> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  bool _isLoading = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _handleImport() async {
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() => _error = '请粘贴有效的快照 JSON 内容');
      return;
    }

    setState(() {
      _isLoading = true;
      _error = null;
    });

    try {
      final snapshot = SyncSnapshot.fromRawJson(text);
      final player = context.read<AudioPlayerService>();
      final eq = context.read<EqualizerManager?>() ?? EqualizerManager.instance;

      final localSnapshot = SyncSnapshot.createFromAppState(player: player, eqManager: eq);
      final merged = localSnapshot.merge(snapshot);

      await SyncSnapshot.applyToAppState(merged, player: player, eqManager: eq);

      widget.onImported?.call();
      if (mounted) {
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('成功合并导入 ${snapshot.activeFavoritesCount} 首收藏、${snapshot.activePlaylistsCount} 个歌单！'),
            behavior: SnackBarBehavior.floating,
            margin: mellowDialogSafeMargin(context),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error = '快照解析失败，请确保格式正确: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final screenH = MediaQuery.sizeOf(context).height;
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final gap = isKeyboardOpen ? 8.0 : 12.0;

    return MellowResponsiveDialogShell(
      maxWidth: 480,
      maxHeight: math.min(520, screenH * 0.86),
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MellowDialogHeader(
            icon: Icons.file_download_outlined,
            title: '导入离线曲库快照',
            subtitle: '智能时间戳冲突合并 (LWW)',
            theme: theme,
            onClose: () => Navigator.of(context).pop(),
          ),
          SizedBox(height: gap),

          Text('请在下方粘贴导出的快照 JSON 数据：', style: TextStyle(fontSize: 12.5, color: theme.textSecondary)),
          SizedBox(height: isKeyboardOpen ? 6.0 : 8.0),

          Expanded(
            child: RecessedWell(
              padding: const EdgeInsets.all(12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _ctrl,
                focusNode: _focusNode,
                maxLines: null,
                expands: true,
                style: TextStyle(fontFamily: 'monospace', fontSize: 12, color: theme.textPrimary),
                decoration: const InputDecoration(
                  border: InputBorder.none,
                  hintText: '{\n  "version": "1.0.0",\n  "favorites": [...]\n}',
                ),
              ),
            ),
          ),
          SizedBox(height: gap),

          if (_error != null) ...[
            Text(_error!, style: const TextStyle(color: Color(0xFFEF4444), fontSize: 12)),
            const SizedBox(height: 10),
          ],

          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 8,
              children: [
                SoftButton(
                  label: '从剪贴板粘贴',
                  icon: Icons.paste_rounded,
                  onTap: () async {
                    final data = await Clipboard.getData('text/plain');
                    if (!mounted) return;
                    if (data?.text != null) {
                      setState(() => _ctrl.text = data!.text!);
                    }
                  },
                ),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    SoftButton(
                      label: '取消',
                      onTap: () => Navigator.of(context).pop(),
                    ),
                    SoftButton(
                      label: _isLoading ? '解析中...' : '解析并合并',
                      icon: Icons.merge_type_rounded,
                      isActive: true,
                      onTap: _isLoading ? null : _handleImport,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 11. 局域网近场直连配对与投送对话框 (LanPairingModal)
class LanPairingModal extends StatefulWidget {
  const LanPairingModal({super.key});

  @override
  State<LanPairingModal> createState() => _LanPairingModalState();
}

class _LanPairingModalState extends State<LanPairingModal> {
  final LanSyncService _lanService = LanSyncService.instance;
  late final TextEditingController _targetIpCtrl;
  late final TextEditingController _targetPortCtrl;
  late final TextEditingController _targetKeyCtrl;
  final FocusNode _ipFocus = FocusNode();
  final FocusNode _portFocus = FocusNode();
  final FocusNode _keyFocus = FocusNode();
  final ScrollController _deviceScrollCtrl = ScrollController();

  bool _isPushing = false;
  String? _statusMessage;
  bool? _pushSuccess;
  bool _isScanning = false;
  List<LanDevice> _discoveredDevices = [];
  String? _pushingDeviceId;

  @override
  void initState() {
    super.initState();
    _targetIpCtrl = TextEditingController();
    _targetPortCtrl = TextEditingController(text: '23332');
    _targetKeyCtrl = TextEditingController();
    _initLan();
  }

  @override
  void dispose() {
    _targetIpCtrl.dispose();
    _targetPortCtrl.dispose();
    _targetKeyCtrl.dispose();
    _ipFocus.dispose();
    _portFocus.dispose();
    _keyFocus.dispose();
    _deviceScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _initLan() async {
    await _lanService.ensureServerRunning();
    if (mounted) {
      setState(() {});
      _scanLanDevices();
    }
  }

  Future<void> _scanLanDevices() async {
    if (_isScanning) return;
    setState(() => _isScanning = true);
    try {
      final ip = await LanSyncService.getLocalIPv4();
      final subnet = LanSyncService.getSubnetPrefix(ip);
      final list = await _lanService.scanNetwork(subnet, port: _lanService.serverPort);
      if (mounted) {
        setState(() {
          _discoveredDevices = list;
          _isScanning = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isScanning = false);
    }
  }

  Future<void> _pushToDevice(LanDevice device) async {
    setState(() => _pushingDeviceId = device.id);
    final messenger = ScaffoldMessenger.of(context);
    final safeMargin = mellowDialogSafeMargin(context);
    try {
      final player = context.read<AudioPlayerService>();
      final eq = EqualizerManager.instance;
      final snap = SyncSnapshot.createFromAppState(player: player, eqManager: eq);
      final manualKey = _targetKeyCtrl.text.trim();
      final res = await pushSnapshotToLanDeviceWithPairing(
        context,
        lanService: _lanService,
        device: device,
        snapshot: snap,
        manualKey: manualKey.isNotEmpty ? manualKey : null,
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
      if (mounted) setState(() => _pushingDeviceId = null);
    }
  }

  Future<void> _handlePush() async {
    final ip = _targetIpCtrl.text.trim();
    if (ip.isEmpty) {
      setState(() {
        _statusMessage = '请输入对端设备的局域网 IP 地址';
        _pushSuccess = false;
      });
      return;
    }
    final port = int.tryParse(_targetPortCtrl.text.trim()) ?? 23332;
    final key = _targetKeyCtrl.text.trim();

    setState(() {
      _isPushing = true;
      _statusMessage = '正在向 $ip:$port 发送曲库数据快照...';
      _pushSuccess = null;
    });

    final player = context.read<AudioPlayerService>();
    final eq = EqualizerManager.instance;
    final snapshot = SyncSnapshot.createFromAppState(player: player, eqManager: eq);

    final ok = await _lanService.pushToTarget(
      ip,
      snapshot,
      port: port,
      authKey: key.isNotEmpty ? key : null,
    );

    bool isAuthRejected = false;
    if (!ok) {
      final online = await _lanService.client.pingDevice(ip, port: port);
      if (online != null) {
        isAuthRejected = true;
      }
    }

    if (!mounted) return;
    setState(() {
      _isPushing = false;
      _pushSuccess = ok;
      _statusMessage = ok
          ? '成功将曲库快照推送到 $ip:$port！'
          : (isAuthRejected
              ? '配对密钥校验失败 (HTTP 401)，请核对目标设备的 8 位配对码'
              : '投送失败，请检查对端 IP 是否正确且已打开 Mellow Music 同步服务');
    });

    if (ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已成功向 $ip:$port 投送 ${snapshot.activeFavoritesCount} 首红心、${snapshot.activePlaylistsCount} 个歌单！',
          ),
          backgroundColor: Colors.teal.shade700,
          behavior: SnackBarBehavior.floating,
          margin: mellowDialogSafeMargin(context),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final localIp = _lanService.currentLocalIp;
    final port = _lanService.serverPort;
    final authKey = _lanService.serverAuthKey;
    final pairingUri = _lanService.generatePairingUri(localIp);
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return MellowResponsiveDialogShell(
      maxWidth: 520,
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: MellowStickyDialogLayout(
        spacing: 16,
        compactSpacing: 10,
        header: MellowDialogHeader(
          icon: Icons.hub_rounded,
          iconColor: Colors.indigoAccent,
          title: '局域网近场直连配对',
          subtitle: '同 Wi-Fi 局域网下秒级 P2P 快照投送与歌单漫游',
          theme: theme,
          onClose: () => Navigator.of(context).pop(),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 本机服务卡片
            Text('本机节点信息', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 8),
            RecessedWell(
              padding: const EdgeInsets.all(14),
              borderRadius: MellowRadii.borderR16,
              child: Column(
                children: [
                  Row(
                    children: [
                      Text('本机地址: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                      Expanded(
                        child: SelectableText(
                          '$localIp:$port',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: theme.textPrimary),
                        ),
                      ),
                      InkWell(
                        onTap: () {
                          Clipboard.setData(ClipboardData(text: '$localIp:$port'));
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制本机地址')));
                        },
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(Icons.copy_rounded, size: 15, color: theme.accentColor),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text('配对密钥: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                              decoration: BoxDecoration(
                                color: theme.accentColor.withValues(alpha: 0.15),
                                borderRadius: MellowRadii.borderPill,
                              ),
                              child: Text(
                                authKey.isNotEmpty ? authKey : '免密',
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: theme.accentColor),
                              ),
                            ),
                          ],
                        ),
                        InkWell(
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: pairingUri));
                            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制 lxsync:// 完整配对协议链接')));
                          },
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.link_rounded, size: 15, color: theme.accentColor),
                              const SizedBox(width: 4),
                              Text('复制配对 URI', style: TextStyle(fontSize: 11.5, color: theme.accentColor, fontWeight: FontWeight.bold)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(height: isKeyboardOpen ? 12 : 16),

            // 局域网在线设备发现
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text(
                    '在线协同设备 (${_discoveredDevices.length})',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                InkWell(
                  onTap: _isScanning ? null : _scanLanDevices,
                  borderRadius: BorderRadius.circular(12),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_isScanning)
                          SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor))
                        else
                          Icon(Icons.radar_rounded, size: 14, color: theme.accentColor),
                        const SizedBox(width: 4),
                        Text(
                          _isScanning ? '正在扫描...' : '雷达扫描',
                          style: TextStyle(fontSize: 11.5, color: theme.accentColor, fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),

            if (_isScanning && _discoveredDevices.isEmpty)
              RecessedWell(
                padding: const EdgeInsets.all(16),
                borderRadius: MellowRadii.borderR16,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor)),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text('正在扫描局域网内的 PC 与手机设备...', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                    ),
                  ],
                ),
              )
            else if (_discoveredDevices.isNotEmpty)
              SizedBox(
                height: math.min(180.0, _discoveredDevices.length * 76.0),
                child: ListView.builder(
                  controller: _deviceScrollCtrl,
                  itemCount: _discoveredDevices.length,
                  itemBuilder: (ctx, idx) {
                    final dev = _discoveredDevices[idx];
                    final isPushingThis = _pushingDeviceId == dev.id;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: SoftCard(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        borderRadius: MellowRadii.borderR12,
                        onTap: () {
                          _targetIpCtrl.text = dev.ip;
                          _targetPortCtrl.text = dev.port.toString();
                          if (dev.authKey != null) _targetKeyCtrl.text = dev.authKey!;
                        },
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: dev.osBrandColor.withValues(alpha: 0.15),
                                borderRadius: MellowRadii.borderR8,
                              ),
                              child: Icon(dev.deviceIcon, color: dev.osBrandColor, size: 20),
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
                                          dev.name,
                                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: theme.textPrimary),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                        decoration: BoxDecoration(
                                          color: dev.osBrandColor.withValues(alpha: 0.12),
                                          borderRadius: MellowRadii.borderPill,
                                        ),
                                        child: Text(
                                          dev.displayOsName,
                                          style: TextStyle(fontSize: 9.5, color: dev.osBrandColor, fontWeight: FontWeight.bold),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${dev.ip}:${dev.port} · ${dev.displayDeviceTypeName}',
                                    style: TextStyle(fontSize: 11, color: theme.textMuted),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            SoftButton(
                              label: isPushingThis ? '投送中' : '一键投送',
                              icon: Icons.send_rounded,
                              iconSize: 14,
                              isActive: true,
                              isPill: true,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              onTap: isPushingThis ? null : () => _pushToDevice(dev),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              )
            else
              RecessedWell(
                padding: const EdgeInsets.all(12),
                borderRadius: MellowRadii.borderR12,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.wifi_find_rounded, size: 16, color: theme.textMuted),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        '暂未扫描到在线设备，可点右上角重新探测或手动直连',
                        style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                      ),
                    ),
                  ],
                ),
              ),
            SizedBox(height: isKeyboardOpen ? 12 : 16),

            // 手动直连投送目标
            Text('向目标设备直连发送曲库快照', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: RecessedWell(
                    height: 40,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    borderRadius: MellowRadii.borderR12,
                    child: TextField(
                      controller: _targetIpCtrl,
                      focusNode: _ipFocus,
                      scrollPadding: const EdgeInsets.only(bottom: 120),
                      style: TextStyle(color: theme.textPrimary, fontSize: 13),
                      decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: '目标设备 IP (如 192.168.1.100)'),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 1,
                  child: RecessedWell(
                    height: 40,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    borderRadius: MellowRadii.borderR12,
                    child: TextField(
                      controller: _targetPortCtrl,
                      focusNode: _portFocus,
                      scrollPadding: const EdgeInsets.only(bottom: 120),
                      style: TextStyle(color: theme.textPrimary, fontSize: 13),
                      decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: '23332'),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            RecessedWell(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _targetKeyCtrl,
                focusNode: _keyFocus,
                scrollPadding: const EdgeInsets.only(bottom: 120),
                style: TextStyle(color: theme.textPrimary, fontSize: 13),
                decoration: const InputDecoration(border: InputBorder.none, isDense: true, hintText: '目标配对密钥 (选填)'),
              ),
            ),

            if (_statusMessage != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _pushSuccess == true
                      ? const Color(0xFF10B981).withValues(alpha: 0.12)
                      : (_pushSuccess == false
                          ? const Color(0xFFEF4444).withValues(alpha: 0.12)
                          : theme.accentColor.withValues(alpha: 0.12)),
                  borderRadius: MellowRadii.borderR12,
                ),
                child: Row(
                  children: [
                    if (_isPushing)
                      SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor))
                    else
                      Icon(
                        _pushSuccess == true ? Icons.check_circle_rounded : Icons.info_outline_rounded,
                        size: 16,
                        color: _pushSuccess == true ? const Color(0xFF10B981) : const Color(0xFFEF4444),
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _statusMessage!,
                        style: TextStyle(
                          fontSize: 12,
                          color: _pushSuccess == true ? const Color(0xFF10B981) : (_pushSuccess == false ? const Color(0xFFEF4444) : theme.accentColor),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        footer: Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              SoftButton(
                label: '关闭',
                onTap: () => Navigator.of(context).pop(),
              ),
              SoftButton(
                label: _isPushing ? '正在投送...' : '立即无线投送',
                icon: Icons.send_rounded,
                isActive: true,
                onTap: _isPushing ? null : _handlePush,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 局域网设备投送配对协同结果
class LanPairedPushOutcome {
  final bool success;
  final bool cancelled;
  final bool isAuthError;
  final String message;

  const LanPairedPushOutcome({
    required this.success,
    this.cancelled = false,
    this.isAuthError = false,
    required this.message,
  });
}

/// 统一局域网设备投送协调器：
/// 1. 优先读取持久化 `StorageService.instance.getPairedDeviceKeys()` 或设备自带 `authKey`；
/// 2. 未配对时自动弹出 8 位配对码输入弹窗校验 `/sync/pair` 并保存密钥后再投送；
/// 3. 对密钥失效或校验失败精准识别并提示 HTTP `401` 错误。
Future<LanPairedPushOutcome> pushSnapshotToLanDeviceWithPairing(
  BuildContext context, {
  required LanSyncService lanService,
  required LanDevice device,
  required SyncSnapshot snapshot,
  String? manualKey,
}) async {
  Map<String, String> persistedKeys = const {};
  try {
    persistedKeys = StorageService.instance.getPairedDeviceKeys();
  } catch (_) {}

  String? effectiveKey = (manualKey != null && manualKey.trim().isNotEmpty)
      ? manualKey.trim()
      : ((device.authKey != null && device.authKey!.trim().isNotEmpty)
          ? device.authKey!.trim()
          : persistedKeys[device.id]);

  if (effectiveKey == null || effectiveKey.isEmpty) {
    final pairedKey = await showDialog<String>(
      context: context,
      builder: (_) => LanPairCodePromptModal(
        device: device,
        lanService: lanService,
      ),
    );
    if (pairedKey == null || pairedKey.trim().isEmpty) {
      return const LanPairedPushOutcome(
        success: false,
        cancelled: true,
        message: '已取消配对投送',
      );
    }
    effectiveKey = pairedKey.trim();
  }

  final ok = await lanService.pushToDevice(
    device,
    snapshot,
    authKey: effectiveKey,
  );
  if (ok) {
    return LanPairedPushOutcome(
      success: true,
      message:
          '成功向「${device.name}」(${device.ip}) 投送 ${snapshot.activeFavoritesCount} 首红心、${snapshot.activePlaylistsCount} 个歌单！',
    );
  }

  // 若推送失败，通过握手探针区分设备离线 vs HTTP 401 密钥错误
  final online = await lanService.client.pingDevice(device.ip, port: device.port);
  if (online != null) {
    try {
      await StorageService.instance.removePairedDeviceKey(device.id);
    } catch (_) {}
    return const LanPairedPushOutcome(
      success: false,
      isAuthError: true,
      message: '投送被拒 (HTTP 401)：配对密钥错误或已失效，请重新输入 8 位配对码',
    );
  }

  return const LanPairedPushOutcome(
    success: false,
    message: '投送失败，请确认对端设备处于前台并保持在同一局域网',
  );
}

/// 8 位局域网设备配对码输入与 `/sync/pair` 校验弹窗
class LanPairCodePromptModal extends StatefulWidget {
  final LanDevice device;
  final LanSyncService lanService;

  const LanPairCodePromptModal({
    super.key,
    required this.device,
    required this.lanService,
  });

  @override
  State<LanPairCodePromptModal> createState() => _LanPairCodePromptModalState();
}

class _LanPairCodePromptModalState extends State<LanPairCodePromptModal> {
  final TextEditingController _codeCtrl = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  bool _isVerifying = false;
  String? _errorText;

  @override
  void dispose() {
    _codeCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _verifyAndSubmit() async {
    final code = _codeCtrl.text.trim();
    if (code.length < 4) {
      setState(() => _errorText = '请输入目标设备上显示的 8 位配对密钥');
      return;
    }

    setState(() {
      _isVerifying = true;
      _errorText = null;
    });

    try {
      final paired = await widget.lanService.pairWithDevice(widget.device, code);
      if (!mounted) return;
      if (paired) {
        Navigator.of(context).pop(code);
        return;
      }
      final online = await widget.lanService.client
          .pingDevice(widget.device.ip, port: widget.device.port);
      if (!mounted) return;
      setState(() {
        _isVerifying = false;
        _errorText = online != null
            ? '配对校验失败 (HTTP 401)：8 位配对密钥错误，请核对后重输'
            : '无法连接目标设备，请检查局域网连接与设备同步服务状态';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isVerifying = false;
        _errorText = '配对请求异常: $e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();

    return MellowResponsiveDialogShell(
      maxWidth: 420,
      scrollable: false,
      contentPadding: const EdgeInsets.all(22),
      child: MellowStickyDialogLayout(
        spacing: 14,
        compactSpacing: 10,
        header: MellowDialogHeader(
          icon: Icons.vpn_key_rounded,
          iconColor: Colors.indigoAccent,
          title: '输入设备配对密钥',
          subtitle: '目标节点：${widget.device.name} (${widget.device.ip}:${widget.device.port})',
          theme: theme,
          onClose: () => Navigator.of(context).pop(),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '该设备尚未在本机完成安全配对。请输入目标设备同步中心显示的 8 位配对码，校验通过后将持久保存密钥：',
              style: TextStyle(fontSize: 12.5, color: theme.textSecondary, height: 1.45),
            ),
            const SizedBox(height: 12),
            RecessedWell(
              height: 44,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _codeCtrl,
                focusNode: _focusNode,
                autofocus: true,
                textCapitalization: TextCapitalization.characters,
                scrollPadding: const EdgeInsets.only(bottom: 100),
                style: TextStyle(
                  color: theme.textPrimary,
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  fontFamily: 'monospace',
                  letterSpacing: 1.5,
                ),
                decoration: InputDecoration(
                  border: InputBorder.none,
                  isDense: true,
                  hintText: '输入 8 位配对码 (如 AB12CD34)',
                  hintStyle: TextStyle(
                    fontSize: 12.5,
                    color: theme.textMuted,
                    fontWeight: FontWeight.normal,
                    letterSpacing: 0,
                  ),
                ),
                onSubmitted: (_) => _verifyAndSubmit(),
              ),
            ),
            if (_errorText != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFEF4444).withValues(alpha: 0.12),
                  borderRadius: MellowRadii.borderR8,
                ),
                child: Row(
                  children: [
                    const Icon(Icons.error_outline_rounded, size: 16, color: Color(0xFFEF4444)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _errorText!,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFFEF4444),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        footer: Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              SoftButton(
                label: '取消',
                onTap: _isVerifying ? null : () => Navigator.of(context).pop(),
              ),
              SoftButton(
                label: _isVerifying ? '校验中...' : '配对并投送',
                icon: Icons.verified_user_rounded,
                isActive: true,
                isPill: true,
                onTap: _isVerifying ? null : _verifyAndSubmit,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
