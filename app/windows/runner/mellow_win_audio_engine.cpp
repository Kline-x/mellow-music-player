#include "mellow_win_audio_engine.h"

#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <objbase.h>
#include <propidl.h>
#include <winhttp.h>
#include <wrl/client.h>
#include <xaudio2.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstring>
#include <cwchar>
#include <cwctype>
#include <new>
#include <thread>

#ifndef WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY
#define WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY 4
#endif

#ifndef WINHTTP_OPTION_REDIRECT_POLICY
#define WINHTTP_OPTION_REDIRECT_POLICY 88
#endif

#ifndef WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS
#define WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS 2
#endif

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr std::array<double, 10> kBandFrequencies = {
    31.0, 62.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0};
constexpr size_t kRingSlotCount = 4;
constexpr size_t kFramesPerChunk = 2048;
constexpr DWORD kUrlOpenTimeoutMs = 10000;

constexpr double kPeakingQ = 1.15;
constexpr double kLowShelfFreqHz = 80.0;
constexpr double kLowShelfSlope = 0.80;
constexpr double kLowShelfMaxDb = 4.5;

constexpr double kLimiterCeiling = 0.871;      // -1.20 dBTP
constexpr double kLimiterHardSafety = 0.966;   // -0.3 dBFS
constexpr double kLimiterLookaheadSec = 0.005;
constexpr double kLimiterHoldSec = 0.012;
constexpr double kLimiterAttackTauSec = 0.0012;
constexpr double kLimiterReleaseFastTauSec = 0.080;
constexpr double kLimiterReleaseSlowTauSec = 0.250;
constexpr size_t kMaxLookaheadFrames = 8192;
constexpr size_t kMaxDelayFrames = 2048;
constexpr double kDenormalEpsilon = 1e-18;
constexpr double kWetRampDurationSec = 0.010;

