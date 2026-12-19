import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'player_backend.dart';

// ============================================================================
// Web Audio API & HTMLAudioElement 轻量级 JS Interop 包装 (兼容 Dart >=3.0.0)
// ============================================================================

@JS('document')
external JSObject get _jsDocument;

@JS('navigator')
external JSObject get _jsNavigator;

class _JsParam {
  final JSObject _raw;
  const _JsParam(this._raw);

  void setValue(num v) => _raw.setProperty('value'.toJS, v.toJS);

  void setTargetAtTime(num target, num startTime, num timeConstant) {
    _raw.callMethod(
      'setTargetAtTime'.toJS,
      target.toJS,
      startTime.toJS,
      timeConstant.toJS,
    );
  }
}

class _JsAudioElement {
  final JSObject raw;
  const _JsAudioElement(this.raw);

  set src(String value) => raw.setProperty('src'.toJS, value.toJS);

  set crossOrigin(String? value) =>
      raw.setProperty('crossOrigin'.toJS, value?.toJS);

  set volume(num value) => raw.setProperty('volume'.toJS, value.toJS);

  set currentTime(num value) => raw.setProperty('currentTime'.toJS, value.toJS);

  double get currentTime {
    final v = raw.getProperty('currentTime'.toJS);
    return v != null && v.isAHelperNumber ? (v as JSNumber).toDartDouble : 0.0;
  }

  double get sampleRate {
    final v = raw.getProperty('sampleRate'.toJS);
    final sr = v != null && v.isAHelperNumber ? (v as JSNumber).toDartDouble : 44100.0;
    return sr > 100.0 ? sr : 44100.0;
  }

  double get duration {
    final v = raw.getProperty('duration'.toJS);
    return v != null && v.isAHelperNumber ? (v as JSNumber).toDartDouble : 0.0;
  }

  Future<void> play() async {
    final res = raw.callMethod('play'.toJS);
    if (res != null && !res.isUndefinedOrNull) {
      await (res as JSPromise<JSAny?>).toDart;
    }
  }

  void pause() => raw.callMethod('pause'.toJS);
  void load() => raw.callMethod('load'.toJS);
  void removeAttribute(String name) =>
      raw.callMethod('removeAttribute'.toJS, name.toJS);

  void addEventListener(String type, JSFunction listener) =>
      raw.callMethod('addEventListener'.toJS, type.toJS, listener);

  void removeEventListener(String type, JSFunction listener) =>
      raw.callMethod('removeEventListener'.toJS, type.toJS, listener);
}

extension _JSAnyCheck on JSAny {
  bool get isAHelperNumber => typeofEquals('number');
  bool get isAHelperObject => typeofEquals('object') && !isUndefinedOrNull;
}

class _JsAudioNode {
  final JSObject raw;
  const _JsAudioNode(this.raw);

  void connect(JSObject destination, [int? outputIndex, int? inputIndex]) {
    if (outputIndex != null && inputIndex != null) {
      raw.callMethod(
        'connect'.toJS,
        destination,
        outputIndex.toJS,
        inputIndex.toJS,
      );
    } else {
      raw.callMethod('connect'.toJS, destination);
    }
  }
}

class _JsBiquadFilterNode extends _JsAudioNode {
  const _JsBiquadFilterNode(super.raw);

  set type(String value) => raw.setProperty('type'.toJS, value.toJS);
  _JsParam get frequency => _JsParam(raw.getProperty('frequency'.toJS) as JSObject);
  _JsParam get q => _JsParam(raw.getProperty('Q'.toJS) as JSObject);
  _JsParam get gain => _JsParam(raw.getProperty('gain'.toJS) as JSObject);
}

class _JsGainNode extends _JsAudioNode {
  const _JsGainNode(super.raw);
  _JsParam get gain => _JsParam(raw.getProperty('gain'.toJS) as JSObject);
}

class _JsStereoPannerNode extends _JsAudioNode {
  const _JsStereoPannerNode(super.raw);
  _JsParam get pan => _JsParam(raw.getProperty('pan'.toJS) as JSObject);
}

