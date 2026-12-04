import 'dart:io' show Platform;
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import '../../../core/audio/local_music_service.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import 'modal_shell.dart';

/// 跨端通用「本地歌曲深度扫描向导」弹窗
///
/// 支持两阶段交互：
/// 1. 配置区：扫描目录管理（原生选择器 / 手动输入路径 / macOS 沙箱提示）、
///    白名单/黑名单模式切换、16 种音频后缀多选胶囊、自定义后缀输入框、最小体积/最短时长胶囊；
/// 2. 扫描预览区：实时进度反馈、按文件夹胶囊排除目录、按后缀筛选、关键词搜索、
///    全选 / 反选 / 仅选无损 / 「导入已勾选 (N 首)」批量去重入库。
class LocalScanWizardModal extends StatefulWidget {
  final Future<String?> Function()? onPickNativeDirectory;
  final void Function(int importedCount)? onImported;
  final bool forceShowMacOsSandboxHint;
  final List<String>? debugScanDirectories;
  final bool? debugIncludeSystemDirectories;

  const LocalScanWizardModal({
    super.key,
    this.onPickNativeDirectory,
    this.onImported,
    this.forceShowMacOsSandboxHint = false,
    this.debugScanDirectories,
    this.debugIncludeSystemDirectories,
  });

  static Future<int?> show(
    BuildContext context, {
    Future<String?> Function()? onPickNativeDirectory,
    void Function(int importedCount)? onImported,
  }) {
    return showDialog<int>(
      context: context,
      builder: (_) => LocalScanWizardModal(
        onPickNativeDirectory: onPickNativeDirectory,
        onImported: onImported,
      ),
    );
  }

  @override
  State<LocalScanWizardModal> createState() => _LocalScanWizardModalState();
}

class _LocalScanWizardModalState extends State<LocalScanWizardModal> {
  static const List<({int bytes, String label})> _sizePresets = [
    (bytes: 0, label: '不限大小'),
    (bytes: 64 * 1024, label: '≥ 64 KB'),
    (bytes: 256 * 1024, label: '≥ 256 KB'),
    (bytes: 512 * 1024, label: '≥ 512 KB'),
    (bytes: 1024 * 1024, label: '≥ 1 MB'),
    (bytes: 2 * 1024 * 1024, label: '≥ 2 MB'),
  ];

  static const List<({int seconds, String label})> _durationPresets = [
    (seconds: 0, label: '不限时长'),
    (seconds: 5, label: '≥ 5 秒'),
    (seconds: 15, label: '≥ 15 秒'),
    (seconds: 30, label: '≥ 30 秒'),
    (seconds: 60, label: '≥ 60 秒'),
  ];

  final LocalMusicService _localService = LocalMusicService.instance;
  final TextEditingController _manualPathCtrl = TextEditingController();
  final TextEditingController _customExtCtrl = TextEditingController();
  final TextEditingController _previewSearchCtrl = TextEditingController();

  late LocalScanFilterConfig _config;
  int _step = 0; // 0: 扫描配置区, 1: 扫描预览区
  bool _showManualInput = false;
  bool _isScanning = false;
  bool _isImporting = false;
  bool _hasScannedOnce = false;
  String? _configMessage;
  int _scanProgressCount = 0;
  String _scanCurrentDir = '';

  List<LocalScanCandidate> _candidates = [];
  final Set<String> _excludedFolders = {};
  String? _previewExtFilter; // null 表示全部后缀
  String _previewQuery = '';
  int _scanGeneration = 0;

  @override
  void initState() {
    super.initState();
    _config = _localService.getFilterConfig();
  }

  @override
  void dispose() {
    _scanGeneration++;
    _manualPathCtrl.dispose();
    _customExtCtrl.dispose();
    _previewSearchCtrl.dispose();
    super.dispose();
  }

  bool get _isMacOsPlatform {
    if (widget.forceShowMacOsSandboxHint) return true;
    return !kIsWeb && Platform.isMacOS;
  }

  Future<void> _persistConfig(LocalScanFilterConfig next) async {
    setState(() => _config = next);
    await _localService.saveFilterConfig(next);
  }

