import 'dart:async';
import 'package:flutter/foundation.dart';
import '../storage/storage_service.dart';

/// 均衡器预设风格
enum EqualizerPreset {
  flat('原声直通 (Flat)'),
  bassBoost('澎湃低音 (Bass Boost)'),
  clearVocal('通透人声 (Clear Vocal)'),
  warmJazz('温润爵士 (Warm Jazz)'),
  spatial3d('全景声场 (Spatial 3D)'),
  electronic('纯享电音 (Electronic)'),
  rock('现场摇滚 (Rock)'),
  classical('沉浸古典 (Classical)'),
  custom('自定义调校 (Custom)');

  final String label;
  const EqualizerPreset(this.label);
}

/// 全平台实时音效下发回调签名
typedef AudioEffectsSyncCallback = Future<void> Function({
  required bool enabled,
  required List<double> bandGainsDb,
  required double bassBoost,
  required double spatializer,
});

/// 声学 10 频段硬件均衡器管理服务
class EqualizerManager extends ChangeNotifier {
  static final EqualizerManager instance = EqualizerManager._internal();

  static const String _keyBassBoost = 'mellow_equalizer_bass_boost';
  static const String _keySpatializer = 'mellow_equalizer_spatializer';

  static const List<String> frequencyBands = [
    '31Hz',
    '62Hz',
    '125Hz',
    '250Hz',
    '500Hz',
    '1kHz',
    '2kHz',
    '4kHz',
    '8kHz',
    '16kHz',
  ];

  // 10 频段当前增益值 (-12.0 ~ +12.0 dB)
  List<double> _bandGains = List.filled(10, 0.0);
  EqualizerPreset _currentPreset = EqualizerPreset.flat;
  bool _isEnabled = true;
  double _bassBoostStrength = 0.0;
  double _spatializerStrength = 0.0;
  String? _dspEngineNameOverride;

  /// 全局实时音效下发钩子（由活跃的 AudioPlayerService 绑定，保证参数变化毫秒级下发 DSP）
  static AudioEffectsSyncCallback? globalEffectsApplier;

  EqualizerManager() {
    _restoreFromStorage();
  }

  EqualizerManager._internal() {
    _restoreFromStorage();
  }

  // 旧版（v1.1.8/v1.1.9）内置预设曲线映射表，用于冷启动无感迁移至新版防叠爆配方
  static const Map<EqualizerPreset, List<double>> _legacyBuiltInPresetGains = {
    EqualizerPreset.bassBoost: [
      7.0,
      5.0,
      2.5,
      -0.5,
      0.5,
      1.5,
      2.0,
      1.5,
      1.0,
      1.0,
    ],
    EqualizerPreset.clearVocal: [
      -2.0,
      -1.5,
      -0.5,
      -1.0,
      1.5,
      3.0,
      4.5,
      3.0,
      1.0,
      0.0,
    ],
    EqualizerPreset.warmJazz: [
      2.0,
      2.5,
      3.5,
      4.0,
      2.0,
      1.0,
      0.5,
      0.0,
      -1.0,
      -1.5,
    ],
    EqualizerPreset.spatial3d: [
      2.0,
      1.0,
      0.0,
      -0.5,
      1.0,
      2.0,
      3.2,
      3.8,
      3.5,
      7.0,
    ],
    EqualizerPreset.electronic: [
      6.0,
      5.0,
      2.0,
      -0.5,
      0.5,
      1.5,
      2.5,
      3.0,
      3.5,
      6.0,
    ],
    EqualizerPreset.rock: [
      4.5,
      3.5,
      3.0,
      -0.5,
      0.5,
      1.5,
      2.8,
      4.0,
      3.0,
      2.5,
    ],
    EqualizerPreset.classical: [
      3.0,
      2.5,
      2.0,
      1.0,
      -0.5,
      -0.5,
      1.0,
      2.5,
      3.5,
      4.0,
    ],
  };

  bool _matchesGains(List<double> a, List<double> b) {
    if (a.length != 10 || b.length != 10) return false;
    for (int i = 0; i < 10; i++) {
      if ((a[i] - b[i]).abs() >= 1e-4) return false;
    }
    return true;
  }

