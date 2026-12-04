import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../../core/audio/audio_player_service.dart';
import '../../../core/audio/track_model.dart';
import '../../../core/sources/online_music_service.dart';

/// 移动端壳内子页面枚举（强类型路由标识）
enum MobileSubPage {
  search,
  recommend,
  personalFm,
  playlists,
  scenarios,
  toplist,
  playlistDetail,
  radio,
  artists,
  artistDetail,
  local,
  history,
  favorites,
}

/// 歌单/榜单详情页强类型参数
class MobilePlaylistDetailArgs {
  final String id;
  final String title;
  final String coverUrl;
  final String description;
  final bool isChart;
  final bool isUserPlaylist;
  final ImportedPlaylist? initialPlaylist;

  const MobilePlaylistDetailArgs({
    required this.id,
    required this.title,
    this.coverUrl = '',
    this.description = '',
    this.isChart = false,
    this.isUserPlaylist = false,
    this.initialPlaylist,
  });

  /// 从官方榜单名称构造
  factory MobilePlaylistDetailArgs.chart(String chartTitle) {
    return MobilePlaylistDetailArgs(
      id: chartTitle,
      title: chartTitle,
      isChart: true,
    );
  }

  /// 从在线公开歌单构造
  factory MobilePlaylistDetailArgs.onlinePlaylist(ImportedPlaylist playlist) {
    return MobilePlaylistDetailArgs(
      id: playlist.id,
      title: playlist.title,
      coverUrl: playlist.coverUrl,
      description: playlist.description,
      isChart: false,
      isUserPlaylist: false,
      initialPlaylist: playlist,
    );
  }

  /// 从歌单广场卡片模型构造
  factory MobilePlaylistDetailArgs.squarePlaylist(SquarePlaylist playlist) {
    return MobilePlaylistDetailArgs(
      id: playlist.id,
      title: playlist.title,
      coverUrl: playlist.coverUrl,
      description: playlist.desc,
      isChart: false,
      isUserPlaylist: false,
      initialPlaylist: ImportedPlaylist(
        id: playlist.id,
        title: playlist.title,
        coverUrl: playlist.coverUrl,
        description: playlist.desc,
        trackCount: playlist.trackCount,
        tracks: playlist.tracks,
      ),
    );
  }

  /// 从用户自建/已导入歌单构造（支持增删改序与清空）
  factory MobilePlaylistDetailArgs.userPlaylist(ImportedPlaylist playlist) {
    return MobilePlaylistDetailArgs(
      id: playlist.id,
      title: playlist.title,
      coverUrl: playlist.coverUrl,
      description: playlist.description,
      isChart: false,
      isUserPlaylist: true,
      initialPlaylist: playlist,
    );
  }

  /// 兼容历史 `playlist:::id:::title:::cover:::desc` 串行格式
  factory MobilePlaylistDetailArgs.fromLegacyString(String raw) {
    if (raw.startsWith('playlist:::')) {
      final parts = raw.split(':::');
      return MobilePlaylistDetailArgs(
        id: parts.length > 1 ? parts[1] : '',
        title: parts.length > 2 && parts[2].isNotEmpty ? parts[2] : '精选歌单',
        coverUrl: parts.length > 3 ? parts[3] : '',
        description: parts.length > 4 ? parts[4] : '',
        isChart: false,
      );
    }
    return MobilePlaylistDetailArgs.chart(raw.isNotEmpty ? raw : '飙升榜');
  }
}

/// 歌手详情页强类型参数（支持透传真实 artistId 以打通在线全部作品分页）
class MobileArtistDetailArgs {
  final String artistId;
  final String artistName;
  final String avatarUrl;
  final String bio;

  const MobileArtistDetailArgs({
    this.artistId = '',
    required this.artistName,
    this.avatarUrl = '',
    this.bio = '',
  });
}

/// 移动端壳内子页面强类型路由节点
class MobileSubPageRoute {
  final MobileSubPage page;
  final MobilePlaylistDetailArgs? playlistArgs;
  final MobileArtistDetailArgs? artistArgs;
  final String? legacyParam;

  const MobileSubPageRoute({
    required this.page,
    this.playlistArgs,
    this.artistArgs,
    this.legacyParam,
  });

