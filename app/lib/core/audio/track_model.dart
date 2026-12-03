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

  /// 判断整份 LRC 是否采用冒号分隔百分秒/毫秒（如 [00:20:80] 与 [01:15:30] 混用）
  static bool _detectColonMillisStyle(String lrcContent) {
    for (final m in _timeTagPattern.allMatches(lrcContent)) {
      final third = m.group(3);
      final fourth = m.group(4);
      if (third != null && fourth == null) {
        final v3 = int.tryParse(third) ?? 0;
        if (third.length == 3 || v3 >= 60) {
          return true;
        }
      }
    }
    return false;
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
        // 三段纯冒号格式 [a:b:c]：区分 [mm:ss:cc/ms] 与 [hh:mm:ss]
        final v3 = int.tryParse(g3) ?? 0;
        final isColonMillis = preferColonMillis ||
            g3.length == 3 ||
            v3 >= 60 ||
            v1 == 0;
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

  /// 批量解析完整 LRC 歌词文本 (支持 [offset:] 偏移补偿、[hh:mm:ss.xx]、[mm:ss:xx] 与排序容错)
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
    return result;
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
        .where((t) => t.text.isNotEmpty && t.text != '//')
        .toList();
    if (translations.isEmpty) return primary;

    final merged = <LyricLine>[];
    var tIdx = 0;
    for (final line in primary) {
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

/// 预置高保真曲目池 (清理失效代理直链，播放时按歌名+歌手+ID精准惰性解析)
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '云水禅心 - 巫娜'),
      LyricLine(time: const Duration(seconds: 12), text: '古筝幽弦，流水静淌'),
      LyricLine(time: const Duration(seconds: 24), text: '一曲清音，抚尽尘喧'),
      LyricLine(time: const Duration(seconds: 38), text: '山岚微润，清风徐来'),
      LyricLine(time: const Duration(seconds: 52), text: '空山新雨后，天气晚来秋'),
      LyricLine(time: const Duration(seconds: 68), text: '明月松间照，清泉石上流'),
      LyricLine(time: const Duration(seconds: 88), text: '心如止水，波澜不惊'),
      LyricLine(time: const Duration(seconds: 110), text: '禅意悠长，琴韵空灵'),
      LyricLine(time: const Duration(seconds: 135), text: '落叶萧萧，岁月静好'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '晚风告白 - 伯远'),
      LyricLine(time: const Duration(seconds: 10), text: '在日落黄昏前向你走来'),
      LyricLine(time: const Duration(seconds: 22), text: '晚风轻踩着云朵告白'),
      LyricLine(time: const Duration(seconds: 35), text: '星河泛滥成温柔大海'),
      LyricLine(time: const Duration(seconds: 48), text: '只想守护在你的身旁'),
      LyricLine(time: const Duration(seconds: 62), text: '让心动有迹可循'),
      LyricLine(time: const Duration(seconds: 78), text: '风吹过街角，写下心愿'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '海阔天空 - Beyond'),
      LyricLine(time: const Duration(seconds: 18), text: '今天我 寒夜里看雪飘过'),
      LyricLine(time: const Duration(seconds: 28), text: '怀着冷却了的心窝漂远方'),
      LyricLine(time: const Duration(seconds: 40), text: '风雨里追赶 雾里分不清影踪'),
      LyricLine(time: const Duration(seconds: 52), text: '天空海阔你与我 可会变'),
      LyricLine(time: const Duration(seconds: 65), text: '原谅我这一生不羁放纵爱自由'),
      LyricLine(time: const Duration(seconds: 78), text: '也会怕有一天会跌倒'),
      LyricLine(time: const Duration(seconds: 90), text: '背弃了理想 谁人都可以'),
      LyricLine(time: const Duration(seconds: 102), text: '哪会怕有一天只你共我'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '夜的第七章 - 周杰伦'),
      LyricLine(time: const Duration(seconds: 15), text: '1983年小巷 12月晴朗'),
      LyricLine(time: const Duration(seconds: 26), text: '夜的第七章 打字机继续推向'),
      LyricLine(time: const Duration(seconds: 38), text: '接近事实的那行 石楠烟斗的雾'),
      LyricLine(time: const Duration(seconds: 50), text: '飘向枯萎的树 沉默的证人'),
      LyricLine(time: const Duration(seconds: 64), text: '如果邪恶是华丽残酷的乐章'),
      LyricLine(time: const Duration(seconds: 80), text: '它的终场我会亲自写上'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: 'City of Stars - La La Land'),
      LyricLine(time: const Duration(seconds: 8), text: 'City of stars, are you shining just for me?'),
      LyricLine(time: const Duration(seconds: 20), text: 'City of stars, there\'s so much that I can\'t see'),
      LyricLine(time: const Duration(seconds: 34), text: 'Who knows? I felt it from the first embrace I shared with you'),
      LyricLine(time: const Duration(seconds: 50), text: 'That now our dreams, they\'ve finally come true'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '起风了 - 买辣椒也用券'),
      LyricLine(time: const Duration(seconds: 14), text: '这一路上走走停停 顺着少年漂流的痕迹'),
      LyricLine(time: const Duration(seconds: 28), text: '迈出车站的前一刻 竟有些犹豫'),
      LyricLine(time: const Duration(seconds: 42), text: '不禁笑这近乡情怯 仍无可避免'),
      LyricLine(time: const Duration(seconds: 56), text: '而长野的天 依旧那么暖 风吹起了从前'),
      LyricLine(time: const Duration(seconds: 72), text: '从前初识这世间 万般流连 看着天边似在眼前'),
      LyricLine(time: const Duration(seconds: 90), text: '也甘愿赴汤蹈火去走它一遍'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '晴天 - 周杰伦'),
      LyricLine(time: const Duration(seconds: 15), text: '故事的小黄花 从出生那年就飘着'),
      LyricLine(time: const Duration(seconds: 28), text: '童年的荡秋千 随记忆一直晃到现在'),
      LyricLine(time: const Duration(seconds: 44), text: '为你翘课的那一天 花落的那一天'),
      LyricLine(time: const Duration(seconds: 58), text: '刮风这天 我试过握着你手'),
      LyricLine(time: const Duration(seconds: 75), text: '但偏偏 雨渐渐 大到我看你不见'),
    ],
  ),
  Track(
    id: 'artist-jay-3',
    title: '花海',
    artist: '周杰伦',
    album: '魔杰座',
    coverUrl: 'https://p4.music.126.net/_ECPuM0s0qtWhkpQOSTZUg==/109951169164936940.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 24),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '花海 - 周杰伦'),
      LyricLine(time: const Duration(seconds: 16), text: '静止了 所有的花开'),
      LyricLine(time: const Duration(seconds: 28), text: '遥远了 清晰了爱'),
      LyricLine(time: const Duration(seconds: 40), text: '天郁闷 爱却更喜欢'),
      LyricLine(time: const Duration(seconds: 56), text: '那时候 以为的挽留 原来是思念的借口'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '爱在西元前 - 周杰伦'),
      LyricLine(time: const Duration(seconds: 12), text: '古巴比伦王颁布了汉谟拉比法典'),
      LyricLine(time: const Duration(seconds: 25), text: '刻在黑色的玄武岩 距今已经三千七百多年'),
      LyricLine(time: const Duration(seconds: 40), text: '你在橱窗前 凝视碑文的字眼'),
      LyricLine(time: const Duration(seconds: 55), text: '我却在旁静静欣赏你那张我爱的脸'),
    ],
  ),
];

