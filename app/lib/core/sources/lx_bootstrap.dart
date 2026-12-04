import 'dart:convert';

/// 落雪音乐 (LX-Music) 自定义音源沙箱引导程序生成器
///
/// 在隔离 JS 运行时（Android WebView / Apple JavaScriptCore / Windows Chakra / Web Worker）
/// 中零外部依赖注入完整的 `globalThis.lx` 官方规范 API：
/// - `lx.EVENT_NAMES` (`inited`, `request`, `updateAlert`)
/// - `lx.version` (`'2.0.0'`)、`lx.env` (`'mobile'` / `'desktop'`)、`lx.currentScriptInfo`
/// - `lx.on`、`lx.send`、`lx.request`（支持取消函数，经 `__mellowBridge.postHttpRequest` 走 Dart SSRF 代理）
/// - `lx.utils.buffer.{from, bufToString}` (`utf8`/`base64`/`hex`/`binary`/`latin1`)
/// - `lx.utils.crypto.{md5, randomBytes, aesEncrypt, rsaEncrypt}`
/// - 统一调度入口 `globalThis.__mellowInvokeAction` 与响应回填 `globalThis.__mellowDeliverHttpResponse`
class LxBootstrap {
  LxBootstrap._();

  static const String lxApiVersion = '2.0.0';

