#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AStationRtcEngine AStationRtcEngine;

struct AStationRtcConfig {
    const char* app_id;
    const char* token;
    const char* channel;
    uint32_t uid;
    uint32_t area_code;
    int enable_audio;
    int enable_video;
    int custom_audio;
    // The other side is an AI's voice: the SDK's echo cancellation and latency for that.
    int ai_voice;
};

typedef struct {
    void (*on_audio_frame)(const int16_t* data, int samples, int channels, int sample_rate, void* ctx);
    void (*on_join_success)(const char* channel, uint32_t uid, void* ctx);
    void (*on_leave)(void* ctx);
    void (*on_error)(int code, const char* msg, void* ctx);
    void (*on_user_joined)(uint32_t uid, void* ctx);
    void (*on_user_left)(uint32_t uid, void* ctx);
    void (*on_token_expiring)(void* ctx);
    // `data` is gone once this returns.
    void (*on_stream_message)(uint32_t uid, int stream_id, const char* data, size_t length, void* ctx);
    // Of the others, everybody who speaks now, a few times a second. Only after astation_rtc_report_speaking.
    void (*on_speaking)(const uint32_t* uids, int count, void* ctx);
    // This user's picture has come on (1), or has gone (0).
    void (*on_user_picture)(uint32_t uid, int is_on, void* ctx);
} AStationRtcCallbacks;

AStationRtcEngine* astation_rtc_create(struct AStationRtcConfig config, AStationRtcCallbacks cb, void* ctx);
void astation_rtc_destroy(AStationRtcEngine* engine);
int astation_rtc_join(AStationRtcEngine* engine);
int astation_rtc_leave(AStationRtcEngine* engine);
// Before joining: this engine subscribes to nobody by itself. Then and later: it hears only these.
int astation_rtc_hear_only(AStationRtcEngine* engine, const uint32_t* uids, int count);
int astation_rtc_report_speaking(AStationRtcEngine* engine);
// The same as hear_only, for pictures.
int astation_rtc_see_only(AStationRtcEngine* engine, const uint32_t* uids, int count);
// On the main thread. `view` is an NSView*, or null for no picture. A user who leaves the channel loses it.
int astation_rtc_show_user(AStationRtcEngine* engine, uint32_t uid, void* view);
int astation_rtc_mute_mic(AStationRtcEngine* engine, int mute);
int astation_rtc_push_microphone_audio(AStationRtcEngine* engine, const int16_t* samples, int count);
int astation_rtc_set_noise_reduction(AStationRtcEngine* engine, int mode);
int astation_rtc_stop_screen_share(AStationRtcEngine* engine);
// ScreenCaptureKit supplies native-resolution NV12 CVPixelBuffers and 48 kHz stereo PCM.
int astation_rtc_start_external_screen_share(AStationRtcEngine* engine,
                                             int width, int height, int fps,
                                             int capture_audio);
int astation_rtc_push_screen_video(AStationRtcEngine* engine, void* pixel_buffer,
                                    int width, int height, int64_t timestamp_ms);
int astation_rtc_push_screen_audio(AStationRtcEngine* engine, const int16_t* data,
                                    int samples_per_channel, int64_t timestamp_ms);
int64_t astation_rtc_monotonic_time_ms(AStationRtcEngine* engine);
int astation_rtc_set_token(AStationRtcEngine* engine, const char* token);
int astation_rtc_renew_token(AStationRtcEngine* engine, const char* token);
int astation_rtc_set_channel(AStationRtcEngine* engine, const char* channel, uint32_t uid);
int astation_rtc_configure_encryption(AStationRtcEngine* engine,
                                      int enabled,
                                      int mode,
                                      const char* key,
                                      const uint8_t* salt,
                                      int salt_len);

#ifdef __cplusplus
}
#endif
