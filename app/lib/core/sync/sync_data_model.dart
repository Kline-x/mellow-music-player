import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../audio/track_model.dart';
import '../audio/equalizer_manager.dart';
import '../audio/audio_player_service.dart';
import '../sources/online_music_service.dart';
import '../storage/storage_service.dart';

/// 可同步的歌曲元数据快照（完整保留 source、isPreview 与双语歌词翻译）
class SyncTrack {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String coverUrl;
  final int durationMs;
  final String source;
  final String? audioUrl;
  final String? localPath;
  final List<LyricLine> lyrics;
  final bool isPreview;

  const SyncTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.coverUrl,
    required this.durationMs,
    required this.source,
    this.audioUrl,
    this.localPath,
    this.lyrics = const [],
    this.isPreview = false,
  });

  factory SyncTrack.fromTrack(Track track) {
    return SyncTrack(
      id: track.id,
      title: track.title,
      artist: track.artist,
      album: track.album,
      coverUrl: track.coverUrl,
      durationMs: track.duration.inMilliseconds,
      source: track.source,
      audioUrl: track.audioUrl,
      localPath: track.localPath,
      lyrics: track.lyrics,
      isPreview: track.isPreview,
    );
  }

  Track toTrack({bool isFavorite = false}) {
    return Track(
      id: id,
      title: title,
      artist: artist,
      album: album,
      coverUrl: coverUrl,
      duration: Duration(milliseconds: durationMs),
      source: source,
      audioUrl: audioUrl,
      localPath: localPath,
      lyrics: lyrics,
      isFavorite: isFavorite,
      isPreview: isPreview,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'album': album,
        'coverUrl': coverUrl,
        'durationMs': durationMs,
        'source': source,
        'audioUrl': audioUrl,
        'localPath': localPath,
        'isPreview': isPreview,
        if (lyrics.isNotEmpty)
          'lyrics': lyrics
              .map((l) => {
                    'ms': l.time.inMilliseconds,
                    'text': l.text,
                    if (l.translation != null && l.translation!.isNotEmpty)
                      'translation': l.translation,
                  })
              .toList(),
      };

  factory SyncTrack.fromJson(Map<String, dynamic> json) {
    int duration = (json['durationMs'] as num?)?.toInt() ?? 0;
    if (duration == 0 && json['duration'] is num) {
      duration = (json['duration'] as num).toInt() * 1000;
    }
    if (duration == 0 && json['interval'] != null) {
      final interval = json['interval'].toString();
      final parts = interval.split(':');
      if (parts.length == 2) {
        final m = int.tryParse(parts[0]) ?? 0;
        final s = int.tryParse(parts[1]) ?? 0;
        duration = (m * 60 + s) * 1000;
      }
    }

    final parsedLyrics = (json['lyrics'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((l) => LyricLine(
              time: Duration(milliseconds: (l['ms'] as num?)?.toInt() ?? 0),
              text: l['text'] as String? ?? '',
              translation: l['translation'] as String?,
            ))
        .toList();

    return SyncTrack(
      id: json['id'] as String? ?? json['songmid'] as String? ?? '',
      title: json['title'] as String? ?? json['name'] as String? ?? '未知曲目',
      artist: json['artist'] as String? ?? json['singer'] as String? ?? '未知歌手',
      album: json['album'] as String? ?? json['albumName'] as String? ?? '未知专辑',
      coverUrl: json['coverUrl'] as String? ??
          json['picUrl'] as String? ??
          json['img'] as String? ??
          '',
      durationMs: duration,
      source: json['source'] as String? ?? 'local',
      audioUrl: json['audioUrl'] as String?,
      localPath: json['localPath'] as String?,
      lyrics: parsedLyrics,
      isPreview: json['isPreview'] as bool? ?? false,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SyncTrack &&
          runtimeType == other.runtimeType &&
          id == other.id &&
          title == other.title &&
          artist == other.artist;

  @override
  int get hashCode => id.hashCode ^ title.hashCode ^ artist.hashCode;
}

/// 收藏项（带真实更新时间戳与软删除墓碑标记，支持精确 Last-Write-Wins 冲突裁决）
class SyncFavoriteItem {
  final SyncTrack track;
  final DateTime updatedAt;
  final bool isRemoved;

  const SyncFavoriteItem({
    required this.track,
    required this.updatedAt,
    this.isRemoved = false,
  });

  Map<String, dynamic> toJson() => {
        'track': track.toJson(),
        'updatedAt': updatedAt.toIso8601String(),
        'isRemoved': isRemoved,
      };

  factory SyncFavoriteItem.fromJson(Map<String, dynamic> json) {
    SyncTrack track;
    if (json.containsKey('track') && json['track'] is Map) {
      track = SyncTrack.fromJson(
        Map<String, dynamic>.from(json['track'] as Map),
      );
    } else {
      track = SyncTrack.fromJson(json);
    }
    DateTime updatedAt = DateTime.fromMillisecondsSinceEpoch(0);
    final rawTime = json['updatedAt'] ?? json['addedAt'];
    if (rawTime is int) {
      updatedAt = DateTime.fromMillisecondsSinceEpoch(rawTime);
    } else if (rawTime != null) {
      updatedAt = DateTime.tryParse(rawTime.toString()) ?? updatedAt;
    }
    return SyncFavoriteItem(
      track: track,
      updatedAt: updatedAt,
      isRemoved: json['isRemoved'] as bool? ?? false,
    );
  }
}

/// 自建与导入歌单数据快照（保留 isCustom 与 allTrackIds 元信息及软删除墓碑）
class SyncPlaylist {
  final String id;
  final String name;
  final String description;
  final String coverUrl;
  final List<SyncTrack> songs;
  final DateTime updatedAt;
  final bool isDeleted;
  final bool isCustom;
  final List<String> allTrackIds;

  const SyncPlaylist({
    required this.id,
    required this.name,
    this.description = '',
    this.coverUrl = '',
    this.songs = const [],
    required this.updatedAt,
    this.isDeleted = false,
    this.isCustom = true,
    this.allTrackIds = const [],
  });

  SyncPlaylist copyWith({
    String? id,
    String? name,
    String? description,
    String? coverUrl,
    List<SyncTrack>? songs,
    DateTime? updatedAt,
    bool? isDeleted,
    bool? isCustom,
    List<String>? allTrackIds,
  }) {
    return SyncPlaylist(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description ?? this.description,
      coverUrl: coverUrl ?? this.coverUrl,
      songs: songs ?? this.songs,
      updatedAt: updatedAt ?? this.updatedAt,
      isDeleted: isDeleted ?? this.isDeleted,
      isCustom: isCustom ?? this.isCustom,
      allTrackIds: allTrackIds ?? this.allTrackIds,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'description': description,
        'coverUrl': coverUrl,
        'songs': songs.map((s) => s.toJson()).toList(),
        'updatedAt': updatedAt.toIso8601String(),
        'isDeleted': isDeleted,
        'isCustom': isCustom,
        if (allTrackIds.isNotEmpty) 'allTrackIds': allTrackIds,
      };

  factory SyncPlaylist.fromJson(Map<String, dynamic> json) {
    DateTime updatedAt = DateTime.fromMillisecondsSinceEpoch(0);
    if (json['updatedAt'] is int) {
      updatedAt = DateTime.fromMillisecondsSinceEpoch(json['updatedAt'] as int);
    } else if (json['updatedAt'] != null) {
      updatedAt = DateTime.tryParse(json['updatedAt'].toString()) ?? updatedAt;
    }
    final rawSongs =
        (json['songs'] as List<dynamic>? ?? json['tracks'] as List<dynamic>?)
            ?.whereType<Map<String, dynamic>>()
            .map((item) => SyncTrack.fromJson(item))
            .toList();
    return SyncPlaylist(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? json['title'] as String? ?? '新建歌单',
      description: json['description'] as String? ?? '',
      coverUrl: json['coverUrl'] as String? ?? '',
      songs: rawSongs ?? const [],
      updatedAt: updatedAt,
      isDeleted: json['isDeleted'] as bool? ?? false,
      isCustom: json['isCustom'] as bool? ?? true,
      allTrackIds: (json['allTrackIds'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

/// 播放历史记录项
class SyncHistoryItem {
  final SyncTrack track;
  final DateTime playedAt;

  const SyncHistoryItem({
    required this.track,
    required this.playedAt,
  });

  Map<String, dynamic> toJson() => {
        'track': track.toJson(),
        'playedAt': playedAt.toIso8601String(),
      };

  factory SyncHistoryItem.fromJson(Map<String, dynamic> json) {
    SyncTrack track;
    if (json.containsKey('track') && json['track'] is Map) {
      track = SyncTrack.fromJson(
        Map<String, dynamic>.from(json['track'] as Map),
      );
    } else {
      track = SyncTrack.fromJson(json);
    }
    DateTime playedAt = DateTime.fromMillisecondsSinceEpoch(0);
    if (json['playedAt'] is int) {
      playedAt = DateTime.fromMillisecondsSinceEpoch(json['playedAt'] as int);
    } else if (json['playedAt'] != null) {
      playedAt = DateTime.tryParse(json['playedAt'].toString()) ?? playedAt;
    }
    return SyncHistoryItem(
      track: track,
      playedAt: playedAt,
    );
  }
}

/// 10 频段 EQ 均衡器配置快照
class SyncEqualizerConfig {
  final bool isEnabled;
  final String presetName;
  final List<double> bandGains;
  final double bassBoostStrength;
  final double spatializerStrength;
  final DateTime updatedAt;

  const SyncEqualizerConfig({
    required this.isEnabled,
    required this.presetName,
    required this.bandGains,
    this.bassBoostStrength = 0.0,
    this.spatializerStrength = 0.0,
    required this.updatedAt,
  });

  /// 从现有的 EqualizerManager 转换为快照（缺失时间戳时回退固定初始纪元 0，严禁伪造当前时间）
  factory SyncEqualizerConfig.fromManager(
    EqualizerManager manager, {
    DateTime? timestamp,
    double bassBoostStrength = 0.0,
    double spatializerStrength = 0.0,
  }) {
    return SyncEqualizerConfig(
      isEnabled: manager.isEnabled,
      presetName: manager.currentPreset.name,
      bandGains: List<double>.from(manager.bandGains),
      bassBoostStrength: bassBoostStrength,
      spatializerStrength: spatializerStrength,
      updatedAt: timestamp ?? DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  /// 默认平直预设
  factory SyncEqualizerConfig.defaultFlat() {
    return SyncEqualizerConfig(
      isEnabled: true,
      presetName: 'flat',
      bandGains: List.filled(10, 0.0),
      bassBoostStrength: 0.0,
      spatializerStrength: 0.0,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
    );
  }

  Map<String, dynamic> toJson() => {
        'isEnabled': isEnabled,
        'presetName': presetName,
        'bandGains': bandGains,
        'bassBoostStrength': bassBoostStrength,
        'spatializerStrength': spatializerStrength,
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory SyncEqualizerConfig.fromJson(Map<String, dynamic> json) =>
      SyncEqualizerConfig(
        isEnabled: json['isEnabled'] as bool? ?? true,
        presetName: json['presetName'] as String? ?? 'flat',
        bandGains: (json['bandGains'] as List<dynamic>?)
                ?.map((e) => (e as num).toDouble())
                .toList() ??
            List.filled(10, 0.0),
        bassBoostStrength:
            (json['bassBoostStrength'] as num?)?.toDouble() ?? 0.0,
        spatializerStrength:
            (json['spatializerStrength'] as num?)?.toDouble() ?? 0.0,
        updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );
}

/// 播放进度与播放器状态快照
class SyncPlaybackState {
  final String? currentTrackId;
  final int positionMs;
  final int durationMs;
  final String playbackMode;
  final double volume;
  final bool isPlaying;
  final DateTime updatedAt;

  const SyncPlaybackState({
    this.currentTrackId,
    required this.positionMs,
    required this.durationMs,
    required this.playbackMode,
    required this.volume,
    required this.isPlaying,
    required this.updatedAt,
  });

  factory SyncPlaybackState.initial() => SyncPlaybackState(
        currentTrackId: null,
        positionMs: 0,
        durationMs: 0,
        playbackMode: 'sequence',
        volume: 0.85,
        isPlaying: false,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
      );

  Map<String, dynamic> toJson() => {
        'currentTrackId': currentTrackId,
        'positionMs': positionMs,
        'durationMs': durationMs,
        'playbackMode': playbackMode,
        'volume': volume,
        'isPlaying': isPlaying,
        'updatedAt': updatedAt.toIso8601String(),
      };

  factory SyncPlaybackState.fromJson(Map<String, dynamic> json) =>
      SyncPlaybackState(
        currentTrackId: json['currentTrackId'] as String?,
        positionMs: (json['positionMs'] as num?)?.toInt() ?? 0,
        durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
        playbackMode: json['playbackMode'] as String? ?? 'sequence',
        volume: (json['volume'] as num?)?.toDouble() ?? 0.85,
        isPlaying: json['isPlaying'] as bool? ?? false,
        updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0),
      );
}

/// Mellow Music 多端同步完整数据快照模型
class SyncSnapshot {
  static const Duration tombstoneRetention = Duration(days: 90);

  final String version;
  final String deviceId;
  final String deviceName;
  final DateTime timestamp;
  final List<SyncFavoriteItem> favorites;
  final List<SyncPlaylist> playlists;
  final List<SyncHistoryItem> history;
  final SyncEqualizerConfig equalizer;
  final SyncPlaybackState playbackState;
  final Map<String, dynamic> extra;

  const SyncSnapshot({
    this.version = '1.0.0',
    required this.deviceId,
    required this.deviceName,
    required this.timestamp,
    this.favorites = const [],
    this.playlists = const [],
    this.history = const [],
    required this.equalizer,
    required this.playbackState,
    this.extra = const {},
  });

  /// 活跃红心收藏数量（过滤软删除墓碑）
  int get activeFavoritesCount =>
      favorites.where((f) => !f.isRemoved).length;

  /// 活跃自建/导入歌单数量（过滤软删除墓碑）
  int get activePlaylistsCount =>
      playlists.where((p) => !p.isDeleted).length;

  static String _resolvePlatformDeviceName() {
    if (kIsWeb) return 'Mellow Web';
    if (Platform.isAndroid) return 'Mellow Android';
    if (Platform.isIOS) return 'Mellow iOS';
    if (Platform.isMacOS) return 'Mellow macOS';
    if (Platform.isWindows) return 'Mellow Windows';
    if (Platform.isLinux) return 'Mellow Linux';
    return 'Mellow Device';
  }

  SyncSnapshot copyWith({
    String? version,
    String? deviceId,
    String? deviceName,
    DateTime? timestamp,
    List<SyncFavoriteItem>? favorites,
    List<SyncPlaylist>? playlists,
    List<SyncHistoryItem>? history,
    SyncEqualizerConfig? equalizer,
    SyncPlaybackState? playbackState,
    Map<String, dynamic>? extra,
  }) {
    return SyncSnapshot(
      version: version ?? this.version,
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      timestamp: timestamp ?? this.timestamp,
      favorites: favorites ?? this.favorites,
      playlists: playlists ?? this.playlists,
      history: history ?? this.history,
      equalizer: equalizer ?? this.equalizer,
      playbackState: playbackState ?? this.playbackState,
      extra: extra ?? this.extra,
    );
  }

  /// 序列化为 Map
  Map<String, dynamic> toJson() => {
        'version': version,
        'deviceId': deviceId,
        'deviceName': deviceName,
        'timestamp': timestamp.toIso8601String(),
        'favorites': favorites.map((f) => f.toJson()).toList(),
        'playlists': playlists.map((p) => p.toJson()).toList(),
        'history': history.map((h) => h.toJson()).toList(),
        'equalizer': equalizer.toJson(),
        'playbackState': playbackState.toJson(),
        'extra': extra,
      };

  /// 反序列化
  factory SyncSnapshot.fromJson(Map<String, dynamic> json) {
    DateTime ts = DateTime.fromMillisecondsSinceEpoch(0);
    if (json['timestamp'] is int) {
      ts = DateTime.fromMillisecondsSinceEpoch(json['timestamp'] as int);
    } else if (json['timestamp'] != null) {
      ts = DateTime.tryParse(json['timestamp'].toString()) ?? ts;
    }
    return SyncSnapshot(
      version: json['version']?.toString() ?? '1.0.0',
      deviceId: json['deviceId']?.toString() ?? 'unknown-device',
      deviceName: json['deviceName']?.toString() ?? 'Mellow Client',
      timestamp: ts,
      favorites: (json['favorites'] as List<dynamic>?)
              ?.whereType<Map<String, dynamic>>()
              .map((e) => SyncFavoriteItem.fromJson(e))
              .toList() ??
          const [],
      playlists: (json['playlists'] as List<dynamic>?)
              ?.whereType<Map<String, dynamic>>()
              .map((e) => SyncPlaylist.fromJson(e))
              .toList() ??
          const [],
      history: (json['history'] as List<dynamic>?)
              ?.whereType<Map<String, dynamic>>()
              .map((e) => SyncHistoryItem.fromJson(e))
              .toList() ??
          const [],
      equalizer: json['equalizer'] is Map<String, dynamic>
          ? SyncEqualizerConfig.fromJson(
              json['equalizer'] as Map<String, dynamic>)
          : SyncEqualizerConfig.defaultFlat(),
      playbackState: json['playbackState'] is Map<String, dynamic>
          ? SyncPlaybackState.fromJson(
              json['playbackState'] as Map<String, dynamic>)
          : SyncPlaybackState.initial(),
      extra: json['extra'] as Map<String, dynamic>? ?? const {},
    );
  }

  String toRawJson() => jsonEncode(toJson());

  factory SyncSnapshot.fromRawJson(String str) =>
      SyncSnapshot.fromJson(jsonDecode(str) as Map<String, dynamic>);

  /// 兼容 SPEC 7.2 的 LX-Sync 报文结构导出
  Map<String, dynamic> toLxSyncPayload() {
    return {
      'action': 'sync_list',
      'version': version,
      'data': {
        'defaultList': history.map((h) => h.track.toJson()).toList(),
        'loveList': favorites
            .where((f) => !f.isRemoved)
            .map((f) => f.track.toJson())
            .toList(),
        'userList': playlists
            .where((p) => !p.isDeleted)
            .map((p) => {
                  'id': p.id,
                  'name': p.name,
                  'list': p.songs.map((s) => s.toJson()).toList(),
                })
            .toList(),
      },
    };
  }

  static DateTime _parseLxTimestamp(dynamic raw, DateTime fallback) {
    if (raw is int) {
      return DateTime.fromMillisecondsSinceEpoch(raw);
    }
    if (raw is num) {
      return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
    }
    if (raw != null) {
      return DateTime.tryParse(raw.toString()) ?? fallback;
    }
    return fallback;
  }

  /// 从 LX-Sync 报文导入构建快照（严禁将 defaultList 试听列表强塞为红心，严禁伪造 DateTime.now() 击穿本地墓碑）
  factory SyncSnapshot.fromLxSyncPayload(
    Map<String, dynamic> payload, {
    required String deviceId,
    required String deviceName,
  }) {
    final data = payload['data'] as Map<String, dynamic>? ?? {};
    final epochZero = DateTime.fromMillisecondsSinceEpoch(0);
    DateTime maxObserved = epochZero;

    void observe(DateTime dt) {
      if (dt.isAfter(maxObserved)) {
        maxObserved = dt;
      }
    }

    // 仅从 loveList 解析红心收藏，严禁回退读取 defaultList（试听列表）
    final loveListJson = (data['loveList'] as List<dynamic>?) ?? const [];
    final favorites = loveListJson.whereType<Map>().map((rawItem) {
      final map = Map<String, dynamic>.from(rawItem);
      final track = SyncTrack.fromJson(map);
      final itemUpdatedAt =
          _parseLxTimestamp(map['updatedAt'] ?? map['addedAt'], epochZero);
      observe(itemUpdatedAt);
      return SyncFavoriteItem(
        track: track,
        updatedAt: itemUpdatedAt,
        isRemoved: map['isRemoved'] as bool? ?? false,
      );
    }).toList();

    final userListJson = (data['userList'] as List<dynamic>?) ?? const [];
    final playlists = userListJson.whereType<Map>().map((rawPl) {
      final map = Map<String, dynamic>.from(rawPl);
      final songsList = (map['list'] as List<dynamic>?) ?? const [];
      final title = map['name'] as String? ?? '导入歌单';
      final rawId = (map['id'] as String?)?.trim();
      final plId = (rawId != null && rawId.isNotEmpty)
          ? rawId
          : 'lx-pl-${title.hashCode.toUnsigned(32)}';
      final plUpdatedAt = _parseLxTimestamp(map['updatedAt'], epochZero);
      observe(plUpdatedAt);
      return SyncPlaylist(
        id: plId,
        name: title,
        songs: songsList
            .whereType<Map>()
            .map((s) => SyncTrack.fromJson(Map<String, dynamic>.from(s)))
            .toList(),
        updatedAt: plUpdatedAt,
        isDeleted: map['isDeleted'] as bool? ?? false,
      );
    }).toList();

    final defaultListJson =
        (data['defaultList'] as List<dynamic>?) ?? const [];
    final history = defaultListJson.whereType<Map>().map((rawItem) {
      final map = Map<String, dynamic>.from(rawItem);
      final playedAt = _parseLxTimestamp(
        map['playedAt'] ?? map['updatedAt'],
        epochZero,
      );
      observe(playedAt);
      return SyncHistoryItem(
        track: SyncTrack.fromJson(map),
        playedAt: playedAt,
      );
    }).toList();

    final payloadTs = _parseLxTimestamp(
      payload['timestamp'] ?? data['timestamp'],
      maxObserved,
    );

    return SyncSnapshot(
      version: payload['version'] as String? ?? '1.0.0',
      deviceId: deviceId,
      deviceName: deviceName,
      timestamp: payloadTs,
      favorites: favorites,
      playlists: playlists,
      history: history,
      equalizer: SyncEqualizerConfig.defaultFlat(),
      playbackState: SyncPlaybackState.initial(),
    );
  }

  /// 对同 ID 且双方均未删除的歌单执行增量合并（保留较新元信息 + 曲目有序并集）
  static SyncPlaylist _mergeActivePlaylist(
    SyncPlaylist localPl,
    SyncPlaylist remotePl,
  ) {
    final remoteIsNewer = remotePl.updatedAt.isAfter(localPl.updatedAt);
    final newer = remoteIsNewer ? remotePl : localPl;
    final older = remoteIsNewer ? localPl : remotePl;

    String trackKey(SyncTrack t) =>
        t.id.isNotEmpty ? t.id : '${t.title}|${t.artist}';

    final mergedSongs = <SyncTrack>[];
    final seenTrackKeys = <String>{};
    for (final s in newer.songs) {
      if (seenTrackKeys.add(trackKey(s))) {
        mergedSongs.add(s);
      }
    }
    for (final s in older.songs) {
      if (seenTrackKeys.add(trackKey(s))) {
        mergedSongs.add(s);
      }
    }

    final mergedAllTrackIds = <String>[];
    final seenIds = <String>{};
    for (final id in newer.allTrackIds) {
      if (id.isNotEmpty && seenIds.add(id)) {
        mergedAllTrackIds.add(id);
      }
    }
    for (final id in older.allTrackIds) {
      if (id.isNotEmpty && seenIds.add(id)) {
        mergedAllTrackIds.add(id);
      }
    }

    return newer.copyWith(
      songs: mergedSongs,
      allTrackIds: mergedAllTrackIds,
    );
  }

  /// 冲突解决算法 (Last-Write-Wins, LWW + 同歌单曲目并集 + 90 天过期墓碑 GC)
  SyncSnapshot merge(SyncSnapshot other, {DateTime? now}) {
    // 计算本轮合并的基准参考时间，用于在生产中清理超过 90 天的旧墓碑且不误伤全量历史基准单测
    DateTime maxObserved = timestamp.isAfter(other.timestamp)
        ? timestamp
        : other.timestamp;
    void observe(DateTime dt) {
      if (dt.isAfter(maxObserved)) {
        maxObserved = dt;
      }
    }

    for (final f in favorites) {
      observe(f.updatedAt);
    }
    for (final f in other.favorites) {
      observe(f.updatedAt);
    }
    for (final p in playlists) {
      observe(p.updatedAt);
    }
    for (final p in other.playlists) {
      observe(p.updatedAt);
    }
    for (final h in history) {
      observe(h.playedAt);
    }
    for (final h in other.history) {
      observe(h.playedAt);
    }
    observe(equalizer.updatedAt);
    observe(other.equalizer.updatedAt);
    observe(playbackState.updatedAt);
    observe(other.playbackState.updatedAt);

    final effectiveNow = now ??
        (maxObserved.millisecondsSinceEpoch > 0 ? maxObserved : DateTime.now());

    bool isExpiredTombstone(DateTime updatedAt) {
      return effectiveNow.difference(updatedAt) > tombstoneRetention;
    }

    // 1. 收藏列表细粒度 LWW 合并（含软删除墓碑与 90 天 GC）
    final Map<String, SyncFavoriteItem> favMap = {};
    for (final item in favorites) {
      favMap[item.track.id] = item;
    }
    for (final otherItem in other.favorites) {
      final existing = favMap[otherItem.track.id];
      if (existing == null || otherItem.updatedAt.isAfter(existing.updatedAt)) {
        favMap[otherItem.track.id] = otherItem;
      }
    }
    final mergedFavorites = favMap.values
        .where((f) => !(f.isRemoved && isExpiredTombstone(f.updatedAt)))
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    // 2. 自建与导入歌单细粒度 LWW 合并（双方均未删除时做曲目有序并集，含 90 天墓碑 GC）
    final Map<String, SyncPlaylist> playlistMap = {};
    for (final p in playlists) {
      playlistMap[p.id] = p;
    }
    for (final otherP in other.playlists) {
      final existing = playlistMap[otherP.id];
      if (existing == null) {
        playlistMap[otherP.id] = otherP;
      } else if (!existing.isDeleted && !otherP.isDeleted) {
        playlistMap[otherP.id] = _mergeActivePlaylist(existing, otherP);
      } else if (otherP.updatedAt.isAfter(existing.updatedAt)) {
        playlistMap[otherP.id] = otherP;
      }
    }
    final mergedPlaylists = playlistMap.values
        .where((p) => !(p.isDeleted && isExpiredTombstone(p.updatedAt)))
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    // 3. 播放历史合并 (按播放时间降序排重，保留前 300 条)
    final List<SyncHistoryItem> allHistory = [...history, ...other.history];
    final Map<String, SyncHistoryItem> historyMap = {};
    for (final h in allHistory) {
      final key = '${h.track.id}_${h.playedAt.millisecondsSinceEpoch ~/ 1000}';
      if (!historyMap.containsKey(key) ||
          h.playedAt.isAfter(historyMap[key]!.playedAt)) {
        historyMap[key] = h;
      }
    }
    final mergedHistory = historyMap.values.toList()
      ..sort((a, b) => b.playedAt.compareTo(a.playedAt));
    final trimmedHistory = mergedHistory.take(300).toList();

    // 4. EQ 均衡器配置 LWW
    final mergedEq = other.equalizer.updatedAt.isAfter(equalizer.updatedAt)
        ? other.equalizer
        : equalizer;

    // 5. 播放进度与状态 LWW
    final mergedPlayback =
        other.playbackState.updatedAt.isAfter(playbackState.updatedAt)
            ? other.playbackState
            : playbackState;

    // 6. 快照元数据更新
    final latestTimestamp =
        other.timestamp.isAfter(timestamp) ? other.timestamp : timestamp;

    return SyncSnapshot(
      version: version,
      deviceId: deviceId,
      deviceName: deviceName,
      timestamp: latestTimestamp,
      favorites: mergedFavorites,
      playlists: mergedPlaylists,
      history: trimmedHistory,
      equalizer: mergedEq,
      playbackState: mergedPlayback,
      extra: {...extra, ...other.extra},
    );
  }

  /// 从当前应用运行状态采集生成完整快照（使用真实持久化修改时间戳与软删除墓碑，严禁 DateTime.now() 伪造时间）
  static SyncSnapshot createFromAppState({
    required AudioPlayerService player,
    required EqualizerManager eqManager,
    String? deviceId,
    String? deviceName,
  }) {
    final storage = StorageService.instance;
    final epochZero = DateTime.fromMillisecondsSinceEpoch(0);
    int maxObservedMs = 0;

    void trackLatest(int ms) {
      if (ms > maxObservedMs) maxObservedMs = ms;
    }

    // 1. 收藏列表（真实修改时间 + 取消收藏软删除墓碑）
    final favTimestamps = storage.getFavoriteTimestamps();
    final favTombstones = storage.getFavoriteTombstones();
    final activeFavIds = <String>{};
    final favItems = <SyncFavoriteItem>[];

    for (final t in player.favoriteTracks) {
      activeFavIds.add(t.id);
      final tsMs = favTimestamps[t.id] ?? 0;
      trackLatest(tsMs);
      favItems.add(
        SyncFavoriteItem(
          track: SyncTrack.fromTrack(t),
          updatedAt: tsMs > 0 ? DateTime.fromMillisecondsSinceEpoch(tsMs) : epochZero,
          isRemoved: false,
        ),
      );
    }

    favTombstones.forEach((id, entry) {
      if (activeFavIds.contains(id)) return;
      final removedMs = (entry['removedAt'] as num?)?.toInt() ??
          favTimestamps[id] ??
          0;
      trackLatest(removedMs);
      final rawTrack = entry['track'];
      final syncTrack = rawTrack is Map
          ? SyncTrack.fromJson(Map<String, dynamic>.from(rawTrack))
          : SyncTrack(
              id: id,
              title: '未知曲目',
              artist: '未知歌手',
              album: '',
              coverUrl: '',
              durationMs: 0,
              source: 'local',
            );
      favItems.add(
        SyncFavoriteItem(
          track: syncTrack,
          updatedAt: removedMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(removedMs)
              : epochZero,
          isRemoved: true,
        ),
      );
    });

    // 2. 自建与导入歌单（保留 isCustom 与 allTrackIds + 真实 updatedAt + 软删除墓碑）
    final playlistUpdatedAtMap = storage.getPlaylistUpdatedAtMap();
    final playlistTombstones = storage.getPlaylistTombstones();
    final activePlaylistIds = <String>{};
    final playlistItems = <SyncPlaylist>[];

    for (final p in player.importedPlaylists) {
      activePlaylistIds.add(p.id);
      final savedMs = playlistUpdatedAtMap[p.id];
      final resolvedMs = (savedMs != null && savedMs > 0)
          ? savedMs
          : (p.createdAt > 0 ? p.createdAt : 0);
      trackLatest(resolvedMs);
      playlistItems.add(
        SyncPlaylist(
          id: p.id,
          name: p.title,
          description: p.description,
          coverUrl: p.coverUrl,
          songs: p.tracks.map((t) => SyncTrack.fromTrack(t)).toList(),
          updatedAt: resolvedMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(resolvedMs)
              : epochZero,
          isDeleted: false,
          isCustom: p.isCustom,
          allTrackIds: p.allTrackIds,
        ),
      );
    }

    playlistTombstones.forEach((id, entry) {
      if (activePlaylistIds.contains(id)) return;
      final deletedMs = (entry['deletedAt'] as num?)?.toInt() ??
          playlistUpdatedAtMap[id] ??
          0;
      trackLatest(deletedMs);
      playlistItems.add(
        SyncPlaylist(
          id: id,
          name: entry['name'] as String? ?? '已删除歌单',
          description: entry['description'] as String? ?? '',
          coverUrl: entry['coverUrl'] as String? ?? '',
          songs: const [],
          updatedAt: deletedMs > 0
              ? DateTime.fromMillisecondsSinceEpoch(deletedMs)
              : epochZero,
          isDeleted: true,
          isCustom: entry['isCustom'] as bool? ?? true,
        ),
      );
    });

    // 3. 播放历史（使用真实 playedAt 时间戳，缺失回退固定纪元 0）
    final historyTimestamps = storage.getPlayHistoryTimestamps();
    final historyItems = player.playHistory.map((t) {
      final playedMs = historyTimestamps[t.id] ?? 0;
      trackLatest(playedMs);
      return SyncHistoryItem(
        track: SyncTrack.fromTrack(t),
        playedAt: playedMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(playedMs)
            : epochZero,
      );
    }).toList();

    // 4. EQ 均衡器配置（真实持久化修改时间戳与效果强度）
    final eqUpdatedMs = storage.getEqualizerUpdatedAt();
    trackLatest(eqUpdatedMs);
    final eqConfig = SyncEqualizerConfig.fromManager(
      eqManager,
      timestamp: eqUpdatedMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(eqUpdatedMs)
          : epochZero,
      bassBoostStrength: storage.getEqualizerBassBoost(),
      spatializerStrength: storage.getEqualizerSpatializer(),
    );

    // 5. 播放状态（真实持久化修改时间戳）
    final playbackUpdatedMs = storage.getPlaybackStateUpdatedAt();
    trackLatest(playbackUpdatedMs);
    final curTrack = player.currentTrack;
    final playback = SyncPlaybackState(
      currentTrackId: curTrack?.id,
      positionMs: player.currentPosition.inMilliseconds,
      durationMs: player.duration.inMilliseconds,
      isPlaying: player.isPlaying,
      playbackMode: player.playbackMode.name,
      volume: player.volume,
      updatedAt: playbackUpdatedMs > 0
          ? DateTime.fromMillisecondsSinceEpoch(playbackUpdatedMs)
          : epochZero,
    );

    final snapshotTs = maxObservedMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(maxObservedMs)
        : epochZero;

    return SyncSnapshot(
      version: '1.0.0',
      deviceId: deviceId ?? storage.getDeviceId(),
      deviceName: deviceName ?? _resolvePlatformDeviceName(),
      timestamp: snapshotTs,
      favorites: favItems,
      playlists: playlistItems,
      history: historyItems,
      equalizer: eqConfig,
      playbackState: playback,
    );
  }

  /// 将合并后的数据快照真正应用回灌入应用底层与持久化存储（过滤软删除、保留元数据与墓碑）
  static Future<void> applyToAppState(
    SyncSnapshot snapshot, {
    required AudioPlayerService player,
    required EqualizerManager eqManager,
  }) async {
    final storage = StorageService.instance;

    // 1. 还原收藏活跃列表与软删除墓碑集合
    final favTracks = <Track>[];
    final favIds = <String>{};
    final favTimestamps = <String, int>{};
    final favTombstones = <String, Map<String, dynamic>>{};

    for (final item in snapshot.favorites) {
      final tsMs = item.updatedAt.millisecondsSinceEpoch;
      favTimestamps[item.track.id] = tsMs;
      if (item.isRemoved) {
        favTombstones[item.track.id] = {
          'track': item.track.toJson(),
          'removedAt': tsMs,
        };
      } else {
        favIds.add(item.track.id);
        favTracks.add(item.track.toTrack(isFavorite: true));
      }
    }

    await storage.applySyncedFavoritesData(
      activeIds: favIds,
      activeTracks: favTracks,
      timestamps: favTimestamps,
      tombstones: favTombstones,
    );

    // 2. 还原歌单（严格过滤 isDeleted == true 软删除歌单，保留 isCustom 与 allTrackIds 并恢复墓碑）
    final activePlaylists = <ImportedPlaylist>[];
    final playlistUpdatedAtMap = <String, int>{};
    final playlistTombstones = <String, Map<String, dynamic>>{};

    for (final sp in snapshot.playlists) {
      final tsMs = sp.updatedAt.millisecondsSinceEpoch;
      playlistUpdatedAtMap[sp.id] = tsMs;
      if (sp.isDeleted) {
        playlistTombstones[sp.id] = {
          'id': sp.id,
          'name': sp.name,
          'description': sp.description,
          'coverUrl': sp.coverUrl,
          'isCustom': sp.isCustom,
          'deletedAt': tsMs,
        };
      } else {
        activePlaylists.add(
          ImportedPlaylist(
            id: sp.id,
            title: sp.name,
            coverUrl: sp.coverUrl,
            description: sp.description,
            trackCount: sp.songs.length,
            tracks: sp.songs.map((t) => t.toTrack()).toList(),
            isCustom: sp.isCustom,
            allTrackIds: sp.allTrackIds,
            createdAt: tsMs,
          ),
        );
      }
    }

    await storage.applySyncedPlaylistsData(
      activePlaylists: activePlaylists,
      updatedAtMap: playlistUpdatedAtMap,
      tombstones: playlistTombstones,
    );

    // 3. 还原播放历史及真实时间戳
    final historyTracks = snapshot.history.map((h) => h.track.toTrack()).toList();
    final historyTimestamps = <String, int>{};
    for (final h in snapshot.history) {
      historyTimestamps[h.track.id] = h.playedAt.millisecondsSinceEpoch;
    }
    await storage.savePlayHistoryTimestamps(historyTimestamps);
    await storage.savePlayHistory(historyTracks);

    // 4. 还原 EQ 并保留远端同步真实 updatedAt
    if (snapshot.equalizer.isEnabled != eqManager.isEnabled) {
      eqManager.toggleEnabled();
    }
    final matchedPreset = EqualizerPreset.values
        .where((p) => p.name == snapshot.equalizer.presetName)
        .firstOrNull;
    if (matchedPreset != null && matchedPreset != EqualizerPreset.custom) {
      eqManager.applyPreset(matchedPreset);
    } else {
      for (int i = 0; i < snapshot.equalizer.bandGains.length && i < 10; i++) {
        eqManager.setBandGain(i, snapshot.equalizer.bandGains[i]);
      }
    }
    // 同步内存态重低音与 3D 空间声场并实时下发原生 DSP，随后写回远端真实 updatedAt 防止被本地覆盖
    eqManager.setBassBoostStrength(snapshot.equalizer.bassBoostStrength);
    eqManager.setSpatializerStrength(snapshot.equalizer.spatializerStrength);
    await storage.saveEqualizerBassBoost(snapshot.equalizer.bassBoostStrength);
    await storage
        .saveEqualizerSpatializer(snapshot.equalizer.spatializerStrength);
    await storage
        .saveEqualizerUpdatedAt(snapshot.equalizer.updatedAt.millisecondsSinceEpoch);

    // 5. 按 LWW 同步还原播放状态（PlaybackMode 与适用场景下的进度）并严格保留远端真实 updatedAt
    final localPlaybackUpdatedMs = storage.getPlaybackStateUpdatedAt();
    final remotePlaybackUpdatedMs =
        snapshot.playbackState.updatedAt.millisecondsSinceEpoch;
    final shouldApplyPlaybackState = remotePlaybackUpdatedMs > 0 &&
        (localPlaybackUpdatedMs <= 0 ||
            remotePlaybackUpdatedMs > localPlaybackUpdatedMs);

    if (shouldApplyPlaybackState) {
      final matchedMode = PlaybackMode.values
          .where((m) => m.name == snapshot.playbackState.playbackMode)
          .firstOrNull;
      if (matchedMode != null) {
        await storage.savePlaybackMode(matchedMode.name);
      }

      final remoteTrackId = snapshot.playbackState.currentTrackId;
      final remotePosMs = snapshot.playbackState.positionMs;
      int? clampedPosMs;
      if (remoteTrackId != null &&
          remoteTrackId.isNotEmpty &&
          remotePosMs >= 0) {
        final maxDurationMs = snapshot.playbackState.durationMs > 0
            ? snapshot.playbackState.durationMs
            : player.duration.inMilliseconds;
        clampedPosMs = maxDurationMs > 0
            ? remotePosMs.clamp(0, maxDurationMs).toInt()
            : remotePosMs;

        final currentQueue = storage.getPlaybackQueue();
        final currentIdx = storage.getPlaybackQueueIndex();
        if (currentQueue.isNotEmpty &&
            currentIdx >= 0 &&
            currentIdx < currentQueue.length &&
            currentQueue[currentIdx].id == remoteTrackId) {
          await storage.savePlaybackQueuePositionMs(clampedPosMs);
        }
      }

      await storage.savePlaybackStateUpdatedAt(remotePlaybackUpdatedMs);
      player.reloadFromStorage();

      if (clampedPosMs != null &&
          !player.isPlaying &&
          player.currentTrack?.id == remoteTrackId) {
        player.seek(Duration(milliseconds: clampedPosMs));
      }
    } else {
      // 触发 AudioPlayerService 全量热刷新
      player.reloadFromStorage();
    }
  }
}
