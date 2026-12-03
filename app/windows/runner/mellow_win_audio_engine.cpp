#include "mellow_win_audio_engine.h"

#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>
#include <objbase.h>
#include <propidl.h>
#include <wrl/client.h>
#include <xaudio2.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr std::array<double, 10> kBandFrequencies = {
    31.0, 62.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0};
constexpr size_t kRingSlotCount = 4;
constexpr size_t kFramesPerChunk = 2048;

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

inline float SoftClipSample(float x) {
  const float abs_x = std::fabs(x);
  if (abs_x <= 0.85f) {
    return x;
  }
  const float sign = x >= 0.0f ? 1.0f : -1.0f;
  const float excess = (abs_x - 0.85f) / 0.15f;
  return sign * (0.85f + 0.13f * std::tanh(excess));
}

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

}  // namespace

MellowWinAudioEngine::MellowWinAudioEngine(HWND notify_hwnd,
                                           UINT notify_message)
    : notify_hwnd_(notify_hwnd), notify_message_(notify_message) {}

MellowWinAudioEngine::~MellowWinAudioEngine() {
  Shutdown();
}

void MellowWinAudioEngine::Shutdown() {
  Stop();

  std::lock_guard<std::mutex> lock(init_mutex_);
  if (mf_started_) {
    MFShutdown();
    mf_started_ = false;
  }
  if (xaudio_dll_) {
    FreeLibrary(xaudio_dll_);
    xaudio_dll_ = nullptr;
  }
  available_ = false;
}

bool MellowWinAudioEngine::EnsureInitialized() {
  std::lock_guard<std::mutex> lock(init_mutex_);
  if (init_attempted_) {
    return available_;
  }
  init_attempted_ = true;

  // 1. 动态加载系统原生 XAudio2 运行时，避免极简环境直接缺少 DLL 闪退
  xaudio_dll_ = LoadLibraryW(L"XAudio2_9.dll");
  if (!xaudio_dll_) {
    xaudio_dll_ = LoadLibraryW(L"XAudio2_8.dll");
  }
  if (!xaudio_dll_) {
    available_ = false;
    return false;
  }

  auto pfn_create = reinterpret_cast<PfnXAudio2Create>(
      GetProcAddress(xaudio_dll_, "XAudio2Create"));
  if (!pfn_create) {
    FreeLibrary(xaudio_dll_);
    xaudio_dll_ = nullptr;
    available_ = false;
    return false;
  }

  // 2. 启动 Media Foundation
  HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET);
  if (FAILED(hr)) {
    FreeLibrary(xaudio_dll_);
    xaudio_dll_ = nullptr;
    available_ = false;
    return false;
  }
  mf_started_ = true;

  // 3. 验证能够建立 XAudio2 与 MasteringVoice（探测系统声卡可用性）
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
  available_ = true;
  return true;
}

bool MellowWinAudioEngine::IsAvailable() {
  return EnsureInitialized();
}

void MellowWinAudioEngine::StopWorkerThread() {
  stop_requested_.store(true);
  worker_cv_.notify_all();
  if (worker_thread_.joinable()) {
    worker_thread_.join();
  }
}

bool MellowWinAudioEngine::Play(const std::string& url) {
  if (url.empty() || !EnsureInitialized()) {
    return false;
  }

  const uint64_t new_session = active_session_id_.fetch_add(1) + 1;
  StopWorkerThread();

  stop_requested_.store(false);
  paused_.store(false);
  seek_pending_.store(false);
  seek_target_ms_.store(0);

  {
    std::lock_guard<std::mutex> lock(dsp_mutex_);
    dsp_dirty_ = true;
    ResetDspStates();
  }

  worker_thread_ = std::thread(&MellowWinAudioEngine::PlaybackWorker, this, url,
                               new_session);
  return true;
}

void MellowWinAudioEngine::Pause() {
  paused_.store(true);
  worker_cv_.notify_all();
  AudioEvent ev;
  ev.type = EventType::kPlayingChanged;
  ev.bool_value = false;
  EnqueueEvent(std::move(ev));
}

void MellowWinAudioEngine::Resume() {
  paused_.store(false);
  worker_cv_.notify_all();
  AudioEvent ev;
  ev.type = EventType::kPlayingChanged;
  ev.bool_value = true;
  EnqueueEvent(std::move(ev));
}

