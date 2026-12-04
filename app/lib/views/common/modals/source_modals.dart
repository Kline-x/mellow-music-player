import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/lx_script_runner.dart';
import '../../../core/sources/lx_script_sandbox.dart';
import '../../../core/sources/lx_source_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import 'modal_shell.dart';

/// 14. 自定义音源脚本导入模态框 (ImportScriptSourceModal)
class ImportScriptSourceModal extends StatefulWidget {
  final VoidCallback? onImportSuccess;
  const ImportScriptSourceModal({super.key, this.onImportSuccess});

  @override
  State<ImportScriptSourceModal> createState() => _ImportScriptSourceModalState();
}

class _ImportScriptSourceModalState extends State<ImportScriptSourceModal>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _scriptController = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  final FocusNode _scriptFocus = FocusNode();
  bool _isLoading = false;
  String? _errorMessage;
  LxSourceMetadata? _parsedMeta;
  bool _hasExecutableCapability = false;

  static const String _sampleTemplate = '''/*!
 * @name 示例落雪音源脚本
 * @description 支持 globalThis.lx 跨端隔离 JS 沙箱与 SSRF 代理请求
 * @version 1.0.0
 * @author AudioGeek
 * @homepage https://github.com/mellow-music/custom-sources
 */

const { EVENT_NAMES, on, send, request, utils } = globalThis.lx;

on(EVENT_NAMES.request, async ({ source, action, info }) => {
  switch (action) {
    case 'musicUrl':
      return { url: 'https://cdn.example.com/audio/' + info.musicInfo.songmid + '.mp3' };
    case 'lyric':
      return { lyric: '[00:00.00]自定义音源歌词' };
  }
});

send(EVENT_NAMES.inited, {
  status: true,
  sources: {
    wy: { type: 'music', actions: ['musicUrl', 'lyric'], qualitys: ['128k', '320k', 'flac'] },
    kw: { type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
  },
});
''';

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _scriptController.text = _sampleTemplate;
    _updateParsedMetadata(_sampleTemplate);
    _scriptController.addListener(_onScriptChanged);
  }

  void _onScriptChanged() {
    _updateParsedMetadata(_scriptController.text);
  }

  void _updateParsedMetadata(String text) {
    if (text.trim().isEmpty) {
      if (mounted) {
        setState(() {
          _parsedMeta = null;
          _hasExecutableCapability = false;
        });
      }
      return;
    }
    try {
      final header = LxScriptRunner.parseScriptHeader(text);
      final meta = LxSourceMetadata(
        id: header.id ?? 'custom_${header.name.hashCode.abs().toRadixString(16)}',
        name: header.name,
        description: header.description,
        version: header.version,
        author: header.author,
        homepage: header.homepage,
        isBuiltIn: false,
        isEnabled: true,
        isTemplatePlaceholder: false,
        scriptContent: text,
      );
      final hasCapability = LxScriptRunner.hasSandboxEventHandlers(text) ||
          LxScriptRunner.extractScriptEndpoint(text) != null ||
          LxScriptRunner.isAlgerJsonConfig(text.trim());
      if (mounted) {
        setState(() {
          _parsedMeta = meta;
          _hasExecutableCapability = hasCapability;
          _errorMessage = null;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _parsedMeta = null;
          _hasExecutableCapability = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _scriptController.removeListener(_onScriptChanged);
    _tabController.dispose();
    _urlController.dispose();
    _scriptController.dispose();
    _urlFocus.dispose();
    _scriptFocus.dispose();
    super.dispose();
  }

  Future<void> _handleImportFromUrl() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) {
      setState(() => _errorMessage = '请输入有效的音源脚本网络 URL 地址');
      return;
    }
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final meta = await LxSourceEngine.instance.importScriptFromUrl(url);
      if (mounted) {
        final navigator = Navigator.of(context);
        widget.onImportSuccess?.call();
        showMellowToast(
          context,
          '成功导入并挂载音源: ${meta.name} (${meta.displayVersion})',
          icon: Icons.check_circle_rounded,
        );
        navigator.pop();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage = '导入失败: $e';
        });
      }
    }
  }

  Future<void> _handleImportFromScript() async {
    final script = _scriptController.text.trim();
    if (script.isEmpty) {
      setState(() => _errorMessage = '脚本内容不可为空');
      return;
    }
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final meta = LxSourceEngine.instance.importScript(script);
      if (mounted) {
        final navigator = Navigator.of(context);
        widget.onImportSuccess?.call();
        showMellowToast(
          context,
          '已成功导入并加载自定义音源: ${meta.name} (${meta.displayVersion})',
          icon: Icons.check_circle_rounded,
        );
        navigator.pop();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _errorMessage = '脚本校验或挂载失败: $e';
        });
      }
    }
  }

  Future<void> _pasteFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    if (data?.text != null && data!.text!.isNotEmpty) {
      _scriptController.text = data.text!;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final screenH = MediaQuery.sizeOf(context).height;
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final gap = isKeyboardOpen ? 8.0 : 12.0;

    return MellowResponsiveDialogShell(
      maxWidth: 620,
      maxHeight: math.min(680, screenH * 0.88),
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MellowDialogHeader(
            icon: Icons.extension_rounded,
            title: '导入外部自定义音源脚本',
            subtitle: LxCustomScriptDriver.executionModeLabel,
            theme: theme,
            onClose: () => Navigator.of(context).pop(),
          ),
          SizedBox(height: gap),

          TabBar(
            controller: _tabController,
            indicatorColor: theme.accentColor,
            labelColor: theme.accentColor,
            unselectedLabelColor: theme.textMuted,
            labelStyle: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            tabs: const [
              Tab(text: '网络订阅导入 (URL)'),
              Tab(text: '直接粘贴/编辑脚本 (JS)'),
            ],
          ),
          SizedBox(height: gap),

          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                // Tab 1: URL 导入（包裹 SingleChildScrollView 防止矮屏与软键盘弹出溢出）
                SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '脚本订阅或直接下载链接 (HTTP / HTTPS):',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textPrimary),
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _urlController,
                        focusNode: _urlFocus,
                        style: TextStyle(fontSize: 13, color: theme.textPrimary),
                        decoration: InputDecoration(
                          hintText: 'https://example.com/sources/lx-custom-source.js',
                          hintStyle: TextStyle(fontSize: 12, color: theme.textMuted),
                          filled: true,
                          fillColor: theme.canvasColor,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                          border: OutlineInputBorder(
                            borderRadius: MellowRadii.borderR12,
                            borderSide: BorderSide(color: theme.borderColor.withValues(alpha: 0.6)),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: MellowRadii.borderR12,
                            borderSide: BorderSide(color: theme.borderColor.withValues(alpha: 0.6)),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: MellowRadii.borderR12,
                            borderSide: BorderSide(color: theme.accentColor, width: 1.5),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      RecessedWell(
                        padding: const EdgeInsets.all(16),
                        borderRadius: MellowRadii.borderR16,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(Icons.shield_outlined, size: 20, color: theme.accentColor),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '沙箱引擎说明：导入脚本将由原生隔离 globalThis.lx JS 沙箱（Android WebView / Apple JSC / Windows Chakra / Web Worker）执行，脚本内部 lx.request 均经 Dart SSRF 防火墙代理。内置模板未附带端点，需导入真实脚本激活。',
                                style: TextStyle(fontSize: 12, color: theme.textSecondary, height: 1.4),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                // Tab 2: 直接粘贴脚本
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: Text(
                            '音源脚本源码 (支持标准 LX 脚本与 API_URL):',
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textPrimary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        InkWell(
                          onTap: _pasteFromClipboard,
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.content_paste_rounded, size: 14, color: theme.accentColor),
                                const SizedBox(width: 4),
                                Text('从剪贴板粘贴', style: TextStyle(fontSize: 12, color: theme.accentColor)),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: TextField(
                        controller: _scriptController,
                        focusNode: _scriptFocus,
                        maxLines: null,
                        expands: true,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          height: 1.4,
                          color: theme.textPrimary,
                        ),
                        decoration: InputDecoration(
                          hintText: '粘贴音源脚本源码 (包含 API_URL 端点或 Alger 格式配置)...',
                          hintStyle: TextStyle(fontSize: 12, color: theme.textMuted),
                          filled: true,
                          fillColor: isDark ? const Color(0xFF1E1E24) : const Color(0xFFF8FAFC),
                          contentPadding: const EdgeInsets.all(12),
                          border: OutlineInputBorder(
                            borderRadius: MellowRadii.borderR12,
                            borderSide: BorderSide(color: theme.borderColor.withValues(alpha: 0.6)),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: MellowRadii.borderR12,
                            borderSide: BorderSide(color: theme.borderColor.withValues(alpha: 0.6)),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: MellowRadii.borderR12,
                            borderSide: BorderSide(color: theme.accentColor, width: 1.5),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          SizedBox(height: gap),

          if (_parsedMeta != null)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: isKeyboardOpen ? 6 : 10),
              margin: EdgeInsets.only(bottom: gap),
              decoration: BoxDecoration(
                color: (_hasExecutableCapability ? theme.accentColor : Colors.amber)
                    .withValues(alpha: 0.08),
                borderRadius: MellowRadii.borderR12,
                border: Border.all(
                  color: (_hasExecutableCapability ? theme.accentColor : Colors.amber)
                      .withValues(alpha: 0.3),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    _hasExecutableCapability
                        ? Icons.verified_rounded
                        : Icons.info_outline_rounded,
                    size: 16,
                    color: _hasExecutableCapability
                        ? theme.accentColor
                        : Colors.amber.shade700,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '${_parsedMeta!.name} · ${_parsedMeta!.displayVersion} · ${_parsedMeta!.author}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: _hasExecutableCapability
                                ? theme.accentColor
                                : Colors.amber.shade700,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _hasExecutableCapability
                              ? '引擎就绪：检测到 globalThis.lx 事件/端点，支持跨端隔离 JS 沙箱执行'
                              : '占位提示：未检测到有效端点或 globalThis.lx 处理器，导入后将标为占位模板',
                          style: TextStyle(fontSize: 10.5, color: theme.textSecondary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

          if (_errorMessage != null)
            Padding(
              padding: EdgeInsets.only(bottom: gap),
              child: Text(
                _errorMessage!,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: Colors.redAccent, fontWeight: FontWeight.w600),
              ),
            ),

          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.end,
              children: [
                SoftButton(
                  label: '取消',
                  onTap: () => Navigator.of(context).pop(),
                ),
                SoftButton(
                  label: _isLoading ? '正在校验导入...' : '确认导入并挂载',
                  icon: Icons.check_circle_rounded,
                  isActive: true,
                  isPill: true,
                  onTap: _isLoading
                      ? null
                      : () {
                          if (_tabController.index == 0) {
                            _handleImportFromUrl();
                          } else {
                            _handleImportFromScript();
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
}

/// 15. 查看音源详情与脚本内容模态框 (ViewScriptSourceModal)
class ViewScriptSourceModal extends StatefulWidget {
  final LxSourceMetadata metadata;
  const ViewScriptSourceModal({super.key, required this.metadata});

  @override
  State<ViewScriptSourceModal> createState() => _ViewScriptSourceModalState();
}

class _ViewScriptSourceModalState extends State<ViewScriptSourceModal> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final metadata = widget.metadata;
    final screenH = MediaQuery.sizeOf(context).height;

    return MellowResponsiveDialogShell(
      maxWidth: 600,
      maxHeight: math.min(600, screenH * 0.86),
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MellowDialogHeader(
            icon: Icons.code_rounded,
            title: metadata.name,
            subtitle: '版本: ${metadata.displayVersion} · 作者: ${metadata.author}',
            theme: theme,
            onClose: () => Navigator.of(context).pop(),
          ),
          const SizedBox(height: 16),

          if (metadata.description.isNotEmpty) ...[
            Text(
              metadata.description,
              style: TextStyle(fontSize: 13, color: theme.textSecondary),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 12),
          ],

          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text('引擎与支持音质: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: (metadata.isTemplatePlaceholder ? Colors.amber : Colors.green)
                      .withValues(alpha: 0.14),
                  borderRadius: MellowRadii.borderPill,
                ),
                child: Text(
                  metadata.isTemplatePlaceholder
                      ? '占位模板 · 未配端点'
                      : 'globalThis.lx 沙箱/端点引擎',
                  style: TextStyle(
                    fontSize: 10.5,
                    color: metadata.isTemplatePlaceholder
                        ? Colors.amber.shade700
                        : Colors.green.shade600,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              for (final q in metadata.supportedQualities)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: theme.accentColor.withValues(alpha: 0.12),
                    borderRadius: MellowRadii.borderPill,
                  ),
                  child: Text(q.label, style: TextStyle(fontSize: 10.5, color: theme.accentColor, fontWeight: FontWeight.bold)),
                ),
            ],
          ),
          const SizedBox(height: 14),

          Text('脚本源代码预览:', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.bold, color: theme.textPrimary)),
          const SizedBox(height: 6),
          Expanded(
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF1E1E24) : const Color(0xFFF8FAFC),
                borderRadius: MellowRadii.borderR12,
                border: Border.all(color: theme.borderColor.withValues(alpha: 0.5)),
              ),
              child: SingleChildScrollView(
                controller: _scrollController,
                child: SelectableText(
                  metadata.scriptContent ?? '// 内置音源，代码编译于原生二进制驱动中。',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11.5,
                    height: 1.4,
                    color: theme.textPrimary,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),

          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 10,
              runSpacing: 8,
              children: [
                if (metadata.scriptContent != null && metadata.scriptContent!.isNotEmpty)
                  SoftButton(
                    label: '复制代码',
                    icon: Icons.copy_rounded,
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: metadata.scriptContent!));
                      showMellowToast(
                        context,
                        '脚本源码已复制到剪贴板',
                        icon: Icons.copy_rounded,
                      );
                    },
                  )
                else
                  const SizedBox.shrink(),
                SoftButton(
                  label: '关闭',
                  onTap: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 16. 真实音源主动切换与调度弹窗 (SourceSwitcherModal)
class SourceSwitcherModal extends StatefulWidget {
  final Track track;
  const SourceSwitcherModal({super.key, required this.track});

  @override
  State<SourceSwitcherModal> createState() => _SourceSwitcherModalState();
}

class _SourceSwitcherModalState extends State<SourceSwitcherModal> {
  final ScrollController _scrollController = ScrollController();
  bool _isSwitching = false;
  String? _switchingTarget;
  AudioQuality? _switchingQuality;

  static const List<(AudioQuality quality, String label)> _qualityOptions = [
    (AudioQuality.k128k, '128K 标准'),
    (AudioQuality.k320k, '320K 高品'),
    (AudioQuality.flac, 'SQ 无损 FLAC'),
    (AudioQuality.flac24bit, 'Hi-Res 24Bit'),
  ];

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _handleSelectQuality({
    required BuildContext context,
    required AudioPlayerService player,
    required LxSourceEngine engine,
    required Track activeTrack,
    required bool isPlayingCurrentTrack,
    required AudioQuality quality,
    required String label,
  }) async {
    if (_isSwitching) return;
    engine.setPreferredQuality(quality);
    OnlineMusicService.clearUrlCache();

    final isLocalTrack =
        activeTrack.localPath != null && activeTrack.localPath!.isNotEmpty;
    if (isLocalTrack) {
      showMellowToast(
        context,
        '目标音质已设为【$label】（本地音频保持原音质直出）',
        icon: Icons.high_quality_rounded,
      );
      return;
    }

    if (!isPlayingCurrentTrack) {
      showMellowToast(
        context,
        '目标音质已设为【$label】，点播在线曲目时将优先解析该档位',
        icon: Icons.high_quality_rounded,
      );
      return;
    }

    // 针对正在播放的曲目，触发按新首选音质重新解析播放（保留当前进度）
    final rawSrc = activeTrack.source.trim();
    final bool canReResolveDirect = rawSrc.isNotEmpty &&
        !rawSrc.contains('preset') &&
        !rawSrc.contains('mellow') &&
        !rawSrc.contains('itunes') &&
        !rawSrc.contains('local');
    final targetSource = canReResolveDirect ? rawSrc : 'kuwo-sq';

    setState(() {
      _isSwitching = true;
      _switchingQuality = quality;
    });
    bool ok = false;
    try {
      ok = await player.switchSource(activeTrack, targetSource);
    } catch (e) {
      debugPrint('切换目标音质重解析异常: $e');
    }
    if (!mounted) return;
    setState(() {
      _isSwitching = false;
      _switchingQuality = null;
    });
    if (!context.mounted) return;
    showMellowToast(
      context,
      ok
          ? '已切至目标音质【$label】 · 当前输出：${player.actualQualityLabel}'
          : '目标音质已保存为【$label】，当前音源暂未返回更高音质流',
      icon: Icons.high_quality_rounded,
    );
  }

  Widget _buildQualitySelectorBar({
    required BuildContext context,
    required ThemeProvider theme,
    required AudioPlayerService player,
    required LxSourceEngine engine,
    required Track activeTrack,
    required bool isPlayingCurrentTrack,
    required String actualQualityLabel,
  }) {
    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final preferred = engine.preferredQuality;
        return RecessedWell(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          borderRadius: MellowRadii.borderR16,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.high_quality_rounded,
                      size: 16, color: theme.accentColor),
                  const SizedBox(width: 6),
                  Text(
                    '目标音质档位',
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                      color: theme.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  if (isPlayingCurrentTrack)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: theme.accentColor.withValues(alpha: 0.12),
                        borderRadius: MellowRadii.borderPill,
                      ),
                      child: Text(
                        '当前: $actualQualityLabel',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: theme.accentColor,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final (q, label) in _qualityOptions)
                    () {
                      final isSelected = preferred == q;
                      final isLoadingThis =
                          _isSwitching && _switchingQuality == q;
                      return GestureDetector(
                        onTap: _isSwitching
                            ? null
                            : () => _handleSelectQuality(
                                  context: context,
                                  player: player,
                                  engine: engine,
                                  activeTrack: activeTrack,
                                  isPlayingCurrentTrack: isPlayingCurrentTrack,
                                  quality: q,
                                  label: label,
                                ),
                        child: MouseRegion(
                          cursor: _isSwitching
                              ? SystemMouseCursors.basic
                              : SystemMouseCursors.click,
                          child: AnimatedContainer(
                            duration: MellowDurations.fast,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? theme.accentColor
                                  : theme.cardColor,
                              borderRadius: MellowRadii.borderPill,
                              border: Border.all(
                                color: isSelected
                                    ? theme.accentColor
                                    : theme.borderColor.withValues(alpha: 0.7),
                                width: 1,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (isLoadingThis) ...[
                                  const SizedBox(
                                    width: 11,
                                    height: 11,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 1.8,
                                      valueColor: AlwaysStoppedAnimation<Color>(
                                          Colors.white),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                ] else if (isSelected) ...[
                                  const Icon(Icons.check_rounded,
                                      size: 12, color: Colors.white),
                                  const SizedBox(width: 3),
                                ],
                                Text(
                                  label,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: isSelected
                                        ? FontWeight.bold
                                        : FontWeight.w500,
                                    color: isSelected
                                        ? Colors.white
                                        : theme.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    }(),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSourceItemCard({
    required BuildContext context,
    required ThemeProvider theme,
    required AudioPlayerService player,
    required Track activeTrack,
    required String currentSource,
    required Map<String, dynamic> sourceMap,
  }) {
    final id = sourceMap['id'] as String;
    final name = sourceMap['name'] as String;
    final badge = sourceMap['badge'] as String;
    final desc = sourceMap['desc'] as String;
    final icon = sourceMap['icon'] as IconData;
    final color = sourceMap['color'] as Color;
    final isAvailable = sourceMap['available'] as bool? ?? true;
    final bool isCurrent;
    if (id.startsWith('lx-') || id.startsWith('lx_')) {
      final rawId = id.startsWith('lx-') ? id.substring(3) : id;
      final currLower = currentSource.toLowerCase();
      isCurrent =
          currLower == rawId.toLowerCase() || currLower == id.toLowerCase();
    } else {
      final matchKey = id
          .replaceAll('-sq', '')
          .replaceAll('-online', '')
          .replaceAll('-preview', '')
          .replaceAll('-preset', '')
          .toLowerCase();
      isCurrent = currentSource.toLowerCase().contains(matchKey);
    }
    final isTarget = _switchingTarget == id;

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Opacity(
        opacity: isAvailable ? 1.0 : 0.58,
        child: SoftCard(
          padding: const EdgeInsets.all(14),
          borderRadius: MellowRadii.borderR16,
          onTap: (!isAvailable || _isSwitching || isCurrent)
              ? null
              : () async {
                  final navigator = Navigator.of(context);
                  setState(() {
                    _isSwitching = true;
                    _switchingTarget = id;
                  });
                  bool ok = false;
                  try {
                    ok = await player.switchSource(activeTrack, id);
                  } catch (e) {
                    debugPrint('切换音源异常: $e');
                  }
                  if (!mounted || !context.mounted) return;
                  showMellowToast(
                    context,
                    ok
                        ? '已成功切换至【${AudioPlayerService.formatSourceDisplayName(id)}】'
                        : '切换失败，该源未匹配到「${activeTrack.title}」有效音频',
                    isError: !ok,
                  );
                  navigator.pop();
                },
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: color, size: 22),
              ),
              const SizedBox(width: 12),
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
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: isAvailable
                                ? theme.textPrimary
                                : theme.textMuted,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            badge,
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.bold,
                              color: color,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      desc,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (!isAvailable)
                Icon(Icons.lock_outline_rounded,
                    size: 17, color: theme.textMuted)
              else if (isTarget && _isSwitching)
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                      strokeWidth: 2, color: theme.accentColor),
                )
              else if (isCurrent)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: theme.accentColor.withValues(alpha: 0.15),
                    borderRadius: MellowRadii.borderPill,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.check_rounded,
                          size: 12, color: theme.accentColor),
                      const SizedBox(width: 3),
                      Text(
                        '生效中',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.bold,
                          color: theme.accentColor,
                        ),
                      ),
                    ],
                  ),
                )
              else
                Icon(Icons.chevron_right_rounded,
                    size: 18, color: theme.textMuted),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final screenH = MediaQuery.sizeOf(context).height;
    final engine = LxSourceEngine.instance;

    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final hasRealCustom =
            engine.hasActiveLxScriptDriver || engine.hasExternalCustomSource;

        return Selector<
            AudioPlayerService,
            ({
              Track? track,
              String? trackId,
              int lyricsLength,
              bool isLoadingLyrics,
              String? source,
              bool isPreview,
              String qualityLabel,
            })>(
          selector: (_, p) {
            final t = p.currentTrack;
            return (
              track: t,
              trackId: t?.id,
              lyricsLength: t?.lyrics.length ?? 0,
              isLoadingLyrics: p.isLoadingLyrics,
              source: t?.source,
              isPreview: t?.isPreview ?? false,
              qualityLabel: p.actualQualityLabel,
            );
          },
          builder: (context, snap, _) {
            final isPlayingCurrentTrack =
                snap.track != null && snap.track!.id == widget.track.id;
            final activeTrack =
                isPlayingCurrentTrack ? snap.track! : widget.track;
            final currentSource = activeTrack.source;

            bool isDriverAvailable(String id) {
              final d = engine.getDriver(id);
              if (d == null) return false;
              if (d is LxCustomScriptDriver) {
                return d.metadata.isEnabled && !d.isTemplatePlaceholder;
              }
              return d.metadata.isEnabled && !d.metadata.isTemplatePlaceholder;
            }

            final customScripts = engine.sources
                .where((s) =>
                    !s.isBuiltIn &&
                    s.id != 'lx_sixyin' &&
                    s.id != 'lx_huibq' &&
                    s.id != 'lx_ikun' &&
                    s.id != 'lx_default_aggregate')
                .toList();

            final sixyinReady = isDriverAvailable('lx_sixyin');
            final huibqReady = isDriverAvailable('lx_huibq');
            final ikunReady = isDriverAvailable('lx_ikun');

            final allSources = <Map<String, dynamic>>[
              // 1. 随包内置或用户导入的真实可用落雪 JS 沙箱 / 声明式外部脚本源置顶展示
              for (final cs in customScripts)
                () {
                  final ready = isDriverAvailable(cs.id);
                  final isBundledReal =
                      LxSourceEngine.bundledRealScriptIds.contains(cs.id);
                  return <String, dynamic>{
                    'id': 'lx-${cs.id}',
                    'name': ready
                        ? (isBundledReal ? cs.name : '${cs.name} · 真实落雪脚本源')
                        : '${cs.name} · 占位模板源',
                    'badge': ready
                        ? (isBundledReal ? '可用 · 内置落雪源' : '可用 · JS 沙箱')
                        : '未配端点 · 占位',
                    'desc': ready
                        ? (cs.description.isNotEmpty
                            ? cs.description
                            : '已在 globalThis.lx 隔离沙箱激活，支持直链解析')
                        : '未检测到有效 API 端点或事件处理器，请在音源管理导入真脚本',
                    'icon': Icons.code_rounded,
                    'color': ready ? const Color(0xFFEC4899) : theme.textMuted,
                    'available': ready,
                  };
                }(),
              // 2. 真实公开可直连通道与官方 30s 试听通道
              {
                'id': 'kuwo-sq',
                'name': '酷我音乐 · 公开直连源',
                'badge': '可用 · 公开通道',
                'desc': '主打高保真音质，公开直连搜索与音频流通道',
                'icon': Icons.album_rounded,
                'color': const Color(0xFF10B981),
                'available': true,
              },
              {
                'id': 'netease-online',
                'name': '网易云音乐 · 在线直连源',
                'badge': '可用 · 官方通道',
                'desc': '主流开放曲库直连通道，支持完整音轨与试听片段精准识别',
                'icon': Icons.cloud_queue_rounded,
                'color': const Color(0xFFEF4444),
                'available': true,
              },
              {
                'id': 'kugou-online',
                'name': '酷狗音乐 · 公开直连源',
                'badge': '可用 · 公开通道',
                'desc': '收录丰富中文经典与原版伴奏，公开高保真流直连',
                'icon': Icons.graphic_eq_rounded,
                'color': const Color(0xFF0EA5E9),
                'available': true,
              },
              {
                'id': 'itunes-preview',
                'name': 'Apple iTunes · 30s 试听通道',
                'badge': '可用 · 30s 试听',
                'desc': '官方 AAC 高清晰度 30 秒片段保底试听，稳定可播',
                'icon': Icons.headphones_rounded,
                'color': const Color(0xFFF59E0B),
                'available': true,
              },
              // 3. 需真实外部落雪脚本方可调度的高阶源 / 离线无脚本态空壳模板源
              {
                'id': 'qq-online',
                'name': 'QQ音乐 · 脚本调度源',
                'badge': hasRealCustom ? '可用 · 落雪脚本调度' : '未配端点 · 需真脚本',
                'desc': hasRealCustom
                    ? '由已激活的真实落雪脚本源进行代理调度解析'
                    : '内置占位源不含直链，请在「音源管理」导入真实落雪 JS 脚本后使用',
                'icon': Icons.music_note_rounded,
                'color': hasRealCustom ? const Color(0xFF059669) : theme.textMuted,
                'available': hasRealCustom,
              },
              {
                'id': 'migu-online',
                'name': '咪咕音乐 · 脚本调度源',
                'badge': hasRealCustom ? '可用 · 落雪脚本调度' : '未配端点 · 需真脚本',
                'desc': hasRealCustom
                    ? '由已激活的真实落雪脚本源进行代理调度解析'
                    : '内置占位源不含直链，请在「音源管理」导入真实落雪 JS 脚本后使用',
                'icon': Icons.surround_sound_rounded,
                'color': hasRealCustom ? const Color(0xFFF59E0B) : theme.textMuted,
                'available': hasRealCustom,
              },
              if (!hasRealCustom || sixyinReady)
                {
                  'id': 'lx_sixyin',
                  'name': '六音无损 · 模板占位源',
                  'badge': sixyinReady ? '可用 · JS 沙箱' : '未配置端点 · 模板',
                  'desc': sixyinReady
                      ? '已挂载真实落雪脚本端点，支持多平台无损直链解析'
                      : '内置空白规范模板（已清理失效端点），请导入真实六音或第三方脚本',
                  'icon': Icons.bolt_rounded,
                  'color': sixyinReady ? const Color(0xFFEC4899) : theme.textMuted,
                  'available': sixyinReady,
                },
              if (!hasRealCustom || huibqReady)
                {
                  'id': 'lx_huibq',
                  'name': 'Huibq · 模板占位源',
                  'badge': huibqReady ? '可用 · JS 沙箱' : '未配置端点 · 模板',
                  'desc': huibqReady
                      ? '已挂载真实落雪脚本端点，支持全平台无损解析'
                      : '内置空白规范模板（已清理失效端点），请导入真实脚本激活',
                  'icon': Icons.diamond_rounded,
                  'color': huibqReady ? const Color(0xFFF59E0B) : theme.textMuted,
                  'available': huibqReady,
                },
              if (!hasRealCustom || ikunReady)
                {
                  'id': 'lx_ikun',
                  'name': 'ikun · 模板占位源',
                  'badge': ikunReady ? '可用 · JS 沙箱' : '未配置端点 · 模板',
                  'desc': ikunReady
                      ? '已挂载真实落雪脚本端点，支持高并发负载均衡解析'
                      : '内置空白规范模板（已清理失效端点），请导入真实脚本激活',
                  'icon': Icons.flash_on_rounded,
                  'color': ikunReady ? const Color(0xFF06B6D4) : theme.textMuted,
                  'available': ikunReady,
                },
            ];

            final primarySources = allSources
                .where((s) => s['available'] as bool? ?? true)
                .toList();
            final templateSources = allSources
                .where((s) => !(s['available'] as bool? ?? true))
                .toList();

            return MellowResponsiveDialogShell(
              maxWidth: 520,
              maxHeight: math.min(660, screenH * 0.84),
              scrollable: false,
              contentPadding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  MellowDialogHeader(
                    icon: Icons.swap_calls_rounded,
                    title: '主动切换播放音源',
                    subtitle:
                        '正在播放：「${activeTrack.title}」 - ${activeTrack.artist}',
                    theme: theme,
                    onClose: () => Navigator.of(context).pop(),
                  ),
                  const SizedBox(height: 12),

                  // 目标音质档位切换栏
                  _buildQualitySelectorBar(
                    context: context,
                    theme: theme,
                    player: player,
                    engine: engine,
                    activeTrack: activeTrack,
                    isPlayingCurrentTrack: isPlayingCurrentTrack,
                    actualQualityLabel: snap.qualityLabel,
                  ),
                  const SizedBox(height: 12),

                  Text(
                    templateSources.isEmpty
                        ? '选择可用播放通道（全部直连通道与内置落雪脚本源均已激活）：'
                        : '选择可用播放通道（未配置端点的模板源已收纳至底部折叠栏）：',
                    style: TextStyle(fontSize: 12, color: theme.textMuted),
                  ),
                  const SizedBox(height: 10),

                  Flexible(
                    child: ListView(
                      controller: _scrollController,
                      children: [
                        for (final s in primarySources)
                          _buildSourceItemCard(
                            context: context,
                            theme: theme,
                            player: player,
                            activeTrack: activeTrack,
                            currentSource: currentSource,
                            sourceMap: s,
                          ),
                        if (templateSources.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Theme(
                            data: Theme.of(context)
                                .copyWith(dividerColor: Colors.transparent),
                            child: SoftCard(
                              padding: EdgeInsets.zero,
                              borderRadius: MellowRadii.borderR16,
                              child: Material(
                                type: MaterialType.transparency,
                                borderRadius: MellowRadii.borderR16,
                                clipBehavior: Clip.antiAlias,
                                child: ExpansionTile(
                                  initiallyExpanded: false,
                                  tilePadding: const EdgeInsets.symmetric(
                                      horizontal: 14, vertical: 2),
                                  childrenPadding:
                                      const EdgeInsets.fromLTRB(10, 0, 10, 4),
                                  leading: Icon(
                                    Icons.extension_off_rounded,
                                    size: 20,
                                    color: theme.textMuted,
                                  ),
                                  title: Text(
                                    '高级脚本模板源',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: theme.textSecondary,
                                    ),
                                  ),
                                  subtitle: Text(
                                    '含 ${templateSources.length} 个未配置端点的占位模板 · 导入真实脚本可激活',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                        fontSize: 11, color: theme.textMuted),
                                  ),
                                  children: [
                                    for (final s in templateSources)
                                      _buildSourceItemCard(
                                        context: context,
                                        theme: theme,
                                        player: player,
                                        activeTrack: activeTrack,
                                        currentSource: currentSource,
                                        sourceMap: s,
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}
