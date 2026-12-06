import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress, InternetAddressType;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'lx_js_bridge.dart';
import 'lx_source_model.dart';

/// 脚本头部注释解析结果 (`@name` / `@description` / `@version` / `@author` / `@homepage`)
class LxScriptHeaderMeta {
  final String? id;
  final String name;
  final String description;
  final String version;
  final String author;
  final String? homepage;

  const LxScriptHeaderMeta({
    this.id,
    required this.name,
    required this.description,
    required this.version,
    required this.author,
    this.homepage,
  });

  Map<String, dynamic> toScriptInfoMap() => {
        'name': name,
        'description': description,
        'version': version,
        'author': author,
        'homepage': homepage ?? '',
      };
}

/// 落雪沙箱或自定义脚本解析出的完整音频结果（附带防盗链请求头与实际音质）
class LxResolvedScriptAudio {
  final String url;
  final AudioQuality quality;
  final Map<String, String>? headers;

  const LxResolvedScriptAudio({
    required this.url,
    required this.quality,
    this.headers,
  });
}

/// 落雪脚本请求上下文参数
class LxRequestContext {
  final String source; // kw, kg, tx, wy, mg 等
  final String action; // musicUrl, lyric, pic
  final LxSongInfo song;
  final AudioQuality quality;

  const LxRequestContext({
    required this.source,
    required this.action,
    required this.song,
    required this.quality,
  });
}

/// 落雪脚本解析与运行时引擎 (LX Script Engine & Custom API Runner)
///
/// 遵循落雪音乐 (LX-Music) 自定义音源规范 (User Script Specification) 与
/// AlgerMusicPlayer 风格的声明式 JSON API 配置规范。
class LxScriptRunner {
  final http.Client _client;
  final LxJsBridge? _bridge;

  LxScriptRunner({http.Client? client, LxJsBridge? bridge})
      : _client = client ?? http.Client(),
        _bridge = bridge;

  LxJsBridge get _effectiveBridge => _bridge ?? LxJsBridge.instance;

  /// 释放网络资源
  void dispose() {
    _client.close();
  }

  // ===========================================================================
  // 0.1 落雪自定义脚本注释头解析与真实 JS 沙箱执行
  // ===========================================================================

  /// 提取脚本顶部连续注释头区域（支持单/多块注释与 `//` 行注释，严禁扫入 `*/` 后的正式 JS 正文）
  static String _extractHeaderCommentZone(String script) {
    final clean = script.startsWith('\uFEFF') ? script.substring(1) : script;
    final buf = StringBuffer();
    int i = 0;
    final len = clean.length;

    while (i < len) {
      while (i < len &&
          (clean[i] == ' ' ||
              clean[i] == '\t' ||
              clean[i] == '\r' ||
              clean[i] == '\n')) {
        i++;
      }
      if (i >= len) break;

      if (i + 1 < len && clean[i] == '/' && clean[i + 1] == '*') {
        int contentStart = i + 2;
        if (contentStart < len && clean[contentStart] == '!') {
          contentStart++;
        }
        final closeIdx = clean.indexOf('*/', contentStart);
        if (closeIdx == -1) {
          final eol = clean.indexOf('\n', contentStart);
          buf.writeln(eol == -1
              ? clean.substring(contentStart)
              : clean.substring(contentStart, eol));
          break;
        }
        buf.writeln(clean.substring(contentStart, closeIdx));
        i = closeIdx + 2;
      } else if (i + 1 < len && clean[i] == '/' && clean[i + 1] == '/') {
        final eol = clean.indexOf('\n', i + 2);
        if (eol == -1) {
          buf.writeln(clean.substring(i + 2));
          break;
        }
        buf.writeln(clean.substring(i + 2, eol));
        i = eol + 1;
      } else {
        break;
      }
    }
    return buf.toString();
  }

