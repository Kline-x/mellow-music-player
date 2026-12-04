/// 歌词行数据模型
class LyricLine {
  final Duration time;
  final String text;
  final String? translation;

  const LyricLine({
    required this.time,
    required this.text,
    this.translation,
  });

  static final RegExp _metaTagPattern = RegExp(
    r'^\[(ti|ar|al|by|offset|hash|sign|qq|total|length):',
    caseSensitive: false,
  );
  static final RegExp _offsetTagPattern = RegExp(
    r'\[offset:\s*([+-]?\d+)\]',
    caseSensitive: false,
  );
  // 支持 [mm:ss]、[mm:ss.xx]、[mm:ss.xxx]、[mm:ss:xx]、[mm:ss:xxx]、[hh:mm:ss] 与 [hh:mm:ss.xxx]
  static final RegExp _timeTagPattern = RegExp(
    r'\[(\d{1,3}):(\d{1,2})(?::(\d{1,3}))?(?:\.(\d{1,3}))?\]',
  );

  /// 将 1~3 位小数字符串归一化为毫秒（"8" -> 800ms, "80" -> 800ms, "123" -> 123ms）
  static int _normalizeMillis(String raw) {
    if (raw.isEmpty) return 0;
    return int.tryParse(raw.padRight(3, '0').substring(0, 3)) ?? 0;
  }

  static final RegExp _meaningfulLyricTextPattern =
      RegExp(r'[a-zA-Z0-9\u4e00-\u9fff\u3040-\u30ff\uac00-\ud7af]');

  static bool _isPureDecorativeLyric(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return false;
    return !_meaningfulLyricTextPattern.hasMatch(trimmed);
  }

  /// 判断整份 LRC 是否采用冒号分隔百分秒/毫秒（综合三位小数/越界>=60及全文首段递增值走势判定）
  static bool _detectColonMillisStyle(String lrcContent) {
    final triples = <({int v1, int v2, int v3})>[];
    for (final m in _timeTagPattern.allMatches(lrcContent)) {
      final g1 = m.group(1);
      final g2 = m.group(2);
      final third = m.group(3);
      final fourth = m.group(4);
      if (third != null && fourth == null) {
        final v1 = int.tryParse(g1 ?? '0') ?? 0;
        final v2 = int.tryParse(g2 ?? '0') ?? 0;
        final v3 = int.tryParse(third) ?? 0;
        if (third.length == 3 || v3 >= 60) {
          return true;
        }
        triples.add((v1: v1, v2: v2, v3: v3));
      }
    }
    if (triples.isEmpty) return false;
    if (triples.length == 1) {
      return triples.first.v1 == 0;
    }

    int maxV1 = 0;
    bool hasV1Increment = false;
    int mmssNonMonotonicV3Count = 0;
    int sameHourMinStepV3Count = 0;
    bool hasAbnormalHourJump = false;

    for (int i = 0; i < triples.length; i++) {
      final cur = triples[i];
      if (cur.v1 > maxV1) maxV1 = cur.v1;
      if (i > 0) {
        final prev = triples[i - 1];
        if (cur.v1 > prev.v1) {
          hasV1Increment = true;
          // 首段步进 +1 时若前一行第二段远小于 50（如 [00:28:12] -> [01:02:18]），表明是跨分钟而非跨小时
          if (cur.v1 - prev.v1 == 1 && prev.v2 < 50) {
            hasAbnormalHourJump = true;
          }
        }
        if (cur.v1 == prev.v1 && cur.v2 == prev.v2 && cur.v3 > prev.v3) {
          sameHourMinStepV3Count++;
        } else if ((cur.v1 == prev.v1 && cur.v2 > prev.v2) || cur.v1 > prev.v1) {
          if (cur.v3 < prev.v3) {
            mmssNonMonotonicV3Count++;
          }
        }
      }
    }

    if (hasAbnormalHourJump) return true;
    if (sameHourMinStepV3Count >= 2 && mmssNonMonotonicV3Count == 0) {
      return false;
    }
    if (hasV1Increment && (mmssNonMonotonicV3Count > 0 || maxV1 >= 2)) {
      return true;
    }
    return maxV1 == 0;
  }

  /// 提取 LRC 文本中的 [offset:±ms] 整体偏移量（正值表示歌词整体提前出现）
  static Duration extractLrcOffset(String lrcContent) {
    final m = _offsetTagPattern.firstMatch(lrcContent);
    if (m == null) return Duration.zero;
    final ms = int.tryParse(m.group(1) ?? '0') ?? 0;
    return Duration(milliseconds: ms);
  }

  /// 解析宽容模式 LRC 歌词行，支持 [hh:mm:ss.xx]、[mm:ss:xx]、单双位分钟、单行多时间戳展开及偏移补偿
  static List<LyricLine> parseMultiple(
    String line, {
    Duration offset = Duration.zero,
    bool preferColonMillis = false,
  }) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return const [];

    // 过滤元信息标签：[ti:xxx] [ar:xxx] [al:xxx] [by:xxx] [offset:xxx] [hash:xxx] 等
    if (_metaTagPattern.hasMatch(trimmed)) {
      return const [];
    }

    final matches = _timeTagPattern.allMatches(trimmed).toList();
    if (matches.isEmpty) return const [];

    // 提取时间戳之后剩下的真实歌词文本内容
    final lastMatch = matches.last;
    final text = trimmed.substring(lastMatch.end).trim();
    if (text.isEmpty) return const [];

