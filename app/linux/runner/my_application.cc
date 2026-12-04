#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
#include <gst/gst.h>
#endif

#include "flutter/generated_plugin_registrant.h"

#ifndef MELLOW_APP_VERSION
#define MELLOW_APP_VERSION "1.1.4"
#endif

#ifndef MELLOW_APP_VERSION_CODE
#define MELLOW_APP_VERSION_CODE 6
#endif

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;

  GtkWindow* main_window;
  FlMethodChannel* app_installer_channel;
  FlMethodChannel* window_channel;
  FlMethodChannel* linux_audio_channel;

#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
  gboolean gst_ready;
  GstElement* playbin;
  GstElement* eq_headroom_volume;
  GstElement* equalizer;
  GstElement* panorama;
  guint position_timer_id;
  guint bus_watch_id;
  gboolean is_playing;
  gboolean dsp_enabled;
  gdouble band_gains[10];
  gdouble bass_boost;
  gdouble spatializer;
  gdouble volume;
#endif
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

namespace {

FlMethodResponse* BuildVersionResponse() {
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(map, "versionName",
                           fl_value_new_string(MELLOW_APP_VERSION));
  fl_value_set_string_take(
      map, "versionCode",
      fl_value_new_int(static_cast<int64_t>(MELLOW_APP_VERSION_CODE)));
  return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
}

void SendBooleanResponse(FlMethodCall* method_call, gboolean ok) {
  g_autoptr(FlValue) val = fl_value_new_bool(ok);
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(val));
  fl_method_call_respond(method_call, response, nullptr);
}

#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
double ClampDouble(double v, double lo, double hi) {
  if (v < lo) return lo;
  if (v > hi) return hi;
  return v;
}

bool TryExtractDouble(FlValue* val, double* out) {
  if (!val || !out) return false;
  const FlValueType t = fl_value_get_type(val);
  if (t == FL_VALUE_TYPE_FLOAT) {
    *out = fl_value_get_float(val);
    return true;
  }
  if (t == FL_VALUE_TYPE_INT) {
    *out = static_cast<double>(fl_value_get_int(val));
    return true;
  }
  return false;
}

bool TryExtractInt64(FlValue* val, gint64* out) {
  if (!val || !out) return false;
  const FlValueType t = fl_value_get_type(val);
  if (t == FL_VALUE_TYPE_INT) {
    *out = fl_value_get_int(val);
    return true;
  }
  if (t == FL_VALUE_TYPE_FLOAT) {
    *out = static_cast<gint64>(fl_value_get_float(val));
    return true;
  }
  return false;
}

void EmitAudioEventMap(MyApplication* self, const gchar* method, FlValue* args) {
  if (!self || !self->linux_audio_channel) return;
  fl_method_channel_invoke_method(self->linux_audio_channel, method, args,
                                  nullptr, nullptr, nullptr);
}

void EmitPlaybackError(MyApplication* self,
                       const gchar* code,
                       const gchar* message) {
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(map, "code", fl_value_new_string(code));
  fl_value_set_string_take(map, "message", fl_value_new_string(message));
  EmitAudioEventMap(self, "onPlaybackError", map);
}

void EmitPlayingChanged(MyApplication* self, gboolean playing) {
  self->is_playing = playing;
  g_autoptr(FlValue) map = fl_value_new_map();
  fl_value_set_string_take(map, "isPlaying", fl_value_new_bool(playing));
  EmitAudioEventMap(self, "onPlayingChanged", map);
}