class _JsDynamicsCompressorNode extends _JsAudioNode {
  const _JsDynamicsCompressorNode(super.raw);
  _JsParam get threshold => _JsParam(raw.getProperty('threshold'.toJS) as JSObject);
  _JsParam get knee => _JsParam(raw.getProperty('knee'.toJS) as JSObject);
  _JsParam get ratio => _JsParam(raw.getProperty('ratio'.toJS) as JSObject);
  _JsParam get attack => _JsParam(raw.getProperty('attack'.toJS) as JSObject);
  _JsParam get release => _JsParam(raw.getProperty('release'.toJS) as JSObject);
}

class _JsAudioContext {
  final JSObject raw;
  const _JsAudioContext(this.raw);

  double get currentTime {
    final v = raw.getProperty('currentTime'.toJS);
    return v != null && v.isAHelperNumber ? (v as JSNumber).toDartDouble : 0.0;
  }

  double get sampleRate {
    final v = raw.getProperty('sampleRate'.toJS);
    final sr = v != null && v.isAHelperNumber ? (v as JSNumber).toDartDouble : 44100.0;
    return sr > 100.0 ? sr : 44100.0;
  }

  String get state {
    final v = raw.getProperty('state'.toJS);
    return v != null && v.typeofEquals('string')
        ? (v as JSString).toDart
        : '';
  }

  JSObject get destination => raw.getProperty('destination'.toJS) as JSObject;

  Future<void> resume() async {
    final res = raw.callMethod('resume'.toJS);
    if (res != null && !res.isUndefinedOrNull) {
      await (res as JSPromise<JSAny?>).toDart;
    }
  }

  Future<void> close() async {
    final res = raw.callMethod('close'.toJS);
    if (res != null && !res.isUndefinedOrNull) {
      await (res as JSPromise<JSAny?>).toDart;
    }
  }

  _JsAudioNode createMediaElementSource(_JsAudioElement el) {
    final node = raw.callMethod('createMediaElementSource'.toJS, el.raw);
    return _JsAudioNode(node as JSObject);
  }

  _JsBiquadFilterNode createBiquadFilter() {
    final node = raw.callMethod('createBiquadFilter'.toJS);
    return _JsBiquadFilterNode(node as JSObject);
  }

  _JsGainNode createGain() {
    final node = raw.callMethod('createGain'.toJS);
    return _JsGainNode(node as JSObject);
  }

  _JsStereoPannerNode createStereoPanner() {
    final node = raw.callMethod('createStereoPanner'.toJS);
    return _JsStereoPannerNode(node as JSObject);
  }

  _JsAudioNode createChannelSplitter(int count) {
    final node = raw.callMethod('createChannelSplitter'.toJS, count.toJS);
    return _JsAudioNode(node as JSObject);
  }

  _JsAudioNode createChannelMerger(int count) {
    final node = raw.callMethod('createChannelMerger'.toJS, count.toJS);
    return _JsAudioNode(node as JSObject);
  }

  _JsDynamicsCompressorNode createDynamicsCompressor() {
    final node = raw.callMethod('createDynamicsCompressor'.toJS);
    return _JsDynamicsCompressorNode(node as JSObject);
  }
}

/// Web 原生实时音频 DSP 后端
///
/// 基于浏览器 Web Audio API 构建实时音频滤镜链：
/// HTMLAudioElement -> MediaElementAudioSourceNode
///   -> 10 × BiquadFilterNode (31Hz..16kHz Peaking EQ)
///   -> BiquadFilterNode (80Hz LowShelf 低音增强)
///   -> Preamp GainNode (64 点实测频响 + 1024 步脉冲 L1 感知 Auto-Preamp 前置防削顶补偿)
///   -> ChannelSplitter + Mid-Side 等功率立体声扩宽矩阵 + ChannelMerger + StereoPannerNode
///   -> DynamicsCompressorNode (-1.5 dBFS 硬拐点真峰值防削顶护栏，65ms 释放)
///   -> Master GainNode -> AudioContext.destination
class WebAudioDspBackend implements NativeMediaEventBackend {
  static bool get isSupported => true;

  static const List<double> _bandFrequencies = [
    31.0,
    62.0,
    125.0,
    250.0,
    500.0,
    1000.0,
    2000.0,
    4000.0,
    8000.0,
    16000.0,
  ];

  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _playingController = StreamController<bool>.broadcast();
  final _completeController = StreamController<void>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  final _mediaButtonController = StreamController<String>.broadcast();
  final _seekToController = StreamController<Duration>.broadcast();