    final result = <LyricLine>[];
    for (final m in matches) {
      final g1 = m.group(1) ?? '0';
      final g2 = m.group(2) ?? '0';
      final g3 = m.group(3);
      final g4 = m.group(4);

      final v1 = int.tryParse(g1) ?? 0;
      final v2 = int.tryParse(g2) ?? 0;

      late final Duration rawTime;
      if (g3 != null && g4 != null) {
        // 明确四段格式：[hh:mm:ss.xx] 或 [hh:mm:ss.xxx]
        final v3 = int.tryParse(g3) ?? 0;
        rawTime = Duration(
          hours: v1,
          minutes: v2,
          seconds: v3,
          milliseconds: _normalizeMillis(g4),
        );
      } else if (g3 != null) {
        // 三段纯冒号格式 [a:b:c]：由整份歌词上下文综合判定 [mm:ss:cc/ms] 与 [hh:mm:ss]
        final v3 = int.tryParse(g3) ?? 0;
        final isColonMillis = preferColonMillis ||
            g3.length == 3 ||
            v3 >= 60;
        if (isColonMillis) {
          rawTime = Duration(
            minutes: v1,
            seconds: v2,
            milliseconds: _normalizeMillis(g3),
          );
        } else {
          rawTime = Duration(hours: v1, minutes: v2, seconds: v3);
        }
      } else {
        // 标准二段格式：[mm:ss] 或 [mm:ss.xx] / [mm:ss.xxx]
        rawTime = Duration(
          minutes: v1,
          seconds: v2,
          milliseconds: g4 != null ? _normalizeMillis(g4) : 0,
        );
      }

      // LRC 规范：正 offset 使歌词提前显示（等价于时间戳减去 offset，最低钳制为 0）
      final adjusted = rawTime - offset;
      result.add(LyricLine(
        time: adjusted.isNegative ? Duration.zero : adjusted,
        text: text,
      ));
    }
    return result;
  }

  /// 单行解析向后兼容接口
  static LyricLine? parse(
    String line, {
    Duration offset = Duration.zero,
    bool preferColonMillis = false,
  }) {
    final list = parseMultiple(
      line,
      offset: offset,
      preferColonMillis: preferColonMillis,
    );
    return list.isNotEmpty ? list.first : null;
  }

  /// 批量解析完整 LRC 歌词文本 (支持 [offset:] 偏移补偿、[hh:mm:ss.xx]、[mm:ss:xx]、前奏/间奏纯装饰符行自动折叠为单行 `•••`)
  static List<LyricLine> parseLrc(String lrcContent) {
    if (lrcContent.trim().isEmpty) return const [];
    final offset = extractLrcOffset(lrcContent);
    final preferColonMillis = _detectColonMillisStyle(lrcContent);
    final lines = lrcContent.split(RegExp(r'\r?\n'));
    final result = <LyricLine>[];
    for (final line in lines) {
      final parsedList = parseMultiple(
        line,
        offset: offset,
        preferColonMillis: preferColonMillis,
      );
      for (final p in parsedList) {
        if (p.text.isNotEmpty) {
          result.add(p);
        }
      }
    }
    result.sort((a, b) => a.time.compareTo(b.time));

    final collapsed = <LyricLine>[];
    bool inDecorativeRun = false;
    for (final item in result) {
      if (_isPureDecorativeLyric(item.text)) {
        if (!inDecorativeRun) {
          collapsed.add(LyricLine(time: item.time, text: '•••'));
          inDecorativeRun = true;
        }
      } else {
        inDecorativeRun = false;
        collapsed.add(item);
      }
    }
    return collapsed;
  }

  /// 批量解析原文 LRC 并与 tlyric 双语翻译歌词按时间戳就近合并（允许 ±250ms 容差）
  static List<LyricLine> parseLrcWithTranslation(
    String lrcContent, [
    String? tlyricContent,
  ]) {
    final primary = parseLrc(lrcContent);
    if (primary.isEmpty || tlyricContent == null || tlyricContent.trim().isEmpty) {
      return primary;
    }

    final translations = parseLrc(tlyricContent)
        .where((t) => t.text.isNotEmpty && t.text != '//' && t.text != '•••')
        .toList();
    if (translations.isEmpty) return primary;

    final merged = <LyricLine>[];
    var tIdx = 0;
    for (final line in primary) {
      if (line.text == '•••') {
        merged.add(line);
        continue;
      }
      final lineMs = line.time.inMilliseconds;
      while (tIdx < translations.length - 1 &&
          translations[tIdx + 1].time.inMilliseconds <= lineMs + 250 &&
          (translations[tIdx + 1].time.inMilliseconds - lineMs).abs() <=
              (translations[tIdx].time.inMilliseconds - lineMs).abs()) {
        tIdx++;
      }
      String? matchedTrans;
      if (tIdx < translations.length &&
          (translations[tIdx].time.inMilliseconds - lineMs).abs() <= 250) {
        matchedTrans = translations[tIdx].text;
      }
      merged.add(LyricLine(
        time: line.time,
        text: line.text,
        translation: matchedTrans,
      ));
    }
    return merged;
  }
}

/// 音乐曲目模型
class Track {
  final String id;
  final String title;
  final String artist;
  final String album;
  final String coverUrl;
  final Duration duration;
  final String source;
  final String? audioUrl;
  final String? localPath;
  final List<LyricLine> lyrics;
  final bool isFavorite;
  final bool isPreview;

  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.album,
    required this.coverUrl,
    required this.duration,
    this.source = 'lx-mock',
    this.audioUrl,
    this.localPath,
    this.lyrics = const [],
    this.isFavorite = false,
    this.isPreview = false,
  });

  Track copyWith({
    String? id,
    String? title,
    String? artist,
    String? album,
    String? coverUrl,
    Duration? duration,
    String? source,
    String? audioUrl,
    String? localPath,
    List<LyricLine>? lyrics,
    bool? isFavorite,
    bool? isPreview,
  }) {
    return Track(
      id: id ?? this.id,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      coverUrl: coverUrl ?? this.coverUrl,
      duration: duration ?? this.duration,
      source: source ?? this.source,
      audioUrl: audioUrl ?? this.audioUrl,
      localPath: localPath ?? this.localPath,
      lyrics: lyrics ?? this.lyrics,
      isFavorite: isFavorite ?? this.isFavorite,
      isPreview: isPreview ?? this.isPreview,
    );
  }

  /// 格式化时长为 mm:ss
  String get formattedDuration {
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is Track && runtimeType == other.runtimeType && id == other.id;

  @override
  int get hashCode => id.hashCode;
}

