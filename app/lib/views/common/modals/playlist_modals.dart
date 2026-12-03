import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/recessed_well.dart';
import '../../../design_system/soft_button.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import '../../../design_system/tokens.dart';
import 'modal_shell.dart';

/// 4. 快捷搜索浮层 (已由整页搜索 DesktopSearchView 统一承载)
@Deprecated('Use DesktopSearchView instead')
class QuickSearchOverlay extends StatelessWidget {
  const QuickSearchOverlay({super.key});

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

/// 5. 导入外部歌单弹窗 (Import Playlist Modal)
class ImportPlaylistModal extends StatefulWidget {
  const ImportPlaylistModal({super.key});

  @override
  State<ImportPlaylistModal> createState() => _ImportPlaylistModalState();
}

class _ImportPlaylistModalState extends State<ImportPlaylistModal> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  bool _isLoading = false;
  String? _errorMsg;
  ImportedPlaylist? _imported;

  final List<Map<String, String>> _quickPresets = const [
    {'title': '官方热歌榜', 'id': '3778678'},
    {'title': '飙升巅峰榜', 'id': '19723756'},
    {'title': '新歌推荐榜', 'id': '3779629'},
  ];

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _doImport() async {
    final text = _controller.text.trim();
    if (text.isEmpty) return;

    setState(() {
      _isLoading = true;
      _errorMsg = null;
    });

    final res = await OnlineMusicService.importNeteasePlaylist(text);
    if (!mounted) return;

    setState(() {
      _isLoading = false;
      if (res != null) {
        _imported = res;
      } else {
        _errorMsg = '解析失败，请检查歌单ID或网络连接';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();

    return MellowResponsiveDialogShell(
      maxWidth: 520,
      scrollable: false,
      insetPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 24),
      contentPadding: const EdgeInsets.all(24),
      child: MellowStickyDialogLayout(
        header: MellowDialogHeader(
          icon: Icons.queue_music_rounded,
          circleIconBackground: true,
          title: '一键导入外部歌单',
          subtitle: '支持网易云音乐公开歌单 ID 或分享链接一键解析',
          theme: theme,
          onClose: () => Navigator.of(context).pop(),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 输入框
            RecessedWell(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              borderRadius: MellowRadii.borderR16,
              child: Row(
                children: [
                  Icon(Icons.link_rounded, color: theme.accentColor, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _controller,
                      focusNode: _focusNode,
                      scrollPadding: const EdgeInsets.only(bottom: 100),
                      style: TextStyle(color: theme.textPrimary, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: '输入歌单ID (如 3778678) 或粘贴分享链接...',
                        hintStyle: TextStyle(color: theme.textMuted, fontSize: 13),
                        border: InputBorder.none,
                        isDense: true,
                      ),
                      onSubmitted: (_) => _doImport(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_isLoading)
                    SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2, color: theme.accentColor),
                    )
                  else
                    SoftButton(
                      label: '解析',
                      isActive: true,
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      onTap: _doImport,
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),

            // 快速填充预设（Wrap 防窄屏溢出）
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('快速体验: ', style: TextStyle(fontSize: 12, color: theme.textMuted)),
                for (final item in _quickPresets)
                  GestureDetector(
                    onTap: () {
                      _controller.text = item['id']!;
                      _doImport();
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: theme.cardColor,
                        border: Border.all(color: theme.borderColor),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        item['title']!,
                        style: TextStyle(fontSize: 11, color: theme.accentColor),
                      ),
                    ),
                  ),
              ],
            ),

            if (_errorMsg != null) ...[
              const SizedBox(height: 12),
              Text(
                _errorMsg!,
                style: const TextStyle(color: Colors.redAccent, fontSize: 12),
              ),
            ],

            if (_imported != null) ...[
              const SizedBox(height: 16),
              SoftCard(
                padding: const EdgeInsets.all(14),
                borderRadius: MellowRadii.borderR16,
                color: theme.accentColor.withValues(alpha: 0.08),
                child: Row(
                  children: [
                    MellowImage(
                      url: _imported!.coverUrl,
                      width: 60,
                      height: 60,
                      borderRadius: MellowRadii.borderR12,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _imported!.title,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                              color: theme.textPrimary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '共解析成功 ${_imported!.trackCount} 首高保真曲目',
                            style: TextStyle(fontSize: 12, color: theme.accentColor),
                          ),
                          Text(
                            _imported!.description,
                            style: TextStyle(fontSize: 11, color: theme.textMuted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
        footer: _imported == null
            ? null
            : Align(
                alignment: Alignment.centerRight,
                child: Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.end,
                  children: [
                    SoftButton(
                      label: '存入资料库',
                      icon: Icons.bookmark_add_rounded,
                      onTap: () {
                        player.addImportedPlaylist(_imported!);
                        Navigator.of(context).pop();
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('已将《${_imported!.title}》保存至我的资料库！')),
                        );
                      },
                    ),
                    SoftButton(
                      label: '一键全部播放',
                      icon: Icons.play_arrow_rounded,
                      isActive: true,
                      onTap: () {
                        player.addImportedPlaylist(_imported!);
                        player.playPlaylist(_imported!.tracks);
                        Navigator.of(context).pop();
                      },
                    ),
                  ],
                ),
              ),
      ),
    );
  }
}

/// 6. 新建自建歌单对话框 (CreatePlaylistModal)
class CreatePlaylistModal extends StatefulWidget {
  final Track? initialTrack;
  final Function(ImportedPlaylist pl)? onCreated;

  const CreatePlaylistModal({
    super.key,
    this.initialTrack,
    this.onCreated,
  });

  @override
  State<CreatePlaylistModal> createState() => _CreatePlaylistModalState();
}

class _CreatePlaylistModalState extends State<CreatePlaylistModal> {
  final _titleController = TextEditingController();
  final _descController = TextEditingController();
  final _titleFocus = FocusNode();
  final _descFocus = FocusNode();

  @override
  void dispose() {
    _titleController.dispose();
    _descController.dispose();
    _titleFocus.dispose();
    _descFocus.dispose();
    super.dispose();
  }

  void _submit() {
    final title = _titleController.text.trim();
    if (title.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入歌单名称')),
      );
      return;
    }

    final player = context.read<AudioPlayerService>();
    final pl = player.createCustomPlaylist(
      title,
      description: _descController.text.trim().isEmpty ? null : _descController.text.trim(),
      coverUrl: widget.initialTrack?.coverUrl,
      initialTracks: widget.initialTrack != null ? [widget.initialTrack!] : null,
    );

    widget.onCreated?.call(pl);
    Navigator.of(context).pop(pl);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已创建自建歌单「$title」${widget.initialTrack != null ? '，并收录单曲' : ''}！'),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 85),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isDark = theme.isDarkMode;
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return MellowResponsiveDialogShell(
      maxWidth: 440,
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: MellowStickyDialogLayout(
        spacing: 18,
        compactSpacing: 12,
        header: MellowDialogHeader(
          icon: Icons.playlist_add_rounded,
          title: '新建自建歌单',
          theme: theme,
          onClose: () => Navigator.of(context).pop(),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.initialTrack != null) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04),
                  borderRadius: MellowRadii.borderR12,
                ),
                child: Row(
                  children: [
                    MellowImage(url: widget.initialTrack!.coverUrl, width: 40, height: 40, borderRadius: MellowRadii.borderR8),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.initialTrack!.title,
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: theme.textPrimary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            widget.initialTrack!.artist,
                            style: TextStyle(fontSize: 11, color: theme.textMuted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: theme.accentColor.withValues(alpha: 0.15),
                        borderRadius: MellowRadii.borderPill,
                      ),
                      child: Text('收录首曲', style: TextStyle(fontSize: 10.5, color: theme.accentColor, fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ),
              SizedBox(height: isKeyboardOpen ? 10 : 16),
            ],

            Text('歌单名称', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: isKeyboardOpen ? 40 : 44,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _titleController,
                focusNode: _titleFocus,
                autofocus: true,
                scrollPadding: const EdgeInsets.only(bottom: 100),
                style: TextStyle(color: theme.textPrimary, fontSize: 14),
                decoration: InputDecoration(
                  border: InputBorder.none,
                  hintText: '如：深夜疗愈电台 / 节奏运动精选',
                  hintStyle: TextStyle(color: theme.textMuted, fontSize: 13),
                  isDense: true,
                ),
                onSubmitted: (_) => _submit(),
              ),
            ),
            SizedBox(height: isKeyboardOpen ? 10 : 14),

            Text('歌单描述 (选填)', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: isKeyboardOpen ? 40 : 44,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _descController,
                focusNode: _descFocus,
                scrollPadding: const EdgeInsets.only(bottom: 100),
                style: TextStyle(color: theme.textPrimary, fontSize: 14),
                decoration: InputDecoration(
                  border: InputBorder.none,
                  hintText: '写一段简短的话记录这份歌单的心情...',
                  hintStyle: TextStyle(color: theme.textMuted, fontSize: 13),
                  isDense: true,
                ),
                onSubmitted: (_) => _submit(),
              ),
            ),
          ],
        ),
        footer: Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              SoftButton(
                label: '取消',
                onTap: () => Navigator.of(context).pop(),
              ),
              SoftButton(
                label: '立即创建',
                icon: Icons.check_rounded,
                isActive: true,
                onTap: _submit,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 6.5. 重命名与编辑歌单信息弹窗（独立 StatefulWidget，防止 Controller 泄漏）
class RenamePlaylistModal extends StatefulWidget {
  final ImportedPlaylist playlist;

  const RenamePlaylistModal({
    super.key,
    required this.playlist,
  });

  @override
  State<RenamePlaylistModal> createState() => _RenamePlaylistModalState();
}

class _RenamePlaylistModalState extends State<RenamePlaylistModal> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _descCtrl;
  final FocusNode _titleFocus = FocusNode();
  final FocusNode _descFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.playlist.title);
    _descCtrl = TextEditingController(text: widget.playlist.description);
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _descCtrl.dispose();
    _titleFocus.dispose();
    _descFocus.dispose();
    super.dispose();
  }

  void _save() {
    final newTitle = _titleCtrl.text.trim();
    if (newTitle.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('歌单名称不可为空')),
      );
      return;
    }
    final player = context.read<AudioPlayerService>();
    player.renamePlaylist(widget.playlist.id, newTitle, _descCtrl.text.trim());
    Navigator.of(context).pop(true);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已更新歌单「$newTitle」信息')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final isKeyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return MellowResponsiveDialogShell(
      maxWidth: 420,
      scrollable: false,
      contentPadding: const EdgeInsets.all(22),
      child: MellowStickyDialogLayout(
        spacing: 16,
        compactSpacing: 10,
        header: MellowDialogHeader(
          icon: Icons.edit_rounded,
          title: '编辑歌单信息',
          theme: theme,
          onClose: () => Navigator.of(context).pop(false),
        ),
        body: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('歌单名称', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: isKeyboardOpen ? 40 : 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _titleCtrl,
                focusNode: _titleFocus,
                scrollPadding: const EdgeInsets.only(bottom: 100),
                style: TextStyle(color: theme.textPrimary, fontSize: 13.5),
                decoration: const InputDecoration(border: InputBorder.none, isDense: true),
                onSubmitted: (_) => _save(),
              ),
            ),
            SizedBox(height: isKeyboardOpen ? 10 : 12),
            Text('歌单描述', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
            const SizedBox(height: 6),
            RecessedWell(
              height: isKeyboardOpen ? 40 : 42,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              borderRadius: MellowRadii.borderR12,
              child: TextField(
                controller: _descCtrl,
                focusNode: _descFocus,
                scrollPadding: const EdgeInsets.only(bottom: 100),
                style: TextStyle(color: theme.textPrimary, fontSize: 13.5),
                decoration: const InputDecoration(border: InputBorder.none, isDense: true),
                onSubmitted: (_) => _save(),
              ),
            ),
          ],
        ),
        footer: Align(
          alignment: Alignment.centerRight,
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            children: [
              SoftButton(label: '取消', onTap: () => Navigator.of(context).pop(false)),
              SoftButton(
                label: '保存修改',
                icon: Icons.check_rounded,
                isActive: true,
                onTap: _save,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 6.6. 向指定歌单批量添加歌曲弹窗（支持从收藏、历史、本地与播放队列筛选并添加到歌单）
class PlaylistAddTracksModal extends StatefulWidget {
  final ImportedPlaylist playlist;

  const PlaylistAddTracksModal({
    super.key,
    required this.playlist,
  });

  @override
  State<PlaylistAddTracksModal> createState() => _PlaylistAddTracksModalState();
}

class _PlaylistAddTracksModalState extends State<PlaylistAddTracksModal> {
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  List<Track> _collectCandidateTracks(AudioPlayerService player) {
    final seen = <String>{};
    final result = <Track>[];
    void appendAll(Iterable<Track> source) {
      for (final t in source) {
        if (seen.add(t.id)) result.add(t);
      }
    }

    appendAll(player.favoriteTracks);
    appendAll(player.playHistory);
    appendAll(player.localTracks);
    appendAll(player.playlist);
    appendAll(getAllKnownTracks());

    if (_query.trim().isEmpty) return result;
    final q = _query.trim().toLowerCase();
    return result.where((t) {
      return t.title.toLowerCase().contains(q) ||
          t.artist.toLowerCase().contains(q) ||
          t.album.toLowerCase().contains(q);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;

    return MellowResponsiveDialogShell(
      maxWidth: 520,
      maxHeight: 580,
      scrollable: false,
      contentPadding: const EdgeInsets.all(22),
      child: Selector<AudioPlayerService, List<String>>(
        selector: (_, p) {
          final pl = p.importedPlaylists.where((e) => e.id == widget.playlist.id).firstOrNull;
          return (pl?.tracks ?? const <Track>[]).map((t) => t.id).toList(growable: false);
        },
        shouldRebuild: (prev, next) => !listEquals(prev, next),
        builder: (context, containedIds, _) {
          final containedSet = containedIds.toSet();
          final candidates = _collectCandidateTracks(player);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MellowDialogHeader(
                icon: Icons.playlist_add_check_rounded,
                title: '添加歌曲到「${widget.playlist.title}」',
                subtitle: '从我的收藏、历史足迹、本地与在线曲库挑选曲目收录',
                theme: theme,
                onClose: () => Navigator.of(context).pop(),
              ),
              const SizedBox(height: 14),
              RecessedWell(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                borderRadius: MellowRadii.borderR12,
                child: Row(
                  children: [
                    Icon(Icons.search_rounded, size: 17, color: theme.textMuted),
                    const SizedBox(width: 8),
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        focusNode: _focusNode,
                        onChanged: (val) => setState(() => _query = val),
                        style: TextStyle(fontSize: 13, color: theme.textPrimary),
                        decoration: InputDecoration(
                          border: InputBorder.none,
                          isDense: true,
                          hintText: '搜索曲名、歌手或专辑...',
                          hintStyle: TextStyle(fontSize: 12.5, color: theme.textMuted),
                        ),
                      ),
                    ),
                    if (_query.isNotEmpty)
                      IconButton(
                        icon: Icon(Icons.close_rounded, size: 15, color: theme.textMuted),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                        visualDensity: VisualDensity.compact,
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: candidates.isEmpty
                    ? Center(
                        child: Text(
                          '未找到可添加的曲目',
                          style: TextStyle(color: theme.textMuted, fontSize: 13),
                        ),
                      )
                    : CustomScrollView(
                        controller: _scrollController,
                        physics: const BouncingScrollPhysics(),
                        slivers: [
                          SliverFixedExtentList(
                            itemExtent: 64.0,
                            delegate: SliverChildBuilderDelegate(
                              (context, index) {
                                final track = candidates[index];
                                final isAdded = containedSet.contains(track.id);
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? Colors.white.withValues(alpha: 0.04)
                                          : Colors.black.withValues(alpha: 0.03),
                                      borderRadius: MellowRadii.borderR12,
                                      border: Border.all(
                                        color: isAdded
                                            ? theme.accentColor.withValues(alpha: 0.4)
                                            : theme.borderColor.withValues(alpha: 0.25),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        MellowImage(
                                          url: track.coverUrl,
                                          width: 38,
                                          height: 38,
                                          borderRadius: MellowRadii.borderR8,
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            mainAxisAlignment: MainAxisAlignment.center,
                                            children: [
                                              Text(
                                                track.title,
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  fontWeight: FontWeight.w600,
                                                  color: theme.textPrimary,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                              Text(
                                                '${track.artist} · ${track.album}',
                                                style: TextStyle(fontSize: 11, color: theme.textMuted),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        if (isAdded)
                                          SoftButton(
                                            label: '移出',
                                            isPill: true,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                            onTap: () => player.removeTrackFromPlaylist(widget.playlist.id, track.id),
                                          )
                                        else
                                          SoftButton(
                                            label: '添加',
                                            icon: Icons.add_rounded,
                                            isActive: true,
                                            isPill: true,
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                            onTap: () => player.addTrackToPlaylist(widget.playlist.id, track),
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                              childCount: candidates.length,
                            ),
                          ),
                        ],
                      ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: SoftButton(
                  label: '完成',
                  isActive: true,
                  onTap: () => Navigator.of(context).pop(),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// 7. 歌曲收录到歌单对话框 (AddToPlaylistModal)
class AddToPlaylistModal extends StatefulWidget {
  final Track track;

  const AddToPlaylistModal({super.key, required this.track});

  @override
  State<AddToPlaylistModal> createState() => _AddToPlaylistModalState();
}

class _AddToPlaylistModalState extends State<AddToPlaylistModal> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final player = context.read<AudioPlayerService>();
    final isDark = theme.isDarkMode;
    final screenH = MediaQuery.sizeOf(context).height;

    return MellowResponsiveDialogShell(
      maxWidth: 480,
      maxHeight: math.min(580, screenH * 0.86),
      scrollable: false,
      contentPadding: const EdgeInsets.all(24),
      child: Selector<AudioPlayerService, List<({String id, String title, int count, bool contains})>>(
        selector: (_, p) => p.importedPlaylists
            .map(
              (pl) => (
                id: pl.id,
                title: pl.title,
                count: pl.trackCount,
                contains: p.isTrackInPlaylist(pl.id, widget.track.id),
              ),
            )
            .toList(growable: false),
        shouldRebuild: (prev, next) => !listEquals(prev, next),
        builder: (context, _, __) {
          final playlists = player.importedPlaylists;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MellowDialogHeader(
                icon: Icons.bookmark_add_rounded,
                title: '收录到歌单',
                subtitle: '将单曲归类至您的专属资料库',
                theme: theme,
                onClose: () => Navigator.of(context).pop(),
              ),
              const SizedBox(height: 14),

              // 目标单曲信息预览卡片
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: isDark ? Colors.white.withValues(alpha: 0.05) : Colors.black.withValues(alpha: 0.04),
                  borderRadius: MellowRadii.borderR12,
                  border: Border.all(color: theme.borderColor.withValues(alpha: 0.4)),
                ),
                child: Row(
                  children: [
                    MellowImage(url: widget.track.coverUrl, width: 44, height: 44, borderRadius: MellowRadii.borderR8),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.track.title,
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: theme.textPrimary),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${widget.track.artist} · ${widget.track.album}',
                            style: TextStyle(fontSize: 12, color: theme.textMuted),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      widget.track.formattedDuration,
                      style: TextStyle(fontSize: 12, color: theme.textMuted),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 快速新建自建歌单入口条目
              InkWell(
                onTap: () {
                  showDialog(
                    context: context,
                    builder: (_) => CreatePlaylistModal(
                      initialTrack: widget.track,
                      onCreated: (_) {
                        if (mounted) setState(() {});
                      },
                    ),
                  );
                },
                borderRadius: MellowRadii.borderR12,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: theme.accentColor.withValues(alpha: 0.08),
                    borderRadius: MellowRadii.borderR12,
                    border: Border.all(color: theme.accentColor.withValues(alpha: 0.3)),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.add_circle_outline_rounded, color: theme.accentColor, size: 20),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '新建自建歌单并收录此曲',
                          style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: theme.accentColor),
                        ),
                      ),
                      Icon(Icons.arrow_forward_ios_rounded, size: 13, color: theme.accentColor),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),

              Text('选择要添加的目标歌单', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: theme.textSecondary)),
              const SizedBox(height: 8),

              // 现有歌单列表（虚拟化滚动）
              Expanded(
                child: playlists.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.queue_music_rounded, size: 40, color: theme.textMuted),
                            const SizedBox(height: 10),
                            Text('暂无自建或导入歌单', style: TextStyle(color: theme.textMuted, fontSize: 13)),
                            const SizedBox(height: 6),
                            Text('点击上方按钮即可创建第一个自建歌单', style: TextStyle(color: theme.textMuted, fontSize: 11)),
                          ],
                        ),
                      )
                    : CustomScrollView(
                        controller: _scrollController,
                        physics: const BouncingScrollPhysics(),
                        slivers: [
                          SliverFixedExtentList(
                            itemExtent: 68.0,
                            delegate: SliverChildBuilderDelegate(
                              (context, index) {
                                final pl = playlists[index];
                                final isContained = player.isTrackInPlaylist(pl.id, widget.track.id);

                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? Colors.white.withValues(alpha: 0.04)
                                          : Colors.black.withValues(alpha: 0.03),
                                      borderRadius: MellowRadii.borderR12,
                                      border: Border.all(
                                        color: isContained
                                            ? theme.accentColor.withValues(alpha: 0.4)
                                            : theme.borderColor.withValues(alpha: 0.3),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        MellowImage(url: pl.coverUrl, width: 42, height: 42, borderRadius: MellowRadii.borderR8),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            mainAxisAlignment: MainAxisAlignment.center,
                                            children: [
                                              Row(
                                                children: [
                                                  Flexible(
                                                    child: Text(
                                                      pl.title,
                                                      style: TextStyle(
                                                        fontSize: 13.5,
                                                        fontWeight: FontWeight.bold,
                                                        color: theme.textPrimary,
                                                      ),
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Container(
                                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                                    decoration: BoxDecoration(
                                                      color: (pl.isCustom ? theme.accentColor : const Color(0xFF3B82F6))
                                                          .withValues(alpha: 0.15),
                                                      borderRadius: MellowRadii.borderPill,
                                                    ),
                                                    child: Text(
                                                      pl.isCustom ? '自建' : '导入',
                                                      style: TextStyle(
                                                        fontSize: 9.5,
                                                        fontWeight: FontWeight.bold,
                                                        color: pl.isCustom ? theme.accentColor : const Color(0xFF3B82F6),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                '共 ${pl.trackCount} 首音轨',
                                                style: TextStyle(fontSize: 11.5, color: theme.textMuted),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        if (isContained)
                                          InkWell(
                                            onTap: () {
                                              player.removeTrackFromPlaylist(pl.id, widget.track.id);
                                              setState(() {});
                                              ScaffoldMessenger.of(context).showSnackBar(
                                                SnackBar(content: Text('已从歌单「${pl.title}」中移除')),
                                              );
                                            },
                                            borderRadius: MellowRadii.borderPill,
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                              decoration: BoxDecoration(
                                                color: const Color(0xFF10B981).withValues(alpha: 0.15),
                                                borderRadius: MellowRadii.borderPill,
                                              ),
                                              child: const Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(Icons.check_rounded, color: Color(0xFF10B981), size: 14),
                                                  SizedBox(width: 4),
                                                  Text(
                                                    '已收录',
                                                    style: TextStyle(
                                                      color: Color(0xFF10B981),
                                                      fontSize: 11.5,
                                                      fontWeight: FontWeight.bold,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          )
                                        else
                                          SoftButton(
                                            label: '收录',
                                            icon: Icons.add_rounded,
                                            isPill: true,
                                            isActive: true,
                                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                                            onTap: () {
                                              final ok = player.addTrackToPlaylist(pl.id, widget.track);
                                              if (ok) {
                                                setState(() {});
                                                ScaffoldMessenger.of(context).showSnackBar(
                                                  SnackBar(content: Text('已成功收录到歌单「${pl.title}」！')),
                                                );
                                              }
                                            },
                                          ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                              childCount: playlists.length,
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}