  /// 解析导入脚本头部注释 `@name` / `@description` / `@version` / `@author` / `@homepage`
  static LxScriptHeaderMeta parseScriptHeader(String script) {
    var headerZone = _extractHeaderCommentZone(script);
    if (headerZone.trim().isEmpty) {
      headerZone = RegExp(r'/\*!?(.*?)\*/', dotAll: true)
              .firstMatch(script)
              ?.group(1) ??
          '';
    }

    String extract(String tag, String fallback, {int? maxLength}) {
      if (headerZone.trim().isEmpty) return fallback;
      final reg = RegExp(
        r'@' +
            tag +
            r'(?:\s*[:：]\s*|\s+)(.+?)(?=\s+(?:\*\s+)?@[a-zA-Z_]\w*(?:\s*[:：]|\s)|[\r\n]|\*/|$)',
        caseSensitive: false,
      );
      final m = reg.firstMatch(headerZone);
      if (m == null) return fallback;
      var val = m.group(1)!.trim();
      val = val
          .replaceFirst(RegExp(r'^\*+\s*'), '')
          .replaceFirst(RegExp(r'\s*\*+/\s*$'), '')
          .replaceFirst(RegExp(r'\s*\*+\s*$'), '')
          .trim();
      if (val.isEmpty) return fallback;
      if (maxLength != null && val.length > maxLength) {
        val = val.substring(0, maxLength).trimRight();
      }
      return val.isNotEmpty ? val : fallback;
    }

    final name = extract('name', '自定义第三方音源', maxLength: 60);
    final description = extract('description', '第三方导入的音乐解析脚本', maxLength: 200);
    final version = LxSourceMetadata.normalizeVersion(
      extract('version', '1.0.0'),
    );
    final author = extract('author', 'Community');
    final homepage = extract('homepage', '');
    final id = extract('id', '');

    return LxScriptHeaderMeta(
      id: id.isNotEmpty ? id : null,
      name: name,
      description: description,
      version: version,
      author: author,
      homepage: homepage.isNotEmpty ? homepage : null,
    );
  }

  /// 判定脚本文本是否实质性注册了落雪 `inited` / `request` 事件（区别于空壳占位模板）
  static bool hasSandboxEventHandlers(String scriptContent) {
    final hasOnRequest = RegExp(
      r'''(?:\b(?:globalThis|window)\s*\.\s*)?(?:\blx\s*\.\s*on|\bon)\s*\(\s*(?:(?:(?:globalThis|window)\s*\.\s*)?(?:lx\s*\.\s*)?EVENT_NAMES\s*\.\s*request|['"]request['"])''',
    ).hasMatch(scriptContent);
    final hasSendInited = RegExp(
      r'''(?:\b(?:globalThis|window)\s*\.\s*)?(?:\blx\s*\.\s*send|\bsend)\s*\(\s*(?:(?:(?:globalThis|window)\s*\.\s*)?(?:lx\s*\.\s*)?EVENT_NAMES\s*\.\s*inited|['"]inited['"])''',
    ).hasMatch(scriptContent);
    if (hasOnRequest || hasSendInited) return true;

    // 兼容混淆/压缩脚本中对 EVENT_NAMES 做 ES6 解构重命名（如 `const { EVENT_NAMES: _e } = globalThis.lx`）
    final aliasMatch = RegExp(
      r'\bEVENT_NAMES\s*:\s*([A-Za-z_$][\w$]*)',
    ).firstMatch(scriptContent);
    final evAlias = aliasMatch?.group(1);
    if (evAlias != null && evAlias.isNotEmpty) {
      final usedEventProp = RegExp(
        RegExp.escape(evAlias) + r'\s*(?:\.\s*(?:request|inited)|\[)',
      ).hasMatch(scriptContent);
      if (usedEventProp) return true;
    }
    return false;
  }