  /// 构建可注入到任意隔离 JS 沙箱中的完整引导脚本
  static String buildBootstrapJs({
    String env = 'mobile',
    Map<String, dynamic>? scriptInfo,
    String? sourceId,
  }) {
    final safeEnvJson = jsonEncode(env == 'desktop' ? 'desktop' : 'mobile');
    final safeInfoJson = jsonEncode(scriptInfo ?? const <String, dynamic>{});
    final safeSourceIdJson = jsonEncode(sourceId ?? '');

    return '''
(function(global) {
  'use strict';

  var defaultEnv = $safeEnvJson;
  var defaultScriptInfo = $safeInfoJson;
  var defaultSourceId = $safeSourceIdJson;

  // 补齐宿主 console 全套方法（防止 JSC / Chakra 沙箱调用 console.group 等抛出未定义异常）
  (function ensureConsoleMethods() {
    var c = global.console;
    if (!c || typeof c !== 'object') {
      c = {};
      try { global.console = c; } catch (_) {}
    }
    var baseLog = typeof c.log === 'function' ? function() { return c.log.apply(c, arguments); } : function() {};
    var methods = ['log', 'info', 'debug', 'warn', 'error', 'group', 'groupCollapsed', 'groupEnd', 'table', 'trace'];
    for (var ci = 0; ci < methods.length; ci++) {
      var mName = methods[ci];
      if (typeof c[mName] !== 'function') {
        c[mName] = (mName === 'groupEnd' || mName === 'table' || mName === 'trace') ? function() {} : baseLog;
      }
    }
  })();

  if (!global.__mellowSourceId && defaultSourceId) {
    global.__mellowSourceId = defaultSourceId;
  }

  var resolvedInfo = defaultScriptInfo || {};
  if (typeof global.__mellowScriptInfo === 'string') {
    try {
      resolvedInfo = JSON.parse(global.__mellowScriptInfo);
    } catch (_) {}
  } else if (global.__mellowScriptInfo && typeof global.__mellowScriptInfo === 'object') {
    resolvedInfo = global.__mellowScriptInfo;
  }

  var currentScriptInfo = {
    name: String(resolvedInfo.name || ''),
    description: String(resolvedInfo.description || ''),
    version: String(resolvedInfo.version || ''),
    author: String(resolvedInfo.author || ''),
    homepage: String(resolvedInfo.homepage || ''),
    rawScript: String(resolvedInfo.rawScript || '')
  };

  var currentEnv = String(global.__mellowEnv || resolvedInfo.__env || defaultEnv || 'mobile');

  // =========================================================================
  // 1. 纯 JS 字节与文本编解码 (utf8 / base64 / hex / binary / latin1)
  // =========================================================================

  var BASE64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  var BASE64_LOOKUP = (function() {
    var map = {};
    for (var i = 0; i < BASE64_CHARS.length; i++) {
      map[BASE64_CHARS.charAt(i)] = i;
    }
    return map;
  })();

  function utf8Encode(str) {
    var out = [];
    for (var i = 0; i < str.length; i++) {
      var c = str.charCodeAt(i);
      if (c < 0x80) {
        out.push(c);
      } else if (c < 0x800) {
        out.push(0xC0 | (c >> 6), 0x80 | (c & 0x3F));
      } else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < str.length) {
        var c2 = str.charCodeAt(i + 1);
        if (c2 >= 0xDC00 && c2 <= 0xDFFF) {
          var cp = 0x10000 + ((c - 0xD800) << 10) + (c2 - 0xDC00);
          i++;
          out.push(
            0xF0 | (cp >> 18),
            0x80 | ((cp >> 12) & 0x3F),
            0x80 | ((cp >> 6) & 0x3F),
            0x80 | (cp & 0x3F)
          );
        } else {
          out.push(0xEF, 0xBF, 0xBD);
        }
      } else {
        out.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F));
      }
    }
    return new Uint8Array(out);
  }

  function utf8Decode(bytes) {
    var parts = [];
    var i = 0;
    var len = bytes.length;
    while (i < len) {
      var b1 = bytes[i++];
      if (b1 < 0x80) {
        parts.push(String.fromCharCode(b1));
      } else if ((b1 & 0xE0) === 0xC0 && i < len) {
        var b2 = bytes[i++];
        parts.push(String.fromCharCode(((b1 & 0x1F) << 6) | (b2 & 0x3F)));
      } else if ((b1 & 0xF0) === 0xE0 && i + 1 < len) {
        var b2_3 = bytes[i++];
        var b3_3 = bytes[i++];
        parts.push(String.fromCharCode(((b1 & 0x0F) << 12) | ((b2_3 & 0x3F) << 6) | (b3_3 & 0x3F)));
      } else if ((b1 & 0xF8) === 0xF0 && i + 2 < len) {
        var b2_4 = bytes[i++];
        var b3_4 = bytes[i++];
        var b4_4 = bytes[i++];
        var cp = ((b1 & 0x07) << 18) | ((b2_4 & 0x3F) << 12) | ((b3_4 & 0x3F) << 6) | (b4_4 & 0x3F);
        if (cp > 0xFFFF) {
          cp -= 0x10000;
          parts.push(String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF)));
        } else {
          parts.push(String.fromCharCode(cp));
        }
      } else {
        parts.push('\\uFFFD');
      }
    }
    return parts.join('');
  }

  function base64Encode(bytes) {
    var out = '';
    var i = 0;
    var len = bytes.length;
    while (i < len) {
      var b1 = bytes[i++];
      var hasB2 = i < len;
      var b2 = hasB2 ? bytes[i++] : 0;
      var hasB3 = i < len;
      var b3 = hasB3 ? bytes[i++] : 0;
      var triple = (b1 << 16) | (b2 << 8) | b3;
      out += BASE64_CHARS.charAt((triple >> 18) & 0x3F);
      out += BASE64_CHARS.charAt((triple >> 12) & 0x3F);
      out += hasB2 ? BASE64_CHARS.charAt((triple >> 6) & 0x3F) : '=';
      out += hasB3 ? BASE64_CHARS.charAt(triple & 0x3F) : '=';
    }
    return out;
  }

  function base64Decode(str) {
    var clean = String(str).replace(/-/g, '+').replace(/_/g, '/').replace(/[^A-Za-z0-9+\\/=]/g, '');
    clean = clean.replace(/=+\$/, '');
    var out = [];
    for (var i = 0; i < clean.length; i += 4) {
      var c1 = BASE64_LOOKUP[clean.charAt(i)] || 0;
      var c2 = i + 1 < clean.length ? (BASE64_LOOKUP[clean.charAt(i + 1)] || 0) : 0;
      var hasC3 = i + 2 < clean.length;
      var c3 = hasC3 ? (BASE64_LOOKUP[clean.charAt(i + 2)] || 0) : 0;
      var hasC4 = i + 3 < clean.length;
      var c4 = hasC4 ? (BASE64_LOOKUP[clean.charAt(i + 3)] || 0) : 0;
      if (i + 1 >= clean.length) break;
      out.push((c1 << 2) | (c2 >> 4));
      if (hasC3) out.push(((c2 & 0x0F) << 4) | (c3 >> 2));
      if (hasC4) out.push(((c3 & 0x03) << 6) | c4);
    }
    return new Uint8Array(out);
  }

  function hexEncode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      var h = (bytes[i] & 0xFF).toString(16);
      out += h.length === 1 ? '0' + h : h;
    }
    return out;
  }

  function hexDecode(str) {
    var clean = String(str).replace(/\\s+/g, '');
    var len = Math.floor(clean.length / 2);
    var out = new Uint8Array(len);
    for (var i = 0; i < len; i++) {
      var val = parseInt(clean.substr(i * 2, 2), 16);
      out[i] = isNaN(val) ? 0 : (val & 0xFF);
    }
    return out;
  }

  function latin1Encode(str) {
    var out = new Uint8Array(str.length);
    for (var i = 0; i < str.length; i++) {
      out[i] = str.charCodeAt(i) & 0xFF;
    }
    return out;
  }

  function latin1Decode(bytes) {
    var out = '';
    for (var i = 0; i < bytes.length; i++) {
      out += String.fromCharCode(bytes[i] & 0xFF);
    }
    return out;
  }

  function normalizeEncoding(enc) {
    var e = String(enc || 'utf8').toLowerCase().replace(/[-_]/g, '');
    if (e === 'utf8') return 'utf8';
    if (e === 'base64' || e === 'base64url') return 'base64';
    if (e === 'hex') return 'hex';
    if (e === 'binary' || e === 'latin1' || e === 'ascii') return 'latin1';
    return 'utf8';
  }

  function attachBufferHelpers(u8) {
    try {
      Object.defineProperty(u8, 'toString', {
        value: function(encoding) {
          return bufToString(this, encoding || 'utf8');
        },
        configurable: true,
        writable: true
      });
    } catch (_) {
      u8.toString = function(encoding) {
        return bufToString(this, encoding || 'utf8');
      };
    }
    return u8;
  }

  function toUint8(input, encoding) {
    if (input == null) return attachBufferHelpers(new Uint8Array(0));
    if (input instanceof Uint8Array) return attachBufferHelpers(new Uint8Array(input));
    if (typeof ArrayBuffer !== 'undefined' && input instanceof ArrayBuffer) {
      return attachBufferHelpers(new Uint8Array(input));
    }
    if (Array.isArray(input) || (typeof input.length === 'number' && typeof input !== 'string')) {
      var arr = new Uint8Array(input.length);
      for (var i = 0; i < input.length; i++) arr[i] = Number(input[i]) & 0xFF;
      return attachBufferHelpers(arr);
    }
    var str = String(input);
    var norm = normalizeEncoding(encoding);
    if (norm === 'base64') return attachBufferHelpers(base64Decode(str));
    if (norm === 'hex') return attachBufferHelpers(hexDecode(str));
    if (norm === 'latin1') return attachBufferHelpers(latin1Encode(str));
    return attachBufferHelpers(utf8Encode(str));
  }

  function bufToString(buf, format) {
    var u8 = typeof buf === 'string' ? utf8Encode(buf) : toUint8(buf);
    var norm = normalizeEncoding(format);
    if (norm === 'base64') return base64Encode(u8);
    if (norm === 'hex') return hexEncode(u8);
    if (norm === 'latin1') return latin1Decode(u8);
    return utf8Decode(u8);
  }

  // =========================================================================
  // 2. 纯 JS MD5 (RFC 1321)
  // =========================================================================

  var MD5_K = [
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee, 0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be, 0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa, 0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed, 0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c, 0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05, 0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039, 0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1, 0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391
  ];
  var MD5_S = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20, 5,  9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
  ];

  function md5(input) {
    var msg = typeof input === 'string' ? utf8Encode(input) : toUint8(input);
    var origLen = msg.length;
    var bitLen = origLen * 8;
    var paddedLen = ((origLen + 8) >> 6 << 6) + 64;
    var buf = new Uint8Array(paddedLen);
    buf.set(msg, 0);
    buf[origLen] = 0x80;
    // 64-bit little-endian bit length
    var lo = bitLen >>> 0;
    var hi = Math.floor(bitLen / 4294967296) >>> 0;
    buf[paddedLen - 8] = lo & 0xFF;
    buf[paddedLen - 7] = (lo >>> 8) & 0xFF;
    buf[paddedLen - 6] = (lo >>> 16) & 0xFF;
    buf[paddedLen - 5] = (lo >>> 24) & 0xFF;
    buf[paddedLen - 4] = hi & 0xFF;
    buf[paddedLen - 3] = (hi >>> 8) & 0xFF;
    buf[paddedLen - 2] = (hi >>> 16) & 0xFF;
    buf[paddedLen - 1] = (hi >>> 24) & 0xFF;

    var a0 = 0x67452301 | 0;
    var b0 = 0xefcdab89 | 0;
    var c0 = 0x98badcfe | 0;
    var d0 = 0x10325476 | 0;

    for (var offset = 0; offset < paddedLen; offset += 64) {
      var M = new Int32Array(16);
      for (var j = 0; j < 16; j++) {
        var idx = offset + j * 4;
        M[j] = buf[idx] | (buf[idx + 1] << 8) | (buf[idx + 2] << 16) | (buf[idx + 3] << 24);
      }
      var A = a0, B = b0, C = c0, D = d0;
      for (var i = 0; i < 64; i++) {
        var F, g;
        if (i < 16) {
          F = (B & C) | ((~B) & D);
          g = i;
        } else if (i < 32) {
          F = (D & B) | ((~D) & C);
          g = (5 * i + 1) % 16;
        } else if (i < 48) {
          F = B ^ C ^ D;
          g = (3 * i + 5) % 16;
        } else {
          F = C ^ (B | (~D));
          g = (7 * i) % 16;
        }
        var sum = (A + F + MD5_K[i] + M[g]) | 0;
        var s = MD5_S[i];
        var rot = (sum << s) | (sum >>> (32 - s));
        A = D;
        D = C;
        C = B;
        B = (B + rot) | 0;
      }
      a0 = (a0 + A) | 0;
      b0 = (b0 + B) | 0;
      c0 = (c0 + C) | 0;
      d0 = (d0 + D) | 0;
    }

    var words = [a0, b0, c0, d0];
    var hex = '';
    for (var w = 0; w < 4; w++) {
      var v = words[w];
      for (var b = 0; b < 4; b++) {
        var byteVal = (v >>> (b * 8)) & 0xFF;
        hex += (byteVal < 16 ? '0' : '') + byteVal.toString(16);
      }
    }
    return hex;
  }

  // =========================================================================
  // 3. 随机数生成 randomBytes
  // =========================================================================

  var _rngSeed = (Date.now() ^ 0x5A17C3E9) >>> 0;
  function randomBytes(size) {
    var n = Math.max(0, Number(size) | 0);
    var out = new Uint8Array(n);
    if (n === 0) return attachBufferHelpers(out);
    if (global.crypto && typeof global.crypto.getRandomValues === 'function') {
      global.crypto.getRandomValues(out);
      return attachBufferHelpers(out);
    }
    for (var i = 0; i < n; i++) {
      _rngSeed ^= (_rngSeed << 13);
      _rngSeed ^= (_rngSeed >>> 17);
      _rngSeed ^= (_rngSeed << 5);
      out[i] = ((_rngSeed ^ Math.floor(Math.random() * 256)) & 0xFF);
    }
    return attachBufferHelpers(out);
  }

  // =========================================================================
  // 4. 纯 JS AES-128 / AES-192 / AES-256 (ECB / CBC, PKCS7 / NoPadding)
  // =========================================================================

  var AES_SBOX = [
    0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
    0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
    0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
    0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
    0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
    0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
    0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
    0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
    0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
    0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
    0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
    0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
    0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
    0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
    0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
    0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
  ];
  var AES_RCON = [0x00, 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36, 0x6c, 0xd8, 0xab, 0x4d];

  function aesXtime(x) {
    return ((x << 1) ^ ((x & 0x80) ? 0x1b : 0)) & 0xFF;
  }

  function aesExpandKey(keyBytes) {
    var nk = Math.floor(keyBytes.length / 4);
    if (nk !== 4 && nk !== 6 && nk !== 8) {
      nk = 4;
    }
    var nr = nk + 6;
    var totalWords = 4 * (nr + 1);
    var w = new Uint8Array(totalWords * 4);
    for (var i = 0; i < nk * 4; i++) {
      w[i] = i < keyBytes.length ? keyBytes[i] : 0;
    }
    for (var wi = nk; wi < totalWords; wi++) {
      var prev = (wi - 1) * 4;
      var t0 = w[prev], t1 = w[prev + 1], t2 = w[prev + 2], t3 = w[prev + 3];
      if (wi % nk === 0) {
        var rot = t0;
        t0 = AES_SBOX[t1] ^ AES_RCON[wi / nk];
        t1 = AES_SBOX[t2];
        t2 = AES_SBOX[t3];
        t3 = AES_SBOX[rot];
      } else if (nk > 6 && (wi % nk === 4)) {
        t0 = AES_SBOX[t0];
        t1 = AES_SBOX[t1];
        t2 = AES_SBOX[t2];
        t3 = AES_SBOX[t3];
      }
      var back = (wi - nk) * 4;
      var cur = wi * 4;
      w[cur] = w[back] ^ t0;
      w[cur + 1] = w[back + 1] ^ t1;
      w[cur + 2] = w[back + 2] ^ t2;
      w[cur + 3] = w[back + 3] ^ t3;
    }
    return { w: w, nr: nr };
  }

  function aesEncryptBlock(block16, w, nr) {
    var s = new Uint8Array(16);
    for (var i = 0; i < 16; i++) s[i] = block16[i] ^ w[i];

    for (var round = 1; round <= nr; round++) {
      // SubBytes
      for (var k = 0; k < 16; k++) s[k] = AES_SBOX[s[k]];

      // ShiftRows (column-major: index = col * 4 + row)
      var tmp;
      // row 1: shift left 1
      tmp = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = tmp;
      // row 2: shift left 2
      tmp = s[2]; s[2] = s[10]; s[10] = tmp;
      tmp = s[6]; s[6] = s[14]; s[14] = tmp;
      // row 3: shift left 3 (= right 1)
      tmp = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = tmp;

      // MixColumns (skip on final round)
      if (round < nr) {
        for (var c = 0; c < 4; c++) {
          var off = c * 4;
          var a0 = s[off], a1 = s[off + 1], a2 = s[off + 2], a3 = s[off + 3];
          var xorAll = a0 ^ a1 ^ a2 ^ a3;
          s[off]     = a0 ^ xorAll ^ aesXtime(a0 ^ a1);
          s[off + 1] = a1 ^ xorAll ^ aesXtime(a1 ^ a2);
          s[off + 2] = a2 ^ xorAll ^ aesXtime(a2 ^ a3);
          s[off + 3] = a3 ^ xorAll ^ aesXtime(a3 ^ a0);
        }
      }

      // AddRoundKey
      var rk = round * 16;
      for (var j = 0; j < 16; j++) s[j] ^= w[rk + j];
    }
    return s;
  }

  function aesEncrypt(buffer, mode, key, iv) {
    var data = toUint8(buffer);
    var modeLower = String(mode || 'aes-128-cbc').toLowerCase();
    var isEcb = modeLower.indexOf('ecb') !== -1;
    var noPadding = modeLower.indexOf('nopadding') !== -1 || modeLower.indexOf('no_padding') !== -1;

    var rawKey = toUint8(key);
    var targetKeyLen = rawKey.length;
    if (modeLower.indexOf('256') !== -1) targetKeyLen = 32;
    else if (modeLower.indexOf('192') !== -1) targetKeyLen = 24;
    else if (modeLower.indexOf('128') !== -1) targetKeyLen = 16;
    else if (targetKeyLen !== 16 && targetKeyLen !== 24 && targetKeyLen !== 32) {
      targetKeyLen = targetKeyLen > 24 ? 32 : (targetKeyLen > 16 ? 24 : 16);
    }

    var normalizedKey = new Uint8Array(targetKeyLen);
    for (var ki = 0; ki < targetKeyLen; ki++) {
      normalizedKey[ki] = ki < rawKey.length ? rawKey[ki] : 0;
    }

    var padded;
    if (noPadding) {
      var rem = data.length % 16;
      var paddedLen = rem === 0 ? data.length : (data.length + (16 - rem));
      padded = new Uint8Array(paddedLen);
      padded.set(data, 0);
    } else {
      var padCount = 16 - (data.length % 16);
      padded = new Uint8Array(data.length + padCount);
      padded.set(data, 0);
      for (var pi = data.length; pi < padded.length; pi++) {
        padded[pi] = padCount;
      }
    }

    var expanded = aesExpandKey(normalizedKey);
    var out = new Uint8Array(padded.length);
    var prev = new Uint8Array(16);
    if (!isEcb && iv != null) {
      var rawIv = toUint8(iv);
      for (var ii = 0; ii < 16; ii++) {
        prev[ii] = ii < rawIv.length ? rawIv[ii] : 0;
      }
    }

    for (var offset = 0; offset < padded.length; offset += 16) {
      var block = new Uint8Array(16);
      for (var bi = 0; bi < 16; bi++) {
        block[bi] = isEcb ? padded[offset + bi] : (padded[offset + bi] ^ prev[bi]);
      }
      var enc = aesEncryptBlock(block, expanded.w, expanded.nr);
      out.set(enc, offset);
      if (!isEcb) prev = enc;
    }
    return attachBufferHelpers(out);
  }

  // =========================================================================
  // 5. 纯 JS RSA 公钥加密 (无 BigInt 依赖，16-bit limb 大数实现 + ASN.1 DER 解析)
  // =========================================================================

  function parseDerNode(bytes, pos) {
    if (pos >= bytes.length) return null;
    var tag = bytes[pos++];
    var lenByte = bytes[pos++];
    var len = 0;
    if ((lenByte & 0x80) === 0) {
      len = lenByte;
    } else {
      var numBytes = lenByte & 0x7F;
      for (var i = 0; i < numBytes; i++) {
        len = (len << 8) | bytes[pos++];
      }
    }
    return {
      tag: tag,
      headerLen: pos,
      start: pos,
      end: pos + len,
      length: len
    };
  }

  function extractRsaModExpFromPem(pemStr) {
    var b64 = String(pemStr)
      .replace(/-----BEGIN[^-]+-----/g, '')
      .replace(/-----END[^-]+-----/g, '')
      .replace(/\\s+/g, '');
    var der = base64Decode(b64);
    var root = parseDerNode(der, 0);
    if (!root || root.tag !== 0x30) {
      throw new Error('Invalid RSA PEM public key');
    }
    var first = parseDerNode(der, root.start);
    if (!first) throw new Error('Invalid DER structure');

    var keySeqStart = root.start;
    var keySeqEnd = root.end;
    if (first.tag === 0x30) {
      // SubjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier, BIT STRING }
      var bitStr = parseDerNode(der, first.end);
      if (!bitStr || bitStr.tag !== 0x03) {
        throw new Error('Invalid SPKI BIT STRING');
      }
      var innerStart = bitStr.start + 1; // skip unused-bits byte 0x00
      var innerSeq = parseDerNode(der, innerStart);
      if (!innerSeq || innerSeq.tag !== 0x30) {
        throw new Error('Invalid inner RSA sequence');
      }
      keySeqStart = innerSeq.start;
      keySeqEnd = innerSeq.end;
    }

    var modNode = parseDerNode(der, keySeqStart);
    if (!modNode || modNode.tag !== 0x02 || modNode.end > keySeqEnd) {
      throw new Error('Missing RSA modulus');
    }
    var expNode = parseDerNode(der, modNode.end);
    if (!expNode || expNode.tag !== 0x02) {
      throw new Error('Missing RSA exponent');
    }

    var modStart = modNode.start;
    while (modStart < modNode.end - 1 && der[modStart] === 0) modStart++;
    var expStart = expNode.start;
    while (expStart < expNode.end - 1 && der[expStart] === 0) expStart++;

    return {
      n: der.subarray(modStart, modNode.end),
      e: der.subarray(expStart, expNode.end)
    };
  }

  // 16-bit limb little-endian 大数运算
  function bnTrim(a) {
    var i = a.length;
    while (i > 1 && a[i - 1] === 0) i--;
    return a.slice(0, i);
  }

  function bnFromBytes(bytes) {
    if (!bytes || bytes.length === 0) return [0];
    var limbs = [];
    for (var i = bytes.length - 1; i >= 0; i -= 2) {
      var lo = bytes[i];
      var hi = i > 0 ? bytes[i - 1] : 0;
      limbs.push(lo | (hi << 8));
    }
    return bnTrim(limbs);
  }

  function bnToBytes(a, fixedLen) {
    var out = new Uint8Array(fixedLen);
    for (var i = 0; i < fixedLen; i++) {
      var limbIdx = i >> 1;
      var val = limbIdx < a.length ? a[limbIdx] : 0;
      out[fixedLen - 1 - i] = (i & 1) === 0 ? (val & 0xFF) : ((val >>> 8) & 0xFF);
    }
    return out;
  }

  function bnCmp(a, b) {
    var al = a.length, bl = b.length;
    while (al > 1 && a[al - 1] === 0) al--;
    while (bl > 1 && b[bl - 1] === 0) bl--;
    if (al !== bl) return al > bl ? 1 : -1;
    for (var i = al - 1; i >= 0; i--) {
      if (a[i] !== b[i]) return a[i] > b[i] ? 1 : -1;
    }
    return 0;
  }

  function bnSub(a, b) {
    var res = [];
    var borrow = 0;
    for (var i = 0; i < a.length; i++) {
      var diff = a[i] - (i < b.length ? b[i] : 0) - borrow;
      if (diff < 0) {
        diff += 0x10000;
        borrow = 1;
      } else {
        borrow = 0;
      }
      res.push(diff);
    }
    return bnTrim(res);
  }

  function bnMul(a, b) {
    var out = new Array(a.length + b.length);
    for (var k = 0; k < out.length; k++) out[k] = 0;
    for (var i = 0; i < a.length; i++) {
      var carry = 0;
      var ai = a[i];
      for (var j = 0; j < b.length; j++) {
        var prod = ai * b[j] + out[i + j] + carry;
        out[i + j] = prod & 0xFFFF;
        carry = Math.floor(prod / 0x10000);
      }
      out[i + b.length] += carry;
    }
    return bnTrim(out);
  }

  function bnBitLength(a) {
    var t = bnTrim(a);
    var top = t[t.length - 1];
    if (top === 0) return 0;
    var bits = (t.length - 1) * 16;
    while (top > 0) {
      bits++;
      top >>>= 1;
    }
    return bits;
  }

  function bnShiftLeft1AddBit(r, bit) {
    var carry = bit & 1;
    for (var i = 0; i < r.length; i++) {
      var v = (r[i] << 1) | carry;
      r[i] = v & 0xFFFF;
      carry = (v >>> 16) & 1;
    }
    if (carry) r.push(carry);
  }

  function bnMod(a, m) {
    if (bnCmp(a, m) < 0) return bnTrim(a);
    var r = [0];
    var totalBits = bnBitLength(a);
    for (var bitIdx = totalBits - 1; bitIdx >= 0; bitIdx--) {
      var limbIdx = bitIdx >> 4;
      var bit = (a[limbIdx] >>> (bitIdx & 15)) & 1;
      bnShiftLeft1AddBit(r, bit);
      if (bnCmp(r, m) >= 0) {
        r = bnSub(r, m);
      }
    }
    return bnTrim(r);
  }

  function bnModPow(base, exp, mod) {
    var result = [1];
    var b = bnMod(base, mod);
    var expBits = bnBitLength(exp);
    for (var bitIdx = 0; bitIdx < expBits; bitIdx++) {
      var limbIdx = bitIdx >> 4;
      var bit = (exp[limbIdx] >>> (bitIdx & 15)) & 1;
      if (bit === 1) {
        result = bnMod(bnMul(result, b), mod);
      }
      if (bitIdx + 1 < expBits) {
        b = bnMod(bnMul(b, b), mod);
      }
    }
    return result;
  }

  function rsaEncrypt(buffer, keyPem, paddingMode) {
    var parsed = extractRsaModExpFromPem(keyPem);
    var modLen = parsed.n.length;
    var raw = toUint8(buffer);
    var block = new Uint8Array(modLen);
    var padLower = String(paddingMode || '').toLowerCase();

    if (padLower.indexOf('pkcs1') !== -1) {
      if (raw.length > modLen - 11) {
        throw new Error('Data too long for RSA PKCS1 padding');
      }
      var psLen = modLen - raw.length - 3;
      block[0] = 0x00;
      block[1] = 0x02;
      var rnd = randomBytes(psLen);
      for (var i = 0; i < psLen; i++) {
        block[2 + i] = rnd[i] === 0 ? 0x01 : rnd[i];
      }
      block[2 + psLen] = 0x00;
      block.set(raw, 3 + psLen);
    } else {
      // 落雪官方默认行为：RSA_NO_PADDING，不足密钥长度时左侧补 0
      if (raw.length > modLen) {
        throw new Error('Data too long for RSA_NO_PADDING');
      }
      block.set(raw, modLen - raw.length);
    }

    var m = bnFromBytes(block);
    var n = bnFromBytes(parsed.n);
    var e = bnFromBytes(parsed.e);
    var c = bnModPow(m, e, n);
    return attachBufferHelpers(bnToBytes(c, modLen));
  }

  // =========================================================================
  // 6. 落雪事件总线、HTTP 代理请求与响应分发
  // =========================================================================

  var EVENT_NAMES = {
    inited: 'inited',
    request: 'request',
    updateAlert: 'updateAlert'
  };

  var _requestHandlers = [];
  var _initedPayload = null;
  var _reqSeq = 0;
  var _pendingRequests = {};

  function _normalizeHeaders(rawHeaders) {
    var out = {};
    if (!rawHeaders || typeof rawHeaders !== 'object') return out;
    var keys = Object.keys(rawHeaders);
    for (var i = 0; i < keys.length; i++) {
      var k = keys[i];
      if (rawHeaders[k] != null) {
        out[String(k)] = String(rawHeaders[k]);
      }
    }
    return out;
  }

  function _encodeForm(formObj) {
    if (!formObj || typeof formObj !== 'object') return '';
    var keys = Object.keys(formObj);
    var pairs = [];
    for (var i = 0; i < keys.length; i++) {
      var k = keys[i];
      pairs.push(encodeURIComponent(k) + '=' + encodeURIComponent(formObj[k] == null ? '' : String(formObj[k])));
    }
    return pairs.join('&');
  }

  function _lowerHeaderKeys(headers) {
    var out = {};
    if (!headers || typeof headers !== 'object') return out;
    var keys = Object.keys(headers);
    for (var i = 0; i < keys.length; i++) {
      out[String(keys[i]).toLowerCase()] = String(headers[keys[i]]);
    }
    return out;
  }

  function lxOn(eventName, handler) {
    if (typeof handler !== 'function') return;
    if (eventName === EVENT_NAMES.request) {
      _requestHandlers.push(handler);
    }
  }

  function lxSend(eventName, data) {
    try {
      if (eventName === EVENT_NAMES.inited) {
        _initedPayload = data || {};
        var bridgePayload = {
          ok: true,
          status: data && data.status !== undefined ? Boolean(data.status) : true,
          sources: (data && data.sources && typeof data.sources === 'object') ? data.sources : {}
        };
        if (global.__mellowBridge && typeof global.__mellowBridge.onInited === 'function') {
          global.__mellowBridge.onInited(JSON.stringify(bridgePayload));
        }
      } else if (eventName === EVENT_NAMES.updateAlert) {
        if (global.console && typeof global.console.log === 'function') {
          global.console.log('[lx.updateAlert]', JSON.stringify(data || {}));
        }
      }
      return Promise.resolve();
    } catch (err) {
      if (global.__mellowBridge && typeof global.__mellowBridge.onInited === 'function') {
        global.__mellowBridge.onInited(JSON.stringify({
          ok: false,
          error: err && err.message ? err.message : String(err)
        }));
      }
      return Promise.reject(err);
    }
  }

  function lxRequest(url, options, callback) {
    if (typeof options === 'function') {
      callback = options;
      options = {};
    }
    options = options || {};
    var cb = typeof callback === 'function' ? callback : function() {};
    var reqId = 'lxreq_' + (++_reqSeq);

    var method = String(options.method || 'GET').toUpperCase();
    var headers = _normalizeHeaders(options.headers);
    var timeoutMs = Number(options.timeout) > 0 ? Number(options.timeout) : 15000;
    var bodyStr = null;

    if (options.body !== undefined && options.body !== null) {
      if (typeof options.body === 'string') {
        bodyStr = options.body;
      } else {
        bodyStr = JSON.stringify(options.body);
        if (!headers['Content-Type'] && !headers['content-type']) {
          headers['Content-Type'] = 'application/json';
        }
      }
    } else if (options.form !== undefined && options.form !== null) {
      bodyStr = typeof options.form === 'string' ? options.form : _encodeForm(options.form);
      if (!headers['Content-Type'] && !headers['content-type']) {
        headers['Content-Type'] = 'application/x-www-form-urlencoded';
      }
    } else if (options.formData !== undefined && options.formData !== null) {
      bodyStr = typeof options.formData === 'string' ? options.formData : _encodeForm(options.formData);
    }

    var state = {
      cancelled: false,
      callback: cb,
      timer: null
    };
    _pendingRequests[reqId] = state;

    if (typeof global.setTimeout === 'function') {
      state.timer = global.setTimeout(function() {
        if (!_pendingRequests[reqId]) return;
        delete _pendingRequests[reqId];
        if (state.cancelled) return;
        try {
          state.callback(new Error('Request timeout (' + timeoutMs + 'ms)'), null, null);
        } catch (_) {}
      }, timeoutMs + 2000);
    }

    var payload = {
      requestId: reqId,
      sourceId: String(global.__mellowSourceId || ''),
      url: String(url || ''),
      method: method,
      headers: headers,
      body: bodyStr,
      timeoutMs: timeoutMs
    };

    try {
      if (global.__mellowBridge && typeof global.__mellowBridge.postHttpRequest === 'function') {
        global.__mellowBridge.postHttpRequest(JSON.stringify(payload));
      } else {
        if (state.timer && typeof global.clearTimeout === 'function') {
          global.clearTimeout(state.timer);
        }
        delete _pendingRequests[reqId];
        if (!state.cancelled) {
          try {
            state.callback(new Error('HTTP bridge is unavailable in sandbox'), null, null);
          } catch (_) {}
        }
      }
    } catch (err) {
      if (state.timer && typeof global.clearTimeout === 'function') {
        global.clearTimeout(state.timer);
      }
      delete _pendingRequests[reqId];
      if (!state.cancelled) {
        try {
          state.callback(err instanceof Error ? err : new Error(String(err)), null, null);
        } catch (_) {}
      }
    }

    return function cancelRequest() {
      state.cancelled = true;
      if (state.timer && typeof global.clearTimeout === 'function') {
        global.clearTimeout(state.timer);
      }
      delete _pendingRequests[reqId];
    };
  }

  global.__mellowDeliverHttpResponse = function(rawResp) {
    var respObj = rawResp;
    if (typeof rawResp === 'string') {
      try {
        respObj = JSON.parse(rawResp);
      } catch (e) {
        return;
      }
    }
    if (!respObj || !respObj.requestId) return;
    var reqId = String(respObj.requestId);
    var state = _pendingRequests[reqId];
    if (!state) return;
    delete _pendingRequests[reqId];
    if (state.timer && typeof global.clearTimeout === 'function') {
      global.clearTimeout(state.timer);
    }
    if (state.cancelled) return;

    if (respObj.error) {
      try {
        state.callback(new Error(String(respObj.error)), null, null);
      } catch (_) {}
      return;
    }

    var statusCode = Number(respObj.statusCode || 0);
    var lowerHeaders = _lowerHeaderKeys(respObj.headers);
    var rawBody = respObj.body == null ? '' : String(respObj.body);
    var parsedBody = rawBody;
    var ctype = lowerHeaders['content-type'] || '';
    var trimmed = rawBody.trim();
    if (ctype.indexOf('json') !== -1 || trimmed.charAt(0) === '{' || trimmed.charAt(0) === '[') {
      try {
        parsedBody = JSON.parse(rawBody);
      } catch (_) {
        parsedBody = rawBody;
      }
    }
    var response = {
      statusCode: statusCode,
      statusMessage: '',
      headers: lowerHeaders,
      body: parsedBody,
      raw: rawBody
    };
    try {
      state.callback(null, response, parsedBody);
    } catch (_) {}
  };
  global.__mellowOnHttpResponse = global.__mellowDeliverHttpResponse;

  // =========================================================================
  // 7. 统一 action 执行入口 (__mellowInvokeAction)
  // =========================================================================

  global.__mellowInvokeAction = function(source, action, infoJson, callId) {
    var parsedInfo = infoJson;
    if (typeof infoJson === 'string') {
      try {
        parsedInfo = JSON.parse(infoJson);
      } catch (_) {
        parsedInfo = {};
      }
    } else if (!parsedInfo || typeof parsedInfo !== 'object') {
      parsedInfo = {};
    }

    function finish(resultObj) {
      if (callId !== undefined && callId !== null && callId !== '') {
        if (global.__mellowBridge && typeof global.__mellowBridge.onActionResult === 'function') {
          global.__mellowBridge.onActionResult(String(callId), JSON.stringify(resultObj));
        }
      }
      return resultObj;
    }

    if (_requestHandlers.length === 0) {
      return Promise.resolve(finish({
        ok: false,
        error: 'Script did not register EVENT_NAMES.request handler'
      }));
    }

    var handler = _requestHandlers[_requestHandlers.length - 1];
    try {
      var ret = handler({
        source: String(source || ''),
        action: String(action || ''),
        info: parsedInfo
      });
      return Promise.resolve(ret).then(function(data) {
        return finish({
          ok: data !== undefined && data !== null && data !== '',
          data: data,
          error: (data === undefined || data === null || data === '') ? 'Empty action result' : null
        });
      }, function(err) {
        return finish({
          ok: false,
          error: err && err.message ? err.message : String(err)
        });
      });
    } catch (err) {
      return Promise.resolve(finish({
        ok: false,
        error: err && err.message ? err.message : String(err)
      }));
    }
  };

  global.__mellowGetInitedData = function() {
    return _initedPayload;
  };

  // =========================================================================
  // 8. 挂载 globalThis.lx 与基础 Buffer 兼容垫片
  // =========================================================================

  var lxObject = {
    EVENT_NAMES: EVENT_NAMES,
    version: '$lxApiVersion',
    env: currentEnv,
    currentScriptInfo: currentScriptInfo,
    on: lxOn,
    send: lxSend,
    request: lxRequest,
    utils: {
      buffer: {
        from: toUint8,
        bufToString: bufToString
      },
      crypto: {
        md5: md5,
        randomBytes: randomBytes,
        aesEncrypt: aesEncrypt,
        rsaEncrypt: rsaEncrypt
      }
    }
  };

  global.lx = lxObject;

  if (typeof global.Buffer === 'undefined') {
    global.Buffer = {
      from: toUint8,
      isBuffer: function(obj) {
        return obj instanceof Uint8Array;
      },
      concat: function(list, totalLength) {
        var total = 0;
        for (var i = 0; i < list.length; i++) total += list[i].length;
        if (typeof totalLength === 'number' && totalLength >= 0) total = totalLength;
        var merged = new Uint8Array(total);
        var offset = 0;
        for (var j = 0; j < list.length && offset < total; j++) {
          var chunk = toUint8(list[j]);
          var copyLen = Math.min(chunk.length, total - offset);
          merged.set(chunk.subarray(0, copyLen), offset);
          offset += copyLen;
        }
        return attachBufferHelpers(merged);
      }
    };
  }
})(typeof globalThis !== 'undefined' ? globalThis : this);
''';
  }
}