void ApplyGstreamerDsp(MyApplication* self) {
  if (!self || !self->equalizer) return;
  static const gchar* kBandProps[10] = {
      "band0", "band1", "band2", "band3", "band4",
      "band5", "band6", "band7", "band8", "band9",
  };

  double effective_gains[10];
  double max_positive_db = 0.0;

  for (int i = 0; i < 10; ++i) {
    double gain = 0.0;
    if (self->dsp_enabled) {
      gain = self->band_gains[i];
      if (i == 0) gain += self->bass_boost * 6.0;
      if (i == 1) gain += self->bass_boost * 4.0;
      gain = ClampDouble(gain, -24.0, 12.0);
    }
    effective_gains[i] = gain;
    if (gain > max_positive_db) {
      max_positive_db = gain;
    }
    g_object_set(G_OBJECT(self->equalizer), kBandProps[i], gain, NULL);
  }

  // 计算相邻倍频程侧翼耦合余量并通过串联 volume 元素下压 Headroom 分贝防止削波
  double preamp = 1.0;
  if (self->dsp_enabled) {
    double coupled_peak_db = max_positive_db;
    for (int i = 0; i < 10; ++i) {
      const double cur = effective_gains[i] > 0.0 ? effective_gains[i] : 0.0;
      const double prev =
          (i > 0 && effective_gains[i - 1] > 0.0) ? effective_gains[i - 1] : 0.0;
      const double next =
          (i + 1 < 10 && effective_gains[i + 1] > 0.0) ? effective_gains[i + 1] : 0.0;
      const double local = cur + 0.25 * (prev + next);
      if (local > coupled_peak_db) {
        coupled_peak_db = local;
      }
    }
    if (coupled_peak_db > 0.0) {
      const double headroom_db = coupled_peak_db + 1.0;
      preamp = ClampDouble(pow(10.0, -headroom_db / 20.0), 0.05, 1.0);
    }
  }
  if (self->eq_headroom_volume) {
    g_object_set(G_OBJECT(self->eq_headroom_volume), "volume",
                 static_cast<gdouble>(preamp), NULL);
  }

  if (self->panorama) {
    // panorama 属性范围 -1.0..1.0，保持平衡 0.0，避免单侧声道偏移
    g_object_set(G_OBJECT(self->panorama), "panorama", 0.0, NULL);
  }
}

void TeardownGstreamerPipeline(MyApplication* self) {
  if (!self) return;
  if (self->position_timer_id > 0) {
    g_source_remove(self->position_timer_id);
    self->position_timer_id = 0;
  }
  if (self->bus_watch_id > 0) {
    g_source_remove(self->bus_watch_id);
    self->bus_watch_id = 0;
  }
  if (self->playbin) {
    gst_element_set_state(self->playbin, GST_STATE_NULL);
    g_clear_pointer(&self->playbin, gst_object_unref);
  }
  self->eq_headroom_volume = nullptr;
  self->equalizer = nullptr;
  self->panorama = nullptr;
  self->is_playing = FALSE;
}

gboolean OnGstreamerBusMessage(GstBus* /*bus*/,
                               GstMessage* msg,
                               gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self || !self->playbin) return FALSE;

  switch (GST_MESSAGE_TYPE(msg)) {
    case GST_MESSAGE_EOS:
      EmitPlayingChanged(self, FALSE);
      EmitAudioEventMap(self, "onPlayerComplete", nullptr);
      break;
    case GST_MESSAGE_ERROR: {
      GError* err = nullptr;
      gchar* debug_info = nullptr;
      gst_message_parse_error(msg, &err, &debug_info);
      EmitPlayingChanged(self, FALSE);
      EmitPlaybackError(
          self, "GST_ERROR",
          (err && err->message) ? err->message : "GStreamer 播放错误");
      if (err) g_error_free(err);
      if (debug_info) g_free(debug_info);
      break;
    }
    case GST_MESSAGE_ASYNC_DONE: {
      gint64 dur_ns = 0;
      if (gst_element_query_duration(self->playbin, GST_FORMAT_TIME, &dur_ns) &&
          dur_ns > 0) {
        g_autoptr(FlValue) map = fl_value_new_map();
        fl_value_set_string_take(
            map, "durationMs",
            fl_value_new_int(static_cast<int64_t>(dur_ns / GST_MSECOND)));
        EmitAudioEventMap(self, "onDurationChanged", map);
      }
      break;
    }
    default:
      break;
  }
  return TRUE;
}

gboolean OnPositionTimerTick(gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (!self || !self->playbin) return FALSE;
  if (!self->is_playing) return TRUE;

  gint64 pos_ns = 0;
  if (gst_element_query_position(self->playbin, GST_FORMAT_TIME, &pos_ns) &&
      pos_ns >= 0) {
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(
        map, "positionMs",
        fl_value_new_int(static_cast<int64_t>(pos_ns / GST_MSECOND)));
    EmitAudioEventMap(self, "onPositionChanged", map);
  }
  return TRUE;
}