constexpr wchar_t kDefaultUserAgent[] =
    L"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    L"(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36";

using PfnXAudio2Create = HRESULT(WINAPI*)(IXAudio2**, UINT32, XAUDIO2_PROCESSOR);

std::wstring Utf8ToWideStr(const std::string& str) {
  if (str.empty()) return std::wstring();
  const int size = MultiByteToWideChar(CP_UTF8, 0, str.data(),
                                       static_cast<int>(str.size()), nullptr, 0);
  if (size <= 0) return std::wstring();
  std::wstring out(static_cast<size_t>(size), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, str.data(), static_cast<int>(str.size()),
                      out.data(), size);
  return out;
}

bool EqualsIgnoreCase(const std::string& a, const std::string& b) {
  if (a.size() != b.size()) return false;
  for (size_t i = 0; i < a.size(); ++i) {
    if (std::tolower(static_cast<unsigned char>(a[i])) !=
        std::tolower(static_cast<unsigned char>(b[i]))) {
      return false;
    }
  }
  return true;
}

bool ContainsIgnoreCase(const std::string& haystack, const char* needle) {
  if (!needle || needle[0] == '\0') return false;
  const size_t nlen = std::strlen(needle);
  if (haystack.size() < nlen) return false;
  for (size_t i = 0; i <= haystack.size() - nlen; ++i) {
    bool match = true;
    for (size_t j = 0; j < nlen; ++j) {
      if (std::tolower(static_cast<unsigned char>(haystack[i + j])) !=
          std::tolower(static_cast<unsigned char>(needle[j]))) {
        match = false;
        break;
      }
    }
    if (match) return true;
  }
  return false;
}

bool ContainsIgnoreCaseWide(const std::wstring& haystack, const wchar_t* needle) {
  if (!needle || needle[0] == L'\0') return false;
  const size_t nlen = std::wcslen(needle);
  if (haystack.size() < nlen) return false;
  for (size_t i = 0; i <= haystack.size() - nlen; ++i) {
    bool match = true;
    for (size_t j = 0; j < nlen; ++j) {
      if (towlower(haystack[i + j]) != towlower(needle[j])) {
        match = false;
        break;
      }
    }
    if (match) return true;
  }
  return false;
}

std::wstring TrimWide(const std::wstring& s) {
  size_t start = 0;
  while (start < s.size() && (s[start] == L' ' || s[start] == L'\t' ||
                              s[start] == L'\r' || s[start] == L'\n')) {
    ++start;
  }
  size_t end = s.size();
  while (end > start && (s[end - 1] == L' ' || s[end - 1] == L'\t' ||
                         s[end - 1] == L'\r' || s[end - 1] == L'\n')) {
    --end;
  }
  return s.substr(start, end - start);
}

inline float SanitizeFloatSample(float v) {
  return std::isfinite(v) ? v : 0.0f;
}

// ============================================================================
// 音频工作线程私有 Direct Form II Transposed DSP 处理器（完全无锁读取参数）
// ============================================================================
class WorkerDspProcessor {
 public:
  WorkerDspProcessor()
      : la_delay_l_(kMaxDelayFrames, 0.0),
        la_delay_r_(kMaxDelayFrames, 0.0),
        la_deque_idx_(kMaxLookaheadFrames, 0),
        la_deque_val_(kMaxLookaheadFrames, 0.0) {}

  void ResetStates() {
    for (auto& band : eq_z1_) {
      band[0] = 0.0;
      band[1] = 0.0;
    }
    for (auto& band : eq_z2_) {
      band[0] = 0.0;
      band[1] = 0.0;
    }
    bass_z1_[0] = bass_z1_[1] = 0.0;
    bass_z2_[0] = bass_z2_[1] = 0.0;
    is_first_after_reset_ = true;
    was_bypassed_ = true;
    wet_mix_ = 0.0;
    ResetLookaheadLimiter(local_sample_rate_ > 0 ? local_sample_rate_ : 44100);
    has_prev_active_snap_ = false;
  }

  void ProcessStereoInPlace(
      float* interleaved_stereo,
      size_t frame_count,
      uint32_t sample_rate,
      const MellowWinAudioEngine::AtomicDspParams& params) {
    if (!interleaved_stereo || frame_count == 0) return;

    const uint64_t ver = params.version.load(std::memory_order_acquire);
    if (ver != local_version_ || sample_rate != local_sample_rate_) {
      RebuildFromAtomic(params, sample_rate, ver);
    }

    const double fs =
        static_cast<double>(sample_rate > 0 ? sample_rate : 44100);
    const double safe_fs = (std::max)(8000.0, (std::min)(384000.0, fs));
    const double attack_alpha =
        std::exp(-1.0 / (safe_fs * kLimiterAttackTauSec));
    const double release_fast_alpha =
        std::exp(-1.0 / (safe_fs * kLimiterReleaseFastTauSec));
    const double release_slow_alpha =
        std::exp(-1.0 / (safe_fs * kLimiterReleaseSlowTauSec));

    if (is_first_after_reset_) {
      is_first_after_reset_ = false;
      ClearDelayLines();
      if (active_snap_.bypassed) {
        ResetLookaheadLimiter(static_cast<uint32_t>(safe_fs), false);
        wet_mix_ = 0.0;
        has_prev_active_snap_ = false;
        was_bypassed_ = true;
        ApplyTransparentPeakGuard(interleaved_stereo, frame_count);
        return;
      }
      ResetLookaheadLimiter(static_cast<uint32_t>(safe_fs), true);
      wet_mix_ = 1.0;
      prev_active_snap_ = active_snap_;
      has_prev_active_snap_ = true;
      was_bypassed_ = false;
    }

    const DspSnapshot* eff_snap = nullptr;
    double target_wet = 1.0;
    if (active_snap_.bypassed) {
      if (wet_mix_ <= 0.0 || !has_prev_active_snap_) {
        wet_mix_ = 0.0;
        has_prev_active_snap_ = false;
        was_bypassed_ = true;
        ApplyTransparentPeakGuard(interleaved_stereo, frame_count);
        return;
      }
      eff_snap = &prev_active_snap_;
      target_wet = 0.0;
    } else {
      eff_snap = &active_snap_;
      prev_active_snap_ = active_snap_;
      has_prev_active_snap_ = true;
      target_wet = 1.0;
      if (was_bypassed_ || la_configured_rate_ != static_cast<uint32_t>(safe_fs)) {
        if (was_bypassed_) {
          ClearDelayLines();
          wet_mix_ = 0.0;
          was_bypassed_ = false;
          // Bypass -> Active：前 5ms 保持干声直通并在后台填满前瞻延迟线，消除静音跌坑与阶跃咔嗒声
          ResetLookaheadLimiter(static_cast<uint32_t>(safe_fs), false);
        } else {
          ResetLookaheadLimiter(static_cast<uint32_t>(safe_fs),
                                wet_mix_ >= 0.999999);
        }
      }
    }

    const double ramp_step = 1.0 / (safe_fs * kWetRampDurationSec);

    for (size_t frame = 0; frame < frame_count; ++frame) {
      const float raw_l = interleaved_stereo[frame * 2];
      const float raw_r = interleaved_stereo[frame * 2 + 1];
      const double dry_l =
          std::isfinite(raw_l) ? static_cast<double>(raw_l) : 0.0;
      const double dry_r =
          std::isfinite(raw_r) ? static_cast<double>(raw_r) : 0.0;

      double l = dry_l * eff_snap->preamp_gain;
      double r = dry_r * eff_snap->preamp_gain;

      // 1. Sub-Bass 80Hz Low-Shelf (Direct Form II Transposed)
      if (eff_snap->bass_coeffs.active) {
        const auto& c = eff_snap->bass_coeffs;
        const double y_l = c.b0 * l + bass_z1_[0];
        bass_z1_[0] = c.b1 * l - c.a1 * y_l + bass_z2_[0];
        bass_z2_[0] = c.b2 * l - c.a2 * y_l;
        l = y_l;

        const double y_r = c.b0 * r + bass_z1_[1];
        bass_z1_[1] = c.b1 * r - c.a1 * y_r + bass_z2_[1];
        bass_z2_[1] = c.b2 * r - c.a2 * y_r;
        r = y_r;
      }

      // 2. 10-Band RBJ Peaking EQ (Direct Form II Transposed)
      for (size_t band = 0; band < 10; ++band) {
        const auto& c = eff_snap->eq_coeffs[band];
        if (!c.active) continue;

        const double y_l = c.b0 * l + eq_z1_[band][0];
        eq_z1_[band][0] = c.b1 * l - c.a1 * y_l + eq_z2_[band][0];
        eq_z2_[band][0] = c.b2 * l - c.a2 * y_l;
        l = y_l;

        const double y_r = c.b0 * r + eq_z1_[band][1];
        eq_z1_[band][1] = c.b1 * r - c.a1 * y_r + eq_z2_[band][1];
        eq_z2_[band][1] = c.b2 * r - c.a2 * y_r;
        r = y_r;
      }

      // 3. M/S 3D 环绕扩宽矩阵（人声零衰减：rawMidGain=1.0, rawSideGain=1.0+0.24*spatial, 等功率归一化）
      if (eff_snap->has_spatial) {
        const double mid = 0.5 * (l + r) * eff_snap->mid_gain;
        const double side = 0.5 * (l - r) * eff_snap->side_gain;
        l = (mid + side) * eff_snap->ms_norm;
        r = (mid - side) * eff_snap->ms_norm;
      }

      // 4. 4 点 Hermite 采样间 True-Peak + 5ms 前瞻 + 12ms Peak Hold + 双级自适应释放限幅器 + 预热后 10ms 干湿斜坡混合
      const double safe_eq_l = std::isfinite(l) ? l : 0.0;
      const double safe_eq_r = std::isfinite(r) ? r : 0.0;
      const double mid_l =
          0.5625 * (tp_prev1_l_ + tp_cur_l_) - 0.0625 * (tp_prev2_l_ + safe_eq_l);
      const double tp_l = (std::max)(
          std::fabs(safe_eq_l),
          (std::max)(std::fabs(tp_cur_l_), std::fabs(mid_l)));
      tp_prev2_l_ = tp_prev1_l_;
      tp_prev1_l_ = tp_cur_l_;
      tp_cur_l_ = safe_eq_l;
      const double mid_r =
          0.5625 * (tp_prev1_r_ + tp_cur_r_) - 0.0625 * (tp_prev2_r_ + safe_eq_r);
      const double tp_r = (std::max)(
          std::fabs(safe_eq_r),
          (std::max)(std::fabs(tp_cur_r_), std::fabs(mid_r)));
      tp_prev2_r_ = tp_prev1_r_;
      tp_prev1_r_ = tp_cur_r_;
      tp_cur_r_ = safe_eq_r;
      const double in_peak = (std::max)(tp_l, tp_r);
      const double window_peak = PushLookaheadPeak(in_peak);
      const double delayed_l = la_delay_l_[la_write_pos_];
      const double delayed_r = la_delay_r_[la_write_pos_];
      la_delay_l_[la_write_pos_] = safe_eq_l;
      la_delay_r_[la_write_pos_] = safe_eq_r;
      ++la_write_pos_;
      if (la_write_pos_ >= la_length_) la_write_pos_ = 0;
      ++la_sample_index_;
      const double gain = UpdateSmoothLimiterGain(
          window_peak, attack_alpha, release_fast_alpha, release_slow_alpha);
      const double limited_wet_l = (std::max)(
          -kLimiterHardSafety, (std::min)(kLimiterHardSafety, delayed_l * gain));
      const double limited_wet_r = (std::max)(
          -kLimiterHardSafety, (std::min)(kLimiterHardSafety, delayed_r * gain));

      if (la_filled_frames_ < la_length_) {
        ++la_filled_frames_;
        interleaved_stereo[frame * 2] =
            static_cast<float>((std::max)(-1.0, (std::min)(1.0, dry_l)));
        interleaved_stereo[frame * 2 + 1] =
            static_cast<float>((std::max)(-1.0, (std::min)(1.0, dry_r)));
      } else {
        if (wet_mix_ < target_wet) {
          wet_mix_ = (std::min)(target_wet, wet_mix_ + ramp_step);
        } else if (wet_mix_ > target_wet) {
          wet_mix_ = (std::max)(target_wet, wet_mix_ - ramp_step);
        }
        if (wet_mix_ <= 0.000001) {
          interleaved_stereo[frame * 2] =
              static_cast<float>((std::max)(-1.0, (std::min)(1.0, dry_l)));
          interleaved_stereo[frame * 2 + 1] =
              static_cast<float>((std::max)(-1.0, (std::min)(1.0, dry_r)));
        } else {
          const double out_l = (std::max)(
              -kLimiterHardSafety,
              (std::min)(kLimiterHardSafety,
                         BlendDryWetRaw(dry_l, limited_wet_l, wet_mix_)));
          const double out_r = (std::max)(
              -kLimiterHardSafety,
              (std::min)(kLimiterHardSafety,
                         BlendDryWetRaw(dry_r, limited_wet_r, wet_mix_)));
          interleaved_stereo[frame * 2] = static_cast<float>(out_l);
          interleaved_stereo[frame * 2 + 1] = static_cast<float>(out_r);
        }
      }
    }

    FlushDenormals();

    if (active_snap_.bypassed && wet_mix_ <= 0.0) {
      wet_mix_ = 0.0;
      has_prev_active_snap_ = false;
      ClearDelayLines();
      ResetLookaheadLimiter(static_cast<uint32_t>(safe_fs), false);
      was_bypassed_ = true;
    }
  }

 private:
  struct BiquadCoeffs {
    double b0 = 1.0;
    double b1 = 0.0;
    double b2 = 0.0;
    double a1 = 0.0;
    double a2 = 0.0;
    bool active = false;
  };

  struct DspSnapshot {
    bool bypassed = true;
    double preamp_gain = 1.0;
    bool has_spatial = false;
    double mid_gain = 1.0;
    double side_gain = 1.0;
    double ms_norm = 1.0;
    std::array<BiquadCoeffs, 10> eq_coeffs{};
    BiquadCoeffs bass_coeffs{};
  };

  void ClearDelayLines() {
    for (auto& band : eq_z1_) {
      band[0] = band[1] = 0.0;
    }
    for (auto& band : eq_z2_) {
      band[0] = band[1] = 0.0;
    }
    bass_z1_[0] = bass_z1_[1] = 0.0;
    bass_z2_[0] = bass_z2_[1] = 0.0;
  }

  void FlushDenormals() {
    for (size_t b = 0; b < 10; ++b) {
      for (size_t c = 0; c < 2; ++c) {
        if (std::fabs(eq_z1_[b][c]) < kDenormalEpsilon) eq_z1_[b][c] = 0.0;
        if (std::fabs(eq_z2_[b][c]) < kDenormalEpsilon) eq_z2_[b][c] = 0.0;
      }
    }
    for (size_t c = 0; c < 2; ++c) {
      if (std::fabs(bass_z1_[c]) < kDenormalEpsilon) bass_z1_[c] = 0.0;
      if (std::fabs(bass_z2_[c]) < kDenormalEpsilon) bass_z2_[c] = 0.0;
    }
  }

  void ResetLookaheadLimiter(uint32_t sample_rate, bool prefilled = false) {
    const uint32_t safe_sr = (std::max)(8000u, (std::min)(384000u, sample_rate));
    la_configured_rate_ = safe_sr;
    const size_t calc_delay = static_cast<size_t>(
        static_cast<double>(safe_sr) * kLimiterLookaheadSec);
    la_length_ = (std::max)(static_cast<size_t>(32),
                            (std::min)(kMaxDelayFrames, calc_delay));
    const size_t calc_hold = static_cast<size_t>(
        static_cast<double>(safe_sr) * kLimiterHoldSec);
    la_hold_length_ = (std::max)(static_cast<size_t>(32), calc_hold);
    la_window_length_ = (std::min)(kMaxLookaheadFrames - 2,
                                   la_length_ + la_hold_length_);
    std::fill(la_delay_l_.begin(), la_delay_l_.end(), 0.0);
    std::fill(la_delay_r_.begin(), la_delay_r_.end(), 0.0);
    la_write_pos_ = 0;
    la_sample_index_ = 0;
    la_filled_frames_ = prefilled ? la_length_ : 0;
    la_dq_head_ = 0;
    la_dq_tail_ = 0;
    la_dq_size_ = 0;
    tp_prev2_l_ = tp_prev1_l_ = tp_cur_l_ = 0.0;
    tp_prev2_r_ = tp_prev1_r_ = tp_cur_r_ = 0.0;
    limiter_gain_ = 1.0;
    limiter_slow_env_ = 1.0;
  }

  double PushLookaheadPeak(double in_peak) {
    while (la_dq_size_ > 0) {
      const size_t back_pos =
          (la_dq_tail_ + kMaxLookaheadFrames - 1) % kMaxLookaheadFrames;
      if (la_deque_val_[back_pos] <= in_peak) {
        la_dq_tail_ = back_pos;
        --la_dq_size_;
      } else {
        break;
      }
    }
    la_deque_idx_[la_dq_tail_] = la_sample_index_;
    la_deque_val_[la_dq_tail_] = in_peak;
    la_dq_tail_ = (la_dq_tail_ + 1) % kMaxLookaheadFrames;
    ++la_dq_size_;
    if (la_sample_index_ >= static_cast<uint64_t>(la_window_length_)) {
      const uint64_t min_valid =
          la_sample_index_ - static_cast<uint64_t>(la_window_length_);
      while (la_dq_size_ > 0 && la_deque_idx_[la_dq_head_] < min_valid) {
        la_dq_head_ = (la_dq_head_ + 1) % kMaxLookaheadFrames;
        --la_dq_size_;
      }
    }
    return la_dq_size_ > 0 ? la_deque_val_[la_dq_head_] : in_peak;
  }

  double UpdateSmoothLimiterGain(double window_peak,
                                 double attack_alpha,
                                 double release_fast_alpha,
                                 double release_slow_alpha) {
    const double desired_gain = (window_peak > kLimiterCeiling)
                                    ? (kLimiterCeiling / window_peak)
                                    : 1.0;
    if (desired_gain < limiter_gain_) {
      limiter_gain_ =
          desired_gain + attack_alpha * (limiter_gain_ - desired_gain);
      if (limiter_gain_ < limiter_slow_env_) {
        limiter_slow_env_ = limiter_gain_;
      }
    } else if (desired_gain > limiter_gain_) {
      const double rel_alpha = ((1.0 - limiter_slow_env_) > 0.08)
                                   ? release_slow_alpha
                                   : release_fast_alpha;
      limiter_gain_ =
          desired_gain + rel_alpha * (limiter_gain_ - desired_gain);
      limiter_slow_env_ =
          1.0 + release_slow_alpha * (limiter_slow_env_ - 1.0);
      if (limiter_slow_env_ > 0.999999) {
        limiter_slow_env_ = 1.0;
      }
      if (desired_gain >= 1.0 && limiter_gain_ > 0.999999) {
        limiter_gain_ = 1.0;
      }
    } else {
      limiter_slow_env_ =
          1.0 + release_slow_alpha * (limiter_slow_env_ - 1.0);
      if (limiter_slow_env_ > 0.999999) {
        limiter_slow_env_ = 1.0;
      }
    }
    return limiter_gain_;
  }

  void ApplyTransparentPeakGuard(float* buf, size_t frame_count) {
    // 连续可导 C1 软膝盖超调保护：|x|<=0.85 逐 bit 原样保留，仅平滑压缩 >0.85 超调
    const size_t total = frame_count * 2;
    for (size_t i = 0; i < total; ++i) {
      const float raw = buf[i];
      if (!std::isfinite(raw)) {
        buf[i] = 0.0f;
        continue;
      }
      const double x = static_cast<double>(raw);
      const double ax = std::fabs(x);
      if (ax > 0.85) {
        const double shaped = 0.85 + 0.116 * std::tanh((ax - 0.85) / 0.116);
        buf[i] = static_cast<float>(x >= 0.0 ? shaped : -shaped);
      }
    }
  }

  static double BlendDryWetRaw(double dry, double wet_raw, double wet_mix) {
    if (wet_mix >= 0.999999) {
      return wet_raw;
    }
    if (wet_mix <= 0.000001) {
      return dry;
    }
    const double safe_wet = std::isfinite(wet_raw) ? wet_raw : 0.0;
    return dry * (1.0 - wet_mix) + safe_wet * wet_mix;
  }

  void RebuildFromAtomic(const MellowWinAudioEngine::AtomicDspParams& params,
                         uint32_t sample_rate,
                         uint64_t ver) {
    local_version_ = ver;
    local_sample_rate_ = sample_rate;

    const bool enabled = params.enabled.load(std::memory_order_relaxed);
    const double bass_boost = params.bass_boost.load(std::memory_order_relaxed);
    const double spatial = params.spatializer.load(std::memory_order_relaxed);

    std::array<double, 10> gains{};
    bool all_flat = true;
    for (size_t i = 0; i < 10; ++i) {
      gains[i] = params.gains_db[i].load(std::memory_order_relaxed);
      if (std::fabs(gains[i]) >= 0.05) {
        all_flat = false;
      }
    }

    DspSnapshot next;
    if (!enabled || (all_flat && bass_boost < 0.01 && spatial < 0.01)) {
      next.bypassed = true;
      active_snap_ = next;
      return;
    }

    next.bypassed = false;
    const double fs =
        static_cast<double>(sample_rate > 0 ? sample_rate : 44100);
    const double safe_fs = (std::max)(8000.0, fs);
    const double nyquist_limit = safe_fs * 0.46;

    // 1. 10-Band RBJ Peaking EQ
    for (size_t i = 0; i < 10; ++i) {
      const double gain_db = gains[i];
      const double fc = kBandFrequencies[i];
      if (std::fabs(gain_db) < 0.05 || fc >= nyquist_limit) {
        continue;
      }

      const double a = std::pow(10.0, gain_db / 40.0);
      const double w0 = 2.0 * kPi * fc / safe_fs;
      const double cos_w0 = std::cos(w0);
      const double alpha = std::sin(w0) / (2.0 * kPeakingQ);

      const double b0 = 1.0 + alpha * a;
      const double b1 = -2.0 * cos_w0;
      const double b2 = 1.0 - alpha * a;
      const double a0 = 1.0 + alpha / a;
      const double a1 = -2.0 * cos_w0;
      const double a2 = 1.0 - alpha / a;

      if (std::fabs(a0) <= 1e-12) continue;
      next.eq_coeffs[i].b0 = b0 / a0;
      next.eq_coeffs[i].b1 = b1 / a0;
      next.eq_coeffs[i].b2 = b2 / a0;
      next.eq_coeffs[i].a1 = a1 / a0;
      next.eq_coeffs[i].a2 = a2 / a0;
      next.eq_coeffs[i].active = true;
    }

    // 2. 柔和 80Hz Low-Shelf 低频增强 (slope=0.80, 0 ~ +4.5 dB)
    if (bass_boost >= 0.01 && kLowShelfFreqHz < nyquist_limit) {
      const double bass_db = bass_boost * kLowShelfMaxDb;
      const double a = std::pow(10.0, bass_db / 40.0);
      const double w0 = 2.0 * kPi * kLowShelfFreqHz / safe_fs;
      const double cos_w0 = std::cos(w0);
      const double sin_w0 = std::sin(w0);
      const double inner =
          (std::max)(0.0, (a + 1.0 / a) * (1.0 / kLowShelfSlope - 1.0) + 2.0);
      const double alpha = (sin_w0 * 0.5) * std::sqrt(inner);
      const double two_sqrt_a_alpha = 2.0 * std::sqrt(a) * alpha;

      const double b0 =
          a * ((a + 1.0) - (a - 1.0) * cos_w0 + two_sqrt_a_alpha);
      const double b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cos_w0);
      const double b2 =
          a * ((a + 1.0) - (a - 1.0) * cos_w0 - two_sqrt_a_alpha);
      const double a0 =
          (a + 1.0) + (a - 1.0) * cos_w0 + two_sqrt_a_alpha;
      const double a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cos_w0);
      const double a2 =
          (a + 1.0) + (a - 1.0) * cos_w0 - two_sqrt_a_alpha;

      if (std::fabs(a0) > 1e-12) {
        next.bass_coeffs.b0 = b0 / a0;
        next.bass_coeffs.b1 = b1 / a0;
        next.bass_coeffs.b2 = b2 / a0;
        next.bass_coeffs.a1 = a1 / a0;
        next.bass_coeffs.a2 = a2 / a0;
        next.bass_coeffs.active = true;
      }
    }

    // 3. M/S 3D 环绕（人声零衰减：mid_gain=1.0, side_gain=1.0+0.24*spatial, 等功率归一化）
    if (spatial >= 0.01) {
      next.has_spatial = true;
      next.mid_gain = 1.0;
      next.side_gain = 1.0 + 0.24 * spatial;
      next.ms_norm =
          1.0 / std::sqrt(0.5 * (next.mid_gain * next.mid_gain +
                                 next.side_gain * next.side_gain));
    }

    // 4. 脉冲响应 L1 感知 Auto-Preamp（64 点稳态频响 + 1024 步脉冲振铃上界 + M/S 侧向增益余量）
    const double f_min = 25.0;
    const double f_max =
        (std::max)(f_min * 2.0, (std::min)(20000.0, 0.46 * safe_fs));
    const double log_ratio = std::log(f_max / f_min);
    double max_mag_sq = 0.0;

    for (int k = 0; k < 64; ++k) {
      const double fk =
          f_min * std::exp(log_ratio * (static_cast<double>(k) / 63.0));
      const double w = 2.0 * kPi * fk / safe_fs;
      const double cos_w = std::cos(w);
      const double sin_w = std::sin(w);
      const double cos_2w = std::cos(2.0 * w);
      const double sin_2w = std::sin(2.0 * w);
      double mag_sq = 1.0;

      auto eval_stage = [&](const BiquadCoeffs& c) {
        if (!c.active) return;
        const double num_re = c.b0 + c.b1 * cos_w + c.b2 * cos_2w;
        const double num_im = -(c.b1 * sin_w + c.b2 * sin_2w);
        const double den_re = 1.0 + c.a1 * cos_w + c.a2 * cos_2w;
        const double den_im = -(c.a1 * sin_w + c.a2 * sin_2w);
        const double den_mag_sq =
            (std::max)(1e-12, den_re * den_re + den_im * den_im);
        mag_sq *= (num_re * num_re + num_im * num_im) / den_mag_sq;
      };

      eval_stage(next.bass_coeffs);
      for (size_t i = 0; i < 10; ++i) {
        eval_stage(next.eq_coeffs[i]);
      }
      if (mag_sq > max_mag_sq) {
        max_mag_sq = mag_sq;
      }
    }

    const double g_inf = (std::max)(1.0, std::sqrt(max_mag_sq));

    // 1024 步单位脉冲响应 L1 范数估算瞬态振铃过冲上界（栈上数组，无堆分配）
    double bass_ir_z1 = 0.0;
    double bass_ir_z2 = 0.0;
    std::array<double, 10> eq_ir_z1{};
    std::array<double, 10> eq_ir_z2{};
    double l1_sum = 0.0;
    for (int i = 0; i < 1024; ++i) {
      double x = (i == 0) ? 1.0 : 0.0;
      if (next.bass_coeffs.active) {
        const auto& c = next.bass_coeffs;
        const double y = c.b0 * x + bass_ir_z1;
        bass_ir_z1 = c.b1 * x - c.a1 * y + bass_ir_z2;
        bass_ir_z2 = c.b2 * x - c.a2 * y;
        x = y;
      }
      for (size_t band = 0; band < 10; ++band) {
        const auto& c = next.eq_coeffs[band];
        if (!c.active) continue;
        const double y = c.b0 * x + eq_ir_z1[band];
        eq_ir_z1[band] = c.b1 * x - c.a1 * y + eq_ir_z2[band];
        eq_ir_z2[band] = c.b2 * x - c.a2 * y;
        x = y;
      }
      if (std::isfinite(x)) {
        l1_sum += std::fabs(x);
      }
    }
    const double g_l1 = (std::max)(1.0, l1_sum);
    const double eff_side =
        next.has_spatial ? (next.side_gain * next.ms_norm) : 1.0;
    const double eff_gain =
        (std::max)(g_inf, 0.65 * g_inf + 0.35 * g_l1) * (std::max)(1.0, eff_side);
    next.preamp_gain = (std::min)(1.0, 0.85 / eff_gain);

    active_snap_ = next;
  }

  uint64_t local_version_ = 0;
  uint32_t local_sample_rate_ = 0;
  DspSnapshot active_snap_{};
  DspSnapshot prev_active_snap_{};
  bool has_prev_active_snap_ = false;
  bool is_first_after_reset_ = true;
  bool was_bypassed_ = true;
  double wet_mix_ = 0.0;
  double limiter_gain_ = 1.0;
  double limiter_slow_env_ = 1.0;

  // 构造函数预分配一次，避免在 Windows 1MB 默认线程栈上放置大定长数组，音频循环零分配
  std::vector<double> la_delay_l_;
  std::vector<double> la_delay_r_;
  std::vector<uint64_t> la_deque_idx_;
  std::vector<double> la_deque_val_;
  size_t la_length_ = 220;
  size_t la_hold_length_ = 529;
  size_t la_window_length_ = 749;
  uint32_t la_configured_rate_ = 44100;
  size_t la_write_pos_ = 0;
  uint64_t la_sample_index_ = 0;
  size_t la_filled_frames_ = 0;
  size_t la_dq_head_ = 0;
  size_t la_dq_tail_ = 0;
  size_t la_dq_size_ = 0;
  double tp_prev2_l_ = 0.0;
  double tp_prev1_l_ = 0.0;
  double tp_cur_l_ = 0.0;
  double tp_prev2_r_ = 0.0;
  double tp_prev1_r_ = 0.0;
  double tp_cur_r_ = 0.0;

  std::array<std::array<double, 2>, 10> eq_z1_{};
  std::array<std::array<double, 2>, 10> eq_z2_{};
  double bass_z1_[2] = {0.0, 0.0};
  double bass_z2_[2] = {0.0, 0.0};
};

