// C ABI over WebRTC's audio processing module, for vfm-audio's echo canceller (ADR-0046).
// SPDX-License-Identifier: MIT

#include <cstdint>

#include <modules/audio_processing/include/audio_processing.h>

namespace {

struct Aec3 {
  webrtc::scoped_refptr<webrtc::AudioProcessing> apm;
  webrtc::StreamConfig render;
  webrtc::StreamConfig capture;
};

}  // namespace

extern "C" {

// Echo cancellation and its high-pass filter only: the game applies its own noise
// suppression and microphone gain.
void* vfm_aec3_new(int rate, int render_channels, int capture_channels) {
  auto apm = webrtc::AudioProcessingBuilder().Create();
  if (!apm) {
    return nullptr;
  }
  webrtc::AudioProcessing::Config config;
  config.echo_canceller.enabled = true;
  config.echo_canceller.mobile_mode = false;
  config.high_pass_filter.enabled = true;
  apm->ApplyConfig(config);
  return new Aec3{apm, webrtc::StreamConfig(rate, render_channels),
                  webrtc::StreamConfig(rate, capture_channels)};
}

void vfm_aec3_free(void* aec) { delete static_cast<Aec3*>(aec); }

// One 10 ms frame of interleaved PCM on its way to the speaker.
int vfm_aec3_render(void* aec, const int16_t* frame) {
  auto* a = static_cast<Aec3*>(aec);
  int16_t unused[480 * 8];
  if (a->render.num_samples() > sizeof unused / sizeof unused[0]) {
    return -1;
  }
  return a->apm->ProcessReverseStream(frame, a->render, a->render, unused);
}

// One 10 ms frame of interleaved microphone PCM, cancelled in place. `delay_ms` is a hint
// for the time between a frame's render call and its echo's capture.
int vfm_aec3_capture(void* aec, int16_t* frame, int delay_ms) {
  auto* a = static_cast<Aec3*>(aec);
  a->apm->set_stream_delay_ms(delay_ms);
  return a->apm->ProcessStream(frame, a->capture, a->capture, frame);
}

}  // extern "C"
