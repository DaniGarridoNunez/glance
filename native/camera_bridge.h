// Glance camera bridge: the frozen C ABI between src/camera_sys.blood and native/camera_mac.m.
//
// FROZEN. Changing a signature or a constant here means changing src/camera_sys.blood in the same
// commit. The Blood side sees slices as (pointer, size_t) and `mut` scalars as pointers.
//
// Threading: every function may be called from any thread; the implementation locks internally and
// never calls back into Blood. The app calls everything from the main thread.
//
// Handles: `cam` is an opaque non-zero id from glance_cam_create. With an unknown or destroyed
// handle, functions returning a result code give GLANCE_CAM_ERR_INVALID and zero their out values,
// wake_fd gives -1, and the rest return 0/false or do nothing.
//
// Strings are UTF-8 without a NUL. String getters return the full byte length and write only when
// `out_len` is at least that length, so call once with a zero-length buffer to size it.
//
// Hardware and privacy: only start, request_permission, permission_status, refresh_devices and
// select_device_by_id may touch AVCaptureDevice, and none of them may in demo mode. Tests, --demo and
// --headless-render call glance_cam_set_demo_mode(cam, true) straight after create.

#ifndef GLANCE_CAMERA_BRIDGE_H
#define GLANCE_CAMERA_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Result codes. Zero is success; every failure is negative.
#define GLANCE_CAM_OK                      0
#define GLANCE_CAM_ERR_INVALID           (-1) // Bad handle or argument.
#define GLANCE_CAM_ERR_NO_FRAME          (-2) // No frame has arrived yet.
#define GLANCE_CAM_ERR_BUFFER_TOO_SMALL  (-3) // The out dimensions hold the required size.
#define GLANCE_CAM_ERR_PERMISSION        (-4) // Not authorized.
#define GLANCE_CAM_ERR_NO_DEVICE         (-5) // No camera, or none with that id.
#define GLANCE_CAM_ERR_NO_USAGE_TEXT     (-6) // NSCameraUsageDescription is missing; see request_permission.
#define GLANCE_CAM_ERR_FAILED            (-7) // The system refused; see glance_cam_last_error.
#define GLANCE_CAM_ERR_UNSUPPORTED       (-8) // Not implemented by this build.
#define GLANCE_CAM_ERR_STALE             (-9) // The camera changed since the frame asked for.

// glance_cam_permission_status. Values match AVAuthorizationStatus.
#define GLANCE_CAM_PERMISSION_NOT_DETERMINED 0u
#define GLANCE_CAM_PERMISSION_RESTRICTED     1u
#define GLANCE_CAM_PERMISSION_DENIED         2u
#define GLANCE_CAM_PERMISSION_AUTHORIZED     3u

// glance_cam_session_state.
#define GLANCE_CAM_SESSION_IDLE         0u // Never started, or stopped.
#define GLANCE_CAM_SESSION_STARTING     1u // Started, or interrupted by another app; no frame yet.
#define GLANCE_CAM_SESSION_RUNNING      2u // Frames are arriving.
#define GLANCE_CAM_SESSION_NO_CAMERA    3u // There is no camera to use.
#define GLANCE_CAM_SESSION_DISCONNECTED 4u // The active camera was unplugged.
#define GLANCE_CAM_SESSION_ERROR        5u // See glance_cam_last_error.

// glance_cam_drain_wake event bits.
#define GLANCE_CAM_EVENT_FRAME      (1u << 0) // frame_generation moved.
#define GLANCE_CAM_EVENT_PERMISSION (1u << 1) // permission_status may have changed.
#define GLANCE_CAM_EVENT_DEVICES    (1u << 2) // The device list or the selected camera changed.
#define GLANCE_CAM_EVENT_SESSION    (1u << 3) // session_state changed.

// The selected camera's index in glance_cam_copy_devices when it is not in the list.
#define GLANCE_CAM_NO_DEVICE 0xFFFFFFFFu

#define GLANCE_CAM_ZOOM_MIN       1.0f
#define GLANCE_CAM_ZOOM_MAX       2.5f
#define GLANCE_CAM_THUMB_EDGE_MIN 16u
#define GLANCE_CAM_THUMB_EDGE_MAX 2048u
#define GLANCE_CAM_DEMO_EDGE_MIN  16u
#define GLANCE_CAM_DEMO_EDGE_MAX  4096u

