#ifndef RUNNER_MELLOW_WIN_AUDIO_ENGINE_H_
#define RUNNER_MELLOW_WIN_AUDIO_ENGINE_H_

#include <windows.h>

#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// Windows 原生系统级音频解码与实时声学 DSP 引擎
// 基于 Windows SDK 自带 Media Foundation (WinHTTP/SourceResolver + IMFSourceReader) + XAudio2：
// - 支持本地音频及带自定义 HTTP 请求头的在线流媒体直接解码为 32-bit 浮点 PCM
// - 自动适配单声道复制立体声及 5.1/7.1 多声道安全下混，彻底消除 MF_FORMAT_FAILED
// - 实时处理 10 频段 Direct Form II Transposed RBJ Biquad 参量均衡 + 低音搁架 +
//   M/S 等功率归一化 3D 环绕 + 0.88 线性阈值软限幅 + Denormal 防护（纯原子无锁参数读取）
// - 全部线程生命周期与连接超时均后台异步管理，绝对不阻塞 UI 主线程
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

  struct AtomicDspParams {
    std::atomic<uint64_t> version{1};
    std::atomic<bool> enabled{false};
    std::array<std::atomic<double>, 10> gains_db{};
    std::atomic<double> bass_boost{0.0};
    std::atomic<double> spatializer{0.0};
  };

  struct XAudioRuntimeHolder {
    HMODULE dll = nullptr;
    bool mf_started = false;
    ~XAudioRuntimeHolder();
  };

  struct SharedState {
    HWND notify_hwnd = nullptr;
    UINT notify_message = 0;

    std::atomic<uint64_t> active_session_id{0};
    std::atomic<bool> shutdown_requested{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> seek_pending{false};
    std::atomic<int64_t> seek_target_ms{0};
    std::atomic<double> volume{0.85};

    std::mutex worker_mutex;
    std::condition_variable worker_cv;

    std::mutex voice_mutex;
    void* active_source_voice_raw = nullptr;
    uint64_t active_voice_session_id = 0;

    AtomicDspParams dsp_params;

    std::mutex event_mutex;
    std::deque<AudioEvent> event_queue;

    void EnqueueEvent(AudioEvent event);
  };

  explicit MellowWinAudioEngine(HWND notify_hwnd, UINT notify_message);
  ~MellowWinAudioEngine();

  MellowWinAudioEngine(const MellowWinAudioEngine&) = delete;
  MellowWinAudioEngine& operator=(const MellowWinAudioEngine&) = delete;

  // 查询是否成功初始化 Media Foundation 与 XAudio2
  bool IsAvailable();

  // 播放控制（支持透传自定义防盗链 HTTP Headers，零 UI 线程阻塞）
  bool Play(const std::string& url,
            const std::map<std::string, std::string>& headers = {});
  void Pause();
  void Resume();
  void Stop();
  void Seek(int64_t position_ms);
  void SetVolume(double volume);

  // 实时声学音效配置（原子无锁发布）
  void ApplyAudioEffects(bool enabled,
                         const std::vector<double>& band_gains_db,
                         double bass_boost,
                         double spatializer);

  // 由主线程在收到 notify_message 时拉取并清空所有待派发事件
  std::vector<AudioEvent> DrainEvents();

  // 异步通知后台工作线程退出并释放宿主句柄（禁止阻塞 UI 主线程）
  void Shutdown();

 private:
  bool EnsureInitialized();
  void CancelActiveSessionAsync();

  std::mutex init_mutex_;
  bool init_attempted_ = false;
  bool available_ = false;
  std::shared_ptr<XAudioRuntimeHolder> runtime_;
  std::shared_ptr<SharedState> shared_;
};

#endif  // RUNNER_MELLOW_WIN_AUDIO_ENGINE_H_
