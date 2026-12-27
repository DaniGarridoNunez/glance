// Tests for the parts of camera_mac.m that demo mode cannot reach: AVFoundation throwing, late
// notifications, teardown and permission. A scripted AVCaptureSession stands in for the hardware, so
// nothing here opens a camera or shows a dialog. Run with scripts/test_native.sh.

#include "camera_mac.m"

static int g_failures;

#define CHECK(condition)                                                    \
    do {                                                                    \
        if (!(condition)) {                                                 \
            g_failures++;                                                   \
            fprintf(stderr, "FAIL %s:%d: %s\n", __func__, __LINE__, #condition); \
        }                                                                   \
    } while (0)

// Keeps Apple's rule: stopRunning inside an open configuration throws NSGenericException.
@interface ScriptedSession : AVCaptureSession {
@public
    int depth;
    int commits;
    int stops;
    bool running;
    bool throwOnAdd;
}
@end

@implementation ScriptedSession
- (void)beginConfiguration { depth++; }
- (void)commitConfiguration {
    depth--;
    commits++;
}
- (NSArray<AVCaptureInput *> *)inputs { return @[]; }
- (void)setSessionPreset:(AVCaptureSessionPreset)preset { (void)preset; }
- (BOOL)canAddInput:(AVCaptureInput *)input {
    (void)input;
    if (throwOnAdd) [NSException raise:NSInvalidArgumentException format:@"The input is broken."];
    return NO;
}
- (BOOL)canAddOutput:(AVCaptureOutput *)output {
    (void)output;
    return NO;
}
- (BOOL)isRunning { return running; }
- (void)startRunning { running = true; }
- (void)stopRunning {
    if (depth != 0) [NSException raise:NSGenericException format:@"stopRunning between begin and commit"];
    running = false;
    stops++;
}
@end

// A camera whose permission is whatever the test says.
@interface ScriptedCamera : GlanceCamera {
@public
    uint32_t permission;
}
@end

@implementation ScriptedCamera
- (uint32_t)readPermission { return permission; }
@end

@interface GlanceCamera (Tests)
@end

@implementation GlanceCamera (Tests)

- (void)onSessionQueue:(dispatch_block_t)work {
    dispatch_sync(_sessionQueue, work);
}

// As if `session` had been running for a while, with a picture. Returns its epoch.
- (uint64_t)runWith:(AVCaptureSession *)session {
    os_unfair_lock_lock(&_lock);
    uint64_t epoch = ++_epoch;
    _wantRunning = true;
    _state = GLANCE_CAM_SESSION_RUNNING;
    [self showLocked:[GlanceFrame frameWithWidth:4 height:4]];
    os_unfair_lock_unlock(&_lock);
    [self onSessionQueue:^{
        self->_session = session;
        [self observeSession:session epoch:epoch];
    }];
    return epoch;
}

// As if the next camera was chosen and is starting on the same session.
- (uint64_t)switchRun {
    os_unfair_lock_lock(&_lock);
    uint64_t epoch = ++_epoch;
    _state = GLANCE_CAM_SESSION_STARTING;
    os_unfair_lock_unlock(&_lock);
    return epoch;
}

- (bool)wantsRunning {
    os_unfair_lock_lock(&_lock);
    bool wants = _wantRunning;
    os_unfair_lock_unlock(&_lock);
    return wants;
}

- (bool)hasSession {
    __block bool has;
    [self onSessionQueue:^{ has = self->_session != nil; }];
    return has;
}

- (bool)hasPicture { return self.look != nil; }

@end

static void post(NSNotificationName name, AVCaptureSession *session) {
    [NSNotificationCenter.defaultCenter postNotificationName:name object:session];
}

static void test_a_throwing_configuration_is_committed(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    session->running = true;
    session->throwOnAdd = true;
    uint64_t epoch = [camera runWith:session];
    [camera onSessionQueue:^{
        bool threw = false;
        @try {
            (void)[camera useInput:(id)NSNull.null ofDevice:(id)NSNull.null epoch:epoch];
        } @catch (NSException *exception) {
            threw = [exception.name isEqualToString:NSInvalidArgumentException];
        }
        CHECK(threw);
        CHECK(session->depth == 0 && session->commits == 1);
        [camera discardSession];
        CHECK(session->stops == 1 && !session->running);
    }];
    CHECK(!camera.hasSession);
    [camera teardown];
}

static void test_a_refused_input_is_committed_and_explained(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    uint64_t epoch = [camera runWith:session];
    [camera onSessionQueue:^{
        CHECK([camera useInput:(id)NSNull.null ofDevice:(id)NSNull.null epoch:epoch] != nil);
        CHECK(session->depth == 0 && session->commits == 1);
    }];
    [camera teardown];
}

static void test_late_news_of_the_last_camera_is_ignored(void) {
    NSArray<NSNotificationName> *names = @[
        AVCaptureSessionRuntimeErrorNotification, AVCaptureSessionWasInterruptedNotification, AVCaptureSessionInterruptionEndedNotification,
    ];
    for (NSNotificationName name in names) {
        GlanceCamera *camera = [[GlanceCamera alloc] init];
        ScriptedSession *session = [[ScriptedSession alloc] init];
        (void)[camera runWith:session];
        uint64_t next = [camera switchRun];
        // The new run is already asked for, but its observers are not in place yet.
        post(name, session);
        [camera onSessionQueue:^{}];
        CHECK(camera.state == GLANCE_CAM_SESSION_STARTING && camera.wantsRunning);
        CHECK([camera isCurrent:next]);
        CHECK(!session->running);
        [camera teardown];
    }
}

static void test_news_queued_before_a_switch_is_ignored(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    (void)[camera runWith:session];
    __block uint64_t next = 0;
    [camera onSessionQueue:^{
        // The error waits behind this block, and the switch comes first.
        post(AVCaptureSessionRuntimeErrorNotification, session);
        next = [camera switchRun];
    }];
    [camera onSessionQueue:^{}];
    CHECK(camera.state == GLANCE_CAM_SESSION_STARTING && camera.wantsRunning && [camera isCurrent:next]);
    [camera teardown];
}

static void test_news_of_a_replaced_session_is_ignored(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *old = [[ScriptedSession alloc] init];
    uint64_t epoch = [camera runWith:old];
    [camera heardFrom:[[ScriptedSession alloc] init] epoch:epoch then:^(GlanceCamera *heard) {
        (void)heard;
        CHECK(false);
    }];
    [camera onSessionQueue:^{}];
    [camera teardown];
}

static void test_news_of_this_camera_counts(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    uint64_t epoch = [camera runWith:session];
    post(AVCaptureSessionWasInterruptedNotification, session);
    [camera onSessionQueue:^{}];
    CHECK(camera.state == GLANCE_CAM_SESSION_STARTING);
    post(AVCaptureSessionInterruptionEndedNotification, session);
    [camera onSessionQueue:^{}];
    CHECK(session->running);
    post(AVCaptureSessionRuntimeErrorNotification, session);
    [camera onSessionQueue:^{}];
    CHECK(camera.state == GLANCE_CAM_SESSION_ERROR && ![camera isCurrent:epoch]);
    CHECK(!camera.hasPicture);
    // The failure queued the teardown.
    CHECK(!camera.hasSession && session->stops == 1);
    [camera teardown];
}

static void test_a_stale_epoch_cannot_be_captured(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    uint64_t epoch = [camera runWith:[[ScriptedSession alloc] init]];
    GlanceFrame *picture = nil;
    int32_t result = 1;
    CHECK([camera capturePNGOfEpoch:epoch aspect:0 picture:&picture result:&result] != nil && result == GLANCE_CAM_OK);
    (void)[camera switchRun];
    CHECK([camera capturePNGOfEpoch:epoch aspect:0 picture:&picture result:&result] == nil && result == GLANCE_CAM_ERR_STALE);
    [camera teardown];
}

static void test_turning_the_demo_on_stops_the_hardware(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    session->running = true;
    (void)[camera runWith:session];
    [camera setDemo:true];
    CHECK(!camera.hasSession);
    CHECK(session->stops == 1 && !session->running);
    [camera teardown];
}

static void come_back(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:NSApplicationDidBecomeActiveNotification object:nil];
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
}