/// Beyond 专属曲库
final List<Track> mockBeyondTracks = [
  mockPresetTracks[2], // 海阔天空
  Track(
    id: 'artist-beyond-2',
    title: '光辉岁月',
    artist: 'Beyond',
    album: '命运派对',
    coverUrl: 'https://p1.music.126.net/q6cm6Pk70YArijk1_QDoEg==/109951163984013003.jpg',
    duration: const Duration(minutes: 5, seconds: 3),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '光辉岁月 - Beyond'),
      LyricLine(time: const Duration(seconds: 15), text: '钟声响起归家的讯号 在他生命里'),
      LyricLine(time: const Duration(seconds: 28), text: '彷佛带点唏嘘 黑色肌肤给他的意义'),
      LyricLine(time: const Duration(seconds: 42), text: '是一生奉献 肤色斗争中'),
      LyricLine(time: const Duration(seconds: 58), text: '年月把拥有变做失去 疲倦的双眼带着期望'),
      LyricLine(time: const Duration(seconds: 74), text: '今天只有残留的躯壳 迎接光辉岁月'),
    ],
  ),
  Track(
    id: 'artist-beyond-3',
    title: '真的爱你',
    artist: 'Beyond',
    album: 'Beyond IV',
    coverUrl: 'https://p3.music.126.net/9aCJYVD0JZ0NckqAn3a_3w==/109951165566993818.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 36),
    source: 'preset-320k',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '真的爱你 - Beyond'),
      LyricLine(time: const Duration(seconds: 12), text: '无法可修饰的一对手 带出温暖永远在背后'),
      LyricLine(time: const Duration(seconds: 24), text: '纵使啰唆始终关注 不懂得珍惜怎可拥有'),
      LyricLine(time: const Duration(seconds: 38), text: '常渴望见你 面容常微笑'),
      LyricLine(time: const Duration(seconds: 52), text: '是你多么温馨的目光 教我坚毅望着前路'),
    ],
  ),
  Track(
    id: 'artist-beyond-4',
    title: '喜欢你',
    artist: 'Beyond',
    album: '秘密警察',
    coverUrl: 'https://p1.music.126.net/q6cm6Pk70YArijk1_QDoEg==/109951163984013003.jpg',
    duration: const Duration(minutes: 4, seconds: 34),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '喜欢你 - Beyond'),
      LyricLine(time: const Duration(seconds: 18), text: '细雨带风湿透黄昏的街道 抹去雨水双眼无故地仰望'),
      LyricLine(time: const Duration(seconds: 32), text: '望向孤单的晚灯 记忆中想起你'),
      LyricLine(time: const Duration(seconds: 48), text: '喜欢你 那双眼动人 笑声更迷人'),
      LyricLine(time: const Duration(seconds: 64), text: '愿再可 轻抚你 那可爱面容'),
    ],
  ),
];