/// 预置高保真曲目池 (清理失效代理直链及硬编码假短歌词，播放时按歌名+歌手+ID精准惰性解析)
final List<Track> mockPresetTracks = [
  Track(
    id: 'netease_160488',
    title: '云水禅心',
    artist: '巫娜',
    album: '天禅 · 琴筝和鸣',
    coverUrl: 'https://p2.music.126.net/g2k7rBYrW6wSmeYgrTNEcw==/109951164910334130.jpg',
    duration: const Duration(minutes: 4, seconds: 28),
    source: 'preset-flac',
    audioUrl: null,
    isFavorite: false,
    lyrics: const [],
  ),
  Track(
    id: 'netease_3373529099',
    title: '晚风告白',
    artist: '伯远',
    album: '晚风拂过告白季',
    coverUrl: 'https://p1.music.126.net/ZCImSXenfmG1Fn-PhZ24KQ==/109951173104440659.jpg',
    duration: const Duration(minutes: 3, seconds: 45),
    source: 'preset-320k',
    audioUrl: null,
    isFavorite: false,
    lyrics: const [],
  ),
  Track(
    id: 'netease_1357375695',
    title: '海阔天空',
    artist: 'Beyond',
    album: '乐与怒',
    coverUrl: 'https://p1.music.126.net/q6cm6Pk70YArijk1_QDoEg==/109951163984013003.jpg',
    duration: const Duration(minutes: 5, seconds: 24),
    source: 'preset-flac',
    audioUrl: null,
    isFavorite: false,
    lyrics: const [],
  ),
  Track(
    id: 'netease_185811',
    title: '夜的第七章',
    artist: '周杰伦',
    album: '依然范特西',
    coverUrl: 'https://p1.music.126.net/STWQpRLgUBOcXQIDPoEL_A==/109951163533011733.jpg',
    duration: const Duration(minutes: 4, seconds: 36),
    source: 'preset-flac',
    audioUrl: null,
    isFavorite: false,
    lyrics: const [],
  ),
  Track(
    id: 'netease_448316848',
    title: 'City of Stars',
    artist: 'Ryan Gosling & Emma Stone',
    album: 'La La Land OST',
    coverUrl: 'https://p2.music.126.net/Wv1q45_9uH1mJtLg7f8ZtA==/18685100781702484.jpg',
    duration: const Duration(minutes: 2, seconds: 58),
    source: 'preset-320k',
    audioUrl: null,
    isFavorite: false,
    lyrics: const [],
  ),
  Track(
    id: 'netease_1330348068',
    title: '起风了',
    artist: '买辣椒也用券',
    album: '起风了',
    coverUrl: 'https://p2.music.126.net/diGAyEmpymX8G7JcnElncQ==/109951163699673355.jpg?param=300y300',
    duration: const Duration(minutes: 5, seconds: 12),
    source: 'preset-flac',
    audioUrl: null,
    isFavorite: false,
    lyrics: const [],
  ),
];

/// 歌手结构化档案模型
class ArtistProfile {
  final String id;
  final String name;
  final String role;
  final String fans;
  final String bio;
  final String avatarUrl;
  final int musicSize;
  final int albumSize;
  final List<Track> tracks;

  const ArtistProfile({
    this.id = '',
    required this.name,
    required this.role,
    required this.fans,
    required this.bio,
    required this.avatarUrl,
    this.musicSize = 0,
    this.albumSize = 0,
    this.tracks = const [],
  });

  ArtistProfile copyWith({
    String? id,
    String? name,
    String? role,
    String? fans,
    String? bio,
    String? avatarUrl,
    int? musicSize,
    int? albumSize,
    List<Track>? tracks,
  }) {
    return ArtistProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      role: role ?? this.role,
      fans: fans ?? this.fans,
      bio: bio ?? this.bio,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      musicSize: musicSize ?? this.musicSize,
      albumSize: albumSize ?? this.albumSize,
      tracks: tracks ?? this.tracks,
    );
  }
}

