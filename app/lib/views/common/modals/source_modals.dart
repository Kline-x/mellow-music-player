import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/lx_script_sandbox.dart';
import '../../../core/sources/lx_source_model.dart';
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

  static const String _sampleTemplate = '''/*!
 * @name 示例音源（仅登记元数据）
 * @description 示例：脚本代码不会被执行，仅上方注释头会被登记为音源元数据
 * @version 1.0.0
 * @author AudioGeek
 * @homepage https://github.com/mellow-music/custom-sources
 */

const { EVENT_NAMES, on } = globalThis.lx;

on(EVENT_NAMES.request, async ({ source, action, info }) => {
  switch (action) {
    case 'musicUrl':
      return { url: 'https://cdn.example.com/audio/' + info.musicInfo.songmid + '.mp3' };
    case 'lyric':
      return { lyric: '[00:00.00]自定义音源歌词' };
  }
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
      if (mounted) setState(() => _parsedMeta = null);
      return;
    }
    try {
      final meta = LxSourceMetadata.fromScriptHeader(text);
      if (mounted) {
        setState(() {
          _parsedMeta = meta;
          _errorMessage = null;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _parsedMeta = null);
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
        widget.onImportSuccess?.call();
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('成功导入并挂载音源: ${meta.name} (v${meta.version})'),
            backgroundColor: Colors.teal.shade700,
          ),
        );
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
        widget.onImportSuccess?.call();
        Navigator.of(context).pop();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已成功导入并加载自定义音源: ${meta.name} (v${meta.version})'),
            backgroundColor: Colors.teal.shade700,
          ),
        );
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
            subtitle: '支持落雪社区脚本与 Alger API 配置，自动挂载远程音频调度端点',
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
                                '架构说明：导入脚本将自动解析 API_URL 调度端点及元数据，在播放时通过原生沙箱请求各大平台音频直链；若无远程端点将平滑转搜。',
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
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.5,
                          height: 1.4,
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
                color: theme.accentColor.withValues(alpha: 0.08),
                borderRadius: MellowRadii.borderR12,
                border: Border.all(color: theme.accentColor.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_rounded, size: 16, color: theme.accentColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '已识别元数据: ${_parsedMeta!.name} · v${_parsedMeta!.version} · 作者: ${_parsedMeta!.author}',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: theme.accentColor),
                      overflow: TextOverflow.ellipsis,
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
            subtitle: '版本: v${metadata.version} · 作者: ${metadata.author}',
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
              Text('支持音质: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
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
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11.5, height: 1.4),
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
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('脚本源码已复制到剪贴板')),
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

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final currentSource = widget.track.source;
    final screenH = MediaQuery.sizeOf(context).height;

    final customScripts = LxSourceEngine.instance.sources
        .where((s) => !s.isBuiltIn &&
            s.id != 'lx_sixyin' &&
            s.id != 'lx_huibq' &&
            s.id != 'lx_ikun' &&
            s.id != 'lx_default_aggregate')
        .toList();

    final sources = [
      {
        'id': 'lx_sixyin',
        'name': '六音无损 · 聚合解析源',
        'badge': '落雪社区标杆 · VIP无损',
        'desc': '落雪社区经典六音高保真解析源，支持全网五大主流平台 VIP 与无损物理音频直链解析',
        'icon': Icons.bolt_rounded,
        'color': const Color(0xFFEC4899),
      },
      {
        'id': 'lx_huibq',
        'name': 'Huibq · 全能无损源',
        'badge': '落雪常青树 · 极品无损',
        'desc': '落雪社区著名 Huibq 经典多源聚合，全平台无损 FLAC 与高码率深度直连',
        'icon': Icons.diamond_rounded,
        'color': const Color(0xFFF59E0B),
      },
      {
        'id': 'lx_ikun',
        'name': 'ikun · 高并发加速源',
        'badge': '多镜像秒开 · 极速流畅',
        'desc': '社区维护活跃的极速多镜像节点加速源，支持高并发负载均衡与秒开解析',
        'icon': Icons.flash_on_rounded,
        'color': const Color(0xFF06B6D4),
      },
      {
        'id': 'kuwo-sq',
        'name': '酷我音乐 · 高保真源',
        'badge': '推荐 · SQ无损',
        'desc': '主打高保真音质，收录海量流行歌曲原声，高清晰度流媒体',
        'icon': Icons.album_rounded,
        'color': const Color(0xFF10B981),
      },
      {
        'id': 'netease-online',
        'name': '网易云音乐 · 在线源',
        'badge': '官方直连',
        'desc': '主流开放曲库，支持原生高品质 MP3 流与声学专辑匹配',
        'icon': Icons.cloud_queue_rounded,
        'color': const Color(0xFFEF4444),
      },
      {
        'id': 'qq-online',
        'name': 'QQ音乐 · 在线源',
        'badge': '腾讯音乐',
        'desc': '覆盖广泛版权曲库与热门流行金曲，支持高品质流媒体解析',
        'icon': Icons.music_note_rounded,
        'color': const Color(0xFF059669),
      },
      {
        'id': 'kugou-online',
        'name': '酷狗音乐 · 在线源',
        'badge': '伴奏海量',
        'desc': '收录丰富中文经典与原版伴奏，极速高保真流直连',
        'icon': Icons.graphic_eq_rounded,
        'color': const Color(0xFF0EA5E9),
      },
      {
        'id': 'migu-online',
        'name': '咪咕音乐 · 高音质源',
        'badge': '运营商无损',
        'desc': '传统运营商特权曲库，支持高码率正版原生音轨解析',
        'icon': Icons.surround_sound_rounded,
        'color': const Color(0xFFF59E0B),
      },
      {
        'id': 'mellow-preset',
        'name': '润音官方 · 纯净保真源',
        'badge': '声学基准',
        'desc': '润音原生母带高保真音轨，零依赖永不失效，纯净声学享受',
        'icon': Icons.spa_rounded,
        'color': const Color(0xFF8B5CF6),
      },
      ...customScripts.map((cs) => {
        'id': 'lx-${cs.id}',
        'name': '${cs.name} · 落雪脚本源',
        'badge': '自定义扩展',
        'desc': cs.description.isNotEmpty ? cs.description : '用户在音源管理中导入的落雪自定义扩展脚本',
        'icon': Icons.code_rounded,
        'color': const Color(0xFFEC4899),
      }),
    ];

    return MellowResponsiveDialogShell(
      maxWidth: 520,
      maxHeight: math.min(620, screenH * 0.8),
      scrollable: false,
      contentPadding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MellowDialogHeader(
            icon: Icons.swap_calls_rounded,
            title: '主动切换播放音源',
            subtitle: '正在播放：「${widget.track.title}」 - ${widget.track.artist}',
            theme: theme,
            onClose: () => Navigator.of(context).pop(),
          ),
          const SizedBox(height: 14),

          Text(
            '选择目标音频源（切换后将保持当前进度平滑重播）：',
            style: TextStyle(fontSize: 12.5, color: theme.textMuted),
          ),
          const SizedBox(height: 12),

          Flexible(
            child: ListView.builder(
              controller: _scrollController,
              itemCount: sources.length,
              itemBuilder: (context, idx) {
                final s = sources[idx];
                final id = s['id'] as String;
                final name = s['name'] as String;
                final badge = s['badge'] as String;
                final desc = s['desc'] as String;
                final icon = s['icon'] as IconData;
                final color = s['color'] as Color;
                final matchKey = id
                    .replaceAll('-sq', '')
                    .replaceAll('-online', '')
                    .replaceAll('-preview', '')
                    .replaceAll('-preset', '')
                    .toLowerCase();
                final isCurrent = currentSource.toLowerCase().contains(matchKey);
                final isTarget = _switchingTarget == id;

                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: SoftCard(
                    padding: const EdgeInsets.all(14),
                    borderRadius: MellowRadii.borderR16,
                    onTap: (_isSwitching || isCurrent)
                        ? null
                        : () async {
                            final navigator = Navigator.of(context);
                            final messenger = ScaffoldMessenger.of(context);
                            setState(() {
                              _isSwitching = true;
                              _switchingTarget = id;
                            });
                            bool ok = false;
                            try {
                              ok = await player.switchSource(widget.track, id);
                            } catch (e) {
                              debugPrint('切换音源异常: $e');
                            }
                            if (!mounted) return;
                            navigator.pop();
                            messenger.showSnackBar(
                              SnackBar(
                                content: Text(ok
                                    ? '已成功切换至【${AudioPlayerService.formatSourceDisplayName(id)}】'
                                    : '切换失败，该源未匹配到「${widget.track.title}」有效音频'),
                                duration: const Duration(seconds: 2),
                              ),
                            );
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
                                      color: theme.textPrimary,
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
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
                                style: TextStyle(fontSize: 11, color: theme.textMuted),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (isTarget && _isSwitching)
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor),
                          )
                        else if (isCurrent)
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.15),
                              borderRadius: MellowRadii.borderPill,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.check_rounded, size: 12, color: theme.accentColor),
                                const SizedBox(width: 3),
                                Text(
                                  '生效中',
                                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: theme.accentColor),
                                ),
                              ],
                            ),
                          )
                        else
                          Icon(Icons.chevron_right_rounded, size: 18, color: theme.textMuted),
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
  }
}
