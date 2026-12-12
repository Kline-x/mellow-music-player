import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import '../audio/track_model.dart';
import '../storage/storage_service.dart';
import 'online_music_service.dart';

/// 每日专属推荐曲库与甄选歌单引擎
/// - 基于自然日期 06:00 业务临界点与用户收听画像生成动态推荐曲库
/// - 支持榜单轮换、个性化召回、最近推荐滑窗防重复、单歌手频控与无网不锁死缓存兜底
class DailyRecommendService extends ChangeNotifier {
  static final DailyRecommendService instance = DailyRecommendService._internal();
  DailyRecommendService._internal() {
    _loadFromLocalCache();
    _scheduleNextDailyReset();
    if (!(!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST'))) {
      // 启动时后台非阻塞预热今日推荐
      Future.microtask(() => getDailyRecommendTracksAsync());
    }
  }

  static const List<String> _toplistPool = [
    '热歌榜',
    'QQ热歌榜',
    '飙升榜',
    '酷我热歌榜',
    '新歌榜',
    'QQ流行指数榜',
    '原创榜',
    '华语金曲榜',
    'QQ飙升榜',
    '黑胶VIP爱听榜',
    '电音榜',
  ];

  static const List<String> _curatedCategoryPool = [
    '华语',
    '流行',
    '治愈',
    '轻音乐',
    '民谣',
    '古风',
    '粤语',
    '爵士',
    '摇滚',
    'ACG',
  ];

  static const List<int> _playlistPageOffsets = [0, 10, 20, 30];

  List<Track> _cachedTracks = [];
  List<Track> _fallbackTracks = [];
  final Set<String> _sessionUnplayableTrackIds = <String>{};
  Future<void> _unplayablePersistChain = Future<void>.value();
  String _cachedDateKey = '';
  Timer? _midnightResetTimer;
  bool _isLoading = false;

  List<ImportedPlaylist> _curatedPlaylists = [];
  bool _isLoadingPlaylists = false;
  bool _hasRealPlaylistsCache = false;

  int _toplistCursor = 0;
  int _playlistCatCursor = 0;
  int _playlistOffsetCursor = 0;
  int _refreshSeedCounter = 0;
  int _tracksRequestToken = 0;
  int _playlistsRequestToken = 0;

  bool get isLoading => _isLoading;
  bool get hasTracks => _cachedTracks.isNotEmpty;

  /// 当前甄选动态推荐歌单列表
  List<ImportedPlaylist> get curatedPlaylists =>
      List<ImportedPlaylist>.unmodifiable(_curatedPlaylists);

  /// 甄选歌单推荐是否正在加载中
  bool get isLoadingPlaylists => _isLoadingPlaylists;

  @visibleForTesting
  void resetForTesting() {
    _cachedTracks = [];
    _fallbackTracks = [];
    _sessionUnplayableTrackIds.clear();
    _cachedDateKey = '';
    _isLoading = false;
    _curatedPlaylists = [];
    _isLoadingPlaylists = false;
    _hasRealPlaylistsCache = false;
    _toplistCursor = 0;
    _playlistCatCursor = 0;
    _playlistOffsetCursor = 0;
    _refreshSeedCounter = 0;
    _tracksRequestToken++;
    _playlistsRequestToken++;
    notifyListeners();
  }

  /// 运行态播放层确认某首在线曲目全网均无可用流时，将其从当日推荐列表与缓存中自动摘除
  Future<void> markTrackTemporarilyUnplayable(String trackId) {
    final cleanId = trackId.trim();
    if (cleanId.isEmpty) return Future<void>.value();
    _sessionUnplayableTrackIds.add(cleanId);

    final prevCachedLen = _cachedTracks.length;
    final prevFallbackLen = _fallbackTracks.length;
    _cachedTracks = _cachedTracks.where((t) => t.id != cleanId).toList();
    _fallbackTracks = _fallbackTracks.where((t) => t.id != cleanId).toList();

    final changed = _cachedTracks.length != prevCachedLen ||
        _fallbackTracks.length != prevFallbackLen;
    if (!changed) return Future<void>.value();

    final bool emptiedCache = _cachedDateKey.isNotEmpty && _cachedTracks.isEmpty;
    if (emptiedCache) {
      _cachedDateKey = '';
    }
    notifyListeners();

    final completer = Completer<void>();
    _unplayablePersistChain = _unplayablePersistChain.then((_) async {
      try {
        if (emptiedCache) {
          await StorageService.instance.saveDailyRecommendCache('', const []);
        } else if (_cachedDateKey.isNotEmpty) {
          final snapshot = List<Track>.from(_cachedTracks);
          await StorageService.instance.saveDailyRecommendCache(
            _cachedDateKey,
            snapshot,
          );
        }
      } catch (_) {}
      try {
        final recent = StorageService.instance.getRecentRecommendedTrackIds();
        await StorageService.instance
            .saveRecentRecommendedTrackIds([cleanId, ...recent]);
      } catch (_) {}
    }).whenComplete(() {
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future;
  }

  static String _normalizeArtistName(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'\s+'), '')
      .replaceAll(RegExp(r'[·、,，.。!！?？()（）\[\]【】\-_/]'), '');

  static bool _trackMatchesTargetArtist(Track track, String targetArtist) {
    final normTarget = _normalizeArtistName(targetArtist);
    if (normTarget.isEmpty) return true;
    final parts = track.artist
        .split(RegExp(r'[/,&、·]'))
        .map(_normalizeArtistName)
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.any((p) =>
        p == normTarget ||
        p.contains(normTarget) ||
        (p.length >= 2 && normTarget.contains(p)))) {
      return true;
    }
    final whole = _normalizeArtistName(track.artist);
    return whole.contains(normTarget);
  }

  void _loadFromLocalCache() {
    try {
      final todayKey = getEffectiveDateKey();
      final savedDate = StorageService.instance.getDailyRecommendCachedDate();
      if (savedDate == todayKey) {
        final savedTracks =
            StorageService.instance.getDailyRecommendCachedTracks();
        if (savedTracks != null && savedTracks.isNotEmpty) {
          final blockedIds = StorageService.instance.getBlockedTrackIds();
          final filtered = savedTracks
              .where((t) =>
                  !blockedIds.contains(t.id) &&
                  !_sessionUnplayableTrackIds.contains(t.id) &&
                  OnlineMusicService.isRecommendableTrack(t))
              .toList();
          if (filtered.isNotEmpty) {
            _cachedTracks = filtered;
            _cachedDateKey = todayKey;
          }
        }
      }
    } catch (_) {}
  }

  /// 计算当前有效推荐业务日期 Key
  /// 规则：以早晨 06:00 作为全新一天日推的切换节点。
  /// 00:00 - 05:59 属于前一天的日推批次；06:00 之后属于当天的日推批次。
  static String getEffectiveDateKey([DateTime? targetTime]) {
    final now = targetTime ?? DateTime.now();
    final effectiveDate =
        now.hour < 6 ? now.subtract(const Duration(days: 1)) : now;
    return '${effectiveDate.year}-${effectiveDate.month.toString().padLeft(2, '0')}-${effectiveDate.day.toString().padLeft(2, '0')}';
  }

  /// 安排下一个早晨 06:00 的自动重置定时器 (解决用户挂机跨 06:00 不自动刷新的痛点)
  void _scheduleNextDailyReset() {
    _midnightResetTimer?.cancel();
    if (!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) {
      return; // 离线单测模式下避免挂起跨日定时器，确保测试框架安全释放
    }
    final now = DateTime.now();
    var nextSixAm = DateTime(now.year, now.month, now.day, 6, 0, 0);
    if (now.isAfter(nextSixAm)) {
      nextSixAm = nextSixAm.add(const Duration(days: 1));
    }
    final delay = nextSixAm.difference(now);
    _midnightResetTimer = Timer(delay, () {
      _cachedTracks.clear();
      _fallbackTracks.clear();
      _sessionUnplayableTrackIds.clear();
      _cachedDateKey = '';
      _hasRealPlaylistsCache = false;
      notifyListeners();
      getDailyRecommendTracksAsync();
      _scheduleNextDailyReset();
    });
  }

  /// 获取当前动态问候语
  String getGreeting() {
    final now = DateTime.now();
    final hour = now.hour;
    if (hour >= 5 && hour < 11) {
      return '早安 · 晨光清冽，愿美妙旋律唤醒一整天的好心情';
    } else if (hour >= 11 && hour < 14) {
      return '午安 · 阳光温热，在慵懒午后邂逅动听音符';
    } else if (hour >= 14 && hour < 18) {
      return '午后漫步 · 惬意茶歇，让灵动节奏抚平疲惫';
    } else if (hour >= 18 && hour < 22) {
      return '晚安 · 暮色渐浓，把一天的烦扰融化在清音里';
    } else {
      return '夜深了 · 华灯初歇，戴上耳机享受独属于你的纯净静谧';
    }
  }

  /// 获取当天格式化日期标签
  String getFormattedDay() {
    final now = DateTime.now();
    return now.day.toString().padLeft(2, '0');
  }

  /// 获取星期标签
  String getFormattedWeekday() {
    final now = DateTime.now();
    const weekdays = ['星期一', '星期二', '星期三', '星期四', '星期五', '星期六', '星期日'];
    return weekdays[now.weekday - 1];
  }

  /// 获取月份与年份标签
  String getFormattedMonthYear() {
    final now = DateTime.now();
    return '${now.year}年${now.month}月';
  }

  /// 从收藏曲目与播放历史提取最多 3 位非占位常听歌手及稳定性口味种子
  ({List<String> topArtists, int tasteSeed}) _extractTasteProfile({
    required bool rotateArtists,
  }) {
    final scores = <String, ({String displayName, int score, int order})>{};
    var orderCounter = 0;

    void recordArtistField(String rawArtist, int weight) {
      if (rawArtist.trim().isEmpty) return;
      for (final token in rawArtist.split(RegExp(r'[/,&、]'))) {
        final name = token.trim();
        if (OnlineMusicService.isPlaceholderArtist(name)) continue;
        final key = name.toLowerCase();
        final existing = scores[key];
        if (existing == null) {
          scores[key] = (
            displayName: name,
            score: weight,
            order: orderCounter++,
          );
        } else {
          scores[key] = (
            displayName: existing.displayName,
            score: existing.score + weight,
            order: existing.order,
          );
        }
      }
    }

    try {
      final favorites = StorageService.instance.getFavoriteTracks() ?? const [];
      for (final track in favorites) {
        recordArtistField(track.artist, 3);
      }
      final history = StorageService.instance.getPlayHistory() ?? const [];
      for (var i = 0; i < history.length; i++) {
        final bonus = i < 15 ? 3 : 2;
        recordArtistField(history[i].artist, bonus);
      }
    } catch (_) {}

    final sorted = scores.values.toList()
      ..sort((a, b) {
        final cmp = b.score.compareTo(a.score);
        return cmp != 0 ? cmp : a.order.compareTo(b.order);
      });

    if (sorted.isEmpty) {
      return (topArtists: const [], tasteSeed: 0);
    }

    final candidatePool = sorted.take(6).map((e) => e.displayName).toList();
    final List<String> topArtists;
    if (!rotateArtists || candidatePool.length <= 3) {
      topArtists = candidatePool.take(3).toList();
    } else {
      final offset = _refreshSeedCounter % candidatePool.length;
      topArtists = List.generate(
        3,
        (i) => candidatePool[(offset + i) % candidatePool.length],
      );
    }

    final tasteSeed = sorted
        .take(5)
        .map((e) => e.displayName.toLowerCase())
        .join('|')
        .hashCode;

    return (topArtists: topArtists, tasteSeed: tasteSeed);
  }

  static String _artistBucketKey(Track track) {
    final first = track.artist.split(RegExp(r'[/,&、]')).first.trim();
    if (OnlineMusicService.isPlaceholderArtist(first)) {
      return '__unknown_${track.id}';
    }
    return first.toLowerCase();
  }

  Random _buildRandom({
    required bool forceRefresh,
    required String dateKey,
    required int salt,
  }) {
    if (forceRefresh) {
      final seed = DateTime.now().microsecondsSinceEpoch ^
          ((_refreshSeedCounter++) * 0x9E3779B9) ^
          salt;
      return Random(seed);
    }
    return Random(dateKey.hashCode ^ salt);
  }

  /// 基于最近推荐滑窗与单歌手限流（最多 2 首）挑选推荐曲目
  Future<List<Track>> _selectTracksWithSlidingWindow({
    required List<Track> pool,
    required int limit,
    required bool forceRefresh,
    required Random rng,
  }) async {
    if (pool.isEmpty || limit <= 0) return const [];

    final shuffled = List<Track>.from(pool)..shuffle(rng);
    final currentDisplayedIds = <String>{
      ..._cachedTracks.map((t) => t.id),
      ..._fallbackTracks.map((t) => t.id),
    };
    final recentIds = StorageService.instance.getRecentRecommendedTrackIds();
    final excludeIds = <String>{...recentIds, ...currentDisplayedIds};

    final selected = <Track>[];
    final selectedIds = <String>{};
    final artistCounts = <String, int>{};

    bool tryAdd(Track track, {required bool enforceArtistCap}) {
      if (selected.length >= limit || selectedIds.contains(track.id)) {
        return false;
      }
      final artistKey = _artistBucketKey(track);
      final count = artistCounts[artistKey] ?? 0;
      if (enforceArtistCap && count >= 2) return false;
      selected.add(track);
      selectedIds.add(track.id);
      artistCounts[artistKey] = count + 1;
      return true;
    }

    // 第一轮：优先挑既不在滑窗又不在当前展示中的新歌，限制单歌手最多 2 首
    for (final track in shuffled) {
      if (selected.length >= limit) break;
      if (excludeIds.contains(track.id)) continue;
      tryAdd(track, enforceArtistCap: true);
    }

    var shouldResetWindow = false;
    if (selected.length < limit) {
      shouldResetWindow = true;
      // 第二轮：优先挑不在当前展示中的曲目（先保单歌手 <= 2，再放宽）
      for (final track in shuffled) {
        if (selected.length >= limit) break;
        if (currentDisplayedIds.contains(track.id)) continue;
        tryAdd(track, enforceArtistCap: true);
      }
      for (final track in shuffled) {
        if (selected.length >= limit) break;
        if (currentDisplayedIds.contains(track.id)) continue;
        tryAdd(track, enforceArtistCap: false);
      }
      // 第三轮：仍不足则从剩余全池补充（先保单歌手 <= 2，再放宽）
      for (final track in shuffled) {
        if (selected.length >= limit) break;
        tryAdd(track, enforceArtistCap: true);
      }
      for (final track in shuffled) {
        if (selected.length >= limit) break;
        tryAdd(track, enforceArtistCap: false);
      }
    }

    // 若主动换一批且候选池小到和上一批序列完全重合，做一位旋转确保变化可见
    if (forceRefresh && selected.length > 1) {
      final previous =
          _cachedTracks.isNotEmpty ? _cachedTracks : _fallbackTracks;
      if (previous.length == selected.length) {
        var identicalOrder = true;
        for (var i = 0; i < selected.length; i++) {
          if (selected[i].id != previous[i].id) {
            identicalOrder = false;
            break;
          }
        }
        if (identicalOrder) {
          final first = selected.removeAt(0);
          selected.add(first);
        }
      }
    }

    final newIds = selected.map((t) => t.id).toList();
    final nextWindow = shouldResetWindow ? newIds : [...newIds, ...recentIds];
    try {
      await StorageService.instance.saveRecentRecommendedTrackIds(nextWindow);
    } catch (_) {}

    return selected;
  }

  /// 异步拉取多榜单轮换 + 个性化召回生成的真实每日推荐歌曲
  Future<List<Track>> getDailyRecommendTracksAsync({
    int limit = 30,
    bool forceRefresh = false,
  }) async {
    final dateKey = getEffectiveDateKey();
    final blockedIds = StorageService.instance.getBlockedTrackIds();

    if (!forceRefresh &&
        _cachedTracks.isNotEmpty &&
        _cachedDateKey == dateKey) {
      final available = _cachedTracks
          .where((t) =>
              !blockedIds.contains(t.id) &&
              !_sessionUnplayableTrackIds.contains(t.id) &&
              OnlineMusicService.isRecommendableTrack(t))
          .toList();
      if (available.isNotEmpty &&
          (available.length >= limit ||
              _cachedTracks.length < limit && available.length == _cachedTracks.length)) {
        return available.take(limit).toList();
      }
    }

    final requestToken = ++_tracksRequestToken;
    _isLoading = true;
    notifyListeners();

    final taste = _extractTasteProfile(rotateArtists: forceRefresh);
    final selectedCharts = List.generate(
      4,
      (i) => _toplistPool[(_toplistCursor + i) % _toplistPool.length],
    );
    _toplistCursor = (_toplistCursor + 4) % _toplistPool.length;

    List<Track> onlineCandidates = [];
    var hasRealNetworkData = false;

    try {
      final chartFutures = selectedCharts.map(
        (chart) => OnlineMusicService.fetchToplistTracks(chart, limit: 60)
            .timeout(const Duration(seconds: 6))
            .catchError((_) => <Track>[]),
      );
      final artistFutures = taste.topArtists.take(3).map(
            (artist) => OnlineMusicService.searchOnlineTracks(
              artist,
              limit: 20,
              includePreview: false,
            )
                .timeout(const Duration(seconds: 6))
                .then((list) {
                  // 强校验歌手归属，剔除搜 A 歌手时跨源关联带出的无关综艺翻唱/杂牌曲目
                  final matched = list
                      .where((t) => _trackMatchesTargetArtist(t, artist))
                      .toList();
                  return matched.isNotEmpty ? matched : list.take(3).toList();
                })
                .catchError((_) => <Track>[]),
          );

      final allResults = await Future.wait([
        ...chartFutures,
        ...artistFutures,
      ]);

      final combined = <Track>[];
      for (final list in allResults) {
        combined.addAll(list);
      }

      onlineCandidates = OnlineMusicService.dedupeByTitleArtist(combined)
          .where((t) =>
              !blockedIds.contains(t.id) &&
              !_sessionUnplayableTrackIds.contains(t.id) &&
              OnlineMusicService.isRecommendableTrack(t))
          .toList();
      if (onlineCandidates.isNotEmpty) {
        hasRealNetworkData = true;
      }
    } catch (e) {
      debugPrint('[DailyRecommendService] 异步抓取真实日推曲目异常: $e');
    }

    // 容灾兜底：若选中的 4 榜全部异常或为空，补充拉取未尝试过的热歌/华语金曲榜
    if (!hasRealNetworkData) {
      final backupChart =
          selectedCharts.contains('华语金曲榜') ? '热歌榜' : '华语金曲榜';
      try {
        final fallbackList =
            await OnlineMusicService.fetchToplistTracks(backupChart, limit: 60)
                .timeout(const Duration(seconds: 6));
        final filteredFallback =
            OnlineMusicService.dedupeByTitleArtist(fallbackList)
                .where((t) =>
                    !blockedIds.contains(t.id) &&
                    !_sessionUnplayableTrackIds.contains(t.id) &&
                    OnlineMusicService.isRecommendableTrack(t))
                .toList();
        if (filteredFallback.isNotEmpty) {
          onlineCandidates = filteredFallback;
          hasRealNetworkData = true;
        }
      } catch (_) {}
    }

    final rng = _buildRandom(
      forceRefresh: forceRefresh,
      dateKey: dateKey,
      salt: taste.tasteSeed,
    );

    if (hasRealNetworkData && onlineCandidates.isNotEmpty) {
      final selected = await _selectTracksWithSlidingWindow(
        pool: onlineCandidates,
        limit: limit,
        forceRefresh: forceRefresh,
        rng: rng,
      );
      if (requestToken != _tracksRequestToken) {
        return _cachedTracks.isNotEmpty
            ? _cachedTracks.take(limit).toList()
            : selected;
      }
      final safeSelected = selected
          .where((t) => !_sessionUnplayableTrackIds.contains(t.id))
          .toList();
      if (safeSelected.isNotEmpty) {
        _cachedTracks = safeSelected;
        _fallbackTracks = const [];
        _cachedDateKey = dateKey;
        await StorageService.instance.saveDailyRecommendCache(
          dateKey,
          _cachedTracks,
        );
      }
      _isLoading = false;
      notifyListeners();
      return _cachedTracks.take(limit).toList();
    }

    // 无网/单测静态兜底：绝不把静态兜底写为当日有效缓存（不设 _cachedDateKey = dateKey，不落盘），
    // 确保网络恢复后无需强刷也能重新请求真实线上推荐；同时在 forceRefresh 下支持轮换洗牌。
    final knownPool = getAllKnownTracks()
        .where((t) =>
            !blockedIds.contains(t.id) &&
            !_sessionUnplayableTrackIds.contains(t.id))
        .toList();
    final fallbackPool = knownPool.isNotEmpty
        ? knownPool
        : _cachedTracks
            .where((t) => !_sessionUnplayableTrackIds.contains(t.id))
            .toList();
    final selectedFallback = await _selectTracksWithSlidingWindow(
      pool: fallbackPool,
      limit: limit,
      forceRefresh: forceRefresh,
      rng: rng,
    );

    if (requestToken != _tracksRequestToken) {
      return (_cachedTracks.isNotEmpty ? _cachedTracks : _fallbackTracks)
          .take(limit)
          .toList();
    }

    _fallbackTracks = selectedFallback;
    if (_cachedDateKey != dateKey) {
      _cachedTracks = [];
      _cachedDateKey = '';
    }
    _isLoading = false;
    notifyListeners();
    return selectedFallback;
  }

  List<String> _buildTimeWeightedCategoryOrder() {
    final hour = DateTime.now().hour;
    final List<String> preferred;
    if (hour >= 5 && hour < 12) {
      preferred = const ['轻音乐', '治愈', '民谣', '华语', '流行'];
    } else if (hour >= 12 && hour < 18) {
      preferred = const ['流行', '华语', '粤语', 'ACG', '摇滚'];
    } else {
      preferred = const ['治愈', '爵士', '古风', '轻音乐', '民谣'];
    }
    final ordered = <String>[...preferred];
    for (final cat in _curatedCategoryPool) {
      if (!ordered.contains(cat)) {
        ordered.add(cat);
      }
    }
    return ordered;
  }

  ImportedPlaylist _squareToImportedPlaylist(SquarePlaylist sp) {
    final desc = sp.desc.trim().isNotEmpty
        ? sp.desc.trim()
        : '${sp.tag}精选 · 播放 ${sp.playCount}';
    return ImportedPlaylist(
      id: sp.id,
      title: sp.title,
      coverUrl: sp.coverUrl,
      description: desc,
      trackCount: sp.trackCount > 0 ? sp.trackCount : sp.tracks.length,
      tracks: sp.tracks,
    );
  }

  List<ImportedPlaylist> _buildOfflineCuratedPlaylistsFallback(
    List<ImportedPlaylist> baseFallbacks,
  ) {
    final result = <ImportedPlaylist>[];
    final seenIds = <String>{};
    for (final pl in baseFallbacks) {
      if (pl.id.isNotEmpty && seenIds.add(pl.id)) {
        result.add(pl);
      }
    }

    final knownTracks = getAllKnownTracks();
    if (knownTracks.isEmpty) return result;

    const specs = [
      (id: 'offline-curated-1', title: '晨光清音 · 轻音乐漫游', desc: '清晨能量注入，纯净器乐开启美好时光'),
      (id: 'offline-curated-2', title: '华语金曲 · 时光留声机', desc: '百听不厌的华语旋律，收藏一代人的记忆'),
      (id: 'offline-curated-3', title: '午后咖啡馆 · 轻爵士微醺', desc: '慵懒节拍伴随茶香，舒缓午后工作节奏'),
      (id: 'offline-curated-4', title: '古韵流芳 · 东方雅乐集', desc: '山水意境中的琴箫和鸣，领略东方美感'),
      (id: 'offline-curated-5', title: '星夜治愈 · 温润人声电台', desc: '夜色温柔降临，用清澈声线陪伴入眠'),
      (id: 'offline-curated-6', title: '燃情现场 · 热血摇滚节拍', desc: '释放自由灵魂的吉他轰鸣，唤醒内心力量'),
    ];

    final chunkSize = max(4, (knownTracks.length / specs.length).ceil());
    for (var i = 0; i < specs.length; i++) {
      final spec = specs[i];
      if (!seenIds.add(spec.id)) continue;
      final start = (i * 3) % knownTracks.length;
      final pickedTracks = <Track>[];
      for (var j = 0; j < chunkSize && j < knownTracks.length; j++) {
        pickedTracks.add(knownTracks[(start + j) % knownTracks.length]);
      }
      final cover = pickedTracks.isNotEmpty &&
              pickedTracks.first.coverUrl.trim().isNotEmpty
          ? pickedTracks.first.coverUrl
          : NeteaseMusicService.fallbackCovers[
              i % NeteaseMusicService.fallbackCovers.length];
      result.add(
        ImportedPlaylist(
          id: spec.id,
          title: spec.title,
          coverUrl: cover,
          description: spec.desc,
          trackCount: pickedTracks.length,
          tracks: pickedTracks,
        ),
      );
    }
    return result;
  }

  /// 异步动态拉取甄选歌单推荐（时段流派权重 + 动态分类轮换 + 分页 offset + 滑窗去重洗牌）
  Future<List<ImportedPlaylist>> getCuratedPlaylistsAsync({
    int limit = 6,
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh &&
        _hasRealPlaylistsCache &&
        _curatedPlaylists.length >= limit) {
      return List<ImportedPlaylist>.unmodifiable(_curatedPlaylists.take(limit));
    }

    final requestToken = ++_playlistsRequestToken;
    _isLoadingPlaylists = true;
    notifyListeners();

    final dateKey = getEffectiveDateKey();
    final orderedCats = _buildTimeWeightedCategoryOrder();
    final pickedCats = List.generate(
      3,
      (i) => orderedCats[(_playlistCatCursor + i) % orderedCats.length],
    );
    _playlistCatCursor = (_playlistCatCursor + 3) % orderedCats.length;

    final offset =
        _playlistPageOffsets[_playlistOffsetCursor % _playlistPageOffsets.length];
    _playlistOffsetCursor =
        (_playlistOffsetCursor + 1) % _playlistPageOffsets.length;

    var hasRealData = false;
    final candidateById = <String, ImportedPlaylist>{};
    final fallbackSquares = <ImportedPlaylist>[];

    try {
      final topResponses = await Future.wait(
        pickedCats.map(
          (cat) => OnlineMusicService.fetchTopPlaylists(
            cat: cat,
            offset: offset,
            limit: 12,
          )
              .timeout(const Duration(seconds: 6))
              .catchError((_) => <SquarePlaylist>[]),
        ),
      );

      for (final list in topResponses) {
        for (final sp in list) {
          if (sp.id.trim().isEmpty) continue;
          final converted = _squareToImportedPlaylist(sp);
          if (sp.id.startsWith('fallback-pl-')) {
            fallbackSquares.add(converted);
          } else {
            hasRealData = true;
            candidateById.putIfAbsent(converted.id, () => converted);
          }
        }
      }
    } catch (e) {
      debugPrint('[DailyRecommendService] 拉取分类歌单异常: $e');
    }

    // 若分类榜单全部未拿到真实线上歌单，回退动态关键词搜索
    if (!hasRealData) {
      try {
        final searchPage = (offset ~/ 10) + 1;
        final searchResponses = await Future.wait(
          pickedCats.take(2).map(
                (cat) => OnlineMusicService.searchOnlinePlaylists(
                  cat,
                  limit: 12,
                  page: searchPage,
                )
                    .timeout(const Duration(seconds: 6))
                    .catchError((_) => <ImportedPlaylist>[]),
              ),
        );
        for (final list in searchResponses) {
          for (final pl in list) {
            if (pl.id.trim().isEmpty) continue;
            hasRealData = true;
            candidateById.putIfAbsent(pl.id, () => pl);
          }
        }
      } catch (_) {}
    }

    final List<ImportedPlaylist> pool;
    if (hasRealData && candidateById.isNotEmpty) {
      pool = candidateById.values.toList();
    } else {
      pool = _buildOfflineCuratedPlaylistsFallback(fallbackSquares);
    }

    final rng = _buildRandom(
      forceRefresh: forceRefresh,
      dateKey: dateKey,
      salt: DateTime.now().hour ~/ 6 + pickedCats.join(',').hashCode,
    );
    final shuffled = List<ImportedPlaylist>.from(pool)..shuffle(rng);

    final recentIds =
        StorageService.instance.getRecentRecommendedPlaylistIds();
    final currentIds = _curatedPlaylists.map((p) => p.id).toSet();
    final excludeIds = <String>{...recentIds, ...currentIds};

    final selected = <ImportedPlaylist>[];
    final selectedIds = <String>{};

    void tryAddPlaylist(ImportedPlaylist pl) {
      if (selected.length >= limit || selectedIds.contains(pl.id)) return;
      selected.add(pl);
      selectedIds.add(pl.id);
    }

    for (final pl in shuffled) {
      if (selected.length >= limit) break;
      if (excludeIds.contains(pl.id)) continue;
      tryAddPlaylist(pl);
    }

    var shouldResetWindow = false;
    if (selected.length < limit) {
      shouldResetWindow = true;
      for (final pl in shuffled) {
        if (selected.length >= limit) break;
        if (currentIds.contains(pl.id)) continue;
        tryAddPlaylist(pl);
      }
      for (final pl in shuffled) {
        if (selected.length >= limit) break;
        tryAddPlaylist(pl);
      }
    }

    if (forceRefresh &&
        selected.length > 1 &&
        _curatedPlaylists.length == selected.length) {
      var identicalOrder = true;
      for (var i = 0; i < selected.length; i++) {
        if (selected[i].id != _curatedPlaylists[i].id) {
          identicalOrder = false;
          break;
        }
      }
      if (identicalOrder) {
        final first = selected.removeAt(0);
        selected.add(first);
      }
    }

    final newIds = selected.map((p) => p.id).toList();
    final nextWindow = shouldResetWindow ? newIds : [...newIds, ...recentIds];
    try {
      await StorageService.instance
          .saveRecentRecommendedPlaylistIds(nextWindow);
    } catch (_) {}

    if (requestToken != _playlistsRequestToken) {
      return curatedPlaylists;
    }

    _curatedPlaylists = selected;
    _hasRealPlaylistsCache = hasRealData;
    _isLoadingPlaylists = false;
    notifyListeners();
    return curatedPlaylists;
  }

  /// 同步获取（若缓存有效则立即返回；若缓存为空或跨天则在非测试环境自动调度异步补齐并返回兜底）
  List<Track> getDailyRecommendTracks({int limit = 28}) {
    final dateKey = getEffectiveDateKey();
    final blockedIds = StorageService.instance.getBlockedTrackIds();

    if (_cachedTracks.isNotEmpty && _cachedDateKey == dateKey) {
      final filtered = _cachedTracks
          .where((t) =>
              !blockedIds.contains(t.id) &&
              !_sessionUnplayableTrackIds.contains(t.id) &&
              OnlineMusicService.isRecommendableTrack(t))
          .toList();
      if (filtered.isNotEmpty) {
        return filtered.take(limit).toList();
      }
    }

    // 若当日尚无有效缓存，优先触发后台非阻塞异步抓取（避免在 build() 期间同步 notifyListeners）
    if (!(!kIsWeb && Platform.environment.containsKey('FLUTTER_TEST')) &&
        !_isLoading) {
      final fetchLimit = limit > 30 ? limit : 30;
      Future.microtask(() => getDailyRecommendTracksAsync(limit: fetchLimit));
    }

    if (_fallbackTracks.isNotEmpty) {
      final filtered = _fallbackTracks
          .where((t) =>
              !blockedIds.contains(t.id) &&
              !_sessionUnplayableTrackIds.contains(t.id))
          .toList();
      if (filtered.isNotEmpty) {
        return filtered.take(limit).toList();
      }
    }

    if (_cachedTracks.isNotEmpty) {
      final filtered = _cachedTracks
          .where((t) =>
              !blockedIds.contains(t.id) &&
              !_sessionUnplayableTrackIds.contains(t.id))
          .toList();
      if (filtered.isNotEmpty) {
        return filtered.take(limit).toList();
      }
    }

    final pool = getAllKnownTracks()
        .where((t) =>
            !blockedIds.contains(t.id) &&
            !_sessionUnplayableTrackIds.contains(t.id))
        .toList();
    return pool.take(limit).toList();
  }

  @override
  void dispose() {
    _midnightResetTimer?.cancel();
    super.dispose();
  }
}