gboolean EnsureGstreamerAvailable(MyApplication* self) {
  if (!self) return FALSE;
  if (!self->gst_ready) {
    self->gst_ready = gst_init_check(nullptr, nullptr, nullptr);
  }
  if (!self->gst_ready) return FALSE;

  GstElementFactory* playbin_factory = gst_element_factory_find("playbin");
  GstElementFactory* eq_factory =
      gst_element_factory_find("equalizer-10bands");
  const gboolean ok = (playbin_factory != nullptr) && (eq_factory != nullptr);
  if (playbin_factory) gst_object_unref(playbin_factory);
  if (eq_factory) gst_object_unref(eq_factory);
  return ok;
}

bool IsSafeHeaderFieldName(const gchar* name) {
  if (!name || name[0] == '\0') return false;
  for (const gchar* p = name; *p != '\0'; ++p) {
    const gchar c = *p;
    const bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                    (c >= '0' && c <= '9') || c == '-' || c == '_';
    if (!ok) return false;
  }
  return true;
}

void UnrefHeadersTable(gpointer data, GClosure* /*closure*/) {
  if (data) {
    g_hash_table_unref(static_cast<GHashTable*>(data));
  }
}

void OnPlaybinSourceSetup(GstElement* /*playbin*/,
                          GstElement* source,
                          gpointer user_data) {
  if (!source || !user_data) return;
  GHashTable* headers = static_cast<GHashTable*>(user_data);
  GObjectClass* klass = G_OBJECT_GET_CLASS(source);
  if (!klass) return;

  const gchar* ua = nullptr;
  GstStructure* extra = nullptr;

  GHashTableIter iter;
  gpointer k_ptr = nullptr;
  gpointer v_ptr = nullptr;
  g_hash_table_iter_init(&iter, headers);
  while (g_hash_table_iter_next(&iter, &k_ptr, &v_ptr)) {
    const gchar* key = static_cast<const gchar*>(k_ptr);
    const gchar* val = static_cast<const gchar*>(v_ptr);
    if (!key || !val || key[0] == '\0') continue;

    if (g_ascii_strcasecmp(key, "User-Agent") == 0) {
      ua = val;
      continue;
    }
    if (IsSafeHeaderFieldName(key)) {
      if (!extra) {
        extra = gst_structure_new_empty("extra-headers");
      }
      gst_structure_set(extra, key, G_TYPE_STRING, val, NULL);
    }
  }

  if (ua && g_object_class_find_property(klass, "user-agent")) {
    g_object_set(G_OBJECT(source), "user-agent", ua, NULL);
  }
  if (extra) {
    if (g_object_class_find_property(klass, "extra-headers")) {
      g_object_set(G_OBJECT(source), "extra-headers", extra, NULL);
    }
    gst_structure_free(extra);
  }
}

GHashTable* BuildMergedHeadersTable(const gchar* uri_or_path, FlValue* args) {
  GHashTable* table =
      g_hash_table_new_full(g_str_hash, g_str_equal, g_free, g_free);
  gboolean has_ua = FALSE;
  gboolean has_referer = FALSE;

  if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* headers_val = fl_value_lookup_string(args, "headers");
    if (headers_val && fl_value_get_type(headers_val) == FL_VALUE_TYPE_MAP) {
      const size_t len = fl_value_get_length(headers_val);
      for (size_t i = 0; i < len; ++i) {
        FlValue* k = fl_value_get_map_key(headers_val, i);
        FlValue* v = fl_value_get_map_value(headers_val, i);
        if (!k || !v || fl_value_get_type(k) != FL_VALUE_TYPE_STRING ||
            fl_value_get_type(v) != FL_VALUE_TYPE_STRING) {
          continue;
        }
        const gchar* raw_key = fl_value_get_string(k);
        const gchar* raw_val = fl_value_get_string(v);
        if (!raw_key || raw_key[0] == '\0' || !raw_val) continue;
        if (g_ascii_strcasecmp(raw_key, "User-Agent") == 0) has_ua = TRUE;
        if (g_ascii_strcasecmp(raw_key, "Referer") == 0) has_referer = TRUE;
        g_hash_table_replace(table, g_strdup(raw_key), g_strdup(raw_val));
      }
    }
  }

  if (!has_ua) {
    g_hash_table_replace(
        table, g_strdup("User-Agent"),
        g_strdup("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
                 "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"));
  }
  if (!has_referer && uri_or_path &&
      (strstr(uri_or_path, "music.126.net") != nullptr ||
       strstr(uri_or_path, "163.com") != nullptr)) {
    g_hash_table_replace(table, g_strdup("Referer"),
                         g_strdup("https://music.163.com/"));
  }
  return table;
}

