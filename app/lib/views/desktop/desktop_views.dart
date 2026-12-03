/// Mellow Music 桌面端主内容视图统一出口 (Barrel Export)
/// 拆分为业务域子文件存放于 `app/lib/views/desktop/pages/**`，
/// 完整导出原有全部公开类名与常量，100% 兼容 `desktop_scaffold.dart` 及所有单测。
library;

export 'pages/desktop_artists_page.dart';
export 'pages/desktop_daily_recommend_page.dart';
export 'pages/desktop_discover_page.dart';
export 'pages/desktop_library_pages.dart';
export 'pages/desktop_playlist_square_page.dart';
export 'pages/desktop_podcast_page.dart';
export 'pages/desktop_settings_page.dart';
export 'pages/desktop_song_table_view.dart';
export 'pages/desktop_source_manager_page.dart';
export 'pages/desktop_sync_page.dart';
export 'pages/desktop_toplist_detail_page.dart';
export 'pages/desktop_toplist_page.dart';
