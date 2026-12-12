import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io'
    show HandshakeException, HttpException, Platform, SocketException, TlsException;
import 'dart:math' as math;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../audio/track_model.dart';
import 'itunes_music_service.dart';
import 'netease_music_service.dart';
import 'lx_script_runner.dart';
import 'lx_script_sandbox.dart';
import 'lx_source_model.dart';

export 'netease_music_service.dart' show NeteaseMusicService, NeteaseQuality, NeteaseStreamResult;
export 'itunes_music_service.dart' show ItunesMusicService;

/// 强类型解析音频流实体（含实际音源、实际音质、试听标记与透传防盗链请求头）
class ResolvedAudioStream {
  final String url;
  final String actualSource;
  final AudioQuality actualQuality;
  final bool isPreview;
  final Duration? trialDuration;
  final Map<String, String>? headers;

  const ResolvedAudioStream({
    required this.url,
    required this.actualSource,
    required this.actualQuality,
    this.isPreview = false,
    this.trialDuration,
    this.headers,
  });

  ResolvedAudioStream copyWith({
    String? url,
    String? actualSource,
    AudioQuality? actualQuality,
    bool? isPreview,
    Duration? trialDuration,
    Map<String, String>? headers,
  }) {
    return ResolvedAudioStream(
      url: url ?? this.url,
      actualSource: actualSource ?? this.actualSource,
      actualQuality: actualQuality ?? this.actualQuality,
      isPreview: isPreview ?? this.isPreview,
      trialDuration: trialDuration ?? this.trialDuration,
      headers: headers ?? this.headers,
    );
  }
}

/// 轻量数据源健康度熔断器：连续 3 次超时/失败进入 5 分钟冷却跳过死源
class _SourceCircuitBreaker {
  static const int failureThreshold = 3;
  static const Duration cooldownDuration = Duration(minutes: 5);

  final Map<String, ({int failures, DateTime? openUntil})> _states = {};

  bool isOpen(String sourceKey) {
    final st = _states[sourceKey];
    if (st == null || st.openUntil == null) return false;
    if (DateTime.now().isAfter(st.openUntil!)) {
      _states.remove(sourceKey);
      return false;
    }
    return true;
  }

  void recordSuccess(String sourceKey) {
    _states.remove(sourceKey);
  }

  void recordFailure(String sourceKey) {
    final prev = _states[sourceKey];
    final nextCount = (prev?.failures ?? 0) + 1;
    if (nextCount >= failureThreshold) {
      _states[sourceKey] = (
        failures: nextCount,
        openUntil: DateTime.now().add(cooldownDuration),
      );
    } else {
      _states[sourceKey] = (failures: nextCount, openUntil: null);
    }
  }

  void reset() => _states.clear();
}

/// 带 15 分钟 TTL 与 200 容量上限的 LRU 强类型音频流缓存
class _TimedStreamCache {
  final int maxEntries;
  final Duration ttl;
  final LinkedHashMap<String, ({ResolvedAudioStream stream, DateTime expiresAt})>
      _entries = LinkedHashMap();

  _TimedStreamCache({
    this.maxEntries = 200,
    this.ttl = const Duration(minutes: 15),
  });

  ResolvedAudioStream? get(String key) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (DateTime.now().isAfter(entry.expiresAt)) {
      _entries.remove(key);
      return null;
    }
    _entries.remove(key);
    _entries[key] = entry;
    return entry.stream;
  }

  void put(String key, ResolvedAudioStream stream) {
    if (stream.url.isEmpty || OnlineMusicService.isPoisonedAudioUrl(stream.url)) {
      return;
    }
    _entries.remove(key);
    if (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = (stream: stream, expiresAt: DateTime.now().add(ttl));
  }

  void clear() => _entries.clear();
}

/// LRU 内存歌词缓存（默认保留最近 120 首曲目的有效歌词，避免切歌重复并发请求）
class _LruLyricCache {
  final int maxEntries;
  final LinkedHashMap<String, List<LyricLine>> _entries = LinkedHashMap();

  _LruLyricCache({this.maxEntries = 120});

  int get length => _entries.length;

  List<LyricLine>? get(String key) {
    final hit = _entries.remove(key);
    if (hit == null) return null;
    _entries[key] = hit;
    return List<LyricLine>.unmodifiable(hit);
  }

  void put(String key, List<LyricLine> lyrics) {
    if (key.isEmpty || lyrics.isEmpty) return;
    _entries.remove(key);
    if (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = List<LyricLine>.unmodifiable(lyrics);
  }

  void clear() => _entries.clear();
}

/// 导入与自建歌单模型
class ImportedPlaylist {
  final String id;
  final String title;
  final String coverUrl;
  final String description;
  final int trackCount;
  final List<Track> tracks;
  final bool isCustom;
  final int createdAt;
  final List<String> allTrackIds;

  const ImportedPlaylist({
    required this.id,
    required this.title,
    required this.coverUrl,
    required this.description,
    required this.trackCount,
    required this.tracks,
    this.isCustom = false,
    this.allTrackIds = const [],
    int? createdAt,
  }) : createdAt = createdAt ?? 0;

  ImportedPlaylist copyWith({
    String? id,
    String? title,
    String? coverUrl,
    String? description,
    int? trackCount,
    List<Track>? tracks,
    bool? isCustom,
    int? createdAt,
    List<String>? allTrackIds,
  }) {
    return ImportedPlaylist(
      id: id ?? this.id,
      title: title ?? this.title,
      coverUrl: coverUrl ?? this.coverUrl,
      description: description ?? this.description,
      trackCount: trackCount ?? this.trackCount,
      tracks: tracks ?? this.tracks,
      isCustom: isCustom ?? this.isCustom,
      createdAt: createdAt ?? this.createdAt,
      allTrackIds: allTrackIds ?? this.allTrackIds,
    );
  }
}

/// 在线音乐与公开歌单服务引擎 (多源真实高保真音频引擎：网易云真实流 + 酷我高保真 + iTunes 官方试听)
class OnlineMusicService {
  static const Duration _timeout = Duration(seconds: 6);
  static const String _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';

  static final Dio _defaultDio = Dio(
    BaseOptions(
      connectTimeout: _timeout,
      receiveTimeout: const Duration(seconds: 8),
      headers: const {'User-Agent': _desktopUa},
    ),
  );
  static Dio _dio = _defaultDio;

  @visibleForTesting
  static set customDio(Dio? dio) {
    _dio = dio ?? _defaultDio;
  }

  static final _TimedStreamCache _streamCache = _TimedStreamCache(
    maxEntries: 200,
    ttl: const Duration(minutes: 15),
  );

  static final _LruLyricCache _lyricCache = _LruLyricCache(maxEntries: 120);

  static final LinkedHashMap<String, ({String mid, String mediaMid})>
      _qqMidCache = LinkedHashMap();
  static final LinkedHashMap<String, String> _qqMediaMidByMid = LinkedHashMap();
  static final LinkedHashMap<String, ({String copyrightId, String contentId, String songId})>
      _miguIdCache = LinkedHashMap();
  static final LinkedHashMap<String, ({String copyrightId, String contentId, String songId})>
      _miguMetaById = LinkedHashMap();
  static final LinkedHashMap<String, bool> _lastResolveConfirmedUnplayable =
      LinkedHashMap();
  static const int _platformIdCacheLimit = 120;

  static final _SourceCircuitBreaker _circuitBreaker = _SourceCircuitBreaker();

  /// 最近一次 [resolveAudioStream] 是否已确认网络连通且全网业务侧无可用音频流（防断网波动误删日推）
  static bool isLastResolveConfirmedUnplayable(String trackId) {
    final cleanId = trackId.trim();
    if (cleanId.isEmpty) return false;
    return _lastResolveConfirmedUnplayable[cleanId] ?? false;
  }

  /// 对外暴露严格传输层/超时异常识别器，供播放层区分真实断网抖动与业务层无流异常（绝不把业务 Exception 误判为断网）
  static bool isNetworkOrTimeoutError(Object error) {
    if (error is DioException) {
      if (error.type == DioExceptionType.cancel) return false;
      if (error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.sendTimeout ||
          error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.connectionError) {
        return true;
      }
      final status = error.response?.statusCode ?? 0;
      return status == 0 || status >= 500;
    }
    return error is SocketException ||
        error is TimeoutException ||
        error is HandshakeException ||
        error is TlsException ||
        error is HttpException ||
        error is http.ClientException;
  }

  /// 清空直链缓存、歌词缓存并重置数据源熔断状态（测试隔离或用户切源时调用）
  static void clearUrlCache() {
    _streamCache.clear();
    _lyricCache.clear();
    _qqMidCache.clear();
    _qqMediaMidByMid.clear();
    _miguIdCache.clear();
    _miguMetaById.clear();
    _lastResolveConfirmedUnplayable.clear();
    _circuitBreaker.reset();
  }

  @visibleForTesting
  static void clearLyricCache() => _lyricCache.clear();

  @visibleForTesting
  static int get lyricCacheSize => _lyricCache.length;

  static bool get isRunningInTest {
    if (kIsWeb) return false;
    try {
      return Platform.environment.containsKey('FLUTTER_TEST');
    } catch (_) {
      return false;
    }
  }

  static bool _isOfflineTestStubUrl(String url) {
    final lower = url.trim().toLowerCase();
    if (lower.startsWith('memory://')) return true;
    final uri = Uri.tryParse(lower);
    if (uri == null) return false;
    final host = uri.host;
    return host == 'example.com' ||
        host.endsWith('.example.com') ||
        host == 'example.org' ||
        host.endsWith('.example.org') ||
        host == 'example.net' ||
        host.endsWith('.example.net') ||
        host.endsWith('.testing');
  }

  /// 查询指定音源当前是否处于熔断冷却期
  static bool isSourceCircuitOpen(String sourceKey) =>
      _circuitBreaker.isOpen(sourceKey);

  /// 重置全部数据源健康度熔断器
  static void resetCircuitBreakers() => _circuitBreaker.reset();

  /// 判断链接是否属于失效/污染/占位黑名单直链
  static bool isPoisonedAudioUrl(String url) {
    final lower = url.toLowerCase();
    return lower.contains('nxinxz.com') ||
        lower.contains('soundhelix.com') ||
        lower.contains('588957081') ||
        lower.contains('/nf/') ||
        lower.contains('/404') ||
        lower.contains('stream.internal.testing') ||
        lower.contains('stream.mellowmusic.io') ||
        lower.contains('custom-cdn');
  }

  /// TLS 验证通过的 HTTPS 升级主机白名单（拒绝盲目强升无证边缘 CDN）
  static const List<String> _httpsWhitelistDomains = [
    'music.126.net',
    'music.163.com',
    'y.gtimg.cn',
    'qqmusic.qq.com',
    'mzstatic.com',
    'apple.com',
  ];

  static bool _matchesAllowedHttpsHost(String host) {
    final lowerHost = host.toLowerCase();
    for (final domain in _httpsWhitelistDomains) {
      if (lowerHost == domain || lowerHost.endsWith('.$domain')) {
        return true;
      }
    }
    return false;
  }

  /// 可注入的真实音源子服务实例（便于单元测试 Mock）
  static NeteaseMusicService neteaseService = NeteaseMusicService();
  static ItunesMusicService itunesService = ItunesMusicService();

  /// 是否启用酷我/酷狗/QQ/咪咕搜索源（默认 true，单测可置 enableKuwoSearch=false 一并隔离外部网络）
  static bool enableKuwoSearch = true;
  static bool enableKugouSearch = true;
  static bool enableQqSearch = true;
  static bool enableMiguSearch = true;

  @visibleForTesting
  static bool? enableQqSearchOverride;
  @visibleForTesting
  static bool? enableMiguSearchOverride;

  static bool get _effectiveQqSearchEnabled =>
      enableQqSearchOverride ?? (enableQqSearch && enableKuwoSearch);
  static bool get _effectiveMiguSearchEnabled =>
      enableMiguSearchOverride ?? (enableMiguSearch && enableKuwoSearch);

  static void _putPlatformLru<K, V>(
    LinkedHashMap<K, V> cache,
    K key,
    V value,
  ) {
    cache.remove(key);
    if (cache.length >= _platformIdCacheLimit) {
      cache.remove(cache.keys.first);
    }
    cache[key] = value;
  }

  static String _stripHtmlTags(String raw) =>
      raw.replaceAll(RegExp(r'<[^>]*>'), '').trim();

