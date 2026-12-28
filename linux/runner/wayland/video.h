#pragma once
#include <pipewire/pipewire.h>
#include <spa/param/video/format-utils.h>
#include <libyuv/convert.h>
#include <unistd.h>
#include <atomic>
#include <chrono>
#include <vector>
#include "desktop.h"

// PipeWire owns the frame callback thread. No frames or pixel buffers cross
// Flutter's platform channel, and there is no queue of pending conversions.
class PortalVideo {
 public:
  ~PortalVideo() { stop(); }
  void pace(int hz) { rate_ = std::max(1, std::min(hz, 60)); }
  bool healthy() const {
    return stream_ && !failed_ && (received_ || now() - opened_ < 10000000);
  }
  bool open(int fd, uint32_t node, PushFrame push) {
    if (fd < 0) return false;
    stop();
    static const bool init = []() {
      pw_init(nullptr, nullptr);
      return true;
    }();
    (void)init;
    push_ = push;
    opened_ = now();
    failed_ = false;
    received_ = false;
    rate_ = 60;
    loop_ = pw_thread_loop_new("hs-capture", nullptr);
    if (loop_)
      context_ = pw_context_new(pw_thread_loop_get_loop(loop_), nullptr, 0);
    if (!context_) {
      ::close(fd);
      return false;
    }
    core_ = pw_context_connect_fd(context_, fd, nullptr, 0);
    if (!core_) return false;
    stream_ = pw_stream_new(
        core_, "Hermes Screens",
        pw_properties_new(PW_KEY_MEDIA_TYPE, "Video", PW_KEY_MEDIA_CATEGORY,
                          "Capture", PW_KEY_MEDIA_ROLE, "Screen", nullptr));
    if (!stream_) return false;
    events_.version = PW_VERSION_STREAM_EVENTS;
    events_.state_changed = [](void* data, pw_stream_state,
                               pw_stream_state state, const char*) {
      if (state == PW_STREAM_STATE_ERROR ||
          state == PW_STREAM_STATE_UNCONNECTED)
        static_cast<PortalVideo*>(data)->failed_ = true;
    };
    events_.param_changed = [](void* data, uint32_t id, const spa_pod* param) {
      if (id != SPA_PARAM_Format || !param) return;
      auto* self = static_cast<PortalVideo*>(data);
      if (spa_format_video_raw_parse(param, &self->info_) < 0)
        self->failed_ = true;
    };
    events_.process = [](void* data) {
      static_cast<PortalVideo*>(data)->process();
    };
    pw_stream_add_listener(stream_, &listener_, &events_, this);
    uint8_t bytes[1024];
    spa_pod_builder b = SPA_POD_BUILDER_INIT(bytes, sizeof(bytes));
    const spa_rectangle preferred{1920, 1080}, minSize{1, 1},
        maxSize{8192, 8192};
    const spa_fraction maxRate{60, 1}, minRate{0, 1};
    const spa_pod* format = static_cast<spa_pod*>(spa_pod_builder_add_object(
        &b, SPA_TYPE_OBJECT_Format, SPA_PARAM_EnumFormat, SPA_FORMAT_mediaType,
        SPA_POD_Id(SPA_MEDIA_TYPE_video), SPA_FORMAT_mediaSubtype,
        SPA_POD_Id(SPA_MEDIA_SUBTYPE_raw), SPA_FORMAT_VIDEO_format,
        SPA_POD_CHOICE_ENUM_Id(5, SPA_VIDEO_FORMAT_BGRx, SPA_VIDEO_FORMAT_BGRx,
                               SPA_VIDEO_FORMAT_BGRA, SPA_VIDEO_FORMAT_RGBx,
                               SPA_VIDEO_FORMAT_RGBA),
        SPA_FORMAT_VIDEO_size,
        SPA_POD_CHOICE_RANGE_Rectangle(&preferred, &minSize, &maxSize),
        SPA_FORMAT_VIDEO_framerate,
        SPA_POD_CHOICE_RANGE_Fraction(&maxRate, &minRate, &maxRate)));
    if (!format || pw_stream_connect(
                       stream_, PW_DIRECTION_INPUT, node,
                       static_cast<pw_stream_flags>(PW_STREAM_FLAG_AUTOCONNECT |
                                                    PW_STREAM_FLAG_MAP_BUFFERS),
                       &format, 1) < 0)
      return false;
    timer_ = pw_loop_add_timer(
        pw_thread_loop_get_loop(loop_),
        [](void* data, uint64_t) { static_cast<PortalVideo*>(data)->tick(); },
        this);
    if (!timer_) return false;
    running_ = pw_thread_loop_start(loop_) == 0;
    return running_;
  }
  void stop() {
    if (running_) pw_thread_loop_stop(loop_);
    running_ = false;
    if (timer_) pw_loop_destroy_source(pw_thread_loop_get_loop(loop_), timer_);
    timer_ = nullptr;
    if (pending_) pw_stream_queue_buffer(stream_, pending_);
    pending_ = nullptr;
    if (stream_) {
      spa_hook_remove(&listener_);
      pw_stream_destroy(stream_);
    }
    if (core_) pw_core_disconnect(core_);
    if (context_) pw_context_destroy(context_);
    if (loop_) pw_thread_loop_destroy(loop_);
    stream_ = nullptr;
    core_ = nullptr;
    context_ = nullptr;
    loop_ = nullptr;
    next_ = 0;
    info_ = {};
    std::vector<uint8_t>().swap(pixels_);
  }

