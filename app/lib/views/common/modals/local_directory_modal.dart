import 'dart:io' show Directory, Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import 'local_scan_wizard_modal.dart';
import 'modal_shell.dart';

export 'local_scan_wizard_modal.dart';

/// 本地音频目录手动输入与扫描弹窗（独立 StatefulWidget，确保 Controller/FocusNode 安全销毁）
class LocalScanDirectoryModal extends StatefulWidget {
  final Future<String?> Function()? onPickNativeDirectory;

  const LocalScanDirectoryModal({
    super.key,
    this.onPickNativeDirectory,
  });

  @override
  State<LocalScanDirectoryModal> createState() => _LocalScanDirectoryModalState();
}

class _LocalScanDirectoryModalState extends State<LocalScanDirectoryModal> {
  late final TextEditingController _textController;
  final FocusNode _focusNode = FocusNode();
  late final String _defaultMusicDir;
  late final String _secondaryDir;
  bool _isScanning = false;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    final home = kIsWeb
        ? ''
        : (Platform.environment['HOME'] ??
            Platform.environment['USERPROFILE'] ??
            '');
    final isWin = !kIsWeb && Platform.isWindows;
    _defaultMusicDir = isWin
        ? 'C:\\Users\\Public\\Music'
        : (home.isNotEmpty ? '$home/Music' : '/Users/Shared');
    _secondaryDir = isWin
        ? 'E:\\Music\\Lossless'
        : (home.isNotEmpty ? '$home/Downloads' : '/tmp');
    _textController = TextEditingController(text: _defaultMusicDir);
  }

  @override
  void dispose() {
    _textController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _pickFromSystem() async {
    if (widget.onPickNativeDirectory == null) return;
    final picked = await widget.onPickNativeDirectory!.call();
    if (!mounted) return;
    if (picked != null && picked.trim().isNotEmpty) {
      _textController.text = picked.trim();
      setState(() => _errorMsg = null);
    }
  }

  Future<void> _openScanWizard() async {
    if (_isScanning) return;
    final navigator = Navigator.of(context);
    final count = await LocalScanWizardModal.show(
      context,
      onPickNativeDirectory: widget.onPickNativeDirectory,
    );
    if (!mounted) return;
    if (count != null) {
      navigator.pop(count);
    }
  }

  Future<void> _submitScan() async {
    final path = _textController.text.trim();
    if (path.isEmpty) {
      setState(() => _errorMsg = '请输入有效的文件夹路径');
      return;
    }

    if (!kIsWeb) {
      final dir = Directory(path);
      if (!await dir.exists()) {
        if (!mounted) return;
        setState(() => _errorMsg = '目录不存在或无法访问，请检查路径: $path');
        return;
      }
    }

    if (!mounted) return;
    setState(() {
      _isScanning = true;
      _errorMsg = null;
    });

    final player = context.read<AudioPlayerService>();
    final messenger = ScaffoldMessenger.maybeOf(context);
    final navigator = Navigator.of(context);
    final count = await player.scanLocalDirectory(path);
    if (!mounted) return;
    navigator.pop(count);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text(count > 0 ? '扫描完成！成功载入 $count 首本地歌曲' : '扫描完成，未发现新支持的音频文件'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isWin = !kIsWeb && Platform.isWindows;

    return MellowResponsiveDialogShell(
      maxWidth: 480,
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: MellowStickyDialogLayout(
        spacing: 18,
        compactSpacing: 10,
        header: MellowDialogHeader(
          icon: Icons.folder_open_rounded,
          title: '扫描本地音频目录',
          subtitle: '支持 FLAC、WAV、MP3、OGG、M4A、AAC、APE、OPUS 等 16 种音频与同名 .lrc 歌词',
          theme: theme,
          onClose: () => Navigator.of(context).pop(),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RecessedWell(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              borderRadius: MellowRadii.borderR12,
              child: Row(
                children: [
                  Icon(Icons.folder_rounded, size: 18, color: theme.accentColor),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _textController,
                      focusNode: _focusNode,
                      enabled: !_isScanning,
                      scrollPadding: const EdgeInsets.only(bottom: 100),
                      style: TextStyle(color: theme.textPrimary, fontSize: 13.5),
                      decoration: InputDecoration(
                        hintText: isWin
                            ? '输入文件夹绝对路径，如 C:\\Users\\Music'
                            : '输入文件夹绝对路径，如 /Users/xxx/Music',
                        hintStyle: TextStyle(color: theme.textMuted, fontSize: 12.5),
                        border: InputBorder.none,
                        isDense: true,
                      ),
                      onSubmitted: (_) => _isScanning ? null : _submitScan(),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ActionChip(
                  label: const Text('默认音乐库', style: TextStyle(fontSize: 11.5)),
                  onPressed: _isScanning
                      ? null
                      : () {
                          _textController.text = _defaultMusicDir;
                          setState(() => _errorMsg = null);
                        },
                ),
                ActionChip(
                  label: Text(isWin ? '示例演示目录' : '下载目录', style: const TextStyle(fontSize: 11.5)),
                  onPressed: _isScanning
                      ? null
                      : () {
                          _textController.text = _secondaryDir;
                          setState(() => _errorMsg = null);
                        },
                ),
                if (widget.onPickNativeDirectory != null)
                  ActionChip(
                    avatar: Icon(Icons.drive_folder_upload_rounded, size: 15, color: theme.accentColor),
                    label: const Text('系统目录选择器', style: TextStyle(fontSize: 11.5)),
                    onPressed: _isScanning ? null : _pickFromSystem,
                  ),
                ActionChip(
                  avatar: Icon(Icons.radar_rounded, size: 15, color: theme.accentColor),
                  label: const Text('深度扫描筛选向导', style: TextStyle(fontSize: 11.5)),
                  onPressed: _isScanning ? null : _openScanWizard,
                ),
              ],
            ),
            if (_errorMsg != null) ...[
              const SizedBox(height: 10),
              Text(
                _errorMsg!,
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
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
                onTap: _isScanning ? null : () => Navigator.of(context).pop(),
              ),
              SoftButton(
                label: _isScanning ? '正在扫描...' : '开始扫描',
                icon: _isScanning ? Icons.hourglass_top_rounded : Icons.search_rounded,
                isActive: true,
                onTap: _isScanning ? null : _submitScan,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