void MellowWinAudioEngine::Stop() {
  active_session_id_.fetch_add(1);
  StopWorkerThread();
  paused_.store(false);
}

void MellowWinAudioEngine::Seek(int64_t position_ms) {
  seek_target_ms_.store((std::max)(int64_t{0}, position_ms));
  seek_pending_.store(true);
  worker_cv_.notify_all();
}

void MellowWinAudioEngine::SetVolume(double volume) {
  const double clamped = (std::max)(0.0, (std::min)(1.0, volume));
  volume_.store(clamped);
  std::lock_guard<std::mutex> lock(voice_mutex_);
  auto* voice = reinterpret_cast<IXAudio2SourceVoice*>(active_source_voice_raw_);
  if (voice) {
    voice->SetVolume(static_cast<float>(clamped));
  }
}

void MellowWinAudioEngine::ApplyAudioEffects(
    bool enabled,
    const std::vector<double>& band_gains_db,
    double bass_boost,
    double spatializer) {
  std::lock_guard<std::mutex> lock(dsp_mutex_);
  dsp_settings_.enabled = enabled;
  for (size_t i = 0; i < 10; ++i) {
    const double raw = i < band_gains_db.size() ? band_gains_db[i] : 0.0;
    dsp_settings_.gains_db[i] = (std::max)(-12.0, (std::min)(12.0, raw));
  }
  dsp_settings_.bass_boost = (std::max)(0.0, (std::min)(1.0, bass_boost));
  dsp_settings_.spatializer = (std::max)(0.0, (std::min)(1.0, spatializer));
  dsp_dirty_ = true;
}

void MellowWinAudioEngine::EnqueueEvent(AudioEvent event) {
  {
    std::lock_guard<std::mutex> lock(event_mutex_);
    // 防止位置事件积压：如队尾也是位置事件则覆盖合并
    if (event.type == EventType::kPositionChanged && !event_queue_.empty() &&
        event_queue_.back().type == EventType::kPositionChanged) {
      event_queue_.back() = std::move(event);
    } else {
      event_queue_.push_back(std::move(event));
    }
  }
  if (notify_hwnd_ && IsWindow(notify_hwnd_)) {
    PostMessageW(notify_hwnd_, notify_message_, 0, 0);
  }
}

std::vector<MellowWinAudioEngine::AudioEvent> MellowWinAudioEngine::DrainEvents() {
  std::lock_guard<std::mutex> lock(event_mutex_);
  std::vector<AudioEvent> out;
  out.reserve(event_queue_.size());
  while (!event_queue_.empty()) {
    out.push_back(std::move(event_queue_.front()));
    event_queue_.pop_front();
  }
  return out;
}

void MellowWinAudioEngine::ResetDspStates() {
  for (auto& band : eq_states_) {
    band[0] = BiquadChannelState{};
    band[1] = BiquadChannelState{};
  }
  bass_states_[0] = BiquadChannelState{};
  bass_states_[1] = BiquadChannelState{};
}