static void test_coming_back_from_settings_reports_a_new_answer(void) {
    ScriptedCamera *camera = [[ScriptedCamera alloc] init];
    camera->permission = GLANCE_CAM_PERMISSION_DENIED;
    CHECK(camera.permissionStatus == GLANCE_CAM_PERMISSION_DENIED);
    (void)camera.drainWake;
    come_back();
    CHECK(camera.drainWake == 0);
    camera->permission = GLANCE_CAM_PERMISSION_AUTHORIZED;
    come_back();
    CHECK(camera.drainWake == GLANCE_CAM_EVENT_PERMISSION);
    come_back();
    CHECK(camera.drainWake == 0);
    [camera teardown];
}

int main(void) {
    @autoreleasepool {
        test_a_throwing_configuration_is_committed();
        test_a_refused_input_is_committed_and_explained();
        test_late_news_of_the_last_camera_is_ignored();
        test_news_queued_before_a_switch_is_ignored();
        test_news_of_a_replaced_session_is_ignored();
        test_news_of_this_camera_counts();
        test_a_stale_epoch_cannot_be_captured();
        test_turning_the_demo_on_stops_the_hardware();
        test_coming_back_from_settings_reports_a_new_answer();
    }
    if (g_failures == 0) puts("ok: 9 native tests");
    return g_failures == 0 ? 0 : 1;
}