gboolean StartGstreamerPlay(MyApplication* self,
                            const gchar* uri_or_path,
                            FlValue* args) {
  if (!EnsureGstreamerAvailable(self) || !uri_or_path || uri_or_path[0] == '\0') {
    return FALSE;
  }
  TeardownGstreamerPipeline(self);

  GstElement* playbin = gst_element_factory_make("playbin", "mellow_playbin");
  GstElement* eq =
      gst_element_factory_make("equalizer-10bands", "mellow_eq10");
  GstElement* convert = gst_element_factory_make("audioconvert", "mellow_conv");
  GstElement* resample =
      gst_element_factory_make("audioresample", "mellow_resamp");
  GstElement* eq_vol =
      gst_element_factory_make("volume", "mellow_eq_headroom");

  if (!playbin || !eq || !convert || !resample) {
    if (playbin) gst_object_unref(playbin);
    if (eq) gst_object_unref(eq);
    if (convert) gst_object_unref(convert);
    if (resample) gst_object_unref(resample);
    if (eq_vol) gst_object_unref(eq_vol);
    return FALSE;
  }

  GstElement* filter_bin = gst_bin_new("mellow_audio_filter_bin");
  gboolean linked = FALSE;
  if (eq_vol) {
    gst_bin_add_many(GST_BIN(filter_bin), convert, eq_vol, eq, resample, NULL);
    linked = gst_element_link_many(convert, eq_vol, eq, resample, NULL);
  } else {
    gst_bin_add_many(GST_BIN(filter_bin), convert, eq, resample, NULL);
    linked = gst_element_link_many(convert, eq, resample, NULL);
  }
  if (!linked) {
    gst_object_unref(filter_bin);
    gst_object_unref(playbin);
    return FALSE;
  }

  GstPad* sink_pad = gst_element_get_static_pad(convert, "sink");
  GstPad* src_pad = gst_element_get_static_pad(resample, "src");
  gst_element_add_pad(filter_bin, gst_ghost_pad_new("sink", sink_pad));
  gst_element_add_pad(filter_bin, gst_ghost_pad_new("src", src_pad));
  gst_object_unref(sink_pad);
  gst_object_unref(src_pad);

  g_autofree gchar* uri = nullptr;
  if (g_str_has_prefix(uri_or_path, "http://") ||
      g_str_has_prefix(uri_or_path, "https://") ||
      g_str_has_prefix(uri_or_path, "file://")) {
    uri = g_strdup(uri_or_path);
  } else {
    uri = g_filename_to_uri(uri_or_path, nullptr, nullptr);
  }
  if (!uri) {
    gst_object_unref(filter_bin);
    gst_object_unref(playbin);
    return FALSE;
  }

  if (g_str_has_prefix(uri, "http://") || g_str_has_prefix(uri, "https://")) {
    GHashTable* headers_table = BuildMergedHeadersTable(uri, args);
    g_signal_connect_data(playbin, "source-setup",
                          G_CALLBACK(OnPlaybinSourceSetup), headers_table,
                          UnrefHeadersTable, static_cast<GConnectFlags>(0));
  }

  g_object_set(G_OBJECT(playbin), "uri", uri, "audio-filter", filter_bin,
               "volume", self->volume, NULL);

  self->playbin = playbin;
  self->eq_headroom_volume = eq_vol;
  self->equalizer = eq;
  self->panorama = nullptr;
  ApplyGstreamerDsp(self);

  GstBus* bus = gst_element_get_bus(playbin);
  self->bus_watch_id = gst_bus_add_watch(bus, OnGstreamerBusMessage, self);
  gst_object_unref(bus);

  self->position_timer_id = g_timeout_add(200, OnPositionTimerTick, self);
  gst_element_set_state(playbin, GST_STATE_PLAYING);
  EmitPlayingChanged(self, TRUE);
  return TRUE;
}
#endif  // HAVE_GSTREAMER