// ============================================================================
// 异步本地 SourceResolver 超时辅助
// ============================================================================
class ResolverAsyncCallback : public IMFAsyncCallback {
 public:
  explicit ResolverAsyncCallback(HANDLE done_event)
      : done_event_(done_event), ref_count_(1) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFAsyncCallback)) {
      *ppv = static_cast<IMFAsyncCallback*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP_(ULONG) AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }

  STDMETHODIMP_(ULONG) Release() override {
    const LONG c = InterlockedDecrement(&ref_count_);
    if (c == 0) {
      delete this;
    }
    return static_cast<ULONG>(c);
  }

  STDMETHODIMP GetParameters(DWORD* flags, DWORD* queue) override {
    if (flags) *flags = 0;
    if (queue) *queue = MFASYNC_CALLBACK_QUEUE_MULTITHREADED;
    return S_OK;
  }

  STDMETHODIMP Invoke(IMFAsyncResult* result) override {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      async_result_ = result;
    }
    if (done_event_) {
      SetEvent(done_event_);
    }
    return S_OK;
  }

  Microsoft::WRL::ComPtr<IMFAsyncResult> TakeResult() {
    std::lock_guard<std::mutex> lock(mutex_);
    return async_result_;
  }

 private:
  ~ResolverAsyncCallback() = default;

  HANDLE done_event_ = nullptr;
  LONG ref_count_ = 1;
  std::mutex mutex_;
  Microsoft::WRL::ComPtr<IMFAsyncResult> async_result_;
};

// ============================================================================
// WinHTTP 自定义流式 IMFByteStream（支持 Headers 透传、Range Seek 与 8s 超时）
// ============================================================================
class WinHttpReadResultState : public IUnknown {
 public:
  WinHttpReadResultState() : ref_count_(1) {}

  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_POINTER;
    if (riid == __uuidof(IUnknown)) {
      *ppv = static_cast<IUnknown*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP_(ULONG) AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }

  STDMETHODIMP_(ULONG) Release() override {
    const LONG c = InterlockedDecrement(&ref_count_);
    if (c == 0) {
      delete this;
    }
    return static_cast<ULONG>(c);
  }

  ULONG bytes_read = 0;
  HRESULT hr = S_OK;

 private:
  ~WinHttpReadResultState() = default;
  LONG ref_count_ = 1;
};

class WinHttpAudioStream : public IMFByteStream, public IMFAttributes {
 public:
  WinHttpAudioStream(std::string url,
                     std::map<std::string, std::string> custom_headers,
                     std::shared_ptr<MellowWinAudioEngine::SharedState> shared,
                     uint64_t session_id)
      : url_(std::move(url)),
        wide_url_(Utf8ToWideStr(url_)),
        custom_headers_(std::move(custom_headers)),
        shared_(std::move(shared)),
        session_id_(session_id),
        ref_count_(1) {
    MFCreateAttributes(&attrs_, 2);
    if (attrs_ && !wide_url_.empty()) {
      attrs_->SetString(MF_BYTESTREAM_ORIGIN_NAME, wide_url_.c_str());
    }
    BuildHeaderBlock();
  }

