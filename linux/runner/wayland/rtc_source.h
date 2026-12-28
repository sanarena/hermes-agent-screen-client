#pragma once
#include <mutex>
#include "rtc_video_source.h"
#include "desktop.h"

namespace hs {
using Source = libwebrtc::scoped_refptr<libwebrtc::RTCVideoSource>;
static std::mutex lock;
static Source current;
static void attach(Source source) {
  std::lock_guard<std::mutex> guard(lock);
  current = source;
}
}  // namespace hs

// A null buffer detaches the only viewer after its capture thread has stopped.
extern "C" void hs_portal_frame(int width, int height, const uint8_t* pixels) {
  if (!pixels) {
    hs::attach(nullptr);
    return;
  }
  hs::Source source;
  {
    std::lock_guard<std::mutex> guard(hs::lock);
    source = hs::current;
  }
  if (!source.get()) return;
  const int chroma = (width + 1) / 2;
  const auto* u = pixels + width * height;
  const auto* v = u + chroma * ((height + 1) / 2);
  auto frame = libwebrtc::RTCVideoFrame::Create(width, height, pixels, width, u,
                                                chroma, v, chroma);
  if (frame.get()) source->OnCapturedFrame(frame);
}
