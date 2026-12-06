import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/sources/lx_script_sandbox.dart';
import '../../../core/sources/lx_source_model.dart';
import '../../../design_system/mellow_toast.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import '../../common/modals.dart';

/// 11. LX 音源管理专区 (SourceManagerView - CustomScrollView + SliverList.builder 虚拟化)
class DesktopSourceManagerView extends StatelessWidget {
  final Function(String viewId, [String? extra]) onNavigate;
  const DesktopSourceManagerView({super.key, required this.onNavigate});

  AudioPlayerService? _tryReadPlayer(BuildContext context) {
    try {
      return context.read<AudioPlayerService>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();

    return ListenableBuilder(
      listenable: LxSourceEngine.instance,
      builder: (context, _) {
        final engine = LxSourceEngine.instance;
        final allSources = engine.visibleSources;
        final builtinSources = allSources.where((s) => s.isBuiltIn).toList();
        final customSources = allSources.where((s) => !s.isBuiltIn).toList();
        final readyCount = allSources.where((s) {
          if (!s.isEnabled) return false;
          final drv = engine.getDriver(s.id);
          if (drv is LxCustomScriptDriver) {
            return !drv.isTemplatePlaceholder;
          }
          return !s.isTemplatePlaceholder;
        }).length;
        final activeCandidate = engine.drivers[engine.activeSourceId];
        final isActivePlaceholder = activeCandidate is LxCustomScriptDriver &&
            activeCandidate.isTemplatePlaceholder;
        final effectiveDriver = (engine.activeSourceId != LxPlatformId.mellow &&
                activeCandidate != null &&
                !isActivePlaceholder)
            ? activeCandidate
            : engine.drivers['lx_official_builtin'];
        final activeName = effectiveDriver?.metadata.name ?? '落雪官方内置音源 (多平台聚合)';

        return CustomScrollView(
          physics: const BouncingScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 24, 32, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 顶部标头栏
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '音源引擎与外部脚本管理',
                                style: TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.bold,
                                  color: theme.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '支持落雪官方聚合音源、多平台直连解析与 Alger 声明式音源脚本调度',
                                style: TextStyle(fontSize: 13, color: theme.textMuted),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 16),
                        SoftButton(
                          label: '导入自定义脚本',
                          icon: Icons.add_link_rounded,
                          isPill: true,
                          onTap: () {
                            showDialog(
                              context: context,
                              builder: (_) => const ImportScriptSourceModal(),
                            );
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),

                    // Bento 调度控制台
                    SoftCard(
                      padding: const EdgeInsets.all(22),
                      borderRadius: MellowRadii.borderR24,
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final isCompact = constraints.maxWidth < 720;
                          final leftSection = Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(Icons.high_quality_rounded, size: 18, color: theme.accentColor),
                                  const SizedBox(width: 8),
                                  Text(
                                    '全局首选音质偏好',
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.bold,
                                      color: theme.textPrimary,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 12),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: AudioQuality.values.map((quality) {
                                  final isSelected = engine.preferredQuality == quality;
                                  return GestureDetector(
                                    onTap: () async {
                                      final player = _tryReadPlayer(context);
                                      if (player != null) {
                                        await player.applyPreferredQuality(quality);
                                      } else {
                                        engine.setPreferredQuality(quality);
                                      }
                                    },
                                    child: AnimatedContainer(
                                      duration: const Duration(milliseconds: 200),
                                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                      decoration: BoxDecoration(
                                        color: isSelected
                                            ? theme.accentColor
                                            : theme.accentColor.withValues(alpha: 0.08),
                                        borderRadius: MellowRadii.borderPill,
                                        border: Border.all(
                                          color: isSelected ? theme.accentColor : Colors.transparent,
                                          width: 1.5,
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          if (isSelected) ...[
                                            const Icon(Icons.check_circle_rounded, size: 14, color: Colors.white),
                                            const SizedBox(width: 4),
                                          ],
                                          Text(
                                            '${quality.label} · ${quality.displayName.split(' ').last}',
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                                              color: isSelected ? Colors.white : theme.textPrimary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '播放或下载时优先请求该音质。若音源未提供，自动沿「24bit -> FLAC -> 320K -> 128K」顺位降级回退。',
                                style: TextStyle(fontSize: 12, color: theme.textMuted),
                              ),
                            ],
                          );

                          final rightSection = RecessedWell(
                            padding: const EdgeInsets.all(16),
                            borderRadius: MellowRadii.borderR16,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(6),
                                      decoration: BoxDecoration(
                                        color: Colors.green.withValues(alpha: 0.15),
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(Icons.shield_rounded, size: 16, color: Colors.green),
                                    ),
                                    const SizedBox(width: 8),
                                    const Flexible(
                                      child: Text(
                                        'JS 沙箱与安全代理已启用',
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.green,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  '支持 ${LxCustomScriptDriver.executionModeLabel} 与 Alger 声明式配置；未配置端点的示例模板将明确标注占位状态。',
                                  style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                                ),
                                const Divider(height: 18),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text('当前主音源:', style: TextStyle(fontSize: 12, color: theme.textSecondary)),
                                    const SizedBox(width: 8),
                                    Flexible(
                                      child: Text(
                                        activeName,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: theme.accentColor),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text('真实可用主源:', style: TextStyle(fontSize: 12, color: theme.textSecondary)),
                                    Text(
                                      '$readyCount / ${allSources.length} 真就绪',
                                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: theme.textPrimary),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          );

                          if (isCompact) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                leftSection,
                                const SizedBox(height: 16),
                                rightSection,
                              ],
                            );
                          }

                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(flex: 6, child: leftSection),
                              const SizedBox(width: 24),
                              Expanded(flex: 4, child: rightSection),
                            ],
                          );
                        },
                      ),
                    ),
                    const SizedBox(height: 28),

                    // 分区 1 标题
                    Row(
                      children: [
                        Icon(Icons.extension_rounded, size: 18, color: theme.accentColor),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '外部自定义扩展音源 (${customSources.length})',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              color: theme.textPrimary,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        Text(
                          LxCustomScriptDriver.executionModeLabel,
                          style: TextStyle(fontSize: 12, color: theme.textMuted),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                ),
              ),
            ),

            if (customSources.isEmpty)
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                sliver: SliverToBoxAdapter(
                  child: SoftCard(
                    padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 24),
                    child: Center(
                      child: Column(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.1),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(Icons.extension_off_rounded, size: 36, color: theme.accentColor),
                          ),
                          const SizedBox(height: 14),
                          Text(
                            '暂无外部第三方音源脚本',
                            style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: theme.textPrimary),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '点击右上角「导入自定义脚本」可订阅远程 URL 或直接粘贴脚本代码，支持落雪与 Alger API 端点解析。',
                            style: TextStyle(fontSize: 12.5, color: theme.textMuted),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 16),
                          SoftButton(
                            label: '立即导入第三方脚本',
                            icon: Icons.add_rounded,
                            isPill: true,
                            onTap: () {
                              showDialog(
                                context: context,
                                builder: (_) => const ImportScriptSourceModal(),
                              );
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                sliver: SliverList.builder(
                  itemCount: customSources.length,
                  itemBuilder: (context, idx) => _buildSourceCard(context, customSources[idx], engine, theme, isCustom: true),
                ),
              ),

            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 32, 32, 12),
              sliver: SliverToBoxAdapter(
                child: Row(
                  children: [
                    Icon(Icons.dashboard_customize_rounded, size: 18, color: theme.accentColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '官方预设与多平台音源 (${builtinSources.length})',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: theme.textPrimary,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(
                      '多平台音源驱动与兜底调度机制',
                      style: TextStyle(fontSize: 12, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
            ),

            SliverPadding(
              padding: const EdgeInsets.fromLTRB(32, 0, 32, 128),
              sliver: SliverList.builder(
                itemCount: builtinSources.length,
                itemBuilder: (context, idx) => _buildSourceCard(context, builtinSources[idx], engine, theme, isCustom: false),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSourceCard(
    BuildContext context,
    LxSourceMetadata meta,
    LxSourceEngine engine,
    ThemeProvider theme, {
    required bool isCustom,
  }) {
    final isActive = engine.activeSourceId == meta.id;
    final isEnabled = meta.isEnabled;
    final driver = engine.getDriver(meta.id);
    final customDriver = driver is LxCustomScriptDriver ? driver : null;
    final isPlaceholder = meta.isTemplatePlaceholder ||
        (customDriver?.isTemplatePlaceholder ?? false);
    final isBundledReal =
        LxSourceEngine.bundledRealScriptIds.contains(meta.id);
    final isSandboxActive = customDriver?.isSandboxInited ?? false;
    final canActivateAsPrimary = isEnabled && !isPlaceholder;
    final canUninstallCustom = isCustom && !isBundledReal;

    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: SoftCard(
        padding: const EdgeInsets.all(18),
        borderRadius: MellowRadii.borderR20,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: isCustom
                    ? Colors.purple.withValues(alpha: 0.12)
                    : theme.accentColor.withValues(alpha: 0.12),
                borderRadius: MellowRadii.borderR16,
              ),
              child: Icon(
                isCustom ? Icons.javascript_rounded : _getPlatformIcon(meta.id),
                color: isCustom ? Colors.purple : theme.accentColor,
                size: 28,
              ),
            ),
            const SizedBox(width: 16),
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
                        meta.name,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color: isEnabled ? theme.textPrimary : theme.textMuted,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: theme.textMuted.withValues(alpha: 0.1),
                          borderRadius: MellowRadii.borderPill,
                        ),
                        child: Text(
                          meta.displayVersion,
                          style: TextStyle(fontSize: 11, color: theme.textMuted, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (isActive)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                          decoration: BoxDecoration(
                            color: theme.accentColor,
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.star_rounded, size: 12, color: Colors.white),
                              SizedBox(width: 3),
                              Text(
                                '当前主音源',
                                style: TextStyle(fontSize: 10.5, color: Colors.white, fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                        ),
                      if (isPlaceholder)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.orange.withValues(alpha: 0.14),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            '未配端点 · 模板占位',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: Colors.orange.shade800,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        )
                      else if (isCustom)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: (isSandboxActive ? Colors.green : Colors.teal)
                                .withValues(alpha: 0.12),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            isBundledReal
                                ? (isSandboxActive ? '内置 · globalThis.lx JS 沙箱' : '内置落雪脚本源')
                                : (isSandboxActive
                                    ? 'globalThis.lx JS 沙箱'
                                    : '端点 / 声明式驱动'),
                            style: TextStyle(
                              fontSize: 10.5,
                              color: isSandboxActive ? Colors.green : Colors.teal,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        )
                      else if (meta.id == 'lx_official_builtin')
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: Colors.green.withValues(alpha: 0.12),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: const Text(
                            '内置多平台直连',
                            style: TextStyle(fontSize: 10.5, color: Colors.green, fontWeight: FontWeight.bold),
                          ),
                        )
                      else
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: theme.accentColor.withValues(alpha: 0.12),
                            borderRadius: MellowRadii.borderPill,
                          ),
                          child: Text(
                            '聚合展示 · 需落雪调度',
                            style: TextStyle(fontSize: 10.5, color: theme.accentColor, fontWeight: FontWeight.bold),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    meta.description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: theme.textSecondary),
                  ),
                  if (isPlaceholder) ...[
                    const SizedBox(height: 4),
                    Text(
                      '尚未配置真实 API 端点，仅作模板占位示例；请导入社区真实脚本后再参与解析。',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.orange.shade800,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '作者: ${meta.author}',
                        style: TextStyle(fontSize: 11, color: theme.textMuted),
                      ),
                      const Text('·', style: TextStyle(color: Colors.grey)),
                      ...meta.supportedQualities.map((q) => Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: theme.accentColor.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              q.label,
                              style: TextStyle(fontSize: 10, color: theme.accentColor, fontWeight: FontWeight.w600),
                            ),
                          )),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SoftButton(
                  icon: Icons.network_ping_rounded,
                  label: '测速',
                  isPill: true,
                  onTap: () async {
                    final sw = Stopwatch()..start();
                    final ok = await engine.testSourceHealth(meta.id);
                    sw.stop();
                    if (context.mounted) {
                      showMellowToast(
                        context,
                        ok
                            ? '「${meta.name}」连通正常，响应耗时: ${sw.elapsedMilliseconds}ms'
                            : (isPlaceholder
                                ? '「${meta.name}」未配置有效端点（模板占位不可用）'
                                : '「${meta.name}」检测超时或端点未就绪'),
                        isError: !ok,
                        icon: ok
                            ? Icons.network_check_rounded
                            : Icons.error_outline_rounded,
                      );
                    }
                  },
                ),
                if (!isActive) ...[
                  const SizedBox(width: 8),
                  SoftButton(
                    label: isPlaceholder ? '未配端点' : '设为主源',
                    icon: isPlaceholder
                        ? Icons.block_rounded
                        : Icons.star_border_rounded,
                    isPill: true,
                    onTap: canActivateAsPrimary
                        ? () {
                            try {
                              engine.setActiveSource(meta.id);
                              showMellowToast(
                                context,
                                '主音源已切换为「${meta.name}」',
                                icon: Icons.check_circle_rounded,
                              );
                            } catch (e) {
                              showMellowToast(
                                context,
                                '切换失败: $e',
                                isError: true,
                              );
                            }
                          }
                        : null,
                  ),
                ],
                const SizedBox(width: 8),
                SoftButton(
                  icon: isCustom ? Icons.code_rounded : Icons.info_outline_rounded,
                  label: isCustom ? '源码' : '详情',
                  isPill: true,
                  onTap: () {
                    showDialog(
                      context: context,
                      builder: (_) => ViewScriptSourceModal(metadata: meta),
                    );
                  },
                ),
                if (canUninstallCustom) ...[
                  const SizedBox(width: 8),
                  SoftButton(
                    icon: Icons.delete_outline_rounded,
                    isPill: true,
                    onTap: () => _confirmDeleteSource(context, meta, engine),
                  ),
                ],
                const SizedBox(width: 10),
                Switch.adaptive(
                  value: isEnabled,
                  onChanged: (val) => engine.setSourceEnabled(meta.id, val),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  IconData _getPlatformIcon(String id) {
    switch (id) {
      case LxPlatformId.kw:
        return Icons.album_rounded;
      case LxPlatformId.kg:
        return Icons.graphic_eq_rounded;
      case LxPlatformId.tx:
        return Icons.library_music_rounded;
      case LxPlatformId.wy:
        return Icons.music_note_rounded;
      case LxPlatformId.mg:
        return Icons.radio_rounded;
      case LxPlatformId.mellow:
      default:
        return Icons.auto_awesome_rounded;
    }
  }

  Future<void> _confirmDeleteSource(
    BuildContext context,
    LxSourceMetadata meta,
    LxSourceEngine engine,
  ) async {
    final confirmed = await MellowConfirmModal.show(
      context,
      title: '卸载自定义音源',
      message: '确定要卸载并移除外部音源脚本「${meta.name}」吗？此操作无法撤销。',
      confirmLabel: '确认卸载',
      isDanger: true,
      icon: Icons.delete_outline_rounded,
    );

    if (confirmed) {
      engine.unregisterDriver(meta.id);
      if (context.mounted) {
        showMellowToast(
          context,
          '已成功卸载音源「${meta.name}」',
          icon: Icons.delete_outline_rounded,
        );
      }
    }
  }
}