void OnAppInstallerMethodCall(FlMethodChannel* /*channel*/,
                              FlMethodCall* method_call,
                              gpointer /*user_data*/) {
  const gchar* method = fl_method_call_get_name(method_call);
  if (g_strcmp0(method, "getAppVersion") == 0) {
    g_autoptr(FlMethodResponse) response = BuildVersionResponse();
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  fl_method_call_respond(method_call, response, nullptr);
}

void OnWindowMethodCall(FlMethodChannel* /*channel*/,
                        FlMethodCall* method_call,
                        gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);

  if (g_strcmp0(method, "firstFrameReady") == 0) {
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "getAppVersion") == 0) {
    g_autoptr(FlMethodResponse) response = BuildVersionResponse();
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }
  if (self && self->main_window) {
    if (g_strcmp0(method, "minimize") == 0) {
      gtk_window_iconify(self->main_window);
      SendBooleanResponse(method_call, TRUE);
      return;
    }
    if (g_strcmp0(method, "hide") == 0) {
      gtk_widget_hide(GTK_WIDGET(self->main_window));
      SendBooleanResponse(method_call, TRUE);
      return;
    }
    if (g_strcmp0(method, "show") == 0) {
      gtk_widget_show(GTK_WIDGET(self->main_window));
      gtk_window_present(self->main_window);
      SendBooleanResponse(method_call, TRUE);
      return;
    }
    if (g_strcmp0(method, "close") == 0) {
      gtk_window_close(self->main_window);
      SendBooleanResponse(method_call, TRUE);
      return;
    }
  }
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  fl_method_call_respond(method_call, response, nullptr);
}

void OnLinuxAudioMethodCall(FlMethodChannel* /*channel*/,
                            FlMethodCall* method_call,
                            gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
  if (g_strcmp0(method, "isAvailable") == 0) {
    SendBooleanResponse(method_call, EnsureGstreamerAvailable(self));
    return;
  }
  if (g_strcmp0(method, "play") == 0) {
    const gchar* url = nullptr;
    if (args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* url_val = fl_value_lookup_string(args, "url");
      if (url_val && fl_value_get_type(url_val) == FL_VALUE_TYPE_STRING) {
        url = fl_value_get_string(url_val);
      }
    }
    if (StartGstreamerPlay(self, url, args)) {
      SendBooleanResponse(method_call, TRUE);
    } else {
      g_autoptr(FlMethodResponse) err_resp = FL_METHOD_RESPONSE(
          fl_method_error_response_new("LINUX_AUDIO_PLAY_FAILED",
                                       "GStreamer 无法启动音频流", nullptr));
      fl_method_call_respond(method_call, err_resp, nullptr);
    }
    return;
  }
  if (g_strcmp0(method, "pause") == 0) {
    if (self && self->playbin) {
      gst_element_set_state(self->playbin, GST_STATE_PAUSED);
      EmitPlayingChanged(self, FALSE);
    }
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "resume") == 0) {
    if (self && self->playbin) {
      gst_element_set_state(self->playbin, GST_STATE_PLAYING);
      EmitPlayingChanged(self, TRUE);
    }
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "stop") == 0) {
    TeardownGstreamerPipeline(self);
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "seek") == 0) {
    if (self && self->playbin && args &&
        fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      gint64 pos_ms = 0;
      if (TryExtractInt64(fl_value_lookup_string(args, "positionMs"), &pos_ms)) {
        const gint64 target_ns =
            (pos_ms > 0 ? pos_ms : 0) * static_cast<gint64>(GST_MSECOND);
        gst_element_seek_simple(
            self->playbin, GST_FORMAT_TIME,
            static_cast<GstSeekFlags>(GST_SEEK_FLAG_FLUSH |
                                      GST_SEEK_FLAG_KEY_UNIT),
            target_ns);
      }
    }
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "setVolume") == 0) {
    if (self && args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      double vol = 0.85;
      if (TryExtractDouble(fl_value_lookup_string(args, "volume"), &vol)) {
        self->volume = ClampDouble(vol, 0.0, 1.0);
        if (self->playbin) {
          g_object_set(G_OBJECT(self->playbin), "volume", self->volume, NULL);
        }
      }
    }
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "applyAudioEffects") == 0) {
    if (self && args && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      FlValue* enabled_val = fl_value_lookup_string(args, "enabled");
      if (enabled_val &&
          fl_value_get_type(enabled_val) == FL_VALUE_TYPE_BOOL) {
        self->dsp_enabled = fl_value_get_bool(enabled_val);
      }
      double bass = 0.0;
      if (TryExtractDouble(fl_value_lookup_string(args, "bassBoost"), &bass)) {
        self->bass_boost = ClampDouble(bass, 0.0, 1.0);
      }
      double spatial = 0.0;
      if (TryExtractDouble(fl_value_lookup_string(args, "spatializer"),
                           &spatial)) {
        self->spatializer = ClampDouble(spatial, 0.0, 1.0);
      }
      FlValue* bands_val = fl_value_lookup_string(args, "bandGainsDb");
      if (bands_val && fl_value_get_type(bands_val) == FL_VALUE_TYPE_LIST) {
        const size_t len = fl_value_get_length(bands_val);
        for (size_t i = 0; i < 10 && i < len; ++i) {
          double gain_val = 0.0;
          if (TryExtractDouble(fl_value_get_list_value(bands_val, i),
                               &gain_val)) {
            self->band_gains[i] = ClampDouble(gain_val, -12.0, 12.0);
          }
        }
      }
      ApplyGstreamerDsp(self);
    }
    SendBooleanResponse(method_call, TRUE);
    return;
  }
  if (g_strcmp0(method, "updateNowPlaying") == 0 ||
      g_strcmp0(method, "updateLyricLine") == 0 ||
      g_strcmp0(method, "clearNowPlaying") == 0) {
    SendBooleanResponse(method_call, TRUE);
    return;
  }
