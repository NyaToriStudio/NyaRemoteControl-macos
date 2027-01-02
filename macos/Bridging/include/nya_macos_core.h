#ifndef NYA_MACOS_CORE_H
#define NYA_MACOS_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Opaque handle to the macOS application launcher / config controller.
typedef struct NyaAppHandle NyaAppHandle;

/// Opaque handle to one active remote control session.
typedef struct NyaSessionHandle NyaSessionHandle;

/// Opaque handle to the 48 kHz stereo adaptive audio jitter buffer.
typedef struct NyaAudioJitterHandle NyaAudioJitterHandle;

/// Video frame metadata filled by `nya_session_next_video`.
typedef struct NyaVideoFrameMeta {
    uint32_t length;
    uint32_t flags;
    uint64_t frame_id;
    uint64_t capture_ts_us;
    uint32_t width;
    uint32_t height;
    uint32_t codec;   // 1 = H264, 2 = HEVC, 3 = AV1
    uint32_t slot;    // display slot index (0 = primary)
    uint32_t chroma;  // 0 = 4:2:0, 1 = 4:4:4
    bool hdr;
} NyaVideoFrameMeta;

/// Free a UTF-8 C string returned by any `nya_*` function.
void nya_string_free(char *ptr);

// ---------------------------------------------------------------------------
// App / Launcher (bridges common/web JSON IPC)
// ---------------------------------------------------------------------------

/// Returns true when an unattended `nya-updater` job is actively replacing the app bundle.
bool nya_is_update_in_progress(void);

/// Create the application state manager backed by `data_dir`.
NyaAppHandle *nya_app_create(const char *data_dir, const char *decode_summary);

/// Destroy the application state manager.
void nya_app_free(NyaAppHandle *app);

/// Execute a `common/web` RPC call (`cmd` + JSON `args_json`).
/// Returns a newly allocated JSON string: `{"ok":true,"data":...}` or `{"ok":false,"error":"..."}`.
/// Caller must free with `nya_string_free`.
char *nya_app_call_json(NyaAppHandle *app, const char *cmd, const char *args_json);

/// Poll the next asynchronous launcher event (`state`, `notice`, `open_url`, `quit_for_update`)
/// as JSON, blocking up to `timeout_ms`. Returns NULL on timeout. Caller must free with `nya_string_free`.
char *nya_app_poll_event(NyaAppHandle *app, int32_t timeout_ms);

/// Parse a `nyaremote://pair?...` invite link from arbitrary text.
/// Returns JSON `{"name","addresses","fingerprint","link"}` or NULL if none found.
char *nya_parse_invite(const char *text);

// ---------------------------------------------------------------------------
// Session (one remote connection, supports multiple display slots)
// ---------------------------------------------------------------------------

/// Start a remote session with `data_dir` and JSON `config_json`.
/// On failure returns NULL and writes an error message into `err_out` (free with `nya_string_free`).
NyaSessionHandle *nya_session_start(
    const char *data_dir,
    const char *config_json,
    char **err_out
);

/// Request graceful disconnect (non-blocking).
void nya_session_stop(NyaSessionHandle *session);

/// Stop and free the session handle.
void nya_session_free(NyaSessionHandle *session);

/// Poll the next session event as JSON, blocking up to `timeout_ms`.
/// Returns NULL on timeout or closed session. Caller must free with `nya_string_free`.
char *nya_session_poll_event(NyaSessionHandle *session, int32_t timeout_ms);

/// Submit a pairing code or accept/reject a fingerprint prompt.
void nya_session_submit_pairing_code(NyaSessionHandle *session, const char *code);
void nya_session_accept_fingerprint(NyaSessionHandle *session, bool accept);

/// Pull the next encoded video frame across any active display slot into `buf` (size `buf_cap`).
/// Returns:
///   > 0 : payload length copied into `buf` (`meta_out` filled)
///     0 : timeout
///    -1 : session closed
///    -2 : `buf_cap` too small (`meta_out->length` holds required size; frame is kept)
int32_t nya_session_next_video(
    NyaSessionHandle *session,
    uint8_t *buf,
    size_t buf_cap,
    NyaVideoFrameMeta *meta_out,
    int32_t timeout_ms
);

/// Pull the next raw audio packet (`u8 type | u32 seq | u64 ts_us | Opus payload`) into `buf`.
/// Returns > 0 length, 0 on timeout, -1 on closed.
int32_t nya_session_next_audio(
    NyaSessionHandle *session,
    uint8_t *buf,
    size_t buf_cap,
    int32_t timeout_ms
);