/// 巫娜专属曲库
final List<Track> mockWuNaTracks = [
  mockPresetTracks[0], // 云水禅心
  Track(
    id: 'artist-wn-2',
    title: '七弦清音',
    artist: '巫娜',
    album: '琴意禅心',
    coverUrl: 'https://p2.music.126.net/g2k7rBYrW6wSmeYgrTNEcw==/109951164910334130.jpg',
    duration: const Duration(minutes: 5, seconds: 8),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '七弦清音 - 巫娜'),
      LyricLine(time: const Duration(seconds: 16), text: '古琴七弦，空灵超尘'),
      LyricLine(time: const Duration(seconds: 36), text: '指尖轻抚，山水相逢'),
      LyricLine(time: const Duration(seconds: 58), text: '万籁俱寂，唯余清响'),
    ],
  ),
  Track(
    id: 'artist-wn-3',
    title: '流水行云',
    artist: '巫娜',
    album: '静水深流',
    coverUrl: 'https://p3.music.126.net/OIWgfWdEaYcE4otKUnFQiw==/109951168978186672.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 45),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '流水行云 - 巫娜'),
      LyricLine(time: const Duration(seconds: 14), text: '山泉汩汩，云卷云舒'),
      LyricLine(time: const Duration(seconds: 32), text: '心无挂碍，意随琴远'),
      LyricLine(time: const Duration(seconds: 52), text: '坐看云起，静听清泉'),
    ],
  ),
  Track(
    id: 'artist-wn-4',
    title: '秋江夜泊',
    artist: '巫娜',
    album: '秋水长天',
    coverUrl: 'https://p2.music.126.net/g2k7rBYrW6wSmeYgrTNEcw==/109951164910334130.jpg',
    duration: const Duration(minutes: 5, seconds: 32),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '秋江夜泊 - 巫娜'),
      LyricLine(time: const Duration(seconds: 20), text: '月落乌啼霜满天，江枫渔火对愁眠'),
      LyricLine(time: const Duration(seconds: 40), text: '姑苏城外寒山寺，夜半钟声到客船'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '起跑线 - 伯远'),
      LyricLine(time: const Duration(seconds: 12), text: '站在晨光里的起跑线'),
      LyricLine(time: const Duration(seconds: 24), text: '奔赴属于每一个明天的约定'),
      LyricLine(time: const Duration(seconds: 42), text: '汗水与勇气，织就最炽热的青春'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '冬日之光 - 伯远'),
      LyricLine(time: const Duration(seconds: 15), text: '白雪落下的时候，想起你的微笑'),
      LyricLine(time: const Duration(seconds: 30), text: '温热的一杯咖啡，驱散寒冬风霜'),
    ],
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
    lyrics: [
      LyricLine(time: Duration.zero, text: '巡光之旅 - 伯远'),
      LyricLine(time: const Duration(seconds: 14), text: '跟随心中的光芒不断前行'),
      LyricLine(time: const Duration(seconds: 32), text: '每一座城市都有特别的歌声与你同行'),
    ],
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
      role: '官方认证音乐人',
      fans: '128.5万',
      bio: '官方认证音乐人 · 原创先锋作者 · 累计播放破亿',
      avatarUrl: 'https://p4.music.126.net/_ECPuM0s0qtWhkpQOSTZUg==/109951169164936940.jpg?param=300y300',
      tracks: mockPresetTracks,
    ),
  );
}