/// 周杰伦专属曲库
final List<Track> mockJayChouTracks = [
  mockPresetTracks[3], // 夜的第七章
  Track(
    id: 'artist-jay-2',
    title: '晴天',
    artist: '周杰伦',
    album: '叶惠美',
    coverUrl: 'https://p1.music.126.net/STWQpRLgUBOcXQIDPoEL_A==/109951163533011733.jpg',
    duration: const Duration(minutes: 4, seconds: 29),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'artist-jay-3',
    title: '花海',
    artist: '周杰伦',
    album: '魔杰座',
    coverUrl: 'https://p1.music.126.net/STWQpRLgUBOcXQIDPoEL_A==/109951163533011733.jpg',
    duration: const Duration(minutes: 4, seconds: 24),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'artist-jay-4',
    title: '爱在西元前',
    artist: '周杰伦',
    album: '范特西',
    coverUrl: 'https://p1.music.126.net/STWQpRLgUBOcXQIDPoEL_A==/109951163533011733.jpg',
    duration: const Duration(minutes: 3, seconds: 54),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// Beyond 专属曲库
final List<Track> mockBeyondTracks = [
  mockPresetTracks[2], // 海阔天空
  Track(
    id: 'netease_346576',
    title: '光辉岁月',
    artist: 'Beyond',
    album: '命运派对',
    coverUrl: 'https://p3.music.126.net/JOJvZc_7SqQjKf8TktQ_bw==/29686813951246.jpg?param=300y300',
    duration: const Duration(milliseconds: 298560),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_346075',
    title: '真的爱你',
    artist: 'Beyond',
    album: 'Beyond IV',
    coverUrl: 'https://p4.music.126.net/zZtUDuWk6qIe3ezMt4UMjg==/109951165796417308.jpg?param=300y300',
    duration: const Duration(milliseconds: 275342),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_346073',
    title: '喜欢你',
    artist: 'Beyond',
    album: '秘密警察',
    coverUrl: 'https://p3.music.126.net/zZtUDuWk6qIe3ezMt4UMjg==/109951165796417308.jpg?param=300y300',
    duration: const Duration(milliseconds: 274573),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 巫娜专属曲库
final List<Track> mockWuNaTracks = [
  mockPresetTracks[0], // 云水禅心
  Track(
    id: 'netease_304943',
    title: '七弦清音',
    artist: '巫娜',
    album: '七弦清音',
    coverUrl: 'https://p3.music.126.net/a4iH2VCD8-sZMQ5ksx9EQA==/60473139544772.jpg?param=300y300',
    duration: const Duration(milliseconds: 288823),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_304901',
    title: '流水行云',
    artist: '巫娜',
    album: '禅踪',
    coverUrl: 'https://p3.music.126.net/jvvqPQN5yUkjc63GV5q_Ag==/62672162800284.jpg?param=300y300',
    duration: const Duration(milliseconds: 286760),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_38679066',
    title: '秋江夜泊',
    artist: '巫娜',
    album: '秋水悠悠',
    coverUrl: 'https://p4.music.126.net/vTKIwM5jiTUxfU9zg3srog==/3398590444794000.jpg?param=300y300',
    duration: const Duration(milliseconds: 219442),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 伯远专属曲库
final List<Track> mockBoYuanTracks = [
  mockPresetTracks[1], // 晚风告白
  Track(
    id: 'artist-by-2',
    title: '起跑线',
    artist: '伯远',
    album: '青春巡光',
    coverUrl: 'https://p1.music.126.net/ZCImSXenfmG1Fn-PhZ24KQ==/109951173104440659.jpg',
    duration: const Duration(minutes: 3, seconds: 38),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'artist-by-3',
    title: '冬日之光',
    artist: '伯远',
    album: '初光如昨',
    coverUrl: 'https://p3.music.126.net/4BKx-aKdF5nP5y6usQoN8w==/109951167739264488.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 15),
    source: 'preset-320k',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'artist-by-4',
    title: '巡光之旅',
    artist: '伯远',
    album: '巡光之旅',
    coverUrl: 'https://p1.music.126.net/ZCImSXenfmG1Fn-PhZ24KQ==/109951173104440659.jpg',
    duration: const Duration(minutes: 3, seconds: 50),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 真实核心歌手档案列表（真实 NetEase CDN 头像与真实艺术家元数据）
final List<ArtistProfile> mockArtistsProfiles = [
  ArtistProfile(
    id: '6468',
    name: '巫娜',
    role: '古琴演奏家 / 音乐制作人',
    fans: '86.4万',
    bio: '当代古琴领军名家 · 禅意东方声学开创者 · 累计播放量突破 3000 万',
    avatarUrl: 'https://p3.music.126.net/OIWgfWdEaYcE4otKUnFQiw==/109951168978186672.jpg?param=300y300',
    musicSize: 62,
    albumSize: 18,
    tracks: mockWuNaTracks,
  ),
  ArtistProfile(
    id: '6452',
    name: '周杰伦',
    role: '华语流行音乐天王',
    fans: '3890.2万',
    bio: '华语乐坛传奇巨星 · 累计播放量破 100 亿 · 金曲奖历史大满贯得主',
    avatarUrl: 'https://p4.music.126.net/_ECPuM0s0qtWhkpQOSTZUg==/109951169164936940.jpg?param=300y300',
    musicSize: 128,
    albumSize: 45,
    tracks: mockJayChouTracks,
  ),
  ArtistProfile(
    id: '11127',
    name: 'Beyond',
    role: '传奇殿堂级摇滚乐队',
    fans: '1240.8万',
    bio: '殿堂级华人摇滚丰碑 · 跨越时代的理想与信念 · 累计传唱逾三十载',
    avatarUrl: 'https://p3.music.126.net/9aCJYVD0JZ0NckqAn3a_3w==/109951165566993818.jpg?param=300y300',
    musicSize: 95,
    albumSize: 22,
    tracks: mockBeyondTracks,
  ),
  ArtistProfile(
    id: '34484084',
    name: '伯远',
    role: '流行歌手 / 唱跳创作人',
    fans: '512.6万',
    bio: '实力流行唱作人 · 舞台全能先锋 · 巡演热度榜 TOP 级',
    avatarUrl: 'https://p3.music.126.net/4BKx-aKdF5nP5y6usQoN8w==/109951167739264488.jpg?param=300y300',
    musicSize: 45,
    albumSize: 8,
    tracks: mockBoYuanTracks,
  ),
  ArtistProfile(
    id: '2116',
    name: '陈奕迅',
    role: '华语乐坛情歌歌神',
    fans: '2980.5万',
    bio: '殿堂级情歌巨匠 · 抚慰无数都市心灵 · 华语音乐传世经典',
    avatarUrl: 'https://p4.music.126.net/jj0EasWfUZpf1LW2SFeN-A==/109951173289562420.jpg?param=300y300',
    musicSize: 310,
    albumSize: 68,
    tracks: const [],
  ),
  ArtistProfile(
    id: '3684',
    name: '林俊杰',
    role: '华语行走的 CD',
    fans: '3120.4万',
    bio: '实力派创作歌王 · 卓越唱功与天籁编曲 · 屡获金曲最佳男歌手',
    avatarUrl: 'https://p4.music.126.net/r6W-zCnV-aduVn_PLZYuYg==/109951168529049969.jpg?param=300y300',
    musicSize: 240,
    albumSize: 52,
    tracks: const [],
  ),
  ArtistProfile(
    id: '9272',
    name: '邓紫棋',
    role: '华语流行先锋创作天后',
    fans: '2540.6万',
    bio: '全能创作型女歌手 · 极具辨识度的铁肺唱腔 · 国际华人音乐标杆',
    avatarUrl: 'https://p4.music.126.net/4egsgJXURoPcBNjj00YQHQ==/109951170045684137.jpg?param=300y300',
    musicSize: 180,
    albumSize: 36,
    tracks: const [],
  ),
  ArtistProfile(
    id: '5781',
    name: '薛之谦',
    role: '流行创作男歌手 / 音乐制作人',
    fans: '2860.1万',
    bio: '高辨识度深情嗓音 · 词曲原创才子 · 华语热播金曲霸榜常客',
    avatarUrl: 'https://p3.music.126.net/PLrMsE0bTG2p1lL6QfKC9g==/109951172414278510.jpg?param=300y300',
    musicSize: 195,
    albumSize: 40,
    tracks: const [],
  ),
  ArtistProfile(
    id: '4292',
    name: '李荣浩',
    role: '全能音乐制作人 / 创作歌手',
    fans: '1980.3万',
    bio: '一人包揽词曲编曲制作 · 独树一帜的都会情歌语境',
    avatarUrl: 'https://p3.music.126.net/YSeeLcOZcHKaL42XcpLyPg==/109951170316912578.jpg?param=300y300',
    musicSize: 150,
    albumSize: 28,
    tracks: const [],
  ),
  ArtistProfile(
    id: '12174059',
    name: '告五人',
    role: '当代新锐潮水摇滚乐团',
    fans: '960.2万',
    bio: '新生代乐团翘楚 · 浪漫迷幻双主唱 · 巡回演唱会场场售罄',
    avatarUrl: 'https://p3.music.126.net/FeO4YANsByG6S1j6nRMFyw==/109951162805384808.jpg?param=300y300',
    musicSize: 76,
    albumSize: 14,
    tracks: const [],
  ),
  ArtistProfile(
    id: '9269',
    name: '孙燕姿',
    role: '华语流行天后',
    fans: '1850.3万',
    bio: '华语钻石女歌手 · 独特的清澈声线 · 青春永恒记忆',
    avatarUrl: 'https://p4.music.126.net/36HG9EBu-LKlKl3BvqdeSg==/109951170514231799.jpg?param=300y300',
    musicSize: 185,
    albumSize: 34,
    tracks: const [],
  ),
  ArtistProfile(
    id: '12138269',
    name: '毛不易',
    role: '故事吟唱者 / 唱作诗人',
    fans: '1680.4万',
    bio: '诗意抚慰人心的温暖烟火气 · 独特的叙事抒情唱腔',
    avatarUrl: 'https://p4.music.126.net/svHK8nEPa8J42tJ1by7jrw==/109951169875194361.jpg?param=300y300',
    musicSize: 110,
    albumSize: 20,
    tracks: const [],
  ),
];

/// 根据歌手名字或 ID 检索歌手档案
ArtistProfile getArtistProfileByName(String nameOrId) {
  final clean = nameOrId.trim().toLowerCase();
  return mockArtistsProfiles.firstWhere(
    (a) => a.name.trim().toLowerCase() == clean || a.id == clean,
    orElse: () => ArtistProfile(
      id: clean,
      name: nameOrId,
      role: '独立音乐人',
      fans: '',
      bio: '暂无更多歌手公开简介',
      avatarUrl: '',
      tracks: const [],
    ),
  );
}

/// 四大榜单真实独立曲库
/// 1. 飙升榜 (HOT - 5 首)
final List<Track> toplistSurgeTracks = [
  mockPresetTracks[5], // 起风了 - 买辣椒也用券 (netease_1330348068)
  mockPresetTracks[1], // 晚风告白 - 伯远 (netease_3373529099)
  Track(
    id: 'netease_1997438791',
    title: '乌梅子酱',
    artist: '李荣浩',
    album: '纵横四海',
    coverUrl: 'https://p1.music.126.net/dvBE3I5IYmDTmZq9SyKoRA==/109951168159576909.jpg?param=300y300',
    duration: const Duration(milliseconds: 257251),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_1842728629',
    title: '如果呢',
    artist: '郑润泽',
    album: '如果呢',
    coverUrl: 'https://p1.music.126.net/-xMsNLpquZTmMZlIztTgHg==/109951165953469081.jpg?param=300y300',
    duration: const Duration(milliseconds: 257532),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_1413863166',
    title: '想去海边',
    artist: '夏日入侵企画',
    album: '想去海边',
    coverUrl: 'https://p1.music.126.net/sLWN-iePq4ESOMPER0IWgQ==/109951164602081973.jpg?param=300y300',
    duration: const Duration(milliseconds: 267032),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 2. 热歌榜 (TOP - 5 首)
final List<Track> toplistHotTracks = [
  mockPresetTracks[2], // 海阔天空 - Beyond
  mockPresetTracks[3], // 夜的第七章 - 周杰伦
  mockJayChouTracks[1], // 晴天 - 周杰伦
  mockBeyondTracks[1], // 光辉岁月 - Beyond
  Track(
    id: 'netease_66842',
    title: '十年',
    artist: '陈奕迅',
    album: '黑·白·灰',
    coverUrl: 'https://p4.music.126.net/wECqsELfPFdVNLpW0QWhmA==/109951171836564936.jpg?param=300y300',
    duration: const Duration(minutes: 3, seconds: 25),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 3. 新歌榜 (NEW - 5 首)
final List<Track> toplistNewTracks = [
  Track(
    id: 'netease_2063864551',
    title: '瞬',
    artist: '郑润泽',
    album: '瞬',
    coverUrl: 'https://p2.music.126.net/rYmW2dKFseH2GYcVk8Lrqw==/109951168737879331.jpg?param=300y300',
    duration: const Duration(milliseconds: 284925),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_1894094482',
    title: '漠河舞厅',
    artist: '柳爽',
    album: '漠河舞厅·2022',
    coverUrl: 'https://p2.music.126.net/m8BMzRWR53lMu2uaMYV2mA==/109951166609630672.jpg?param=300y300',
    duration: const Duration(milliseconds: 304195),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  mockPresetTracks[4], // City of Stars
  mockPresetTracks[1], // 晚风告白 - 伯远
  Track(
    id: 'netease_1430583016',
    title: '海底',
    artist: '一支榴莲',
    album: '海底',
    coverUrl: 'https://p2.music.126.net/YRFYXG6YaJfTyy_mQntS4A==/109951164799337803.jpg?param=300y300',
    duration: const Duration(milliseconds: 256111),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 4. 原创榜 (ORIGIN - 5 首)
final List<Track> toplistOriginTracks = [
  mockPresetTracks[0], // 云水禅心 - 巫娜 (netease_160488)
  Track(
    id: 'netease_26494698',
    title: '米店',
    artist: '张玮玮',
    album: '白银饭店',
    coverUrl: 'https://p1.music.126.net/iFU9kre1x8TFUSG5DXdjHQ==/109951169009640394.jpg?param=300y300',
    duration: const Duration(milliseconds: 336760),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_28053527',
    title: '安和桥',
    artist: '宋冬野',
    album: '安和桥北',
    coverUrl: 'https://p1.music.126.net/NtKikdu386doPBEbj29LLQ==/5788928720312004.jpg?param=300y300',
    duration: const Duration(milliseconds: 266626),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_31445772',
    title: '理想三旬',
    artist: '陈鸿宇',
    album: '浓烟下的诗歌电台',
    coverUrl: 'https://p1.music.126.net/ryk8Gu64rOhlYn0pc2Q8Ww==/109951168090271827.jpg?param=300y300',
    duration: const Duration(milliseconds: 210814),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
  Track(
    id: 'netease_29715551',
    title: '南山南',
    artist: '马頔',
    album: '孤岛',
    coverUrl: 'https://p1.music.126.net/CVJlM5yyYcdTFVn5gXtyOw==/109951172945818860.jpg?param=300y300',
    duration: const Duration(milliseconds: 325079),
    source: 'netease-online',
    audioUrl: null,
    lyrics: const [],
  ),
];

/// 四大榜单汇总聚合字典
final Map<String, List<Track>> toplistTracksMap = {
  '飙升榜': toplistSurgeTracks,
  '热歌榜': toplistHotTracks,
  '新歌榜': toplistNewTracks,
  '原创榜': toplistOriginTracks,
};

/// 获取全部榜单汇总曲库（排重）
List<Track> getAllToplistTracks() {
  final Set<String> ids = {};
  final List<Track> result = [];
  for (final list in toplistTracksMap.values) {
    for (final t in list) {
      if (ids.add(t.id)) {
        result.add(t);
      }
    }
  }
  return result;
}

/// 声音电台专区节目模型
class RadioStation {
  final String id;
  final String title;
  final String sub;
  final String coverUrl;
  final String listeners;
  final Track track;
  final String category;

  const RadioStation({
    required this.id,
    required this.title,
    required this.sub,
    required this.coverUrl,
    required this.listeners,
    required this.track,
    this.category = '助眠白噪音',
  });
}

/// 声音电台 16 大真实高保真节目曲库（全部绑定真实可播网易云纯音乐/助眠雨声/白噪音/古典/夜读伴奏 ID 与对应专辑真封面，严禁混用他人头像）
final List<RadioStation> presetRadioStations = [
  RadioStation(
    id: 'radio-1',
    title: '静谧夜读 · 深夜伴奏钢琴',
    sub: '柔和钢琴伴你卸下一日喧嚣',
    category: '人文夜话',
    coverUrl: 'https://p4.music.126.net/OPlb0XJ1T-GpdzaCGno61w==/109951172490976518.jpg?param=300y300',
    listeners: '24.8万在听',
    track: Track(
      id: 'netease_3332759194',
      title: '轻音乐钢琴｜夜灯',
      artist: '金莉安Gillian',
      album: '轻音乐钢琴 · 夜读时刻',
      coverUrl: 'https://p4.music.126.net/OPlb0XJ1T-GpdzaCGno61w==/109951172490976518.jpg?param=300y300',
      duration: const Duration(milliseconds: 188731),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-2',
    title: '助眠白噪音与纯净雨声',
    sub: '绵绵细雨沉浸式助眠',
    category: '助眠白噪音',
    coverUrl: 'https://p3.music.126.net/7PZxHsL-ejejEOQu_tn9Qw==/109951164795003863.jpg?param=300y300',
    listeners: '68.2万在听',
    track: Track(
      id: 'netease_1430224862',
      title: '雨声（白噪音助眠）',
      artist: '迷幻森林',
      album: '纯雨声 白噪音助眠',
      coverUrl: 'https://p3.music.126.net/7PZxHsL-ejejEOQu_tn9Qw==/109951164795003863.jpg?param=300y300',
      duration: const Duration(milliseconds: 237324),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-3',
    title: '夜色钢琴 · 时光随想',
    sub: '黑白琴键间的温柔独白',
    category: '人文夜话',
    coverUrl: 'https://p4.music.126.net/Ztw9zsVDW6wgpldZagYwjQ==/109951166226235752.jpg?param=300y300',
    listeners: '42.5万在听',
    track: Track(
      id: 'netease_31134621',
      title: '《瞬间的永恒》夜色钢琴曲',
      artist: '赵海洋',
      album: '夜色钢琴曲',
      coverUrl: 'https://p4.music.126.net/Ztw9zsVDW6wgpldZagYwjQ==/109951166226235752.jpg?param=300y300',
      duration: const Duration(milliseconds: 161160),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-4',
    title: '深度专注 · 微电流合成器',
    sub: '静心思考与编码陪伴声场',
    category: '智识播客',
    coverUrl: 'https://p4.music.126.net/rizmBnVKq5hjsvsEXHxJPw==/109951168439654394.jpg?param=300y300',
    listeners: '29.4万在听',
    track: Track(
      id: 'netease_2027138833',
      title: '好成绩',
      artist: '深夜自习',
      album: '提高专注力的音乐',
      coverUrl: 'https://p4.music.126.net/rizmBnVKq5hjsvsEXHxJPw==/109951168439654394.jpg?param=300y300',
      duration: const Duration(milliseconds: 395001),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-5',
    title: '海岸潮汐与海鸥听涛',
    sub: '海风拂岸的自然声景',
    category: '助眠白噪音',
    coverUrl: 'https://p3.music.126.net/1zfg4mAPF6CX3LRghMXIXQ==/109951170447163558.jpg?param=300y300',
    listeners: '51.3万在听',
    track: Track(
      id: 'netease_2671492395',
      title: '海浪、海鸥与你',
      artist: 'AnRain安林',
      album: '海浪、海鸥与你',
      coverUrl: 'https://p3.music.126.net/1zfg4mAPF6CX3LRghMXIXQ==/109951170447163558.jpg?param=300y300',
      duration: const Duration(milliseconds: 194366),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-6',
    title: '冬夜壁炉与林间细雨',
    sub: '温暖柴火与风声白噪音',
    category: '助眠白噪音',
    coverUrl: 'https://p3.music.126.net/_HZslzmMLd5p4FmrEO3lAg==/109951170674943932.jpg?param=300y300',
    listeners: '38.6万在听',
    track: Track(
      id: 'netease_2690037887',
      title: '助眠（壁炉火，雨声，风）',
      artist: '白噪音制造器',
      album: '白噪音（海浪，鸟叫）',
      coverUrl: 'https://p3.music.126.net/_HZslzmMLd5p4FmrEO3lAg==/109951170674943932.jpg?param=300y300',
      duration: const Duration(milliseconds: 181706),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-7',
    title: '爵士咖啡馆 · 慵懒午后',
    sub: '钢琴与摇摆爵士三重奏',
    category: '潮流音乐',
    coverUrl: 'https://p4.music.126.net/fMuJRjSO485kodrkH58P0g==/109951173358155274.jpg?param=300y300',
    listeners: '47.2万在听',
    track: Track(
      id: 'netease_2053169786',
      title: 'jazz is for ordinary people',
      artist: 'Berlioz',
      album: 'jazz is for ordinary people',
      coverUrl: 'https://p4.music.126.net/fMuJRjSO485kodrkH58P0g==/109951173358155274.jpg?param=300y300',
      duration: const Duration(milliseconds: 164000),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-8',
    title: '古典钢琴 · 肖邦夜曲',
    sub: '浪漫主义纯净琴音典藏',
    category: '潮流音乐',
    coverUrl: 'https://p3.music.126.net/CYUE49cUbwMDlgKz5KdrHA==/109951163291890428.jpg?param=300y300',
    listeners: '32.1万在听',
    track: Track(
      id: 'netease_559235539',
      title: 'Nocturne, Op. 9, No. 1',
      artist: 'Frédéric François Chopin / Caio Pagano',
      album: 'Remembrance, Vol. 2',
      coverUrl: 'https://p3.music.126.net/CYUE49cUbwMDlgKz5KdrHA==/109951163291890428.jpg?param=300y300',
      duration: const Duration(milliseconds: 345920),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-9',
    title: '合成器浪潮 · 霓虹幻梦',
    sub: '复古电子声波漫游夜航',
    category: '潮流音乐',
    coverUrl: 'https://p4.music.126.net/ZsSd5RxJYWOv0cx49r4Ncg==/109951170175438806.jpg?param=300y300',
    listeners: '28.9万在听',
    track: Track(
      id: 'netease_2648884205',
      title: '霓虹梦境 合成器浪潮',
      artist: '猴子音悦',
      album: '【合成器浪潮】未来感',
      coverUrl: 'https://p4.music.126.net/ZsSd5RxJYWOv0cx49r4Ncg==/109951170175438806.jpg?param=300y300',
      duration: const Duration(milliseconds: 143454),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-10',
    title: '萤火之夏 · 日系纯音',
    sub: '治愈系温柔旋律与夏季晚风',
    category: '潮流音乐',
    coverUrl: 'https://p4.music.126.net/VM7ZmBeI1B1eZzh7_z73JA==/109951163036196252.jpg?param=300y300',
    listeners: '45.8万在听',
    track: Track(
      id: 'netease_509720124',
      title: '夜、萤火虫和你',
      artist: 'AniFace',
      album: '夜、萤火虫和你',
      coverUrl: 'https://p4.music.126.net/VM7ZmBeI1B1eZzh7_z73JA==/109951163036196252.jpg?param=300y300',
      duration: const Duration(milliseconds: 188943),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-11',
    title: '东方禅韵 · 古琴静心',
    sub: '自然山水清音与静心雅集',
    category: '人文夜话',
    coverUrl: 'https://p3.music.126.net/r2IvpYtjKXxxotF_5OQaUw==/109951169174564836.jpg?param=300y300',
    listeners: '56.4万在听',
    track: Track(
      id: 'netease_2109978871',
      title: '大自然之声 古琴禅意静心曲',
      artist: '秋琴紫若',
      album: '古琴静心疗愈集',
      coverUrl: 'https://p3.music.126.net/r2IvpYtjKXxxotF_5OQaUw==/109951169174564836.jpg?param=300y300',
      duration: const Duration(milliseconds: 212571),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-12',
    title: '净慈冥想 · Alpha 脑波',
    sub: '颂钵与深层放松正念音乐',
    category: '助眠白噪音',
    coverUrl: 'https://p4.music.126.net/PkCbeaj12LDw8OEcaiaS_g==/109951170027336700.jpg?param=300y300',
    listeners: '37.9万在听',
    track: Track(
      id: 'netease_2634637412',
      title: '白噪音(净慈寺催眠曲)',
      artist: 'dylanf',
      album: '白噪音 雨声 灵修冥想 催眠曲',
      coverUrl: 'https://p4.music.126.net/PkCbeaj12LDw8OEcaiaS_g==/109951170027336700.jpg?param=300y300',
      duration: const Duration(milliseconds: 156361),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-13',
    title: '书房午后 · 原声指弹吉他',
    sub: '细腻钢弦拨动时光纹理',
    category: '潮流音乐',
    coverUrl: 'https://p4.music.126.net/Q7Bz71H_LFwG_c9vgg6XJQ==/109951174117775594.jpg?param=300y300',
    listeners: '33.2万在听',
    track: Track(
      id: 'netease_3459766239',
      title: '书房静心音乐 温柔指弹吉他',
      artist: '纯音世界',
      album: '书房读书轻音乐',
      coverUrl: 'https://p4.music.126.net/Q7Bz71H_LFwG_c9vgg6XJQ==/109951174117775594.jpg?param=300y300',
      duration: const Duration(milliseconds: 174013),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-14',
    title: '书案沉思 · 极简环境音',
    sub: '提升专注力与阅读陪伴音景',
    category: '智识播客',
    coverUrl: 'https://p3.music.126.net/mOFY6vzEW0mC2Bvvua8yyQ==/109951164731117077.jpg?param=300y300',
    listeners: '21.5万在听',
    track: Track(
      id: 'netease_1425229340',
      title: '环境音乐',
      artist: 'RW 简单的背景音乐',
      album: '学习背景音乐',
      coverUrl: 'https://p3.music.126.net/mOFY6vzEW0mC2Bvvua8yyQ==/109951164731117077.jpg?param=300y300',
      duration: const Duration(milliseconds: 391445),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-15',
    title: '夜的钢琴曲 · 内省微光',
    sub: '写给忙碌一天后的自己',
    category: '人文夜话',
    coverUrl: 'https://p3.music.126.net/BUGjlj2O8qY0mmHmVuer6Q==/109951168892676402.jpg?param=300y300',
    listeners: '41.0万在听',
    track: Track(
      id: 'netease_149285',
      title: '夜的钢琴曲一',
      artist: '石进',
      album: '夜的钢琴曲 Demo集',
      coverUrl: 'https://p3.music.126.net/BUGjlj2O8qY0mmHmVuer6Q==/109951168892676402.jpg?param=300y300',
      duration: const Duration(milliseconds: 89974),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
  RadioStation(
    id: 'radio-16',
    title: '萨蒂微风 · 冥想前奏曲',
    sub: '跨越百年的极简古典美感',
    category: '助眠白噪音',
    coverUrl: 'https://p4.music.126.net/xsgNlcCOjecDi5e8MB6l4g==/713583046433553.jpg?param=300y300',
    listeners: '26.7万在听',
    track: Track(
      id: 'netease_5299097',
      title: 'Gymnopedies 1',
      artist: 'Aldo Ciccolini',
      album: 'Best of Satie',
      coverUrl: 'https://p4.music.126.net/xsgNlcCOjecDi5e8MB6l4g==/713583046433553.jpg?param=300y300',
      duration: const Duration(milliseconds: 181626),
      source: 'netease-online',
      audioUrl: null,
      lyrics: const [],
    ),
  ),
];

/// 歌单广场结构化歌单模型
class SquarePlaylist {
  final String id;
  final String title;
  final String desc;
  final String tag;
  final String coverUrl;
  final String playCount;
  final List<Track> tracks;
  final int trackCount;

  const SquarePlaylist({
    required this.id,
    required this.title,
    required this.desc,
    required this.tag,
    required this.coverUrl,
    required this.playCount,
    required this.tracks,
    this.trackCount = 0,
  });
}

/// 歌单广场预设歌单库（已全面迁移至 OnlineMusicService.fetchTopPlaylists 全网真实动态实时流）
@Deprecated('已全面迁移至 OnlineMusicService.fetchTopPlaylists 真实全网动态流')
final List<SquarePlaylist> mockSquarePlaylists = const [];

List<SquarePlaylist> getPlaylistsByTag(String tag) {
  if (tag == '精选推荐') {
    return mockSquarePlaylists;
  }
  return mockSquarePlaylists.where((p) => p.tag == tag).toList();
}



/// 获取全局所有已知音乐曲目（去重，并剥离独立电台助眠白噪音池）
List<Track> getAllKnownTracks() {
  final map = <String, Track>{};
  for (final t in mockPresetTracks) {
    map[t.id] = t;
  }
  for (final list in toplistTracksMap.values) {
    for (final t in list) {
      map[t.id] = t;
    }
  }
  for (final a in mockArtistsProfiles) {
    for (final t in a.tracks) {
      map[t.id] = t;
    }
  }
  return map.values.toList();
}

/// 全局已知曲库寻轨辅助函数 (仅在真实曲目库中查找，杜绝Mock假歌兜底)
Track? findKnownTrackById(String id) {
  final targetId = (id == 'track-1') ? 'netease_160488' : id;
  for (final t in getAllKnownTracks()) {
    if (t.id == targetId) return t;
  }
  return null;
}
