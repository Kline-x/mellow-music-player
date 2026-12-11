import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../core/audio/audio_player_service.dart';
import '../../core/services/remote_api_service.dart';
import '../../design_system/mellow_toast.dart';
import '../../design_system/soft_button.dart';
import '../../design_system/soft_card.dart';
import '../../design_system/theme_provider.dart';
import '../../design_system/tokens.dart';

/// 跨端局域网远程控制 API 设置卡片
///
/// 适配桌面端与移动端宽度，支持：
/// - Web 端沙箱环境友好提示
/// - 服务启停开关与运行状态展示
/// - 局域网 IPv4 地址枚举与一键复制 `http://<ip>:<port>`
/// - 监听端口实时校验与修改重启
/// - 可选访问 Token 鉴权开关、明暗文切换、复制与重置生成
/// - 最近 HTTP 请求调试日志实时预览与清理
class RemoteApiSettingsCard extends StatefulWidget {
  final RemoteApiService? service;
  final bool collapsible;
  final bool initiallyExpanded;

  const RemoteApiSettingsCard({
    super.key,
    this.service,
    this.collapsible = false,
    this.initiallyExpanded = true,
  });

  @override
  State<RemoteApiSettingsCard> createState() => _RemoteApiSettingsCardState();
}

class _RemoteApiSettingsCardState extends State<RemoteApiSettingsCard> {
  late final RemoteApiService _service;
  late final TextEditingController _portController;
  late bool _isExpanded;
  bool _isEditingPort = false;
  bool _isTokenVisible = false;
  late bool _showLogs;
  bool _isBusy = false;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? RemoteApiService.instance;
    _portController = TextEditingController(text: _service.port.toString());
    _isExpanded = !widget.collapsible || widget.initiallyExpanded;
    _showLogs = !widget.collapsible;
    if (!_service.isInitialized) {
      unawaited(_service.init(autoStartIfEnabled: true));
    }
  }

  @override
  void didUpdateWidget(covariant RemoteApiSettingsCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.collapsible && !_isExpanded) {
      _isExpanded = true;
    } else if (oldWidget.collapsible != widget.collapsible ||
        oldWidget.initiallyExpanded != widget.initiallyExpanded) {
      _isExpanded = !widget.collapsible || widget.initiallyExpanded;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    try {
      final player = context.read<AudioPlayerService>();
      _service.attachAudioPlayer(player);
    } on ProviderNotFoundException {
      // 允许在纯独立组件测试中不注入 AudioPlayerService 直接预览设置卡片
    } catch (_) {}
  }

  @override
  void dispose() {
    _portController.dispose();
    super.dispose();
  }

  Future<void> _toggleService(bool value) async {
    if (_isBusy) return;
    setState(() => _isBusy = true);
    try {
      final ok = await _service.setEnabled(value);
      if (!mounted) return;
      if (value && ok) {
        showMellowToast(
          context,
          '局域网控歌 API 已启动（端口 ${_service.boundPort}）',
          icon: Icons.wifi_tethering_rounded,
        );
      } else if (!value) {
        showMellowToast(
          context,
          '局域网控歌 API 已停止',
          icon: Icons.wifi_tethering_off_rounded,
        );
      } else if (_service.lastError != null) {
        showMellowToast(
          context,
          _service.lastError!,
          icon: Icons.error_outline_rounded,
          isError: true,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  Future<void> _savePort() async {
    final parsed = int.tryParse(_portController.text.trim());
    if (parsed == null ||
        parsed < RemoteApiService.minPort ||
        parsed > RemoteApiService.maxPort) {
      showMellowToast(
        context,
        '请输入 ${RemoteApiService.minPort} ~ ${RemoteApiService.maxPort} 之间的有效端口',
        icon: Icons.warning_amber_rounded,
        isError: true,
      );
      return;
    }

    setState(() => _isBusy = true);
    try {
      final ok = await _service.setPort(parsed);
      if (!mounted) return;
      if (ok) {
        setState(() => _isEditingPort = false);
        showMellowToast(
          context,
          '监听端口已更新为 ${_service.port}',
          icon: Icons.check_circle_outline_rounded,
        );
      } else {
        showMellowToast(
          context,
          _service.lastError ?? '修改端口失败',
          icon: Icons.error_outline_rounded,
          isError: true,
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  Future<void> _copyText(String text, String label) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    showMellowToast(
      context,
      '已复制$label：$text',
      icon: Icons.copy_rounded,
    );
  }

  Future<void> _regenerateToken() async {
    final newToken = await _service.regenerateToken();
    if (!mounted) return;
    setState(() => _isTokenVisible = true);
    showMellowToast(
      context,
      '已生成新访问令牌 (${newToken.substring(0, 8)}...)',
      icon: Icons.vpn_key_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;

    return ListenableBuilder(
      listenable: _service,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final isCompact = constraints.maxWidth < 520;
            final isCollapsed = widget.collapsible && !_isExpanded;
            return SoftCard(
              key: const Key('remote_api_settings_card'),
              padding: EdgeInsets.all(isCompact ? 16 : 20),
              child: AnimatedSize(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: isCollapsed
                    ? _buildCollapsedBody(theme, isDark, isCompact)
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _buildHeader(theme, isDark, isCompact),
                          const SizedBox(height: 14),
                          if (!_service.isPlatformSupported)
                            _buildWebUnsupportedBanner(theme, isDark)
                          else ...[
                            _buildServiceToggleRow(theme, isDark),
                            if (_service.lastError != null &&
                                _service.lastError!.isNotEmpty) ...[
                              const SizedBox(height: 12),
                              _buildErrorBanner(theme, _service.lastError!),
                            ],
                            const Divider(height: 24),
                            _buildEndpointsSection(theme, isDark, isCompact),
                            const Divider(height: 24),
                            _buildPortSection(theme, isDark, isCompact),
                            const Divider(height: 24),
                            _buildAuthSection(theme, isDark, isCompact),
                            const Divider(height: 24),
                            _buildLogsSection(theme, isDark, isCompact),
                          ],
                        ],
                      ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildCollapsedBody(
    ThemeProvider theme,
    bool isDark,
    bool isCompact,
  ) {
    final statusBadge = _buildStatusBadge(theme);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: theme.accentColor.withValues(alpha: 0.14),
                borderRadius: MellowRadii.borderR12,
              ),
              child: Icon(
                Icons.hub_rounded,
                size: 18,
                color: theme.accentColor,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '局域网远程控制 API',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: isCompact ? 15 : 16,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
            ),
            const SizedBox(width: 8),
            statusBadge,
            if (_service.isPlatformSupported) ...[
              const SizedBox(width: 8),
              Switch.adaptive(
                key: const Key('remote_api_enable_switch'),
                value: _service.enabled,
                onChanged: _isBusy ? null : _toggleService,
              ),
            ],
          ],
        ),
        const SizedBox(height: 10),
        InkWell(
          key: const Key('remote_api_expand_btn'),
          borderRadius: MellowRadii.borderR12,
          onTap: () => setState(() => _isExpanded = true),
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: MellowColors.recessed(isDark),
              borderRadius: MellowRadii.borderR12,
              border: Border.all(
                color: MellowColors.border(isDark).withValues(alpha: 0.8),
                width: 0.7,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.tune_rounded,
                  size: 15,
                  color: theme.accentColor,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    '展开端口、鉴权与请求日志配置',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: theme.accentColor,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 17,
                  color: theme.accentColor,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildStatusBadge(ThemeProvider theme) {
    final bool running = _service.isRunning;
    final Color badgeColor = !_service.isPlatformSupported
        ? const Color(0xFFF59E0B)
        : (running ? const Color(0xFF10B981) : theme.textMuted);
    final String badgeText = !_service.isPlatformSupported
        ? 'Web 端暂不支持'
        : (running ? '运行中 :${_service.boundPort}' : '未开启');

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: badgeColor.withValues(alpha: 0.14),
        borderRadius: MellowRadii.borderPill,
        border: Border.all(
          color: badgeColor.withValues(alpha: 0.25),
          width: 0.8,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: badgeColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            badgeText,
            style: TextStyle(
              color: badgeColor,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(ThemeProvider theme, bool isDark, bool isCompact) {
    final titleBlock = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 34,
          height: 34,
          decoration: BoxDecoration(
            color: theme.accentColor.withValues(alpha: 0.14),
            borderRadius: MellowRadii.borderR12,
          ),
          child: Icon(
            Icons.hub_rounded,
            size: 18,
            color: theme.accentColor,
          ),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '局域网远程控制 API',
                style: TextStyle(
                  fontSize: isCompact ? 15 : 16,
                  fontWeight: FontWeight.bold,
                  color: theme.textPrimary,
                ),
              ),
              Text(
                '双轨协议 · 语音技能发现与超低延迟控歌',
                style: TextStyle(
                  fontSize: 11.5,
                  color: theme.textMuted,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    final statusBadge = _buildStatusBadge(theme);
    final trailingControls = Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        statusBadge,
        if (widget.collapsible)
          SoftButton(
            key: const Key('remote_api_collapse_btn'),
            label: '收起',
            icon: Icons.keyboard_arrow_up_rounded,
            iconSize: 15,
            isPill: true,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            onTap: () => setState(() => _isExpanded = false),
          ),
      ],
    );

    if (isCompact) {
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          titleBlock,
          trailingControls,
        ],
      );
    }

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(child: titleBlock),
        const SizedBox(width: 12),
        trailingControls,
      ],
    );
  }

  Widget _buildWebUnsupportedBanner(ThemeProvider theme, bool isDark) {
    return Container(
      key: const Key('remote_api_web_notice'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: MellowColors.recessed(isDark),
        borderRadius: MellowRadii.borderR16,
        border: Border.all(
          color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
          width: 0.8,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Icons.info_outline_rounded,
            color: Color(0xFFF59E0B),
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '当前为 Web 浏览器环境，不支持启动局域网 HTTP 监听',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '受浏览器安全沙箱限制，网页端无法绑定本地 TCP 端口。如需使用智能音箱、OpenClaw 或局域网脚本控制播放，请在 Windows / macOS / Linux / Android / iOS 客户端中开启本服务。',
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildServiceToggleRow(ThemeProvider theme, bool isDark) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '启用局域网控歌 HTTP 服务',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '仅允许本机 Loopback 与私网段访问，保护公网零暴露',
                style: TextStyle(
                  fontSize: 12,
                  color: theme.textMuted,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Switch.adaptive(
          key: const Key('remote_api_enable_switch'),
          value: _service.enabled,
          onChanged: _isBusy ? null : _toggleService,
        ),
      ],
    );
  }

  Widget _buildErrorBanner(ThemeProvider theme, String message) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.redAccent.withValues(alpha: 0.10),
        borderRadius: MellowRadii.borderR12,
        border: Border.all(
          color: Colors.redAccent.withValues(alpha: 0.35),
          width: 0.8,
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.error_outline_rounded,
              color: Colors.redAccent, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(
                fontSize: 12,
                color: Colors.redAccent,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEndpointsSection(
    ThemeProvider theme,
    bool isDark,
    bool isCompact,
  ) {
    final endpoints = _service.endpointUrls;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Text(
                '局域网接入地址（点击一键复制）',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: theme.textPrimary,
                ),
              ),
            ),
            SoftButton(
              key: const Key('remote_api_refresh_ips_btn'),
              label: '刷新网卡',
              icon: Icons.refresh_rounded,
              iconSize: 15,
              isPill: true,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              onTap: () async {
                await _service.refreshNetworkAddresses();
                if (!mounted) return;
                showMellowToast(
                  context,
                  '已刷新本机局域网 IP 列表',
                  icon: Icons.wifi_find_rounded,
                );
              },
            ),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: endpoints.map((url) {
            final isLoopback = url.contains('127.0.0.1');
            return InkWell(
              borderRadius: MellowRadii.borderR12,
              onTap: () => _copyText(url, '接口地址'),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: MellowColors.recessed(isDark),
                  borderRadius: MellowRadii.borderR12,
                  border: Border.all(
                    color: isLoopback
                        ? MellowColors.border(isDark)
                        : theme.accentColor.withValues(alpha: 0.35),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isLoopback
                          ? Icons.computer_rounded
                          : Icons.lan_rounded,
                      size: 15,
                      color: isLoopback ? theme.textMuted : theme.accentColor,
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        url,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w600,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Icon(
                      Icons.copy_rounded,
                      size: 14,
                      color: theme.accentColor,
                    ),
                  ],
                ),
              ),
            );
          }).toList(),
        ),
        const SizedBox(height: 8),
        Text(
          '技能协议探测：${endpoints.first}/api/v1/health（始终免密） · 工具清单：/api/v1/tools',
          style: TextStyle(
            fontSize: 11.5,
            color: theme.textMuted,
          ),
        ),
      ],
    );
  }

  Widget _buildPortSection(
    ThemeProvider theme,
    bool isDark,
    bool isCompact,
  ) {
    final portSummary = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'HTTP 监听端口',
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: theme.textPrimary,
          ),
        ),
        const SizedBox(height: 3),
        Text(
          '默认 ${RemoteApiService.defaultPort}（允许 ${RemoteApiService.minPort} ~ ${RemoteApiService.maxPort}）',
          style: TextStyle(
            fontSize: 12,
            color: theme.textMuted,
          ),
        ),
      ],
    );

    final portActions = _isEditingPort
        ? Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: 92,
                height: 36,
                child: TextField(
                  key: const Key('remote_api_port_input'),
                  controller: _portController,
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: theme.textPrimary,
                  ),
                  decoration: InputDecoration(
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    filled: true,
                    fillColor: MellowColors.recessed(isDark),
                    border: OutlineInputBorder(
                      borderRadius: MellowRadii.borderR12,
                      borderSide: BorderSide(
                        color: MellowColors.border(isDark),
                      ),
                    ),
                  ),
                ),
              ),
              SoftButton(
                key: const Key('remote_api_port_save_btn'),
                label: '保存',
                isActive: true,
                isPill: true,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                onTap: _isBusy ? null : _savePort,
              ),
              SoftButton(
                label: '取消',
                isPill: true,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                onTap: () {
                  _portController.text = _service.port.toString();
                  setState(() => _isEditingPort = false);
                },
              ),
            ],
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: MellowColors.recessed(isDark),
                  borderRadius: MellowRadii.borderR12,
                ),
                child: Text(
                  '${_service.port}',
                  key: const Key('remote_api_port_value'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    fontFamily: 'monospace',
                    color: theme.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SoftButton(
                key: const Key('remote_api_port_edit_btn'),
                label: '修改',
                icon: Icons.edit_rounded,
                iconSize: 14,
                isPill: true,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                onTap: () {
                  _portController.text = _service.port.toString();
                  setState(() => _isEditingPort = true);
                },
              ),
            ],
          );

    if (isCompact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          portSummary,
          const SizedBox(height: 10),
          portActions,
        ],
      );
    }

    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Expanded(child: portSummary),
        const SizedBox(width: 12),
        portActions,
      ],
    );
  }

  Widget _buildAuthSection(
    ThemeProvider theme,
    bool isDark,
    bool isCompact,
  ) {
    final tokenDisplay = _service.token.isEmpty
        ? '未生成'
        : (_isTokenVisible
            ? _service.token
            : '${_service.token.substring(0, _service.token.length.clamp(0, 6))}••••••••••••');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '启用访问令牌 (Token) 鉴权',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: theme.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '开启后除 /api/v1/health 外，其余接口需携带 Bearer / X-Api-Token',
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.textMuted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Switch.adaptive(
              key: const Key('remote_api_auth_switch'),
              value: _service.authEnabled,
              onChanged: (val) => _service.setAuthEnabled(val),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: MellowColors.recessed(isDark),
            borderRadius: MellowRadii.borderR12,
            border: Border.all(
              color: MellowColors.border(isDark),
              width: 0.7,
            ),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.vpn_key_rounded,
                    size: 16,
                    color: _service.authEnabled
                        ? theme.accentColor
                        : theme.textMuted,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: SelectableText(
                      tokenDisplay,
                      key: const Key('remote_api_token_text'),
                      style: TextStyle(
                        fontSize: 12.5,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  SoftButton(
                    key: const Key('remote_api_token_toggle_btn'),
                    icon: _isTokenVisible
                        ? Icons.visibility_off_rounded
                        : Icons.visibility_rounded,
                    iconSize: 15,
                    isPill: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 6,
                    ),
                    tooltip: _isTokenVisible ? '隐藏 Token' : '显示 Token',
                    onTap: () =>
                        setState(() => _isTokenVisible = !_isTokenVisible),
                  ),
                  SoftButton(
                    key: const Key('remote_api_token_copy_btn'),
                    label: '复制',
                    icon: Icons.copy_rounded,
                    iconSize: 14,
                    isPill: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    onTap: _service.token.isEmpty
                        ? null
                        : () => _copyText(_service.token, '访问令牌'),
                  ),
                  SoftButton(
                    key: const Key('remote_api_token_regen_btn'),
                    label: '重新生成',
                    icon: Icons.autorenew_rounded,
                    iconSize: 14,
                    isPill: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    onTap: _regenerateToken,
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLogsSection(
    ThemeProvider theme,
    bool isDark,
    bool isCompact,
  ) {
    final logs = _service.recentLogs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '最近请求调试日志',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: theme.accentColor.withValues(alpha: 0.12),
                    borderRadius: MellowRadii.borderPill,
                  ),
                  child: Text(
                    '${logs.length}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: theme.accentColor,
                    ),
                  ),
                ),
              ],
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (logs.isNotEmpty)
                  SoftButton(
                    key: const Key('remote_api_clear_logs_btn'),
                    label: '清空',
                    icon: Icons.delete_sweep_rounded,
                    iconSize: 14,
                    isPill: true,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    onTap: _service.clearLogs,
                  ),
                const SizedBox(width: 6),
                SoftButton(
                  key: const Key('remote_api_toggle_logs_btn'),
                  label: _showLogs ? '收起' : '展开',
                  icon: _showLogs
                      ? Icons.keyboard_arrow_up_rounded
                      : Icons.keyboard_arrow_down_rounded,
                  iconSize: 16,
                  isPill: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  onTap: () => setState(() => _showLogs = !_showLogs),
                ),
              ],
            ),
          ],
        ),
        if (_showLogs) ...[
          const SizedBox(height: 10),
          if (logs.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
              decoration: BoxDecoration(
                color: MellowColors.recessed(isDark),
                borderRadius: MellowRadii.borderR12,
              ),
              child: Text(
                '暂无局域网请求记录。开启服务并调用 /api/v1/health 或其他控歌接口后，将在此实时显示状态与耗时。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: theme.textMuted,
                ),
              ),
            )
          else
            Container(
              constraints: const BoxConstraints(maxHeight: 220),
              decoration: BoxDecoration(
                color: MellowColors.recessed(isDark),
                borderRadius: MellowRadii.borderR12,
                border: Border.all(
                  color: MellowColors.border(isDark),
                  width: 0.7,
                ),
              ),
              child: ListView.separated(
                shrinkWrap: true,
                padding: const EdgeInsets.all(10),
                itemCount: logs.length > 20 ? 20 : logs.length,
                separatorBuilder: (_, __) => Divider(
                  height: 12,
                  color: MellowColors.borderSubtle(isDark),
                ),
                itemBuilder: (context, index) {
                  final entry = logs[index];
                  return _buildLogEntryRow(entry, theme, isCompact);
                },
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildLogEntryRow(
    RemoteApiRequestLogEntry entry,
    ThemeProvider theme,
    bool isCompact,
  ) {
    final Color statusColor;
    if (entry.statusCode >= 200 && entry.statusCode < 300) {
      statusColor = const Color(0xFF10B981);
    } else if (entry.statusCode == 401 || entry.statusCode == 403) {
      statusColor = const Color(0xFFF59E0B);
    } else {
      statusColor = Colors.redAccent;
    }

    final timeStr =
        '${entry.timestamp.hour.toString().padLeft(2, '0')}:${entry.timestamp.minute.toString().padLeft(2, '0')}:${entry.timestamp.second.toString().padLeft(2, '0')}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '${entry.statusCode}',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.bold,
                  fontFamily: 'monospace',
                  color: statusColor,
                ),
              ),
            ),
            Text(
              '${entry.method} ${entry.path}',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFamily: 'monospace',
                color: theme.textPrimary,
              ),
            ),
            Text(
              '· ${entry.remoteIp} · ${entry.durationMs}ms · $timeStr',
              style: TextStyle(
                fontSize: 11,
                color: theme.textMuted,
              ),
            ),
          ],
        ),
        if (entry.summary.isNotEmpty) ...[
          const SizedBox(height: 3),
          Text(
            entry.summary,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: theme.textSecondary,
            ),
          ),
        ],
      ],
    );
  }
}