  bool OpenInitial(std::string* out_error) {
    if (wide_url_.empty()) {
      if (out_error) *out_error = "URL 为空";
      return false;
    }

    URL_COMPONENTS uc = {};
    uc.dwStructSize = sizeof(uc);
    uc.dwHostNameLength = static_cast<DWORD>(-1);
    uc.dwUrlPathLength = static_cast<DWORD>(-1);
    uc.dwExtraInfoLength = static_cast<DWORD>(-1);
    if (!WinHttpCrackUrl(wide_url_.c_str(),
                         static_cast<DWORD>(wide_url_.size()), 0, &uc)) {
      if (out_error) *out_error = "URL 格式解析失败";
      return false;
    }

    is_https_ = (uc.nScheme == INTERNET_SCHEME_HTTPS);
    port_ = uc.nPort;
    host_.assign(uc.lpszHostName, uc.dwHostNameLength);
    path_and_query_.assign(uc.lpszUrlPath, uc.dwUrlPathLength);
    if (uc.dwExtraInfoLength > 0 && uc.lpszExtraInfo) {
      path_and_query_.append(uc.lpszExtraInfo, uc.dwExtraInfoLength);
    }
    if (path_and_query_.empty()) {
      path_and_query_ = L"/";
    }

    h_session_ = WinHttpOpen(L"MellowMusic/1.1",
                             WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                             WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!h_session_) {
      h_session_ = WinHttpOpen(L"MellowMusic/1.1",
                               WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
                               WINHTTP_NO_PROXY_NAME,
                               WINHTTP_NO_PROXY_BYPASS, 0);
    }
    if (!h_session_) {
      if (out_error) *out_error = "WinHttpOpen 初始化失败";
      return false;
    }

    WinHttpSetTimeouts(h_session_, 5000, 8000, 8000, 10000);

    h_connect_ = WinHttpConnect(h_session_, host_.c_str(), port_, 0);
    if (!h_connect_) {
      if (out_error) *out_error = "WinHttpConnect 连接主机失败";
      return false;
    }

    std::lock_guard<std::mutex> lock(io_mutex_);
    if (!OpenRequestAtLocked(0, out_error)) {
      return false;
    }
    return true;
  }