  void _restoreFromStorage() {
    final storage = StorageService.instance;
    try {
      _isEnabled = storage.getEqualizerEnabled();

      final savedPresetStr = storage.getEqualizerPreset();
      if (savedPresetStr != null) {
        final matched = EqualizerPreset.values.where((p) => p.name == savedPresetStr).firstOrNull;
        if (matched != null) {
          _currentPreset = matched;
        }
      }

      bool migratedLegacyPreset = false;
      final savedGains = storage.getEqualizerGains();
      if (savedGains != null && savedGains.length == 10) {
        final legacyGains = _legacyBuiltInPresetGains[_currentPreset];
        if (_currentPreset != EqualizerPreset.flat &&
            _currentPreset != EqualizerPreset.custom &&
            legacyGains != null &&
            _matchesGains(savedGains, legacyGains)) {
          _applyPresetGains(_currentPreset);
          _safeSaveGains(_bandGains);
          migratedLegacyPreset = true;
        } else {
          _bandGains = List<double>.from(savedGains);
        }
      } else if (_currentPreset != EqualizerPreset.flat && _currentPreset != EqualizerPreset.custom) {
        _applyPresetGains(_currentPreset);
      }

      // 安全从 SharedPreferences 恢复重低音与 3D 空间声场强度
      final prefs = storage.prefs;
      final savedBass = prefs.getDouble(_keyBassBoost);
      if (savedBass != null) {
        if (migratedLegacyPreset &&
            _currentPreset == EqualizerPreset.bassBoost &&
            (savedBass - 0.65).abs() < 1e-4) {
          _bassBoostStrength = 0.42;
          _safeSaveDouble(_keyBassBoost, _bassBoostStrength);
        } else if (migratedLegacyPreset &&
            _currentPreset == EqualizerPreset.electronic &&
            (savedBass - 0.35).abs() < 1e-4) {
          _bassBoostStrength = 0.28;
          _safeSaveDouble(_keyBassBoost, _bassBoostStrength);
        } else {
          _bassBoostStrength = savedBass.clamp(0.0, 1.0);
        }
      } else if (_currentPreset == EqualizerPreset.bassBoost) {
        _bassBoostStrength = 0.42;
      } else if (_currentPreset == EqualizerPreset.electronic) {
        _bassBoostStrength = 0.28;
      }

      final savedSpatial = prefs.getDouble(_keySpatializer);
      if (savedSpatial != null) {
        if (migratedLegacyPreset &&
            _currentPreset == EqualizerPreset.spatial3d &&
            (savedSpatial - 0.75).abs() < 1e-4) {
          _spatializerStrength = 0.65;
          _safeSaveDouble(_keySpatializer, _spatializerStrength);
        } else {
          _spatializerStrength = savedSpatial.clamp(0.0, 1.0);
        }
      } else if (_currentPreset == EqualizerPreset.spatial3d) {
        _spatializerStrength = 0.65;
      } else if (_currentPreset == EqualizerPreset.electronic) {
        _spatializerStrength = 0.15;
      }
    } catch (_) {
      // 在未初始化 StorageService 的测试环境中安全降级使用内存默认值
    }
  }

  List<double> get bandGains => List.unmodifiable(_bandGains);
  EqualizerPreset get currentPreset => _currentPreset;
  bool get isEnabled => _isEnabled;
  double get bassBoostStrength => _bassBoostStrength;
  double get spatializerStrength => _spatializerStrength;