 private:
  static int64_t now() {
    return std::chrono::duration_cast<std::chrono::microseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
  }
  void later(int64_t micros) {
    timespec delay{micros / 1000000, (micros % 1000000) * 1000};
    pw_loop_update_timer(pw_thread_loop_get_loop(loop_), timer_, &delay,
                         nullptr, false);
  }
  void process() {
    while (auto* next = pw_stream_dequeue_buffer(stream_)) {
      if (!next->buffer || !next->buffer->n_datas ||
          !next->buffer->datas[0].chunk ||
          !next->buffer->datas[0].chunk->size) {
        pw_stream_queue_buffer(stream_, next);
        continue;
      }
      if (pending_) pw_stream_queue_buffer(stream_, pending_);
      pending_ = next;
    }
    if (pending_) tick();
  }
  void tick() {
    if (failed_) return;
    const auto t = now();
    if (pending_) {
      // Hold at most one frame until its deadline. This also delivers the
      // final change when the compositor stops producing frames at idle.
      if (t + 1000 < next_ && rate_ <= previous_) {
        later(next_ - t);
        return;
      }
      if (convert(pending_->buffer->datas[0])) {
        received_ = true;
        previous_ = rate_.load();
        const int interval = 1000000 / previous_;
        next_ =
            (t - next_ >= interval || next_ > t + 1000 ? t : next_) + interval;
      }
      pw_stream_queue_buffer(stream_, pending_);
      pending_ = nullptr;
    } else if (received_ && !pixels_.empty()) {
      // A static first frame can precede ICE connectivity or a keyframe
      // request.
      push_(last_width_, last_height_, pixels_.data());
    }
    if (received_) later(t - opened_ < 3000000 && rate_ > 1 ? 250000 : 1000000);
  }
  bool convert(const spa_data& d) {
    const int w = info_.size.width, h = info_.size.height;
    if (!d.data || w <= 0 || h <= 0 || w > 8192 || h > 8192 || w * h > 33554432)
      return false;
    const auto& c = *d.chunk;
    const int stride = c.stride ? c.stride : w * 4;
    if (stride < w * 4 || c.offset >= d.maxsize ||
        uint64_t(h - 1) * stride + 4 * w >
            std::min(c.size, d.maxsize - c.offset))
      return false;
    const auto* src = static_cast<const uint8_t*>(d.data) + c.offset;
    const int half = (w + 1) / 2, plane = half * ((h + 1) / 2);
    pixels_.resize(w * h + 2 * plane);
    auto* y = pixels_.data();
    auto* u = y + w * h;
    auto* v = u + plane;
    const auto fn = info_.format == SPA_VIDEO_FORMAT_BGRx ||
                            info_.format == SPA_VIDEO_FORMAT_BGRA
                        ? libyuv::ARGBToI420
                        : libyuv::ABGRToI420;
    if (fn(src, stride, y, w, u, half, v, half, w, h) != 0) return false;
    last_width_ = w;
    last_height_ = h;
    push_(w, h, y);
    return true;
  }
  int last_width_ = 0, last_height_ = 0;
  pw_buffer* pending_ = nullptr;
  spa_source* timer_ = nullptr;
  pw_thread_loop* loop_ = nullptr;
  pw_context* context_ = nullptr;
  pw_core* core_ = nullptr;
  pw_stream* stream_ = nullptr;
  pw_stream_events events_{};
  spa_hook listener_{};
  spa_video_info_raw info_{};
  PushFrame push_ = nullptr;
  bool running_ = false;
  std::atomic<bool> failed_{false}, received_{false};
  std::atomic<int> rate_{60};
  int previous_ = 60;
  int64_t next_ = 0, opened_ = 0;
  std::vector<uint8_t> pixels_;
};
