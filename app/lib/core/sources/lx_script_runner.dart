import 'dart:async';
import 'dart:convert';
import 'dart:io' show InternetAddress, InternetAddressType;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'lx_source_model.dart';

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

  LxScriptRunner({http.Client? client}) : _client = client ?? http.Client();

  /// 释放网络资源
  void dispose() {
    _client.close();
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