  // IUnknown
  STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override {
    if (!ppv) return E_POINTER;
    if (riid == __uuidof(IUnknown) || riid == __uuidof(IMFByteStream)) {
      *ppv = static_cast<IMFByteStream*>(this);
      AddRef();
      return S_OK;
    }
    if (riid == __uuidof(IMFAttributes)) {
      *ppv = static_cast<IMFAttributes*>(this);
      AddRef();
      return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
  }

  STDMETHODIMP_(ULONG) AddRef() override {
    return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
  }

  STDMETHODIMP_(ULONG) Release() override {
    const LONG c = InterlockedDecrement(&ref_count_);
    if (c == 0) {
      delete this;
    }
    return static_cast<ULONG>(c);
  }

  // IMFByteStream
  STDMETHODIMP GetCapabilities(DWORD* pdwCapabilities) override {
    if (!pdwCapabilities) return E_POINTER;
    DWORD caps = MFBYTESTREAM_IS_READABLE | MFBYTESTREAM_IS_REMOTE;
    if (seekable_ && has_length_) {
      caps |= MFBYTESTREAM_IS_SEEKABLE;
    }
    *pdwCapabilities = caps;
    return S_OK;
  }

  STDMETHODIMP GetLength(QWORD* pqwLength) override {
    if (!pqwLength) return E_POINTER;
    std::lock_guard<std::mutex> lock(io_mutex_);
    if (!has_length_) return MF_E_BYTESTREAM_UNKNOWN_LENGTH;
    *pqwLength = total_length_;
    return S_OK;
  }

  STDMETHODIMP SetLength(QWORD) override { return E_NOTIMPL; }

  STDMETHODIMP GetCurrentPosition(QWORD* pqwPosition) override {
    if (!pqwPosition) return E_POINTER;
    std::lock_guard<std::mutex> lock(io_mutex_);
    *pqwPosition = current_pos_;
    return S_OK;
  }

  STDMETHODIMP SetCurrentPosition(QWORD qwPosition) override {
    std::lock_guard<std::mutex> lock(io_mutex_);
    if (has_length_ && qwPosition > total_length_) {
      qwPosition = total_length_;
    }
    current_pos_ = qwPosition;
    return S_OK;
  }

  STDMETHODIMP IsEndOfStream(BOOL* pfEndOfStream) override {
    if (!pfEndOfStream) return E_POINTER;
    std::lock_guard<std::mutex> lock(io_mutex_);
    if (has_length_) {
      *pfEndOfStream = (current_pos_ >= total_length_) ? TRUE : FALSE;
    } else {
      *pfEndOfStream = eof_reached_ ? TRUE : FALSE;
    }
    return S_OK;
  }

  STDMETHODIMP Read(BYTE* pb, ULONG cb, ULONG* pcbRead) override {
    if (pcbRead) *pcbRead = 0;
    if (!pb || cb == 0) return S_OK;

    std::lock_guard<std::mutex> lock(io_mutex_);
    if (closed_ || IsSessionCancelled()) {
      return E_ABORT;
    }
    if (has_length_ && current_pos_ >= total_length_) {
      eof_reached_ = true;
      return S_OK;
    }

    if (current_pos_ != stream_pos_) {
      // 小幅正向跨越直接读弃，减少 Range 建连次数
      if (current_pos_ > stream_pos_ &&
          (current_pos_ - stream_pos_) <= 16384ULL && h_request_) {
        QWORD remaining_skip = current_pos_ - stream_pos_;
        BYTE scratch[4096];
        while (remaining_skip > 0 && !closed_ && !IsSessionCancelled()) {
          const DWORD to_read = static_cast<DWORD>(
              (std::min)(remaining_skip, QWORD{sizeof(scratch)}));
          DWORD actually_read = 0;
          if (!WinHttpReadData(h_request_, scratch, to_read, &actually_read) ||
              actually_read == 0) {
            break;
          }
          stream_pos_ += actually_read;
          remaining_skip -= actually_read;
        }
      }
      if (current_pos_ != stream_pos_) {
        if (!OpenRequestAtLocked(current_pos_, nullptr)) {
          return E_FAIL;
        }
      }
    }

    if (!h_request_) {
      return E_FAIL;
    }

    DWORD bytes_read = 0;
    if (!WinHttpReadData(h_request_, pb, cb, &bytes_read)) {
      return HRESULT_FROM_WIN32(GetLastError());
    }
    if (bytes_read == 0) {
      eof_reached_ = true;
    } else {
      stream_pos_ += bytes_read;
      current_pos_ = stream_pos_;
    }
    if (pcbRead) *pcbRead = bytes_read;
    return S_OK;
  }

  struct AsyncReadWorkParam {
    WinHttpAudioStream* stream = nullptr;
    BYTE* pb = nullptr;
    ULONG cb = 0;
    IMFAsyncResult* result = nullptr;
  };

  static DWORD WINAPI ReadWorkItemProc(LPVOID raw) {
    auto* p = reinterpret_cast<AsyncReadWorkParam*>(raw);
    ULONG read_count = 0;
    const HRESULT read_hr = p->stream->Read(p->pb, p->cb, &read_count);
    Microsoft::WRL::ComPtr<IUnknown> unk;
    if (SUCCEEDED(p->result->GetObject(&unk)) && unk) {
      auto* st = static_cast<WinHttpReadResultState*>(unk.Get());
      st->bytes_read = read_count;
      st->hr = read_hr;
    }
    p->result->SetStatus(read_hr);
    MFInvokeCallback(p->result);
    p->result->Release();
    p->stream->Release();
    delete p;
    return 0;
  }

  STDMETHODIMP BeginRead(BYTE* pb,
                         ULONG cb,
                         IMFAsyncCallback* pCallback,
                         IUnknown* punkState) override {
    if (!pCallback || !pb) return E_INVALIDARG;

    auto* state_obj = new (std::nothrow) WinHttpReadResultState();
    if (!state_obj) return E_OUTOFMEMORY;

    Microsoft::WRL::ComPtr<IMFAsyncResult> async_res;
    const HRESULT hr = MFCreateAsyncResult(state_obj, pCallback, punkState,
                                           &async_res);
    state_obj->Release();
    if (FAILED(hr) || !async_res) {
      return FAILED(hr) ? hr : E_FAIL;
    }

    auto* param = new (std::nothrow) AsyncReadWorkParam();
    if (!param) return E_OUTOFMEMORY;
    AddRef();
    async_res->AddRef();
    param->stream = this;
    param->pb = pb;
    param->cb = cb;
    param->result = async_res.Get();

    const BOOL queued =
        QueueUserWorkItem(ReadWorkItemProc, param, WT_EXECUTEDEFAULT);

    if (!queued) {
      async_res->Release();
      Release();
      delete param;
      return HRESULT_FROM_WIN32(GetLastError());
    }
    return S_OK;
  }

  STDMETHODIMP EndRead(IMFAsyncResult* pResult, ULONG* pcbRead) override {
    if (!pResult) return E_INVALIDARG;
    if (pcbRead) *pcbRead = 0;
    Microsoft::WRL::ComPtr<IUnknown> unk;
    if (SUCCEEDED(pResult->GetObject(&unk)) && unk) {
      auto* st = static_cast<WinHttpReadResultState*>(unk.Get());
      if (pcbRead) *pcbRead = st->bytes_read;
      return st->hr;
    }
    return pResult->GetStatus();
  }

  STDMETHODIMP Write(const BYTE*, ULONG, ULONG*) override { return E_NOTIMPL; }
  STDMETHODIMP BeginWrite(const BYTE*,
                          ULONG,
                          IMFAsyncCallback*,
                          IUnknown*) override {
    return E_NOTIMPL;
  }
  STDMETHODIMP EndWrite(IMFAsyncResult*, ULONG*) override { return E_NOTIMPL; }

  STDMETHODIMP Seek(MFBYTESTREAM_SEEK_ORIGIN SeekOrigin,
                    LONGLONG llSeekOffset,
                    DWORD,
                    QWORD* pqwCurrentPosition) override {
    std::lock_guard<std::mutex> lock(io_mutex_);
    LONGLONG base = 0;
    if (SeekOrigin == msoCurrent) {
      base = static_cast<LONGLONG>(current_pos_);
    } else if (SeekOrigin != msoBegin) {
      return E_INVALIDARG;
    }
    LONGLONG target = base + llSeekOffset;
    if (target < 0) target = 0;
    QWORD next_pos = static_cast<QWORD>(target);
    if (has_length_ && next_pos > total_length_) {
      next_pos = total_length_;
    }
    current_pos_ = next_pos;
    if (pqwCurrentPosition) {
      *pqwCurrentPosition = current_pos_;
    }
    return S_OK;
  }

  STDMETHODIMP Flush() override { return S_OK; }

  STDMETHODIMP Close() override {
    std::lock_guard<std::mutex> lock(io_mutex_);
    closed_ = true;
    CloseHandlesLocked();
    return S_OK;
  }

  // IMFAttributes 代理
  STDMETHODIMP GetItem(REFGUID k, PROPVARIANT* v) override {
    return attrs_ ? attrs_->GetItem(k, v) : E_FAIL;
  }
  STDMETHODIMP GetItemType(REFGUID k, MF_ATTRIBUTE_TYPE* t) override {
    return attrs_ ? attrs_->GetItemType(k, t) : E_FAIL;
  }
  STDMETHODIMP CompareItem(REFGUID k,
                           REFPROPVARIANT v,
                           BOOL* r) override {
    return attrs_ ? attrs_->CompareItem(k, v, r) : E_FAIL;
  }
  STDMETHODIMP Compare(IMFAttributes* t,
                       MF_ATTRIBUTES_MATCH_TYPE m,
                       BOOL* r) override {
    return attrs_ ? attrs_->Compare(t, m, r) : E_FAIL;
  }
  STDMETHODIMP GetUINT32(REFGUID k, UINT32* v) override {
    return attrs_ ? attrs_->GetUINT32(k, v) : E_FAIL;
  }
  STDMETHODIMP GetUINT64(REFGUID k, UINT64* v) override {
    return attrs_ ? attrs_->GetUINT64(k, v) : E_FAIL;
  }
  STDMETHODIMP GetDouble(REFGUID k, double* v) override {
    return attrs_ ? attrs_->GetDouble(k, v) : E_FAIL;
  }
  STDMETHODIMP GetGUID(REFGUID k, GUID* v) override {
    return attrs_ ? attrs_->GetGUID(k, v) : E_FAIL;
  }
  STDMETHODIMP GetStringLength(REFGUID k, UINT32* l) override {
    return attrs_ ? attrs_->GetStringLength(k, l) : E_FAIL;
  }
  STDMETHODIMP GetString(REFGUID k,
                         LPWSTR s,
                         UINT32 c,
                         UINT32* l) override {
    return attrs_ ? attrs_->GetString(k, s, c, l) : E_FAIL;
  }
  STDMETHODIMP GetAllocatedString(REFGUID k, LPWSTR* s, UINT32* l) override {
    return attrs_ ? attrs_->GetAllocatedString(k, s, l) : E_FAIL;
  }
  STDMETHODIMP GetBlobSize(REFGUID k, UINT32* s) override {
    return attrs_ ? attrs_->GetBlobSize(k, s) : E_FAIL;
  }
  STDMETHODIMP GetBlob(REFGUID k,
                       UINT8* b,
                       UINT32 c,
                       UINT32* s) override {
    return attrs_ ? attrs_->GetBlob(k, b, c, s) : E_FAIL;
  }
  STDMETHODIMP GetAllocatedBlob(REFGUID k, UINT8** b, UINT32* s) override {
    return attrs_ ? attrs_->GetAllocatedBlob(k, b, s) : E_FAIL;
  }
  STDMETHODIMP GetUnknown(REFGUID k, REFIID i, LPVOID* p) override {
    return attrs_ ? attrs_->GetUnknown(k, i, p) : E_FAIL;
  }
  STDMETHODIMP SetItem(REFGUID k, REFPROPVARIANT v) override {
    return attrs_ ? attrs_->SetItem(k, v) : E_FAIL;
  }
  STDMETHODIMP DeleteItem(REFGUID k) override {
    return attrs_ ? attrs_->DeleteItem(k) : E_FAIL;
  }
  STDMETHODIMP DeleteAllItems() override {
    return attrs_ ? attrs_->DeleteAllItems() : E_FAIL;
  }
  STDMETHODIMP SetUINT32(REFGUID k, UINT32 v) override {
    return attrs_ ? attrs_->SetUINT32(k, v) : E_FAIL;
  }
  STDMETHODIMP SetUINT64(REFGUID k, UINT64 v) override {
    return attrs_ ? attrs_->SetUINT64(k, v) : E_FAIL;
  }
  STDMETHODIMP SetDouble(REFGUID k, double v) override {
    return attrs_ ? attrs_->SetDouble(k, v) : E_FAIL;
  }
  STDMETHODIMP SetGUID(REFGUID k, REFGUID v) override {
    return attrs_ ? attrs_->SetGUID(k, v) : E_FAIL;
  }
  STDMETHODIMP SetString(REFGUID k, LPCWSTR v) override {
    return attrs_ ? attrs_->SetString(k, v) : E_FAIL;
  }
  STDMETHODIMP SetBlob(REFGUID k, const UINT8* b, UINT32 c) override {
    return attrs_ ? attrs_->SetBlob(k, b, c) : E_FAIL;
  }
  STDMETHODIMP SetUnknown(REFGUID k, IUnknown* v) override {
    return attrs_ ? attrs_->SetUnknown(k, v) : E_FAIL;
  }
  STDMETHODIMP LockStore() override {
    return attrs_ ? attrs_->LockStore() : E_FAIL;
  }
  STDMETHODIMP UnlockStore() override {
    return attrs_ ? attrs_->UnlockStore() : E_FAIL;
  }
  STDMETHODIMP GetCount(UINT32* c) override {
    return attrs_ ? attrs_->GetCount(c) : E_FAIL;
  }
  STDMETHODIMP GetItemByIndex(UINT32 i, GUID* k, PROPVARIANT* v) override {
    return attrs_ ? attrs_->GetItemByIndex(i, k, v) : E_FAIL;
  }
  STDMETHODIMP CopyAllItems(IMFAttributes* d) override {
    return attrs_ ? attrs_->CopyAllItems(d) : E_FAIL;
  }

 private:
  ~WinHttpAudioStream() {
    CloseHandlesLocked();
    if (h_connect_) {
      WinHttpCloseHandle(h_connect_);
      h_connect_ = nullptr;
    }
    if (h_session_) {
      WinHttpCloseHandle(h_session_);
      h_session_ = nullptr;
    }
  }

  bool IsSessionCancelled() const {
    return shared_->shutdown_requested.load() ||
           shared_->active_session_id.load() != session_id_;
  }

  void CloseHandlesLocked() {
    if (h_request_) {
      WinHttpCloseHandle(h_request_);
      h_request_ = nullptr;
    }
  }

  void BuildHeaderBlock() {
    bool has_ua = false;
    bool has_referer = false;
    std::wstring block;

    for (const auto& kv : custom_headers_) {
      if (kv.first.empty()) continue;
      if (EqualsIgnoreCase(kv.first, "Range")) continue;
      if (EqualsIgnoreCase(kv.first, "User-Agent")) has_ua = true;
      if (EqualsIgnoreCase(kv.first, "Referer")) has_referer = true;
      block.append(Utf8ToWideStr(kv.first));
      block.append(L": ");
      block.append(Utf8ToWideStr(kv.second));
      block.append(L"\r\n");
    }

    if (!has_ua) {
      block.append(L"User-Agent: ");
      block.append(kDefaultUserAgent);
      block.append(L"\r\n");
    }
    if (!has_referer &&
        (ContainsIgnoreCase(url_, "music.126.net") ||
         ContainsIgnoreCase(url_, "163.com"))) {
      block.append(L"Referer: https://music.163.com/\r\n");
    }
    merged_headers_wide_ = std::move(block);
  }

  bool OpenRequestAtLocked(QWORD offset, std::string* out_error) {
    CloseHandlesLocked();
    if (!h_connect_ || closed_ || IsSessionCancelled()) {
      if (out_error) *out_error = "请求已取消";
      return false;
    }

    const DWORD flags = is_https_ ? WINHTTP_FLAG_SECURE : 0;
    HINTERNET req = WinHttpOpenRequest(h_connect_, L"GET",
                                       path_and_query_.c_str(), nullptr,
                                       WINHTTP_NO_REFERER,
                                       WINHTTP_DEFAULT_ACCEPT_TYPES, flags);
    if (!req) {
      if (out_error) *out_error = "WinHttpOpenRequest 失败";
      return false;
    }

    DWORD redirect_policy = WINHTTP_OPTION_REDIRECT_POLICY_ALWAYS;
    WinHttpSetOption(req, WINHTTP_OPTION_REDIRECT_POLICY, &redirect_policy,
                     sizeof(redirect_policy));

    std::wstring full_headers = merged_headers_wide_;
    if (offset > 0) {
      full_headers.append(L"Range: bytes=");
      full_headers.append(std::to_wstring(offset));
      full_headers.append(L"-\r\n");
    }

    if (!full_headers.empty()) {
      WinHttpAddRequestHeaders(req, full_headers.c_str(),
                               static_cast<DWORD>(full_headers.size()),
                               WINHTTP_ADDREQ_FLAG_ADD |
                                   WINHTTP_ADDREQ_FLAG_REPLACE);
    }

    if (!WinHttpSendRequest(req, WINHTTP_NO_ADDITIONAL_HEADERS, 0,
                            WINHTTP_NO_REQUEST_DATA, 0, 0, 0) ||
        !WinHttpReceiveResponse(req, nullptr)) {
      WinHttpCloseHandle(req);
      if (out_error) *out_error = "音频服务器连接失败或超时";
      return false;
    }

    DWORD status_code = 0;
    DWORD status_size = sizeof(status_code);
    WinHttpQueryHeaders(req,
                        WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                        WINHTTP_HEADER_NAME_BY_INDEX, &status_code,
                        &status_size, WINHTTP_NO_HEADER_INDEX);
    if (status_code < 200 || status_code >= 300) {
      WinHttpCloseHandle(req);
      if (out_error) {
        *out_error = "HTTP 响应异常: " + std::to_string(status_code);
      }
      return false;
    }

    if (offset == 0) {
      WCHAR cl_buf[64] = {};
      DWORD cl_size = sizeof(cl_buf);
      if (WinHttpQueryHeaders(req, WINHTTP_QUERY_CONTENT_LENGTH,
                              WINHTTP_HEADER_NAME_BY_INDEX, cl_buf, &cl_size,
                              WINHTTP_NO_HEADER_INDEX)) {
        const QWORD len = _wcstoui64(cl_buf, nullptr, 10);
        if (len > 0) {
          total_length_ = len;
          has_length_ = true;
        }
      }

      WCHAR ar_buf[64] = {};
      DWORD ar_size = sizeof(ar_buf);
      if (WinHttpQueryHeaders(req, WINHTTP_QUERY_ACCEPT_RANGES,
                              WINHTTP_HEADER_NAME_BY_INDEX, ar_buf, &ar_size,
                              WINHTTP_NO_HEADER_INDEX)) {
        const std::wstring ar_str(ar_buf);
        seekable_ = ContainsIgnoreCaseWide(ar_str, L"bytes");
      } else if (has_length_) {
        seekable_ = true;
      }

      WCHAR ct_buf[128] = {};
      DWORD ct_size = sizeof(ct_buf);
      if (WinHttpQueryHeaders(req, WINHTTP_QUERY_CONTENT_TYPE,
                              WINHTTP_HEADER_NAME_BY_INDEX, ct_buf, &ct_size,
                              WINHTTP_NO_HEADER_INDEX) &&
          attrs_) {
        std::wstring ct = TrimWide(ct_buf);
        const size_t semi = ct.find(L';');
        if (semi != std::wstring::npos) {
          ct = TrimWide(ct.substr(0, semi));
        }
        if (!ct.empty()) {
          attrs_->SetString(MF_BYTESTREAM_CONTENT_TYPE, ct.c_str());
        }
      }
      stream_pos_ = 0;
      current_pos_ = 0;
    } else {
      stream_pos_ = (status_code == 206) ? offset : 0;
      if (status_code != 206) {
        seekable_ = false;
      }
    }

    eof_reached_ = false;
    h_request_ = req;
    return true;
  }

  std::string url_;
  std::wstring wide_url_;
  std::map<std::string, std::string> custom_headers_;
  std::wstring merged_headers_wide_;
  std::shared_ptr<MellowWinAudioEngine::SharedState> shared_;
  uint64_t session_id_ = 0;
  LONG ref_count_ = 1;

  Microsoft::WRL::ComPtr<IMFAttributes> attrs_;
  std::mutex io_mutex_;
  HINTERNET h_session_ = nullptr;
  HINTERNET h_connect_ = nullptr;
  HINTERNET h_request_ = nullptr;
  bool is_https_ = false;
  INTERNET_PORT port_ = 80;
  std::wstring host_;
  std::wstring path_and_query_;

  bool closed_ = false;
  bool has_length_ = false;
  bool seekable_ = false;
  bool eof_reached_ = false;
  QWORD total_length_ = 0;
  QWORD stream_pos_ = 0;
  QWORD current_pos_ = 0;
};

class XAudioVoiceCallback : public IXAudio2VoiceCallback {
 public:
  explicit XAudioVoiceCallback(std::condition_variable* cv) : cv_(cv) {}
  virtual ~XAudioVoiceCallback() = default;

  STDMETHOD_(void, OnVoiceProcessingPassStart)(UINT32) override {}
  STDMETHOD_(void, OnVoiceProcessingPassEnd)() override {}
  STDMETHOD_(void, OnStreamEnd)() override {}
  STDMETHOD_(void, OnBufferStart)(void*) override {}
  STDMETHOD_(void, OnBufferEnd)(void*) override {
    if (cv_) {
      cv_->notify_all();
    }
  }
  STDMETHOD_(void, OnLoopEnd)(void*) override {}
  STDMETHOD_(void, OnVoiceError)(void*, HRESULT) override {
    if (cv_) {
      cv_->notify_all();
    }
  }