  Future<void> _handlePickFolder() async {
    final picker =
        widget.onPickNativeDirectory ?? _localService.pickMusicDirectory;
    final picked = await picker();
    if (!mounted) return;
    if (picked != null && picked.trim().isNotEmpty) {
      final added = await _localService.addScanDirectory(picked.trim());
      if (!mounted) return;
      setState(() {
        _configMessage = added
            ? '已添加扫描目录: ${picked.trim()}'
            : '目录已在列表中: ${picked.trim()}';
      });
    } else if (kIsWeb) {
      setState(() {
        _configMessage = 'Web 端不支持直接读取本地文件系统路径';
      });
    }
  }

  Future<void> _handleAddManualPath() async {
    final raw = _manualPathCtrl.text.trim();
    if (raw.isEmpty) {
      setState(() => _configMessage = '请输入有效的文件路径');
      return;
    }
    final added = await _localService.addScanDirectory(raw);
    if (!mounted) return;
    if (added) {
      _manualPathCtrl.clear();
      setState(() {
        _showManualInput = false;
        _configMessage = '已添加目录: $raw';
      });
    } else {
      setState(() => _configMessage = '该目录已存在于扫描列表');
    }
  }

  Future<void> _handleRemoveDirectory(String dir) async {
    await _localService.removeScanDirectory(dir);
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _handleAddCustomExtensions() async {
    final parsed =
        LocalScanFilterConfig.parseCustomExtensions(_customExtCtrl.text);
    if (parsed.isEmpty) {
      setState(() => _configMessage = '请输入有效后缀（如 .wv、tak，支持逗号或空格分隔）');
      return;
    }
    final updated = <String>[..._config.customExtensions];
    for (final ext in parsed) {
      if (!updated.contains(ext)) {
        updated.add(ext);
      }
    }
    _customExtCtrl.clear();
    await _persistConfig(_config.copyWith(customExtensions: updated));
    if (mounted) {
      setState(() => _configMessage = '已添加自定义后缀: ${parsed.join(', ')}');
    }
  }

  Future<void> _handleRemoveCustomExtension(String ext) async {
    final updated =
        _config.customExtensions.where((e) => e != ext).toList(growable: false);
    await _persistConfig(_config.copyWith(customExtensions: updated));
  }

  Future<void> _togglePresetExtension(String ext) async {
    final nextSet = Set<String>.from(_config.selectedExtensions);
    if (nextSet.contains(ext)) {
      nextSet.remove(ext);
    } else {
      nextSet.add(ext);
    }
    await _persistConfig(_config.copyWith(selectedExtensions: nextSet));
  }

  Future<void> _startDeepScan() async {
    final gen = ++_scanGeneration;
    setState(() {
      _step = 1;
      _isScanning = true;
      _hasScannedOnce = true;
      _scanProgressCount = 0;
      _scanCurrentDir = '正在准备扫描引擎...';
      _candidates = [];
      _excludedFolders.clear();
      _previewExtFilter = null;
    });

    await _localService.saveFilterConfig(_config);
    final results = await _localService.scanCandidates(
      config: _config,
      directories: widget.debugScanDirectories,
      includeSystemDirectories: widget.debugIncludeSystemDirectories,
      onProgress: (count, currentDir) {
        if (!mounted || gen != _scanGeneration) return;
        setState(() {
          _scanProgressCount = count;
          _scanCurrentDir = currentDir;
        });
      },
    );

    if (!mounted || gen != _scanGeneration) return;
    setState(() {
      _candidates = results;
      _isScanning = false;
      _scanProgressCount = results.length;
    });
  }

  List<LocalScanCandidate> get _nonExcludedCandidates {
    if (_excludedFolders.isEmpty) return _candidates;
    return _candidates
        .where((c) => !_excludedFolders.contains(c.folderPath))
        .toList(growable: false);
  }

  List<LocalScanCandidate> get _visibleCandidates {
    final query = _previewQuery.trim().toLowerCase();
    return _nonExcludedCandidates.where((c) {
      if (_previewExtFilter != null && c.extension != _previewExtFilter) {
        return false;
      }
      if (query.isNotEmpty) {
        final matchTitle = c.track.title.toLowerCase().contains(query);
        final matchArtist = c.track.artist.toLowerCase().contains(query);
        final matchAlbum = c.track.album.toLowerCase().contains(query);
        final matchPath = c.filePath.toLowerCase().contains(query);
        if (!matchTitle && !matchArtist && !matchAlbum && !matchPath) {
          return false;
        }
      }
      return true;
    }).toList(growable: false);
  }

  List<LocalScanCandidate> get _selectedForImport {
    return _nonExcludedCandidates
        .where((c) => c.selected)
        .toList(growable: false);
  }

  void _selectAllVisible() {
    final visiblePaths = {for (final c in _visibleCandidates) c.filePath};
    setState(() {
      for (final c in _candidates) {
        if (visiblePaths.contains(c.filePath)) {
          c.selected = true;
        }
      }
    });
  }

  void _invertVisibleSelection() {
    final visiblePaths = {for (final c in _visibleCandidates) c.filePath};
    setState(() {
      for (final c in _candidates) {
        if (visiblePaths.contains(c.filePath)) {
          c.selected = !c.selected;
        }
      }
    });
  }

  void _selectLosslessOnlyVisible() {
    final visiblePaths = {for (final c in _visibleCandidates) c.filePath};
    setState(() {
      for (final c in _candidates) {
        if (visiblePaths.contains(c.filePath)) {
          c.selected = c.isLossless;
        }
      }
    });
  }

  Future<void> _handleImportSelected() async {
    if (_isImporting || _isScanning) return;
    final toImport = _selectedForImport;
    if (toImport.isEmpty) return;

    setState(() => _isImporting = true);
    final imported = await _localService.importCandidates(toImport);
    if (!mounted) return;
    setState(() => _isImporting = false);

    widget.onImported?.call(imported);
    final navigator = Navigator.of(context);
    showMellowToast(
      context,
      imported > 0
          ? '成功导入 $imported 首本地音频（已自动去重）'
          : '所选 ${toImport.length} 首曲目均已在本地曲库中',
      icon: Icons.library_music_rounded,
    );
    navigator.pop(imported);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final screenSize = MediaQuery.sizeOf(context);
    final isCompact = screenSize.width < 600;
    final selectedImportCount = _selectedForImport.length;

    return MellowResponsiveDialogShell(
      maxWidth: 780,
      maxHeightFactor: 0.90,
      scrollable: false,
      contentPadding: EdgeInsets.all(isCompact ? 16 : 22),
      child: MellowStickyDialogLayout(
        spacing: isCompact ? 12 : 16,
        compactSpacing: 10,
        header: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            MellowDialogHeader(
              icon: Icons.radar_rounded,
              title: '本地歌曲深度扫描向导',
              subtitle: _step == 0
                  ? '自定义目录、16 种音频后缀规则及防碎片体积时长过滤'
                  : '按文件夹或格式精筛候选曲目，支持一键无损筛选与批量去重入库',
              theme: theme,
              onClose: () => Navigator.of(context).pop(),
            ),
            const SizedBox(height: 12),
            _buildStepTabs(theme),
          ],
        ),
        body: _step == 0
            ? _buildConfigBody(theme, isCompact)
            : _buildPreviewBody(theme, screenSize, isCompact),
        footer: _buildFooter(theme, selectedImportCount),
      ),
    );
  }

  Widget _buildStepTabs(ThemeProvider theme) {
    return RecessedWell(
      padding: const EdgeInsets.all(4),
      borderRadius: MellowRadii.borderPill,
      child: Row(
        children: [
          Expanded(
            child: _StepTabItem(
              label: '1. 扫描规则与目录',
              icon: Icons.tune_rounded,
              isActive: _step == 0,
              theme: theme,
              onTap: _isScanning ? null : () => setState(() => _step = 0),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _StepTabItem(
              label: _hasScannedOnce
                  ? '2. 扫描预览 (${_nonExcludedCandidates.length})'
                  : '2. 扫描结果预览',
              icon: Icons.playlist_add_check_rounded,
              isActive: _step == 1,
              theme: theme,
              onTap: () {
                if (_step == 1) return;
                if (!_hasScannedOnce) {
                  _startDeepScan();
                } else {
                  setState(() => _step = 1);
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConfigBody(ThemeProvider theme, bool isCompact) {
    final isDark = theme.isDarkMode;
    return ListenableBuilder(
      listenable: _localService,
      builder: (context, _) {
        final configuredDirs = _localService.scannedDirectories;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 1. 扫描目录管理
            SoftCard(
              padding: EdgeInsets.all(isCompact ? 14 : 16),
              borderRadius: MellowRadii.borderR16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.folder_copy_rounded,
                              size: 18, color: theme.accentColor),
                          const SizedBox(width: 8),
                          Text(
                            '扫描目录管理 (${configuredDirs.length})',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: theme.textPrimary,
                            ),
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          SoftButton(
                            label: '+ 选择文件夹',
                            icon: Icons.create_new_folder_rounded,
                            iconSize: 16,
                            isPill: true,
                            isActive: true,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 7),
                            onTap: _handlePickFolder,
                          ),
                          SoftButton(
                            label: '手动输入路径',
                            icon: Icons.edit_location_alt_rounded,
                            iconSize: 16,
                            isPill: true,
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 7),
                            onTap: () => setState(
                                () => _showManualInput = !_showManualInput),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (_isMacOsPlatform) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 9),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF59E0B).withValues(
                            alpha: isDark ? 0.14 : 0.10),
                        borderRadius: MellowRadii.borderR12,
                        border: Border.all(
                          color: const Color(0xFFF59E0B).withValues(alpha: 0.35),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Icon(Icons.security_rounded,
                              size: 16, color: Color(0xFFD97706)),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'macOS 沙箱授权提示：首次扫描「下载 (Downloads)」或桌面目录时，请通过「+ 选择文件夹」进行系统授权，未授权目录将在扫描时自动安全跳过。',
                              style: TextStyle(
                                fontSize: 11.5,
                                height: 1.4,
                                color: isDark
                                    ? const Color(0xFFFCD34D)
                                    : const Color(0xFF92400E),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (_showManualInput) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: RecessedWell(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 4),
                            borderRadius: MellowRadii.borderR12,
                            child: TextField(
                              controller: _manualPathCtrl,
                              style: TextStyle(
                                  fontSize: 13, color: theme.textPrimary),
                              decoration: InputDecoration(
                                hintText: '输入绝对目录路径，如 /Users/xxx/Music',
                                hintStyle: TextStyle(
                                    fontSize: 12, color: theme.textMuted),
                                border: InputBorder.none,
                                isDense: true,
                              ),
                              onSubmitted: (_) => _handleAddManualPath(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        SoftButton(
                          label: '添加',
                          isActive: true,
                          isPill: true,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 9),
                          onTap: _handleAddManualPath,
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 10),
                  if (configuredDirs.isEmpty)
                    Text(
                      '暂未添加自定义目录，扫描时将自动探测系统默认音乐 / 下载目录与媒体库。',
                      style: TextStyle(fontSize: 12, color: theme.textMuted),
                    )
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: configuredDirs
                          .map(
                            (dir) => InputChip(
                              avatar: Icon(Icons.folder_rounded,
                                  size: 15, color: theme.accentColor),
                              label: Text(
                                dir,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                    fontSize: 11.5, color: theme.textPrimary),
                              ),
                              deleteIcon: const Icon(Icons.close_rounded,
                                  size: 15),
                              onDeleted: () => _handleRemoveDirectory(dir),
                            ),
                          )
                          .toList(growable: false),
                    ),
                  if (_configMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _configMessage!,
                      style: TextStyle(fontSize: 11.5, color: theme.accentColor),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 2. 格式后缀筛选（白名单/黑名单 + 16 种后缀 + 自定义后缀）
            SoftCard(
              padding: EdgeInsets.all(isCompact ? 14 : 16),
              borderRadius: MellowRadii.borderR16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 10,
                    runSpacing: 8,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.audio_file_rounded,
                              size: 18, color: theme.accentColor),
                          const SizedBox(width: 8),
                          Text(
                            '格式筛选规则 (${LocalMusicService.supportedExtensions.length} 种预设)',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: theme.textPrimary,
                            ),
                          ),
                        ],
                      ),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          _ModePillButton(
                            label: '仅包含后缀（白名单）',
                            isSelected: _config.mode ==
                                LocalExtensionFilterMode.whitelist,
                            theme: theme,
                            onTap: () => _persistConfig(_config.switchMode(
                                LocalExtensionFilterMode.whitelist)),
                          ),
                          _ModePillButton(
                            label: '排除后缀（黑名单）',
                            isSelected: _config.mode ==
                                LocalExtensionFilterMode.blacklist,
                            theme: theme,
                            onTap: () => _persistConfig(_config.switchMode(
                                LocalExtensionFilterMode.blacklist)),
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        _config.mode == LocalExtensionFilterMode.whitelist
                            ? '白名单模式：仅扫描以下已选或自定义的音频后缀'
                            : '黑名单模式：从支持格式中排除以下已选或自定义后缀',
                        style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                      ),
                      _MiniLinkChip(
                        label: '全选',
                        theme: theme,
                        onTap: () => _persistConfig(_config.copyWith(
                          selectedExtensions: Set<String>.from(
                              LocalMusicService.supportedExtensions),
                        )),
                      ),
                      _MiniLinkChip(
                        label: '仅无损',
                        theme: theme,
                        onTap: () => _persistConfig(_config.copyWith(
                          selectedExtensions: Set<String>.from(
                              LocalMusicService.losslessExtensions),
                        )),
                      ),
                      _MiniLinkChip(
                        label: '清空',
                        theme: theme,
                        onTap: () => _persistConfig(
                            _config.copyWith(selectedExtensions: <String>{})),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: LocalMusicService.supportedExtensions.map((ext) {
                      final isSelected =
                          _config.selectedExtensions.contains(ext);
                      final isLossless =
                          LocalMusicService.isLosslessExtension(ext);
                      return _SelectablePill(
                        label: isLossless ? '$ext · SQ' : ext,
                        isSelected: isSelected,
                        isDanger: _config.mode ==
                                LocalExtensionFilterMode.blacklist &&
                            isSelected,
                        theme: theme,
                        onTap: () => _togglePresetExtension(ext),
                      );
                    }).toList(growable: false),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: RecessedWell(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 4),
                          borderRadius: MellowRadii.borderR12,
                          child: TextField(
                            controller: _customExtCtrl,
                            style: TextStyle(
                                fontSize: 12.5, color: theme.textPrimary),
                            decoration: InputDecoration(
                              hintText: '自定义后缀，如 .wv 或 tak（支持逗号/空格分隔）',
                              hintStyle: TextStyle(
                                  fontSize: 11.5, color: theme.textMuted),
                              border: InputBorder.none,
                              isDense: true,
                            ),
                            onSubmitted: (_) => _handleAddCustomExtensions(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      SoftButton(
                        label: '添加后缀',
                        icon: Icons.add_rounded,
                        iconSize: 16,
                        isPill: true,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        onTap: _handleAddCustomExtensions,
                      ),
                    ],
                  ),
                  if (_config.customExtensions.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: _config.customExtensions
                          .map(
                            (ext) => InputChip(
                              label: Text(
                                ext,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: theme.accentColor,
                                ),
                              ),
                              deleteIcon:
                                  const Icon(Icons.close_rounded, size: 14),
                              onDeleted: () =>
                                  _handleRemoveCustomExtension(ext),
                            ),
                          )
                          .toList(growable: false),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 3. 最小体积与最短时长胶囊
            SoftCard(
              padding: EdgeInsets.all(isCompact ? 14 : 16),
              borderRadius: MellowRadii.borderR16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.filter_alt_rounded,
                          size: 18, color: theme.accentColor),
                      const SizedBox(width: 8),
                      Text(
                        '体积与时长防碎片过滤',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                          color: theme.textPrimary,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text('最小文件体积',
                      style: TextStyle(fontSize: 12, color: theme.textSecondary)),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: _sizePresets
                        .map(
                          (preset) => _SelectablePill(
                            label: preset.label,
                            isSelected: _config.minBytes == preset.bytes,
                            theme: theme,
                            onTap: () => _persistConfig(
                                _config.copyWith(minBytes: preset.bytes)),
                          ),
                        )
                        .toList(growable: false),
                  ),
                  const SizedBox(height: 12),
                  Text('最短有效时长',
                      style: TextStyle(fontSize: 12, color: theme.textSecondary)),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: _durationPresets
                        .map(
                          (preset) => _SelectablePill(
                            label: preset.label,
                            isSelected:
                                _config.minDurationSec == preset.seconds,
                            theme: theme,
                            onTap: () => _persistConfig(_config.copyWith(
                                minDurationSec: preset.seconds)),
                          ),
                        )
                        .toList(growable: false),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPreviewBody(
    ThemeProvider theme,
    Size screenSize,
    bool isCompact,
  ) {
    if (_isScanning) {
      return SoftCard(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
        borderRadius: MellowRadii.borderR16,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(color: theme.accentColor),
            const SizedBox(height: 16),
            Text(
              '正在深度扫描... 已发现 $_scanProgressCount 首候选音频',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 14.5,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              _scanCurrentDir.isEmpty ? '准备就绪' : _scanCurrentDir,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: theme.textMuted),
            ),
          ],
        ),
      );
    }

    if (_candidates.isEmpty) {
      return SoftCard(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 30),
        borderRadius: MellowRadii.borderR16,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_off_rounded,
                size: 44, color: theme.textMuted.withValues(alpha: 0.6)),
            const SizedBox(height: 12),
            Text(
              '未发现符合当前筛选规则的音频文件',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 14.5,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '可返回调整扫描目录、切换后缀规则或降低体积与时长门槛后重试。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: theme.textMuted),
            ),
          ],
        ),
      );
    }

    // 统计各目录曲目数
    final folderCounts = <String, int>{};
    for (final c in _candidates) {
      folderCounts[c.folderPath] = (folderCounts[c.folderPath] ?? 0) + 1;
    }
    final sortedFolders = folderCounts.keys.toList()..sort();
    final baseNameFreq = <String, int>{};
    for (final folder in sortedFolders) {
      final bn = p.basename(folder).isNotEmpty ? p.basename(folder) : folder;
      baseNameFreq[bn] = (baseNameFreq[bn] ?? 0) + 1;
    }

    // 统计未被排除目录的后缀计数
    final nonExcluded = _nonExcludedCandidates;
    final extCounts = <String, int>{};
    for (final c in nonExcluded) {
      extCounts[c.extension] = (extCounts[c.extension] ?? 0) + 1;
    }
    final sortedExts = extCounts.keys.toList()..sort();

    final visible = _visibleCandidates;
    final visibleSelectedCount = visible.where((c) => c.selected).length;
    final listHeight =
        math.min(320.0, math.max(170.0, screenSize.height * 0.34));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 搜索框
        RecessedWell(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
          borderRadius: MellowRadii.borderPill,
          child: Row(
            children: [
              Icon(Icons.search_rounded, size: 17, color: theme.textMuted),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  controller: _previewSearchCtrl,
                  onChanged: (v) => setState(() => _previewQuery = v),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                  decoration: InputDecoration(
                    hintText: '搜索候选歌名、歌手、专辑或文件名...',
                    hintStyle:
                        TextStyle(fontSize: 12, color: theme.textMuted),
                    border: InputBorder.none,
                    isDense: true,
                  ),
                ),
              ),
              if (_previewQuery.isNotEmpty)
                IconButton(
                  icon: Icon(Icons.close_rounded,
                      size: 16, color: theme.textMuted),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    _previewSearchCtrl.clear();
                    setState(() => _previewQuery = '');
                  },
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),

        // 按文件夹胶囊排除目录（限制最大高度可滚动，避免目录多时挤压下方候选歌曲列表）
        if (sortedFolders.isNotEmpty) ...[
          Text(
            '扫描文件夹（点击胶囊可排除或恢复该目录）',
            style: TextStyle(fontSize: 11.5, color: theme.textMuted),
          ),
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 84),
            child: SingleChildScrollView(
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: sortedFolders.map((folder) {
                  final excluded = _excludedFolders.contains(folder);
                  final rawBase =
                      p.basename(folder).isNotEmpty ? p.basename(folder) : folder;
                  final parentBase = p.basename(p.dirname(folder));
                  final shortName = (baseNameFreq[rawBase] ?? 0) > 1 &&
                          parentBase.isNotEmpty &&
                          parentBase != '.' &&
                          parentBase != '/'
                      ? '$parentBase/$rawBase'
                      : rawBase;
                  return Tooltip(
                    message: folder,
                    child: _SelectablePill(
                      label: '$shortName (${folderCounts[folder]})',
                      icon: excluded
                          ? Icons.visibility_off_outlined
                          : Icons.folder_outlined,
                      isSelected: !excluded,
                      strikethrough: excluded,
                      theme: theme,
                      onTap: () {
                        setState(() {
                          if (excluded) {
                            _excludedFolders.remove(folder);
                          } else {
                            _excludedFolders.add(folder);
                          }
                          if (_previewExtFilter != null &&
                              !_nonExcludedCandidates
                                  .any((c) => c.extension == _previewExtFilter)) {
                            _previewExtFilter = null;
                          }
                        });
                      },
                    ),
                  );
                }).toList(growable: false),
              ),
            ),
          ),
          const SizedBox(height: 10),
        ],

        // 按后缀筛选胶囊
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            _SelectablePill(
              label: '全部格式 (${nonExcluded.length})',
              isSelected: _previewExtFilter == null,
              theme: theme,
              onTap: () => setState(() => _previewExtFilter = null),
            ),
            ...sortedExts.map(
              (ext) => _SelectablePill(
                label: '${ext.toUpperCase()} (${extCounts[ext]})',
                isSelected: _previewExtFilter == ext,
                theme: theme,
                onTap: () => setState(() {
                  _previewExtFilter = _previewExtFilter == ext ? null : ext;
                }),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 批量勾选快捷工具栏
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _MiniLinkChip(
                  label: '全选',
                  theme: theme,
                  onTap: visible.isEmpty ? null : _selectAllVisible,
                ),
                _MiniLinkChip(
                  label: '反选',
                  theme: theme,
                  onTap: visible.isEmpty ? null : _invertVisibleSelection,
                ),
                _MiniLinkChip(
                  label: '仅选无损',
                  theme: theme,
                  onTap: visible.isEmpty ? null : _selectLosslessOnlyVisible,
                ),
              ],
            ),
            Text(
              '当前可见 ${visible.length} 首 · 已选 $visibleSelectedCount 首',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: theme.textSecondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),

        // 候选曲目列表
        Container(
          height: listHeight,
          decoration: BoxDecoration(
            color: MellowColors.recessed(theme.isDarkMode),
            borderRadius: MellowRadii.borderR16,
            border: Border.all(
              color: MellowColors.border(theme.isDarkMode).withValues(alpha: 0.7),
              width: 0.8,
            ),
          ),
          child: visible.isEmpty
              ? Center(
                  child: Text(
                    '当前筛选条件下无匹配曲目',
                    style: TextStyle(fontSize: 12.5, color: theme.textMuted),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(8),
                  itemCount: visible.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (context, index) {
                    final item = visible[index];
                    return _CandidateRow(
                      candidate: item,
                      theme: theme,
                      isCompact: isCompact,
                      onToggle: () {
                        setState(() => item.selected = !item.selected);
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFooter(ThemeProvider theme, int selectedImportCount) {
    if (_step == 0) {
      return Align(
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
              label: '开始深度扫描',
              icon: Icons.radar_rounded,
              isActive: true,
              isPill: true,
              onTap: _startDeepScan,
            ),
          ],
        ),
      );
    }

    return Align(
      alignment: Alignment.centerRight,
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          SoftButton(
            label: '调整规则',
            icon: Icons.tune_rounded,
            onTap: _isScanning || _isImporting
                ? null
                : () => setState(() => _step = 0),
          ),
          SoftButton(
            label: '重新扫描',
            icon: Icons.refresh_rounded,
            onTap: _isScanning || _isImporting ? null : _startDeepScan,
          ),
          SoftButton(
            label: _isImporting
                ? '正在导入...'
                : '导入已勾选 ($selectedImportCount 首)',
            icon: Icons.download_done_rounded,
            isActive: selectedImportCount > 0 && !_isScanning && !_isImporting,
            isPill: true,
            onTap: selectedImportCount > 0 && !_isScanning && !_isImporting
                ? _handleImportSelected
                : null,
          ),
        ],
      ),
    );
  }
}