#ifdef __cplusplus
extern "C" {
#endif

// ---- Lifecycle ----

// Creates a bridge and its wake pipe. Touches no hardware and shows no dialog. Returns 0 on failure.
// Defaults: mirrored, zoom 1.0, not frozen, not demo, SESSION_IDLE.
uint64_t glance_cam_create(void);
// Stops capture, waits for in-flight callbacks, closes the pipe and frees everything, including
// capture_png tokens that were never freed. Safe on 0 and on a handle already destroyed.
void glance_cam_destroy(uint64_t cam);

// ---- Capture control ----

// Starts capture on the selected camera, or the system default. Returns promptly; the session
// starts on a background queue and reports through EVENT_SESSION. Idempotent while running.
// Never prompts: returns ERR_PERMISSION unless authorized. In demo mode it moves straight to
// SESSION_RUNNING, and frames then come only from render_demo_frame.
int32_t glance_cam_start(uint64_t cam);
// Stops capture and turns the camera light off. The last frame stays readable, but it can no longer
// be captured. Idempotent.
void glance_cam_stop(uint64_t cam);
// True in SESSION_STARTING and SESSION_RUNNING.
bool glance_cam_is_running(uint64_t cam);
uint32_t glance_cam_session_state(uint64_t cam);
// Text for the last ERR_FAILED or SESSION_ERROR; length 0 when there is none.
size_t glance_cam_last_error(uint64_t cam, uint8_t *out, size_t out_len);

// ---- Wake pipe ----

// The non-blocking, close-on-exec read end, or -1. The bridge owns it: watch it with
// ui.Window.watch_fd and never read or close it.
int32_t glance_cam_wake_fd(uint64_t cam);
// Empties the pipe and returns the EVENT_* bits since the last call, 0 if none. At most one byte is
// ever pending however many frames arrive, so a slow reader cannot fill the pipe.
uint32_t glance_cam_drain_wake(uint64_t cam);

// ---- Permission ----

// A PERMISSION_* value. Never prompts. In demo mode always AUTHORIZED, without asking the system.
uint32_t glance_cam_permission_status(uint64_t cam);
// Shows the system prompt when the status is NOT_DETERMINED and reports through EVENT_PERMISSION.
// Otherwise returns OK and does nothing. While the camera is not allowed, coming back to the app
// also raises EVENT_PERMISSION if the answer changed in System Settings meanwhile. macOS kills a process that asks without an
// NSCameraUsageDescription, so this checks the main bundle first and returns ERR_NO_USAGE_TEXT.
int32_t glance_cam_request_permission(uint64_t cam);
// Opens System Settings at Privacy & Security > Camera. (ui.desktop.open_url refuses that scheme.)
bool glance_cam_open_privacy_settings(void);

// ---- Cameras ----

// Copies the cached list and the selected camera, all read at one moment: an id can never come with the
// name of another camera. Returns the full length and writes only when `out_len` holds it all, so size it
// with a zero-length buffer; the list can grow between calls, so check the length again.
//
//   u32 count, u32 index of the selected camera or GLANCE_CAM_NO_DEVICE, then for each camera
//   u32 length, the stable unique id (AVCaptureDevice.uniqueID), u32 length, the name
//
// Numbers are little-endian and unaligned, texts UTF-8. In demo mode there are two fixed cameras, ids
// "demo-0" and "demo-1". 0 for an unknown handle.
size_t glance_cam_copy_devices(uint64_t cam, uint8_t *out, size_t out_len);
// Selects a camera by its unique id, switching without a stop/start if running. Clears a freeze.
// ERR_NO_DEVICE when no camera in the list has that id. Changing the camera drops the stored frame
// and starts a new epoch: a running session is SESSION_STARTING until the new camera delivers.
int32_t glance_cam_select_device_by_id(uint64_t cam, const uint8_t *id, size_t id_len);
// Re-reads the camera list and returns its length. Keeps the active camera by id.
uint32_t glance_cam_refresh_devices(uint64_t cam);

// ---- Picture controls ----
//
// The bridge stores raw frames. Mirror and zoom are applied on the way out, identically to live and
// frozen frames, by copy_frame_bgra and capture_png alike, so the saved photo matches the screen.
// capture_png also crops to the shape of the window.
// Each setter bumps frame_generation and raises EVENT_FRAME when it changes the output.

// true: natural mirror. false: True View, as others see you.
void glance_cam_set_mirrored(uint64_t cam, bool mirrored);
// Centre crop. Clamped to ZOOM_MIN..ZOOM_MAX; NaN is ignored. Returns the zoom in effect.
float glance_cam_set_zoom(uint64_t cam, float zoom);
// true holds the latest raw frame while capture carries on; false returns to live. Freezing with no
// frame yet returns ERR_NO_FRAME.
int32_t glance_cam_set_frozen(uint64_t cam, bool frozen);

// ---- Frames ----
//
// An epoch is one unbroken run of one camera. Starting, stopping, switching, losing a camera, failing and
// being interrupted by another app each begin a new one, so a frame's epoch says which run it came from.
// An interruption also drops the stored frame and ends a freeze.

// Starts at 0 (no frame) and increases whenever copy_frame_bgra would give a different picture.
uint64_t glance_cam_frame_generation(uint64_t cam);
// The size copy_frame_bgra would write now. Zoom crops without resampling, so each side is the raw
// side / zoom, rounded down to even and at least 2.
int32_t glance_cam_frame_dims(uint64_t cam, uint32_t *out_w, uint32_t *out_h);
// Copies the current picture, mirrored and zoomed, as top-down sRGB BGRA8 with alpha 255.
// `stride` is bytes per row; 0 means tight (width * 4), which ui.Window.upload_external needs.
// Requires dst_len >= stride * (h - 1) + w * 4 and a stride that is a multiple of 4 and >= w * 4.
// Writes the size, generation and epoch actually copied; on ERR_BUFFER_TOO_SMALL writes the size needed
// and leaves dst alone. The size can change between calls, so trust these outputs, not frame_dims.
int32_t glance_cam_copy_frame_bgra(uint64_t cam, uint8_t *dst, size_t dst_len, uint32_t stride,
                                   uint32_t *out_w, uint32_t *out_h, uint64_t *out_generation,
                                   uint64_t *out_epoch);

// ---- Photos ----

// Encodes the current picture as an sRGB PNG: what copy_frame_bgra gives, cropped around its centre
// to `aspect` (width / height), or whole when `aspect` is 0, negative or not finite. Sides stay even.
// `epoch` is the one copy_frame_bgra gave for the picture on screen; ERR_STALE when the camera has
// changed or was interrupted since, or a real camera is not SESSION_RUNNING. On OK writes a non-zero
// token owning the bytes, their length and the pixel size. Read them with copy_bytes, then call
// free_bytes once. On failure writes zeros. Encoding blocks the caller for a noticeable part of a
// frame, so start the flash first.
int32_t glance_cam_capture_png(uint64_t cam, uint64_t epoch, float aspect, uint64_t *out_token,
                               uint64_t *out_len, uint32_t *out_w, uint32_t *out_h);
// Copies the token's bytes; returns the count, or 0 for an unknown token or a short buffer.
size_t glance_cam_copy_bytes(uint64_t token, uint8_t *dst, size_t dst_len);
// Frees a token. Ignores 0 and tokens already freed.
void glance_cam_free_bytes(uint64_t token);
// A scaled copy of the most recent capture_png picture as tight, top-down, opaque RGBA8 for
// ui.Window.upload_image. The longer side is at most max_edge (clamped to THUMB_EDGE_MIN..MAX), the
// aspect is kept and it never scales up. max_edge * max_edge * 4 bytes is always enough.
// Before the first capture it scales the current picture; ERR_NO_FRAME when there is none either.
int32_t glance_cam_copy_thumb_rgba(uint64_t cam, uint32_t max_edge, uint8_t *dst, size_t dst_len,
                                   uint32_t *out_w, uint32_t *out_h);
// Local wall-clock time as "YYYY-MM-DD-HHMMSS", safe in a file name. (std.time is UTC only.)
size_t glance_cam_local_timestamp(uint8_t *out, size_t out_len);

// ---- Files ----

// Gives the file at `from` the name `to` in one step, on the same disk and without ever replacing
// anything. Paths are UTF-8. Returns 0, or a positive errno and changes nothing: EEXIST when `to` is
// taken, ENOTSUP when the disk has no such step.
int32_t glance_cam_publish_exclusive(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len);
// Moves the file at the UTF-8 `path` to the Trash, where Finder can put it back. Returns 0, or a
// positive errno: ENOENT when there is no such file.
int32_t glance_cam_trash_file(const uint8_t *path, size_t path_len);

// ---- Gallery ----
//
// These read files and need no camera. Paths are UTF-8.

// Lists the pictures directly inside the folder `dir`, newest first by modification time, then by name
// from last to first. Counts regular files named .png, .jpg, .jpeg, .heic or .webp in any case; leaves
// out hidden files, symbolic links, files whose header does not read as a picture, and files that iCloud
// keeps only online, which would have to be downloaded. Reads headers only and never decodes a picture.
// However many there are, `out_total` gets the number of them all, and `out` those from place `offset`
// on, at most `limit`. Headers of the folder listed last are remembered, so that the next pages are quick.
// Returns the full length and writes only when `out_len` holds it all; the folder can change between
// calls, so check the length, the total and the revision again. 0 when there are no pictures from `offset`
// on; the total is 0 too when there are none at all, or `dir` is missing, unreadable or not valid.
//
// `out_folder_rev` gets the revision of the whole list, whichever part of it was asked for: a hash of the
// name and revision of every picture, in order. Two pages with the same one are of the same list. It is
// 0 only when there are no pictures.
//
//   u32 count, then for each picture u64 size in bytes, u64 file revision, u32 width, u32 height (as shown,
//   after its EXIF orientation), u32 length, the path, u32 length, the file name, u32 length, the
//   modification time in local time as "YYYY-MM-DD-HHMMSS"
//
// The file revision is never 0. It is a hash of the disk, inode, size, modification time and status change
// time, so it changes when another file takes the name and when the file is written to, even if its size and
// modification time are put back.
//
// Numbers are little-endian and unaligned, texts UTF-8.
size_t glance_cam_scan_folder(const uint8_t *dir, size_t dir_len, uint32_t offset, uint32_t limit,
                              uint32_t *out_total, uint64_t *out_folder_rev, uint8_t *out, size_t out_len);
// Decodes a picture file, turned upright, as tight, top-down sRGB RGBA8 with straight alpha for
// ui.Window.upload_image. Sized as copy_thumb_rgba is: the longer side at most max_edge (clamped to
// THUMB_EDGE_MIN..MAX), never scaled up, and max_edge * max_edge * 4 bytes always enough.
// ERR_BUFFER_TOO_SMALL writes the size needed without decoding. ERR_INVALID for a path that can't be one,
// ERR_FAILED for a file that is missing or not a picture; both write zeros.
int32_t glance_cam_load_image_rgba(const uint8_t *path, size_t path_len, uint32_t max_edge, uint8_t *dst,
                                   size_t dst_len, uint32_t *out_w, uint32_t *out_h);
// Encodes a picture file, turned upright, as an sRGB PNG in full size. On OK writes a non-zero token and
// the length: read it with copy_bytes, then call free_bytes once. No camera owns the token, so destroy
// does not free it. Fails as load_image_rgba does, and also for sides over 16384.
int32_t glance_cam_load_image_png(const uint8_t *path, size_t path_len, uint64_t *out_token, uint64_t *out_len);

// ---- Sound ----

// Fire and forget. Muting is the app's job: it does not call these when muted. Silent in demo mode.
void glance_cam_play_shutter_sound(uint64_t cam);
void glance_cam_play_tick_sound(uint64_t cam);

// ---- Demo mode ----

// Replaces the hardware with synthetic frames. Set it before start; changing it stops capture and
// drops the stored frame.
void glance_cam_set_demo_mode(uint64_t cam, bool enabled);
// Draws one w x h synthetic frame into the raw frame store and raises EVENT_FRAME. A pure function
// of (w, h, t_ns), so headless renders are reproducible, and visibly asymmetric left to right, so
// mirroring shows. Sides must be even and within DEMO_EDGE_MIN..MAX. ERR_INVALID outside demo mode.
int32_t glance_cam_render_demo_frame(uint64_t cam, uint32_t w, uint32_t h, uint64_t t_ns);

#ifdef __cplusplus
}
#endif

#endif
