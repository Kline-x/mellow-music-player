import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';
import '../../../design_system/mellow_image.dart';
import '../../../design_system/soft_card.dart';
import '../../../design_system/theme_provider.dart';
import 'mobile_nav_args.dart';

/// 热门歌手列表二级页 (MobileArtistsPage - 透传真实 artistId 进入详情页)
class MobileArtistsPage extends StatefulWidget {
  final VoidCallback onBack;
  final Function(String artistName) onSelectArtist;
  final void Function(MobileArtistDetailArgs args)? onSelectArtistDetail;

  const MobileArtistsPage({
    super.key,
    required this.onBack,
    required this.onSelectArtist,
    this.onSelectArtistDetail,
  });

  @override
  State<MobileArtistsPage> createState() => _MobileArtistsPageState();
}

class _MobileArtistsPageState extends State<MobileArtistsPage> {
  List<ArtistProfile> _artists = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadArtists();
  }

  Future<void> _loadArtists() async {
    try {
      final rawList = await OnlineMusicService.fetchArtistList(limit: 50);
      if (mounted) {
        setState(() {
          _artists = rawList.map((item) {
            final id = item['id']?.toString() ?? '';
            final name = item['name']?.toString() ?? '歌手';
            final picUrl = item['img1v1Url']?.toString() ??
                item['picUrl']?.toString() ??
                '';
            final musicSize = (item['musicSize'] as num?)?.toInt() ?? 0;
            return ArtistProfile(
              id: id,
              name: name,
              role: '华语音乐人 · $musicSize首单曲',
              fans: '华语热度榜',
              bio: '热门入驻音乐人',
              avatarUrl: picUrl.isNotEmpty
                  ? picUrl
                  : NeteaseMusicService.fallbackCoverFor(name, '歌手'),
              musicSize: musicSize,
              albumSize: 0,
            );
          }).toList();
          _isLoading = false;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _openArtist(BuildContext context, ArtistProfile artist) {
    final args = MobileArtistDetailArgs(
      artistId: artist.id,
      artistName: artist.name,
      avatarUrl: artist.avatarUrl,
      bio: artist.bio,
    );
    if (widget.onSelectArtistDetail != null) {
      widget.onSelectArtistDetail!(args);
      return;
    }
    final navScope = MobileShellNavScope.maybeOf(context);
    if (navScope != null) {
      navScope.openArtist(
        artistId: artist.id,
        artistName: artist.name,
        avatarUrl: artist.avatarUrl,
        bio: artist.bio,
      );
      return;
    }
    widget.onSelectArtist(artist.name);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.watch<ThemeProvider>();
    final hasFloatingIsland =
        MobileShellNavScope.maybeOf(context)?.hasFloatingDynamicIsland ?? false;
    final bottomPad = mobileScrollBottomPadding(context);

    return Scaffold(
      backgroundColor: theme.canvasColor,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back_ios_new_rounded,
              color: theme.textPrimary, size: 20),
          onPressed: widget.onBack,
        ),
        title: Text(
          '热门歌手',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            color: theme.textPrimary,
            fontSize: 17,
          ),
        ),
        centerTitle: !hasFloatingIsland,
      ),
      body: _isLoading && _artists.isEmpty
          ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
          : ListView.separated(
              physics: const BouncingScrollPhysics(),
              padding: EdgeInsets.fromLTRB(16, 8, 16, bottomPad),
              itemCount: _artists.length,
              separatorBuilder: (_, __) => const SizedBox(height: 10),
              itemBuilder: (context, idx) {
                final a = _artists[idx];
                return SoftCard(
                  padding: const EdgeInsets.all(12),
                  onTap: () => _openArtist(context, a),
                  child: Row(
                    children: [
                      MellowAvatar(radius: 26, url: a.avatarUrl),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    a.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 15,
                                      color: theme.textPrimary,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Icon(Icons.verified_rounded,
                                    size: 14, color: theme.accentColor),
                              ],
                            ),
                            Text(
                              a.role.isNotEmpty ? a.role : '热门音乐人',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12, color: theme.textMuted),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.arrow_forward_ios_rounded,
                          size: 14, color: theme.textMuted),
                    ],
                  ),
                );
              },
            ),
    );
  }
}