  _JsAudioContext? _audioCtx;
  _JsAudioElement? _dspAudio;
  _JsAudioElement? _plainAudio;
  bool _usePlainFallback = false;

  // Web Audio DSP 节点引用
  final List<_JsBiquadFilterNode> _eqNodes = [];
  _JsBiquadFilterNode? _bassShelfNode;
  _JsGainNode? _preampGainNode;
  _JsGainNode? _msDirectLNode;
  _JsGainNode? _msCrossRtoLNode;
  _JsGainNode? _msDirectRNode;
  _JsGainNode? _msCrossLtoRNode;
  _JsStereoPannerNode? _stereoPannerNode;
  _JsDynamicsCompressorNode? _compressorNode;
  _JsGainNode? _masterGainNode;

  // 当前缓存状态
  bool _fxEnabled = true;
  List<double> _bandGainsDb = List<double>.filled(10, 0.0);
  double _bassBoost = 0.0;
  double _spatializer = 0.0;
  double _volume = 0.85;
  String _currentUri = '';
  bool _isDisposed = false;
  bool _mediaSessionBound = false;

  // 事件监听器引用（用于 dispose 时清理释放）
  final List<(_JsAudioElement, String, JSFunction)> _boundListeners = [];

  WebAudioDspBackend() {
    _bindBrowserMediaSessionOnce();
  }

  @override
  Stream<Duration> get onPositionChanged => _positionController.stream;

  @override
  Stream<Duration> get onDurationChanged => _durationController.stream;

  @override
  Stream<bool> get onPlayingChanged => _playingController.stream;

  @override
  Stream<void> get onPlayerComplete => _completeController.stream;

  @override
  Stream<String> get onPlaybackError => _errorController.stream;

  @override
  Stream<String> get onMediaButton => _mediaButtonController.stream;

  @override
  Stream<Duration> get onSeekTo => _seekToController.stream;

  _JsAudioElement? get _activeAudio =>
      _usePlainFallback ? _plainAudio : _dspAudio;

  void _ensureAudioPipelineInitialized() {
    if (_dspAudio != null) return;

    final dspEl = _createAudioElement(withCors: true);
    final plainEl = _createAudioElement(withCors: false);
    _dspAudio = dspEl;
    _plainAudio = plainEl;

    _attachAudioEvents(dspEl, isDspElement: true);
    _attachAudioEvents(plainEl, isDspElement: false);

    try {
      final ctx = _createWebAudioContext();
      if (ctx != null) {
        _audioCtx = ctx;
        _buildDspGraph(ctx, dspEl);
        _applyDspParametersToNodes();
      } else {
        _usePlainFallback = true;
      }
    } catch (_) {
      _usePlainFallback = true;
    }
  }

  _JsAudioElement _createAudioElement({required bool withCors}) {
    final elObj =
        _jsDocument.callMethod('createElement'.toJS, 'audio'.toJS) as JSObject;
    final el = _JsAudioElement(elObj);
    if (withCors) {
      el.crossOrigin = 'anonymous';
    }
    elObj.setProperty('preload'.toJS, 'auto'.toJS);
    return el;
  }

  _JsAudioContext? _createWebAudioContext() {
    final ctor = globalContext.getProperty('AudioContext'.toJS) ??
        globalContext.getProperty('webkitAudioContext'.toJS);
    if (ctor == null || ctor.isUndefinedOrNull) return null;
    final ctxObj = (ctor as JSFunction).callAsConstructor<JSObject>();
    return _JsAudioContext(ctxObj);
  }