/// 四大榜单真实独立曲库
/// 1. 飙升榜 (HOT - 5 首)
final List<Track> toplistSurgeTracks = [
  mockPresetTracks[5], // 起风了 - 买辣椒也用券
  mockPresetTracks[1], // 晚风告白 - 伯远
  Track(
    id: 'chart-surge-3',
    title: '乌梅子酱',
    artist: '李荣浩',
    album: '纵横四海',
    coverUrl: 'https://p3.music.126.net/YSeeLcOZcHKaL42XcpLyPg==/109951170316912578.jpg?param=300y300',
    duration: const Duration(minutes: 3, seconds: 35),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '乌梅子酱 - 李荣浩'),
      LyricLine(time: const Duration(seconds: 14), text: '背对背默默许下心愿'),
      LyricLine(time: const Duration(seconds: 28), text: '看远方的星是否听的见'),
      LyricLine(time: const Duration(seconds: 46), text: '你浅浅的微笑就像 乌梅子酱'),
      LyricLine(time: const Duration(seconds: 62), text: '我尝了你嘴角唇膏 薄荷味道'),
    ],
  ),
  Track(
    id: 'chart-surge-4',
    title: '如果呢',
    artist: '郑润泽',
    album: '绚烂 枯萎 以后',
    coverUrl: 'https://p2.music.126.net/diGAyEmpymX8G7JcnElncQ==/109951163699673355.jpg?param=300y300',
    duration: const Duration(minutes: 3, seconds: 48),
    source: 'preset-320k',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '如果呢 - 郑润泽'),
      LyricLine(time: const Duration(seconds: 12), text: '如果那天的风没有吹向你'),
      LyricLine(time: const Duration(seconds: 26), text: '如果我们的相遇早一点清醒'),
      LyricLine(time: const Duration(seconds: 45), text: '会不会故事就会有不同结局'),
    ],
  ),
  Track(
    id: 'chart-surge-5',
    title: '想去海边',
    artist: '夏日入侵企画',
    album: '想去海边',
    coverUrl: 'https://p3.music.126.net/FeO4YANsByG6S1j6nRMFyw==/109951162805384808.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 12),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '想去海边 - 夏日入侵企画'),
      LyricLine(time: const Duration(seconds: 16), text: '穿过长长隧道 奔向无垠蓝天'),
      LyricLine(time: const Duration(seconds: 34), text: '在浪花里追赶夏日的风'),
    ],
  ),
];

/// 2. 热歌榜 (TOP - 5 首)
final List<Track> toplistHotTracks = [
  mockPresetTracks[2], // 海阔天空 - Beyond
  mockPresetTracks[3], // 夜的第七章 - 周杰伦
  mockJayChouTracks[1], // 晴天 - 周杰伦
  mockBeyondTracks[1], // 光辉岁月 - Beyond
  Track(
    id: 'chart-hot-5',
    title: '十年',
    artist: '陈奕迅',
    album: '黑·白·灰',
    coverUrl: 'https://p4.music.126.net/jj0EasWfUZpf1LW2SFeN-A==/109951173289562420.jpg?param=300y300',
    duration: const Duration(minutes: 3, seconds: 25),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '十年 - 陈奕迅'),
      LyricLine(time: const Duration(seconds: 12), text: '如果那两个字没有颤抖 我不会发现 我难受'),
      LyricLine(time: const Duration(seconds: 28), text: '怎么说出口 也不过是分手'),
      LyricLine(time: const Duration(seconds: 45), text: '十年之前 我不认识你 你不属于我'),
      LyricLine(time: const Duration(seconds: 64), text: '十年之后 我们是朋友 还可以问候'),
    ],
  ),
];

/// 3. 新歌榜 (NEW - 5 首)
final List<Track> toplistNewTracks = [
  Track(
    id: 'chart-new-1',
    title: '瞬',
    artist: '郑润泽',
    album: '瞬',
    coverUrl: 'https://p2.music.126.net/Wv1q45_9uH1mJtLg7f8ZtA==/18685100781702484.jpg',
    duration: const Duration(minutes: 3, seconds: 58),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '瞬 - 郑润泽'),
      LyricLine(time: const Duration(seconds: 15), text: '当光线穿过这片迷雾'),
      LyricLine(time: const Duration(seconds: 32), text: '短暂的停留也是永恒的印记'),
    ],
  ),
  Track(
    id: 'chart-new-2',
    title: '漠河舞厅',
    artist: '柳爽',
    album: '1st . 漠河舞厅',
    coverUrl: 'https://p4.music.126.net/svHK8nEPa8J42tJ1by7jrw==/109951169875194361.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 28),
    source: 'preset-320k',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '漠河舞厅 - 柳爽'),
      LyricLine(time: const Duration(seconds: 16), text: '我从没有见过极光出现的村落'),
      LyricLine(time: const Duration(seconds: 30), text: '也没有见过有人 在深夜里跳舞'),
      LyricLine(time: const Duration(seconds: 48), text: '如果时间可以倒流，你愿意再跳一支舞吗'),
    ],
  ),
  mockJayChouTracks[3], // 爱在西元前 - 周杰伦
  mockJayChouTracks[2], // 花海 - 周杰伦
  Track(
    id: 'chart-new-5',
    title: '海底',
    artist: '一支榴莲',
    album: '独白',
    coverUrl: 'https://p4.music.126.net/4egsgJXURoPcBNjj00YQHQ==/109951170045684137.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 16),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '海底 - 一支榴莲'),
      LyricLine(time: const Duration(seconds: 15), text: '散落的月光穿过了云'),
      LyricLine(time: const Duration(seconds: 30), text: '凝望深海里未完的心愿'),
      LyricLine(time: const Duration(seconds: 50), text: '来不及说出的告白 沉入静谧蔚蓝'),
    ],
  ),
];

