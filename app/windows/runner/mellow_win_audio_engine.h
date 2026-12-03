#ifndef RUNNER_MELLOW_WIN_AUDIO_ENGINE_H_
#define RUNNER_MELLOW_WIN_AUDIO_ENGINE_H_

#include <windows.h>

#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

// Windows 原生系统级音频解码与实时声学 DSP 引擎
// 基于 Windows SDK 自带 Media Foundation (IMFSourceReader) + XAudio2：
// - 支持本地音频及 HTTP/HTTPS 在线流媒体直接解码为 32-bit 浮点 PCM
// - 实时处理 10 频段 RBJ Biquad 参量均衡 + 低音搁架 (BassBoost) + M/S 3D 环绕 + 软限幅
// - 零第三方库依赖、零体积膨胀；通过 PostMessageW 投递事件回主线程 MethodChannel
class MellowWinAudioEngine {
 public:
  enum class EventType {
    kPositionChanged,
    kDurationChanged,
    kPlayingChanged,
    kPlayerComplete,
    kPlaybackError,
  };

  struct AudioEvent {
    EventType type = EventType::kPositionChanged;
    int64_t int_value = 0;
    bool bool_value = false;
    std::string code;
    std::string message;
  };

  explicit MellowWinAudioEngine(HWND notify_hwnd, UINT notify_message);
  ~MellowWinAudioEngine();

  MellowWinAudioEngine(const MellowWinAudioEngine&) = delete;
  MellowWinAudioEngine& operator=(const MellowWinAudioEngine&) = delete;

  // 查询是否成功初始化 Media Foundation 与 XAudio2
  bool IsAvailable();

  // 播放控制
  bool Play(const std::string& url);
  void Pause();
  void Resume();
  void Stop();
  void Seek(int64_t position_ms);
  void SetVolume(double volume);

  // 实时声学音效配置 (< 45ms 即时生效)
  void ApplyAudioEffects(bool enabled,
                         const std::vector<double>& band_gains_db,
                         double bass_boost,
                         double spatializer);

  // 由主线程在收到 notify_message 时拉取并清空所有待派发事件
  std::vector<AudioEvent> DrainEvents();

  // 彻底释放引擎与工作线程
  void Shutdown();

 private:
  struct BiquadCoeffs {
    double b0 = 1.0;
    double b1 = 0.0;
    double b2 = 0.0;
    double a1 = 0.0;
    double a2 = 0.0;
    bool active = false;
  };

  struct BiquadChannelState {
    double x1 = 0.0;
    double x2 = 0.0;
    double y1 = 0.0;
    double y2 = 0.0;
  };

  struct DspSettings {
    bool enabled = false;
    std::array<double, 10> gains_db = {};
    double bass_boost = 0.0;
    double spatializer = 0.0;
  };

  bool EnsureInitialized();
  void StopWorkerThread();
  void PlaybackWorker(std::string url, uint64_t session_id);
  void EnqueueEvent(AudioEvent event);

  void RebuildDspFilters(uint32_t sample_rate);
  void ResetDspStates();
  void ProcessPcmInPlace(float* interleaved_stereo,
                         size_t frame_count,
                         uint32_t sample_rate);

  HWND notify_hwnd_ = nullptr;
  UINT notify_message_ = 0;

  std::mutex init_mutex_;
  bool init_attempted_ = false;
  bool available_ = false;
  bool mf_started_ = false;
  HMODULE xaudio_dll_ = nullptr;

  // 工作线程与会话同步
  std::thread worker_thread_;
  std::mutex worker_mutex_;
  std::condition_variable worker_cv_;
  std::atomic<uint64_t> active_session_id_{0};
  std::atomic<bool> stop_requested_{false};
  std::atomic<bool> paused_{false};
  std::atomic<bool> seek_pending_{false};
  std::atomic<int64_t> seek_target_ms_{0};
  std::atomic<double> volume_{0.85};

  // 运行期当前声卡 Voice 音量（供主线程即时调节）
  std::mutex voice_mutex_;
  void* active_source_voice_raw_ = nullptr;

  // 实时 DSP 参数与滤波器状态
  std::mutex dsp_mutex_;
  DspSettings dsp_settings_;
  bool dsp_dirty_ = true;
  uint32_t dsp_sample_rate_ = 0;
  std::array<BiquadCoeffs, 10> eq_coeffs_;
  BiquadCoeffs bass_coeffs_;
  std::array<std::array<BiquadChannelState, 2>, 10> eq_states_;
  std::array<BiquadChannelState, 2> bass_states_;
  double preamp_gain_ = 1.0;

  // 待上报至 UI 线程的事件队列
  std::mutex event_mutex_;
  std::deque<AudioEvent> event_queue_;
};

#endif  // RUNNER_MELLOW_WIN_AUDIO_ENGINE_H_