/// Push an Opus-encoded microphone packet to the host.
void nya_session_send_mic_opus(
    NyaSessionHandle *session,
    const uint8_t *opus_data,
    size_t opus_len,
    uint64_t ts_us
);

// ---------------------------------------------------------------------------
// Adaptive Audio Jitter Buffer (48 kHz stereo planar float32)
// ---------------------------------------------------------------------------

NyaAudioJitterHandle *nya_audio_jitter_create(void);
void nya_audio_jitter_free(NyaAudioJitterHandle *jb);
void nya_audio_jitter_reset(NyaAudioJitterHandle *jb);

bool nya_audio_jitter_push_planar(
    NyaAudioJitterHandle *jb,
    uint32_t seq,
    uint64_t sender_ts_us,
    const float *left,
    const float *right,
    uint32_t frames
);

uint32_t nya_audio_jitter_pull_planar(
    NyaAudioJitterHandle *jb,
    uint32_t max_frames,
    uint32_t device_queued,
    float *out_left,
    float *out_right
);

// ---------------------------------------------------------------------------
// Input
// ---------------------------------------------------------------------------

void nya_session_send_mouse_abs(NyaSessionHandle *session, uint32_t x, uint32_t y, uint32_t slot);
void nya_session_send_mouse_rel(NyaSessionHandle *session, int32_t dx, int32_t dy);
void nya_session_send_mouse_button(NyaSessionHandle *session, uint32_t button, bool down);
void nya_session_send_wheel(NyaSessionHandle *session, int32_t dx, int32_t dy);
void nya_session_send_key(NyaSessionHandle *session, uint32_t scancode, bool extended, bool down);
void nya_session_send_text(NyaSessionHandle *session, const char *utf8_text);
void nya_session_send_release_all(NyaSessionHandle *session);
void nya_session_send_sas(NyaSessionHandle *session);
void nya_session_send_gamepad(
    NyaSessionHandle *session,
    uint32_t index,
    bool connected,
    uint32_t buttons,
    uint32_t left_trigger,
    uint32_t right_trigger,
    int32_t lx,
    int32_t ly,
    int32_t rx,
    int32_t ry
);

// ---------------------------------------------------------------------------
// Stream, Clipboard & Files
// ---------------------------------------------------------------------------

void nya_session_request_keyframe(NyaSessionHandle *session, uint32_t slot);
void nya_session_switch_display(NyaSessionHandle *session, uint32_t slot, uint32_t display_id);
void nya_session_stop_stream(NyaSessionHandle *session, uint32_t slot);
void nya_session_set_mode(NyaSessionHandle *session, const char *mode);
void nya_session_set_display_setup(
    NyaSessionHandle *session,
    uint32_t vd_count,
    bool physical_off,
    bool block_input,
    uint32_t vd_width,
    uint32_t vd_height,
    uint32_t scale_percent
);
void nya_session_set_bitrate_policy(NyaSessionHandle *session, const char *policy);
void nya_session_set_transport(NyaSessionHandle *session, const char *transport);
void nya_session_set_route(NyaSessionHandle *session, const char *route_mode, const char *preferred_relay);
void nya_session_send_client_stats(
    NyaSessionHandle *session,
    float decode_ms_p50,
    float render_ms_p50,
    uint32_t frames_dropped,
    uint32_t fps
);
void nya_session_set_clipboard_text(NyaSessionHandle *session, const char *utf8_text);
void nya_session_set_clipboard_text_bytes(NyaSessionHandle *session, const uint8_t *utf8_data, size_t utf8_len);
void nya_session_set_clipboard_image_dib(NyaSessionHandle *session, const uint8_t *dib_data, size_t dib_len);
void nya_session_offer_clipboard_files(NyaSessionHandle *session, const char *paths_json);
void nya_session_send_files(NyaSessionHandle *session, const char *paths_json);
void nya_session_request_clipboard_files(NyaSessionHandle *session, uint64_t transfer_id, bool for_paste);
bool nya_session_fetch_clipboard_offer(NyaSessionHandle *session, uint64_t transfer_id, uint32_t timeout_ms);
void nya_session_cancel_transfer(NyaSessionHandle *session, uint64_t transfer_id);
void nya_session_take_control(NyaSessionHandle *session, bool kick);
void nya_session_update_shared_folders(NyaSessionHandle *session, const char *folders_json);

#ifdef __cplusplus
}
#endif

#endif /* NYA_MACOS_CORE_H */