 private:
  std::condition_variable* cv_;
};

// ============================================================================
// 将各种输入 PCM 格式/声道数统一转换为立体声 32-bit 浮点样本（含 5.1/7.1 下混）
// ============================================================================
void ConvertToStereoFloat(const BYTE* raw_data,
                          DWORD raw_bytes,
                          uint32_t src_channels,
                          bool is_float_pcm,
                          uint32_t bits_per_sample,
                          uint32_t block_align,
                          int* resolved_24bit_mode,
                          std::vector<float>* scratch_src,
                          std::vector<float>* out_stereo) {
  if (!raw_data || raw_bytes == 0 || src_channels == 0 || !scratch_src ||
      !out_stereo) {
    if (out_stereo) out_stereo->clear();
    return;
  }

  size_t total_src_samples = 0;
  if (is_float_pcm && bits_per_sample == 32) {
    total_src_samples = raw_bytes / sizeof(float);
    scratch_src->resize(total_src_samples);
    std::memcpy(scratch_src->data(), raw_data,
                total_src_samples * sizeof(float));
  } else if (!is_float_pcm && bits_per_sample == 16) {
    total_src_samples = raw_bytes / sizeof(int16_t);
    scratch_src->resize(total_src_samples);
    const auto* src16 = reinterpret_cast<const int16_t*>(raw_data);
    for (size_t i = 0; i < total_src_samples; ++i) {
      (*scratch_src)[i] = static_cast<float>(src16[i]) / 32768.0f;
    }
  } else if (!is_float_pcm && bits_per_sample == 24) {
    const uint32_t bytes_per_sample =
        (block_align >= src_channels && (block_align % src_channels) == 0)
            ? (block_align / src_channels)
            : 3;
    if (bytes_per_sample == 4) {
      // 32-bit 容器装 24-bit 有效位：兼容左对齐 Q31（低 8 位为 0）与右对齐 24-in-32（高 8 位符号扩展或零扩展）
      total_src_samples = raw_bytes / sizeof(int32_t);
      scratch_src->resize(total_src_samples);
      const auto* src32 = reinterpret_cast<const int32_t*>(raw_data);
      int mode = (resolved_24bit_mode != nullptr) ? *resolved_24bit_mode : 0;
      if (mode == 0) {
        size_t non_zero_count = 0;
        size_t low_byte_zero_count = 0;
        size_t sign_ext_24_count = 0;
        size_t top_byte_zero_count = 0;
        for (size_t i = 0; i < total_src_samples && non_zero_count < 256; ++i) {
          const uint32_t uv = static_cast<uint32_t>(src32[i]);
          if (uv == 0U) continue;
          ++non_zero_count;
          if ((uv & 0xFFU) == 0U) {
            ++low_byte_zero_count;
          }
          const uint8_t b3 = static_cast<uint8_t>((uv >> 24) & 0xFFU);
          const uint8_t expected_b3 =
              ((uv & 0x00800000U) != 0U) ? 0xFFU : 0x00U;
          if (b3 == expected_b3) {
            ++sign_ext_24_count;
          }
          if ((uv & 0xFF000000U) == 0U) {
            ++top_byte_zero_count;
          }
        }
        if (non_zero_count > 0) {
          const bool exclusive_right_aligned =
              (low_byte_zero_count < non_zero_count) &&
              (sign_ext_24_count == non_zero_count ||
               top_byte_zero_count == non_zero_count);
          const bool exclusive_left_aligned =
              (sign_ext_24_count < non_zero_count) &&
              (top_byte_zero_count < non_zero_count);
          if (exclusive_right_aligned) {
            mode = 1;
            if (resolved_24bit_mode != nullptr && non_zero_count >= 4) {
              *resolved_24bit_mode = 1;
            }
          } else if (exclusive_left_aligned) {
            mode = 2;
            if (resolved_24bit_mode != nullptr && non_zero_count >= 4) {
              *resolved_24bit_mode = 2;
            }
          } else {
            // 双兼容模棱两可帧（或非零样本不足 4 个）：保持未锁定状态，当次局部使用左对齐
            mode = 2;
          }
        } else {
          mode = 2;
        }
      }
      if (mode == 1) {
        for (size_t i = 0; i < total_src_samples; ++i) {
          const uint32_t uv = static_cast<uint32_t>(src32[i]);
          const int32_t s24 = (uv & 0x00800000U) != 0U
                                  ? static_cast<int32_t>((uv & 0x00FFFFFFU) | 0xFF000000U)
                                  : static_cast<int32_t>(uv & 0x00FFFFFFU);
          (*scratch_src)[i] = static_cast<float>(s24) / 8388608.0f;
        }
      } else {
        for (size_t i = 0; i < total_src_samples; ++i) {
          (*scratch_src)[i] = static_cast<float>(src32[i]) / 2147483648.0f;
        }
      }
    } else {
      // 紧凑 3 字节 24-bit PCM
      total_src_samples = raw_bytes / 3;
      scratch_src->resize(total_src_samples);
      for (size_t i = 0; i < total_src_samples; ++i) {
        const int32_t b0 = raw_data[i * 3];
        const int32_t b1 = raw_data[i * 3 + 1];
        const int8_t b2 = static_cast<int8_t>(raw_data[i * 3 + 2]);
        const int32_t sample24 = (static_cast<int32_t>(b2) << 16) | (b1 << 8) | b0;
        (*scratch_src)[i] = static_cast<float>(sample24) / 8388608.0f;
      }
    }
  } else if (!is_float_pcm && bits_per_sample == 32) {
    total_src_samples = raw_bytes / sizeof(int32_t);
    scratch_src->resize(total_src_samples);
    const auto* src32 = reinterpret_cast<const int32_t*>(raw_data);
    for (size_t i = 0; i < total_src_samples; ++i) {
      (*scratch_src)[i] = static_cast<float>(src32[i]) / 2147483648.0f;
    }
  } else {
    out_stereo->clear();
    return;
  }

  const size_t frames = total_src_samples / src_channels;
  out_stereo->resize(frames * 2);
  if (frames == 0) return;

  const float* src = scratch_src->data();
  float* dst = out_stereo->data();

  if (src_channels == 1) {
    for (size_t f = 0; f < frames; ++f) {
      const float s = src[f];
      dst[f * 2] = s;
      dst[f * 2 + 1] = s;
    }
  } else if (src_channels == 2) {
    std::memcpy(dst, src, frames * 2 * sizeof(float));
  } else {
    const float norm =
        1.0f / std::sqrt(static_cast<float>(src_channels) / 2.0f);
    for (size_t f = 0; f < frames; ++f) {
      const size_t base = f * src_channels;
      float l = src[base];
      float r = src[base + 1];
      if (src_channels == 3) {
        const float fc = src[base + 2] * 0.70710677f;
        l += fc;
        r += fc;
      } else if (src_channels == 4) {
        l += src[base + 2];
        r += src[base + 3];
      } else if (src_channels == 5) {
        const float fc = src[base + 2] * 0.70710677f;
        l += fc + src[base + 3];
        r += fc + src[base + 4];
      } else {
        const float fc = src[base + 2] * 0.70710677f;
        const float lfe = src[base + 3] * 0.35f;
        l += fc + lfe + src[base + 4];
        r += fc + lfe + src[base + 5];
        for (size_t ch = 6; ch < src_channels; ++ch) {
          const float s = src[base + ch] * 0.70710677f;
          if ((ch - 6) % 2 == 0) {
            l += s;
          } else {
            r += s;
          }
        }
      }
      dst[f * 2] = SanitizeFloatSample(l * norm);
      dst[f * 2 + 1] = SanitizeFloatSample(r * norm);
    }
  }
}

void RunPlaybackWorker(std::shared_ptr<MellowWinAudioEngine::SharedState> shared,
                       std::shared_ptr<MellowWinAudioEngine::XAudioRuntimeHolder> runtime,
                       std::string url,
                       std::map<std::string, std::string> headers,
                       uint64_t session_id) {
  const HRESULT hr_co = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

  auto is_cancelled = [&shared, session_id]() -> bool {
    return shared->shutdown_requested.load() ||
           shared->active_session_id.load() != session_id;
  };

  auto emit_error = [&shared, session_id](const std::string& code,
                                          const std::string& msg) {
    if (shared->shutdown_requested.load() ||
        shared->active_session_id.load() != session_id) {
      return;
    }
    MellowWinAudioEngine::AudioEvent ev;
    ev.type = MellowWinAudioEngine::EventType::kPlaybackError;
    ev.code = code;
    ev.message = msg;
    shared->EnqueueEvent(std::move(ev));
  };

  auto pfn_create =
      (runtime && runtime->dll)
          ? reinterpret_cast<PfnXAudio2Create>(
                GetProcAddress(runtime->dll, "XAudio2Create"))
          : nullptr;
  if (!pfn_create) {
    emit_error("XAUDIO_MISSING", "XAudio2 运行时不可用");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  Microsoft::WRL::ComPtr<IXAudio2> xaudio2;
  HRESULT hr = pfn_create(&xaudio2, 0, XAUDIO2_DEFAULT_PROCESSOR);
  if (FAILED(hr) || !xaudio2) {
    emit_error("XAUDIO_INIT_FAILED", "无法创建 XAudio2 实例");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  IXAudio2MasteringVoice* mastering_voice = nullptr;
  hr = xaudio2->CreateMasteringVoice(&mastering_voice);
  if (FAILED(hr) || !mastering_voice) {
    emit_error("XAUDIO_MASTER_FAILED", "无法打开音频输出设备");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  Microsoft::WRL::ComPtr<IMFAttributes> reader_attrs;
  MFCreateAttributes(&reader_attrs, 2);
  if (reader_attrs) {
    reader_attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    reader_attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
  }

  Microsoft::WRL::ComPtr<IMFSourceReader> reader;
  Microsoft::WRL::ComPtr<WinHttpAudioStream> http_stream;

  const bool is_http =
      (url.rfind("http://", 0) == 0 || url.rfind("https://", 0) == 0);
  if (is_http) {
    http_stream.Attach(
        new (std::nothrow) WinHttpAudioStream(url, headers, shared, session_id));
    if (!http_stream) {
      mastering_voice->DestroyVoice();
      emit_error("OOM", "创建网络音频流失败");
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }

    std::string open_err;
    if (!http_stream->OpenInitial(&open_err)) {
      http_stream->Close();
      mastering_voice->DestroyVoice();
      emit_error("MF_OPEN_FAILED",
                 open_err.empty() ? "无法打开在线音频流" : open_err);
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }

    if (is_cancelled()) {
      http_stream->Close();
      mastering_voice->DestroyVoice();
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }

    hr = MFCreateSourceReaderFromByteStream(http_stream.Get(),
                                            reader_attrs.Get(), &reader);
    if (FAILED(hr) || !reader) {
      http_stream->Close();
      mastering_voice->DestroyVoice();
      emit_error("MF_OPEN_FAILED", "Media Foundation 无法解析在线音频流");
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }
  } else {
    // 本地/文件 URI 使用 IMFSourceResolver 带 10s 超时与可取消机制打开，防止坏盘/SMB 挂死
    Microsoft::WRL::ComPtr<IMFSourceResolver> resolver;
    hr = MFCreateSourceResolver(&resolver);
    if (FAILED(hr) || !resolver) {
      mastering_voice->DestroyVoice();
      emit_error("MF_RESOLVER_FAILED", "无法创建媒体源解析器");
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }

    HANDLE done_ev = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    auto* cb = new (std::nothrow) ResolverAsyncCallback(done_ev);
    if (!done_ev || !cb) {
      if (done_ev) CloseHandle(done_ev);
      if (cb) cb->Release();
      mastering_voice->DestroyVoice();
      emit_error("OOM", "创建异步解析上下文失败");
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }

    const std::wstring wide_url = Utf8ToWideStr(url);
    Microsoft::WRL::ComPtr<IUnknown> cancel_cookie;
    hr = resolver->BeginCreateObjectFromURL(
        wide_url.c_str(), MF_RESOLUTION_MEDIASOURCE, nullptr, &cancel_cookie,
        cb, nullptr);

    if (SUCCEEDED(hr)) {
      DWORD waited_ms = 0;
      bool finished = false;
      while (waited_ms < kUrlOpenTimeoutMs) {
        if (is_cancelled()) {
          if (cancel_cookie) {
            resolver->CancelObjectCreation(cancel_cookie.Get());
          }
          CloseHandle(done_ev);
          cb->Release();
          mastering_voice->DestroyVoice();
          if (SUCCEEDED(hr_co)) CoUninitialize();
          return;
        }
        const DWORD wait_rc = WaitForSingleObject(done_ev, 50);
        if (wait_rc == WAIT_OBJECT_0) {
          finished = true;
          break;
        }
        waited_ms += 50;
      }

      if (!finished) {
        if (cancel_cookie) {
          resolver->CancelObjectCreation(cancel_cookie.Get());
        }
        CloseHandle(done_ev);
        cb->Release();
        mastering_voice->DestroyVoice();
        emit_error("MF_OPEN_TIMEOUT", "打开本地音频文件超时");
        if (SUCCEEDED(hr_co)) CoUninitialize();
        return;
      }

      auto async_res = cb->TakeResult();
      MF_OBJECT_TYPE obj_type = MF_OBJECT_INVALID;
      Microsoft::WRL::ComPtr<IUnknown> source_unk;
      if (async_res) {
        hr = resolver->EndCreateObjectFromURL(async_res.Get(), &obj_type,
                                              &source_unk);
      } else {
        hr = E_FAIL;
      }
      Microsoft::WRL::ComPtr<IMFMediaSource> media_source;
      if (SUCCEEDED(hr) && source_unk &&
          SUCCEEDED(source_unk.As(&media_source)) && media_source) {
        hr = MFCreateSourceReaderFromMediaSource(media_source.Get(),
                                                 reader_attrs.Get(), &reader);
      } else {
        hr = E_FAIL;
      }
    }

    CloseHandle(done_ev);
    cb->Release();

    if (FAILED(hr) || !reader) {
      mastering_voice->DestroyVoice();
      emit_error("MF_OPEN_FAILED", "Media Foundation 无法打开音频文件");
      if (SUCCEEDED(hr_co)) CoUninitialize();
      return;
    }
  }

  if (is_cancelled()) {
    if (http_stream) http_stream->Close();
    mastering_voice->DestroyVoice();
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  // 探测原生采样率与声道数（放开单声道/多声道，不再硬性强制 2 声道防 MF_FORMAT_FAILED）
  uint32_t target_rate = 44100;
  uint32_t target_channels = 2;
  Microsoft::WRL::ComPtr<IMFMediaType> native_type;
  if (SUCCEEDED(reader->GetNativeMediaType(
          static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0,
          &native_type)) &&
      native_type) {
    UINT32 native_rate = 0;
    if (SUCCEEDED(native_type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND,
                                         &native_rate)) &&
        native_rate >= 8000 && native_rate <= 192000) {
      target_rate = native_rate;
    }
    UINT32 native_ch = 0;
    if (SUCCEEDED(native_type->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS,
                                         &native_ch)) &&
        native_ch >= 1) {
      target_channels = native_ch;
    }
  }

  // 1. 优先请求原生声道 + 32-bit IEEE Float；失败再退回 2 声道 Float、泛 Float 与 16-bit PCM
  auto try_negotiate = [&reader](const GUID& subtype, UINT32 ch,
                                 UINT32 rate) -> bool {
    Microsoft::WRL::ComPtr<IMFMediaType> media_type;
    if (FAILED(MFCreateMediaType(&media_type)) || !media_type) return false;
    media_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
    media_type->SetGUID(MF_MT_SUBTYPE, subtype);
    if (ch > 0) {
      media_type->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, ch);
    }
    if (rate > 0) {
      media_type->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, rate);
    }
    if (subtype == MFAudioFormat_Float) {
      media_type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 32);
    } else if (subtype == MFAudioFormat_PCM) {
      media_type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
    }
    return SUCCEEDED(reader->SetCurrentMediaType(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), nullptr,
        media_type.Get()));
  };

  bool negotiated = try_negotiate(MFAudioFormat_Float, target_channels, target_rate);
  if (!negotiated && target_channels != 2) {
    negotiated = try_negotiate(MFAudioFormat_Float, 2, target_rate);
  }
  if (!negotiated) {
    negotiated = try_negotiate(MFAudioFormat_Float, 0, 0);
  }
  if (!negotiated) {
    negotiated = try_negotiate(MFAudioFormat_PCM, target_channels, target_rate);
  }
  if (!negotiated) {
    negotiated = try_negotiate(MFAudioFormat_PCM, 0, 0);
  }

  if (!negotiated) {
    if (http_stream) http_stream->Close();
    mastering_voice->DestroyVoice();
    emit_error("MF_FORMAT_FAILED", "无法协商音频解码输出格式");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  Microsoft::WRL::ComPtr<IMFMediaType> actual_type;
  uint32_t sample_rate = target_rate;
  uint32_t src_channels = target_channels;
  bool is_float_pcm = true;
  uint32_t bits_per_sample = 32;
  uint32_t block_align = 0;
  if (SUCCEEDED(reader->GetCurrentMediaType(
          static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM),
          &actual_type)) &&
      actual_type) {
    UINT32 actual_rate = 0;
    UINT32 actual_ch = 0;
    UINT32 actual_bits = 0;
    UINT32 actual_block_align = 0;
    GUID actual_sub = GUID_NULL;
    if (SUCCEEDED(actual_type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND,
                                         &actual_rate)) &&
        actual_rate > 0) {
      sample_rate = actual_rate;
    }
    if (SUCCEEDED(actual_type->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS,
                                         &actual_ch)) &&
        actual_ch > 0) {
      src_channels = actual_ch;
    }
    if (SUCCEEDED(actual_type->GetGUID(MF_MT_SUBTYPE, &actual_sub))) {
      is_float_pcm = (actual_sub == MFAudioFormat_Float);
    }
    if (SUCCEEDED(actual_type->GetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE,
                                         &actual_bits)) &&
        actual_bits > 0) {
      bits_per_sample = actual_bits;
    } else {
      bits_per_sample = is_float_pcm ? 32 : 16;
    }
    if (SUCCEEDED(actual_type->GetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT,
                                         &actual_block_align)) &&
        actual_block_align > 0) {
      block_align = actual_block_align;
    }
  }

  // 提取音频总时长 (100ns -> ms)
  int64_t duration_ms = 0;
  PROPVARIANT dur_var;
  PropVariantInit(&dur_var);
  if (SUCCEEDED(reader->GetPresentationAttribute(
          static_cast<DWORD>(MF_SOURCE_READER_MEDIASOURCE), MF_PD_DURATION,
          &dur_var))) {
    if (dur_var.vt == VT_UI8) {
      duration_ms = static_cast<int64_t>(dur_var.uhVal.QuadPart / 10000ULL);
    } else if (dur_var.vt == VT_I8) {
      duration_ms = dur_var.hVal.QuadPart / 10000LL;
    }
  }
  PropVariantClear(&dur_var);

  if (duration_ms > 0) {
    MellowWinAudioEngine::AudioEvent dur_ev;
    dur_ev.type = MellowWinAudioEngine::EventType::kDurationChanged;
    dur_ev.int_value = duration_ms;
    shared->EnqueueEvent(std::move(dur_ev));
  }

  // XAudio2 输出固定为立体声 32-bit 浮点，单声道自动复制、多声道自动下混
  WAVEFORMATEX wfx = {};
  wfx.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
  wfx.nChannels = 2;
  wfx.nSamplesPerSec = sample_rate;
  wfx.wBitsPerSample = 32;
  wfx.nBlockAlign = static_cast<WORD>(2 * sizeof(float));
  wfx.nAvgBytesPerSec = sample_rate * wfx.nBlockAlign;

  XAudioVoiceCallback voice_callback(&shared->worker_cv);
  IXAudio2SourceVoice* source_voice = nullptr;
  hr = xaudio2->CreateSourceVoice(&source_voice, &wfx, 0,
                                  XAUDIO2_DEFAULT_FREQ_RATIO, &voice_callback);
  if (FAILED(hr) || !source_voice) {
    if (http_stream) http_stream->Close();
    mastering_voice->DestroyVoice();
    emit_error("XAUDIO_VOICE_FAILED", "无法创建 XAudio2 音频源通道");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  {
    std::lock_guard<std::mutex> lock(shared->voice_mutex);
    if (!is_cancelled()) {
      shared->active_source_voice_raw = source_voice;
      shared->active_voice_session_id = session_id;
    }
  }

  source_voice->SetVolume(static_cast<float>(shared->volume.load()));
  source_voice->Start(0);

  {
    MellowWinAudioEngine::AudioEvent play_ev;
    play_ev.type = MellowWinAudioEngine::EventType::kPlayingChanged;
    play_ev.bool_value = true;
    shared->EnqueueEvent(std::move(play_ev));
  }

  WorkerDspProcessor dsp;
  dsp.ResetStates();

  std::array<std::vector<float>, kRingSlotCount> ring_buffers;
  std::vector<float> scratch_src;
  std::vector<float> stereo_pcm;
  size_t ring_index = 0;
  int resolved_24bit_mode = 0; // 0=未定, 1=右对齐24-in-32, 2=左对齐Q31

  int64_t position_base_ms = 0;
  uint64_t samples_played_base = 0;
  bool voice_paused_state = false;
  bool end_of_stream = false;
  auto last_pos_report = std::chrono::steady_clock::now();

  while (!is_cancelled()) {
    // 1. 响应 Seek 跳转请求
    if (shared->seek_pending.exchange(false)) {
      const int64_t target_ms = shared->seek_target_ms.load();
      source_voice->Stop(0);
      source_voice->FlushSourceBuffers();

      PROPVARIANT seek_var;
      PropVariantInit(&seek_var);
      seek_var.vt = VT_I8;
      seek_var.hVal.QuadPart = target_ms * 10000LL;
      const HRESULT seek_hr = reader->SetCurrentPosition(GUID_NULL, seek_var);
      PropVariantClear(&seek_var);

      if (SUCCEEDED(seek_hr)) {
        XAUDIO2_VOICE_STATE st = {};
        source_voice->GetState(&st);
        samples_played_base = st.SamplesPlayed;
        position_base_ms = target_ms;
        end_of_stream = false;
        dsp.ResetStates();

        MellowWinAudioEngine::AudioEvent pos_ev;
        pos_ev.type = MellowWinAudioEngine::EventType::kPositionChanged;
        pos_ev.int_value = target_ms;
        shared->EnqueueEvent(std::move(pos_ev));
      }

      if (!shared->paused.load()) {
        source_voice->Start(0);
        voice_paused_state = false;
      }
    }

    // 2. 响应暂停 / 恢复
    const bool want_pause = shared->paused.load();
    if (want_pause != voice_paused_state) {
      if (want_pause) {
        source_voice->Stop(0);
      } else {
        source_voice->Start(0);
      }
      voice_paused_state = want_pause;
    }

    if (want_pause) {
      std::unique_lock<std::mutex> lk(shared->worker_mutex);
      shared->worker_cv.wait_for(lk, std::chrono::milliseconds(50), [&] {
        return is_cancelled() || shared->seek_pending.load() ||
               !shared->paused.load();
      });
      continue;
    }

    // 3. 上报播放进度 (~200ms 节流)
    XAUDIO2_VOICE_STATE voice_state = {};
    source_voice->GetState(&voice_state);
    const auto now = std::chrono::steady_clock::now();
    if (std::chrono::duration_cast<std::chrono::milliseconds>(now -
                                                              last_pos_report)
            .count() >= 200) {
      last_pos_report = now;
      const uint64_t played_delta =
          voice_state.SamplesPlayed >= samples_played_base
              ? (voice_state.SamplesPlayed - samples_played_base)
              : 0;
      const int64_t cur_pos_ms =
          position_base_ms +
          static_cast<int64_t>((played_delta * 1000ULL) / sample_rate);
      MellowWinAudioEngine::AudioEvent pos_ev;
      pos_ev.type = MellowWinAudioEngine::EventType::kPositionChanged;
      pos_ev.int_value = cur_pos_ms;
      shared->EnqueueEvent(std::move(pos_ev));
    }

    // 4. 流结束判定：等待队列中残留帧彻底播完
    if (end_of_stream) {
      if (voice_state.BuffersQueued == 0) {
        MellowWinAudioEngine::AudioEvent done_ev;
        done_ev.type = MellowWinAudioEngine::EventType::kPlayerComplete;
        shared->EnqueueEvent(std::move(done_ev));
        break;
      }
      std::unique_lock<std::mutex> lk(shared->worker_mutex);
      shared->worker_cv.wait_for(lk, std::chrono::milliseconds(20), [&] {
        return is_cancelled() || shared->seek_pending.load();
      });
      continue;
    }

    // 5. 控制环形排队深度
    if (voice_state.BuffersQueued >= kRingSlotCount) {
      std::unique_lock<std::mutex> lk(shared->worker_mutex);
      shared->worker_cv.wait_for(lk, std::chrono::milliseconds(15), [&] {
        return is_cancelled() || shared->seek_pending.load() ||
               shared->paused.load();
      });
      continue;
    }

    // 6. 读取并解码音频帧
    DWORD flags = 0;
    LONGLONG sample_ts = 0;
    Microsoft::WRL::ComPtr<IMFSample> sample;
    hr = reader->ReadSample(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0, nullptr,
        &flags, &sample_ts, &sample);
    if (FAILED(hr)) {
      emit_error("MF_READ_FAILED", "音频解码流读取异常");
      break;
    }

    if (flags & MF_SOURCE_READERF_ENDOFSTREAM) {
      end_of_stream = true;
      continue;
    }

    if (!sample) {
      continue;
    }

    Microsoft::WRL::ComPtr<IMFMediaBuffer> media_buffer;
    hr = sample->ConvertToContiguousBuffer(&media_buffer);
    if (FAILED(hr) || !media_buffer) {
      continue;
    }

    BYTE* raw_data = nullptr;
    DWORD raw_bytes = 0;
    hr = media_buffer->Lock(&raw_data, nullptr, &raw_bytes);
    if (FAILED(hr) || !raw_data || raw_bytes == 0) {
      if (SUCCEEDED(hr)) media_buffer->Unlock();
      continue;
    }

    ConvertToStereoFloat(raw_data, raw_bytes, src_channels, is_float_pcm,
                         bits_per_sample, block_align, &resolved_24bit_mode,
                         &scratch_src, &stereo_pcm);
    media_buffer->Unlock();

    const size_t total_frames = stereo_pcm.size() / 2;
    size_t frame_offset = 0;
    while (frame_offset < total_frames && !is_cancelled() &&
           !shared->seek_pending.load()) {
      for (;;) {
        XAUDIO2_VOICE_STATE st = {};
        source_voice->GetState(&st);
        if (st.BuffersQueued < kRingSlotCount || is_cancelled() ||
            shared->seek_pending.load()) {
          break;
        }
        std::unique_lock<std::mutex> lk(shared->worker_mutex);
        shared->worker_cv.wait_for(lk, std::chrono::milliseconds(10));
      }

      if (is_cancelled() || shared->seek_pending.load()) {
        break;
      }

      const size_t chunk_frames =
          (std::min)(kFramesPerChunk, total_frames - frame_offset);
      const size_t chunk_floats = chunk_frames * 2;
      auto& slot = ring_buffers[ring_index % kRingSlotCount];
      slot.resize(chunk_floats);
      std::memcpy(slot.data(), stereo_pcm.data() + frame_offset * 2,
                  chunk_floats * sizeof(float));

      dsp.ProcessStereoInPlace(slot.data(), chunk_frames, sample_rate,
                               shared->dsp_params);

      XAUDIO2_BUFFER xbuf = {};
      xbuf.AudioBytes = static_cast<UINT32>(chunk_floats * sizeof(float));
      xbuf.pAudioData = reinterpret_cast<const BYTE*>(slot.data());
      if (FAILED(source_voice->SubmitSourceBuffer(&xbuf))) {
        break;
      }

      ++ring_index;
      frame_offset += chunk_frames;
    }
  }

  // 安全销毁 Voice 与网络流
  {
    std::lock_guard<std::mutex> lock(shared->voice_mutex);
    if (shared->active_source_voice_raw == source_voice) {
      shared->active_source_voice_raw = nullptr;
      shared->active_voice_session_id = 0;
    }
  }
  source_voice->Stop(0);
  source_voice->FlushSourceBuffers();
  source_voice->DestroyVoice();
  mastering_voice->DestroyVoice();
  if (http_stream) {
    http_stream->Close();
  }

  if (SUCCEEDED(hr_co)) {
    CoUninitialize();
  }
}

}  // namespace