  void _buildDspGraph(_JsAudioContext ctx, _JsAudioElement audioEl) {
    final source = ctx.createMediaElementSource(audioEl);
    _JsAudioNode tail = source;

    // 1. 10 频段 Peaking BiquadFilterNode
    _eqNodes.clear();
    for (final freq in _bandFrequencies) {
      final filter = ctx.createBiquadFilter();
      filter.type = 'peaking';
      filter.frequency.setValue(freq);
      filter.q.setValue(1.15);
      filter.gain.setValue(0.0);
      tail.connect(filter.raw);
      tail = filter;
      _eqNodes.add(filter);
    }

    // 2. 低音搁架滤波 (80Hz Low-Shelf)
    final lowShelf = ctx.createBiquadFilter();
    lowShelf.type = 'lowshelf';
    lowShelf.frequency.setValue(80.0);
    lowShelf.gain.setValue(0.0);
    tail.connect(lowShelf.raw);
    tail = lowShelf;
    _bassShelfNode = lowShelf;

    // 3. 自动前置增益补偿节点
    final preamp = ctx.createGain();
    preamp.gain.setValue(1.0);
    tail.connect(preamp.raw);
    tail = preamp;
    _preampGainNode = preamp;

    // 4. Mid-Side 3D 环绕立体声扩宽矩阵 + StereoPannerNode
    try {
      final splitter = ctx.createChannelSplitter(2);
      final merger = ctx.createChannelMerger(2);

      final directL = ctx.createGain();
      final crossRtoL = ctx.createGain();
      final directR = ctx.createGain();
      final crossLtoR = ctx.createGain();

      directL.gain.setValue(1.0);
      crossRtoL.gain.setValue(0.0);
      directR.gain.setValue(1.0);
      crossLtoR.gain.setValue(0.0);

      tail.connect(splitter.raw);
      splitter.connect(directL.raw, 0, 0);
      splitter.connect(crossLtoR.raw, 0, 0);
      splitter.connect(directR.raw, 1, 0);
      splitter.connect(crossRtoL.raw, 1, 0);

      directL.connect(merger.raw, 0, 0);
      crossRtoL.connect(merger.raw, 0, 0);
      directR.connect(merger.raw, 0, 1);
      crossLtoR.connect(merger.raw, 0, 1);

      _msDirectLNode = directL;
      _msCrossRtoLNode = crossRtoL;
      _msDirectRNode = directR;
      _msCrossLtoRNode = crossLtoR;
      tail = merger;
    } catch (_) {
      // 浏览器通道分离节点受限时安全旁路 M/S 矩阵
    }

    try {
      final panner = ctx.createStereoPanner();
      panner.pan.setValue(0.0);
      tail.connect(panner.raw);
      tail = panner;
      _stereoPannerNode = panner;
    } catch (_) {}

    // 5. 透明硬拐点峰值护栏（-1.5 dBFS / 20:1 抗过冲，65ms 释放）
    final compressor = ctx.createDynamicsCompressor();
    compressor.threshold.setValue(-1.5);
    compressor.knee.setValue(0.0);
    compressor.ratio.setValue(20.0);
    compressor.attack.setValue(0.001);
    compressor.release.setValue(0.065);
    tail.connect(compressor.raw);
    tail = compressor;
    _compressorNode = compressor;

    // 6. 主输出音量节点 -> destination
    final masterGain = ctx.createGain();
    masterGain.gain.setValue(_volume);
    tail.connect(masterGain.raw);
    masterGain.connect(ctx.destination);
    _masterGainNode = masterGain;

    // DSP 路径音量由 masterGain 控制，audio 元素本体固定满载避免二次衰减
    audioEl.volume = 1.0;
  }

  void _attachAudioEvents(_JsAudioElement el, {required bool isDspElement}) {
    void bind(String event, void Function() handler) {
      final jsFn = (() {
        if (_isDisposed) return;
        handler();
      }).toJS;
      el.addEventListener(event, jsFn);
      _boundListeners.add((el, event, jsFn));
    }

    bool isCurrentActive() {
      return isDspElement ? !_usePlainFallback : _usePlainFallback;
    }

    bind('timeupdate', () {
      if (!isCurrentActive()) return;
      final t = el.currentTime;
      if (t.isFinite && t >= 0) {
        _positionController.add(Duration(milliseconds: (t * 1000).round()));
      }
    });

    void emitDuration() {
      if (!isCurrentActive()) return;
      final d = el.duration;
      if (d.isFinite && d > 0) {
        _durationController.add(Duration(milliseconds: (d * 1000).round()));
      }
    }

    bind('loadedmetadata', emitDuration);
    bind('durationchange', emitDuration);

    bind('play', () {
      if (!isCurrentActive()) return;
      _playingController.add(true);
    });

    bind('pause', () {
      if (!isCurrentActive()) return;
      _playingController.add(false);
    });

    bind('ended', () {
      if (!isCurrentActive()) return;
      _playingController.add(false);
      _completeController.add(null);
    });

    bind('error', () {
      if (!isCurrentActive()) return;
      // 若带 crossOrigin='anonymous' 的音频元素被外链 CDN 拒绝，自动降级为无 CORS 普通播放
      if (isDspElement && !_usePlainFallback && _currentUri.isNotEmpty) {
        _fallbackToPlainAudio(_currentUri);
        return;
      }
      _playingController.add(false);
      _errorController.add('Web 音频加载或解码失败: $_currentUri');
    });
  }