  /// 从历史字符串路由安全解析（向后兼容旧签名回调）
  factory MobileSubPageRoute.fromLegacy(String pageId, [String? extra]) {
    switch (pageId) {
      case 'search':
        return const MobileSubPageRoute(page: MobileSubPage.search);
      case 'recommend':
        return const MobileSubPageRoute(page: MobileSubPage.recommend);
      case 'fm':
        return const MobileSubPageRoute(page: MobileSubPage.personalFm);
      case 'playlists':
        return const MobileSubPageRoute(page: MobileSubPage.playlists);
      case 'scenarios':
        return const MobileSubPageRoute(page: MobileSubPage.scenarios);
      case 'toplist':
        return const MobileSubPageRoute(page: MobileSubPage.toplist);
      case 'toplist_detail':
      case 'playlist_detail':
        return MobileSubPageRoute(
          page: MobileSubPage.playlistDetail,
          playlistArgs: MobilePlaylistDetailArgs.fromLegacyString(extra ?? '飙升榜'),
          legacyParam: extra,
        );
      case 'radio':
        return const MobileSubPageRoute(page: MobileSubPage.radio);
      case 'artists':
        return const MobileSubPageRoute(page: MobileSubPage.artists);
      case 'artist_detail':
        return MobileSubPageRoute(
          page: MobileSubPage.artistDetail,
          artistArgs: MobileArtistDetailArgs(artistName: extra ?? '巫娜'),
          legacyParam: extra,
        );
      case 'local':
        return const MobileSubPageRoute(page: MobileSubPage.local);
      case 'history':
        return const MobileSubPageRoute(page: MobileSubPage.history);
      case 'favorites':
        return const MobileSubPageRoute(page: MobileSubPage.favorites);
      default:
        return const MobileSubPageRoute(page: MobileSubPage.recommend);
    }
  }
}

/// 全站统一动态底部安全留白（消除 MiniPlayer 与底部悬浮栏遮挡列表末行）
double mobileScrollBottomPadding(
  BuildContext context, {
  bool includeMiniPlayer = true,
}) {
  final hasTrack =
      context.select<AudioPlayerService, bool>((p) => p.currentTrack != null);
  final base = (includeMiniPlayer && hasTrack) ? 152.0 : 84.0;
  return base + MediaQuery.viewPaddingOf(context).bottom;
}

/// 移动端导航上下文作用域：向所有壳内页面及通用曲目操作菜单透传强类型壳内导航能力
class MobileShellNavScope extends InheritedWidget {
  final void Function(MobileSubPageRoute route) pushRoute;
  final VoidCallback popRoute;
  final VoidCallback openFullPlayer;
  final bool hasFloatingDynamicIsland;
  final bool isAtRootTab;
  final void Function(int tabIndex)? switchTab;

  const MobileShellNavScope({
    super.key,
    required this.pushRoute,
    required this.popRoute,
    required this.openFullPlayer,
    required this.hasFloatingDynamicIsland,
    this.isAtRootTab = true,
    this.switchTab,
    required super.child,
  });

  static MobileShellNavScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<MobileShellNavScope>();
  }

  /// 通过强类型参数在壳内打开歌手详情页
  void openArtist({
    String artistId = '',
    required String artistName,
    String avatarUrl = '',
    String bio = '',
  }) {
    pushRoute(
      MobileSubPageRoute(
        page: MobileSubPage.artistDetail,
        artistArgs: MobileArtistDetailArgs(
          artistId: artistId,
          artistName: artistName,
          avatarUrl: avatarUrl,
          bio: bio,
        ),
      ),
    );
  }

  /// 通过强类型参数在壳内打开歌单/榜单详情页
  void openPlaylistDetail(MobilePlaylistDetailArgs args) {
    pushRoute(
      MobileSubPageRoute(
        page: MobileSubPage.playlistDetail,
        playlistArgs: args,
      ),
    );
  }

  @override
  bool updateShouldNotify(covariant MobileShellNavScope oldWidget) {
    return hasFloatingDynamicIsland != oldWidget.hasFloatingDynamicIsland ||
        isAtRootTab != oldWidget.isAtRootTab;
  }
}