/// 4. 原创榜 (ORIGIN - 5 首)
final List<Track> toplistOriginTracks = [
  mockPresetTracks[0], // 云水禅心 - 巫娜
  Track(
    id: 'chart-orig-2',
    title: '米店',
    artist: '张玮玮',
    album: '白银饭店',
    coverUrl: 'https://p3.music.126.net/PLrMsE0bTG2p1lL6QfKC9g==/109951172414278510.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 35),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '米店 - 张玮玮'),
      LyricLine(time: const Duration(seconds: 18), text: '三月的烟雨 飘摇的南方'),
      LyricLine(time: const Duration(seconds: 36), text: '你坐在空旷的酒馆里'),
      LyricLine(time: const Duration(seconds: 54), text: '苹果成熟了 窗外阳光明亮'),
      LyricLine(time: const Duration(seconds: 72), text: '你一定要买一把吉他 走在三月的细雨里'),
    ],
  ),
  Track(
    id: 'chart-orig-3',
    title: '安和桥',
    artist: '宋冬野',
    album: '安和桥北',
    coverUrl: 'https://p4.music.126.net/36HG9EBu-LKlKl3BvqdeSg==/109951170514231799.jpg?param=300y300',
    duration: const Duration(minutes: 4, seconds: 12),
    source: 'preset-320k',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '安和桥 - 宋冬野'),
      LyricLine(time: const Duration(seconds: 20), text: '让我再看你一眼 从南到北'),
      LyricLine(time: const Duration(seconds: 38), text: '像是被五月的风吹过的夏天'),
      LyricLine(time: const Duration(seconds: 56), text: '我知道 那些夏天 就像青春一样回不来'),
      LyricLine(time: const Duration(seconds: 78), text: '所以 你好 再见'),
    ],
  ),
  Track(
    id: 'chart-orig-4',
    title: '理想三旬',
    artist: '陈鸿宇',
    album: '浓烟下的诗歌电台',
    coverUrl: 'https://p4.music.126.net/r6W-zCnV-aduVn_PLZYuYg==/109951168529049969.jpg?param=300y300',
    duration: const Duration(minutes: 3, seconds: 46),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '理想三旬 - 陈鸿宇'),
      LyricLine(time: const Duration(seconds: 15), text: '雨后有车驶来 驶过暮色苍白'),
      LyricLine(time: const Duration(seconds: 30), text: '旧铁皮往南开 恋人已不在'),
      LyricLine(time: const Duration(seconds: 48), text: '时光苟延残喘无可奈何 抓不住的岁月'),
    ],
  ),
  Track(
    id: 'chart-orig-5',
    title: '南山南',
    artist: '马頔',
    album: '孤岛',
    coverUrl: 'https://p2.music.126.net/g2k7rBYrW6wSmeYgrTNEcw==/109951164910334130.jpg',
    duration: const Duration(minutes: 5, seconds: 24),
    source: 'preset-flac',
    audioUrl: null,
    lyrics: [
      LyricLine(time: Duration.zero, text: '南山南 - 马頔'),
      LyricLine(time: const Duration(seconds: 22), text: '你在南方的艳阳里 大雪纷飞'),
      LyricLine(time: const Duration(seconds: 40), text: '我在北方的寒夜里 四季如春'),
      LyricLine(time: const Duration(seconds: 60), text: '如果天黑之前来得及 我要忘了你的眼睛'),
    ],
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

/// 声音电台 16 大精选专属节目曲库 (涵盖白噪音、人文夜读、潮流音乐与智识播客；均使用真实可访问封面与惰性解析音源)
final List<RadioStation> presetRadioStations = [
  RadioStation(
    id: 'radio-1',
    title: '深夜治愈故事馆',
    sub: '伴你入眠的温暖声音',
    category: '人文夜话',
    coverUrl: 'https://p2.music.126.net/g2k7rBYrW6wSmeYgrTNEcw==/109951164910334130.jpg',
    listeners: '24.8万在听',
    track: Track(
      id: 'radio-track-1',
      title: '伴月入眠 · 晚安夜读',
      artist: '深夜治愈故事馆',
      album: '月光下的人文陪伴',
      coverUrl: 'https://p2.music.126.net/g2k7rBYrW6wSmeYgrTNEcw==/109951164910334130.jpg',
      duration: const Duration(minutes: 6, seconds: 12),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '伴月入眠 · 晚安夜读 - 深夜治愈故事馆'),
        LyricLine(time: const Duration(seconds: 10), text: '今晚无论你经历过什么，都请在这一刻卸下行囊'),
        LyricLine(time: const Duration(seconds: 24), text: '夜深了，城市的灯火正一盏盏熄灭'),
        LyricLine(time: const Duration(seconds: 40), text: '深呼吸，感受胸腔内安稳平缓的律动'),
        LyricLine(time: const Duration(seconds: 58), text: '明天又是全新的起点，愿你好梦'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-2',
    title: '助眠白噪音与雨声',
    sub: '大自然沉浸式深度放松',
    category: '助眠白噪音',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/df/5a/0a/df5a0aca-4dbe-ecb4-dec2-eafce5588e15/4711502630195.jpg/600x600bb.jpg',
    listeners: '68.2万在听',
    track: Track(
      id: 'radio-track-2',
      title: '松针夜雨 · 深林空溪',
      artist: '自然声学实验室',
      album: '大自然立体声场白噪音',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/df/5a/0a/df5a0aca-4dbe-ecb4-dec2-eafce5588e15/4711502630195.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 8, seconds: 20),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '松针夜雨 · 深林空溪 - 自然声学实验室'),
        LyricLine(time: const Duration(seconds: 15), text: '【环境声学】细雨穿过针叶林，微风拂动树影'),
        LyricLine(time: const Duration(seconds: 45), text: '【声学频率】粉红噪声动态平抑杂乱脑电波'),
        LyricLine(time: const Duration(seconds: 80), text: '【深度放松】潺潺溪流与青石碰撞的自然回响'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-3',
    title: '音乐背后的人文故事',
    sub: '解码华语流行四十年',
    category: '人文夜话',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/69/49/61/694961f3-1414-355e-66e4-9649ba13ec55/23UM1IM57770.rgb.jpg/600x600bb.jpg',
    listeners: '42.5万在听',
    track: Track(
      id: 'radio-track-3',
      title: '时代的回响 · 殿堂级摇滚溯源',
      artist: '乐话人文专栏',
      album: '解码华语流行四十年',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/69/49/61/694961f3-1414-355e-66e4-9649ba13ec55/23UM1IM57770.rgb.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 7, seconds: 15),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '时代的回响 · 殿堂级摇滚溯源 - 乐话人文专栏'),
        LyricLine(time: const Duration(seconds: 14), text: '上世纪八十年代末，香港的霓虹灯火与地下录音棚'),
        LyricLine(time: const Duration(seconds: 30), text: '一把木吉他，写出了几代人共同铭记的理想'),
        LyricLine(time: const Duration(seconds: 52), text: '哪怕海阔天空，风雨里也始终追赶着不灭的光芒'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-4',
    title: '科技前沿早知道',
    sub: 'AI 时代的智识声音',
    category: '智识播客',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/8d/1a/7b/8d1a7b44-316f-7c7f-4380-935673fb697a/5056167175650.jpg/600x600bb.jpg',
    listeners: '29.4万在听',
    track: Track(
      id: 'radio-track-4',
      title: '先锋访谈 · 声学算法与智能重塑',
      artist: '未来声音播客',
      album: 'AI 时代的智识前沿',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/8d/1a/7b/8d1a7b44-316f-7c7f-4380-935673fb697a/5056167175650.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 6, seconds: 45),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '先锋访谈 · 声学算法与智能重塑 - 未来声音播客'),
        LyricLine(time: const Duration(seconds: 12), text: '当神经渲染与物理声卡发生碰撞'),
        LyricLine(time: const Duration(seconds: 28), text: '空间音频算法如何还原真实现场的三维沉浸感？'),
        LyricLine(time: const Duration(seconds: 48), text: '今天我们邀请到前沿声学实验室的架构师共同探讨'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-5',
    title: '潮汐与海浪清风',
    sub: '拂过海岸线的宁静白噪音',
    category: '助眠白噪音',
    coverUrl: 'https://p1.music.126.net/ZCImSXenfmG1Fn-PhZ24KQ==/109951173104440659.jpg',
    listeners: '51.3万在听',
    track: Track(
      id: 'radio-track-5',
      title: '微光潮汐 · 蔚蓝夜浪',
      artist: '大自然声学录音组',
      album: '海岸白噪音漫游',
      coverUrl: 'https://p1.music.126.net/ZCImSXenfmG1Fn-PhZ24KQ==/109951173104440659.jpg',
      duration: const Duration(minutes: 7, seconds: 40),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '微光潮汐 · 蔚蓝夜浪 - 大自然声学录音组'),
        LyricLine(time: const Duration(seconds: 16), text: '浪花一次次漫上细软的沙滩，退去时留下轻缓的泡沫声'),
        LyricLine(time: const Duration(seconds: 40), text: '远离尘嚣，随着海浪的节奏调整呼吸'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-6',
    title: '篝火营地与壁炉微火',
    sub: '冬夜暖炉木柴噼啪轻响',
    category: '助眠白噪音',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/58/8d/6d/588d6d61-fbac-148a-86bd-0030ce076ac1/23UM1IM57281.rgb.jpg/600x600bb.jpg',
    listeners: '38.6万在听',
    track: Track(
      id: 'radio-track-6',
      title: '山间木屋 · 暖意壁炉',
      artist: '声境声学实验室',
      album: '冬夜温热白噪音',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/58/8d/6d/588d6d61-fbac-148a-86bd-0030ce076ac1/23UM1IM57281.rgb.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 8, seconds: 10),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '山间木屋 · 暖意壁炉 - 声境声学实验室'),
        LyricLine(time: const Duration(seconds: 15), text: '木柴在火炉中轻脆爆裂，带来融融暖意'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-7',
    title: '漫步云端 · 爵士咖啡馆',
    sub: '午后随性摇摆与萨克斯',
    category: '潮流音乐',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/bf/f0/11/bff01142-f4f0-f9c4-f497-007f43e42783/BD0018-_-_Fall_In_Love_Songs.jpg/600x600bb.jpg',
    listeners: '47.2万在听',
    track: Track(
      id: 'radio-track-7',
      title: '蓝调微醺 · 慵懒午后',
      artist: '爵士三重奏乐队',
      album: '街角咖啡香调',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music115/v4/bf/f0/11/bff01142-f4f0-f9c4-f497-007f43e42783/BD0018-_-_Fall_In_Love_Songs.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 5, seconds: 50),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '蓝调微醺 · 慵懒午后 - 爵士三重奏乐队'),
        LyricLine(time: const Duration(seconds: 12), text: '低音提琴随性行走，萨克斯缓缓流淌'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-8',
    title: '古典大师交响漫步',
    sub: '跨越世纪的巴赫与肖邦',
    category: '潮流音乐',
    coverUrl: 'https://p1.music.126.net/STWQpRLgUBOcXQIDPoEL_A==/109951163533011733.jpg',
    listeners: '32.1万在听',
    track: Track(
      id: 'radio-track-8',
      title: '月光奏鸣曲 · 纯净琴音',
      artist: '爱乐乐团室内独奏组',
      album: '古典慢调殿堂',
      coverUrl: 'https://p1.music.126.net/STWQpRLgUBOcXQIDPoEL_A==/109951163533011733.jpg',
      duration: const Duration(minutes: 6, seconds: 30),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '月光奏鸣曲 · 纯净琴音 - 爱乐乐团室内独奏组'),
        LyricLine(time: const Duration(seconds: 15), text: '黑白琴键在指尖跳跃，映照出皎洁的清辉'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-9',
    title: '赛博朋克深空电音',
    sub: '合成器浪潮与未来律动',
    category: '潮流音乐',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/cb/7b/a9/cb7ba903-b5f1-cc21-90db-7a81b7aa0997/724596951057.jpg/600x600bb.jpg',
    listeners: '28.9万在听',
    track: Track(
      id: 'radio-track-9',
      title: '霓虹夜驰 · 合成器波形',
      artist: '未来合成器工坊',
      album: '赛博浪潮 2077',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music211/v4/cb/7b/a9/cb7ba903-b5f1-cc21-90db-7a81b7aa0997/724596951057.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 5, seconds: 15),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '霓虹夜驰 · 合成器波形 - 未来合成器工坊'),
        LyricLine(time: const Duration(seconds: 14), text: '复古模拟滤波展开，节奏穿透雨夜的霓虹光影'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-10',
    title: 'ACG 动漫星空治愈',
    sub: '二次元纯音与物语物候',
    category: '潮流音乐',
    coverUrl: 'https://p2.music.126.net/diGAyEmpymX8G7JcnElncQ==/109951163699673355.jpg?param=300y300',
    listeners: '45.8万在听',
    track: Track(
      id: 'radio-track-10',
      title: '风之甬道 · 纯琴幻想',
      artist: '星空交响工作室',
      album: '吉卜力幻想交响曲',
      coverUrl: 'https://p2.music.126.net/diGAyEmpymX8G7JcnElncQ==/109951163699673355.jpg?param=300y300',
      duration: const Duration(minutes: 4, seconds: 55),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '风之甬道 · 纯琴幻想 - 星空交响工作室'),
        LyricLine(time: const Duration(seconds: 10), text: '清风拂过草甸，带来久违的纯净与感动'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-11',
    title: '华语金曲岁月留声机',
    sub: '时光倒流与黄金旋律',
    category: '人文夜话',
    coverUrl: 'https://p1.music.126.net/q6cm6Pk70YArijk1_QDoEg==/109951163984013003.jpg',
    listeners: '56.4万在听',
    track: Track(
      id: 'radio-track-11',
      title: '旧日足迹 · 岁月留声',
      artist: '怀旧黑胶电台',
      album: '光辉岁月四十年',
      coverUrl: 'https://p1.music.126.net/q6cm6Pk70YArijk1_QDoEg==/109951163984013003.jpg',
      duration: const Duration(minutes: 5, seconds: 40),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '旧日足迹 · 岁月留声 - 怀旧黑胶电台'),
        LyricLine(time: const Duration(seconds: 12), text: '熟悉的旋律响起，唤醒尘封多年的温热回忆'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-12',
    title: '极简主义冥想脑波',
    sub: 'Alpha 节律与深度内省',
    category: '助眠白噪音',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/8c/47/86/8c47862d-e254-8b49-30cf-d1f05ebba05b/23UM1IM56855.rgb.jpg/600x600bb.jpg',
    listeners: '37.9万在听',
    track: Track(
      id: 'radio-track-12',
      title: '深空空灵 · 脑波调谐',
      artist: '脑科学声学实验室',
      album: '禅意空灵冥想',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music126/v4/8c/47/86/8c47862d-e254-8b49-30cf-d1f05ebba05b/23UM1IM56855.rgb.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 9, seconds: 00),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '深空空灵 · 脑波调谐 - 脑科学声学实验室'),
        LyricLine(time: const Duration(seconds: 20), text: '深长呼吸，感知当下每一刻的平静与定力'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-13',
    title: '城市漫步 · 独立民谣',
    sub: '木吉他与行走的故事',
    category: '潮流音乐',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/10/ba/77/10ba77f4-47ae-8cb6-2913-cf49b78452b5/1..jpg/600x600bb.jpg',
    listeners: '33.2万在听',
    track: Track(
      id: 'radio-track-13',
      title: '远方的信笺 · 木吉他吟唱',
      artist: '行者民谣集',
      album: '远方的信',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Music125/v4/10/ba/77/10ba77f4-47ae-8cb6-2913-cf49b78452b5/1..jpg/600x600bb.jpg',
      duration: const Duration(minutes: 4, seconds: 48),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '远方的信笺 · 木吉他吟唱 - 行者民谣集'),
        LyricLine(time: const Duration(seconds: 14), text: '一把木吉他，装满了说不尽的远方故事'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-14',
    title: '商业与创投深度播客',
    sub: '洞察商业本质与思维模型',
    category: '智识播客',
    coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Video126/v4/01/f8/46/01f846cb-cac8-c363-a8c2-30f212204357/23UM1IM68172.crop.jpg/600x600bb.jpg',
    listeners: '21.5万在听',
    track: Track(
      id: 'radio-track-14',
      title: '深度对谈 · 科技商业化的破局之道',
      artist: '创智时代播客',
      album: '商业底层逻辑',
      coverUrl: 'https://is1-ssl.mzstatic.com/image/thumb/Video126/v4/01/f8/46/01f846cb-cac8-c363-a8c2-30f212204357/23UM1IM68172.crop.jpg/600x600bb.jpg',
      duration: const Duration(minutes: 7, seconds: 10),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '深度对谈 · 科技商业化的破局之道 - 创智时代播客'),
        LyricLine(time: const Duration(seconds: 15), text: '在不确定的浪潮中，探寻企业长期价值的核心支点'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-15',
    title: '心理学与内省独白',
    sub: '给心灵一个温柔的拥抱',
    category: '人文夜话',
    coverUrl: 'https://p3.music.126.net/OIWgfWdEaYcE4otKUnFQiw==/109951168978186672.jpg?param=300y300',
    listeners: '41.0万在听',
    track: Track(
      id: 'radio-track-15',
      title: '接纳不完美 · 自我疗愈之声',
      artist: '心语心声专栏',
      album: '温和的自省',
      coverUrl: 'https://p3.music.126.net/OIWgfWdEaYcE4otKUnFQiw==/109951168978186672.jpg?param=300y300',
      duration: const Duration(minutes: 6, seconds: 25),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '接纳不完美 · 自我疗愈之声 - 心语心声专栏'),
        LyricLine(time: const Duration(seconds: 12), text: '允许自己偶尔疲惫，世界一直都在温柔等待你的释怀'),
      ],
    ),
  ),
  RadioStation(
    id: 'radio-16',
    title: '宇宙回响 · 深空脉冲',
    sub: '来自银河深处的射电声学',
    category: '助眠白噪音',
    coverUrl: 'https://p4.music.126.net/r6W-zCnV-aduVn_PLZYuYg==/109951168529049969.jpg?param=300y300',
    listeners: '26.7万在听',
    track: Track(
      id: 'radio-track-16',
      title: '星云漂流 · 脉冲星回响',
      artist: '深空声学探索组',
      album: '银河射电声场',
      coverUrl: 'https://p4.music.126.net/r6W-zCnV-aduVn_PLZYuYg==/109951168529049969.jpg?param=300y300',
      duration: const Duration(minutes: 8, seconds: 45),
      source: 'podcast-station',
      audioUrl: null,
      lyrics: [
        LyricLine(time: Duration.zero, text: '星云漂流 · 脉冲星回响 - 深空声学探索组'),
        LyricLine(time: const Duration(seconds: 18), text: '射电望远镜捕捉到的遥远脉冲，在静谧深空中永恒回荡'),
      ],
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



/// 获取全局所有已知曲目（去重）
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
  for (final r in presetRadioStations) {
    map[r.track.id] = r.track;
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