  void _fallbackToPlainAudio(String uri) {
    final dsp = _dspAudio;
    final plain = _plainAudio;
    if (plain == null) return;

    try {
      dsp?.pause();
    } catch (_) {}

    _usePlainFallback = true;
    plain.removeAttribute('crossorigin');
    plain.volume = _volume;
    plain.src = uri;
    plain.load();
    plain.play().catchError((Object err) {
      if (!_isDisposed) {
        _playingController.add(false);
        _errorController.add('Web 音频回退播放失败: $err');
      }
    });
  }

  @override
  Future<void> play(String uri, {Map<String, String>? headers}) async {
    if (_isDisposed) return;
    _ensureAudioPipelineInitialized();

    final trimmed = uri.trim();
    if (trimmed.isEmpty) {
      _errorController.add('音频直链为空');
      return;
    }

    _currentUri = trimmed;
    _usePlainFallback = (_audioCtx == null);

    try {
      if (_usePlainFallback) {
        _dspAudio?.pause();
      } else {
        _plainAudio?.pause();
      }
    } catch (_) {}

    await _resumeAudioContextIfNeeded();

    final el = _activeAudio;
    if (el == null) return;

    if (_usePlainFallback) {
      el.volume = _volume;
    } else {
      el.volume = 1.0;
      _dspAudio?.crossOrigin = 'anonymous';
    }

    el.src = trimmed;
    el.load();

    try {
      await el.play();
    } catch (e) {
      if (!_usePlainFallback && _currentUri == trimmed) {
        _fallbackToPlainAudio(trimmed);
      } else {
        _playingController.add(false);
        _errorController.add('Web 播放受限或加载失败: $e');
      }
    }
  }

  @override
  Future<void> pause() async {
    if (_isDisposed) return;
    try {
      _activeAudio?.pause();
    } catch (_) {}
  }

  @override
  Future<void> resume() async {
    if (_isDisposed) return;
    await _resumeAudioContextIfNeeded();
    final el = _activeAudio;
    if (el == null) return;
    try {
      await el.play();
    } catch (e) {
      _errorController.add('恢复播放失败: $e');
    }
  }

  Future<void> stop() async {
    if (_isDisposed) return;
    try {
      _activeAudio?.pause();
      if (_activeAudio != null) {
        _activeAudio!.currentTime = 0;
      }
    } catch (_) {}
    _playingController.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    if (_isDisposed) return;
    final el = _activeAudio;
    if (el == null) return;
    final targetSec = math.max(0.0, position.inMilliseconds / 1000.0);
    try {
      el.currentTime = targetSec;
      _positionController.add(position);
    } catch (_) {}
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    if (_isDisposed) return;
    final ctx = _audioCtx;
    if (!_usePlainFallback && ctx != null && _masterGainNode != null) {
      _masterGainNode!.gain.setTargetAtTime(_volume, ctx.currentTime, 0.015);
    } else if (_plainAudio != null) {
      _plainAudio!.volume = _volume;
    }
  }

  @override
  Future<void> applyAudioEffects({
    required bool enabled,
    required List<double> bandGainsDb,
    required double bassBoost,
    required double spatializer,
  }) async {
    _fxEnabled = enabled;
    _bandGainsDb = List<double>.generate(
      10,
      (i) => (i < bandGainsDb.length ? bandGainsDb[i] : 0.0).clamp(-12.0, 12.0),
    );
    _bassBoost = bassBoost.clamp(0.0, 1.0);
    _spatializer = spatializer.clamp(0.0, 1.0);

    _applyDspParametersToNodes();
  }