class _StepTabItem extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool isActive;
  final ThemeProvider theme;
  final VoidCallback? onTap;

  const _StepTabItem({
    required this.label,
    required this.icon,
    required this.isActive,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = theme.isDarkMode;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: MellowRadii.borderPill,
        child: AnimatedContainer(
          duration: MellowDurations.fast,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: isActive
                ? (isDark ? MellowColors.card(true) : Colors.white)
                : Colors.transparent,
            borderRadius: MellowRadii.borderPill,
            boxShadow: isActive
                ? (isDark ? MellowShadows.cardDark : MellowShadows.cardLight)
                : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 15,
                color: isActive ? theme.accentColor : theme.textMuted,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: isActive ? FontWeight.bold : FontWeight.w500,
                    color: isActive ? theme.textPrimary : theme.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ModePillButton extends StatelessWidget {
  final String label;
  final bool isSelected;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _ModePillButton({
    required this.label,
    required this.isSelected,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: isSelected
              ? theme.accentColor
              : theme.accentColor.withValues(alpha: 0.08),
          borderRadius: MellowRadii.borderPill,
          border: Border.all(
            color: isSelected
                ? theme.accentColor
                : theme.borderColor.withValues(alpha: 0.6),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: isSelected ? Colors.white : theme.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _SelectablePill extends StatelessWidget {
  final String label;
  final IconData? icon;
  final bool isSelected;
  final bool isDanger;
  final bool strikethrough;
  final ThemeProvider theme;
  final VoidCallback onTap;

  const _SelectablePill({
    required this.label,
    this.icon,
    required this.isSelected,
    this.isDanger = false,
    this.strikethrough = false,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final activeColor = isDanger ? const Color(0xFFEF4444) : theme.accentColor;
    final bgColor = isSelected
        ? activeColor.withValues(alpha: theme.isDarkMode ? 0.24 : 0.14)
        : (theme.isDarkMode
            ? Colors.white.withValues(alpha: 0.04)
            : Colors.black.withValues(alpha: 0.03));
    final borderColor = isSelected
        ? activeColor.withValues(alpha: 0.75)
        : theme.borderColor.withValues(alpha: 0.55);

    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: MellowRadii.borderPill,
          border: Border.all(color: borderColor, width: 0.9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(
                icon,
                size: 13,
                color: isSelected ? activeColor : theme.textMuted,
              ),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal,
                color: isSelected ? activeColor : theme.textSecondary,
                decoration: strikethrough ? TextDecoration.lineThrough : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MiniLinkChip extends StatelessWidget {
  final String label;
  final ThemeProvider theme;
  final VoidCallback? onTap;

  const _MiniLinkChip({
    required this.label,
    required this.theme,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: MellowRadii.borderPill,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: theme.accentColor.withValues(alpha: 0.1),
          borderRadius: MellowRadii.borderPill,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: onTap != null ? theme.accentColor : theme.textMuted,
          ),
        ),
      ),
    );
  }
}

class _CandidateRow extends StatelessWidget {
  final LocalScanCandidate candidate;
  final ThemeProvider theme;
  final bool isCompact;
  final VoidCallback onToggle;

  const _CandidateRow({
    required this.candidate,
    required this.theme,
    required this.isCompact,
    required this.onToggle,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = theme.isDarkMode;
    final folderName = p.basename(candidate.folderPath);
    final durationStr = candidate.track.duration > Duration.zero
        ? ' · ${candidate.track.formattedDuration}'
        : '';
    final extBadge = candidate.extension.replaceFirst('.', '').toUpperCase();

    return Material(
      color: MellowColors.card(isDark),
      borderRadius: MellowRadii.borderR12,
      child: InkWell(
        onTap: onToggle,
        borderRadius: MellowRadii.borderR12,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: MellowRadii.borderR12,
            border: Border.all(
              color: candidate.selected
                  ? theme.accentColor.withValues(alpha: 0.45)
                  : MellowColors.border(isDark).withValues(alpha: 0.45),
              width: 0.8,
            ),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 24,
                height: 24,
                child: Checkbox(
                  value: candidate.selected,
                  activeColor: theme.accentColor,
                  onChanged: (_) => onToggle(),
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            candidate.track.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: theme.textPrimary,
                            ),
                          ),
                        ),
                        if (candidate.alreadyInLibrary) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: theme.textMuted.withValues(alpha: 0.16),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              '已在库',
                              style: TextStyle(
                                  fontSize: 9.5, color: theme.textMuted),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${candidate.track.artist} · $folderName',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: candidate.isLossless
                          ? theme.accentColor.withValues(alpha: 0.15)
                          : theme.textMuted.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      candidate.isLossless ? '$extBadge · SQ' : extBadge,
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: candidate.isLossless
                            ? theme.accentColor
                            : theme.textSecondary,
                      ),
                    ),
                  ),
                  if (!isCompact || candidate.sizeBytes > 0) ...[
                    const SizedBox(height: 2),
                    Text(
                      '${LocalMusicService.formatBytesLabel(candidate.sizeBytes)}$durationStr',
                      style: TextStyle(fontSize: 10, color: theme.textMuted),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