  static String _unescapeHtmlEntities(String input) {
    if (input.isEmpty || !input.contains('&')) return input;
    final decoded = input
        .replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
          final code = int.tryParse(m.group(1) ?? '');
          if (code == null || code <= 0 || code > 0x10FFFF) {
            return m.group(0)!;
          }
          return String.fromCharCode(code);
        })
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
          final code = int.tryParse(m.group(1) ?? '', radix: 16);
          if (code == null || code <= 0 || code > 0x10FFFF) {
            return m.group(0)!;
          }
          return String.fromCharCode(code);
        })
        .replaceAll('&apos;', "'")
        .replaceAll('&quot;', '"')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ');
    return decoded.replaceAll('&amp;', '&');
  }

  static Map<dynamic, dynamic>? _decodeJsonMap(dynamic data) {
    if (data == null) return null;
    try {
      final decoded = data is Map
          ? data
          : (data is String
              ? jsonDecode(data)
              : (data is List<int>
                  ? jsonDecode(utf8.decode(data, allowMalformed: true))
                  : null));
      return decoded is Map ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static Map<dynamic, dynamic>? _decodeJsonOrJsonpMap(dynamic data) {
    final direct = _decodeJsonMap(data);
    if (direct != null) return direct;
    String? text;
    if (data is String) {
      text = data;
    } else if (data is List<int>) {
      text = utf8.decode(data, allowMalformed: true);
    }
    if (text == null) return null;
    final trimmed = text.trim();
    final match =
        RegExp(r'^[\w.$]+\(([\s\S]*)\)\s*;?\s*$').firstMatch(trimmed);
    if (match != null) {
      return _decodeJsonMap(match.group(1));
    }
    return null;
  }

  static int _trackAvailabilityScore(Track track) {
    if (track.source == 'netease-unlicensed') return 0;
    if (track.isPreview || track.source == 'itunes-preview') return 1;
    if (track.source == 'netease-vip' || track.source == 'migu-vip') return 2;
    return 3;
  }

  static bool _isNeteaseRestrictedSource(String source) =>
      source == 'netease-unlicensed' ||
      source == 'netease-vip' ||
      source == 'migu-vip';

  /// 当前是否具备跨平台补盲或落雪自定义脚本换源播放能力
  static bool canAttemptCrossSourcePlayback() {
    if (enableKuwoSearch ||
        enableKugouSearch ||
        _effectiveQqSearchEnabled ||
        _effectiveMiguSearchEnabled) {
      return true;
    }
    return LxSourceEngine.instance.drivers.values.any(
      (d) =>
          d is LxCustomScriptDriver &&
          d.metadata.isEnabled &&
          !d.isTemplatePlaceholder,
    );
  }

  static final RegExp _nonMainstreamTrackPattern = RegExp(
    r'(\binst\b|\binstrumental\b|伴奏|消音版|铃声|试听版|片段|咚鼓版|加速版|降调版|\bdj\s*版|[\(（【\[]\s*dj|\bdj[^\(（【\[\)）】\]]{0,12}版)',
    caseSensitive: false,
  );

  /// 判断曲目是否允许进入推荐与榜单池（放行 VIP 热门整曲，剔除下架灰歌、全加密咪咕独家 VIP、30s 试听、伴奏/DJ 噪点与超短碎片）
  static bool isRecommendableTrack(Track track) {
    final trimmedTitle = track.title.trim();
    if (trimmedTitle.isEmpty) return false;
    if (track.isPreview || track.source == 'itunes-preview') return false;
    if (track.source == 'netease-unlicensed' || track.source == 'migu-vip') {
      return false;
    }
    if (track.duration > Duration.zero &&
        track.duration < const Duration(seconds: 45)) {
      return false;
    }
    if (_nonMainstreamTrackPattern.hasMatch(trimmedTitle)) return false;
    return true;
  }

  static final RegExp _versionKeywordPattern = RegExp(
    r'(live|现场|伴奏|inst|instrumental|remix|dj|翻唱|cover|降调|片段)',
    caseSensitive: false,
  );

  static String _normalizeTitleForDedupe(String rawTitle) {
    var s = rawTitle.trim();
    s = s.replaceAll(
      RegExp(
        r'\s*[-–—]\s*(电视剧|电影|网剧|网综|动漫|动画|游戏|网游|手游|广播剧|《|OST|主题曲|片尾曲|插曲).*$',
        caseSensitive: false,
      ),
      ' ',
    );
    s = s.replaceAllMapped(
      RegExp(r'\s*[\(（【\[]([^\)）】\]]*)[\)）】\]]'),
      (m) {
        final inner = m.group(1) ?? '';
        return _versionKeywordPattern.hasMatch(inner) ? m.group(0)! : ' ';
      },
    );
    final norm = _normalizeForMatch(s);
    return norm.isNotEmpty ? norm : _normalizeForMatch(rawTitle);
  }

  static Track _mergeTrackMetadataOnDedupe(Track existing, Track incoming) {
    if (_isNeteaseRestrictedSource(existing.source)) {
      final existingCover = existing.coverUrl.trim();
      final incomingCover = incoming.coverUrl.trim();
      final existingIsFallback =
          NeteaseMusicService.fallbackCovers.contains(existingCover);
      final incomingIsFallback =
          NeteaseMusicService.fallbackCovers.contains(incomingCover);
      final keepExistingCover = existingCover.isNotEmpty &&
          (!existingIsFallback || incomingCover.isEmpty || incomingIsFallback);
      final mergedCover = keepExistingCover ? existingCover : incomingCover;
      final mergedDuration = existing.duration > Duration.zero
          ? existing.duration
          : incoming.duration;
      return incoming.copyWith(
        coverUrl: mergedCover,
        duration: mergedDuration,
      );
    }
    return incoming;
  }

  /// 按归一化后的 title + artist 去重，优先保留具备真实可用音频能力的结果（并保留网易云灰歌/VIP的高清封面与精确时长）
  static List<Track> dedupeByTitleArtist(List<Track> tracks) {
    final keyToIndex = <String, int>{};
    final result = <Track>[];
    for (final track in tracks) {
      final key =
          '${_normalizeTitleForDedupe(track.title)}|${_normalizeForMatch(track.artist)}';
      final existingIndex = keyToIndex[key];
      if (existingIndex == null) {
        keyToIndex[key] = result.length;
        result.add(track);
      } else {
        final existing = result[existingIndex];
        if (_trackAvailabilityScore(track) > _trackAvailabilityScore(existing)) {
          result[existingIndex] = _mergeTrackMetadataOnDedupe(existing, track);
        } else if (!_isNeteaseRestrictedSource(existing.source) &&
            _isNeteaseRestrictedSource(track.source)) {
          final existingCover = existing.coverUrl.trim();
          final incomingCover = track.coverUrl.trim();
          final existingIsFallback =
              NeteaseMusicService.fallbackCovers.contains(existingCover);
          final incomingIsFallback =
              NeteaseMusicService.fallbackCovers.contains(incomingCover);
          final shouldAdoptCover = incomingCover.isNotEmpty &&
              !incomingIsFallback &&
              (existingCover.isEmpty || existingIsFallback);
          final shouldAdoptDuration =
              existing.duration <= Duration.zero && track.duration > Duration.zero;
          if (shouldAdoptCover || shouldAdoptDuration) {
            result[existingIndex] = existing.copyWith(
              coverUrl: shouldAdoptCover ? incomingCover : existing.coverUrl,
              duration: shouldAdoptDuration ? track.duration : existing.duration,
            );
          }
        }
      }
    }
    return result;
  }

  static String _normalizeForMatch(String value) {
    return value
        .toLowerCase()
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll(RegExp(r'[·、,，.。!！?？()（）\[\]【】\-_/]'), '');
  }

  static String _normalizeSearchToken(String raw) => _normalizeForMatch(raw);

  static const List<String> _searchDerivativeKeywords = [
    '治愈版',
    '翻唱',
    'cover',
    '伴奏',
    'inst',
    'instrumental',
    'dj',
    'remix',
    '降调',
    '升调',
    '加速',
    '慢速',
    '片段',
    'live',
    '现场',
    '童声',
    '钢琴版',
    '吉他版',
    '弦乐版',
    '史诗版',
    '纯音乐版',
    '八音盒',
    '3d环绕',
    '女声版',
    '男声版',
    '烟嗓',
    '串烧',
  ];

  /// 对五路搜歌与遥控点歌结果做相关性、衍生降权与音源可用度稳定重排
  static List<Track> rankSearchTracks(List<Track> tracks, String query) {
    if (tracks.length <= 1) return tracks;
    final rawTokens = query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    if (rawTokens.isEmpty) return tracks;

    final queryLower = query.trim().toLowerCase();
    final normQuery = _normalizeSearchToken(query);
    final normTokens = rawTokens
        .map(_normalizeSearchToken)
        .where((s) => s.isNotEmpty)
        .toList();
    if (normTokens.isEmpty) return tracks;

    final indexed = <({Track track, int score, int order})>[];
    for (int i = 0; i < tracks.length; i++) {
      final t = tracks[i];
      final titleLower = t.title.trim().toLowerCase();
      final artistLower = t.artist.trim().toLowerCase();
      final albumLower = t.album.trim().toLowerCase();
      final normTitle = _normalizeSearchToken(t.title);
      final normCleanTitle = _normalizeSearchToken(cleanSongTitle(t.title));
      final normArtist = _normalizeSearchToken(t.artist);
      final artistParts = artistLower
          .split(RegExp(r'[/&、,，]+'))
          .map(_normalizeSearchToken)
          .where((s) => s.isNotEmpty)
          .toList();

      int score = 0;

      // 1. 多词联合命中奖励（兼顾歌名与歌手）
      if (normTokens.length >= 2 &&
          normTokens.any((tk) => normTitle.contains(tk)) &&
          normTokens.any((tk) => normArtist.contains(tk))) {
        score += 80;
      }

      // 2. 标题精确与分词匹配奖励
      if (normTitle == normQuery) {
        score += 90;
      } else if (normCleanTitle.isNotEmpty && normCleanTitle == normQuery) {
        score += 55;
      } else if (normTokens.any((tk) => normTitle == tk)) {
        score += 50;
      } else if (normTokens.any((tk) => normTitle.contains(tk))) {
        score += 22;
      }

      // 3. 歌手精确与分词匹配奖励
      if (normArtist == normQuery || artistParts.any((ap) => ap == normQuery)) {
        score += 75;
      } else if (artistParts.any((ap) => normTokens.contains(ap))) {
        score += 40;
      } else if (normTokens.any((tk) => normArtist.contains(tk))) {
        score += 12;
      }

      // 4. 无关词条重惩罚
      if (!normTokens
          .any((tk) => normTitle.contains(tk) || normArtist.contains(tk))) {
        score -= 120;
      }

      // 5. 降权未在查询词中显式请求的翻唱/衍生/伴奏版本
      final titleAndAlbum = '$titleLower $albumLower';
      for (final kw in _searchDerivativeKeywords) {
        if (titleAndAlbum.contains(kw) && !queryLower.contains(kw)) {
          score -= 75;
          break;
        }
      }

      // 6. 音源可用度权重
      if (t.source == 'netease-unlicensed') {
        score -= 50;
      } else if (t.source == 'itunes-preview' || t.isPreview) {
        score -= 35;
      } else if (t.source == 'migu-vip') {
        score -= 12;
      } else if (t.source == 'netease-vip') {
        score -= 10;
      } else {
        score += 15;
      }

      indexed.add((track: t, score: score, order: i));
    }

    indexed.sort((a, b) {
      final cmp = b.score.compareTo(a.score);
      return cmp != 0 ? cmp : a.order.compareTo(b.order);
    });
    return indexed.map((e) => e.track).toList(growable: false);
  }

  /// 1. 全网五路多音源并发实时检索 (网易云 + QQ + 酷我 + 咪咕 + iTunes 官方保底)
  static Future<List<Track>> searchOnlineTracks(
    String query, {
    int page = 1,
    int limit = 30,
    bool includePreview = true,
  }) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) return [];

    final errors = <Object>[];

    Future<List<Track>?> trySource(Future<List<Track>> Function() source) async {
      try {
        return await source();
      } catch (e) {
        errors.add(e);
        return null;
      }
    }

    final offset = (page - 1) * limit;
    final kuwoPn = page - 1;

    final neteaseFuture = trySource(() => neteaseService.search(cleanQuery, limit: limit, offset: offset));
    final qqFuture = _effectiveQqSearchEnabled
        ? trySource(() => _searchQqTracks(cleanQuery, limit: limit, page: page))
        : Future<List<Track>?>.value(null);
    final kuwoFuture = enableKuwoSearch
        ? trySource(() => _searchKuwoTracks(cleanQuery, limit: limit, page: kuwoPn))
        : Future<List<Track>?>.value(null);
    final miguFuture = _effectiveMiguSearchEnabled
        ? trySource(() => _searchMiguTracks(cleanQuery, limit: limit, page: page))
        : Future<List<Track>?>.value(null);
    final itunesFuture = (page == 1 && includePreview)
        ? trySource(() => itunesService.search(cleanQuery, limit: limit))
        : Future<List<Track>?>.value(null);

    final perSource = await Future.wait([
      neteaseFuture,
      qqFuture,
      kuwoFuture,
      miguFuture,
      itunesFuture,
    ]);

    final merged = <Track>[
      ...?perSource[0],
      ...?perSource[1],
      ...?perSource[2],
      ...?perSource[3],
      ...?perSource[4],
    ];

    if (merged.isEmpty && errors.isNotEmpty) {
      throw Exception('在线曲库请求失败：${errors.first}');
    }

    final deduped = dedupeByTitleArtist(merged);
    return rankSearchTracks(deduped, cleanQuery);
  }

  /// 真实全网公开歌单搜索 (网易云千万优质歌单)
  static Future<List<ImportedPlaylist>> searchOnlinePlaylists(String query, {int limit = 20, int page = 1}) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) return [];
    try {
      final offset = (page - 1) * limit;
      return await neteaseService.searchPlaylists(cleanQuery, limit: limit, offset: offset);
    } catch (_) {
      return [];
    }
  }

  /// 真实全网歌手档案搜索（网易云双通道主源 + QQ 音乐跨源聚合兜底）
  static Future<List<ArtistProfile>> searchOnlineArtists(
    String query, {
    int limit = 20,
    int page = 1,
  }) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) return [];
    try {
      final offset = (page - 1) * limit;
      final neArtists = await neteaseService.searchArtists(
        cleanQuery,
        limit: limit,
        offset: offset,
      );
      if (neArtists.isNotEmpty) return neArtists;
    } catch (_) {}

    if (!_effectiveQqSearchEnabled) return [];

    try {
      final resp = await _postQqMobileSearch(
        cleanQuery,
        limit: 20,
        page: page,
      );
      final raw = _decodeJsonMap(resp.data);
      if (raw == null) return [];
      final body = (raw['req'] as Map?)?['data']?['body'];
      final songs = (body is Map
          ? (body['item_song'] ?? (body['song'] as Map?)?['list'])
          : null) as List?;
      if (songs == null || songs.isEmpty) return [];

      final normQuery = _normalizeSearchToken(cleanQuery);
      final seenNames = <String>{};
      final hitCounter = <String, int>{};
      final singerInfoByKey = <String, ({String mid, String name})>{};
      final orderedKeys = <String>[];

      for (final item in songs) {
        if (item is! Map) continue;
        final singers = item['singer'] as List?;
        if (singers == null) continue;
        for (final s in singers) {
          if (s is! Map) continue;
          final sName = _stripHtmlTags(s['name']?.toString() ?? '');
          if (sName.isEmpty || _isPlaceholderArtist(sName)) continue;
          final sMid = (s['mid'] ?? '').toString().trim();
          final dedupeKey =
              sMid.isNotEmpty ? 'mid:$sMid' : 'name:${sName.toLowerCase()}';
          hitCounter[dedupeKey] = (hitCounter[dedupeKey] ?? 0) + 1;
          if (!singerInfoByKey.containsKey(dedupeKey)) {
            singerInfoByKey[dedupeKey] = (mid: sMid, name: sName);
            orderedKeys.add(dedupeKey);
          } else if (singerInfoByKey[dedupeKey]!.mid.isEmpty && sMid.isNotEmpty) {
            singerInfoByKey[dedupeKey] = (mid: sMid, name: sName);
          }
        }
      }

      final matched = <({ArtistProfile profile, int songHits, bool exactMatch})>[];
      for (final key in orderedKeys) {
        final info = singerInfoByKey[key]!;
        if (!seenNames.add(info.name.toLowerCase())) continue;

        final normName = _normalizeSearchToken(info.name);
        final isExact = normQuery.isNotEmpty && normName == normQuery;
        final isPartial = normQuery.isNotEmpty &&
            (normName.contains(normQuery) || normQuery.contains(normName));
        if (!isExact && !isPartial) continue;

        final hits = hitCounter[key] ?? 1;
        final avatarUrl = info.mid.isNotEmpty
            ? 'https://y.gtimg.cn/music/photo_new/T001R300x300M000${info.mid}.jpg'
            : getArtistProfileByName(info.name).avatarUrl;
        matched.add((
          profile: ArtistProfile(
            id: info.mid.isNotEmpty
                ? 'tx_artist_${info.mid}'
                : 'tx_artist_${info.name}',
            name: info.name,
            role: 'QQ 音乐歌手',
            fans: '',
            bio: '来自 QQ 音乐跨源检索 · 匹配 $hits 首热门歌曲',
            avatarUrl: avatarUrl,
            musicSize: hits,
            albumSize: 0,
          ),
          songHits: hits,
          exactMatch: isExact,
        ));
      }

      matched.sort((a, b) {
        if (a.exactMatch != b.exactMatch) {
          return a.exactMatch ? -1 : 1;
        }
        return b.songHits.compareTo(a.songHits);
      });
      return matched.map((e) => e.profile).take(limit).toList();
    } catch (_) {
      return [];
    }
  }

  static Future<List<Track>> _searchKuwoTracks(
    String cleanQuery, {
    required int limit,
    int page = 0,
    CancelToken? cancelToken,
  }) async {
    final kwUri =
        'http://search.kuwo.cn/r.s?client=kt&all=${Uri.encodeComponent(cleanQuery)}&pn=$page&rn=$limit&vipver=1&ft=music&encoding=utf8&rformat=json&mobi=1';
    final kwResp = await _dio.get<List<int>>(
      kwUri,
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.bytes,
        receiveTimeout: _timeout,
      ),
    );

    if (kwResp.statusCode != 200 || kwResp.data == null) return [];

    final data = jsonDecode(utf8.decode(kwResp.data!));
    final songs = data['abslist'] as List?;
    if (songs == null || songs.isEmpty) return [];

    final results = <Track>[];
    for (final item in songs) {
      if (item is! Map) continue;
      final rawMid = (item['DC_TARGETID'] ?? item['MUSICRID'] ?? '').toString();
      final mid = rawMid.replaceAll('MUSIC_', '');
      if (mid.isEmpty) continue;

      final rawName = item['SONGNAME']?.toString() ?? '未知曲目';
      final name = rawName.replaceAll(RegExp(r'<[^>]*>'), '').trim();

      final rawArtist = item['ARTIST']?.toString() ?? '未知歌手';
      final artist = rawArtist
          .replaceAll(RegExp(r'<[^>]*>'), '')
          .replaceAll('&', ' / ')
          .replaceAll('###', ' / ')
          .trim();

      final rawAlbum = item['ALBUM']?.toString() ?? '未知专辑';
      final album = rawAlbum.replaceAll(RegExp(r'<[^>]*>'), '').trim();

      final durationSec = int.tryParse(item['DURATION']?.toString() ?? '240') ?? 240;
      final duration = Duration(seconds: durationSec);

      final albumPic = item['web_albumpic_short']?.toString();
      final mvPic = item['hts_MVPIC']?.toString();
      String coverUrl;
      if (albumPic != null && albumPic.isNotEmpty) {
        coverUrl = 'https://img1.kuwo.cn/star/albumcover/$albumPic';
      } else if (mvPic != null && mvPic.isNotEmpty) {
        coverUrl = mvPic;
      } else {
        coverUrl = NeteaseMusicService.fallbackCoverFor(name, artist);
      }

      // 不预塞未验证的失效代理死链，播放时再按精准 ID 惰性解析真实音频流
      results.add(Track(
        id: 'kw_$mid',
        title: name.isEmpty ? '未知曲目' : name,
        artist: artist.isEmpty ? '群星' : artist,
        album: album.isEmpty ? '单曲' : album,
        coverUrl: coverUrl,
        duration: duration,
        source: 'kuwo-sq',
        audioUrl: null,
        lyrics: const [],
      ));
    }
    return results;
  }

  static Track? _parseQqSongItem(Map item) {
    final mid = (item['mid'] ?? '').toString().trim();
    if (mid.isEmpty) return null;

    final file = item['file'];
    final rawMediaMid =
        (file is Map ? file['media_mid'] : null)?.toString().trim() ?? '';
    final mediaMid = rawMediaMid.isNotEmpty ? rawMediaMid : mid;

    final rawName = (item['name'] ?? item['title'] ?? '').toString();
    final cleanedTitle = _stripHtmlTags(rawName);
    final title = cleanedTitle.isEmpty ? '未知曲目' : cleanedTitle;

    final singerList = item['singer'] as List?;
    final artistTokens = singerList
            ?.map((x) =>
                x is Map ? _stripHtmlTags(x['name']?.toString() ?? '') : '')
            .where((s) => s.isNotEmpty)
            .toList() ??
        const <String>[];
    final artist = artistTokens.isNotEmpty ? artistTokens.join(' / ') : '群星';

    final albumNode = item['album'];
    final rawAlbum =
        albumNode is Map ? (albumNode['name']?.toString() ?? '') : '';
    final cleanedAlbum = _stripHtmlTags(rawAlbum);
    final album = cleanedAlbum.isEmpty ? '单曲' : cleanedAlbum;

    final albumMid =
        (albumNode is Map ? albumNode['mid'] : null)?.toString().trim() ?? '';
    final coverUrl = albumMid.isNotEmpty
        ? 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg'
        : NeteaseMusicService.fallbackCoverFor(title, artist);

    final interval = (item['interval'] as num?)?.toInt() ?? 0;
    final firstArtist = artist.split(RegExp(r'[/,&、·]')).first.trim();
    final midCacheKey = '${title.toLowerCase()}|${firstArtist.toLowerCase()}';
    _putPlatformLru(_qqMidCache, midCacheKey, (mid: mid, mediaMid: mediaMid));
    _putPlatformLru(_qqMediaMidByMid, mid, mediaMid);

    return Track(
      id: 'tx_$mid',
      title: title,
      artist: artist,
      album: album,
      coverUrl: coverUrl,
      duration: Duration(seconds: interval > 0 ? interval : 0),
      source: 'qq-online',
      audioUrl: null,
      lyrics: const [],
    );
  }

  static Future<Response<dynamic>> _postQqMobileSearch(
    String cleanQuery, {
    required int limit,
    int page = 1,
    CancelToken? cancelToken,
  }) {
    final safeLimit = limit.clamp(1, 30);
    return _dio.post<dynamic>(
      'https://u.y.qq.com/cgi-bin/musicu.fcg',
      cancelToken: cancelToken,
      data: jsonEncode({
        'comm': {
          'ct': 11,
          'cv': 1003006,
          'uin': '0',
          'format': 'json',
          'inCharset': 'utf-8',
          'outCharset': 'utf-8',
        },
        'req': {
          'module': 'music.search.SearchCgiService',
          'method': 'DoSearchForQQMusicMobile',
          'param': {
            'query': cleanQuery,
            'num_per_page': safeLimit,
            'page_num': page,
            'search_type': 0,
            'remoteplace': 'txt.mqq.all',
            'grp': 1,
          },
        },
      }),
      options: Options(
        contentType: 'application/json',
        headers: const {'Referer': 'https://y.qq.com/'},
        receiveTimeout: const Duration(milliseconds: 3500),
        sendTimeout: const Duration(milliseconds: 3500),
      ),
    );
  }

  static Future<List<Track>> _searchQqTracks(
    String cleanQuery, {
    required int limit,
    int page = 1,
    CancelToken? cancelToken,
  }) async {
    if (_circuitBreaker.isOpen('qq_search')) return const [];
    try {
      final resp = await _postQqMobileSearch(
        cleanQuery,
        limit: limit,
        page: page,
        cancelToken: cancelToken,
      );
      _circuitBreaker.recordSuccess('qq_search');
      final raw = _decodeJsonMap(resp.data);
      if (raw == null) return const [];
      final body = (raw['req'] as Map?)?['data']?['body'];
      final songs = (body is Map
          ? (body['item_song'] ?? (body['song'] as Map?)?['list'])
          : null) as List?;
      if (songs == null || songs.isEmpty) return const [];
      final results = <Track>[];
      for (final item in songs) {
        if (item is! Map) continue;
        final track = _parseQqSongItem(item);
        if (track != null) results.add(track);
      }
      return results;
    } catch (e) {
      if (!(e is DioException && e.type == DioExceptionType.cancel)) {
        _circuitBreaker.recordFailure('qq_search');
      }
      rethrow;
    }
  }

  static Duration _parseMiguDuration(Map item) {
    final rawDur = item['duration'];
    if (rawDur is num && rawDur > 0) {
      final v = rawDur.toInt();
      return v > 3600 ? Duration(milliseconds: v) : Duration(seconds: v);
    }
    return Duration.zero;
  }

  static bool _isMiguVipOnlyItem(Map item) {
    final newRates = item['newRateFormats'];
    if (newRates is List && newRates.isNotEmpty) {
      var hasAnyFormat = false;
      var hasFreeFormat = false;
      for (final fmt in newRates) {
        if (fmt is! Map) continue;
        hasAnyFormat = true;
        final tags = fmt['showTagNew'];
        if (tags is List) {
          final isVipTagged = tags.any(
            (t) => t.toString().trim().toLowerCase().contains('vip'),
          );
          if (!isVipTagged) {
            hasFreeFormat = true;
            break;
          }
        } else {
          // 未携带 showTagNew 字段时视为默认不限制
          hasFreeFormat = true;
          break;
        }
      }
      if (hasAnyFormat && !hasFreeFormat) return true;
    }
    return false;
  }

  static void _cacheMiguTrackMeta({
    required String title,
    required String artist,
    required String copyrightId,
    required String contentId,
    required String songId,
  }) {
    final cid = copyrightId.trim();
    final content = contentId.trim();
    final sid = songId.trim();
    if (cid.isEmpty && content.isEmpty && sid.isEmpty) return;
    final meta = (
      copyrightId: cid.isNotEmpty ? cid : (content.isNotEmpty ? content : sid),
      contentId: content,
      songId: sid,
    );
    final firstArtist = artist.split(RegExp(r'[/,&、·]')).first.trim();
    if (title.trim().isNotEmpty) {
      final miguKey =
          '${title.trim().toLowerCase()}|${firstArtist.toLowerCase()}';
      _putPlatformLru(_miguIdCache, miguKey, meta);
    }
    if (cid.isNotEmpty) _putPlatformLru(_miguMetaById, cid, meta);
    if (content.isNotEmpty) _putPlatformLru(_miguMetaById, content, meta);
    if (sid.isNotEmpty) _putPlatformLru(_miguMetaById, sid, meta);
  }

  static Future<({String copyrightId, String contentId, String songId})?>
      _fetchMiguTrackMetaByCopyrightId(
    String rawId, {
    String title = '',
    String artist = '',
    CancelToken? cancelToken,
    bool rethrowTransportError = false,
  }) async {
    final cleanId = rawId.trim();
    if (cleanId.isEmpty || (cancelToken?.isCancelled ?? false)) return null;
    final existing = _miguMetaById[cleanId];
    if (existing != null && existing.contentId.isNotEmpty) {
      return existing;
    }
    if (isRunningInTest &&
        !_effectiveMiguSearchEnabled &&
        identical(_dio, _defaultDio)) {
      return existing;
    }
    try {
      final infoUri =
          'https://c.musicapp.migu.cn/MIGUM2.0/v1.0/content/resourceinfo.do?copyrightId=${Uri.encodeComponent(cleanId)}&resourceType=2';
      final resp = await _dio.get<dynamic>(
        infoUri,
        cancelToken: cancelToken,
        options: Options(
          headers: const {'channel': '0146951'},
          receiveTimeout: const Duration(milliseconds: 3000),
        ),
      );
      final raw = _decodeJsonMap(resp.data);
      final resources = raw?['resource'] as List?;
      final first = (resources != null &&
              resources.isNotEmpty &&
              resources.first is Map)
          ? resources.first as Map
          : null;
      if (first != null) {
        final cid = (first['copyrightId'] ?? cleanId).toString().trim();
        final contentId = (first['contentId'] ?? '').toString().trim();
        final songId = (first['songId'] ?? '').toString().trim();
        if (cid.isNotEmpty || contentId.isNotEmpty || songId.isNotEmpty) {
          _cacheMiguTrackMeta(
            title: title.isNotEmpty
                ? title
                : (first['songName']?.toString() ?? ''),
            artist: artist.isNotEmpty
                ? artist
                : (first['singer']?.toString() ?? ''),
            copyrightId: cid,
            contentId: contentId,
            songId: songId,
          );
          return _miguMetaById[cid.isNotEmpty ? cid : cleanId];
        }
      }
    } catch (e) {
      if (rethrowTransportError && _isNetworkOrTimeoutFailure(e)) {
        rethrow;
      }
    }
    return existing;
  }

  /// 统一解析咪咕三元组（有明确 `mg_<cid>` 时优先按 ID 精准命中/反查，避免 `title|artist` 串台与不完整条目短路）
  static Future<({String copyrightId, String contentId, String songId})?>
      _resolveMiguTrackMeta({
    String? rawMiguId,
    required String cleanTitle,
    required String cleanArtist,
    CancelToken? cancelToken,
    bool rethrowTransportError = false,
  }) async {
    final cleanId = (rawMiguId ?? '').trim();
    if (cleanId.isNotEmpty) {
      final byId = _miguMetaById[cleanId];
      if (byId != null && byId.contentId.isNotEmpty) {
        return byId;
      }
      final fetched = await _fetchMiguTrackMetaByCopyrightId(
        cleanId,
        title: cleanTitle,
        artist: cleanArtist,
        cancelToken: cancelToken,
        rethrowTransportError: rethrowTransportError,
      );
      if (fetched != null) return fetched;
      return byId;
    }
    final firstArtist = cleanArtist.split(RegExp(r'[/,&、·]')).first.trim();
    final cacheKey = '${cleanTitle.toLowerCase()}|${firstArtist.toLowerCase()}';
    return _miguIdCache[cacheKey];
  }

  static Future<ResolvedAudioStream?> _resolveMiguDirectStream({
    required String copyrightId,
    required String contentId,
    CancelToken? cancelToken,
  }) async {
    final cid = copyrightId.trim();
    final content = contentId.trim();
    if (cid.isEmpty || content.isEmpty || (cancelToken?.isCancelled ?? false)) {
      return null;
    }
    final directUri =
        'https://c.musicapp.migu.cn/MIGUM2.0/v1.0/content/sub/listenSong.do?toneFlag=PQ&netType=00&userId=15548614588710179085069&ua=Android_migu&version=5.1&copyrightId=${Uri.encodeComponent(cid)}&contentId=${Uri.encodeComponent(content)}&resourceType=2&channel=0';
    final baseUri = Uri.parse(directUri);
    const miguHeaders = {'User-Agent': _desktopUa, 'channel': '0146951'};

    String resolvedCandidate = '';
    try {
      final resp = await _dio.get<ResponseBody>(
        directUri,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (s) => s != null && s < 400,
          headers: const {
            ...miguHeaders,
            'Range': 'bytes=0-1023',
          },
          receiveTimeout: const Duration(milliseconds: 3500),
        ),
      );
      final body = resp.data;
      if (cancelToken?.isCancelled ?? false) {
        if (body != null) {
          final sub = body.stream.listen((_) {});
          unawaited(sub.cancel().catchError((_) {}));
        }
        return null;
      }
      final status = resp.statusCode ?? 0;
      if (status >= 300 && status < 400) {
        if (body != null) {
          final sub = body.stream.listen((_) {});
          unawaited(sub.cancel().catchError((_) {}));
        }
        final rawLoc = (resp.headers.value('location') ?? '').trim();
        if (rawLoc.isNotEmpty) {
          final resolvedUri = baseUri.resolve(rawLoc);
          try {
            LxScriptRunner.validateExternalUrl(resolvedUri.toString());
            resolvedCandidate = upgradeToSecureUrl(resolvedUri.toString());
          } catch (_) {
            // 拒绝指向私网/回环或非法 scheme 的 SSRF 重定向目标
            resolvedCandidate = '';
          }
        }
      } else if (status == 200 || status == 206) {
        final ct = (resp.headers.value(Headers.contentTypeHeader) ?? '')
            .toLowerCase();
        final isJsonOrText = ct.contains('json') ||
            ct.contains('text/') ||
            ct.contains('html');
        List<int> bytes = const <int>[];
        if (body != null) {
          if (isJsonOrText) {
            final sub = body.stream.listen((_) {});
            unawaited(sub.cancel().catchError((_) {}));
          } else {
            bytes = await _collectMagicPrefix(body.stream);
          }
        }
        if (!isJsonOrText &&
            (ct.contains('audio/') ||
                ct.contains('octet-stream') ||
                inspectAudioMagicBytes(bytes, contentType: ct).isValid)) {
          resolvedCandidate = directUri;
        }
      } else if (body != null) {
        final sub = body.stream.listen((_) {});
        unawaited(sub.cancel().catchError((_) {}));
      }
    } catch (e) {
      if (_isNetworkOrTimeoutFailure(e)) {
        rethrow;
      }
      return null;
    }

    if (resolvedCandidate.isEmpty || isPoisonedAudioUrl(resolvedCandidate)) {
      return null;
    }

    final probe = await probeAudioStreamMagic(
      resolvedCandidate,
      headers: miguHeaders,
      cancelToken: cancelToken,
      fallbackQuality: AudioQuality.k128k,
    );
    if ((cancelToken?.isCancelled ?? false) || !probe.isValid) return null;
    final landedUrl = upgradeToSecureUrl(probe.resolvedUrl ?? resolvedCandidate);
    if (landedUrl.isEmpty || isPoisonedAudioUrl(landedUrl)) return null;
    try {
      LxScriptRunner.validateExternalUrl(landedUrl);
    } catch (_) {
      return null;
    }
    return ResolvedAudioStream(
      url: landedUrl,
      actualSource: 'migu-online',
      actualQuality: probe.detectedQuality ?? AudioQuality.k128k,
      headers: const {'User-Agent': _desktopUa},
    );
  }

  static Future<List<Track>> _searchMiguTracks(
    String cleanQuery, {
    required int limit,
    int page = 1,
    CancelToken? cancelToken,
  }) async {
    if (_circuitBreaker.isOpen('migu_search')) return const [];
    try {
      final uri =
          'https://pd.musicapp.migu.cn/MIGUM3.0/v1.0/content/search_all.do?text=${Uri.encodeComponent(cleanQuery)}&pageNo=$page&pageSize=$limit&searchSwitch=%7B%22song%22%3A1%7D';
      final resp = await _dio.get<dynamic>(
        uri,
        cancelToken: cancelToken,
        options: Options(
          headers: const {'channel': '0146951'},
          receiveTimeout: const Duration(milliseconds: 3500),
        ),
      );
      _circuitBreaker.recordSuccess('migu_search');
      final raw = _decodeJsonMap(resp.data);
      if (raw == null) return const [];
      final songs = (raw['songResultData'] as Map?)?['result'] as List?;
      if (songs == null || songs.isEmpty) return const [];

      final results = <Track>[];
      for (final item in songs) {
        if (item is! Map) continue;
        final rawCopyrightId = (item['copyrightId'] ?? '').toString().trim();
        final rawContentId = (item['contentId'] ?? '').toString().trim();
        final rawSongId = (item['id'] ?? '').toString().trim();
        final cid = rawCopyrightId.isNotEmpty
            ? rawCopyrightId
            : (rawContentId.isNotEmpty ? rawContentId : rawSongId);
        if (cid.isEmpty) continue;

        final cleanedTitle = _stripHtmlTags(item['name']?.toString() ?? '');
        final title = cleanedTitle.isEmpty ? '未知曲目' : cleanedTitle;

        final singerTokens = (item['singers'] as List?)
                ?.map((x) =>
                    x is Map ? _stripHtmlTags(x['name']?.toString() ?? '') : '')
                .where((s) => s.isNotEmpty)
                .toList() ??
            const <String>[];
        final artist =
            singerTokens.isNotEmpty ? singerTokens.join(' / ') : '群星';

        final albumsList = item['albums'] as List?;
        final rawAlbum = (albumsList != null &&
                albumsList.isNotEmpty &&
                albumsList.first is Map)
            ? (albumsList.first['name']?.toString() ?? '')
            : (item['album'] is Map
                ? (item['album']['name']?.toString() ?? '')
                : (item['album']?.toString() ?? ''));
        final cleanedAlbum = _stripHtmlTags(rawAlbum);
        final album = cleanedAlbum.isEmpty ? '单曲' : cleanedAlbum;

        var rawImg = '';
        final imgItems = item['imgItems'] as List?;
        if (imgItems != null) {
          for (final preferredSize in const ['03', '02']) {
            for (final img in imgItems) {
              if (img is Map &&
                  img['imgSizeType']?.toString() == preferredSize) {
                final candidate = img['img']?.toString().trim() ?? '';
                if (candidate.isNotEmpty) {
                  rawImg = candidate;
                  break;
                }
              }
            }
            if (rawImg.isNotEmpty) break;
          }
          if (rawImg.isEmpty) {
            for (final img in imgItems) {
              if (img is Map) {
                final candidate = img['img']?.toString().trim() ?? '';
                if (candidate.isNotEmpty) {
                  rawImg = candidate;
                  break;
                }
              }
            }
          }
        }
        final coverUrl = rawImg.isNotEmpty
            ? upgradeToSecureUrl(rawImg)
            : NeteaseMusicService.fallbackCoverFor(title, artist);

        _cacheMiguTrackMeta(
          title: title,
          artist: artist,
          copyrightId: cid,
          contentId: rawContentId,
          songId: rawSongId,
        );

        final isVipOnly = _isMiguVipOnlyItem(item);

        results.add(Track(
          id: 'mg_$cid',
          title: title,
          artist: artist,
          album: album,
          coverUrl: coverUrl,
          duration: _parseMiguDuration(item),
          source: isVipOnly ? 'migu-vip' : 'migu-online',
          audioUrl: null,
          lyrics: const [],
        ));
      }
      return results;
    } catch (e) {
      if (!(e is DioException && e.type == DioExceptionType.cancel)) {
        _circuitBreaker.recordFailure('migu_search');
      }
      rethrow;
    }
  }

  static const Set<String> _placeholderArtistNames = {
    '本地音乐',
    '本地音乐人',
    '未知歌手',
    '未知艺术家',
    '未知音频',
    '<unknown>',
    'unknown',
    '群星',
    'various artists',
  };

  /// 判断歌手名是否为空、占位符或纯数字
  static bool isPlaceholderArtist(String raw) => _isPlaceholderArtist(raw);

  static bool _isPlaceholderArtist(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) return true;
    if (_placeholderArtistNames.contains(trimmed)) return true;
    return RegExp(r'^\d+$').hasMatch(trimmed);
  }

  /// 跨源歌名与歌手匹配校验，避免搜偏串歌
  static bool _isCandidateMatch({
    required String targetTitle,
    required String targetArtist,
    required String candTitle,
    required String candArtist,
    Duration? targetDuration,
    Duration? candDuration,
    Duration durationTolerance = const Duration(seconds: 5),
    bool requireExactTitle = false,
    bool ignoreDuration = false,
  }) {
    final normTargetTitle = _normalizeForMatch(cleanSongTitle(targetTitle));
    final normCandTitle = _normalizeForMatch(cleanSongTitle(candTitle));
    if (normTargetTitle.isEmpty || normCandTitle.isEmpty) return false;

    final titleMatched = requireExactTitle
        ? normCandTitle == normTargetTitle
        : (normCandTitle == normTargetTitle ||
            normCandTitle.contains(normTargetTitle) ||
            normTargetTitle.contains(normCandTitle));
    if (!titleMatched) return false;

    final normTargetArtist = _normalizeForMatch(targetArtist);
    final normCandArtist = _normalizeForMatch(candArtist);
    if (!_isPlaceholderArtist(targetArtist) &&
        !_isPlaceholderArtist(candArtist) &&
        normTargetArtist.isNotEmpty &&
        normCandArtist.isNotEmpty) {
      final targetTokens = targetArtist
          .split(RegExp(r'[/,&、·]'))
          .map(_normalizeForMatch)
          .where((s) => s.isNotEmpty)
          .toList();
      final candTokens = candArtist
          .split(RegExp(r'[/,&、·]'))
          .map(_normalizeForMatch)
          .where((s) => s.isNotEmpty)
          .toList();
      final artistMatched = targetTokens.any((t) => normCandArtist.contains(t)) ||
          candTokens.any((c) => normTargetArtist.contains(c));
      if (!artistMatched) return false;
    }

    if (!ignoreDuration &&
        targetDuration != null &&
        targetDuration > Duration.zero &&
        candDuration != null &&
        candDuration > Duration.zero) {
      if ((targetDuration - candDuration).abs() > durationTolerance) {
        return false;
      }
    }
    return true;
  }

  /// 依据真实直链推断声学音源标识
  static String inferSourceFromUrl(String url, String originalSource) {
    final lower = url.toLowerCase();
    if (lower.contains('kuwo.cn')) return 'kuwo-sq';
    if (lower.contains('126.net') || lower.contains('163.com')) return 'netease-online';
    if (lower.contains('qq.com') || lower.contains('tencent.com')) return 'qq-online';
    if (lower.contains('kugou.com')) return 'kugou-online';
    if (lower.contains('migu.cn')) return 'migu-online';
    if (lower.contains('apple.com') || lower.contains('mzstatic.com')) {
      return 'itunes-preview';
    }
    if (lower.contains('mellow') ||
        originalSource.contains('preset') ||
        originalSource.contains('mellow')) {
      return 'mellow-preset';
    }
    return originalSource;
  }

  /// 依据直链格式诚实推断实际音质（明确为 `.mp3` / `format=mp3` 时最高标注 320K，严禁虚标 FLAC）
  static AudioQuality inferQualityFromUrl(
    String url, {
    AudioQuality? fallback,
  }) {
    final lower = url.toLowerCase();
    final isExplicitMp3 = lower.contains('.mp3') || lower.contains('format=mp3');
    if (!isExplicitMp3) {
      if (lower.contains('flac24bit') ||
          lower.contains('24bit') ||
          lower.contains('hires')) {
        return AudioQuality.flac24bit;
      }
      if (lower.contains('.flac') ||
          lower.contains('format=flac') ||
          lower.contains('.ape') ||
          lower.contains('lossless')) {
        if (fallback == AudioQuality.flac24bit && !lower.contains('16bit')) {
          return AudioQuality.flac24bit;
        }
        return AudioQuality.flac;
      }
    }
    if (lower.contains('128k') || lower.contains('br=128000')) {
      return AudioQuality.k128k;
    }
    if (isExplicitMp3 || lower.contains('320k') || lower.contains('hq')) {
      return AudioQuality.k320k;
    }
    return fallback ?? LxSourceEngine.instance.preferredQuality;
  }

  static const int _magicProbeMaxBytes = 4096;

  /// 校验音频流首包魔数字节，拦截 HTML/JSON 错误页、加密专有格式及随机高熵密文，
  /// 并从 FLAC `STREAMINFO` / WAV `fmt ` 等容器头中精准还原真实采样率与位深音质。
  @visibleForTesting
  static ({bool isValid, AudioQuality? detectedQuality, String reason})
      inspectAudioMagicBytes(
    List<int> bytes, {
    String? contentType,
    AudioQuality? fallbackQuality,
  }) {
    if (contentType != null && contentType.trim().isNotEmpty) {
      final lowerCt = contentType.toLowerCase();
      if (lowerCt.contains('text/html') ||
          lowerCt.contains('application/json') ||
          lowerCt.contains('text/plain') ||
          lowerCt.contains('application/xml') ||
          lowerCt.contains('text/xml')) {
        return (
          isValid: false,
          detectedQuality: null,
          reason: '非音频 Content-Type: $contentType',
        );
      }
    }

    if (bytes.isEmpty) {
      return (
        isValid: false,
        detectedQuality: null,
        reason: '音频首包为空',
      );
    }
    if (bytes.length < 4) {
      return (
        isValid: false,
        detectedQuality: null,
        reason: '音频首包长度不足 (${bytes.length} bytes)',
      );
    }

    var textStart = 0;
    if (bytes.length >= 3 &&
        (bytes[0] & 0xFF) == 0xEF &&
        (bytes[1] & 0xFF) == 0xBB &&
        (bytes[2] & 0xFF) == 0xBF) {
      textStart = 3;
    }
    while (textStart < bytes.length &&
        (bytes[textStart] == 0x20 ||
            bytes[textStart] == 0x09 ||
            bytes[textStart] == 0x0A ||
            bytes[textStart] == 0x0D)) {
      textStart++;
    }
    if (textStart < bytes.length) {
      final previewEnd = math.min(bytes.length, textStart + 64);
      final trimmedAscii = String.fromCharCodes(
        bytes.sublist(textStart, previewEnd).map((b) => b & 0xFF),
      ).toLowerCase();
      if (trimmedAscii.startsWith('<!doctype') ||
          trimmedAscii.startsWith('<html') ||
          trimmedAscii.startsWith('<head') ||
          trimmedAscii.startsWith('<body') ||
          trimmedAscii.startsWith('<script') ||
          trimmedAscii.startsWith('<?xml') ||
          trimmedAscii.startsWith('<xml') ||
          trimmedAscii.startsWith('<error') ||
          trimmedAscii.startsWith('<message')) {
        return (
          isValid: false,
          detectedQuality: null,
          reason: '拦截 HTML/XML 非音频响应',
        );
      }
      if (trimmedAscii.startsWith('{') || trimmedAscii.startsWith('[')) {
        final hasBinaryCtrl = bytes
            .sublist(textStart, math.min(bytes.length, textStart + 32))
            .any((b) {
          final v = b & 0xFF;
          return v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D;
        });
        if (!hasBinaryCtrl) {
          return (
            isValid: false,
            detectedQuality: null,
            reason: '拦截 JSON 错误响应',
          );
        }
      }
    }

    final rawPrefix = String.fromCharCodes(
      bytes.sublist(0, math.min(bytes.length, 32)).map((b) => b & 0xFF),
    ).toLowerCase();
    if (rawPrefix.startsWith('yeelion-kuwo') || rawPrefix.startsWith('kwm')) {
      return (
        isValid: false,
        detectedQuality: null,
        reason: '拦截酷我专有加密音频 (yeelion-kuwo/kwm)',
      );
    }
    if (rawPrefix.startsWith('qmc') ||
        rawPrefix.startsWith('mflac') ||
        rawPrefix.startsWith('mgg')) {
      return (
        isValid: false,
        detectedQuality: null,
        reason: '拦截 QQ 专有加密音频 (qmc/mflac)',
      );
    }
    if (rawPrefix.startsWith('ctenfdam') || rawPrefix.startsWith('ncm')) {
      return (
        isValid: false,
        detectedQuality: null,
        reason: '拦截网易云专有加密音频 (ctenfdam/ncm)',
      );
    }

    final lossyFallback = fallbackQuality == AudioQuality.k128k
        ? AudioQuality.k128k
        : AudioQuality.k320k;

    // FLAC (`fLaC`)
    if ((bytes[0] & 0xFF) == 0x66 &&
        (bytes[1] & 0xFF) == 0x4C &&
        (bytes[2] & 0xFF) == 0x61 &&
        (bytes[3] & 0xFF) == 0x43) {
      if (bytes.length >= 22 && (bytes[4] & 0x7F) == 0x00) {
        final sampleRate = ((bytes[18] & 0xFF) << 12) |
            ((bytes[19] & 0xFF) << 4) |
            ((bytes[20] & 0xF0) >> 4);
        final bitsPerSample =
            (((bytes[20] & 0x01) << 4) | ((bytes[21] & 0xF0) >> 4)) + 1;
        final detected = (bitsPerSample >= 24 || sampleRate > 48000)
            ? AudioQuality.flac24bit
            : AudioQuality.flac;
        return (
          isValid: true,
          detectedQuality: detected,
          reason: 'FLAC (${sampleRate}Hz/${bitsPerSample}bit)',
        );
      }
      return (
        isValid: true,
        detectedQuality: AudioQuality.flac,
        reason: 'FLAC 容器头',
      );
    }

    // ID3 (`ID3`)
    if ((bytes[0] & 0xFF) == 0x49 &&
        (bytes[1] & 0xFF) == 0x44 &&
        (bytes[2] & 0xFF) == 0x33) {
      return (
        isValid: true,
        detectedQuality: lossyFallback,
        reason: 'MP3 ID3v2 容器头',
      );
    }

    // ISO BMFF `ftyp` (M4A / MP4)
    if (bytes.length >= 8 &&
        (bytes[4] & 0xFF) == 0x66 &&
        (bytes[5] & 0xFF) == 0x74 &&
        (bytes[6] & 0xFF) == 0x79 &&
        (bytes[7] & 0xFF) == 0x70) {
      return (
        isValid: true,
        detectedQuality: lossyFallback,
        reason: 'ISO BMFF (M4A/MP4) 容器头',
      );
    }

    // Ogg (`OggS`)
    if ((bytes[0] & 0xFF) == 0x4F &&
        (bytes[1] & 0xFF) == 0x67 &&
        (bytes[2] & 0xFF) == 0x67 &&
        (bytes[3] & 0xFF) == 0x53) {
      return (
        isValid: true,
        detectedQuality: lossyFallback,
        reason: 'Ogg 容器头',
      );
    }

    // WAV (`RIFF....WAVE`)
    if (bytes.length >= 12 &&
        (bytes[0] & 0xFF) == 0x52 &&
        (bytes[1] & 0xFF) == 0x49 &&
        (bytes[2] & 0xFF) == 0x46 &&
        (bytes[3] & 0xFF) == 0x46 &&
        (bytes[8] & 0xFF) == 0x57 &&
        (bytes[9] & 0xFF) == 0x41 &&
        (bytes[10] & 0xFF) == 0x56 &&
        (bytes[11] & 0xFF) == 0x45) {
      final wavQuality = _detectWavQuality(bytes) ?? AudioQuality.flac;
      return (
        isValid: true,
        detectedQuality: wavQuality,
        reason: 'RIFF WAVE 容器头',
      );
    }

    // 无 ID3 头的裸 MPEG 音频帧同步校验
    final mpegQuality = _inspectRawMpegFrames(bytes, fallbackQuality);
    if (mpegQuality != null) {
      return (
        isValid: true,
        detectedQuality: mpegQuality,
        reason: '裸 MPEG 帧同步头',
      );
    }

    // 无容器头的裸 ADTS AAC 帧同步校验（MPEG Layer 为 00，与 MP1/2/3 互斥）
    final adtsQuality = _inspectRawAdtsAacFrames(bytes, lossyFallback);
    if (adtsQuality != null) {
      return (
        isValid: true,
        detectedQuality: adtsQuality,
        reason: '裸 ADTS AAC 帧同步头',
      );
    }

    return (
      isValid: false,
      detectedQuality: null,
      reason: '前 32 字节未识别合法音频容器头',
    );
  }

  static AudioQuality? _detectWavQuality(List<int> bytes) {
    var offset = 12;
    while (offset + 8 <= bytes.length) {
      final isFmt = (bytes[offset] & 0xFF) == 0x66 &&
          (bytes[offset + 1] & 0xFF) == 0x6D &&
          (bytes[offset + 2] & 0xFF) == 0x74 &&
          (bytes[offset + 3] & 0xFF) == 0x20;
      final subSize = (bytes[offset + 4] & 0xFF) |
          ((bytes[offset + 5] & 0xFF) << 8) |
          ((bytes[offset + 6] & 0xFF) << 16) |
          ((bytes[offset + 7] & 0xFF) << 24);
      if (isFmt && offset + 24 <= bytes.length) {
        final sampleRate = (bytes[offset + 12] & 0xFF) |
            ((bytes[offset + 13] & 0xFF) << 8) |
            ((bytes[offset + 14] & 0xFF) << 16) |
            ((bytes[offset + 15] & 0xFF) << 24);
        final bitsPerSample = (bytes[offset + 22] & 0xFF) |
            ((bytes[offset + 23] & 0xFF) << 8);
        if (bitsPerSample >= 24 || sampleRate > 48000) {
          return AudioQuality.flac24bit;
        }
        return AudioQuality.flac;
      }
      if (subSize < 0) break;
      final next = offset + 8 + subSize + (subSize & 1);
      if (next <= offset) break;
      offset = next;
    }
    return null;
  }

  static ({
    int version,
    int layer,
    int sampleRateIdx,
    int bitrateKbps,
    int frameLen,
  })? _parseMpegFrameHeader(List<int> bytes, int offset) {
    if (offset < 0 || offset + 4 > bytes.length) return null;
    final b0 = bytes[offset] & 0xFF;
    final b1 = bytes[offset + 1] & 0xFF;
    final b2 = bytes[offset + 2] & 0xFF;
    if (b0 != 0xFF || (b1 & 0xE0) != 0xE0) return null;

    final version = (b1 >> 3) & 0x03;
    final layer = (b1 >> 1) & 0x03;
    final bitrateIdx = (b2 >> 4) & 0x0F;
    final sampleRateIdx = (b2 >> 2) & 0x03;
    final padding = (b2 >> 1) & 0x01;

    if (version == 1 ||
        layer == 0 ||
        bitrateIdx == 0 ||
        bitrateIdx == 15 ||
        sampleRateIdx == 3) {
      return null;
    }

    const sampleRateTable = <int, List<int>>{
      3: [44100, 48000, 32000],
      2: [22050, 24000, 16000],
      0: [11025, 12000, 8000],
    };
    final rates = sampleRateTable[version];
    if (rates == null) return null;
    final sampleRate = rates[sampleRateIdx];

    const v1L3 = [
      0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320,
    ];
    const v1L2 = [
      0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384,
    ];
    const v1L1 = [
      0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448,
    ];
    const v2L23 = [
      0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160,
    ];
    const v2L1 = [
      0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256,
    ];

    final int bitrateKbps;
    if (version == 3) {
      bitrateKbps = layer == 3
          ? v1L1[bitrateIdx]
          : (layer == 2 ? v1L2[bitrateIdx] : v1L3[bitrateIdx]);
    } else {
      bitrateKbps = layer == 3 ? v2L1[bitrateIdx] : v2L23[bitrateIdx];
    }
    if (bitrateKbps <= 0) return null;

    final int frameLen;
    if (layer == 3) {
      frameLen = ((12 * bitrateKbps * 1000) ~/ sampleRate + padding) * 4;
    } else {
      final coef = (version == 3 || layer == 2) ? 144 : 72;
      frameLen = (coef * bitrateKbps * 1000) ~/ sampleRate + padding;
    }
    if (frameLen < 24 || frameLen > 4096) return null;

    return (
      version: version,
      layer: layer,
      sampleRateIdx: sampleRateIdx,
      bitrateKbps: bitrateKbps,
      frameLen: frameLen,
    );
  }

  static bool _hasMpegVbrTag(List<int> bytes, int start, int end) {
    if (end - start < 16) return false;
    final limit = math.min(end, start + 64);
    final slice = String.fromCharCodes(
      bytes.sublist(start, limit).map((b) => b & 0xFF),
    );
    return slice.contains('Xing') ||
        slice.contains('Info') ||
        slice.contains('VBRI');
  }

  static AudioQuality? _inspectRawMpegFrames(
    List<int> bytes,
    AudioQuality? fallbackQuality,
  ) {
    final scanLimit = math.min(32, bytes.length - 4);
    for (var i = 0; i <= scanLimit; i++) {
      final first = _parseMpegFrameHeader(bytes, i);
      if (first == null) continue;

      final nextOffset = i + first.frameLen;
      if (bytes.length >= nextOffset + 4) {
        final second = _parseMpegFrameHeader(bytes, nextOffset);
        if (second != null &&
            second.version == first.version &&
            second.layer == first.layer &&
            second.sampleRateIdx == first.sampleRateIdx) {
          final hasVbrHeader = _hasMpegVbrTag(
            bytes,
            i,
            math.min(bytes.length, nextOffset),
          );
          if (hasVbrHeader) {
            return fallbackQuality == AudioQuality.k128k
                ? AudioQuality.k128k
                : AudioQuality.k320k;
          }
          return first.bitrateKbps >= 192
              ? AudioQuality.k320k
              : AudioQuality.k128k;
        }
        continue;
      }

      if (i == 0 && first.version == 3 && first.layer == 1) {
        return first.bitrateKbps >= 192
            ? AudioQuality.k320k
            : AudioQuality.k128k;
      }
    }
    return null;
  }

  static ({
    int samplingFreqIdx,
    int channelConfig,
    int frameLen,
  })? _parseAdtsFrameHeader(List<int> bytes, int offset) {
    if (offset < 0 || offset + 7 > bytes.length) return null;
    final b0 = bytes[offset] & 0xFF;
    final b1 = bytes[offset + 1] & 0xFF;
    // ADTS 同步字 12-bit 0xFFF 且 MPEG Layer 位为 00（b1 & 0x06 == 0）
    if (b0 != 0xFF || (b1 & 0xF6) != 0xF0) return null;

    final protectionAbsent = b1 & 0x01;
    final b2 = bytes[offset + 2] & 0xFF;
    final samplingFreqIdx = (b2 >> 2) & 0x0F;
    if (samplingFreqIdx >= 13) return null;

    final b3 = bytes[offset + 3] & 0xFF;
    final channelConfig = ((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03);
    if (channelConfig > 7) return null;

    final b4 = bytes[offset + 4] & 0xFF;
    final b5 = bytes[offset + 5] & 0xFF;
    final frameLen = ((b3 & 0x03) << 11) | (b4 << 3) | ((b5 >> 5) & 0x07);
    final minHeaderLen = protectionAbsent == 1 ? 7 : 9;
    if (frameLen < minHeaderLen || frameLen > 4096) return null;

    return (
      samplingFreqIdx: samplingFreqIdx,
      channelConfig: channelConfig,
      frameLen: frameLen,
    );
  }

  static AudioQuality? _inspectRawAdtsAacFrames(
    List<int> bytes,
    AudioQuality lossyFallback,
  ) {
    if (bytes.length < 7) return null;
    final scanLimit = math.min(32, bytes.length - 7);
    for (var i = 0; i <= scanLimit; i++) {
      final first = _parseAdtsFrameHeader(bytes, i);
      if (first == null) continue;

      final nextOffset = i + first.frameLen;
      if (bytes.length >= nextOffset + 7) {
        final second = _parseAdtsFrameHeader(bytes, nextOffset);
        if (second != null &&
            second.samplingFreqIdx == first.samplingFreqIdx &&
            second.channelConfig == first.channelConfig) {
          return lossyFallback;
        }
        continue;
      }
      if (nextOffset + 1 < bytes.length) {
        final nb0 = bytes[nextOffset] & 0xFF;
        final nb1 = bytes[nextOffset + 1] & 0xFF;
        if (nb0 == 0xFF && (nb1 & 0xF6) == 0xF0) {
          return lossyFallback;
        }
        continue;
      }
      if (i == 0) {
        return lossyFallback;
      }
    }
    return null;
  }

  static Future<List<int>> _collectMagicPrefix(
    Stream<List<int>> stream, {
    Duration timeout = const Duration(milliseconds: 3000),
  }) async {
    final collected = <int>[];
    final doneCompleter = Completer<void>();
    late final StreamSubscription<List<int>> sub;
    sub = stream.listen(
      (chunk) {
        final need = _magicProbeMaxBytes - collected.length;
        if (need > 0) {
          collected.addAll(
            chunk.length <= need ? chunk : chunk.sublist(0, need),
          );
        }
        if (collected.length >= _magicProbeMaxBytes &&
            !doneCompleter.isCompleted) {
          unawaited(sub.cancel().catchError((_) {}));
          doneCompleter.complete();
        }
      },
      onError: (Object _) {
        if (!doneCompleter.isCompleted) doneCompleter.complete();
      },
      onDone: () {
        if (!doneCompleter.isCompleted) doneCompleter.complete();
      },
      cancelOnError: true,
    );
    await doneCompleter.future.timeout(timeout, onTimeout: () {
      unawaited(sub.cancel().catchError((_) {}));
    });
    return collected;
  }

  /// 对目标音频直链发起轻量 Range GET（上限 4KB），执行重定向校验与首包魔数门禁，
  /// 严禁放行 HTML/JSON 错误响应或专有加密格式文件。
  static Future<
      ({
        bool isValid,
        String? resolvedUrl,
        AudioQuality? detectedQuality,
        String reason,
      })> probeAudioStreamMagic(
    String url, {
    Map<String, String>? headers,
    http.Client? customClient,
    CancelToken? cancelToken,
    AudioQuality? fallbackQuality,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      return (
        isValid: false,
        resolvedUrl: null,
        detectedQuality: null,
        reason: '请求已取消',
      );
    }

    final trimmed = url.trim();
    if (trimmed.isEmpty || isPoisonedAudioUrl(trimmed)) {
      return (
        isValid: false,
        resolvedUrl: null,
        detectedQuality: null,
        reason: '链接为空或命中黑名单',
      );
    }

    if (trimmed.toLowerCase().startsWith('memory://')) {
      return (
        isValid: true,
        resolvedUrl: trimmed,
        detectedQuality: fallbackQuality,
        reason: '内存测试流放行',
      );
    }

    if (customClient == null &&
        (isRunningInTest || _isOfflineTestStubUrl(trimmed))) {
      return (
        isValid: true,
        resolvedUrl: upgradeToSecureUrl(trimmed),
        detectedQuality: fallbackQuality,
        reason: '测试桩离线隔离放行',
      );
    }

    final probed = await _unwrapAndProbeStream(
      trimmed,
      headers: headers,
      customClient: customClient,
      maxRedirects: 5,
      cancelToken: cancelToken,
      fallbackQuality: fallbackQuality,
    );
    if (probed == null) {
      return (
        isValid: false,
        resolvedUrl: null,
        detectedQuality: null,
        reason: '重定向或首包魔数校验未通过',
      );
    }
    return (
      isValid: true,
      resolvedUrl: probed.url,
      detectedQuality: probed.detectedQuality,
      reason: probed.reason,
    );
  }

  static AudioQuality _qualityFromNeteaseResult(
    NeteaseStreamResult res,
    String resolvedUrl,
  ) {
    final inferred = inferQualityFromUrl(
      resolvedUrl,
      fallback: AudioQuality.k320k,
    );
    if (res.quality == NeteaseQuality.br128k ||
        (res.bitrate > 0 && res.bitrate < 160000)) {
      return AudioQuality.k128k;
    }
    if (res.quality == NeteaseQuality.br192k ||
        res.quality == NeteaseQuality.br320k) {
      return AudioQuality.k320k;
    }
    return inferred.bitrate > AudioQuality.k320k.bitrate
        ? AudioQuality.k320k
        : inferred;
  }

  static Map<String, String>? _defaultHeadersForSource(String source) {
    final s = source.toLowerCase();
    if (s.contains('netease') || s == 'wy') {
      return const {'Referer': 'https://music.163.com/'};
    }
    if (s.contains('kuwo') || s == 'kw') {
      return const {'User-Agent': _desktopUa};
    }
    if (s.contains('qq') || s == 'tx') {
      return const {'Referer': 'https://y.qq.com/'};
    }
    return null;
  }

  static bool _isNetworkOrTimeoutFailure(Object error) {
    if (error is DioException) {
      if (error.type == DioExceptionType.cancel) return false;
      final status = error.response?.statusCode ?? 0;
      return status == 0 || status >= 500;
    }
    return true;
  }

  static Future<ResolvedAudioStream?> _raceFirstCompleteStream(
    List<Future<ResolvedAudioStream?> Function()> racers,
    CancelToken raceCancel, {
    CancelToken? outerCancelToken,
  }) async {
    if (racers.isEmpty) return null;
    final completer = Completer<ResolvedAudioStream?>();
    ResolvedAudioStream? bestTrial;
    var remaining = racers.length;

    void finish(ResolvedAudioStream? winner) {
      if (winner != null && !winner.isPreview && !raceCancel.isCancelled) {
        raceCancel.cancel('竞速命中完整音源');
      }
      if (!completer.isCompleted) {
        completer.complete(winner);
      }
    }

    if (outerCancelToken != null) {
      unawaited(outerCancelToken.whenCancel.then((_) {
        if (!raceCancel.isCancelled) {
          raceCancel.cancel('上级取消');
        }
        finish(null);
      }));
    }

    for (final racer in racers) {
      unawaited(() async {
        try {
          final result = await racer();
          if (completer.isCompleted) return;
          if (result != null && result.url.isNotEmpty) {
            if (!result.isPreview) {
              finish(result);
              return;
            } else if (bestTrial == null ||
                result.actualQuality.bitrate > bestTrial!.actualQuality.bitrate) {
              bestTrial = result;
            }
          }
        } catch (_) {}
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          finish(bestTrial);
        }
      }());
    }

    return completer.future;
  }

  /// 主源优先对冲调度（Primary-Preferred Hedged Resolution）：
  /// 当存在活跃自定义/内置落雪脚本主源时给予 1800ms 优先窗口，窗口期内副源提前命中时
  /// 先暂存最佳完整流而不取消其余通道；主源返回达标流立即采纳，若主源失败或超窗则零等待切换至最佳暂存完整流。
  static Future<ResolvedAudioStream?> _raceWithPrimaryPreference({
    required Future<ResolvedAudioStream?> Function()? primaryRacer,
    required List<Future<ResolvedAudioStream?> Function()> secondaryRacers,
    required AudioQuality requestedQuality,
    required CancelToken raceCancel,
    CancelToken? outerCancelToken,
    Duration primaryWindow = const Duration(milliseconds: 1800),
  }) async {
    final totalRacers =
        (primaryRacer != null ? 1 : 0) + secondaryRacers.length;
    if (totalRacers == 0) return null;

    if (primaryRacer == null) {
      return _raceFirstCompleteStream(
        secondaryRacers,
        raceCancel,
        outerCancelToken: outerCancelToken,
      );
    }

    final completer = Completer<ResolvedAudioStream?>();
    ResolvedAudioStream? bestSecondaryFull;
    ResolvedAudioStream? bestTrial;
    var primaryFinished = false;
    var windowElapsed = false;
    var remaining = totalRacers;
    Timer? windowTimer;

    void finish(ResolvedAudioStream? winner) {
      windowTimer?.cancel();
      windowTimer = null;
      if (winner != null && !winner.isPreview && !raceCancel.isCancelled) {
        raceCancel.cancel('竞速命中完整音源');
      }
      if (!completer.isCompleted) {
        completer.complete(winner);
      }
    }

    void considerSecondaryFull(ResolvedAudioStream stream) {
      if (bestSecondaryFull == null ||
          stream.actualQuality.bitrate >
              bestSecondaryFull!.actualQuality.bitrate) {
        bestSecondaryFull = stream;
      }
    }

    void considerTrial(ResolvedAudioStream stream) {
      if (bestTrial == null ||
          stream.actualQuality.bitrate > bestTrial!.actualQuality.bitrate) {
        bestTrial = stream;
      }
    }

    if (outerCancelToken != null) {
      unawaited(outerCancelToken.whenCancel.then((_) {
        if (!raceCancel.isCancelled) {
          raceCancel.cancel('上级取消');
        }
        finish(null);
      }));
    }

    windowTimer = Timer(primaryWindow, () {
      windowElapsed = true;
      if (completer.isCompleted) return;
      if (bestSecondaryFull != null) {
        finish(bestSecondaryFull);
      }
    });

    unawaited(() async {
      try {
        final result = await primaryRacer();
        if (completer.isCompleted) return;
        primaryFinished = true;
        if (result != null && result.url.isNotEmpty) {
          if (!result.isPreview) {
            final bestSec = bestSecondaryFull;
            if (bestSec != null &&
                result.actualQuality.bitrate < requestedQuality.bitrate &&
                bestSec.actualQuality.bitrate > result.actualQuality.bitrate) {
              finish(bestSec);
            } else {
              finish(result);
            }
            return;
          } else {
            considerTrial(result);
          }
        }
        if (bestSecondaryFull != null) {
          finish(bestSecondaryFull);
          return;
        }
      } catch (_) {
        primaryFinished = true;
        if (!completer.isCompleted && bestSecondaryFull != null) {
          finish(bestSecondaryFull);
          return;
        }
      }
      remaining--;
      if (remaining <= 0 && !completer.isCompleted) {
        finish(bestSecondaryFull ?? bestTrial);
      }
    }());

    for (final racer in secondaryRacers) {
      unawaited(() async {
        try {
          final result = await racer();
          if (completer.isCompleted) return;
          if (result != null && result.url.isNotEmpty) {
            if (!result.isPreview) {
              considerSecondaryFull(result);
              if (primaryFinished || windowElapsed) {
                finish(bestSecondaryFull);
                return;
              }
            } else {
              considerTrial(result);
            }
          }
        } catch (_) {}
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          finish(bestSecondaryFull ?? bestTrial);
        }
      }());
    }

    return completer.future;
  }

  static List<String> _kuwoMobiBrLadder(AudioQuality preferred) {
    switch (preferred) {
      case AudioQuality.flac24bit:
      case AudioQuality.flac:
        return const ['2000kflac', '320kmp3', '128kmp3'];
      case AudioQuality.k320k:
        return const ['320kmp3', '128kmp3'];
      case AudioQuality.k128k:
        return const ['128kmp3'];
    }
  }

  static AudioQuality _qualityFromKuwoMobiPayload({
    required String url,
    required String format,
    required int bitrate,
    required String requestedBr,
  }) {
    final lowerFormat = format.toLowerCase();
    final lowerUrl = url.toLowerCase();
    final kbps = bitrate > 10000 ? bitrate ~/ 1000 : bitrate;

    if (lowerFormat.contains('flac') ||
        lowerFormat.contains('ape') ||
        lowerUrl.contains('.flac')) {
      if (lowerFormat.contains('24') ||
          lowerUrl.contains('24bit') ||
          lowerUrl.contains('hires')) {
        return AudioQuality.flac24bit;
      }
      return AudioQuality.flac;
    }
    if (kbps >= 256) return AudioQuality.k320k;
    if (kbps > 0 && kbps < 256) return AudioQuality.k128k;
    if (requestedBr.contains('320')) return AudioQuality.k320k;
    if (requestedBr.contains('128')) return AudioQuality.k128k;
    return inferQualityFromUrl(url, fallback: AudioQuality.k320k);
  }

  /// 通过酷我 mobi.s 签名直链接口按音质阶梯取流，剔除 duration<=15s 或黑名单防盗链短音频
  static Future<ResolvedAudioStream?> _fetchKuwoMobiStream(
    String mid,
    AudioQuality preferred, {
    CancelToken? cancelToken,
  }) async {
    final cleanMid = mid.trim();
    if (cleanMid.isEmpty || (cancelToken?.isCancelled ?? false)) return null;

    for (final br in _kuwoMobiBrLadder(preferred)) {
      if (cancelToken?.isCancelled ?? false) return null;
      final mobiUri =
          'http://mobi.kuwo.cn/mobi.s?f=web&user=0&source=kwplayer_ar_5.1.0.0_B_jiakong_vh.apk&type=convert_url_with_sign&rid=$cleanMid&br=$br';
      try {
        final resp = await _dio.get<List<int>>(
          mobiUri,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(milliseconds: 2400),
          ),
        );
        if (resp.statusCode != 200 || resp.data == null) continue;
        final decoded = jsonDecode(utf8.decode(resp.data!));
        if (decoded is! Map) continue;
        final payload = decoded['data'] is Map ? decoded['data'] as Map : decoded;
        final rawUrl = (payload['url'] ?? '').toString().trim();
        if (!rawUrl.startsWith('http://') && !rawUrl.startsWith('https://')) {
          continue;
        }
        if (isPoisonedAudioUrl(rawUrl)) continue;

        final hasDuration =
            payload.containsKey('duration') && payload['duration'] != null;
        final durationSec = (payload['duration'] as num?)?.toInt() ??
            int.tryParse(payload['duration']?.toString() ?? '') ??
            0;
        if (hasDuration && durationSec <= 15) {
          continue;
        }

        final bitrate = (payload['bitrate'] as num?)?.toInt() ??
            int.tryParse(payload['bitrate']?.toString() ?? '') ??
            0;
        final format = (payload['format'] ?? '').toString().trim();
        final safeUrl = upgradeToSecureUrl(rawUrl);
        final payloadQuality = _qualityFromKuwoMobiPayload(
          url: safeUrl,
          format: format,
          bitrate: bitrate,
          requestedBr: br,
        );
        const headers = {'User-Agent': _desktopUa};
        final probe = await probeAudioStreamMagic(
          safeUrl,
          headers: headers,
          cancelToken: cancelToken,
          fallbackQuality: payloadQuality,
        );
        if (!probe.isValid) continue;
        final finalUrl = upgradeToSecureUrl(probe.resolvedUrl ?? safeUrl);
        if (finalUrl.isEmpty || isPoisonedAudioUrl(finalUrl)) continue;

        return ResolvedAudioStream(
          url: finalUrl,
          actualSource: 'kuwo-sq',
          actualQuality: probe.detectedQuality ?? payloadQuality,
          headers: headers,
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) return null;
      } catch (_) {}
    }
    return null;
  }

  @visibleForTesting
  static Future<ResolvedAudioStream?> fetchKuwoMobiStreamForTest(
    String mid,
    AudioQuality preferred, {
    CancelToken? cancelToken,
  }) =>
      _fetchKuwoMobiStream(mid, preferred, cancelToken: cancelToken);

  static const List<String> _kugouNoiseTokens = [
    '伴奏',
    '降调',
    '升调',
    '片段',
    '铃声',
    '试听',
    '消音',
    '纯音乐',
    'inst',
    'instrumental',
    'karaoke',
    'dj',
    'remix',
    'cover',
    '翻唱',
    'live',
    '现场',
  ];

  static bool _isKugouUndesiredVariant({
    required String targetTitle,
    required String candTitle,
  }) {
    final lowerTarget = targetTitle.toLowerCase();
    final lowerCand = candTitle.toLowerCase();
    for (final token in _kugouNoiseTokens) {
      if (lowerCand.contains(token) && !lowerTarget.contains(token)) {
        return true;
      }
    }
    return false;
  }

  static AudioQuality _qualityFromKugouPlayInfo(
    Map<dynamic, dynamic> infoData,
    String url,
  ) {
    final ext = (infoData['extName'] ?? '').toString().trim().toLowerCase();
    final bitrate = (infoData['bitRate'] as num?)?.toInt() ?? 0;
    final kbps = bitrate > 10000 ? bitrate ~/ 1000 : bitrate;
    if (ext == 'flac' || ext == 'ape') {
      return AudioQuality.flac;
    }
    if (kbps >= 256) return AudioQuality.k320k;
    if (kbps > 0 && kbps < 256) return AudioQuality.k128k;
    return inferQualityFromUrl(url, fallback: AudioQuality.k320k);
  }

  /// 酷狗前 5 候选精准匹配取流（校验歌手名与时长，过滤伴奏/降调片段与 privilege==10 空链）
  static Future<ResolvedAudioStream?> _searchAndResolveKugouStream({
    required String targetTitle,
    required String targetArtist,
    Duration? expectedDuration,
    CancelToken? cancelToken,
  }) async {
    if (targetTitle.isEmpty || (cancelToken?.isCancelled ?? false)) {
      return null;
    }
    final firstArtist = targetArtist.split(RegExp(r'[/,&、·]')).first.trim();
    final simplifiedTitle = cleanSongTitle(targetTitle);
    final queries = <String>{
      if (firstArtist.isNotEmpty) '$targetTitle $firstArtist'.trim(),
      if (simplifiedTitle.isNotEmpty && firstArtist.isNotEmpty)
        '$simplifiedTitle $firstArtist'.trim(),
      if (simplifiedTitle.isNotEmpty) simplifiedTitle,
      targetTitle,
    }.where((q) => q.isNotEmpty).take(2).toList();

    for (final q in queries) {
      if (cancelToken?.isCancelled ?? false) return null;
      final searchUri =
          'http://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=${Uri.encodeComponent(q)}&page=1&pagesize=5';
      final resp = await _dio.get<List<int>>(
        searchUri,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: const Duration(milliseconds: 2200),
        ),
      );
      if (resp.statusCode != 200 || resp.data == null) continue;
      final data = jsonDecode(utf8.decode(resp.data!));
      if (data is! Map) continue;
      final songs = data['data']?['info'] as List?;
      if (songs == null || songs.isEmpty) continue;

      for (final item in songs.take(5)) {
        if (cancelToken?.isCancelled ?? false) return null;
        if (item is! Map) continue;

        final searchPrivilege = (item['privilege'] as num?)?.toInt() ?? 0;
        if (searchPrivilege == 10) continue;

        final sName =
            (item['songname'] ?? item['filename'] ?? '').toString().trim();
        final sArtist = (item['singername'] ?? '').toString().trim();
        if (sName.isEmpty) continue;
        if (targetArtist.isNotEmpty && sArtist.isEmpty) continue;

        if (_isKugouUndesiredVariant(
          targetTitle: targetTitle,
          candTitle: sName,
        )) {
          continue;
        }

        final candDurSec = (item['duration'] as num?)?.toInt() ?? 0;
        if (candDurSec > 0 &&
            candDurSec <= 45 &&
            (expectedDuration == null ||
                expectedDuration == Duration.zero ||
                expectedDuration.inSeconds > 60)) {
          continue;
        }

        if (!_isCandidateMatch(
          targetTitle: targetTitle,
          targetArtist: targetArtist,
          candTitle: sName,
          candArtist: sArtist,
          targetDuration: expectedDuration,
          candDuration:
              candDurSec > 0 ? Duration(seconds: candDurSec) : null,
          durationTolerance: const Duration(seconds: 15),
        )) {
          continue;
        }

        final hash = (item['hash'] ?? '').toString().trim();
        if (hash.isEmpty) continue;

        final infoUri =
            'http://m.kugou.com/app/i/getSongInfo.php?cmd=playInfo&hash=$hash';
        final infoResp = await _dio.get<List<int>>(
          infoUri,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(milliseconds: 2200),
          ),
        );
        if (infoResp.statusCode != 200 || infoResp.data == null) continue;
        final infoData = jsonDecode(utf8.decode(infoResp.data!));
        if (infoData is! Map) continue;

        final infoPrivilege = (infoData['privilege'] as num?)?.toInt() ?? 0;
        if (infoPrivilege == 10) continue;

        final timeLengthSec = (infoData['timeLength'] as num?)?.toInt() ?? 0;
        if (timeLengthSec > 0 &&
            timeLengthSec <= 45 &&
            (expectedDuration == null ||
                expectedDuration == Duration.zero ||
                expectedDuration.inSeconds > 60)) {
          continue;
        }
        if (expectedDuration != null &&
            expectedDuration > Duration.zero &&
            timeLengthSec > 0 &&
            (expectedDuration - Duration(seconds: timeLengthSec)).abs() >
                const Duration(seconds: 15)) {
          continue;
        }

        var url = (infoData['url'] ?? '').toString().trim();
        if (url.isEmpty && infoData['backup_url'] is List) {
          for (final b in infoData['backup_url'] as List) {
            final cand = b?.toString().trim() ?? '';
            if (cand.startsWith('http')) {
              url = cand;
              break;
            }
          }
        }
        if (url.isEmpty ||
            (!url.startsWith('http://') && !url.startsWith('https://')) ||
            isPoisonedAudioUrl(url)) {
          continue;
        }

        final safeUrl = upgradeToSecureUrl(url);
        final payloadQuality = _qualityFromKugouPlayInfo(infoData, safeUrl);
        const headers = {'User-Agent': _desktopUa};
        final probe = await probeAudioStreamMagic(
          safeUrl,
          headers: headers,
          cancelToken: cancelToken,
          fallbackQuality: payloadQuality,
        );
        if (!probe.isValid) continue;
        final finalUrl = upgradeToSecureUrl(probe.resolvedUrl ?? safeUrl);
        if (finalUrl.isEmpty || isPoisonedAudioUrl(finalUrl)) continue;

        return ResolvedAudioStream(
          url: finalUrl,
          actualSource: 'kugou-online',
          actualQuality: probe.detectedQuality ?? payloadQuality,
          headers: headers,
        );
      }
    }
    return null;
  }

  static bool _isSourceExcluded(
    Set<String> excluded,
    List<String> aliases,
  ) {
    if (excluded.isEmpty) return false;
    for (final raw in aliases) {
      final key = raw.trim().toLowerCase();
      if (key.isEmpty) continue;
      if (excluded.contains(key) ||
          excluded.contains('lx-$key') ||
          (key.startsWith('lx-') && excluded.contains(key.substring(3)))) {
        return true;
      }
    }
    return false;
  }

  /// 强类型高保真音源并发竞速解析（VIP 防截胡 + 四路并发换源 + 熔断保护 + 请求头透传 + iTunes 保底）
  static Future<ResolvedAudioStream?> resolveAudioStream(
    Track track, {
    bool forceRefresh = false,
    CancelToken? cancelToken,
    AudioQuality? preferredQuality,
    Set<String>? excludedSources,
  }) async {
    if (cancelToken?.isCancelled ?? false) return null;

    final excluded = (excludedSources ?? const <String>{})
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toSet();
    final hasExclusions = excluded.isNotEmpty;

    final cleanTitle = track.title.trim();
    final cleanArtist = track.artist.trim();
    final idPart = track.id.trim();
    final defaultUrl = track.audioUrl?.trim();
    final reqQuality = preferredQuality ?? LxSourceEngine.instance.preferredQuality;
    final cacheKey = idPart.isNotEmpty
        ? '$idPart::$cleanTitle::$cleanArtist::${reqQuality.value}'
        : '$cleanTitle::$cleanArtist::${reqQuality.value}';
    if (idPart.isNotEmpty) {
      _lastResolveConfirmedUnplayable.remove(idPart);
    }

    if (!forceRefresh && !hasExclusions) {
      final cached = _streamCache.get(cacheKey);
      if (cached != null &&
          cached.url.isNotEmpty &&
          !isPoisonedAudioUrl(cached.url)) {
        return cached;
      }
    }

    bool sawConfirmedServerReachable = false;

    ResolvedAudioStream? fallbackDefaultStream;
    ResolvedAudioStream? fallbackTrial;

    // 若原有链接为有效外部独立链接且不是已知 404/失效代理，使用魔数门禁探测落地直链与实测音质：
    // 只有实测音质达到当前 reqQuality 时才直接短路返回；否则暂存保底并继续高音质竞速。
    if (!forceRefresh &&
        !hasExclusions &&
        defaultUrl != null &&
        defaultUrl.isNotEmpty &&
        !isPoisonedAudioUrl(defaultUrl) &&
        !defaultUrl.contains('music.163.com/song/media/outer/url')) {
      final defaultSrc = inferSourceFromUrl(defaultUrl, track.source);
      final isPrevHint = track.isPreview ||
          defaultSrc == 'itunes-preview' ||
          defaultUrl.contains('mzstatic.com') ||
          defaultUrl.contains('apple.com');
      final inferredDefaultQ =
          inferQualityFromUrl(defaultUrl, fallback: reqQuality);
      final probe = await probeAudioStreamMagic(
        defaultUrl,
        headers: _defaultHeadersForSource(defaultSrc),
        cancelToken: cancelToken,
        fallbackQuality: inferredDefaultQ,
      );
      if (cancelToken?.isCancelled ?? false) return null;
      final landedUrl = upgradeToSecureUrl(probe.resolvedUrl ?? defaultUrl);
      if (probe.isValid &&
          landedUrl.isNotEmpty &&
          !isPoisonedAudioUrl(landedUrl)) {
        final actualSrc = inferSourceFromUrl(landedUrl, track.source);
        final isPrev = isPrevHint ||
            actualSrc == 'itunes-preview' ||
            landedUrl.contains('mzstatic.com') ||
            landedUrl.contains('apple.com');
        final actualQuality = probe.detectedQuality ??
            inferQualityFromUrl(landedUrl, fallback: reqQuality);
        final stream = ResolvedAudioStream(
          url: landedUrl,
          actualSource: actualSrc,
          actualQuality: actualQuality,
          isPreview: isPrev,
          trialDuration: isPrev ? const Duration(seconds: 30) : null,
          headers: _defaultHeadersForSource(actualSrc),
        );
        if (!isPrev) {
          if (stream.actualQuality.bitrate >= reqQuality.bitrate) {
            _streamCache.put(cacheKey, stream);
            return stream;
          }
          fallbackDefaultStream = stream;
        } else {
          fallbackTrial = stream;
        }
      }
    }

    if (cancelToken?.isCancelled ?? false) return null;

    // 主源优先对冲竞速：活跃落雪脚本主源（1800ms 优先窗口）+ 酷我 mobi.s + 酷狗前5候选 + 网易云
    final neId = NeteaseMusicService.pureSongId(track.id) ??
        NeteaseMusicService.pureSongId(defaultUrl ?? '');
    final firstArtist = cleanArtist.split(RegExp(r'[/,&、·]')).first.trim();
    final simplifiedTitle = cleanSongTitle(cleanTitle);
    final candidateQueries = <String>{
      if (cleanTitle.isNotEmpty && firstArtist.isNotEmpty)
        '$cleanTitle $firstArtist'.trim(),
      if (simplifiedTitle.isNotEmpty && firstArtist.isNotEmpty)
        '$simplifiedTitle $firstArtist'.trim(),
      if (simplifiedTitle.isNotEmpty) simplifiedTitle,
      if (cleanTitle.isNotEmpty) cleanTitle,
    }.where((q) => q.isNotEmpty).take(2).toList();

    final engine = LxSourceEngine.instance;
    final lxCandidates = <LxCustomScriptDriver>[];
    void addLxCandidate(LxSourceDriver? d) {
      if (d is! LxCustomScriptDriver ||
          !d.metadata.isEnabled ||
          d.isTemplatePlaceholder) {
        return;
      }
      if (_isSourceExcluded(excluded, [d.metadata.id])) {
        return;
      }
      if (_circuitBreaker.isOpen('lx_${d.metadata.id}')) {
        return;
      }
      if (lxCandidates.any(
          (e) => identical(e, d) || e.metadata.id == d.metadata.id)) {
        return;
      }
      lxCandidates.add(d);
    }

    addLxCandidate(engine.activeDriver);
    for (final id in LxSourceEngine.bundledRealScriptIds) {
      addLxCandidate(engine.getDriver(id));
    }
    for (final d in engine.drivers.values) {
      addLxCandidate(d);
    }

    final raceCancel = CancelToken();

    Future<ResolvedAudioStream?> tryKuwoRace() async {
      if (!enableKuwoSearch ||
          _isSourceExcluded(excluded, const ['kuwo', 'kuwo-sq', 'kw']) ||
          _circuitBreaker.isOpen('kuwo') ||
          raceCancel.isCancelled) {
        return null;
      }
      try {
        if (idPart.startsWith('kw_')) {
          final directMid = idPart.substring(3).trim();
          final kwDirect = await _fetchKuwoMobiStream(
            directMid,
            reqQuality,
            cancelToken: raceCancel,
          );
          if (kwDirect != null && kwDirect.url.isNotEmpty) {
            sawConfirmedServerReachable = true;
            _circuitBreaker.recordSuccess('kuwo');
            return kwDirect;
          }
        }

        for (final q in candidateQueries) {
          if (q.isEmpty || raceCancel.isCancelled) continue;
          final uri =
              'http://search.kuwo.cn/r.s?client=kt&all=${Uri.encodeComponent(q)}&pn=0&rn=5&vipver=1&ft=music&encoding=utf8&rformat=json&mobi=1';
          final resp = await _dio.get<List<int>>(
            uri,
            cancelToken: raceCancel,
            options: Options(
              responseType: ResponseType.bytes,
              receiveTimeout: const Duration(milliseconds: 2200),
            ),
          );
          sawConfirmedServerReachable = true;
          _circuitBreaker.recordSuccess('kuwo');
          if (resp.statusCode == 200 && resp.data != null) {
            final data = jsonDecode(utf8.decode(resp.data!));
            final songs = data['abslist'] as List?;
            if (songs != null && songs.isNotEmpty) {
              for (final item in songs.take(5)) {
                if (raceCancel.isCancelled) return null;
                if (item is! Map) continue;
                final sName = item['SONGNAME']?.toString() ?? '';
                final sArtist = item['ARTIST']?.toString() ?? '';
                final sDurSec =
                    int.tryParse(item['DURATION']?.toString() ?? '0') ?? 0;
                if (!_isCandidateMatch(
                  targetTitle: cleanTitle,
                  targetArtist: cleanArtist,
                  candTitle: sName,
                  candArtist: sArtist,
                  targetDuration: track.duration,
                  candDuration:
                      sDurSec > 0 ? Duration(seconds: sDurSec) : null,
                  durationTolerance: const Duration(seconds: 15),
                )) {
                  continue;
                }
                final rawMid =
                    (item['DC_TARGETID'] ?? item['MUSICRID'] ?? '').toString();
                final mid = rawMid.replaceAll('MUSIC_', '').trim();
                final mobiStream = await _fetchKuwoMobiStream(
                  mid,
                  reqQuality,
                  cancelToken: raceCancel,
                );
                if (mobiStream != null && mobiStream.url.isNotEmpty) {
                  return mobiStream;
                }
              }
            }
          }
        }
      } catch (e) {
        if (_isNetworkOrTimeoutFailure(e)) {
          _circuitBreaker.recordFailure('kuwo');
        }
      }
      return null;
    }

    Future<ResolvedAudioStream?> tryKugouRace() async {
      if (!enableKugouSearch ||
          cleanTitle.isEmpty ||
          _isSourceExcluded(excluded, const ['kugou', 'kugou-online', 'kg']) ||
          _circuitBreaker.isOpen('kugou') ||
          raceCancel.isCancelled) {
        return null;
      }
      try {
        final stream = await _searchAndResolveKugouStream(
          targetTitle: cleanTitle,
          targetArtist: cleanArtist,
          expectedDuration:
              track.duration > Duration.zero ? track.duration : null,
          cancelToken: raceCancel,
        );
        sawConfirmedServerReachable = true;
        _circuitBreaker.recordSuccess('kugou');
        return stream;
      } catch (e) {
        if (_isNetworkOrTimeoutFailure(e)) {
          _circuitBreaker.recordFailure('kugou');
        }
      }
      return null;
    }

    Future<ResolvedAudioStream?> tryCustomLxScriptsRace() async {
      if (lxCandidates.isEmpty || raceCancel.isCancelled) return null;

      String primaryPlatform = 'wy';
      String primaryMid = '';
      if (neId != null) {
        primaryPlatform = 'wy';
        primaryMid = neId;
      } else if (idPart.startsWith('kw_')) {
        primaryPlatform = 'kw';
        primaryMid = idPart.substring(3);
      } else if (idPart.startsWith('tx_')) {
        primaryPlatform = 'tx';
        primaryMid = idPart.substring(3);
      } else if (idPart.startsWith('kg_')) {
        primaryPlatform = 'kg';
        primaryMid = idPart.substring(3);
      } else if (idPart.startsWith('mg_')) {
        primaryPlatform = 'mg';
        primaryMid = idPart.substring(3);
      }

      // 单曲会话去重错误集合：跨 wy/tx/kw 多平台尝试时每个脚本最多记录 1 次真实健康故障
      final sessionHealthFailures = <String>{};

      Future<ResolvedAudioStream?> tryPlatformTarget(
        String platform,
        String mid, {
        Map<String, dynamic>? extra,
      }) async {
        if (mid.isEmpty || raceCancel.isCancelled) return null;
        final targetId = (platform == primaryPlatform && idPart.isNotEmpty)
            ? idPart
            : '${platform}_$mid';
        final lxSong = LxSongInfo(
          id: targetId,
          songMid: mid,
          title: cleanTitle,
          artist: cleanArtist,
          album: track.album,
          source: platform,
          duration: track.duration,
          extra: extra,
        );
        return _resolveViaLxScriptDrivers(
          lxSong: lxSong,
          requestedQuality: reqQuality,
          drivers: lxCandidates,
          cancelToken: raceCancel,
          sessionHealthFailures: sessionHealthFailures,
        );
      }

      try {
        // 1. 优先尝试曲目自身所属平台 ID
        if (primaryMid.isNotEmpty) {
          if (primaryPlatform == LxPlatformId.mg) {
            final mgMeta = await _resolveMiguTrackMeta(
              rawMiguId: primaryMid,
              cleanTitle: cleanTitle,
              cleanArtist: cleanArtist,
              cancelToken: raceCancel,
            );
            final cid = (mgMeta?.copyrightId.isNotEmpty ?? false)
                ? mgMeta!.copyrightId
                : primaryMid;
            final contentId = mgMeta?.contentId ?? '';
            final songId = mgMeta?.songId ?? '';
            final mgExtra = <String, dynamic>{
              'copyrightId': cid,
              if (contentId.isNotEmpty) 'contentId': contentId,
              if (songId.isNotEmpty) 'songId': songId,
            };
            // 星海等落雪脚本对咪咕认 contentId / songId（传 copyrightId 会 404）
            final mgMidOrder = <String>{
              if (contentId.isNotEmpty) contentId,
              if (songId.isNotEmpty) songId,
              primaryMid,
            }.toList();
            for (final candMid in mgMidOrder) {
              if (raceCancel.isCancelled) return null;
              final mgRes = await tryPlatformTarget(
                LxPlatformId.mg,
                candMid,
                extra: mgExtra,
              );
              if (mgRes != null) return mgRes;
            }
          } else {
            final primaryExtra = primaryPlatform == LxPlatformId.tx
                ? <String, dynamic>{
                    'strMediaMid': _qqMediaMidByMid[primaryMid] ?? primaryMid,
                  }
                : null;
            final primaryRes = await tryPlatformTarget(
              primaryPlatform,
              primaryMid,
              extra: primaryExtra,
            );
            if (primaryRes != null) return primaryRes;
          }
        }

        // 2. 跨平台自动补盲：当原平台（如网易云无版权曲目）在落雪源池未命中时，
        // 自动免签检索 QQ 音乐真实 mid 与酷我 mid 再次驱动落雪脚本池解析完整版
        if (raceCancel.isCancelled || cleanTitle.isEmpty) return null;

        if (primaryPlatform != LxPlatformId.tx &&
            !_isSourceExcluded(excluded, const ['qq', 'qq-online', 'tx'])) {
          final qqHit = await _lookupQqSongMid(
            cleanTitle,
            cleanArtist,
            cancelToken: raceCancel,
          );
          if (qqHit != null) {
            final txRes = await tryPlatformTarget(
              LxPlatformId.tx,
              qqHit.mid,
              extra: <String, dynamic>{'strMediaMid': qqHit.mediaMid},
            );
            if (txRes != null) return txRes;
          }
        }

        if (!raceCancel.isCancelled &&
            enableKuwoSearch &&
            primaryPlatform != LxPlatformId.kw &&
            !_isSourceExcluded(excluded, const ['kuwo', 'kuwo-sq', 'kw'])) {
          final kwFallback = await _lookupKuwoOrNeteaseMid(
            cleanTitle,
            cleanArtist,
            preferPlatform: LxPlatformId.kw,
            cancelToken: raceCancel,
          );
          if (kwFallback != null) {
            final kwRes =
                await tryPlatformTarget(kwFallback.platform, kwFallback.mid);
            if (kwRes != null) return kwRes;
          }
        }

        return null;
      } finally {
        if (!raceCancel.isCancelled && sessionHealthFailures.isNotEmpty) {
          for (final cbKey in sessionHealthFailures) {
            _circuitBreaker.recordFailure(cbKey);
          }
        }
      }
    }

    Future<ResolvedAudioStream?> tryNeteaseRace() async {
      if (_isSourceExcluded(excluded, const ['netease', 'netease-online', 'wy']) ||
          _circuitBreaker.isOpen('netease') ||
          raceCancel.isCancelled) {
        return null;
      }
      try {
        if (neId != null) {
          final res = await neteaseService
              .resolveStreamUrl(
                neId,
                quality: NeteaseMusicService.neteaseQualityFor(reqQuality),
              )
              .timeout(const Duration(seconds: 3));
          final isNeteaseTransportErr = !res.isPlayable &&
              (res.reason?.startsWith('在线取流请求失败') ?? false);
          if (isNeteaseTransportErr) {
            _circuitBreaker.recordFailure('netease');
            return null;
          }
          sawConfirmedServerReachable = true;
          _circuitBreaker.recordSuccess('netease');
          if (raceCancel.isCancelled) return null;
          if (res.isPlayable &&
              res.url != null &&
              res.url!.isNotEmpty &&
              !isPoisonedAudioUrl(res.url!)) {
            final directUrl = upgradeToSecureUrl(res.url!);
            final fallbackQuality = _qualityFromNeteaseResult(res, directUrl);
            const neHeaders = {'Referer': 'https://music.163.com/'};
            final probe = await probeAudioStreamMagic(
              directUrl,
              headers: neHeaders,
              cancelToken: raceCancel,
              fallbackQuality: fallbackQuality,
            );
            if (raceCancel.isCancelled) return null;
            if (!probe.isValid) return null;
            final finalUrl = upgradeToSecureUrl(probe.resolvedUrl ?? directUrl);
            if (finalUrl.isEmpty || isPoisonedAudioUrl(finalUrl)) return null;
            return ResolvedAudioStream(
              url: finalUrl,
              actualSource: 'netease-online',
              actualQuality: probe.detectedQuality ?? fallbackQuality,
              isPreview: res.isTrial,
              trialDuration: res.trialDuration,
              headers: neHeaders,
            );
          }
          return null;
        }

        if (candidateQueries.isEmpty) return null;
        final neTracks = await neteaseService
            .search(candidateQueries.first, limit: 3)
            .timeout(const Duration(milliseconds: 2200));
        sawConfirmedServerReachable = true;
        _circuitBreaker.recordSuccess('netease');
        ResolvedAudioStream? trial;
        for (final nt in neTracks) {
          if (raceCancel.isCancelled) return null;
          if (!_isCandidateMatch(
            targetTitle: cleanTitle,
            targetArtist: cleanArtist,
            candTitle: nt.title,
            candArtist: nt.artist,
            targetDuration: track.duration,
            candDuration: nt.duration,
            durationTolerance: const Duration(seconds: 15),
          )) {
            continue;
          }
          final pureId = NeteaseMusicService.pureSongId(nt.id);
          if (pureId != null) {
            final res = await neteaseService
                .resolveStreamUrl(
                  pureId,
                  quality: NeteaseMusicService.neteaseQualityFor(reqQuality),
                )
                .timeout(const Duration(milliseconds: 2200));
            if (res.isPlayable &&
                res.url != null &&
                res.url!.isNotEmpty &&
                !isPoisonedAudioUrl(res.url!)) {
              final directUrl = upgradeToSecureUrl(res.url!);
              final fallbackQuality = _qualityFromNeteaseResult(res, directUrl);
              const neHeaders = {'Referer': 'https://music.163.com/'};
              final probe = await probeAudioStreamMagic(
                directUrl,
                headers: neHeaders,
                cancelToken: raceCancel,
                fallbackQuality: fallbackQuality,
              );
              if (raceCancel.isCancelled) return null;
              if (!probe.isValid) continue;
              final finalUrl =
                  upgradeToSecureUrl(probe.resolvedUrl ?? directUrl);
              if (finalUrl.isEmpty || isPoisonedAudioUrl(finalUrl)) continue;
              final stream = ResolvedAudioStream(
                url: finalUrl,
                actualSource: 'netease-online',
                actualQuality: probe.detectedQuality ?? fallbackQuality,
                isPreview: res.isTrial,
                trialDuration: res.trialDuration,
                headers: neHeaders,
              );
              if (!res.isTrial) return stream;
              trial ??= stream;
            }
          }
        }
        return trial;
      } catch (e) {
        if (_isNetworkOrTimeoutFailure(e)) {
          _circuitBreaker.recordFailure('netease');
        }
      }
      return null;
    }

    Future<ResolvedAudioStream?> tryMiguRace() async {
      if (!_effectiveMiguSearchEnabled ||
          _isSourceExcluded(excluded, const ['migu', 'migu-online', 'mg']) ||
          _circuitBreaker.isOpen('migu_stream') ||
          raceCancel.isCancelled) {
        return null;
      }
      try {
        final rawCid = idPart.startsWith('mg_') ? idPart.substring(3).trim() : '';
        final meta = await _resolveMiguTrackMeta(
          rawMiguId: rawCid,
          cleanTitle: cleanTitle,
          cleanArtist: cleanArtist,
          cancelToken: raceCancel,
          rethrowTransportError: true,
        );
        if (meta == null ||
            meta.copyrightId.isEmpty ||
            meta.contentId.isEmpty) {
          return null;
        }
        final stream = await _resolveMiguDirectStream(
          copyrightId: meta.copyrightId,
          contentId: meta.contentId,
          cancelToken: raceCancel,
        );
        sawConfirmedServerReachable = true;
        _circuitBreaker.recordSuccess('migu_stream');
        return stream;
      } catch (e) {
        if (_isNetworkOrTimeoutFailure(e)) {
          _circuitBreaker.recordFailure('migu_stream');
        }
      }
      return null;
    }

    final ResolvedAudioStream? racedStream;
    try {
      racedStream = await _raceWithPrimaryPreference(
        primaryRacer: lxCandidates.isNotEmpty ? tryCustomLxScriptsRace : null,
        secondaryRacers: [
          tryKuwoRace,
          tryKugouRace,
          tryNeteaseRace,
          tryMiguRace,
        ],
        requestedQuality: reqQuality,
        raceCancel: raceCancel,
        outerCancelToken: cancelToken,
      );
    } finally {
      if (!raceCancel.isCancelled) {
        raceCancel.cancel('竞速结束');
      }
    }

    if (cancelToken?.isCancelled ?? false) return null;

    ResolvedAudioStream? bestFullStream;
    if (racedStream != null && !racedStream.isPreview) {
      bestFullStream = racedStream;
    }
    if (fallbackDefaultStream != null) {
      if (bestFullStream == null ||
          fallbackDefaultStream.actualQuality.bitrate >
              bestFullStream.actualQuality.bitrate) {
        bestFullStream = fallbackDefaultStream;
      }
    }
    if (bestFullStream != null) {
      _streamCache.put(cacheKey, bestFullStream);
      return bestFullStream;
    }

    // 3. 若全部完整流均未命中，优先使用既有试用流，否则末尾接入 iTunes 官方 30s 试听保底
    final trialStream = fallbackTrial ?? racedStream;
    if (trialStream != null &&
        trialStream.url.isNotEmpty &&
        !isPoisonedAudioUrl(trialStream.url)) {
      _streamCache.put(cacheKey, trialStream);
      return trialStream;
    }

    if (cleanTitle.isNotEmpty &&
        !_isSourceExcluded(excluded, const ['itunes', 'itunes-preview']) &&
        !_circuitBreaker.isOpen('itunes') &&
        !(cancelToken?.isCancelled ?? false)) {
      try {
        final q = firstArtist.isNotEmpty ? '$cleanTitle $firstArtist' : cleanTitle;
        final itunesTracks = await itunesService
            .search(q, limit: 3)
            .timeout(const Duration(seconds: 3));
        sawConfirmedServerReachable = true;
        _circuitBreaker.recordSuccess('itunes');
        if (cancelToken?.isCancelled ?? false) return null;
        for (final it in itunesTracks) {
          if (it.audioUrl == null || it.audioUrl!.isEmpty) continue;
          if (!_isCandidateMatch(
            targetTitle: cleanTitle,
            targetArtist: cleanArtist,
            candTitle: it.title,
            candArtist: it.artist,
          )) {
            continue;
          }
          final itunesUrl = upgradeToSecureUrl(it.audioUrl!);
          if (!isPoisonedAudioUrl(itunesUrl)) {
            final previewStream = ResolvedAudioStream(
              url: itunesUrl,
              actualSource: 'itunes-preview',
              actualQuality: AudioQuality.k320k,
              isPreview: true,
              trialDuration: it.duration > Duration.zero
                  ? it.duration
                  : const Duration(seconds: 30),
            );
            _streamCache.put(cacheKey, previewStream);
            return previewStream;
          }
        }
      } catch (e) {
        if (_isNetworkOrTimeoutFailure(e)) {
          _circuitBreaker.recordFailure('itunes');
        }
      }
    }

    if (idPart.isNotEmpty) {
      _putPlatformLru(
        _lastResolveConfirmedUnplayable,
        idPart,
        sawConfirmedServerReachable,
      );
    }
    return null;
  }

  /// 真实高保真音源智能解析兼容包装（内部委托给 [resolveAudioStream] 返回播放直链）
  static Future<String?> resolvePlayableAudioUrl(
    String title,
    String artist, {
    String? trackId,
    String? defaultUrl,
    bool forceRefresh = false,
    CancelToken? cancelToken,
  }) async {
    final track = Track(
      id: trackId ?? '',
      title: title,
      artist: artist,
      album: '',
      coverUrl: '',
      duration: Duration.zero,
      audioUrl: defaultUrl,
    );
    final stream = await resolveAudioStream(
      track,
      forceRefresh: forceRefresh,
      cancelToken: cancelToken,
    );
    return stream?.url;
  }

  /// 针对指定目标音源主动解析强类型音频流（诚实返回，绝不跨源假冒）
  static Future<ResolvedAudioStream?> resolveAudioStreamFromSpecificSource(
    String title,
    String artist,
    String targetSource, {
    String? trackId,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) return null;
    final cleanTitle = title.trim();
    final cleanArtist = artist.trim();
    final firstArtist = cleanArtist.split(RegExp(r'[/,&、·]')).first.trim();

    final isLxPrefixed = targetSource.startsWith('lx-');

    if (!isLxPrefixed && (targetSource.contains('kuwo') || targetSource == 'kw')) {
      try {
        final preferred = LxSourceEngine.instance.preferredQuality;
        if (trackId != null && trackId.startsWith('kw_')) {
          final directMid = trackId.substring(3).trim();
          final directStream = await _fetchKuwoMobiStream(
            directMid,
            preferred,
            cancelToken: cancelToken,
          );
          if (directStream != null) return directStream;
        }
        final uri =
            'http://search.kuwo.cn/r.s?client=kt&all=${Uri.encodeComponent('$cleanTitle $firstArtist')}&pn=0&rn=5&vipver=1&ft=music&encoding=utf8&rformat=json&mobi=1';
        final resp = await _dio.get<List<int>>(
          uri,
          cancelToken: cancelToken,
          options: Options(responseType: ResponseType.bytes, receiveTimeout: _timeout),
        );
        if (resp.statusCode == 200 && resp.data != null) {
          final data = jsonDecode(utf8.decode(resp.data!));
          final songs = data['abslist'] as List?;
          if (songs != null && songs.isNotEmpty) {
            for (final item in songs.take(5)) {
              if (cancelToken?.isCancelled ?? false) return null;
              if (item is! Map) continue;
              final sName = item['SONGNAME']?.toString() ?? '';
              final sArtist = item['ARTIST']?.toString() ?? '';
              if (sName.isNotEmpty &&
                  !_isCandidateMatch(
                    targetTitle: cleanTitle,
                    targetArtist: cleanArtist,
                    candTitle: sName,
                    candArtist: sArtist,
                    durationTolerance: const Duration(seconds: 15),
                  )) {
                continue;
              }
              final rawMid = (item['DC_TARGETID'] ?? item['MUSICRID'] ?? '').toString();
              final mid = rawMid.replaceAll('MUSIC_', '').trim();
              final mobiStream = await _fetchKuwoMobiStream(
                mid,
                preferred,
                cancelToken: cancelToken,
              );
              if (mobiStream != null) return mobiStream;
            }
          }
        }
      } catch (_) {}
    } else if (!isLxPrefixed && (targetSource.contains('netease') || targetSource == 'wy')) {
      try {
        final neTracks = await neteaseService.search('$cleanTitle $firstArtist', limit: 3);
        ResolvedAudioStream? trial;
        for (final nt in neTracks) {
          if (cancelToken?.isCancelled ?? false) return null;
          final pureId = NeteaseMusicService.pureSongId(nt.id);
          if (pureId != null) {
            final res = await neteaseService.resolveStreamUrl(pureId);
            if (res.isPlayable && res.url != null && res.url!.isNotEmpty) {
              const neHeaders = {'Referer': 'https://music.163.com/'};
              final fallbackQuality = _qualityFromNeteaseResult(res, res.url!);
              final stream = await _verifyAndBuildStream(
                rawUrl: res.url!,
                actualSource: 'netease-online',
                fallbackQuality: fallbackQuality,
                headers: neHeaders,
                isPreview: res.isTrial,
                trialDuration: res.trialDuration,
                cancelToken: cancelToken,
              );
              if (stream != null) {
                if (!res.isTrial) return stream;
                trial ??= stream;
              }
            }
          }
        }
        if (trial != null) return trial;
      } catch (_) {}
    } else if (!isLxPrefixed && (targetSource.contains('qq') || targetSource == 'tx')) {
      try {
        final engine = LxSourceEngine.instance;
        final prefQuality = engine.preferredQuality;
        if (engine.hasActiveLxScriptDriver) {
          final qqInfo = await _lookupQqSongMid(
            cleanTitle,
            cleanArtist,
            cancelToken: cancelToken,
          );
          if (qqInfo != null && qqInfo.mid.isNotEmpty) {
            final lxSong = LxSongInfo(
              id: 'tx_${qqInfo.mid}',
              songMid: qqInfo.mid,
              title: cleanTitle,
              artist: cleanArtist,
              album: '',
              source: LxPlatformId.tx,
              duration: Duration.zero,
              extra: {'strMediaMid': qqInfo.mediaMid},
            );
            final viaScript = await _resolveViaLxScriptDrivers(
              lxSong: lxSong,
              requestedQuality: prefQuality,
              drivers: _orderedAvailableScriptDrivers(engine),
              actualSourceOverride: 'qq-online',
              cancelToken: cancelToken,
            );
            if (viaScript != null) return viaScript;
          }
        }
        final lxSong = LxSongInfo(
          id: trackId ?? 'tx_${cleanTitle.hashCode}',
          songMid: trackId ?? '${cleanTitle.hashCode}',
          title: cleanTitle,
          artist: cleanArtist,
          album: '',
          source: LxPlatformId.tx,
          duration: Duration.zero,
        );
        final res = await engine.resolveMusicUrlWithFallback(
          lxSong,
          sourceId: engine.hasExternalCustomSource ? engine.activeSourceId : LxPlatformId.tx,
          enableSourceFallback: false,
        );
        if (res.url.isNotEmpty && res.url.startsWith('http') && !isPoisonedAudioUrl(res.url)) {
          final verified = await _verifyAndBuildStream(
            rawUrl: res.url,
            actualSource: 'qq-online',
            fallbackQuality: res.quality,
            headers: res.headers ?? _defaultHeadersForSource('tx'),
            cancelToken: cancelToken,
          );
          if (verified != null) return verified;
        }
      } catch (_) {}
    } else if (!isLxPrefixed && (targetSource.contains('kugou') || targetSource == 'kg')) {
      try {
        final kugouStream = await _searchAndResolveKugouStream(
          targetTitle: cleanTitle,
          targetArtist: cleanArtist,
          cancelToken: cancelToken,
        );
        if (kugouStream != null) return kugouStream;
      } catch (_) {}
      try {
        final lxSong = LxSongInfo(
          id: trackId ?? 'kg_${cleanTitle.hashCode}',
          songMid: trackId ?? '${cleanTitle.hashCode}',
          title: cleanTitle,
          artist: cleanArtist,
          album: '',
          source: LxPlatformId.kg,
          duration: Duration.zero,
        );
        final engine = LxSourceEngine.instance;
        final res = await engine.resolveMusicUrlWithFallback(
          lxSong,
          sourceId: engine.hasExternalCustomSource ? engine.activeSourceId : LxPlatformId.kg,
          enableSourceFallback: false,
        );
        if (res.url.isNotEmpty && res.url.startsWith('http') && !isPoisonedAudioUrl(res.url)) {
          final verified = await _verifyAndBuildStream(
            rawUrl: res.url,
            actualSource: 'kugou-online',
            fallbackQuality: res.quality,
            headers: res.headers,
            cancelToken: cancelToken,
          );
          if (verified != null) return verified;
        }
      } catch (_) {}
    } else if (!isLxPrefixed && (targetSource.contains('migu') || targetSource == 'mg')) {
      try {
        final engine = LxSourceEngine.instance;
        final prefQuality = engine.preferredQuality;
        final mgMeta = await _lookupMiguTrackMeta(
          cleanTitle,
          cleanArtist,
          trackId: trackId,
          cancelToken: cancelToken,
        );
        if (engine.hasActiveLxScriptDriver && mgMeta != null) {
          final preferredMid = mgMeta.contentId.isNotEmpty
              ? mgMeta.contentId
              : (mgMeta.songId.isNotEmpty ? mgMeta.songId : mgMeta.copyrightId);
          final lxSong = LxSongInfo(
            id: 'mg_${mgMeta.copyrightId}',
            songMid: preferredMid,
            title: cleanTitle,
            artist: cleanArtist,
            album: '',
            source: LxPlatformId.mg,
            duration: Duration.zero,
            extra: {
              'copyrightId': mgMeta.copyrightId,
              if (mgMeta.contentId.isNotEmpty) 'contentId': mgMeta.contentId,
              if (mgMeta.songId.isNotEmpty) 'songId': mgMeta.songId,
            },
          );
          final viaScript = await _resolveViaLxScriptDrivers(
            lxSong: lxSong,
            requestedQuality: prefQuality,
            drivers: _orderedAvailableScriptDrivers(engine),
            actualSourceOverride: 'migu-online',
            cancelToken: cancelToken,
          );
          if (viaScript != null) return viaScript;
        }
        if (mgMeta != null &&
            mgMeta.copyrightId.isNotEmpty &&
            mgMeta.contentId.isNotEmpty &&
            _effectiveMiguSearchEnabled) {
          final directStream = await _resolveMiguDirectStream(
            copyrightId: mgMeta.copyrightId,
            contentId: mgMeta.contentId,
            cancelToken: cancelToken,
          );
          if (directStream != null) return directStream;
        }
        final lxSong = LxSongInfo(
          id: trackId ?? 'mg_${cleanTitle.hashCode}',
          songMid: trackId ?? '${cleanTitle.hashCode}',
          title: cleanTitle,
          artist: cleanArtist,
          album: '',
          source: LxPlatformId.mg,
          duration: Duration.zero,
        );
        final res = await engine.resolveMusicUrlWithFallback(
          lxSong,
          sourceId: engine.hasExternalCustomSource ? engine.activeSourceId : LxPlatformId.mg,
          enableSourceFallback: false,
        );
        if (res.url.isNotEmpty && res.url.startsWith('http') && !isPoisonedAudioUrl(res.url)) {
          final verified = await _verifyAndBuildStream(
            rawUrl: res.url,
            actualSource: 'migu-online',
            fallbackQuality: res.quality,
            headers: res.headers,
            cancelToken: cancelToken,
          );
          if (verified != null) return verified;
        }
      } catch (_) {}
    } else if (!isLxPrefixed && (targetSource.contains('mellow') || targetSource.contains('preset'))) {
      try {
        final lxSong = LxSongInfo(
          id: trackId ?? 'mellow_${cleanTitle.hashCode}',
          songMid: trackId ?? '${cleanTitle.hashCode}',
          title: cleanTitle,
          artist: cleanArtist,
          album: '',
          source: LxPlatformId.mellow,
          duration: Duration.zero,
        );
        final res = await LxSourceEngine.instance.resolveMusicUrlWithFallback(
          lxSong,
          sourceId: LxPlatformId.mellow,
          enableSourceFallback: false,
        );
        if (res.url.isNotEmpty && res.url.startsWith('http') && !isPoisonedAudioUrl(res.url)) {
          final verified = await _verifyAndBuildStream(
            rawUrl: res.url,
            actualSource: 'mellow-preset',
            fallbackQuality: res.quality,
            headers: res.headers,
            cancelToken: cancelToken,
          );
          if (verified != null) return verified;
        }
      } catch (_) {}
    } else if (!isLxPrefixed && targetSource.contains('itunes')) {
      try {
        final itunesList = await itunesService.search('$cleanTitle $firstArtist', limit: 2);
        if (itunesList.isNotEmpty && itunesList.first.audioUrl != null) {
          final it = itunesList.first;
          return ResolvedAudioStream(
            url: it.audioUrl!,
            actualSource: 'itunes-preview',
            actualQuality: AudioQuality.k320k,
            isPreview: true,
            trialDuration: it.duration > Duration.zero
                ? it.duration
                : const Duration(seconds: 30),
          );
        }
      } catch (_) {}
    } else if (isLxPrefixed ||
        targetSource.contains('sixyin') ||
        targetSource.contains('lx') ||
        targetSource.contains('custom') ||
        targetSource.contains('alger') ||
        targetSource.contains('huibq') ||
        targetSource.contains('ikun') ||
        targetSource.contains('official') ||
        LxSourceEngine.instance.drivers.containsKey(targetSource)) {
      final engine = LxSourceEngine.instance;
      String driverId = targetSource;
      if (!engine.drivers.containsKey(driverId) && driverId.startsWith('lx-')) {
        final stripped = driverId.substring(3);
        if (engine.drivers.containsKey(stripped)) {
          driverId = stripped;
        }
      }
      final bool isExplicitCustomTarget =
          isLxPrefixed || engine.drivers.containsKey(driverId);
      if (!engine.drivers.containsKey(driverId)) {
        if (isLxPrefixed) {
          return null;
        }
        if (targetSource.contains('official')) {
          driverId = 'lx_official_builtin';
        } else {
          driverId = engine.activeDriver.metadata.id;
        }
      }

      final lxDriver = engine.getDriver(driverId);
      if (isExplicitCustomTarget &&
          lxDriver is LxCustomScriptDriver &&
          lxDriver.isTemplatePlaceholder) {
        return null;
      }
      if (lxDriver != null) {
        final targets = <({String platform, String mid, Map<String, dynamic>? extra})>[];
        if (trackId != null && trackId.startsWith('netease_')) {
          targets.add((
            platform: 'wy',
            mid: trackId.replaceFirst('netease_', ''),
            extra: null,
          ));
        } else if (trackId != null && trackId.startsWith('kw_')) {
          targets.add((
            platform: 'kw',
            mid: trackId.replaceFirst('kw_', ''),
            extra: null,
          ));
        } else if (trackId != null && trackId.startsWith('tx_')) {
          targets.add((
            platform: 'tx',
            mid: trackId.replaceFirst('tx_', ''),
            extra: null,
          ));
        } else if (trackId != null && trackId.startsWith('kg_')) {
          targets.add((
            platform: 'kg',
            mid: trackId.replaceFirst('kg_', ''),
            extra: null,
          ));
        } else if (trackId != null && trackId.startsWith('mg_')) {
          final rawCid = trackId.replaceFirst('mg_', '').trim();
          final mgMeta = await _resolveMiguTrackMeta(
            rawMiguId: rawCid,
            cleanTitle: cleanTitle,
            cleanArtist: cleanArtist,
            cancelToken: cancelToken,
          );
          final cid = (mgMeta?.copyrightId.isNotEmpty ?? false)
              ? mgMeta!.copyrightId
              : rawCid;
          final contentId = mgMeta?.contentId ?? '';
          final songId = mgMeta?.songId ?? '';
          final mgExtra = <String, dynamic>{
            'copyrightId': cid,
            if (contentId.isNotEmpty) 'contentId': contentId,
            if (songId.isNotEmpty) 'songId': songId,
          };
          final mgMidOrder = <String>{
            if (contentId.isNotEmpty) contentId,
            if (songId.isNotEmpty) songId,
            rawCid,
          }.toList();
          for (final candMid in mgMidOrder) {
            if (candMid.isNotEmpty) {
              targets.add((platform: 'mg', mid: candMid, extra: mgExtra));
            }
          }
        }

        // 先尝试歌曲自身携带的真实平台 ID，不命中再按 QQ -> 酷我 -> 网易依次解析真实曲目 ID
        for (final t in targets) {
          if (cancelToken?.isCancelled ?? false) return null;
          final stream = await _invokeSingleLxDriver(
            driver: lxDriver,
            driverId: driverId,
            platform: t.platform,
            mid: t.mid,
            extra: t.extra,
            trackId: trackId,
            cleanTitle: cleanTitle,
            cleanArtist: cleanArtist,
            preferredQuality: engine.preferredQuality,
            cancelToken: cancelToken,
          );
          if (stream != null) return stream;
        }

        final existingPlats = targets.map((t) => t.platform).toSet();
        if (!existingPlats.contains('tx')) {
          final qqInfo = await _lookupQqSongMid(
            cleanTitle,
            cleanArtist,
            cancelToken: cancelToken,
          );
          if (qqInfo != null) {
            final stream = await _invokeSingleLxDriver(
              driver: lxDriver,
              driverId: driverId,
              platform: 'tx',
              mid: qqInfo.mid,
              extra: {'strMediaMid': qqInfo.mediaMid},
              trackId: trackId,
              cleanTitle: cleanTitle,
              cleanArtist: cleanArtist,
              preferredQuality: engine.preferredQuality,
              cancelToken: cancelToken,
            );
            if (stream != null) return stream;
          }
        }
        if (!existingPlats.contains('kw')) {
          final kwHit = await _lookupKuwoOrNeteaseMid(
            cleanTitle,
            cleanArtist,
            preferPlatform: 'kw',
            cancelToken: cancelToken,
          );
          if (kwHit != null) {
            final stream = await _invokeSingleLxDriver(
              driver: lxDriver,
              driverId: driverId,
              platform: kwHit.platform,
              mid: kwHit.mid,
              trackId: trackId,
              cleanTitle: cleanTitle,
              cleanArtist: cleanArtist,
              preferredQuality: engine.preferredQuality,
              cancelToken: cancelToken,
            );
            if (stream != null) return stream;
          }
        }
        if (!existingPlats.contains('wy')) {
          final wyHit = await _lookupKuwoOrNeteaseMid(
            cleanTitle,
            cleanArtist,
            preferPlatform: 'wy',
            cancelToken: cancelToken,
          );
          if (wyHit != null) {
            final stream = await _invokeSingleLxDriver(
              driver: lxDriver,
              driverId: driverId,
              platform: wyHit.platform,
              mid: wyHit.mid,
              trackId: trackId,
              cleanTitle: cleanTitle,
              cleanArtist: cleanArtist,
              preferredQuality: engine.preferredQuality,
              cancelToken: cancelToken,
            );
            if (stream != null) return stream;
          }
        }

        // 无原生沙箱时的离线自定义静态端点 / 声明式配置兜底
        if (lxDriver is LxCustomScriptDriver &&
            (lxDriver.endpoint != null || lxDriver.config != null)) {
          final fallbackMid = targets.isNotEmpty
              ? targets.first.mid
              : (trackId ?? '${cleanTitle.hashCode}');
          final fallbackPlat =
              targets.isNotEmpty ? targets.first.platform : 'wy';
          final detail = await lxDriver
              .resolveMusicUrlDetail(
                LxSongInfo(
                  id: trackId ?? '${fallbackPlat}_$fallbackMid',
                  songMid: fallbackMid,
                  title: cleanTitle,
                  artist: cleanArtist,
                  album: '',
                  source: fallbackPlat,
                  duration: Duration.zero,
                ),
                engine.preferredQuality,
              )
              .timeout(const Duration(milliseconds: 6000), onTimeout: () => null);
          final url = detail?.url;
          if (url != null &&
              url.isNotEmpty &&
              url.startsWith('http') &&
              !isPoisonedAudioUrl(url)) {
            final verified = await _verifyAndBuildStream(
              rawUrl: url,
              actualSource: driverId,
              fallbackQuality: detail?.quality ?? engine.preferredQuality,
              headers: detail?.headers ?? lxDriver.metadata.headers,
              cancelToken: cancelToken,
            );
            if (verified != null) return verified;
          }
        } else if (lxDriver is! LxCustomScriptDriver) {
          for (final plat in const ['wy', 'tx', 'kg', 'kw', 'mg']) {
            if (cancelToken?.isCancelled ?? false) return null;
            try {
              final url = await lxDriver
                  .getMusicUrl(
                    LxSongInfo(
                      id: trackId ?? '${plat}_${cleanTitle.hashCode}',
                      songMid: targets.isNotEmpty
                          ? targets.first.mid
                          : '${cleanTitle.hashCode}',
                      title: cleanTitle,
                      artist: cleanArtist,
                      album: '',
                      source: plat,
                      duration: Duration.zero,
                    ),
                    engine.preferredQuality,
                  )
                  .timeout(const Duration(milliseconds: 2500), onTimeout: () => null);
              if (url != null &&
                  url.isNotEmpty &&
                  url.startsWith('http') &&
                  !isPoisonedAudioUrl(url)) {
                final verified = await _verifyAndBuildStream(
                  rawUrl: url,
                  actualSource: driverId,
                  fallbackQuality: engine.preferredQuality,
                  headers: lxDriver.metadata.headers,
                  cancelToken: cancelToken,
                );
                if (verified != null) return verified;
              }
            } catch (_) {}
          }
        }
      }
    }

    return null;
  }

  /// 按优先顺序整理可用落雪脚本驱动（活跃驱动 -> 内置星海/西瓜/屿溪/轻量 -> 其余外部脚本）
  static List<LxCustomScriptDriver> _orderedAvailableScriptDrivers(
    LxSourceEngine engine,
  ) {
    final ordered = <LxCustomScriptDriver>[];
    final seen = <String>{};
    void addIfReady(LxSourceDriver? d) {
      if (d is LxCustomScriptDriver &&
          d.metadata.isEnabled &&
          !d.isTemplatePlaceholder &&
          seen.add(d.metadata.id)) {
        ordered.add(d);
      }
    }

    addIfReady(engine.activeDriver);
    for (final id in LxSourceEngine.bundledRealScriptIds) {
      addIfReady(engine.getDriver(id));
    }
    for (final d in engine.drivers.values) {
      addIfReady(d);
    }
    return ordered;
  }

  static Future<ResolvedAudioStream?> _invokeSingleLxDriver({
    required LxSourceDriver driver,
    required String driverId,
    required String platform,
    required String mid,
    Map<String, dynamic>? extra,
    String? trackId,
    required String cleanTitle,
    required String cleanArtist,
    required AudioQuality preferredQuality,
    String? actualSourceOverride,
    CancelToken? cancelToken,
  }) async {
    final outcome = await _invokeSingleLxDriverDetailed(
      driver: driver,
      driverId: driverId,
      platform: platform,
      mid: mid,
      extra: extra,
      trackId: trackId,
      cleanTitle: cleanTitle,
      cleanArtist: cleanArtist,
      preferredQuality: preferredQuality,
      actualSourceOverride: actualSourceOverride,
      cancelToken: cancelToken,
    );
    return outcome.stream;
  }

  static bool _hasConflictingPlatformPrefix(String trackId, String platform) {
    final lower = trackId.trim().toLowerCase();
    final target = platform.trim().toLowerCase();
    const prefixMap = <String, String>{
      'netease_': 'wy',
      'wy_': 'wy',
      'kw_': 'kw',
      'tx_': 'tx',
      'kg_': 'kg',
      'mg_': 'mg',
    };
    for (final entry in prefixMap.entries) {
      if (lower.startsWith(entry.key)) {
        return entry.value != target;
      }
    }
    return false;
  }

  static Future<({ResolvedAudioStream? stream, bool isHealthFailure})>
      _invokeSingleLxDriverDetailed({
    required LxSourceDriver driver,
    required String driverId,
    required String platform,
    required String mid,
    Map<String, dynamic>? extra,
    String? trackId,
    required String cleanTitle,
    required String cleanArtist,
    required AudioQuality preferredQuality,
    String? actualSourceOverride,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) {
      return (stream: null, isHealthFailure: false);
    }
    try {
      final effectiveId = (trackId != null &&
              trackId.isNotEmpty &&
              !_hasConflictingPlatformPrefix(trackId, platform))
          ? trackId
          : '${platform}_$mid';
      final lxSong = LxSongInfo(
        id: effectiveId,
        songMid: mid,
        title: cleanTitle,
        artist: cleanArtist,
        album: '',
        source: platform,
        duration: Duration.zero,
        extra: extra,
      );
      String? url;
      var timedOut = false;
      AudioQuality resolvedQuality = preferredQuality;
      Map<String, String>? resolvedHeaders = driver.metadata.headers;
      if (driver is LxCustomScriptDriver) {
        final detail = await driver
            .resolveMusicUrlDetail(lxSong, preferredQuality)
            .timeout(const Duration(milliseconds: 6000), onTimeout: () {
          timedOut = true;
          return null;
        });
        url = detail?.url;
        if (detail != null) {
          resolvedQuality = detail.quality;
          resolvedHeaders = detail.headers ?? resolvedHeaders;
        }
      } else {
        url = await driver
            .getMusicUrl(lxSong, preferredQuality)
            .timeout(const Duration(milliseconds: 2500), onTimeout: () {
          timedOut = true;
          return null;
        });
      }
      if (cancelToken?.isCancelled ?? false) {
        return (stream: null, isHealthFailure: false);
      }
      if (timedOut) {
        return (stream: null, isHealthFailure: true);
      }
      final trimmedUrl = url?.trim() ?? '';
      // 脚本正常返回空（如该平台无版权/未收录）不应记为健康故障，避免误杀可用源
      if (trimmedUrl.isEmpty) {
        return (stream: null, isHealthFailure: false);
      }
      if (!trimmedUrl.startsWith('http') || isPoisonedAudioUrl(trimmedUrl)) {
        return (stream: null, isHealthFailure: true);
      }
      final verified = await _verifyAndBuildStream(
        rawUrl: trimmedUrl,
        actualSource: actualSourceOverride ?? driverId,
        fallbackQuality: resolvedQuality,
        headers: resolvedHeaders,
        cancelToken: cancelToken,
      );
      if (cancelToken?.isCancelled ?? false) {
        return (stream: null, isHealthFailure: false);
      }
      if (verified == null) {
        return (stream: null, isHealthFailure: true);
      }
      return (stream: verified, isHealthFailure: false);
    } catch (_) {
      return (
        stream: null,
        isHealthFailure: !(cancelToken?.isCancelled ?? false),
      );
    }
  }

  static Future<ResolvedAudioStream?> _resolveViaLxScriptDrivers({
    required LxSongInfo lxSong,
    required AudioQuality requestedQuality,
    required List<LxCustomScriptDriver> drivers,
    String? actualSourceOverride,
    CancelToken? cancelToken,
    Set<String>? sessionHealthFailures,
  }) async {
    for (final driver in drivers) {
      if (cancelToken?.isCancelled ?? false) return null;
      final cbKey = 'lx_${driver.metadata.id}';
      if (_circuitBreaker.isOpen(cbKey)) continue;
      final supportsPlatform = !driver.isSandboxInited ||
          driver.sandboxSources.isEmpty ||
          driver.sandboxSources.containsKey(lxSong.source);
      if (!supportsPlatform) continue;
      final outcome = await _invokeSingleLxDriverDetailed(
        driver: driver,
        driverId: driver.metadata.id,
        platform: lxSong.source,
        mid: lxSong.songMid,
        extra: lxSong.extra,
        trackId: lxSong.id,
        cleanTitle: lxSong.title,
        cleanArtist: lxSong.artist,
        preferredQuality: requestedQuality,
        actualSourceOverride: actualSourceOverride,
        cancelToken: cancelToken,
      );
      if (outcome.stream != null) {
        sessionHealthFailures?.remove(cbKey);
        _circuitBreaker.recordSuccess(cbKey);
        return outcome.stream;
      }
      if (!(cancelToken?.isCancelled ?? false) && outcome.isHealthFailure) {
        if (sessionHealthFailures != null) {
          sessionHealthFailures.add(cbKey);
        } else {
          _circuitBreaker.recordFailure(cbKey);
        }
      }
    }
    return null;
  }

  /// 免签搜索 QQ 音乐真实 `mid` 与 `mediaMid`（带 120 条 LRU 内存缓存）
  static Future<({String mid, String mediaMid})?> _lookupQqSongMid(
    String title,
    String artist, {
    CancelToken? cancelToken,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty || (cancelToken?.isCancelled ?? false)) return null;
    final firstArtist = artist.split(RegExp(r'[/,&、·]')).first.trim();
    final cacheKey = '${cleanTitle.toLowerCase()}|${firstArtist.toLowerCase()}';
    final cached = _qqMidCache.remove(cacheKey);
    if (cached != null) {
      _qqMidCache[cacheKey] = cached;
      return cached;
    }

    try {
      final query = firstArtist.isNotEmpty ? '$cleanTitle $firstArtist' : cleanTitle;
      final resp = await _dio.post<dynamic>(
        'https://u.y.qq.com/cgi-bin/musicu.fcg',
        cancelToken: cancelToken,
        data: jsonEncode({
          'comm': {
            'ct': 11,
            'cv': 1003006,
            'uin': '0',
            'format': 'json',
            'inCharset': 'utf-8',
            'outCharset': 'utf-8',
          },
          'req': {
            'module': 'music.search.SearchCgiService',
            'method': 'DoSearchForQQMusicMobile',
            'param': {
              'query': query,
              'num_per_page': 5,
              'page_num': 1,
              'search_type': 0,
              'remoteplace': 'txt.mqq.all',
              'grp': 1,
            },
          },
        }),
        options: Options(
          contentType: 'application/json',
          headers: const {'Referer': 'https://y.qq.com/'},
          receiveTimeout: const Duration(milliseconds: 3000),
          sendTimeout: const Duration(milliseconds: 3000),
        ),
      );
      final raw = resp.data is String ? jsonDecode(resp.data as String) : resp.data;
      if (raw is Map) {
        final body = (raw['req'] as Map?)?['data']?['body'];
        final songs = (body is Map ? (body['song']?['list'] ?? body['item_song']) : null) as List?;
        if (songs != null) {
          for (final item in songs.take(5)) {
            if (item is! Map) continue;
            final sName = (item['name'] ?? item['title'] ?? '').toString();
            final sArtist = (item['singer'] as List?)
                    ?.map((x) => x is Map ? (x['name']?.toString() ?? '') : '')
                    .where((s) => s.isNotEmpty)
                    .join(' / ') ??
                '';
            if (!_isCandidateMatch(
              targetTitle: cleanTitle,
              targetArtist: artist,
              candTitle: sName,
              candArtist: sArtist,
            )) {
              continue;
            }
            final mid = (item['mid'] ?? '').toString().trim();
            final mediaMid = ((item['file'] as Map?)?['media_mid'] ?? mid).toString().trim();
            if (mid.isNotEmpty) {
              final hit = (mid: mid, mediaMid: mediaMid.isNotEmpty ? mediaMid : mid);
              _putPlatformLru(_qqMidCache, cacheKey, hit);
              _putPlatformLru(_qqMediaMidByMid, hit.mid, hit.mediaMid);
              return hit;
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// 免签搜索咪咕音乐真实三元组 `(copyrightId, contentId, songId)`（带 120 条 LRU 内存缓存）
  static Future<({String copyrightId, String contentId, String songId})?>
      _lookupMiguTrackMeta(
    String title,
    String artist, {
    String? trackId,
    CancelToken? cancelToken,
  }) async {
    final cleanId = (trackId ?? '').trim();
    if (cleanId.startsWith('mg_')) {
      final rawCid = cleanId.substring(3).trim();
      final byId = await _fetchMiguTrackMetaByCopyrightId(
        rawCid,
        title: title,
        artist: artist,
        cancelToken: cancelToken,
      );
      if (byId != null) return byId;
    }

    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty || (cancelToken?.isCancelled ?? false)) return null;
    final firstArtist = artist.split(RegExp(r'[/,&、·]')).first.trim();
    final cacheKey = '${cleanTitle.toLowerCase()}|${firstArtist.toLowerCase()}';
    final cached = _miguIdCache.remove(cacheKey);
    if (cached != null) {
      _miguIdCache[cacheKey] = cached;
      return cached;
    }

    try {
      final query = firstArtist.isNotEmpty ? '$cleanTitle $firstArtist' : cleanTitle;
      final uri =
          'https://pd.musicapp.migu.cn/MIGUM3.0/v1.0/content/search_all.do?text=${Uri.encodeComponent(query)}&pageNo=1&pageSize=5&searchSwitch=%7B%22song%22%3A1%7D';
      final resp = await _dio.get<dynamic>(
        uri,
        cancelToken: cancelToken,
        options: Options(
          headers: const {'channel': '0146951'},
          receiveTimeout: const Duration(milliseconds: 3000),
        ),
      );
      final raw = resp.data is String ? jsonDecode(resp.data as String) : resp.data;
      if (raw is Map) {
        final songs = (raw['songResultData'] as Map?)?['result'] as List?;
        if (songs != null) {
          for (final item in songs.take(5)) {
            if (item is! Map) continue;
            final sName = (item['name'] ?? '').toString();
            final sArtist = (item['singers'] as List?)
                    ?.map((x) => x is Map ? (x['name']?.toString() ?? '') : '')
                    .where((s) => s.isNotEmpty)
                    .join(' / ') ??
                '';
            if (!_isCandidateMatch(
              targetTitle: cleanTitle,
              targetArtist: artist,
              candTitle: sName,
              candArtist: sArtist,
            )) {
              continue;
            }
            final cid = (item['copyrightId'] ?? item['contentId'] ?? '').toString().trim();
            final contentId = (item['contentId'] ?? '').toString().trim();
            final songId = (item['id'] ?? '').toString().trim();
            if (cid.isNotEmpty || contentId.isNotEmpty || songId.isNotEmpty) {
              _cacheMiguTrackMeta(
                title: cleanTitle,
                artist: artist,
                copyrightId: cid,
                contentId: contentId,
                songId: songId,
              );
              return _miguIdCache[cacheKey];
            }
          }
        }
      }
    } catch (_) {}
    return null;
  }

  static Future<({String platform, String mid})?> _lookupKuwoOrNeteaseMid(
    String title,
    String artist, {
    required String preferPlatform,
    CancelToken? cancelToken,
  }) async {
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty || (cancelToken?.isCancelled ?? false)) return null;
    final firstArtist = artist.split(RegExp(r'[/,&、·]')).first.trim();
    final query = firstArtist.isNotEmpty ? '$cleanTitle $firstArtist' : cleanTitle;
    if (preferPlatform == 'kw') {
      if (!enableKuwoSearch) return null;
      try {
        final uri =
            'http://search.kuwo.cn/r.s?client=kt&all=${Uri.encodeComponent(query)}&pn=0&rn=5&vipver=1&ft=music&encoding=utf8&rformat=json&mobi=1';
        final resp = await _dio.get<List<int>>(
          uri,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(milliseconds: 2500),
          ),
        );
        if (resp.statusCode == 200 && resp.data != null) {
          final data = jsonDecode(utf8.decode(resp.data!));
          final songs = data['abslist'] as List?;
          if (songs != null) {
            for (final item in songs.take(5)) {
              if (item is! Map) continue;
              final sName = item['SONGNAME']?.toString() ?? '';
              final sArtist = item['ARTIST']?.toString() ?? '';
              if (!_isCandidateMatch(
                targetTitle: cleanTitle,
                targetArtist: artist,
                candTitle: sName,
                candArtist: sArtist,
                durationTolerance: const Duration(seconds: 15),
              )) {
                continue;
              }
              final rawMid = (item['DC_TARGETID'] ?? item['MUSICRID'] ?? '').toString();
              final mid = rawMid.replaceAll('MUSIC_', '').trim();
              if (mid.isNotEmpty) return (platform: 'kw', mid: mid);
            }
          }
        }
      } catch (_) {}
      return null;
    }

    try {
      final neTracks = await neteaseService
          .search(query, limit: 3)
          .timeout(const Duration(milliseconds: 2500));
      for (final nt in neTracks) {
        if (!_isCandidateMatch(
          targetTitle: cleanTitle,
          targetArtist: artist,
          candTitle: nt.title,
          candArtist: nt.artist,
          durationTolerance: const Duration(seconds: 15),
        )) {
          continue;
        }
        final pureId = NeteaseMusicService.pureSongId(nt.id);
        if (pureId != null && pureId.isNotEmpty) {
          return (platform: 'wy', mid: pureId);
        }
      }
    } catch (_) {}
    return null;
  }

  /// 针对指定目标音源主动解析 (兼容旧签名，内部委托给 [resolveAudioStreamFromSpecificSource])
  static Future<String?> resolveUrlFromSpecificSource(
    String title,
    String artist,
    String targetSource, {
    String? trackId,
    CancelToken? cancelToken,
  }) async {
    final stream = await resolveAudioStreamFromSpecificSource(
      title,
      artist,
      targetSource,
      trackId: trackId,
      cancelToken: cancelToken,
    );
    return stream?.url;
  }

  /// 仅将已验证支持有效 TLS 证书的白名单音频 CDN 主机升级为 HTTPS，防止无证边缘节点握手失败
  static String upgradeToSecureUrl(String url) {
    if (url.startsWith('http://')) {
      final uri = Uri.tryParse(url);
      if (uri != null && _matchesAllowedHttpsHost(uri.host)) {
        return url.replaceFirst('http://', 'https://');
      }
    }
    return url;
  }

  static Map<String, String> _probeHeadersForHost(
    String host, {
    bool withRange = false,
  }) {
    final lower = host.toLowerCase();
    final headers = <String, String>{};
    if (lower.contains('163.com') || lower.contains('126.net')) {
      headers['Referer'] = 'https://music.163.com/';
    } else if (lower.contains('qq.com') || lower.contains('gtimg.cn')) {
      headers['Referer'] = 'https://y.qq.com/';
    } else if (lower.contains('kuwo.cn')) {
      headers['Referer'] = 'https://www.kuwo.cn/';
    }
    if (withRange) {
      headers['Range'] = 'bytes=0-0';
    }
    return headers;
  }

  static Future<ResolvedAudioStream?> _verifyAndBuildStream({
    required String rawUrl,
    required String actualSource,
    required AudioQuality fallbackQuality,
    Map<String, String>? headers,
    bool isPreview = false,
    Duration? trialDuration,
    http.Client? customClient,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) return null;
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty ||
        !trimmed.startsWith('http') ||
        isPoisonedAudioUrl(trimmed)) {
      return null;
    }
    final inferredBeforeProbe =
        inferQualityFromUrl(trimmed, fallback: fallbackQuality);
    final probed = await _unwrapAndProbeStream(
      trimmed,
      headers: headers,
      customClient: customClient,
      cancelToken: cancelToken,
      fallbackQuality: inferredBeforeProbe,
    );
    if (probed == null ||
        probed.url.isEmpty ||
        isPoisonedAudioUrl(probed.url)) {
      return null;
    }
    final inferredAfterProbe =
        inferQualityFromUrl(probed.url, fallback: fallbackQuality);
    return ResolvedAudioStream(
      url: probed.url,
      actualSource: actualSource,
      actualQuality: probed.detectedQuality ?? inferredAfterProbe,
      isPreview: isPreview,
      trialDuration: trialDuration,
      headers: headers,
    );
  }

  static Future<({String url, AudioQuality? detectedQuality, String reason})?>
      _unwrapAndProbeStream(
    String url, {
    Map<String, String>? headers,
    http.Client? customClient,
    int maxRedirects = 3,
    CancelToken? cancelToken,
    AudioQuality? fallbackQuality,
  }) async {
    if (cancelToken?.isCancelled ?? false) return null;
    final trimmed = url.trim();
    if (trimmed.isEmpty || isPoisonedAudioUrl(trimmed)) return null;
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      if (trimmed.toLowerCase().startsWith('memory://')) {
        return (
          url: trimmed,
          detectedQuality: fallbackQuality,
          reason: '内存测试流放行',
        );
      }
      return null;
    }

    if (customClient == null &&
        (isRunningInTest || _isOfflineTestStubUrl(trimmed))) {
      return (
        url: upgradeToSecureUrl(trimmed),
        detectedQuality: fallbackQuality,
        reason: '测试桩离线隔离放行',
      );
    }

    var currentUrl = trimmed;

    try {
      for (var hop = 0; hop <= maxRedirects; hop++) {
        if (cancelToken?.isCancelled ?? false) return null;
        final uri = Uri.tryParse(currentUrl);
        if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
          return null;
        }

        final rangeHeaders = <String, String>{
          'User-Agent': _desktopUa,
          ..._probeHeadersForHost(uri.host),
          if (headers != null) ...headers,
          'Range': 'bytes=0-${_magicProbeMaxBytes - 1}',
        };

        Future<
            ({
              int statusCode,
              String? location,
              String contentType,
              List<int> bytes,
            })> performProbeGet(Map<String, String> reqHeaders) async {
          if (customClient != null) {
            final req = http.Request('GET', uri)..followRedirects = false;
            req.headers.addAll(reqHeaders);
            final resp = await customClient
                .send(req)
                .timeout(const Duration(milliseconds: 2800));
            final sc = resp.statusCode;
            final loc = resp.headers['location'];
            final ct = (resp.headers['content-type'] ?? '').toLowerCase();
            final bytes = (sc >= 200 && sc < 300)
                ? await _collectMagicPrefix(resp.stream)
                : const <int>[];
            if (sc < 200 || sc >= 300) {
              final sub = resp.stream.listen((_) {});
              unawaited(sub.cancel().catchError((_) {}));
            }
            return (
              statusCode: sc,
              location: loc,
              contentType: ct,
              bytes: bytes,
            );
          } else {
            final resp = await _dio.getUri<ResponseBody>(
              uri,
              cancelToken: cancelToken,
              options: Options(
                followRedirects: false,
                validateStatus: (_) => true,
                receiveTimeout: const Duration(milliseconds: 2800),
                sendTimeout: const Duration(milliseconds: 2800),
                responseType: ResponseType.stream,
                headers: reqHeaders,
              ),
            );
            final sc = resp.statusCode ?? 0;
            final loc = resp.headers.value('location');
            final ct = (resp.headers.value('content-type') ?? '').toLowerCase();
            final body = resp.data;
            List<int> bytes = const <int>[];
            if (body != null) {
              if (sc >= 200 && sc < 300) {
                bytes = await _collectMagicPrefix(body.stream);
              } else {
                final sub = body.stream.listen((_) {});
                unawaited(sub.cancel().catchError((_) {}));
              }
            }
            return (
              statusCode: sc,
              location: loc,
              contentType: ct,
              bytes: bytes,
            );
          }
        }

        var probeRes = await performProbeGet(rangeHeaders);
        if (probeRes.statusCode == 416) {
          final noRange = Map<String, String>.from(rangeHeaders)
            ..remove('Range');
          probeRes = await performProbeGet(noRange);
        }

        final statusCode = probeRes.statusCode;
        final location = probeRes.location;
        final contentType = probeRes.contentType;

        final isRedirect = statusCode >= 300 &&
            statusCode < 400 &&
            location != null &&
            location.isNotEmpty;
        if (isRedirect) {
          if (hop >= maxRedirects) return null;
          final locLower = location.toLowerCase();
          if (locLower.contains('/404') ||
              locLower.contains('588957081') ||
              locLower.contains('/nf/')) {
            return null;
          }
          currentUrl = uri.resolve(location).toString();
          if (isPoisonedAudioUrl(currentUrl)) return null;
          continue;
        }

        if (statusCode < 200 || statusCode >= 300) {
          return null;
        }

        if (isPoisonedAudioUrl(currentUrl)) return null;

        final magic = inspectAudioMagicBytes(
          probeRes.bytes,
          contentType: contentType,
          fallbackQuality: fallbackQuality,
        );
        if (!magic.isValid) {
          return null;
        }

        return (
          url: upgradeToSecureUrl(currentUrl),
          detectedQuality: magic.detectedQuality,
          reason: magic.reason,
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 展开任意 HTTP 301/302 重定向并执行音频流首包魔数门禁。
  /// 移除旧有按扩展名短路的漏洞：所有链接在真实运行期均须通过 Range GET 首包容器头校验，
  /// 若遇到 HTML/JSON 错误页或专有加密格式严格返回 ''。
  static Future<String> unwrapRedirects(
    String url, {
    http.Client? customClient,
    int maxRedirects = 3,
    CancelToken? cancelToken,
    Map<String, String>? headers,
  }) async {
    if (cancelToken?.isCancelled ?? false) return '';
    if (isPoisonedAudioUrl(url)) return '';
    if (!url.startsWith('http://') && !url.startsWith('https://')) return url;

    final probed = await _unwrapAndProbeStream(
      url,
      headers: headers,
      customClient: customClient,
      maxRedirects: maxRedirects,
      cancelToken: cancelToken,
    );
    return probed?.url ?? '';
  }

  /// 解析网易云歌曲 JSON 为 Track（供歌单导入与批量详情复用）
  static Track? _parseNeteaseSongItem(
    Map<dynamic, dynamic> item, {
    required Map<String, int> privilegePlMap,
    String? defaultCover,
  }) {
    final id = item['id']?.toString() ?? '';
    if (id.isEmpty) return null;
    final name = item['name']?.toString() ?? '未知曲目';
    final artists = (item['artists'] as List? ?? item['ar'] as List?)
            ?.map((a) => a is Map ? (a['name']?.toString() ?? '') : '')
            .where((s) => s.isNotEmpty)
            .join(' / ') ??
        '未知歌手';
    final albumNode = item['album'] ?? item['al'];
    final album = (albumNode is Map ? albumNode['name']?.toString() : null) ?? '未知专辑';
    final durationMs = ((item['duration'] ?? item['dt']) as num?)?.toInt() ?? 240000;
    final duration = Duration(milliseconds: durationMs);
    final rawItemCover = albumNode is Map ? albumNode['picUrl']?.toString() : null;
    final itemCover = (rawItemCover != null && rawItemCover.isNotEmpty)
        ? rawItemCover
        : (defaultCover != null && defaultCover.isNotEmpty
            ? defaultCover
            : NeteaseMusicService.fallbackCoverFor(name, artists));

    final hasExplicitPrivilege = privilegePlMap.containsKey(id);
    final st = (item['st'] as num?)?.toInt();
    final status = (item['status'] as num?)?.toInt();
    final fee = (item['fee'] as num?)?.toInt();
    final isHardTakedown =
        (st != null && st < 0) || (status != null && status < 0);
    final isVipOrPaid = !isHardTakedown &&
        ((hasExplicitPrivilege && (privilegePlMap[id] ?? 0) <= 0) ||
            (!hasExplicitPrivilege && (fee == 1 || fee == 4)));
    final trackSource = isHardTakedown
        ? 'netease-unlicensed'
        : (isVipOrPaid ? 'netease-vip' : 'netease-playlist');

    return Track(
      id: 'netease_$id',
      title: name,
      artist: artists,
      album: album,
      coverUrl: itemCover,
      duration: duration,
      source: trackSource,
      audioUrl: null,
      lyrics: const [],
    );
  }

  /// 2. 网易云/公开歌单解析与一键导入
  static Future<ImportedPlaylist?> importNeteasePlaylist(
    String input, {
    CancelToken? cancelToken,
  }) async {
    final cleanInput = input.trim();
    if (cleanInput.isEmpty || (cancelToken?.isCancelled ?? false)) return null;

    String? playlistId;
    final idMatch = RegExp(r'id=(\d+)').firstMatch(cleanInput);
    if (idMatch != null) {
      playlistId = idMatch.group(1);
    } else if (RegExp(r'^\d+$').hasMatch(cleanInput)) {
      playlistId = cleanInput;
    }

    if (playlistId == null) return null;

    try {
      final resp = await _dio.get<List<int>>(
        'https://music.163.com/api/v6/playlist/detail?id=$playlistId',
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: _timeout,
          headers: const {'Referer': 'https://music.163.com/'},
        ),
      );

      if (resp.statusCode == 200 && resp.data != null) {
        final data = jsonDecode(utf8.decode(resp.data!));
        final plData = (data['playlist'] ?? data['result']) as Map<String, dynamic>?;
        if (plData != null) {
          final title = plData['name']?.toString() ?? '导入歌单';
          final coverUrl = plData['coverImgUrl']?.toString() ?? NeteaseMusicService.fallbackCovers.first;
          final description = plData['description']?.toString() ?? '来自网易云音乐公开歌单';
          final totalTrackCount = (plData['trackCount'] as num?)?.toInt() ?? 0;

          final rawTrackIds = plData['trackIds'] as List? ?? [];
          final allTrackIds = <String>[];
          for (final item in rawTrackIds) {
            if (item is Map && item['id'] != null) {
              allTrackIds.add(item['id'].toString());
            } else if (item != null) {
              allTrackIds.add(item.toString());
            }
          }

          final privList = data['privileges'] as List? ?? [];
          final plMap = <String, int>{};
          for (final p in privList) {
            if (p is Map) {
              final pid = p['id']?.toString() ?? '';
              final pl = (p['pl'] as num?)?.toInt() ?? 0;
              if (pid.isNotEmpty) plMap[pid] = pl;
            }
          }

          final tracksJson = plData['tracks'] as List? ?? [];
          List<Track> parsedTracks = <Track>[];
          for (final item in tracksJson) {
            if (item is! Map) continue;
            final t = _parseNeteaseSongItem(item, privilegePlMap: plMap, defaultCover: coverUrl);
            if (t != null) parsedTracks.add(t);
          }

          if (parsedTracks.isEmpty && allTrackIds.isNotEmpty) {
            final initialBatchIds = allTrackIds.take(25).toList();
            final enriched = await fetchTracksByIds(
              initialBatchIds,
              defaultCover: coverUrl,
              cancelToken: cancelToken,
            );
            if (enriched.isNotEmpty) {
              parsedTracks = enriched;
            }
          }

          final finalTotalCount = totalTrackCount > 0
              ? totalTrackCount
              : (allTrackIds.isNotEmpty ? allTrackIds.length : parsedTracks.length);

          return ImportedPlaylist(
            id: playlistId,
            title: title,
            coverUrl: coverUrl,
            description: description,
            trackCount: finalTotalCount,
            tracks: parsedTracks,
            allTrackIds: allTrackIds,
          );
        }
      }
    } catch (_) {}

    if (cancelToken?.isCancelled ?? false) return null;
    try {
      final fallbackResult = await neteaseService.importPlaylist(cleanInput);
      if (fallbackResult != null) return fallbackResult;
    } catch (_) {}
    return null;
  }

  /// 批量拉取歌曲详情列表 (按 100 条分块请求防 URL 过长/限流，GET + POST 双通道高可用)
  static Future<List<Track>> fetchTracksByIds(
    List<String> rawIds, {
    String? defaultCover,
    CancelToken? cancelToken,
  }) async {
    final cleanIds = rawIds
        .map((id) => NeteaseMusicService.pureSongId(id) ?? id.replaceAll('netease_', '').trim())
        .where((id) => RegExp(r'^\d+$').hasMatch(id))
        .toList();
    if (cleanIds.isEmpty || (cancelToken?.isCancelled ?? false)) return const [];

    const int chunkSize = 100;
    final allParsed = <Track>[];
    for (int i = 0; i < cleanIds.length; i += chunkSize) {
      if (cancelToken?.isCancelled ?? false) break;
      final end = (i + chunkSize > cleanIds.length) ? cleanIds.length : i + chunkSize;
      final chunk = cleanIds.sublist(i, end);
      final chunkTracks = await _fetchTracksByIdsChunk(
        chunk,
        defaultCover: defaultCover,
        cancelToken: cancelToken,
      );
      allParsed.addAll(chunkTracks);
    }
    return allParsed;
  }

  static Future<List<Track>> _fetchTracksByIdsChunk(
    List<String> cleanIds, {
    String? defaultCover,
    CancelToken? cancelToken,
  }) async {
    if (cleanIds.isEmpty || (cancelToken?.isCancelled ?? false)) return const [];

    List<Track> parseSongsFromPayload(Map<dynamic, dynamic> data) {
      final songs = data['songs'] as List? ?? [];
      if (songs.isEmpty) return const [];
      final privList = data['privileges'] as List? ?? [];
      final plMap = <String, int>{};
      for (final p in privList) {
        if (p is Map) {
          final pid = p['id']?.toString() ?? '';
          final pl = (p['pl'] as num?)?.toInt() ?? 0;
          if (pid.isNotEmpty) plMap[pid] = pl;
        }
      }
      final parsed = <Track>[];
      for (final item in songs) {
        if (item is! Map) continue;
        final t = _parseNeteaseSongItem(item, privilegePlMap: plMap, defaultCover: defaultCover);
        if (t != null) parsed.add(t);
      }
      return parsed;
    }

    // 通道 1: GET /api/song/detail
    try {
      final getResp = await _dio.get<List<int>>(
        'https://music.163.com/api/song/detail?ids=%5B${cleanIds.join('%2C')}%5D',
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: _timeout,
          headers: const {'Referer': 'https://music.163.com/'},
        ),
      );
      if (getResp.statusCode == 200 && getResp.data != null) {
        final data = jsonDecode(utf8.decode(getResp.data!));
        if (data is Map) {
          final parsed = parseSongsFromPayload(data);
          if (parsed.isNotEmpty) return parsed;
        }
      }
    } catch (_) {}

    if (cancelToken?.isCancelled ?? false) return const [];

    // 通道 2: POST /api/v3/song/detail
    try {
      final cPayload = jsonEncode(cleanIds.map((id) => {'id': id}).toList());
      final resp = await _dio.post<List<int>>(
        'https://music.163.com/api/v3/song/detail',
        data: {'c': cPayload},
        cancelToken: cancelToken,
        options: Options(
          contentType: Headers.formUrlEncodedContentType,
          responseType: ResponseType.bytes,
          receiveTimeout: _timeout,
          headers: const {'Referer': 'https://music.163.com/'},
        ),
      );
      if (resp.statusCode == 200 && resp.data != null) {
        final data = jsonDecode(utf8.decode(resp.data!));
        if (data is Map) {
          return parseSongsFromPayload(data);
        }
      }
    } catch (_) {}

    return const [];
  }

  /// 3. 获取单曲真实 LRC 歌词 (清洗歌名括号后缀 + LRU 缓存 + 网易云/酷狗Base64/酷我并发竞速)
  static String cleanSongTitle(String title) {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return '';
    var s = trimmed;
    s = s.replaceAll(
      RegExp(
        r'\s*[\(（【\[][^\)）】\]]*(Live|现场|伴奏|Inst|Instrumental|Remix|Cover|翻唱|电视剧|电影|网剧|OST|主题曲|片尾曲|插曲|原声|纯音乐|降调|片段|feat\.|ft\.)[^\)）】\]]*[\)）】\]]',
        caseSensitive: false,
      ),
      ' ',
    );
    s = s.replaceAll(
      RegExp(
        r'\s*[-–—]\s*(电视剧|电影|网剧|网综|动漫|动画|游戏|网游|手游|广播剧|《|OST|主题曲|片尾曲|插曲).*$',
        caseSensitive: false,
      ),
      ' ',
    );
    s = s.replaceAll(RegExp(r'\s*[\(（【\[][^\)）】\]]*[\)）】\]]'), ' ');
    final cleaned = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return cleaned.isNotEmpty ? cleaned : trimmed;
  }

  static Future<List<LyricLine>> _fetchKuwoLyricByMid(
    String mid, {
    CancelToken? cancelToken,
  }) async {
    if (mid.isEmpty || (cancelToken?.isCancelled ?? false)) return const [];
    try {
      final resp = await _dio.get<List<int>>(
        'http://m.kuwo.cn/newh5/singles/songinfoandlrc?musicId=$mid',
        cancelToken: cancelToken,
        options: Options(responseType: ResponseType.bytes, receiveTimeout: _timeout),
      );
      if (resp.statusCode == 200 && resp.data != null) {
        final data = jsonDecode(utf8.decode(resp.data!));
        final lrclist = data['data']?['lrclist'] as List?;
        if (lrclist != null && lrclist.isNotEmpty) {
          final parsed = <LyricLine>[];
          for (final line in lrclist) {
            final timeSec = double.tryParse(line['time']?.toString() ?? '0') ?? 0.0;
            final lineText = line['lineLyric']?.toString() ?? '';
            if (lineText.trim().isNotEmpty) {
              parsed.add(LyricLine(
                time: Duration(milliseconds: (timeSec * 1000).toInt()),
                text: lineText.trim(),
              ));
            }
          }
          return parsed;
        }
      }
    } catch (_) {}
    return const [];
  }

  static bool _isValidLyricsList(List<LyricLine> list) {
    if (list.isEmpty) return false;
    final combined = list.map((e) => e.text).join(' ');
    if (combined.contains('暂无歌词') ||
        combined.contains('暂无滚动歌词') ||
        combined.contains('请欣赏纯音乐') ||
        combined.contains('自定义音源脚本') ||
        combined.contains('解析提供') ||
        combined.contains('Mellow 官方声学工坊') ||
        combined.contains('Modern Soft Sound Studio') ||
        combined.contains('清风拂过绿水波澜起伏')) {
      return false;
    }
    if (list.length <= 2 && combined.contains('纯音乐')) {
      return false;
    }
    return true;
  }

  static Future<List<LyricLine>> _raceFirstValidLyrics(
    List<Future<List<LyricLine>> Function()> racers,
    CancelToken raceCancel,
  ) async {
    if (racers.isEmpty) return const [];
    final completer = Completer<List<LyricLine>>();
    var remaining = racers.length;

    for (final racer in racers) {
      unawaited(() async {
        try {
          final lines = await racer();
          if (completer.isCompleted) return;
          if (_isValidLyricsList(lines)) {
            if (!raceCancel.isCancelled) {
              raceCancel.cancel('歌词竞速命中');
            }
            completer.complete(lines);
            return;
          }
        } catch (_) {}
        remaining--;
        if (remaining <= 0 && !completer.isCompleted) {
          completer.complete(const []);
        }
      }());
    }

    return completer.future;
  }

  /// 3. 增强型多源并发歌词检索引擎（120 条 LRU 缓存 + 歌名括号清洗 + 网易云/酷狗 Base64/酷我并发竞速）
  static Future<List<LyricLine>> fetchTrackLyric(
    String trackId, {
    String? title,
    String? artist,
    Duration? expectedDuration,
    CancelToken? cancelToken,
    bool forceRefresh = false,
  }) async {
    if (cancelToken?.isCancelled ?? false) return const [];

    final cleanTitle = title?.trim() ?? '';
    final cleanArtist = artist?.trim() ?? '';
    final effectiveArtist = _isPlaceholderArtist(cleanArtist) ? '' : cleanArtist;
    final firstArtist = effectiveArtist.isEmpty
        ? ''
        : effectiveArtist.split(RegExp(r'[/,&、·]')).first.trim();
    final simplifiedTitle = cleanSongTitle(cleanTitle);

    final normTitle = _normalizeForMatch(simplifiedTitle);
    final normArtist = _normalizeForMatch(effectiveArtist);
    final taCacheKey = normTitle.isNotEmpty ? 'ta::$normTitle|$normArtist' : null;
    final idCacheKey = trackId.trim().isNotEmpty ? 'id::${trackId.trim()}' : null;

    if (!forceRefresh) {
      if (taCacheKey != null) {
        final hit = _lyricCache.get(taCacheKey);
        if (hit != null && hit.isNotEmpty) return hit;
      }
      if (idCacheKey != null) {
        final hit = _lyricCache.get(idCacheKey);
        if (hit != null && hit.isNotEmpty) return hit;
      }
    }

    final pureId = NeteaseMusicService.pureSongId(trackId);
    if (cleanTitle.isEmpty &&
        pureId == null &&
        !trackId.startsWith('kw_') &&
        !trackId.startsWith('tx_') &&
        !trackId.startsWith('mg_')) {
      return const [];
    }

    final raceCancel = CancelToken();
    if (cancelToken != null) {
      unawaited(cancelToken.whenCancel.then((_) {
        if (!raceCancel.isCancelled) {
          raceCancel.cancel('上级取消');
        }
      }));
    }

    final titleSplitVariants = <String>[];
    ({String left, String right})? splitTitlePair;
    if (effectiveArtist.isEmpty && cleanTitle.isNotEmpty) {
      final splitSource =
          simplifiedTitle.isNotEmpty ? simplifiedTitle : cleanTitle;
      List<String> rawParts = const [];
      if (splitSource.contains(' - ')) {
        rawParts = splitSource.split(' - ');
      } else if (splitSource.contains('-')) {
        rawParts = splitSource.split('-');
      } else if (splitSource.contains('_')) {
        rawParts = splitSource.split('_');
      }
      final parts = rawParts
          .map((p) => cleanSongTitle(p).trim())
          .where((p) => p.isNotEmpty)
          .toList();
      if (parts.length >= 2) {
        final effectiveParts =
            (RegExp(r'^\d+$').hasMatch(parts.first) && parts.length >= 3)
                ? parts.sublist(1)
                : parts;
        final left = effectiveParts.first;
        final right = effectiveParts.sublist(1).join(' ').trim();
        final lastPart = effectiveParts.last;
        final leftIsDigits = RegExp(r'^\d+$').hasMatch(left);
        final rightIsDigits = RegExp(r'^\d+$').hasMatch(right);
        final lastIsDigits = RegExp(r'^\d+$').hasMatch(lastPart);
        if (right.isNotEmpty && !leftIsDigits && !rightIsDigits) {
          titleSplitVariants.add('$right $left');
          splitTitlePair = (left: left, right: right);
        }
        if (effectiveParts.length > 2 && !lastIsDigits) {
          titleSplitVariants.add(lastPart);
        }
        if (right.isNotEmpty && !rightIsDigits) {
          titleSplitVariants.add(right);
        }
        if (!leftIsDigits) {
          titleSplitVariants.add(left);
        }
      }
    }

    final allowRelaxedDurationFallback = trackId.trim().startsWith('local_') ||
        (expectedDuration != null &&
            expectedDuration > Duration.zero &&
            expectedDuration <= const Duration(seconds: 75));

    bool isRelaxedExactTitleMatch({
      required String candTitle,
      required String candArtist,
    }) {
      if (candTitle.trim().isEmpty) return false;
      if (_isCandidateMatch(
        targetTitle: cleanTitle,
        targetArtist: effectiveArtist,
        candTitle: candTitle,
        candArtist: candArtist,
        requireExactTitle: true,
        ignoreDuration: true,
      )) {
        return true;
      }
      if (splitTitlePair != null) {
        if (_isCandidateMatch(
              targetTitle: splitTitlePair.right,
              targetArtist: splitTitlePair.left,
              candTitle: candTitle,
              candArtist: candArtist,
              requireExactTitle: true,
              ignoreDuration: true,
            ) ||
            _isCandidateMatch(
              targetTitle: splitTitlePair.left,
              targetArtist: splitTitlePair.right,
              candTitle: candTitle,
              candArtist: candArtist,
              requireExactTitle: true,
              ignoreDuration: true,
            )) {
          return true;
        }
      }
      return false;
    }

    final searchQueries = <String>{
      if (simplifiedTitle.isNotEmpty && firstArtist.isNotEmpty)
        '$simplifiedTitle $firstArtist',
      if (simplifiedTitle.isNotEmpty && firstArtist.isNotEmpty)
        '$firstArtist - $simplifiedTitle',
      if (cleanTitle.isNotEmpty &&
          firstArtist.isNotEmpty &&
          cleanTitle != simplifiedTitle)
        '$cleanTitle $firstArtist',
      if (cleanTitle.isNotEmpty &&
          firstArtist.isNotEmpty &&
          cleanTitle != simplifiedTitle)
        '$firstArtist - $cleanTitle',
      ...titleSplitVariants,
      if (simplifiedTitle.isNotEmpty) simplifiedTitle,
      if (cleanTitle.isNotEmpty && cleanTitle != simplifiedTitle) cleanTitle,
    }.where((q) => q.isNotEmpty).toList();

    Future<List<LyricLine>> tryCustomLxLyric() async {
      if (!LxSourceEngine.instance.hasExternalCustomSource ||
          cleanTitle.isEmpty ||
          raceCancel.isCancelled) {
        return const [];
      }
      try {
        final lxSong = LxSongInfo(
          id: trackId,
          songMid: trackId.contains('_')
              ? trackId.split('_').sublist(1).join('_')
              : trackId,
          title: simplifiedTitle.isNotEmpty ? simplifiedTitle : cleanTitle,
          artist: effectiveArtist,
          album: '',
          duration: expectedDuration ?? Duration.zero,
          source: trackId.contains('_') ? trackId.split('_').first : 'kw',
        );
        final lxResult = await LxSourceEngine.instance
            .getLyricWithFallback(lxSong)
            .timeout(const Duration(seconds: 4));
        if (raceCancel.isCancelled) return const [];
        if (lxResult.lyric.isNotEmpty) {
          final parsed = lxResult.toLyricLines();
          if (_isValidLyricsList(parsed)) return parsed;
        }
      } catch (_) {}
      return const [];
    }

    Future<List<LyricLine>> tryNeteaseLyric() async {
      if (raceCancel.isCancelled) return const [];
      if (pureId != null) {
        try {
          final lyrics = await neteaseService.fetchLyric(pureId);
          if (_isValidLyricsList(lyrics)) return lyrics;
        } catch (_) {}
      }
      if (cleanTitle.isEmpty) return const [];
      final neQueryLimit = effectiveArtist.isEmpty ? 5 : 3;
      final collectedCandidates = <Track>[];
      final seenTrackIds = <String>{};
      final triedPureIds = <String>{if (pureId != null) pureId};

      for (final q in searchQueries.take(neQueryLimit)) {
        if (raceCancel.isCancelled) return const [];
        try {
          final neTracks = await neteaseService.search(q, limit: 5);
          for (final nt in neTracks) {
            if (raceCancel.isCancelled) return const [];
            if (seenTrackIds.add(nt.id)) {
              collectedCandidates.add(nt);
            }
            if (!_isCandidateMatch(
              targetTitle: cleanTitle,
              targetArtist: effectiveArtist,
              candTitle: nt.title,
              candArtist: nt.artist,
              targetDuration: expectedDuration,
              candDuration: nt.duration,
              durationTolerance: const Duration(seconds: 15),
            )) {
              continue;
            }
            final matchedPureId = NeteaseMusicService.pureSongId(nt.id);
            if (matchedPureId != null && triedPureIds.add(matchedPureId)) {
              final lyrics = await neteaseService.fetchLyric(matchedPureId);
              if (_isValidLyricsList(lyrics)) return lyrics;
            }
          }
        } catch (_) {}
      }

      if (allowRelaxedDurationFallback && !raceCancel.isCancelled) {
        for (final nt in collectedCandidates) {
          if (raceCancel.isCancelled) return const [];
          if (!isRelaxedExactTitleMatch(
            candTitle: nt.title,
            candArtist: nt.artist,
          )) {
            continue;
          }
          final matchedPureId = NeteaseMusicService.pureSongId(nt.id);
          if (matchedPureId != null && triedPureIds.add(matchedPureId)) {
            try {
              final lyrics = await neteaseService.fetchLyric(matchedPureId);
              if (_isValidLyricsList(lyrics)) return lyrics;
            } catch (_) {}
          }
        }
      }
      return const [];
    }

    Future<List<LyricLine>> tryKugouLyric() async {
      if (cleanTitle.isEmpty || raceCancel.isCancelled) return const [];

      Future<List<LyricLine>> downloadKugouCandidate(Map candidate) async {
        final lyricId = candidate['id']?.toString() ?? '';
        final accessKey = candidate['accesskey']?.toString() ?? '';
        if (lyricId.isEmpty || accessKey.isEmpty) return const [];
        final dlUri =
            'http://lyrics.kugou.com/download?ver=1&client=pc&id=$lyricId&accesskey=$accessKey&fmt=lrc&charset=utf8';
        final dlResp = await _dio.get<List<int>>(
          dlUri,
          cancelToken: raceCancel,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(seconds: 4),
          ),
        );
        if (dlResp.statusCode == 200 && dlResp.data != null) {
          final dlData = jsonDecode(utf8.decode(dlResp.data!));
          final base64Content = dlData['content']?.toString() ?? '';
          if (base64Content.isNotEmpty) {
            final lrcText = utf8.decode(base64Decode(base64Content));
            final parsed = LyricLine.parseLrc(lrcText);
            if (_isValidLyricsList(parsed)) return parsed;
          }
        }
        return const [];
      }

      final kgQueryLimit = effectiveArtist.isEmpty ? 5 : 4;
      final collectedCandidates = <Map>[];
      final seenCandidateKeys = <String>{};
      final triedCandidateKeys = <String>{};

      for (final queryStr in searchQueries.take(kgQueryLimit)) {
        if (raceCancel.isCancelled) return const [];
        try {
          final durMs =
              (expectedDuration != null && expectedDuration > Duration.zero)
                  ? expectedDuration.inMilliseconds
                  : 0;
          final searchUri =
              'http://lyrics.kugou.com/search?ver=1&man=yes&client=pc&keyword=${Uri.encodeComponent(queryStr)}&duration=$durMs&hash=';
          final searchResp = await _dio.get<List<int>>(
            searchUri,
            cancelToken: raceCancel,
            options: Options(
              responseType: ResponseType.bytes,
              receiveTimeout: const Duration(seconds: 4),
            ),
          );
          if (searchResp.statusCode == 200 && searchResp.data != null) {
            final searchData = jsonDecode(utf8.decode(searchResp.data!));
            final candidates = searchData['candidates'] as List?;
            if (candidates != null && candidates.isNotEmpty) {
              for (final candidate in candidates.take(4)) {
                if (raceCancel.isCancelled) return const [];
                if (candidate is! Map) continue;
                final candTitle = candidate['song']?.toString() ?? '';
                final candArtist = candidate['singer']?.toString() ?? '';
                final candDurMs = (candidate['duration'] as num?)?.toInt() ?? 0;
                final lyricId = candidate['id']?.toString() ?? '';
                final accessKey = candidate['accesskey']?.toString() ?? '';
                final candKey = lyricId.isNotEmpty
                    ? '$lyricId|$accessKey'
                    : '$candTitle|$candArtist|$candDurMs';
                if (seenCandidateKeys.add(candKey)) {
                  collectedCandidates.add(candidate);
                }
                if (candTitle.isNotEmpty &&
                    !_isCandidateMatch(
                      targetTitle: cleanTitle,
                      targetArtist: effectiveArtist,
                      candTitle: candTitle,
                      candArtist: candArtist,
                      targetDuration: expectedDuration,
                      candDuration: candDurMs > 0
                          ? Duration(milliseconds: candDurMs)
                          : null,
                      durationTolerance: const Duration(seconds: 15),
                    )) {
                  continue;
                }

                if (triedCandidateKeys.add(candKey)) {
                  final parsed = await downloadKugouCandidate(candidate);
                  if (_isValidLyricsList(parsed)) return parsed;
                }
              }
            }
          }
        } catch (_) {}
      }

      if (allowRelaxedDurationFallback && !raceCancel.isCancelled) {
        for (final candidate in collectedCandidates) {
          if (raceCancel.isCancelled) return const [];
          final candTitle = candidate['song']?.toString() ?? '';
          final candArtist = candidate['singer']?.toString() ?? '';
          if (!isRelaxedExactTitleMatch(
            candTitle: candTitle,
            candArtist: candArtist,
          )) {
            continue;
          }
          final lyricId = candidate['id']?.toString() ?? '';
          final accessKey = candidate['accesskey']?.toString() ?? '';
          final candDurMs = (candidate['duration'] as num?)?.toInt() ?? 0;
          final candKey = lyricId.isNotEmpty
              ? '$lyricId|$accessKey'
              : '$candTitle|$candArtist|$candDurMs';
          if (triedCandidateKeys.add(candKey)) {
            try {
              final parsed = await downloadKugouCandidate(candidate);
              if (_isValidLyricsList(parsed)) return parsed;
            } catch (_) {}
          }
        }
      }
      return const [];
    }

    Future<List<LyricLine>> tryKuwoLyric() async {
      if (raceCancel.isCancelled) return const [];
      if (trackId.startsWith('kw_')) {
        final mid = trackId.substring(3).trim();
        final direct = await _fetchKuwoLyricByMid(mid, cancelToken: raceCancel);
        if (_isValidLyricsList(direct)) return direct;
      }
      if (!enableKuwoSearch || cleanTitle.isEmpty) return const [];
      final kwQueryLimit = effectiveArtist.isEmpty ? 5 : 3;
      final collectedCandidates = <Map>[];
      final seenMids = <String>{};
      final triedMids = <String>{};

      for (final queryStr in searchQueries.take(kwQueryLimit)) {
        if (raceCancel.isCancelled) return const [];
        try {
          final kwUri =
              'http://search.kuwo.cn/r.s?client=kt&all=${Uri.encodeComponent(queryStr)}&pn=0&rn=3&vipver=1&ft=music&encoding=utf8&rformat=json&mobi=1';
          final kwResp = await _dio.get<List<int>>(
            kwUri,
            cancelToken: raceCancel,
            options: Options(
              responseType: ResponseType.bytes,
              receiveTimeout: _timeout,
            ),
          );
          if (kwResp.statusCode == 200 && kwResp.data != null) {
            final data = jsonDecode(utf8.decode(kwResp.data!));
            final songs = data['abslist'] as List?;
            if (songs != null && songs.isNotEmpty) {
              for (final item in songs) {
                if (raceCancel.isCancelled) return const [];
                if (item is! Map) continue;
                final sName = item['SONGNAME']?.toString() ?? '';
                final sArtist = item['ARTIST']?.toString() ?? '';
                final sDurSec =
                    int.tryParse(item['DURATION']?.toString() ?? '0') ?? 0;
                final rawMid = (item['DC_TARGETID'] ?? item['MUSICRID'] ?? '')
                    .toString()
                    .replaceAll('MUSIC_', '');
                if (rawMid.isNotEmpty && seenMids.add(rawMid)) {
                  collectedCandidates.add(item);
                }
                if (!_isCandidateMatch(
                  targetTitle: cleanTitle,
                  targetArtist: effectiveArtist,
                  candTitle: sName,
                  candArtist: sArtist,
                  targetDuration: expectedDuration,
                  candDuration:
                      sDurSec > 0 ? Duration(seconds: sDurSec) : null,
                  durationTolerance: const Duration(seconds: 15),
                )) {
                  continue;
                }
                if (rawMid.isNotEmpty && triedMids.add(rawMid)) {
                  final kwLyrics = await _fetchKuwoLyricByMid(
                    rawMid,
                    cancelToken: raceCancel,
                  );
                  if (_isValidLyricsList(kwLyrics)) return kwLyrics;
                }
              }
            }
          }
        } catch (_) {}
      }

      if (allowRelaxedDurationFallback && !raceCancel.isCancelled) {
        for (final item in collectedCandidates) {
          if (raceCancel.isCancelled) return const [];
          final sName = item['SONGNAME']?.toString() ?? '';
          final sArtist = item['ARTIST']?.toString() ?? '';
          if (!isRelaxedExactTitleMatch(
            candTitle: sName,
            candArtist: sArtist,
          )) {
            continue;
          }
          final rawMid = (item['DC_TARGETID'] ?? item['MUSICRID'] ?? '')
              .toString()
              .replaceAll('MUSIC_', '');
          if (rawMid.isNotEmpty && triedMids.add(rawMid)) {
            try {
              final kwLyrics = await _fetchKuwoLyricByMid(
                rawMid,
                cancelToken: raceCancel,
              );
              if (_isValidLyricsList(kwLyrics)) return kwLyrics;
            } catch (_) {}
          }
        }
      }
      return const [];
    }

    Future<List<LyricLine>> tryQqLyric() async {
      if (raceCancel.isCancelled) return const [];
      if (isRunningInTest &&
          !_effectiveQqSearchEnabled &&
          identical(_dio, _defaultDio)) {
        return const [];
      }
      final cacheKey = '${cleanTitle.toLowerCase()}|${firstArtist.toLowerCase()}';
      final qqMid = trackId.startsWith('tx_')
          ? trackId.substring(3).trim()
          : (_qqMidCache[cacheKey]?.mid ?? '');
      if (qqMid.isEmpty) return const [];

      try {
        final uri =
            'https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=${Uri.encodeComponent(qqMid)}&format=json&nobase64=1';
        final resp = await _dio.get<dynamic>(
          uri,
          cancelToken: raceCancel,
          options: Options(
            headers: const {'Referer': 'https://y.qq.com/'},
            receiveTimeout: const Duration(milliseconds: 3500),
          ),
        );
        if (raceCancel.isCancelled) return const [];
        final data = _decodeJsonOrJsonpMap(resp.data);
        if (data == null) return const [];
        final retcode = (data['retcode'] as num?)?.toInt();
        if (retcode != 0) return const [];
        final rawLyric = data['lyric']?.toString() ?? '';
        if (rawLyric.trim().isEmpty) return const [];
        final lyricText = _unescapeHtmlEntities(rawLyric);
        final rawTrans = data['trans']?.toString() ?? '';
        final transText = _unescapeHtmlEntities(rawTrans);
        final parsed = LyricLine.parseLrcWithTranslation(
          lyricText,
          transText.trim().isNotEmpty ? transText : null,
        );
        if (_isValidLyricsList(parsed)) return parsed;
      } catch (_) {}
      return const [];
    }

    Future<List<LyricLine>> tryMiguLyric() async {
      if (raceCancel.isCancelled) return const [];
      if (isRunningInTest &&
          !_effectiveMiguSearchEnabled &&
          identical(_dio, _defaultDio)) {
        return const [];
      }
      final cacheKey = '${cleanTitle.toLowerCase()}|${firstArtist.toLowerCase()}';
      final mgCid = trackId.startsWith('mg_')
          ? trackId.substring(3).trim()
          : (_miguIdCache[cacheKey]?.copyrightId ?? '');
      if (mgCid.isEmpty) return const [];

      try {
        final infoUri =
            'https://c.musicapp.migu.cn/MIGUM2.0/v1.0/content/resourceinfo.do?copyrightId=${Uri.encodeComponent(mgCid)}&resourceType=2';
        final infoResp = await _dio.get<dynamic>(
          infoUri,
          cancelToken: raceCancel,
          options: Options(
            headers: const {'channel': '0146951'},
            receiveTimeout: const Duration(milliseconds: 3500),
          ),
        );
        if (raceCancel.isCancelled) return const [];
        final infoMap = _decodeJsonMap(infoResp.data);
        final resources = infoMap?['resource'] as List?;
        final firstRes = (resources != null &&
                resources.isNotEmpty &&
                resources.first is Map)
            ? resources.first as Map
            : null;
        final rawLrcUrl = firstRes?['lrcUrl']?.toString().trim() ?? '';
        if (rawLrcUrl.isEmpty || !rawLrcUrl.toLowerCase().startsWith('http')) {
          return const [];
        }
        final lrcUrl = upgradeToSecureUrl(rawLrcUrl);
        final lrcResp = await _dio.get<List<int>>(
          lrcUrl,
          cancelToken: raceCancel,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(milliseconds: 3500),
          ),
        );
        if (raceCancel.isCancelled) return const [];
        if (lrcResp.statusCode == 200 && lrcResp.data != null) {
          final lrcText = utf8
              .decode(lrcResp.data!, allowMalformed: true)
              .replaceFirst('\uFEFF', '');
          final parsed = LyricLine.parseLrc(lrcText);
          if (_isValidLyricsList(parsed)) return parsed;
        }
      } catch (_) {}
      return const [];
    }

    final result = await _raceFirstValidLyrics(
      [
        if (trackId.startsWith('tx_')) tryQqLyric,
        if (trackId.startsWith('mg_')) tryMiguLyric,
        if (LxSourceEngine.instance.hasExternalCustomSource &&
            cleanTitle.isNotEmpty)
          tryCustomLxLyric,
        tryNeteaseLyric,
        if (!trackId.startsWith('tx_')) tryQqLyric,
        if (!trackId.startsWith('mg_')) tryMiguLyric,
        tryKugouLyric,
        tryKuwoLyric,
      ],
      raceCancel,
    );

    if (cancelToken?.isCancelled ?? false) return const [];

    if (_isValidLyricsList(result)) {
      final cacheKey = taCacheKey ?? idCacheKey;
      if (cacheKey != null) {
        _lyricCache.put(cacheKey, result);
      }
      return List<LyricLine>.unmodifiable(result);
    }

    return const [];
  }

  /// 4. 实时抓取跨平台官方巅峰榜单真实曲库（支持网易云 + QQ 音乐 + 酷我音乐）
  static Future<List<Track>> fetchToplistTracks(String chartTitleOrId, {int? limit}) async {
    const qqChartMap = <String, int>{
      'QQ热歌榜': 26,
      'qq_26': 26,
      'QQ流行指数榜': 4,
      'qq_4': 4,
      'QQ飙升榜': 62,
      'qq_62': 62,
      'QQ新歌榜': 27,
      'qq_27': 27,
    };
    final qqTopId = qqChartMap[chartTitleOrId];
    if (qqTopId != null) {
      if (isRunningInTest &&
          !_effectiveQqSearchEnabled &&
          identical(_dio, _defaultDio)) {
        return [];
      }
      try {
        final resp = await _dio.post<dynamic>(
          'https://u.y.qq.com/cgi-bin/musicu.fcg',
          data: jsonEncode({
            'comm': {'ct': 24, 'cv': 0},
            'detail': {
              'module': 'musicToplist.ToplistInfoServer',
              'method': 'GetDetail',
              'param': {
                'topId': qqTopId,
                'offset': 0,
                'num': (limit != null && limit > 0) ? limit : 60,
              },
            },
          }),
          options: Options(
            contentType: 'application/json',
            headers: const {'Referer': 'https://y.qq.com/'},
            receiveTimeout: const Duration(milliseconds: 5000),
            sendTimeout: const Duration(milliseconds: 5000),
          ),
        );
        final raw = _decodeJsonMap(resp.data);
        if (raw == null) return [];
        final detailData = (raw['detail'] as Map?)?['data'];
        final songs =
            (detailData is Map ? detailData['songInfoList'] : null) as List?;
        if (songs == null || songs.isEmpty) return [];
        final results = <Track>[];
        for (final item in songs) {
          if (item is! Map) continue;
          final track = _parseQqSongItem(item);
          if (track != null) {
            results.add(track);
            if (limit != null && limit > 0 && results.length >= limit) break;
          }
        }
        return results;
      } catch (_) {
        return [];
      }
    }

    const kuwoChartMap = <String, int>{
      '酷我热歌榜': 16,
      'kw_16': 16,
      '酷我飙升榜': 93,
      'kw_93': 93,
      '酷我新歌榜': 17,
      'kw_17': 17,
    };
    final kwBangId = kuwoChartMap[chartTitleOrId];
    if (kwBangId != null) {
      if (isRunningInTest &&
          !enableKuwoSearch &&
          identical(_dio, _defaultDio)) {
        return [];
      }
      try {
        final rn = (limit != null && limit > 0) ? limit : 60;
        final uri =
            'http://kbangserver.kuwo.cn/ksong.s?from=pc&fmt=json&pn=0&rn=$rn&type=bang&data=content&id=$kwBangId&show_copyright_off=1&pcmp4=1&isbang=1';
        final resp = await _dio.get<dynamic>(
          uri,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: _timeout,
          ),
        );
        final raw = _decodeJsonMap(resp.data);
        if (raw == null) return [];
        final songs = raw['musiclist'] as List?;
        if (songs == null || songs.isEmpty) return [];
        final results = <Track>[];
        for (final item in songs) {
          if (item is! Map) continue;
          final rawId = (item['id'] ?? item['musicrid'] ?? '').toString();
          final mid = rawId.replaceAll('MUSIC_', '').trim();
          if (mid.isEmpty) continue;
          final cleanedName = _stripHtmlTags(
              (item['name'] ?? item['songName'] ?? '').toString());
          final title = cleanedName.isEmpty ? '未知曲目' : cleanedName;
          final rawArtist = _stripHtmlTags((item['artist'] ?? '').toString())
              .replaceAll('&', ' / ')
              .replaceAll('###', ' / ')
              .trim();
          final artist = rawArtist.isEmpty ? '群星' : rawArtist;
          final cleanedAlbum = _stripHtmlTags((item['album'] ?? '').toString());
          final album = cleanedAlbum.isEmpty ? '单曲' : cleanedAlbum;
          final durSec = int.tryParse(item['duration']?.toString() ?? '0') ?? 0;
          final pic = (item['pic'] ?? '').toString().trim();
          final albumPicShort =
              (item['web_albumpic_short'] ?? '').toString().trim();
          final coverUrl = pic.isNotEmpty
              ? pic
              : (albumPicShort.isNotEmpty
                  ? 'https://img1.kuwo.cn/star/albumcover/$albumPicShort'
                  : NeteaseMusicService.fallbackCoverFor(title, artist));
          results.add(Track(
            id: 'kw_$mid',
            title: title,
            artist: artist,
            album: album,
            coverUrl: coverUrl,
            duration: Duration(seconds: durSec > 0 ? durSec : 0),
            source: 'kuwo-sq',
            audioUrl: null,
            lyrics: const [],
          ));
          if (limit != null && limit > 0 && results.length >= limit) break;
        }
        return results;
      } catch (_) {
        return [];
      }
    }

    const chartMap = {
      '飙升榜': '19723756',
      '热歌榜': '3778678',
      '新歌榜': '3779629',
      '原创榜': '2884035',
      '黑胶VIP榜': '71384707',
      '黑胶VIP爱听榜': '71384707',
      '电音榜': '1978921795',
      '华语金曲榜': '4395559',
      'ACG动漫榜': '71385702',
      '欧美热歌榜': '28095138',
      '日本热歌榜': '28095777',
      '韩国热歌榜': '28095139',
      '英国UK榜': '180106',
      'Billboard榜': '60198',
      '达人榜': '991319590',
      '实时榜': '18176153161',
    };
    final pid = chartMap[chartTitleOrId] ?? (RegExp(r'^\d+$').hasMatch(chartTitleOrId) ? chartTitleOrId : null);
    if (pid == null) return [];

    final playlist = await importNeteasePlaylist(pid);
    if (playlist != null) {
      var allTracks = List<Track>.from(playlist.tracks);
      if ((limit == null || limit <= 0 || limit > allTracks.length) && playlist.allTrackIds.length > allTracks.length) {
        final remainingIds = playlist.allTrackIds.skip(allTracks.length);
        final toFetch = (limit != null && limit > 0)
            ? remainingIds.take(limit - allTracks.length).toList()
            : remainingIds.take(200).toList();
        if (toFetch.isNotEmpty) {
          final moreTracks = await fetchTracksByIds(toFetch, defaultCover: playlist.coverUrl);
          allTracks.addAll(moreTracks);
        }
      }

      final filtered = <Track>[];
      for (final t in allTracks) {
        if (!isRecommendableTrack(t)) continue;
        filtered.add(t);
        if (limit != null && limit > 0 && filtered.length >= limit) break;
      }
      return filtered;
    }
    return [];
  }

  /// 4.1 抓取官方排行榜对应的完整歌单模型 (包含全量 allTrackIds，支持无限滚动懒加载)
  static Future<ImportedPlaylist?> fetchToplistPlaylist(String chartTitleOrId) async {
    const chartMap = {
      '飙升榜': '19723756',
      '热歌榜': '3778678',
      '新歌榜': '3779629',
      '原创榜': '2884035',
      '黑胶VIP榜': '71384707',
      '黑胶VIP爱听榜': '71384707',
      '电音榜': '1978921795',
      '华语金曲榜': '4395559',
      'ACG动漫榜': '71385702',
      '欧美热歌榜': '28095138',
      '日本热歌榜': '28095777',
      '韩国热歌榜': '28095139',
      '英国UK榜': '180106',
      'Billboard榜': '60198',
      '达人榜': '991319590',
      '实时榜': '18176153161',
    };
    final pid = chartMap[chartTitleOrId] ?? (RegExp(r'^\d+$').hasMatch(chartTitleOrId) ? chartTitleOrId : null);
    if (pid == null) return null;
    return await importNeteasePlaylist(pid);
  }

  /// 5. 抓取所有 60+ 官方真实排行榜单元数据
  static Future<List<Map<String, dynamic>>> fetchAllToplists() async {
    return neteaseService.fetchAllToplists();
  }

  /// 6. 抓取真实热门歌手分类列表
  static Future<List<Map<String, dynamic>>> fetchArtistList({
    int area = -1,
    int type = -1,
    int limit = 50,
  }) async {
    return neteaseService.fetchArtistList(area: area, type: type, limit: limit);
  }

  /// 7. 抓取歌手真实热门 50 首单曲
  static Future<List<Track>> fetchArtistTopSongs(String artistId, {String? artistName}) async {
    try {
      final songs = await neteaseService.fetchArtistTopSongs(artistId);
      if (songs.isNotEmpty) return songs;
    } catch (_) {}

    if (artistName != null && artistName.isNotEmpty) {
      try {
        final searched = await searchOnlineTracks(artistName, limit: 50);
        if (searched.isNotEmpty) return searched;
      } catch (_) {}
    }
    return const [];
  }

  /// 8. 抓取歌手完整资料（官方真实头像、作品总数、专辑数、传记等）
  static Future<Map<String, dynamic>?> fetchArtistDetail(String artistId, {String? artistName}) async {
    return neteaseService.fetchArtistDetail(artistId, artistName: artistName);
  }

  /// 9. 抓取歌手全部歌曲（支持分页突破 50 首代表作限制）
  static Future<Map<String, dynamic>> fetchArtistAllSongs(
    String artistId, {
    int offset = 0,
    int limit = 50,
  }) async {
    return neteaseService.fetchArtistAllSongs(artistId, offset: offset, limit: limit);
  }

  /// 10. 抓取全网真实热门精选歌单实时流 (支持多分类、分页懒加载、真实播放量与高清封面)
  static Future<List<SquarePlaylist>> Function({String cat, int offset, int limit})? mockTopPlaylistsFetcher;

  static const Map<String, String> _playlistCategoryMap = {
    '精选推荐': '全部',
    '华语流行': '华语',
    '沉静治愈': '治愈',
    '古风雅乐': '古风',
    '经典粤语': '粤语',
    '深夜爵士': '爵士',
    '纯音乐': '轻音乐',
    '轻音乐': '轻音乐',
    '摇滚': '摇滚',
    'ACG 动漫': 'ACG',
    'ACG': 'ACG',
    '民谣': '民谣',
  };

  static Future<List<SquarePlaylist>> fetchTopPlaylists({
    String cat = '全部',
    int offset = 0,
    int limit = 30,
    CancelToken? cancelToken,
  }) async {
    if (mockTopPlaylistsFetcher != null) {
      return mockTopPlaylistsFetcher!(cat: cat, offset: offset, limit: limit);
    }
    final neteaseCat = _playlistCategoryMap[cat] ?? cat;

    try {
      final res = await _dio.get<List<int>>(
        'https://music.163.com/api/playlist/list?cat=${Uri.encodeComponent(neteaseCat)}&order=hot&offset=$offset&limit=$limit',
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: _timeout,
          headers: const {'Referer': 'https://music.163.com/'},
        ),
      );

      if (res.statusCode == 200 && res.data != null) {
        final data = json.decode(utf8.decode(res.data!));
        final list = data['playlists'] as List?;
        if (list != null && list.isNotEmpty) {
          final results = <SquarePlaylist>[];
          for (final item in list) {
            final id = item['id']?.toString() ?? '';
            final name = item['name']?.toString() ?? '精选歌单';
            final desc = item['description']?.toString() ?? '全网精选热门音乐歌单';
            final playCountNum = (item['playCount'] as num?)?.toInt() ?? 0;
            final countStr = playCountNum >= 100000000
                ? '${(playCountNum / 100000000).toStringAsFixed(1)}亿'
                : (playCountNum >= 10000
                    ? '${(playCountNum / 10000).toStringAsFixed(1)}万'
                    : playCountNum.toString());
            var rawCover = item['coverImgUrl']?.toString() ?? '';
            if (rawCover.startsWith('http://')) {
              rawCover = rawCover.replaceFirst('http://', 'https://');
            }
            if (rawCover.isNotEmpty && !rawCover.contains('?param=')) {
              rawCover = '$rawCover?param=300y300';
            }
            final trackCount = (item['trackCount'] as num?)?.toInt() ?? 0;

            results.add(
              SquarePlaylist(
                id: id,
                title: name,
                desc: desc,
                tag: cat,
                coverUrl: rawCover,
                playCount: countStr,
                tracks: const [],
                trackCount: trackCount,
              ),
            );
          }
          return results;
        }
      }
    } catch (_) {}

    // 弱网断网与测试沙箱环境下的高可用离线容错保底
    final fallbackSquarePlaylists = [
      SquarePlaylist(
        id: 'fallback-pl-1',
        title: '华语经典流行金曲堂',
        desc: '从千禧年代到黄金世代，听懂已非少年',
        tag: '华语流行',
        coverUrl: NeteaseMusicService.fallbackCovers[3],
        playCount: '184.2万',
        trackCount: 15,
        tracks: mockJayChouTracks,
      ),
      SquarePlaylist(
        id: 'fallback-pl-2',
        title: '温润声线 · 晚风与少年',
        desc: '治愈系都市抒情曲，温暖每一个孤单夜晚',
        tag: '沉静治愈',
        coverUrl: NeteaseMusicService.fallbackCovers[1],
        playCount: '78.5万',
        trackCount: 15,
        tracks: mockBoYuanTracks,
      ),
      SquarePlaylist(
        id: 'fallback-pl-3',
        title: '空山新雨 · 禅意清音集',
        desc: '古筝与古琴清越合鸣，洗涤世间纷扰',
        tag: '古风雅乐',
        coverUrl: NeteaseMusicService.fallbackCovers[0],
        playCount: '63.8万',
        trackCount: 12,
        tracks: mockWuNaTracks,
      ),
      SquarePlaylist(
        id: 'fallback-pl-4',
        title: '不朽摇滚 · 岁月沉思录',
        desc: '超越时光的呐喊与感动，致敬不朽传奇',
        tag: '摇滚',
        coverUrl: NeteaseMusicService.fallbackCovers[2],
        playCount: '92.6万',
        trackCount: 15,
        tracks: mockBeyondTracks,
      ),
    ];

    if (cat == '全部' || cat == '精选推荐') {
      return fallbackSquarePlaylists;
    }
    final matched = fallbackSquarePlaylists.where((p) => p.tag == cat).toList();
    return matched.isNotEmpty ? matched : fallbackSquarePlaylists;
  }
}