#else
  (void)self;
  (void)args;
  if (g_strcmp0(method, "isAvailable") == 0) {
    SendBooleanResponse(method_call, FALSE);
    return;
  }
#endif

  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  fl_method_call_respond(method_call, response, nullptr);
}

void RegisterNativeChannels(MyApplication* self, FlView* view) {
  FlPluginRegistry* registry = FL_PLUGIN_REGISTRY(view);
  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry,
                                                  "MellowLinuxNative");
  FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

  self->app_installer_channel = fl_method_channel_new(
      messenger, "com.kline.mellow_music/app_installer",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->app_installer_channel, OnAppInstallerMethodCall, self, nullptr);

  self->window_channel = fl_method_channel_new(
      messenger, "com.kline.mellow_music/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->window_channel,
                                            OnWindowMethodCall, self, nullptr);

  self->linux_audio_channel = fl_method_channel_new(
      messenger, "com.kline.mellow_music/linux_audio", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->linux_audio_channel, OnLinuxAudioMethodCall, self, nullptr);
}

}  // namespace

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* /*self*/, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->main_window = window;

  // 统一单标题栏为中文品牌名称「润音」，彻底避免 GNOME/WM 双顶栏割裂
  gtk_window_set_title(window, "润音");
  gtk_window_set_default_size(window, 1280, 720);

  // 强制桌面主窗口最小逻辑尺寸 880x600，防止窄视口溢出
  GdkGeometry geometry;
  memset(&geometry, 0, sizeof(geometry));
  geometry.min_width = 880;
  geometry.min_height = 600;
  gtk_window_set_geometry_hints(window, nullptr, &geometry, GDK_HINT_MIN_SIZE);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  RegisterNativeChannels(self, view);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
  TeardownGstreamerPipeline(self);
#else
  (void)self;
#endif
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);

#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
  TeardownGstreamerPipeline(self);
#endif

  if (self->app_installer_channel) {
    fl_method_channel_set_method_call_handler(self->app_installer_channel,
                                              nullptr, nullptr, nullptr);
    g_clear_object(&self->app_installer_channel);
  }
  if (self->window_channel) {
    fl_method_channel_set_method_call_handler(self->window_channel, nullptr,
                                              nullptr, nullptr);
    g_clear_object(&self->window_channel);
  }
  if (self->linux_audio_channel) {
    fl_method_channel_set_method_call_handler(self->linux_audio_channel,
                                              nullptr, nullptr, nullptr);
    g_clear_object(&self->linux_audio_channel);
  }
  self->main_window = nullptr;

  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
#if defined(HAVE_GSTREAMER) && HAVE_GSTREAMER
  self->volume = 0.85;
#else
  (void)self;
#endif
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