  void _applyDspParametersToNodes() {
    final ctx = _audioCtx;
    if (ctx == null || _eqNodes.length < 10) return;
    final now = ctx.currentTime;
    const tc = 0.015;

    // 1. 10 频段 EQ
    bool allBandsFlat = true;
    for (int i = 0; i < 10; i++) {
      final gain = _fxEnabled ? _bandGainsDb[i] : 0.0;
      if (gain.abs() >= 0.05) {
        allBandsFlat = false;
      }
      _eqNodes[i].gain.setTargetAtTime(gain, now, tc);
    }

    // 2. 低音搁架增强 (0..+4.5 dB @ 80Hz)
    final bassDb = (_fxEnabled && _bassBoost >= 0.01) ? _bassBoost * 4.5 : 0.0;
    _bassShelfNode?.gain.setTargetAtTime(bassDb, now, tc);

    // 3. Mid-Side 3D 环绕扩宽矩阵参数（人声 Mid 固定 1.0 零衰减，等功率归一化）
    final hasActiveSpatial = _fxEnabled && _spatializer >= 0.01;
    const rawMid = 1.0;
    final rawSide = hasActiveSpatial ? (1.0 + _spatializer * 0.24) : 1.0;
    final msNorm = hasActiveSpatial
        ? (1.0 / math.sqrt(0.5 * (rawMid * rawMid + rawSide * rawSide)))
        : 1.0;
    final midGain = rawMid * msNorm;
    final sideGain = rawSide * msNorm;

    // 4. Impulse-Aware Auto-Preamp（64 点频响 + 1024 步脉冲 L1 振铃上界，无音效时 1.0 零衰减直通）
    final hasAnyFx = _fxEnabled && (!allBandsFlat || bassDb > 0.0 || hasActiveSpatial);
    final preampLinear = hasAnyFx
        ? _computeAutoPreampLinear(
            sampleRate: ctx.sampleRate,
            bassDb: bassDb,
            effSideGain: hasActiveSpatial ? sideGain : 1.0,
          )
        : 1.0;
    _preampGainNode?.gain.setTargetAtTime(preampLinear, now, tc);

    // 5. 下发 Mid-Side 矩阵
    final direct = 0.5 * (midGain + sideGain);
    final cross = 0.5 * (midGain - sideGain);
    _msDirectLNode?.gain.setTargetAtTime(direct, now, tc);
    _msDirectRNode?.gain.setTargetAtTime(direct, now, tc);
    _msCrossRtoLNode?.gain.setTargetAtTime(cross, now, tc);
    _msCrossLtoRNode?.gain.setTargetAtTime(cross, now, tc);

    // 6. 立体声平衡归中
    _stereoPannerNode?.pan.setTargetAtTime(0.0, now, tc);

    // 7. 始终保持 -1.5 dBFS 硬拐点透明峰值护栏防削顶
    _compressorNode?.threshold.setTargetAtTime(-1.5, now, tc);
  }