  /// 优先尝试在跨端隔离 JS 沙箱中加载自定义脚本并捕获 `inited` 声明的真实音源列表
  Future<LxSandboxLoadResult> loadScriptInSandbox({
    required String sourceId,
    required String scriptContent,
    LxSourceMetadata? metadata,
  }) async {
    final bridge = _effectiveBridge;
    if (!await bridge.isAvailable()) {
      return const LxSandboxLoadResult(ok: false, error: '当前宿主平台无可用原生 JS 沙箱');
    }

    final header = parseScriptHeader(scriptContent);
    final scriptInfo = <String, dynamic>{
      'name': metadata?.name ?? header.name,
      'description': metadata?.description ?? header.description,
      'version': metadata?.version ?? header.version,
      'author': metadata?.author ?? header.author,
      'homepage': metadata?.homepage ?? header.homepage ?? '',
      'rawScript': scriptContent,
    };

    return await bridge.loadScript(
      sourceId: sourceId,
      scriptJs: scriptContent,
      scriptInfo: scriptInfo,
    );
  }

  static String _normalizePlatformId(String rawSource, String rawTrackId) {
    final s = rawSource.trim().toLowerCase();
    // 第一优先级：若 rawSource 已明确指定五大标准平台之一，直接采信，不被历史 trackId 前缀反向覆盖
    if (s == 'wy' || s.contains('netease')) return 'wy';
    if (s == 'kw' || s.contains('kuwo')) return 'kw';
    if (s == 'tx' || s.contains('qq') || s.contains('tencent')) return 'tx';
    if (s == 'kg' || s.contains('kugou')) return 'kg';
    if (s == 'mg' || s.contains('migu')) return 'mg';

    // 第二优先级：仅当 rawSource 为空或非五大明确平台（如 lx / local / unknown）时，回退按 trackId 前缀推断
    final id = rawTrackId.trim().toLowerCase();
    if (id.startsWith('netease_') || id.startsWith('wy_')) return 'wy';
    if (id.startsWith('kw_')) return 'kw';
    if (id.startsWith('tx_')) return 'tx';
    if (id.startsWith('kg_')) return 'kg';
    if (id.startsWith('mg_')) return 'mg';
    return 'wy';
  }

  static String _extractPureMid(LxSongInfo song) {
    final raw = song.songMid.isNotEmpty ? song.songMid : song.id;
    return raw.replaceFirst(
      RegExp(r'^(netease_|wy_|kw_|tx_|kg_|mg_)', caseSensitive: false),
      '',
    );
  }