MellowWinAudioEngine::XAudioRuntimeHolder::~XAudioRuntimeHolder() {
  if (mf_started) {
    MFShutdown();
    mf_started = false;
  }
  if (dll) {
    FreeLibrary(dll);
    dll = nullptr;
  }
}

void MellowWinAudioEngine::SharedState::EnqueueEvent(AudioEvent event) {
  HWND target = nullptr;
  UINT msg = 0;
  {
    std::lock_guard<std::mutex> lock(event_mutex);
    if (shutdown_requested.load()) return;
    if (event.type == EventType::kPositionChanged && !event_queue.empty() &&
        event_queue.back().type == EventType::kPositionChanged) {
      event_queue.back() = std::move(event);
    } else {
      event_queue.push_back(std::move(event));
    }
    target = notify_hwnd;
    msg = notify_message;
  }
  if (target && IsWindow(target)) {
    PostMessageW(target, msg, 0, 0);
  }
}

MellowWinAudioEngine::MellowWinAudioEngine(HWND notify_hwnd,
                                           UINT notify_message)
    : shared_(std::make_shared<SharedState>()) {
  shared_->notify_hwnd = notify_hwnd;
  shared_->notify_message = notify_message;
  for (auto& g : shared_->dsp_params.gains_db) {
    g.store(0.0, std::memory_order_relaxed);
  }
}