  /// 在 25Hz..min(20kHz, 0.46*fs) 对数均匀采样 64 点并运行 1024 步单位脉冲 L1 累加，
  /// 计算 Impulse-Aware Auto-Preamp（与 Android/Apple/Windows 原生端数学公式 100% 对齐）
  double _computeAutoPreampLinear({
    required double sampleRate,
    required double bassDb,
    required double effSideGain,
  }) {
    final fs = sampleRate.clamp(8000.0, 384000.0);
    final nyquistSafeLimit = fs * 0.46;
    const fMin = 25.0;
    final fMax = math.max(fMin * 2.0, math.min(20000.0, nyquistSafeLimit));
    final logRatio = math.log(fMax / fMin);

    final stages = <({double b0, double b1, double b2, double a1, double a2})>[];
    for (int i = 0; i < 10; i++) {
      final gainDb = _bandGainsDb[i];
      final fc = _bandFrequencies[i];
      if (gainDb.abs() < 0.05 || fc >= nyquistSafeLimit) continue;
      final a = math.pow(10.0, gainDb / 40.0).toDouble();
      final w0 = 2.0 * math.pi * fc / fs;
      final cosW0 = math.cos(w0);
      final alpha = math.sin(w0) / (2.0 * 1.15);
      final a0 = 1.0 + alpha / a;
      stages.add((
        b0: (1.0 + alpha * a) / a0,
        b1: (-2.0 * cosW0) / a0,
        b2: (1.0 - alpha * a) / a0,
        a1: (-2.0 * cosW0) / a0,
        a2: (1.0 - alpha / a) / a0,
      ));
    }

    if (bassDb > 0.0 && 80.0 < nyquistSafeLimit) {
      // Web Audio API BiquadFilterNode lowshelf 默认斜率 S = 1.0
      final a = math.pow(10.0, bassDb / 40.0).toDouble();
      final w0 = 2.0 * math.pi * 80.0 / fs;
      final cosW0 = math.cos(w0);
      final sinW0 = math.sin(w0);
      final alpha = (sinW0 * 0.5) * math.sqrt(2.0);
      final twoSqrtAAlpha = 2.0 * math.sqrt(a) * alpha;
      final a0 = (a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha;
      stages.add((
        b0: (a * ((a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha)) / a0,
        b1: (2.0 * a * ((a - 1.0) - (a + 1.0) * cosW0)) / a0,
        b2: (a * ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha)) / a0,
        a1: (-2.0 * ((a - 1.0) + (a + 1.0) * cosW0)) / a0,
        a2: ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha) / a0,
      ));
    }

    // 1. 64 点对数频率扫描稳态峰值 gInf
    double maxMagSq = 1.0;
    for (int k = 0; k < 64; k++) {
      final fk = fMin * math.exp(logRatio * (k / 63.0));
      final w = 2.0 * math.pi * fk / fs;
      final cosW = math.cos(w);
      final sinW = math.sin(w);
      final cos2W = math.cos(2.0 * w);
      final sin2W = math.sin(2.0 * w);
      double magSq = 1.0;

      for (final s in stages) {
        final numRe = s.b0 + s.b1 * cosW + s.b2 * cos2W;
        final numIm = -(s.b1 * sinW + s.b2 * sin2W);
        final denRe = 1.0 + s.a1 * cosW + s.a2 * cos2W;
        final denIm = -(s.a1 * sinW + s.a2 * sin2W);
        final denMagSq = math.max(1e-12, denRe * denRe + denIm * denIm);
        magSq *= (numRe * numRe + numIm * numIm) / denMagSq;
      }
      if (magSq > maxMagSq) {
        maxMagSq = magSq;
      }
    }
    final gInf = math.max(1.0, math.sqrt(maxMagSq));

    // 2. 1024 步单样本单位脉冲响应 L1 范数累加 gL1
    final z1 = List<double>.filled(stages.length, 0.0);
    final z2 = List<double>.filled(stages.length, 0.0);
    double l1Sum = 0.0;
    for (int i = 0; i < 1024; i++) {
      double x = i == 0 ? 1.0 : 0.0;
      for (int sIdx = 0; sIdx < stages.length; sIdx++) {
        final s = stages[sIdx];
        final y = s.b0 * x + z1[sIdx];
        z1[sIdx] = s.b1 * x - s.a1 * y + z2[sIdx];
        z2[sIdx] = s.b2 * x - s.a2 * y;
        x = y;
      }
      l1Sum += x.abs();
    }
    final gL1 = math.max(1.0, l1Sum);

    // 3. 混合峰值与振铃安全前级（与四端原生公式完全一致）
    final effGain =
        math.max(gInf, 0.65 * gInf + 0.35 * gL1) * math.max(1.0, effSideGain);
    return math.min(1.0, 0.85 / effGain);
  }

  Future<void> _resumeAudioContextIfNeeded() async {
    final ctx = _audioCtx;
    if (ctx == null) return;
    try {
      if (ctx.state == 'suspended') {
        await ctx.resume();
      }
    } catch (_) {}
  }

  // ==========================================================================
  // 浏览器原生 navigator.mediaSession 同步
  // ==========================================================================