void MellowWinAudioEngine::RebuildDspFilters(uint32_t sample_rate) {
  const double fs = static_cast<double>(sample_rate > 0 ? sample_rate : 44100);
  dsp_sample_rate_ = sample_rate;
  dsp_dirty_ = false;

  if (!dsp_settings_.enabled) {
    for (auto& c : eq_coeffs_) {
      c = BiquadCoeffs{};
    }
    bass_coeffs_ = BiquadCoeffs{};
    preamp_gain_ = 1.0;
    return;
  }

  double max_positive_db = 0.0;

  // 10-Band RBJ Peaking EQ
  constexpr double q = 1.414;
  for (size_t i = 0; i < 10; ++i) {
    const double gain_db = dsp_settings_.gains_db[i];
    const double fc = kBandFrequencies[i];
    if (std::fabs(gain_db) < 0.05 || fc >= fs * 0.45) {
      eq_coeffs_[i] = BiquadCoeffs{};
      continue;
    }
    if (gain_db > max_positive_db) {
      max_positive_db = gain_db;
    }

    const double a = std::pow(10.0, gain_db / 40.0);
    const double w0 = 2.0 * kPi * fc / fs;
    const double cos_w0 = std::cos(w0);
    const double sin_w0 = std::sin(w0);
    const double alpha = sin_w0 / (2.0 * q);

    const double b0 = 1.0 + alpha * a;
    const double b1 = -2.0 * cos_w0;
    const double b2 = 1.0 - alpha * a;
    const double a0 = 1.0 + alpha / a;
    const double a1 = -2.0 * cos_w0;
    const double a2 = 1.0 - alpha / a;

    eq_coeffs_[i].b0 = b0 / a0;
    eq_coeffs_[i].b1 = b1 / a0;
    eq_coeffs_[i].b2 = b2 / a0;
    eq_coeffs_[i].a1 = a1 / a0;
    eq_coeffs_[i].a2 = a2 / a0;
    eq_coeffs_[i].active = true;
  }

  // Sub-Bass Low-Shelf Filter (fc = 95 Hz, 0..+9 dB)
  if (dsp_settings_.bass_boost > 0.005 && fs > 800.0) {
    const double bass_db = dsp_settings_.bass_boost * 9.0;
    max_positive_db += bass_db * 0.45;
    const double a = std::pow(10.0, bass_db / 40.0);
    const double w0 = 2.0 * kPi * 95.0 / fs;
    const double cos_w0 = std::cos(w0);
    const double sin_w0 = std::sin(w0);
    constexpr double slope = 0.75;
    const double alpha =
        (sin_w0 * 0.5) *
        std::sqrt((a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0);
    const double two_sqrt_a_alpha = 2.0 * std::sqrt(a) * alpha;

    const double b0 = a * ((a + 1.0) - (a - 1.0) * cos_w0 + two_sqrt_a_alpha);
    const double b1 = 2.0 * a * ((a - 1.0) - (a + 1.0) * cos_w0);
    const double b2 = a * ((a + 1.0) - (a - 1.0) * cos_w0 - two_sqrt_a_alpha);
    const double a0 = (a + 1.0) + (a - 1.0) * cos_w0 + two_sqrt_a_alpha;
    const double a1 = -2.0 * ((a - 1.0) + (a + 1.0) * cos_w0);
    const double a2 = (a + 1.0) + (a - 1.0) * cos_w0 - two_sqrt_a_alpha;

    bass_coeffs_.b0 = b0 / a0;
    bass_coeffs_.b1 = b1 / a0;
    bass_coeffs_.b2 = b2 / a0;
    bass_coeffs_.a1 = a1 / a0;
    bass_coeffs_.a2 = a2 / a0;
    bass_coeffs_.active = true;
  } else {
    bass_coeffs_ = BiquadCoeffs{};
  }

  // Headroom 预衰减保护
  if (max_positive_db > 3.0) {
    preamp_gain_ = std::pow(10.0, -0.35 * (max_positive_db - 2.0) / 20.0);
  } else {
    preamp_gain_ = 1.0;
  }
}

void MellowWinAudioEngine::ProcessPcmInPlace(float* interleaved_stereo,
                                             size_t frame_count,
                                             uint32_t sample_rate) {
  std::lock_guard<std::mutex> lock(dsp_mutex_);
  if (dsp_dirty_ || dsp_sample_rate_ != sample_rate) {
    RebuildDspFilters(sample_rate);
  }
  if (!dsp_settings_.enabled) {
    return;
  }

  const double spatial = dsp_settings_.spatializer;
  const bool has_spatial = spatial > 0.005;
  const double mid_gain = has_spatial ? (1.0 - spatial * 0.08) : 1.0;
  const double side_gain = has_spatial ? (1.0 + spatial * 0.85) : 1.0;

  for (size_t frame = 0; frame < frame_count; ++frame) {
    double l = static_cast<double>(interleaved_stereo[frame * 2]) * preamp_gain_;
    double r =
        static_cast<double>(interleaved_stereo[frame * 2 + 1]) * preamp_gain_;

    // 1. Sub-Bass 低频搁架增强
    if (bass_coeffs_.active) {
      double samples[2] = {l, r};
      for (size_t ch = 0; ch < 2; ++ch) {
        auto& st = bass_states_[ch];
        const double x0 = samples[ch];
        const double y0 = bass_coeffs_.b0 * x0 + bass_coeffs_.b1 * st.x1 +
                          bass_coeffs_.b2 * st.x2 - bass_coeffs_.a1 * st.y1 -
                          bass_coeffs_.a2 * st.y2;
        st.x2 = st.x1;
        st.x1 = x0;
        st.y2 = st.y1;
        st.y1 = y0;
        samples[ch] = y0;
      }
      l = samples[0];
      r = samples[1];
    }

    // 2. 串联 10-Band RBJ Peaking EQ
    for (size_t band = 0; band < 10; ++band) {
      const auto& c = eq_coeffs_[band];
      if (!c.active) continue;
      double samples[2] = {l, r};
      for (size_t ch = 0; ch < 2; ++ch) {
        auto& st = eq_states_[band][ch];
        const double x0 = samples[ch];
        const double y0 = c.b0 * x0 + c.b1 * st.x1 + c.b2 * st.x2 -
                          c.a1 * st.y1 - c.a2 * st.y2;
        st.x2 = st.x1;
        st.x1 = x0;
        st.y2 = st.y1;
        st.y1 = y0;
        samples[ch] = y0;
      }
      l = samples[0];
      r = samples[1];
    }

    // 3. Mid-Side 3D 空间环绕扩宽矩阵
    if (has_spatial) {
      const double mid = 0.5 * (l + r) * mid_gain;
      const double side = 0.5 * (l - r) * side_gain;
      l = mid + side;
      r = mid - side;
    }

    // 4. 软削波限幅输出
    interleaved_stereo[frame * 2] = SoftClipSample(static_cast<float>(l));
    interleaved_stereo[frame * 2 + 1] = SoftClipSample(static_cast<float>(r));
  }
}

void MellowWinAudioEngine::PlaybackWorker(std::string url,
                                          uint64_t session_id) {
  const HRESULT hr_co = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

  auto emit_error = [this, session_id](const std::string& code,
                                       const std::string& msg) {
    if (session_id != active_session_id_.load()) return;
    AudioEvent ev;
    ev.type = EventType::kPlaybackError;
    ev.code = code;
    ev.message = msg;
    EnqueueEvent(std::move(ev));
  };

  auto pfn_create = xaudio_dll_
                        ? reinterpret_cast<PfnXAudio2Create>(
                              GetProcAddress(xaudio_dll_, "XAudio2Create"))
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

  // 创建 Media Foundation SourceReader (支持本地与 HTTP/HTTPS 流)
  Microsoft::WRL::ComPtr<IMFAttributes> reader_attrs;
  MFCreateAttributes(&reader_attrs, 2);
  if (reader_attrs) {
    reader_attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    reader_attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
  }

  const std::wstring wide_url = Utf8ToWideStr(url);
  Microsoft::WRL::ComPtr<IMFSourceReader> reader;
  hr = MFCreateSourceReaderFromURL(wide_url.c_str(), reader_attrs.Get(),
                                   &reader);
  if (FAILED(hr) || !reader) {
    mastering_voice->DestroyVoice();
    emit_error("MF_OPEN_FAILED", "Media Foundation 无法打开音频流");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  // 检查停播信号（网络打开可能耗时）
  if (stop_requested_.load() || session_id != active_session_id_.load()) {
    mastering_voice->DestroyVoice();
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  // 探测原始采样率（优先保留高采样率，缺省 44100 Hz）
  uint32_t target_rate = 44100;
  Microsoft::WRL::ComPtr<IMFMediaType> native_type;
  if (SUCCEEDED(reader->GetNativeMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM,
                                           0, &native_type)) &&
      native_type) {
    UINT32 native_rate = 0;
    if (SUCCEEDED(native_type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND,
                                         &native_rate)) &&
        native_rate >= 8000 && native_rate <= 192000) {
      target_rate = native_rate;
    }
  }

  // 协商统一 32-bit IEEE Float 立体声输出流
  Microsoft::WRL::ComPtr<IMFMediaType> float_type;
  MFCreateMediaType(&float_type);
  float_type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
  float_type->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_Float);
  float_type->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 2);
  float_type->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, target_rate);
  float_type->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 32);
  float_type->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, 8);
  float_type->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, target_rate * 8);

  hr = reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, nullptr,
                                   float_type.Get());
  if (FAILED(hr)) {
    mastering_voice->DestroyVoice();
    emit_error("MF_FORMAT_FAILED", "无法协商 Float PCM 音频解码格式");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  Microsoft::WRL::ComPtr<IMFMediaType> actual_type;
  uint32_t sample_rate = target_rate;
  uint32_t channels = 2;
  if (SUCCEEDED(reader->GetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM,
                                            &actual_type)) &&
      actual_type) {
    UINT32 actual_rate = 0;
    UINT32 actual_ch = 0;
    if (SUCCEEDED(actual_type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND,
                                         &actual_rate)) &&
        actual_rate > 0) {
      sample_rate = actual_rate;
    }
    if (SUCCEEDED(actual_type->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS,
                                         &actual_ch)) &&
        actual_ch > 0) {
      channels = actual_ch;
    }
  }

  if (channels != 2) {
    mastering_voice->DestroyVoice();
    emit_error("MF_CHANNEL_UNSUPPORTED", "音频声道协商非双声道立体声");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  // 提取音频总时长 (100ns -> ms)
  int64_t duration_ms = 0;
  PROPVARIANT dur_var;
  PropVariantInit(&dur_var);
  if (SUCCEEDED(reader->GetPresentationAttribute(
          MF_SOURCE_READER_MEDIASOURCE, MF_PD_DURATION, &dur_var))) {
    if (dur_var.vt == VT_UI8) {
      duration_ms = static_cast<int64_t>(dur_var.uhVal.QuadPart / 10000ULL);
    } else if (dur_var.vt == VT_I8) {
      duration_ms = dur_var.hVal.QuadPart / 10000LL;
    }
  }
  PropVariantClear(&dur_var);

  if (duration_ms > 0) {
    AudioEvent dur_ev;
    dur_ev.type = EventType::kDurationChanged;
    dur_ev.int_value = duration_ms;
    EnqueueEvent(std::move(dur_ev));
  }

  // 创建匹配采样率的 XAudio2 SourceVoice
  WAVEFORMATEX wfx = {};
  wfx.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
  wfx.nChannels = static_cast<WORD>(channels);
  wfx.nSamplesPerSec = sample_rate;
  wfx.wBitsPerSample = 32;
  wfx.nBlockAlign = static_cast<WORD>(channels * sizeof(float));
  wfx.nAvgBytesPerSec = sample_rate * wfx.nBlockAlign;

  XAudioVoiceCallback voice_callback(&worker_cv_);
  IXAudio2SourceVoice* source_voice = nullptr;
  hr = xaudio2->CreateSourceVoice(&source_voice, &wfx, 0,
                                  XAUDIO2_DEFAULT_FREQ_RATIO, &voice_callback);
  if (FAILED(hr) || !source_voice) {
    mastering_voice->DestroyVoice();
    emit_error("XAUDIO_VOICE_FAILED", "无法创建 XAudio2 音频源通道");
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return;
  }

  {
    std::lock_guard<std::mutex> lock(voice_mutex_);
    active_source_voice_raw_ = source_voice;
  }

  source_voice->SetVolume(static_cast<float>(volume_.load()));
  source_voice->Start(0);

  {
    AudioEvent play_ev;
    play_ev.type = EventType::kPlayingChanged;
    play_ev.bool_value = true;
    EnqueueEvent(std::move(play_ev));
  }

  std::array<std::vector<float>, kRingSlotCount> ring_buffers;
  size_t ring_index = 0;

  int64_t position_base_ms = 0;
  uint64_t samples_played_base = 0;
  bool voice_paused_state = false;
  bool end_of_stream = false;
  auto last_pos_report = std::chrono::steady_clock::now();

  while (!stop_requested_.load() && session_id == active_session_id_.load()) {
    // 1. 响应 Seek 跳转请求
    if (seek_pending_.exchange(false)) {
      const int64_t target_ms = seek_target_ms_.load();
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
        {
          std::lock_guard<std::mutex> lock(dsp_mutex_);
          ResetDspStates();
        }
        AudioEvent pos_ev;
        pos_ev.type = EventType::kPositionChanged;
        pos_ev.int_value = target_ms;
        EnqueueEvent(std::move(pos_ev));
      }

      if (!paused_.load()) {
        source_voice->Start(0);
        voice_paused_state = false;
      }
    }

    // 2. 响应暂停 / 恢复
    const bool want_pause = paused_.load();
    if (want_pause != voice_paused_state) {
      if (want_pause) {
        source_voice->Stop(0);
      } else {
        source_voice->Start(0);
      }
      voice_paused_state = want_pause;
    }

    if (want_pause) {
      std::unique_lock<std::mutex> lk(worker_mutex_);
      worker_cv_.wait_for(lk, std::chrono::milliseconds(50), [this, session_id] {
        return stop_requested_.load() || seek_pending_.load() ||
               !paused_.load() || session_id != active_session_id_.load();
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
      AudioEvent pos_ev;
      pos_ev.type = EventType::kPositionChanged;
      pos_ev.int_value = cur_pos_ms;
      EnqueueEvent(std::move(pos_ev));
    }

    // 4. 流结束判定：必须等待队列中残留帧彻底播完
    if (end_of_stream) {
      if (voice_state.BuffersQueued == 0) {
        AudioEvent done_ev;
        done_ev.type = EventType::kPlayerComplete;
        EnqueueEvent(std::move(done_ev));
        break;
      }
      std::unique_lock<std::mutex> lk(worker_mutex_);
      worker_cv_.wait_for(lk, std::chrono::milliseconds(20), [this, session_id] {
        return stop_requested_.load() || seek_pending_.load() ||
               session_id != active_session_id_.load();
      });
      continue;
    }

    // 5. 控制环形排队深度，保证 EQ 参数实时生效延迟 < 180ms
    if (voice_state.BuffersQueued >= kRingSlotCount) {
      std::unique_lock<std::mutex> lk(worker_mutex_);
      worker_cv_.wait_for(lk, std::chrono::milliseconds(15), [this, session_id] {
        return stop_requested_.load() || seek_pending_.load() ||
               paused_.load() || session_id != active_session_id_.load();
      });
      continue;
    }

    // 6. 读取并解码音频帧
    DWORD flags = 0;
    LONGLONG sample_ts = 0;
    Microsoft::WRL::ComPtr<IMFSample> sample;
    hr = reader->ReadSample(MF_SOURCE_READER_FIRST_AUDIO_STREAM, 0, nullptr,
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

    const size_t total_floats = raw_bytes / sizeof(float);
    const size_t total_frames = total_floats / channels;

    size_t frame_offset = 0;
    while (frame_offset < total_frames && !stop_requested_.load() &&
           !seek_pending_.load() && session_id == active_session_id_.load()) {
      // 等待可用环槽
      for (;;) {
        XAUDIO2_VOICE_STATE st = {};
        source_voice->GetState(&st);
        if (st.BuffersQueued < kRingSlotCount || stop_requested_.load() ||
            seek_pending_.load() || session_id != active_session_id_.load()) {
          break;
        }
        std::unique_lock<std::mutex> lk(worker_mutex_);
        worker_cv_.wait_for(lk, std::chrono::milliseconds(10));
      }

      if (stop_requested_.load() || seek_pending_.load() ||
          session_id != active_session_id_.load()) {
        break;
      }

      const size_t chunk_frames =
          (std::min)(kFramesPerChunk, total_frames - frame_offset);
      const size_t chunk_floats = chunk_frames * channels;
      auto& slot = ring_buffers[ring_index % kRingSlotCount];
      slot.resize(chunk_floats);
      std::memcpy(slot.data(),
                  reinterpret_cast<const float*>(raw_data) +
                      frame_offset * channels,
                  chunk_floats * sizeof(float));

      // 原地运行 10-Band EQ + BassBoost + 3D 环绕 + 软削波 DSP 管线
      ProcessPcmInPlace(slot.data(), chunk_frames, sample_rate);

      XAUDIO2_BUFFER xbuf = {};
      xbuf.AudioBytes = static_cast<UINT32>(chunk_floats * sizeof(float));
      xbuf.pAudioData = reinterpret_cast<const BYTE*>(slot.data());
      if (FAILED(source_voice->SubmitSourceBuffer(&xbuf))) {
        break;
      }

      ++ring_index;
      frame_offset += chunk_frames;
    }

    media_buffer->Unlock();
  }

  // 安全销毁 Voice
  {
    std::lock_guard<std::mutex> lock(voice_mutex_);
    active_source_voice_raw_ = nullptr;
  }
  source_voice->Stop(0);
  source_voice->FlushSourceBuffers();
  source_voice->DestroyVoice();
  mastering_voice->DestroyVoice();

  if (SUCCEEDED(hr_co)) {
    CoUninitialize();
  }
}