  /// 当前运行平台激活的实时声学 DSP 引擎名称
  String get activeDspEngineName {
    if (_dspEngineNameOverride != null && _dspEngineNameOverride!.isNotEmpty) {
      return _dspEngineNameOverride!;
    }
    if (kIsWeb) {
      return 'Web Audio API 实时 DSP (10-Band Biquad)';
    }
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return 'Android 原生 PCM 浮点实时 DSP';
      case TargetPlatform.iOS:
      case TargetPlatform.macOS:
        return 'Apple MTAudioProcessingTap 64-bit DSP';
      case TargetPlatform.windows:
        return 'Windows XAudio2 实时 DSP';
      case TargetPlatform.linux:
        return 'Linux GStreamer equalizer-10bands DSP';
      case TargetPlatform.fuchsia:
        return '软件参量音效管线';
    }
  }

  /// 由后端驱动更新真实生效的 DSP 引擎名称（如原生通道降级回退时）
  void setActiveDspEngineName(String? name) {
    if (_dspEngineNameOverride == name) return;
    _dspEngineNameOverride = name;
    notifyListeners();
  }

  void setEnabled(bool enabled) {
    if (_isEnabled == enabled) return;
    _isEnabled = enabled;
    _safeSaveEnabled(_isEnabled);
    _syncEffects();
    notifyListeners();
  }

  void toggleEnabled() {
    setEnabled(!_isEnabled);
  }

  void setBandGain(int index, double gain) {
    if (index >= 0 && index < 10) {
      _bandGains[index] = gain.clamp(-12.0, 12.0);
      _currentPreset = EqualizerPreset.custom;
      _safeSaveGains(_bandGains);
      _safeSavePreset(_currentPreset.name);
      _syncEffects();
      notifyListeners();
    }
  }

  /// 设置重低音动态增强强度 (0.0 ~ 1.0)
  void setBassBoostStrength(double strength) {
    final clamped = strength.clamp(0.0, 1.0);
    if ((_bassBoostStrength - clamped).abs() < 1e-6) return;
    _bassBoostStrength = clamped;
    _safeSaveDouble(_keyBassBoost, _bassBoostStrength);
    _syncEffects();
    notifyListeners();
  }

  /// 设置 3D 空间环绕声场强度 (0.0 ~ 1.0)
  void setSpatializerStrength(double strength) {
    final clamped = strength.clamp(0.0, 1.0);
    if ((_spatializerStrength - clamped).abs() < 1e-6) return;
    _spatializerStrength = clamped;
    _safeSaveDouble(_keySpatializer, _spatializerStrength);
    _syncEffects();
    notifyListeners();
  }

  void applyPreset(EqualizerPreset preset) {
    _currentPreset = preset;
    _applyPresetGains(preset);

    // 预设联动调节重低音与 3D 空间声场强度
    switch (preset) {
      case EqualizerPreset.flat:
        _bassBoostStrength = 0.0;
        _spatializerStrength = 0.0;
        break;
      case EqualizerPreset.bassBoost:
        _bassBoostStrength = 0.42;
        _spatializerStrength = 0.0;
        break;
      case EqualizerPreset.spatial3d:
        _bassBoostStrength = 0.0;
        _spatializerStrength = 0.65;
        break;
      case EqualizerPreset.electronic:
        _bassBoostStrength = 0.28;
        _spatializerStrength = 0.15;
        break;
      case EqualizerPreset.clearVocal:
      case EqualizerPreset.warmJazz:
      case EqualizerPreset.rock:
      case EqualizerPreset.classical:
        _bassBoostStrength = 0.0;
        _spatializerStrength = 0.0;
        break;
      case EqualizerPreset.custom:
        break;
    }

    _safeSavePreset(_currentPreset.name);
    _safeSaveGains(_bandGains);
    _safeSaveDouble(_keyBassBoost, _bassBoostStrength);
    _safeSaveDouble(_keySpatializer, _spatializerStrength);
    _syncEffects();
    notifyListeners();
  }

  void _applyPresetGains(EqualizerPreset preset) {
    switch (preset) {
      case EqualizerPreset.flat:
        _bandGains = List.filled(10, 0.0);
        break;
      case EqualizerPreset.bassBoost:
        _bandGains = [3.5, 4.5, 3.0, 0.0, 0.5, 1.0, 1.5, 1.2, 0.8, 0.5];
        break;
      case EqualizerPreset.clearVocal:
        _bandGains = [-2.0, -1.5, -0.5, -0.8, 1.2, 2.5, 3.2, 2.2, 0.8, 0.0];
        break;
      case EqualizerPreset.warmJazz:
        _bandGains = [2.0, 2.5, 3.0, 3.2, 1.8, 1.0, 0.5, 0.0, -0.8, -1.2];
        break;
      case EqualizerPreset.spatial3d:
        _bandGains = [1.5, 1.0, 0.0, -0.5, 0.8, 1.6, 2.4, 2.8, 2.5, 3.8];
        break;
      case EqualizerPreset.electronic:
        _bandGains = [3.8, 4.2, 2.0, -0.5, 0.5, 1.2, 2.0, 2.5, 2.8, 3.8];
        break;
      case EqualizerPreset.rock:
        _bandGains = [3.0, 3.2, 2.4, -0.5, 0.5, 1.2, 2.2, 3.0, 2.2, 1.8];
        break;
      case EqualizerPreset.classical:
        _bandGains = [2.5, 2.2, 1.8, 0.8, -0.5, -0.5, 0.8, 2.0, 2.8, 3.2];
        break;
      case EqualizerPreset.custom:
        break;
    }
  }

  void reset() {
    _bassBoostStrength = 0.0;
    _spatializerStrength = 0.0;
    applyPreset(EqualizerPreset.flat);
  }

  void _syncEffects() {
    final applier = globalEffectsApplier;
    if (applier != null) {
      unawaited(
        applier(
          enabled: _isEnabled,
          bandGainsDb: List<double>.from(_bandGains),
          bassBoost: _bassBoostStrength,
          spatializer: _spatializerStrength,
        ).catchError((Object e) {
          debugPrint('[EqualizerManager] 同步音效至底层 DSP 失败: $e');
        }),
      );
    }
  }

  void _safeSaveEnabled(bool enabled) {
    try {
      unawaited(StorageService.instance.saveEqualizerEnabled(enabled));
    } catch (_) {}
  }

  void _safeSavePreset(String preset) {
    try {
      unawaited(StorageService.instance.saveEqualizerPreset(preset));
    } catch (_) {}
  }

  void _safeSaveGains(List<double> gains) {
    try {
      unawaited(StorageService.instance.saveEqualizerGains(gains));
    } catch (_) {}
  }

  void _safeSaveDouble(String key, double value) {
    try {
      unawaited(StorageService.instance.prefs.setDouble(key, value));
    } catch (_) {}
  }

  /// 生成 libmpv firequalizer 滤镜参数字符串
  String toLibmpvFilterString() {
    if (!_isEnabled) return '';
    final buffer = StringBuffer('firequalizer=gain=\'');
    final freqs = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
    for (int i = 0; i < freqs.length; i++) {
      buffer.write('gain_interpolate(${freqs[i]},${_bandGains[i].toStringAsFixed(1)})');
      if (i < freqs.length - 1) buffer.write('+');
    }
    buffer.write('\'');
    return buffer.toString();
  }
}