  void _bindBrowserMediaSessionOnce() {
    if (_mediaSessionBound) return;
    _mediaSessionBound = true;
    try {
      final ms = _jsNavigator.getProperty('mediaSession'.toJS);
      if (ms == null || ms.isUndefinedOrNull) return;
      final msObj = ms as JSObject;

      void setAction(String actionName, void Function(JSObject? details) cb) {
        try {
          msObj.callMethod(
            'setActionHandler'.toJS,
            actionName.toJS,
            ((JSAny? details) {
              if (_isDisposed) return;
              cb(details != null && details.isAHelperObject
                  ? details as JSObject
                  : null);
            }).toJS,
          );
        } catch (_) {}
      }

      setAction('play', (_) => _mediaButtonController.add('play'));
      setAction('pause', (_) => _mediaButtonController.add('pause'));
      setAction('nexttrack', (_) => _mediaButtonController.add('next'));
      setAction('previoustrack', (_) => _mediaButtonController.add('previous'));
      setAction('stop', (_) => _mediaButtonController.add('stop'));
      setAction('seekto', (details) {
        if (details == null) return;
        final seekTime = details.getProperty('seekTime'.toJS);
        if (seekTime != null && seekTime.isAHelperNumber) {
          final msVal = ((seekTime as JSNumber).toDartDouble * 1000).round();
          if (msVal >= 0) {
            _seekToController.add(Duration(milliseconds: msVal));
          }
        }
      });
    } catch (_) {}
  }

  @override
  Future<void> updateNowPlayingMetadata({
    required String trackId,
    required String title,
    required String artist,
    required String album,
    required String coverUrl,
    required int durationMs,
    required int positionMs,
    required bool isPlaying,
  }) async {
    if (_isDisposed) return;
    try {
      final ms = _jsNavigator.getProperty('mediaSession'.toJS);
      if (ms == null || ms.isUndefinedOrNull) return;
      final msObj = ms as JSObject;

      final metaCtor = globalContext.getProperty('MediaMetadata'.toJS);
      if (metaCtor != null && !metaCtor.isUndefinedOrNull) {
        final initObj = JSObject();
        initObj.setProperty('title'.toJS, title.toJS);
        initObj.setProperty('artist'.toJS, artist.toJS);
        initObj.setProperty('album'.toJS, album.toJS);
        if (coverUrl.trim().isNotEmpty) {
          final art = JSObject();
          art.setProperty('src'.toJS, coverUrl.toJS);
          art.setProperty('sizes'.toJS, '512x512'.toJS);
          final arrayCtor = globalContext.getProperty('Array'.toJS);
          if (arrayCtor != null && !arrayCtor.isUndefinedOrNull) {
            final artList = (arrayCtor as JSObject).callMethod('of'.toJS, art);
            initObj.setProperty('artwork'.toJS, artList);
          }
        }
        final metadata =
            (metaCtor as JSFunction).callAsConstructor<JSObject>(initObj);
        msObj.setProperty('metadata'.toJS, metadata);
      }

      msObj.setProperty(
        'playbackState'.toJS,
        (isPlaying ? 'playing' : 'paused').toJS,
      );

      if (durationMs > 0) {
        final durSec = durationMs / 1000.0;
        final posSec = math.min(durSec, math.max(0.0, positionMs / 1000.0));
        final posState = JSObject();
        posState.setProperty('duration'.toJS, durSec.toJS);
        posState.setProperty('playbackRate'.toJS, (isPlaying ? 1.0 : 0.0).toJS);
        posState.setProperty('position'.toJS, posSec.toJS);
        msObj.callMethod('setPositionState'.toJS, posState);
      }
    } catch (_) {}
  }

  @override
  Future<void> updateLyricLine(String lyric) async {}

  @override
  Future<void> clearNowPlaying() async {
    try {
      final ms = _jsNavigator.getProperty('mediaSession'.toJS);
      if (ms != null && !ms.isUndefinedOrNull) {
        final msObj = ms as JSObject;
        msObj.setProperty('metadata'.toJS, null);
        msObj.setProperty('playbackState'.toJS, 'none'.toJS);
      }
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;

    for (final (el, evt, fn) in _boundListeners) {
      try {
        el.removeEventListener(evt, fn);
      } catch (_) {}
    }
    _boundListeners.clear();

    try {
      _dspAudio?.pause();
      _plainAudio?.pause();
      await _audioCtx?.close();
    } catch (_) {}

    await _positionController.close();
    await _durationController.close();
    await _playingController.close();
    await _completeController.close();
    await _errorController.close();
    await _mediaButtonController.close();
    await _seekToController.close();
  }
}