MellowWinAudioEngine::~MellowWinAudioEngine() {
  Shutdown();
}

void MellowWinAudioEngine::CancelActiveSessionAsync() {
  shared_->active_session_id.fetch_add(1);
  shared_->worker_cv.notify_all();
}

void MellowWinAudioEngine::Shutdown() {
  shared_->shutdown_requested.store(true);
  CancelActiveSessionAsync();
  {
    std::lock_guard<std::mutex> lock(shared_->event_mutex);
    shared_->notify_hwnd = nullptr;
    shared_->event_queue.clear();
  }
  std::lock_guard<std::mutex> lock(init_mutex_);
  runtime_.reset();
  available_ = false;
}

bool MellowWinAudioEngine::EnsureInitialized() {
  std::lock_guard<std::mutex> lock(init_mutex_);
  if (init_attempted_) {
    return available_;
  }
  init_attempted_ = true;

  auto holder = std::make_shared<XAudioRuntimeHolder>();

  // 1. 动态加载系统原生 XAudio2 运行时
  holder->dll = LoadLibraryW(L"XAudio2_9.dll");
  if (!holder->dll) {
    holder->dll = LoadLibraryW(L"XAudio2_8.dll");
  }
  if (!holder->dll) {
    available_ = false;
    return false;
  }

  auto pfn_create = reinterpret_cast<PfnXAudio2Create>(
      GetProcAddress(holder->dll, "XAudio2Create"));
  if (!pfn_create) {
    available_ = false;
    return false;
  }

  // 2. 启动 Media Foundation
  HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
  if (FAILED(hr)) {
    available_ = false;
    return false;
  }
  holder->mf_started = true;

  // 3. 验证能够建立 XAudio2 与 MasteringVoice
  Microsoft::WRL::ComPtr<IXAudio2> probe_xa;
  hr = pfn_create(&probe_xa, 0, XAUDIO2_DEFAULT_PROCESSOR);
  if (FAILED(hr) || !probe_xa) {
    available_ = false;
    return false;
  }

  IXAudio2MasteringVoice* mastering = nullptr;
  hr = probe_xa->CreateMasteringVoice(&mastering);
  if (FAILED(hr) || !mastering) {
    available_ = false;
    return false;
  }
  mastering->DestroyVoice();

  runtime_ = std::move(holder);
  available_ = true;
  return true;
}

bool MellowWinAudioEngine::IsAvailable() {
  return EnsureInitialized();
}

bool MellowWinAudioEngine::Play(
    const std::string& url,
    const std::map<std::string, std::string>& headers) {
  if (url.empty() || !EnsureInitialized() || shared_->shutdown_requested.load()) {
    return false;
  }

  std::shared_ptr<XAudioRuntimeHolder> runtime_copy;
  {
    std::lock_guard<std::mutex> lock(init_mutex_);
    runtime_copy = runtime_;
  }
  if (!runtime_copy || !runtime_copy->dll) {
    return false;
  }

  const uint64_t new_session = shared_->active_session_id.fetch_add(1) + 1;
  shared_->paused.store(false);
  shared_->seek_pending.store(false);
  shared_->seek_target_ms.store(0);
  shared_->worker_cv.notify_all();

  // 后台异步分离运行，禁止在 UI 主线程阻塞 join()
  std::thread(RunPlaybackWorker, shared_, std::move(runtime_copy), url, headers,
              new_session)
      .detach();
  return true;
}

void MellowWinAudioEngine::Pause() {
  shared_->paused.store(true);
  shared_->worker_cv.notify_all();
  AudioEvent ev;
  ev.type = EventType::kPlayingChanged;
  ev.bool_value = false;
  shared_->EnqueueEvent(std::move(ev));
}

void MellowWinAudioEngine::Resume() {
  shared_->paused.store(false);
  shared_->worker_cv.notify_all();
  AudioEvent ev;
  ev.type = EventType::kPlayingChanged;
  ev.bool_value = true;
  shared_->EnqueueEvent(std::move(ev));
}

void MellowWinAudioEngine::Stop() {
  CancelActiveSessionAsync();
  shared_->paused.store(false);
}

void MellowWinAudioEngine::Seek(int64_t position_ms) {
  shared_->seek_target_ms.store((std::max)(int64_t{0}, position_ms));
  shared_->seek_pending.store(true);
  shared_->worker_cv.notify_all();
}

void MellowWinAudioEngine::SetVolume(double volume) {
  const double clamped = (std::max)(0.0, (std::min)(1.0, volume));
  shared_->volume.store(clamped);
  std::lock_guard<std::mutex> lock(shared_->voice_mutex);
  auto* voice = reinterpret_cast<IXAudio2SourceVoice*>(
      shared_->active_source_voice_raw);
  if (voice &&
      shared_->active_voice_session_id == shared_->active_session_id.load()) {
    voice->SetVolume(static_cast<float>(clamped));
  }
}

void MellowWinAudioEngine::ApplyAudioEffects(
    bool enabled,
    const std::vector<double>& band_gains_db,
    double bass_boost,
    double spatializer) {
  auto& dsp = shared_->dsp_params;
  dsp.enabled.store(enabled, std::memory_order_relaxed);
  for (size_t i = 0; i < 10; ++i) {
    const double raw = i < band_gains_db.size() ? band_gains_db[i] : 0.0;
    const double clamped = (std::max)(-12.0, (std::min)(12.0, raw));
    dsp.gains_db[i].store(clamped, std::memory_order_relaxed);
  }
  dsp.bass_boost.store((std::max)(0.0, (std::min)(1.0, bass_boost)),
                       std::memory_order_relaxed);
  dsp.spatializer.store((std::max)(0.0, (std::min)(1.0, spatializer)),
                        std::memory_order_relaxed);
  dsp.version.fetch_add(1, std::memory_order_release);
}

std::vector<MellowWinAudioEngine::AudioEvent> MellowWinAudioEngine::DrainEvents() {
  std::lock_guard<std::mutex> lock(shared_->event_mutex);
  std::vector<AudioEvent> out;
  out.reserve(shared_->event_queue.size());
  while (!shared_->event_queue.empty()) {
    out.push_back(std::move(shared_->event_queue.front()));
    shared_->event_queue.pop_front();
  }
  return out;
}
