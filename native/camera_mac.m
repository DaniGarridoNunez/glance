// Placeholder for the Glance camera bridge: it satisfies the linker and does nothing.
// Wave 2A replaces this whole file; camera_bridge.h is the contract.

#import <Foundation/Foundation.h>

#include "camera_bridge.h"

static const uint64_t kStubHandle = 1u;

static int32_t stub_result(uint64_t cam) {
    return cam == kStubHandle ? GLANCE_CAM_ERR_UNSUPPORTED : GLANCE_CAM_ERR_INVALID;
}

uint64_t glance_cam_create(void) { return kStubHandle; }
void glance_cam_destroy(uint64_t cam) { (void)cam; }

int32_t glance_cam_start(uint64_t cam) { return stub_result(cam); }
void glance_cam_stop(uint64_t cam) { (void)cam; }
bool glance_cam_is_running(uint64_t cam) { (void)cam; return false; }
uint32_t glance_cam_session_state(uint64_t cam) { (void)cam; return GLANCE_CAM_SESSION_IDLE; }
size_t glance_cam_last_error(uint64_t cam, uint8_t *out, size_t out_len) {
    (void)cam; (void)out; (void)out_len;
    return 0;
}

int32_t glance_cam_wake_fd(uint64_t cam) { (void)cam; return -1; }
uint32_t glance_cam_drain_wake(uint64_t cam) { (void)cam; return 0; }

uint32_t glance_cam_permission_status(uint64_t cam) { (void)cam; return GLANCE_CAM_PERMISSION_NOT_DETERMINED; }
int32_t glance_cam_request_permission(uint64_t cam) { return stub_result(cam); }
bool glance_cam_open_privacy_settings(void) { return false; }

uint32_t glance_cam_device_count(uint64_t cam) { (void)cam; return 0; }
size_t glance_cam_device_id(uint64_t cam, uint32_t index, uint8_t *out, size_t out_len) {
    (void)cam; (void)index; (void)out; (void)out_len;
    return 0;
}
size_t glance_cam_device_name(uint64_t cam, uint32_t index, uint8_t *out, size_t out_len) {
    (void)cam; (void)index; (void)out; (void)out_len;
    return 0;
}
int32_t glance_cam_active_device_index(uint64_t cam) { (void)cam; return -1; }
int32_t glance_cam_select_device(uint64_t cam, uint32_t index) { (void)index; return stub_result(cam); }
uint32_t glance_cam_refresh_devices(uint64_t cam) { (void)cam; return 0; }

void glance_cam_set_mirrored(uint64_t cam, bool mirrored) { (void)cam; (void)mirrored; }
float glance_cam_set_zoom(uint64_t cam, float zoom) {
    (void)cam;
    if (!(zoom > GLANCE_CAM_ZOOM_MIN)) return GLANCE_CAM_ZOOM_MIN;
    return zoom < GLANCE_CAM_ZOOM_MAX ? zoom : GLANCE_CAM_ZOOM_MAX;
}
int32_t glance_cam_set_frozen(uint64_t cam, bool frozen) { (void)frozen; return stub_result(cam); }

uint64_t glance_cam_frame_generation(uint64_t cam) { (void)cam; return 0; }
int32_t glance_cam_frame_dims(uint64_t cam, uint32_t *out_w, uint32_t *out_h) {
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    return stub_result(cam);
}
int32_t glance_cam_copy_frame_bgra(uint64_t cam, uint8_t *dst, size_t dst_len, uint32_t stride,
                                   uint32_t *out_w, uint32_t *out_h, uint64_t *out_generation) {
    (void)dst; (void)dst_len; (void)stride;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    if (out_generation) *out_generation = 0;
    return stub_result(cam);
}

int32_t glance_cam_capture_png(uint64_t cam, uint64_t *out_token, uint64_t *out_len,
                               uint32_t *out_w, uint32_t *out_h) {
    if (out_token) *out_token = 0;
    if (out_len) *out_len = 0;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    return stub_result(cam);
}
size_t glance_cam_copy_bytes(uint64_t token, uint8_t *dst, size_t dst_len) {
    (void)token; (void)dst; (void)dst_len;
    return 0;
}
void glance_cam_free_bytes(uint64_t token) { (void)token; }
int32_t glance_cam_copy_thumb_rgba(uint64_t cam, uint32_t max_edge, uint8_t *dst, size_t dst_len,
                                   uint32_t *out_w, uint32_t *out_h) {
    (void)max_edge; (void)dst; (void)dst_len;
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
    return stub_result(cam);
}
size_t glance_cam_local_timestamp(uint8_t *out, size_t out_len) { (void)out; (void)out_len; return 0; }

void glance_cam_play_shutter_sound(uint64_t cam) { (void)cam; }
void glance_cam_play_tick_sound(uint64_t cam) { (void)cam; }

void glance_cam_set_demo_mode(uint64_t cam, bool enabled) { (void)cam; (void)enabled; }
int32_t glance_cam_render_demo_frame(uint64_t cam, uint32_t w, uint32_t h, uint64_t t_ns) {
    (void)w; (void)h; (void)t_ns;
    return stub_result(cam);
}