  /// 在真实 JS 沙箱中执行落雪脚本 `musicUrl` 动作获取音频直链及请求头
  Future<LxResolvedScriptAudio?> resolveSandboxMusicUrl({
    required String sourceId,
    required LxSongInfo song,
    required AudioQuality quality,
    Map<String, LxSandboxSourceDeclaration>? declaredSources,
  }) async {
    final bridge = _effectiveBridge;
    if (!await bridge.isAvailable()) return null;

    final platform = _normalizePlatformId(song.source, song.id);
    final decl = declaredSources?[platform];
    if (declaredSources != null && declaredSources.isNotEmpty && decl == null) {
      return null;
    }
    if (decl != null && !decl.actions.contains('musicUrl')) {
      return null;
    }

    final cleanMid = _extractPureMid(song);
    final candidateQualities = <AudioQuality>[quality, ...quality.fallbackChain];
    final allowedQualities = decl?.qualities;

    for (final q in candidateQualities) {
      if (allowedQualities != null &&
          allowedQualities.isNotEmpty &&
          !allowedQualities.contains(q)) {
        continue;
      }

      final info = <String, dynamic>{
        'type': decl?.rawQualityTokens[q] ?? q.value,
        'musicInfo': <String, dynamic>{
          'id': song.id,
          'songmid': cleanMid,
          'name': song.title,
          'singer': song.artist,
          'albumName': song.album,
          'interval': song.duration.inSeconds,
          'source': platform,
          'hash': song.extra?['hash'] ?? cleanMid,
          'copyrightId': song.extra?['copyrightId'] ?? cleanMid,
          if (song.extra != null) ...song.extra!,
        },
      };

      final actionRes = await bridge.invokeAction(
        sourceId: sourceId,
        source: platform,
        action: 'musicUrl',
        info: info,
      );
      if (!actionRes.ok || actionRes.data == null) continue;

      String? resolvedUrl;
      Map<String, String>? resolvedHeaders;
      if (actionRes.data is String) {
        resolvedUrl = (actionRes.data as String).trim();
      } else if (actionRes.data is Map) {
        final dataMap = actionRes.data as Map;
        resolvedUrl = (dataMap['url'] ?? dataMap['playUrl'])?.toString().trim();
        final rawHeaders = dataMap['headers'];
        if (rawHeaders is Map) {
          resolvedHeaders = rawHeaders.map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          );
        }
      }

      if (resolvedUrl == null || resolvedUrl.isEmpty) continue;

      // SSRF 防火墙与污染黑名单校验
      try {
        validateExternalUrl(resolvedUrl);
      } catch (_) {
        continue;
      }
      final lower = resolvedUrl.toLowerCase();
      if (lower.contains('nxinxz.com') ||
          lower.contains('soundhelix.com') ||
          lower.contains('stream.internal.testing') ||
          lower.contains('stream.mellowmusic.io') ||
          lower.contains('custom-cdn')) {
        continue;
      }

      return LxResolvedScriptAudio(
        url: resolvedUrl,
        quality: q,
        headers: resolvedHeaders,
      );
    }
    return null;
  }

  /// 在真实 JS 沙箱中执行 `lyric` 动作
  Future<LxLyricResult?> resolveSandboxLyric({
    required String sourceId,
    required LxSongInfo song,
    Map<String, LxSandboxSourceDeclaration>? declaredSources,
  }) async {
    final bridge = _effectiveBridge;
    if (!await bridge.isAvailable()) return null;

    final platform = _normalizePlatformId(song.source, song.id);
    final decl = declaredSources?[platform];
    if (decl == null || !decl.actions.contains('lyric')) {
      return null;
    }

    final cleanMid = _extractPureMid(song);
    final res = await bridge.invokeAction(
      sourceId: sourceId,
      source: platform,
      action: 'lyric',
      info: {
        'musicInfo': {
          'id': song.id,
          'songmid': cleanMid,
          'name': song.title,
          'singer': song.artist,
          'albumName': song.album,
          'source': platform,
        },
      },
    );
    if (!res.ok || res.data == null) return null;

    if (res.data is String) {
      final raw = (res.data as String).trim();
      if (raw.isEmpty) return null;
      return LxLyricResult(songId: song.id, lyric: raw);
    }
    if (res.data is Map) {
      final m = res.data as Map;
      final lyric = m['lyric']?.toString() ?? '';
      if (lyric.trim().isEmpty) return null;
      return LxLyricResult(
        songId: song.id,
        lyric: lyric,
        tlyric: m['tlyric']?.toString(),
        rlyric: m['rlyric']?.toString(),
        lxlyric: m['lxlyric']?.toString(),
      );
    }
    return null;
  }

  /// 在真实 JS 沙箱中执行 `pic` 动作
  Future<String?> resolveSandboxPic({
    required String sourceId,
    required LxSongInfo song,
    Map<String, LxSandboxSourceDeclaration>? declaredSources,
  }) async {
    final bridge = _effectiveBridge;
    if (!await bridge.isAvailable()) return null;

    final platform = _normalizePlatformId(song.source, song.id);
    final decl = declaredSources?[platform];
    if (decl == null || !decl.actions.contains('pic')) {
      return null;
    }

    final cleanMid = _extractPureMid(song);
    final res = await bridge.invokeAction(
      sourceId: sourceId,
      source: platform,
      action: 'pic',
      info: {
        'musicInfo': {
          'id': song.id,
          'songmid': cleanMid,
          'name': song.title,
          'singer': song.artist,
          'albumName': song.album,
          'source': platform,
        },
      },
    );
    if (!res.ok || res.data == null) return null;
    final rawUrl = res.data.toString().trim();
    if (rawUrl.isEmpty) return null;
    try {
      validateExternalUrl(rawUrl);
      return rawUrl;
    } catch (_) {
      return null;
    }
  }

  // ===========================================================================
  // 0. SSRF 内网私网安全校验防线 (127/8, 10/8, 172.16/12, 192.168/16, ::1, localhost)
  // ===========================================================================

  /// 判断 IPv4 四字节地址是否属于受保护的内网/环回/保留网段
  static bool _isPrivateIpv4Bytes(List<int> octets) {
    if (octets.length != 4) return false;
    final a = octets[0];
    final b = octets[1];
    if (a == 127) return true; // 127.0.0.0/8 环回
    if (a == 10) return true; // 10.0.0.0/8 私网
    if (a == 172 && b >= 16 && b <= 31) return true; // 172.16.0.0/12 私网
    if (a == 192 && b == 168) return true; // 192.168.0.0/16 私网
    if (a == 0) return true; // 0.0.0.0/8 本网段
    if (a == 169 && b == 254) return true; // 169.254.0.0/16 链路本地/云元数据
    if (a == 100 && b >= 64 && b <= 127) return true; // 100.64.0.0/10 CGNAT
    return false;
  }

  /// 检测 URI 是否指向内网/环回/受限私有主机（防 SSRF）
  static bool isForbiddenPrivateHost(Uri uri) {
    if (!uri.isScheme('http') && !uri.isScheme('https')) return true;
    var host = uri.host.trim().toLowerCase();
    if (host.isEmpty) return true;

    // 剥离 IPv6 方括号
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    // 剥离 IPv6 Zone ID (如 fe80::1%eth0)
    final zoneIdx = host.indexOf('%');
    if (zoneIdx != -1) {
      host = host.substring(0, zoneIdx);
    }

    if (host == 'localhost' ||
        host == 'localhost.localdomain' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal') ||
        host == '::1' ||
        host == '::' ||
        host == '0:0:0:0:0:0:0:1' ||
        host == 'ip6-localhost' ||
        host == 'ip6-loopback') {
      return true;
    }

    // 显式点分十进制 IPv4 判断（兼容 Web 环境无 dart:io InternetAddress 解析的场景）
    final v4Match = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$').firstMatch(host);
    if (v4Match != null) {
      final octets = [
        int.tryParse(v4Match.group(1)!) ?? -1,
        int.tryParse(v4Match.group(2)!) ?? -1,
        int.tryParse(v4Match.group(3)!) ?? -1,
        int.tryParse(v4Match.group(4)!) ?? -1,
      ];
      if (octets.any((o) => o < 0 || o > 255)) return true;
      return _isPrivateIpv4Bytes(octets);
    }

    // 利用 InternetAddress 解析全格式 IPv6（含 ::ffff:127.0.0.1 等 IPv4-mapped IPv6 绕过）
    if (!kIsWeb) {
      final addr = InternetAddress.tryParse(host);
      if (addr != null) {
        if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return true;
        final raw = addr.rawAddress;
        if (addr.type == InternetAddressType.IPv4 && raw.length == 4) {
          return _isPrivateIpv4Bytes(raw);
        }
        if (addr.type == InternetAddressType.IPv6 && raw.length == 16) {
          // ::1
          final isV6Loopback = raw.take(15).every((b) => b == 0) && raw[15] == 1;
          final isV6Unspecified = raw.every((b) => b == 0);
          if (isV6Loopback || isV6Unspecified) return true;
          // fc00::/7 唯一本地私网 (fc00..fdff)
          if ((raw[0] & 0xFE) == 0xFC) return true;
          // fe80::/10 链路本地
          if (raw[0] == 0xFE && (raw[1] & 0xC0) == 0x80) return true;
          // IPv4-mapped IPv6 (::ffff:a.b.c.d)
          final isV4Mapped = raw.take(10).every((b) => b == 0) && raw[10] == 0xFF && raw[11] == 0xFF;
          if (isV4Mapped) {
            return _isPrivateIpv4Bytes(raw.sublist(12, 16));
          }
        }
      }
    }

    return false;
  }

  /// 校验外链 URL 是否安全合规，若命中 SSRF 私网/非法协议则抛出 LxSourceException
  static Uri validateExternalUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || (!uri.isScheme('http') && !uri.isScheme('https'))) {
      throw const LxSourceException(
        '非法的网络地址：仅支持 HTTP/HTTPS 协议',
        type: LxSourceErrorType.scriptError,
      );
    }
    if (isForbiddenPrivateHost(uri)) {
      throw LxSourceException(
        '安全策略拦截：禁止访问本地回环或内网私网地址 (${uri.host})',
        type: LxSourceErrorType.scriptError,
      );
    }
    return uri;
  }

  // ===========================================================================
  // 1. AlgerMusicPlayer 风格声明式 API 解析与执行 (Custom API JSON Provider)
  // ===========================================================================

  /// 判断文本是否为 AlgerMusicPlayer 风格的 JSON 配置
  static bool isAlgerJsonConfig(String content) {
    try {
      final trimmed = content.trim();
      if (!trimmed.startsWith('{') || !trimmed.endsWith('}')) return false;
      final map = jsonDecode(trimmed);
      return map is Map && map.containsKey('apiUrl') && map.containsKey('name');
    } catch (_) {
      return false;
    }
  }

  /// 执行 AlgerMusicPlayer 声明式 API 请求以获取音频直链
  Future<String?> resolveAlgerJsonUrl({
    required Map<String, dynamic> config,
    required String songId,
    required String songMid,
    required AudioQuality quality,
    String? source,
  }) async {
    final apiUrl = config['apiUrl']?.toString() ?? '';
    if (apiUrl.isEmpty) return null;

    // SSRF 防线：在发起外部请求前严格校验 apiUrl 非本地回环/内网私网地址
    final baseUri = validateExternalUrl(apiUrl);

    final method = (config['method']?.toString() ?? 'GET').toUpperCase();
    final qualityMapping = config['qualityMapping'] as Map<String, dynamic>?;
    final mappedQuality = qualityMapping?[quality.value]?.toString() ?? quality.value;
    final responseUrlPath = config['responseUrlPath']?.toString() ?? 'url';

    // 参数模板替换: {songId}, {songMid}, {quality}, {source}
    final rawParams = config['params'] as Map<String, dynamic>? ?? {};
    final resolvedParams = <String, String>{};
    rawParams.forEach((key, val) {
      var sVal = val.toString();
      sVal = sVal.replaceAll('{songId}', songId);
      sVal = sVal.replaceAll('{songMid}', songMid.isNotEmpty ? songMid : songId);
      sVal = sVal.replaceAll('{quality}', mappedQuality);
      sVal = sVal.replaceAll('{source}', source ?? 'kw');
      resolvedParams[key] = sVal;
    });

    final headers = <String, String>{
      'User-Agent':
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
    };
    if (config['headers'] is Map) {
      (config['headers'] as Map).forEach((k, v) => headers[k.toString()] = v.toString());
    }

    http.Response response;
    final timeoutDuration = Duration(milliseconds: (config['timeout'] as num?)?.toInt() ?? 8000);

    if (method == 'POST') {
      final isJsonBody = headers['Content-Type']?.contains('application/json') ?? true;
      response = await _client
          .post(
            baseUri,
            headers: headers,
            body: isJsonBody ? jsonEncode(resolvedParams) : resolvedParams,
          )
          .timeout(timeoutDuration);
    } else {
      final uri = baseUri.replace(
        queryParameters: {
          ...baseUri.queryParameters,
          ...resolvedParams,
        },
      );
      response = await _client.get(uri, headers: headers).timeout(timeoutDuration);
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final body = utf8.decode(response.bodyBytes);
      return extractUrlByPath(body, responseUrlPath);
    }
    return null;
  }

  /// 依据路径 (例如 "data.url" 或 "data[0].url") 从 JSON 中提取目标字段
  static String? extractUrlByPath(String jsonStr, String path) {
    try {
      dynamic current = jsonDecode(jsonStr);
      final segments = path.replaceAll('[', '.').replaceAll(']', '').split('.');
      for (final seg in segments) {
        if (seg.trim().isEmpty) continue;
        if (current is Map) {
          current = current[seg];
        } else if (current is List) {
          final idx = int.tryParse(seg);
          if (idx != null && idx >= 0 && idx < current.length) {
            current = current[idx];
          } else {
            return null;
          }
        } else {
          return null;
        }
      }
      if (current != null) {
        final res = current.toString().trim();
        if (res.startsWith('http://') || res.startsWith('https://')) {
          return res;
        }
      }
    } catch (_) {}
    return null;
  }

  // ===========================================================================
  // 2. 落雪音乐标准自定义 JS 音源解析 (LX User Script Parser)
  // ===========================================================================

  /// 从落雪自定义源脚本中提取其声明的 API 请求端点与参数模板
  ///
  /// 市面上绝大多数主流落雪源（包括六音、小秋、第三方聚合源）均采用 API 转发模式：
  /// 在 request 回调中向固定格式的 API Server 发起请求，如：
  /// - `http://domain.com/url/{source}/{songmid}/{quality}`
  /// - `https://api.xxx.com/api/music/url?source={source}&id={id}&type={quality}`
  /// - 或内部声明了 `API_URL` 常量
  static LxScriptEndpoint? extractScriptEndpoint(String scriptContent) {
    if (scriptContent.trim().isEmpty) return null;

    // 1. 尝试匹配显式声明的 baseUrl / API_URL / host / server 常量
    final urlRegexes = [
      RegExp(r'''(?:const|let|var)\s+(?:API_URL|baseUrl|HOST|SERVER_URL|API_HOST|url)\s*=\s*['"](https?://[^'"]+)['"]''', caseSensitive: false),
      RegExp(r'''['"](https?://[a-zA-Z0-9\.\-_:\[\]\/]+(?:/url|/api/|/link)[^'"]*)['"]''', caseSensitive: false),
      RegExp(r'''lx\.request\s*\(\s*[`'"](https?://[^`'"]+)[`'"]''', caseSensitive: false),
    ];

    String? foundUrl;
    for (final reg in urlRegexes) {
      final m = reg.firstMatch(scriptContent);
      if (m != null && m.groupCount >= 1) {
        foundUrl = m.group(1);
        break;
      }
    }

    if (foundUrl == null) {
      // 备选方案：查找任何公网 http 路径（兼容 IPv6 方括号形式以便 SSRF 检测准确拦截）
      final generalHttp = RegExp(r'''['"](https?://[a-zA-Z0-9\.\-_:\[\]]+)(?:/|['"])''').firstMatch(scriptContent);
      if (generalHttp != null) {
        foundUrl = generalHttp.group(1);
      }
    }

    if (foundUrl == null) return null;

    // SSRF 防线：若提取的端点指向本机/内网私网地址，坚决拦截返回 null
    final parsedEndpointUri = Uri.tryParse(foundUrl.trim());
    if (parsedEndpointUri == null || isForbiddenPrivateHost(parsedEndpointUri)) {
      return null;
    }

    // 2. 检查支持的音质声明
    final supportedQualities = <AudioQuality>[];
    if (scriptContent.contains('128k')) supportedQualities.add(AudioQuality.k128k);
    if (scriptContent.contains('320k')) supportedQualities.add(AudioQuality.k320k);
    if (scriptContent.contains('flac24bit')) {
      supportedQualities.add(AudioQuality.flac24bit);
    }
    if (scriptContent.contains('flac') && !supportedQualities.contains(AudioQuality.flac)) {
      supportedQualities.add(AudioQuality.flac);
    }
    if (supportedQualities.isEmpty) {
      supportedQualities.addAll(AudioQuality.values);
    }

    // 3. 检查支持的音源平台声明
    final supportedSources = <String>[];
    for (final s in ['kw', 'wy', 'tx', 'kg', 'mg']) {
      if (scriptContent.contains("'$s'") || scriptContent.contains('"$s"')) {
        supportedSources.add(s);
      }
    }
    if (supportedSources.isEmpty) {
      supportedSources.addAll(['kw', 'wy', 'tx']);
    }

    // 4. 提取自定义请求头 (例如 X-Request-Key 等)
    final customHeaders = <String, String>{};
    final headerMatch = RegExp(r'''['"](X-[a-zA-Z\-]+)['"]\s*:\s*['"]([^'"]+)['"]''').firstMatch(scriptContent);
    if (headerMatch != null) {
      customHeaders[headerMatch.group(1)!] = headerMatch.group(2)!;
    }

    return LxScriptEndpoint(
      baseUrl: foundUrl,
      supportedSources: supportedSources,
      supportedQualities: supportedQualities,
      customHeaders: customHeaders,
    );
  }

  /// 执行落雪音源真实取流解析
  Future<String?> resolveLxScriptUrl({
    required LxScriptEndpoint endpoint,
    required String source,
    required String songId,
    required String songMid,
    required AudioQuality quality,
    String? title,
    String? artist,
  }) async {
    // SSRF 防线：校验端点域名非内网私网地址
    validateExternalUrl(endpoint.baseUrl);

    final cleanMid = songMid.isNotEmpty ? songMid : songId;
    final qualitiesToTry = [quality, ...quality.fallbackChain];

    final headers = <String, String>{
      'User-Agent': 'lx-music-request/2.5.0',
      'Accept': 'application/json, text/plain, */*',
      ...endpoint.customHeaders,
    };

    final base = endpoint.baseUrl.replaceAll(RegExp(r'/$'), '');

    for (final q in qualitiesToTry) {
      final qualityStr = q.value;
      // 构造请求候选 URL 格式列表 (涵盖落雪常见 API 路由规范)
      final candidates = <String>[];

      if (base.contains('{source}') || base.contains('{songmid}')) {
        var custom = base;
        custom = custom.replaceAll('{source}', source);
        custom = custom.replaceAll('{songmid}', cleanMid);
        custom = custom.replaceAll('{id}', cleanMid);
        custom = custom.replaceAll('{quality}', qualityStr);
        candidates.add(custom);
      } else {
        // 常见 API Server 路由:
        // 1. /url/{source}/{songmid}/{quality}
        candidates.add('$base/url/$source/$cleanMid/$qualityStr');
        // 2. /api/music/url?source={source}&id={id}&type={quality}
        candidates.add('$base/api/music/url?source=$source&id=$cleanMid&type=$qualityStr');
        // 3. /music/url?source={source}&mid={mid}&quality={quality}
        candidates.add('$base/music/url?source=$source&mid=$cleanMid&quality=$qualityStr');
        // 4. 若原 baseUrl 已包含完整路径则直接添加
        if (base.contains('/url')) {
          candidates.insert(0, '$base/$source/$cleanMid/$qualityStr');
        }
      }

      bool hostFailed = false;
      for (final url in candidates) {
        if (hostFailed) break;
        try {
          final resp = await _client
              .get(Uri.parse(url), headers: headers)
              .timeout(const Duration(milliseconds: 1200));

          if (resp.statusCode >= 200 && resp.statusCode < 300) {
            final body = utf8.decode(resp.bodyBytes);
            // 尝试以 JSON 解析
            if (body.trim().startsWith('{')) {
              // 常见路径：data.url, url, data, result
              final extracted = extractUrlByPath(body, 'data.url') ??
                  extractUrlByPath(body, 'url') ??
                  extractUrlByPath(body, 'data') ??
                  extractUrlByPath(body, 'result');
              if (extracted != null && extracted.isNotEmpty) {
                return extracted;
              }
            } else if (body.trim().startsWith('http://') || body.trim().startsWith('https://')) {
              return body.trim();
            }
          }
        } catch (e) {
          debugPrint('[LxScriptRunner] 尝试请求落雪端点 [$url] 异常 (触发短熔断): $e');
          hostFailed = true; // 同主机首个请求失败立即短路，不再死等其他候选项
        }
      }
    }

    return null;
  }
}

/// 解析提取出的落雪端点信息
class LxScriptEndpoint {
  final String baseUrl;
  final List<String> supportedSources;
  final List<AudioQuality> supportedQualities;
  final Map<String, String> customHeaders;

  const LxScriptEndpoint({
    required this.baseUrl,
    required this.supportedSources,
    required this.supportedQualities,
    this.customHeaders = const {},
  });
}
