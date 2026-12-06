import 'dart:math' as math;
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../core/services/version_check_service.dart';
import '../../design_system/soft_button.dart';
import '../../design_system/theme_provider.dart';
import '../../design_system/tokens.dart';

/// Modern Soft UI 极具科技感与温度的跨端新版本更新弹窗
class UpdateDialog extends StatefulWidget {
  final AppVersionInfo info;

  const UpdateDialog({
    super.key,
    required this.info,
  });

  /// 便捷呼出更新弹窗
  static Future<void> show(BuildContext context, AppVersionInfo info) {
    return showDialog<void>(
      context: context,
      barrierDismissible: !info.isForceUpdate,
      builder: (_) => UpdateDialog(info: info),
    );
  }

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog>
    with WidgetsBindingObserver {
  final VersionCheckService _versionService = VersionCheckService();
  final ScrollController _notesScrollController = ScrollController();

  CancelToken? _cancelToken;
  bool _isProcessing = false;
  bool _isFinished = false;
  double _progress = 0.0;
  String _statusText = '准备就绪';
  String? _errorDetail;
  bool _hasError = false;
  bool _movedToBackground = false;
  bool _awaitingInstallPermissionResume = false;
  bool _isResumingAfterPermission = false;
  bool _isMacDmgOpened = false;
  bool _isResolvingBrowserUrl = false;
  DateTime? _lastProgressUiAt;
  DateTime? _speedSampleAt;
  int _speedSampleBytes = 0;
  double _smoothedBytesPerSec = 0.0;
  String? _transferMetricsText;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final running = _versionService.activeDownload.value;
    if (running != null &&
        running.info.versionCode == widget.info.versionCode) {
      _movedToBackground = true;
      _cancelToken = running.cancelToken;
      _isProcessing = true;
      _progress = running.progress;
      _statusText = _formatProgressText();
      _transferMetricsText = _buildTransferMetrics(
        running.progress,
        running.speedText,
        DateTime.now(),
      );
      _versionService.activeDownload.addListener(_onBackgroundProgress);
    } else {
      final lastErr = _versionService.lastDownloadError;
      if (_versionService.lastDownloadVersionCode == widget.info.versionCode &&
          lastErr is PlatformException &&
          lastErr.code == 'INSTALL_PERMISSION_REQUIRED') {
        _assignInstallPermissionRequiredState(lastErr);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed &&
        _awaitingInstallPermissionResume &&
        !_isResumingAfterPermission &&
        !_isProcessing &&
        mounted) {
      _awaitingInstallPermissionResume = false;
      _isResumingAfterPermission = true;
      _startUpdate(isAutoResume: true);
    }
  }

  String _formatProgressText() => '正在高速下载升级包...';

  String _formatTransferSize(int bytes) {
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String? _formatTransferRate(double bytesPerSec) {
    if (bytesPerSec >= 1024 * 1024) {
      return '${(bytesPerSec / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    if (bytesPerSec >= 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    }
    if (bytesPerSec > 0) {
      return '${bytesPerSec.toStringAsFixed(0)} B/s';
    }
    return null;
  }

  String? _buildTransferMetrics(
    double progress,
    String? externalSpeedText,
    DateTime now,
  ) {
    final trimmedSpeed = externalSpeedText?.trim();
    if (trimmedSpeed != null &&
        trimmedSpeed.isNotEmpty &&
        trimmedSpeed.contains('/s') &&
        trimmedSpeed.contains(' / ')) {
      return trimmedSpeed;
    }

    final totalBytes =
        _versionService.resolvePlatformInfo(widget.info)?.fileSize ?? 0;
    if (totalBytes <= 0) {
      return (trimmedSpeed != null && trimmedSpeed.isNotEmpty)
          ? trimmedSpeed
          : null;
    }

    final downloadedBytes = (progress.clamp(0.0, 1.0) * totalBytes).round();
    if (_speedSampleAt == null) {
      _speedSampleAt = now;
      _speedSampleBytes = downloadedBytes;
    } else {
      final deltaMs = now.difference(_speedSampleAt!).inMilliseconds;
      if (deltaMs >= 300 && downloadedBytes > _speedSampleBytes) {
        final instantBps =
            (downloadedBytes - _speedSampleBytes) / (deltaMs / 1000.0);
        _smoothedBytesPerSec = _smoothedBytesPerSec > 0
            ? _smoothedBytesPerSec * 0.55 + instantBps * 0.45
            : instantBps;
        _speedSampleAt = now;
        _speedSampleBytes = downloadedBytes;
      }
    }

    String? ratePart;
    if (trimmedSpeed != null &&
        trimmedSpeed.isNotEmpty &&
        trimmedSpeed.contains('/s')) {
      ratePart = trimmedSpeed;
    } else {
      ratePart = _formatTransferRate(_smoothedBytesPerSec);
    }

    final sizePart =
        '${_formatTransferSize(downloadedBytes)} / ${_formatTransferSize(totalBytes)}';
    return ratePart != null ? '$sizePart · $ratePart' : sizePart;
  }

  void _applyThrottledProgress(double progress, String? speedText) {
    if (!mounted) return;
    final now = DateTime.now();
    final isFirst = _lastProgressUiAt == null;
    final isDone = progress >= 1.0;
    final elapsedMs = _lastProgressUiAt == null
        ? 80
        : now.difference(_lastProgressUiAt!).inMilliseconds;
    if (!isFirst && !isDone && elapsedMs < 80) {
      return;
    }
    _lastProgressUiAt = now;
    final metrics = isDone
        ? null
        : _buildTransferMetrics(progress, speedText, now);
    setState(() {
      _progress = progress;
      _transferMetricsText = metrics;
      if (isDone) {
        _statusText = '校验通过，正在唤起系统安装器...';
      } else {
        _statusText = _formatProgressText();
      }
    });
  }

  String _formatErrorSummary(Object error) {
    if (error is PlatformException) {
      final msg = error.message?.trim();
      if (msg != null && msg.isNotEmpty) return msg;
      return '安装调度失败 (${error.code})';
    }
    if (error is DioException) {
      final code = error.response?.statusCode;
      if (code != null) {
        return '下载请求异常 (HTTP $code)，可重试或使用浏览器下载';
      }
      final msg = error.message?.trim();
      if (msg != null && msg.isNotEmpty) {
        return '网络异常: $msg';
      }
      return '网络连接中断 (${error.type.name})，可重试或使用浏览器下载';
    }
    final cleaned = error
        .toString()
        .replaceFirst(RegExp(r'^(Exception|StateError|UnsupportedError):\s*'), '')
        .trim();
    return cleaned.isNotEmpty ? cleaned : '下载或安装失败，请使用浏览器下载';
  }

  void _assignInstallPermissionRequiredState(PlatformException error) {
    _isProcessing = false;
    _isFinished = false;
    _isResumingAfterPermission = false;
    _hasError = true;
    _movedToBackground = false;
    _transferMetricsText = null;
    _awaitingInstallPermissionResume = true;
    _progress = 1.0;
    _statusText = '需要开启“允许安装未知应用”权限';
    _errorDetail = (error.message != null && error.message!.trim().isNotEmpty)
        ? '${error.message!.trim()}（授权后切回润音将自动继续安装）'
        : '请在系统设置开启允许安装未知来源应用，返回应用后将自动继续安装';
  }

  void _applyFailureState(Object error) {
    if (error is PlatformException &&
        error.code == 'INSTALL_PERMISSION_REQUIRED') {
      setState(() {
        _assignInstallPermissionRequiredState(error);
      });
      return;
    }
    final summary = _formatErrorSummary(error);
    setState(() {
      _isProcessing = false;
      _isFinished = false;
      _isResumingAfterPermission = false;
      _awaitingInstallPermissionResume = false;
      _hasError = true;
      _movedToBackground = false;
      _transferMetricsText = null;
      _statusText = summary;
      _errorDetail = summary;
    });
  }

  void _onBackgroundProgress() {
    if (!mounted) return;
    final running = _versionService.activeDownload.value;
    if (running == null) {
      _versionService.activeDownload.removeListener(_onBackgroundProgress);
      final service = VersionCheckService.instance;
      final lastCancelled = service.lastDownloadCancelled;
      final lastError = service.lastDownloadError;

      if (lastCancelled) {
        setState(() {
          _isProcessing = false;
          _isFinished = false;
          _hasError = false;
          _movedToBackground = false;
          _errorDetail = null;
          _transferMetricsText = null;
          _progress = 0.0;
          _statusText = '准备就绪';
        });
        return;
      }

      if (lastError != null) {
        _applyFailureState(lastError);
        return;
      }

      service.clearLastDownloadError();
      final isMac = _versionService.isMacOsPlatform;
      final isBrowser = _versionService.isIosPlatform ||
          _versionService.resolvePlatformInfo(widget.info)?.installMode ==
              'browser';
      setState(() {
        _isProcessing = false;
        _progress = 1.0;
        _isFinished = true;
        _hasError = false;
        _errorDetail = null;
        _transferMetricsText = null;
        _isMacDmgOpened = isMac;
        if (isMac) {
          _statusText = '下载完成，已打开安装包磁盘映像 (.dmg)';
        } else if (isBrowser) {
          _statusText = '已为您在浏览器打开下载页面';
        } else {
          _statusText = '下载完成，已唤起安装程序';
        }
      });
      return;
    }
    _applyThrottledProgress(running.progress, running.speedText);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _versionService.activeDownload.removeListener(_onBackgroundProgress);
    _notesScrollController.dispose();
    if (_isProcessing && !_movedToBackground) {
      _cancelToken?.cancel('用户关闭弹窗');
    }
    super.dispose();
  }

  void _moveToBackground() {
    _movedToBackground = true;
    final messenger = ScaffoldMessenger.of(context);
    Navigator.of(context).pop();
    messenger.showSnackBar(
      const SnackBar(
        content: Text('已转入后台下载，完成后会自动唤起安装'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _openInBrowser() async {
    if (_isResolvingBrowserUrl) return;
    setState(() => _isResolvingBrowserUrl = true);
    try {
      String? fastestUrl;
      try {
        fastestUrl = await VersionCheckService.instance
            .resolveFastestBrowserDownloadUrl(widget.info);
      } catch (_) {
        fastestUrl = null;
      }
      final ok = await _versionService.openReleaseInBrowser(
        info: widget.info,
        url: fastestUrl,
      );
      if (!mounted) return;
      if (!ok) {
        setState(() {
          _hasError = true;
          _errorDetail = '未能自动拉起系统浏览器，请手动访问 GitHub Releases 页面下载';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _isResolvingBrowserUrl = false);
      }
    }
  }

  Future<void> _quitOldMacApp() async {
    await _versionService.requestAppExit();
  }

  Future<void> _startUpdate({bool isAutoResume = false}) async {
    _versionService.activeDownload.removeListener(_onBackgroundProgress);
    _movedToBackground = false;
    _cancelToken = CancelToken();
    _lastProgressUiAt = null;
    _speedSampleAt = null;
    _speedSampleBytes = 0;
    _smoothedBytesPerSec = 0.0;
    setState(() {
      _isProcessing = true;
      _hasError = false;
      _isFinished = false;
      _isMacDmgOpened = false;
      _errorDetail = null;
      _transferMetricsText = null;
      _progress = isAutoResume ? 0.98 : 0.0;
      _statusText = isAutoResume
          ? '检测到已返回应用，正在自动校验并继续安装...'
          : '正在建立多节点高速连接...';
    });

    try {
      await _versionService.executePlatformUpdate(
        widget.info,
        cancelToken: _cancelToken,
        onProgress: (progress, [speedText]) =>
            _applyThrottledProgress(progress, speedText),
      );

      if (mounted) {
        _versionService.clearLastDownloadError();
        final isMac = _versionService.isMacOsPlatform;
        final isBrowser = _versionService.isIosPlatform ||
            _versionService.resolvePlatformInfo(widget.info)?.installMode ==
                'browser';
        setState(() {
          _isProcessing = false;
          _isResumingAfterPermission = false;
          _awaitingInstallPermissionResume = false;
          _isFinished = true;
          _progress = 1.0;
          _isMacDmgOpened = isMac;
          if (isMac) {
            _statusText = '已打开安装包磁盘映像 (.dmg)';
          } else if (isBrowser) {
            _statusText = '已为您在浏览器打开下载页面';
          } else {
            _statusText = '安装器已启动，请按指引完成升级';
          }
        });
      }
    } catch (e) {
      if (_cancelToken?.isCancelled == true) return;
      if (!mounted) return;
      _applyFailureState(e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final screenH = MediaQuery.sizeOf(context).height;
    final safePadding = MediaQuery.paddingOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final maxDialogH = math.max(
      260.0,
      screenH - safePadding.vertical - viewInsets.bottom - 48,
    );

    return SafeArea(
      child: PopScope(
        canPop: !widget.info.isForceUpdate,
        child: AnimatedPadding(
          duration: const Duration(milliseconds: 160),
          padding: EdgeInsets.only(bottom: viewInsets.bottom),
          child: Dialog(
            backgroundColor: Colors.transparent,
            elevation: 0,
            insetPadding:
                const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 440, maxHeight: maxDialogH),
              child: Container(
                decoration: BoxDecoration(
                  color: MellowColors.card(isDark),
                  borderRadius: MellowRadii.borderR24,
                  border: Border.all(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.1)
                        : Colors.black.withValues(alpha: 0.06),
                    width: 1,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color:
                          Colors.black.withValues(alpha: isDark ? 0.45 : 0.12),
                      blurRadius: 36,
                      offset: const Offset(0, 16),
                    ),
                  ],
                ),
                padding: const EdgeInsets.all(24),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 标题栏与版本徽章（使用 Flexible/Wrap 防窄屏溢出）
                      Row(
                        children: [
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.15),
                              borderRadius: MellowRadii.borderR12,
                            ),
                            child: Icon(Icons.rocket_launch_rounded,
                                color: theme.accentColor, size: 24),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    Text(
                                      '发现全新版本',
                                      style: TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.bold,
                                        color: MellowColors.textPrimary(isDark),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: theme.accentColor
                                            .withValues(alpha: 0.18),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        'v${widget.info.versionName}',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                          color: theme.accentColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  '发布时间: ${widget.info.publishDate}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: MellowColors.textMuted(isDark),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),

                      // 更新日志列表容器
                      Container(
                        constraints: const BoxConstraints(maxHeight: 180),
                        width: double.infinity,
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: MellowColors.recessed(isDark),
                          borderRadius: MellowRadii.borderR16,
                          border: Border.all(
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.05)
                                : Colors.black.withValues(alpha: 0.03),
                          ),
                        ),
                        child: SingleChildScrollView(
                          controller: _notesScrollController,
                          child: Text(
                            widget.info.releaseNotes.isNotEmpty
                                ? widget.info.releaseNotes
                                : '常规稳定性与性能优化提升',
                            style: TextStyle(
                              fontSize: 13,
                              height: 1.55,
                              color: MellowColors.textSecondary(isDark),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 18),

                      // 下载进度、授权引导与真实错误摘要展示区
                      if (_isProcessing || _isFinished || _hasError) ...[
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Text(
                                    _statusText,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: _awaitingInstallPermissionResume
                                          ? Colors.orangeAccent
                                          : (_hasError
                                              ? Colors.redAccent
                                              : theme.accentColor),
                                      fontWeight: FontWeight.w600,
                                    ),
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (_isProcessing &&
                                    !_isFinished &&
                                    !_hasError) ...[
                                  const SizedBox(width: 8),
                                  Text(
                                    '${(_progress * 100).toStringAsFixed(1)}%',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.bold,
                                      color: theme.accentColor,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            if (_errorDetail != null &&
                                _errorDetail != _statusText) ...[
                              const SizedBox(height: 6),
                              Text(
                                _errorDetail!,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.4,
                                  color: MellowColors.textSecondary(isDark),
                                ),
                              ),
                            ],
                            const SizedBox(height: 8),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(6),
                              child: LinearProgressIndicator(
                                value: _isFinished
                                    ? 1.0
                                    : (_hasError
                                        ? _progress.clamp(0.0, 1.0)
                                        : (_isProcessing && _progress > 0
                                            ? _progress
                                            : null)),
                                minHeight: 6,
                                backgroundColor: isDark
                                    ? Colors.white.withValues(alpha: 0.1)
                                    : Colors.black.withValues(alpha: 0.06),
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  _awaitingInstallPermissionResume
                                      ? Colors.orangeAccent
                                      : (_hasError
                                          ? Colors.redAccent
                                          : theme.accentColor),
                                ),
                              ),
                            ),
                            if (_isProcessing &&
                                !_isFinished &&
                                !_hasError &&
                                _transferMetricsText != null) ...[
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Icon(
                                    Icons.speed_rounded,
                                    size: 13,
                                    color: theme.accentColor
                                        .withValues(alpha: 0.85),
                                  ),
                                  const SizedBox(width: 5),
                                  Expanded(
                                    child: Text(
                                      _transferMetricsText!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w500,
                                        color:
                                            MellowColors.textSecondary(isDark),
                                        fontFeatures: const [
                                          FontFeature.tabularFigures()
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 16),
                      ],

                      // macOS DMG 挂载后拖拽安装引导与一键退出旧版提示
                      if (_isMacDmgOpened) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.1),
                            borderRadius: MellowRadii.borderR12,
                            border: Border.all(
                              color: theme.accentColor.withValues(alpha: 0.28),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '请将“润音”拖入右侧 Applications 文件夹完成覆盖，随后退出当前旧版并重新启动。',
                                style: TextStyle(
                                  fontSize: 12,
                                  height: 1.45,
                                  color: MellowColors.textPrimary(isDark),
                                ),
                              ),
                              const SizedBox(height: 10),
                              Align(
                                alignment: Alignment.centerRight,
                                child: SoftButton(
                                  label: '退出当前旧版',
                                  icon: Icons.power_settings_new_rounded,
                                  isPill: true,
                                  isActive: true,
                                  onTap: _quitOldMacApp,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],

                      // 底部操作按钮流（常驻提供浏览器下载保底，Wrap 自适应换行防溢出）
                      Align(
                        alignment: Alignment.centerRight,
                        child: Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          alignment: WrapAlignment.end,
                          children: [
                            SoftButton(
                              label: '浏览器下载',
                              icon: Icons.open_in_browser_rounded,
                              isPill: true,
                              onTap: _openInBrowser,
                            ),
                            if (_isProcessing && !_isFinished && !_hasError)
                              SoftButton(
                                label: '后台下载',
                                icon: Icons.downloading_rounded,
                                isPill: true,
                                onTap: _moveToBackground,
                              )
                            else if (!widget.info.isForceUpdate)
                              SoftButton(
                                label: _isFinished ? '完成' : '稍后提醒',
                                isPill: true,
                                onTap: () => Navigator.of(context).pop(),
                              ),
                            if (!_isFinished)
                              SoftButton(
                                label: _awaitingInstallPermissionResume
                                    ? '已授权，立即续装'
                                    : (_hasError
                                        ? '重试更新'
                                        : (_isProcessing ? '高速下载中...' : '立即更新')),
                                icon: _hasError
                                    ? Icons.refresh_rounded
                                    : Icons.cloud_download_rounded,
                                isPill: true,
                                onTap: _isProcessing && !_hasError
                                    ? null
                                    : () => _startUpdate(),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
