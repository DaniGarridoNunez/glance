// Tests for the parts of camera_mac.m that demo mode cannot reach: AVFoundation throwing, late
// notifications, teardown and permission. A scripted AVCaptureSession stands in for the hardware, so
// nothing here opens a camera or shows a dialog. Run with scripts/test_native.sh.

#include <stdatomic.h>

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

// Keeps _sessionQueue busy until the semaphore is signalled.
- (dispatch_semaphore_t)blockSessionQueue {
    dispatch_semaphore_t gate = dispatch_semaphore_create(0);
    dispatch_async(_sessionQueue, ^{ dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER); });
    return gate;
}

- (void)onCaptureQueue:(dispatch_block_t)work {
    dispatch_sync(_captureQueue, work);
}

// As if `session` had been running for a while, with a picture. Returns its epoch.
- (uint64_t)runWith:(AVCaptureSession *)session {
    os_unfair_lock_lock(&_lock);
    uint64_t epoch = [self newEpochLocked];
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
    uint64_t epoch = [self newEpochLocked];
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

- (bool)isFrozen {
    os_unfair_lock_lock(&_lock);
    bool frozen = _frozen;
    os_unfair_lock_unlock(&_lock);
    return frozen;
}

// The epoch the app sees.
- (uint64_t)feedEpoch {
    os_unfair_lock_lock(&_lock);
    uint64_t epoch = _feedEpoch;
    os_unfair_lock_unlock(&_lock);
    return epoch;
}

// As if a frame arrived for the run `epoch`.
- (void)deliverForEpoch:(uint64_t)epoch {
    CVPixelBufferRef pixels = NULL;
    CHECK(CVPixelBufferCreate(NULL, 4, 4, kCVPixelFormatType_32BGRA, NULL, &pixels) == kCVReturnSuccess);
    CVPixelBufferLockBaseAddress(pixels, 0);
    memset(CVPixelBufferGetBaseAddress(pixels), 90, CVPixelBufferGetBytesPerRow(pixels) * 4);
    CVPixelBufferUnlockBaseAddress(pixels, 0);
    [self onCaptureQueue:^{ [self receivePixels:pixels epoch:epoch]; }];
    CVPixelBufferRelease(pixels);
}

- (void)becomeDevices:(NSArray<GlanceDevice *> *)devices active:(NSString *)uid {
    os_unfair_lock_lock(&_lock);
    _devices = devices;
    _activeID = uid;
    os_unfair_lock_unlock(&_lock);
}

@end

static int32_t capture(GlanceCamera *camera, uint64_t epoch) {
    GlanceFrame *picture = nil;
    int32_t result = 1;
    NSData *png = [camera capturePNGOfEpoch:epoch aspect:0 picture:&picture result:&result];
    CHECK((png != nil) == (result == GLANCE_CAM_OK));
    return result;
}

static void interrupt(GlanceCamera *camera, AVCaptureSession *session) {
    [NSNotificationCenter.defaultCenter postNotificationName:AVCaptureSessionWasInterruptedNotification object:session];
    [camera onSessionQueue:^{}];
}

// `news` is what says so.
static void end_interruption(GlanceCamera *camera, AVCaptureSession *session, NSNotificationName news) {
    [NSNotificationCenter.defaultCenter postNotificationName:news object:session];
    [camera onSessionQueue:^{}];
    [camera onCaptureQueue:^{}];
}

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
    CHECK(capture(camera, epoch) == GLANCE_CAM_OK);
    (void)[camera switchRun];
    CHECK(capture(camera, epoch) == GLANCE_CAM_ERR_STALE);
    [camera teardown];
}

static void test_a_stopped_camera_cannot_be_captured(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    uint64_t epoch = [camera runWith:[[ScriptedSession alloc] init]];
    [camera stop];
    CHECK(camera.hasPicture);
    CHECK(capture(camera, epoch) == GLANCE_CAM_ERR_STALE);
    CHECK(capture(camera, camera.feedEpoch) == GLANCE_CAM_ERR_STALE);
    [camera teardown];
}

static void test_an_interrupted_camera_cannot_be_captured(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    session->running = true;
    uint64_t run = [camera runWith:session];
    uint64_t before = camera.feedEpoch;
    CHECK(capture(camera, before) == GLANCE_CAM_OK);

    interrupt(camera, session);
    CHECK(camera.state == GLANCE_CAM_SESSION_STARTING && !camera.hasPicture);
    CHECK(camera.feedEpoch > before);
    CHECK(capture(camera, before) != GLANCE_CAM_OK);
    CHECK(capture(camera, camera.feedEpoch) != GLANCE_CAM_OK);

    // A frame that was already on its way is from before, and says nothing about the camera.
    [camera deliverForEpoch:run];
    CHECK(camera.state == GLANCE_CAM_SESSION_STARTING && !camera.hasPicture);
    CHECK(capture(camera, before) != GLANCE_CAM_OK);
    [camera teardown];
}

static void test_an_interruption_drops_a_frozen_picture(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    session->running = true;
    (void)[camera runWith:session];
    uint64_t before = camera.feedEpoch;
    CHECK([camera setFrozen:true] == GLANCE_CAM_OK);
    CHECK(capture(camera, before) == GLANCE_CAM_OK);

    interrupt(camera, session);
    CHECK(!camera.isFrozen && !camera.hasPicture);
    CHECK(capture(camera, before) != GLANCE_CAM_OK);

    // Neither mirroring nor zooming brings it back.
    uint64_t generation = camera.generation;
    (void)camera.drainWake;
    [camera setMirrored:false];
    CHECK([camera setZoom:2] == 2);
    CHECK(camera.generation == generation && camera.drainWake == 0 && !camera.hasPicture);
    CHECK(capture(camera, before) != GLANCE_CAM_OK && capture(camera, camera.feedEpoch) != GLANCE_CAM_OK);
    CHECK([camera setFrozen:true] == GLANCE_CAM_ERR_NO_FRAME);
    [camera teardown];
}

static void test_a_fresh_frame_after_an_interruption_can_be_captured(void) {
    // However the system says that the camera is back.
    for (NSNotificationName news in @[ AVCaptureSessionInterruptionEndedNotification, AVCaptureSessionDidStartRunningNotification ]) {
        GlanceCamera *camera = [[GlanceCamera alloc] init];
        ScriptedSession *session = [[ScriptedSession alloc] init];
        uint64_t run = [camera runWith:session];
        uint64_t before = camera.feedEpoch;
        CHECK([camera setFrozen:true] == GLANCE_CAM_OK);
        interrupt(camera, session);
        end_interruption(camera, session, news);
        CHECK(session->running);

        // Back, but without a picture of its own yet.
        CHECK(camera.state == GLANCE_CAM_SESSION_STARTING);
        CHECK(capture(camera, camera.feedEpoch) != GLANCE_CAM_OK);

        [camera deliverForEpoch:run];
        CHECK(camera.state == GLANCE_CAM_SESSION_RUNNING && camera.hasPicture && !camera.isFrozen);
        CHECK(camera.look->epoch > before);
        CHECK(capture(camera, camera.look->epoch) == GLANCE_CAM_OK);
        // What was asked for before the interruption stays refused.
        CHECK(capture(camera, before) == GLANCE_CAM_ERR_STALE);
        [camera teardown];
    }
}

static void test_an_interruption_counts_before_the_session_queue_hears_of_it(void) {
    for (int frozen = 0; frozen < 2; frozen++) {
        GlanceCamera *camera = [[GlanceCamera alloc] init];
        ScriptedSession *session = [[ScriptedSession alloc] init];
        session->running = true;
        uint64_t run = [camera runWith:session];
        uint64_t before = camera.feedEpoch;
        CHECK([camera setFrozen:frozen] == GLANCE_CAM_OK);
        CHECK(capture(camera, before) == GLANCE_CAM_OK);
        (void)camera.drainWake;

        dispatch_semaphore_t gate = [camera blockSessionQueue];
        post(AVCaptureSessionWasInterruptedNotification, session);
        CHECK(capture(camera, before) != GLANCE_CAM_OK);
        CHECK(capture(camera, camera.feedEpoch) != GLANCE_CAM_OK);
        CHECK(camera.state == GLANCE_CAM_SESSION_STARTING && !camera.hasPicture && !camera.isFrozen);
        CHECK(camera.feedEpoch > before);
        CHECK(camera.drainWake == GLANCE_CAM_EVENT_SESSION);
        // Nor does a frame that was on its way bring it back.
        [camera deliverForEpoch:run];
        CHECK(!camera.hasPicture);
        dispatch_semaphore_signal(gate);

        end_interruption(camera, session, AVCaptureSessionInterruptionEndedNotification);
        CHECK(capture(camera, camera.feedEpoch) != GLANCE_CAM_OK);
        [camera deliverForEpoch:run];
        CHECK(camera.state == GLANCE_CAM_SESSION_RUNNING);
        CHECK(capture(camera, camera.look->epoch) == GLANCE_CAM_OK);
        CHECK(capture(camera, before) == GLANCE_CAM_ERR_STALE);
        [camera teardown];
    }
}

static void test_an_old_resume_does_not_undo_a_newer_interruption(void) {
    for (NSNotificationName news in @[ AVCaptureSessionInterruptionEndedNotification, AVCaptureSessionDidStartRunningNotification ]) {
        GlanceCamera *camera = [[GlanceCamera alloc] init];
        ScriptedSession *session = [[ScriptedSession alloc] init];
        uint64_t run = [camera runWith:session];

        // All three arrive before the session queue gets to any.
        dispatch_semaphore_t gate = [camera blockSessionQueue];
        post(AVCaptureSessionWasInterruptedNotification, session);
        post(news, session);
        post(AVCaptureSessionWasInterruptedNotification, session);
        dispatch_semaphore_signal(gate);
        [camera onSessionQueue:^{}];
        [camera onCaptureQueue:^{}];
        CHECK(!session->running);
        [camera deliverForEpoch:run];
        CHECK(camera.state == GLANCE_CAM_SESSION_STARTING && !camera.hasPicture);
        CHECK(capture(camera, camera.feedEpoch) != GLANCE_CAM_OK);

        // The end of the newer one does count.
        end_interruption(camera, session, news);
        CHECK(session->running);
        [camera deliverForEpoch:run];
        CHECK(camera.state == GLANCE_CAM_SESSION_RUNNING && capture(camera, camera.look->epoch) == GLANCE_CAM_OK);
        [camera teardown];
    }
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

static void test_the_hardware_stops_however_fast_the_demo_changes(void) {
    // Two to five changes in a row, so ending both on the demo and on the hardware.
    for (int changes = 2; changes <= 5; changes++) {
        GlanceCamera *camera = [[GlanceCamera alloc] init];
        ScriptedSession *session = [[ScriptedSession alloc] init];
        session->running = true;
        (void)[camera runWith:session];
        // All before the session queue gets to any of them.
        [camera onSessionQueue:^{
            for (int i = 0; i < changes; i++) [camera setDemo:i % 2 == 0];
            CHECK(session->running);
        }];
        CHECK(!camera.hasSession);
        CHECK(session->stops == 1 && !session->running);
        [camera teardown];
    }
}

static void test_the_hardware_stops_when_the_demo_switches_cameras_at_once(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    ScriptedSession *session = [[ScriptedSession alloc] init];
    session->running = true;
    (void)[camera runWith:session];
    [camera onSessionQueue:^{
        [camera setDemo:true];
        CHECK([camera selectDeviceWithID:@"demo-1"] == GLANCE_CAM_OK);
    }];
    CHECK(!camera.hasSession && session->stops == 1 && !session->running);
    [camera teardown];
}

// Reads the layout in camera_bridge.h.
static uint32_t read_le(NSData *data, size_t *at) {
    uint32_t value = 0;
    [data getBytes:&value range:NSMakeRange(*at, sizeof value)];
    *at += sizeof value;
    return CFSwapInt32LittleToHost(value);
}

static NSString *read_text(NSData *data, size_t *at) {
    uint32_t len = read_le(data, at);
    NSString *text = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(*at, len)] encoding:NSUTF8StringEncoding];
    *at += len;
    return text;
}

static void test_ids_names_and_the_active_camera_come_from_one_list(void) {
    GlanceCamera *camera = [[GlanceCamera alloc] init];
    GlanceDevice *a = [GlanceDevice deviceWithID:@"id-A" name:@"name-A"];
    GlanceDevice *b = [GlanceDevice deviceWithID:@"id-B" name:@"name-B"];
    GlanceDevice *c = [GlanceDevice deviceWithID:@"id-Ç" name:@"name-Ç"];
    // In the first list B is active and second; in the other, C is active and first.
    NSArray *lists = @[ @[ a, b ], @[ c, b, a ] ];
    NSArray *actives = @[ @"id-B", @"id-Ç" ];
    [camera becomeDevices:lists[0] active:actives[0]];

    __block atomic_bool done = false;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (NSUInteger i = 0; !atomic_load(&done); i++) [camera becomeDevices:lists[i % 2] active:actives[i % 2]];
    });
    for (int i = 0; i < 20000; i++) {
        @autoreleasepool {
            NSData *packed = camera.packedDevices;
            size_t at = 0;
            uint32_t count = read_le(packed, &at);
            uint32_t active = read_le(packed, &at);
            CHECK((count == 2 && active == 1) || (count == 3 && active == 0));
            for (uint32_t n = 0; n < count; n++) {
                NSString *uid = read_text(packed, &at);
                NSString *name = read_text(packed, &at);
                CHECK([[uid substringFromIndex:3] isEqualToString:[name substringFromIndex:5]]);
                if (n == active) CHECK([uid isEqualToString:count == 2 ? @"id-B" : @"id-Ç"]);
            }
            CHECK(at == packed.length);
        }
    }
    atomic_store(&done, true);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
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

static int32_t publish(NSString *from, NSString *to) {
    NSData *source = [from dataUsingEncoding:NSUTF8StringEncoding], *target = [to dataUsingEncoding:NSUTF8StringEncoding];
    return glance_cam_publish_exclusive(source.bytes, source.length, target.bytes, target.length);
}

static void test_publishing_never_replaces_a_file(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *a = [dir stringByAppendingPathComponent:@"a"], *b = [dir stringByAppendingPathComponent:@"b"];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL]);
    CHECK([@"one" writeToFile:a atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(publish(a, b) == 0);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:a]);
    CHECK([@"two" writeToFile:a atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(publish(a, b) == EEXIST);
    CHECK([[NSString stringWithContentsOfFile:a encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"two"]);
    CHECK([[NSString stringWithContentsOfFile:b encoding:NSUTF8StringEncoding error:NULL] isEqualToString:@"one"]);
    CHECK(publish([dir stringByAppendingPathComponent:@"none"], [dir stringByAppendingPathComponent:@"c"]) == ENOENT);
    CHECK(publish(@"", b) == EINVAL && glance_cam_publish_exclusive(NULL, 0, NULL, 0) == EINVAL);
    CHECK([NSFileManager.defaultManager removeItemAtPath:dir error:NULL]);
}

int main(void) {
    void (*const tests[])(void) = {
        test_a_throwing_configuration_is_committed,
        test_a_refused_input_is_committed_and_explained,
        test_late_news_of_the_last_camera_is_ignored,
        test_news_queued_before_a_switch_is_ignored,
        test_news_of_a_replaced_session_is_ignored,
        test_news_of_this_camera_counts,
        test_a_stale_epoch_cannot_be_captured,
        test_a_stopped_camera_cannot_be_captured,
        test_an_interrupted_camera_cannot_be_captured,
        test_an_interruption_drops_a_frozen_picture,
        test_a_fresh_frame_after_an_interruption_can_be_captured,
        test_an_interruption_counts_before_the_session_queue_hears_of_it,
        test_an_old_resume_does_not_undo_a_newer_interruption,
        test_turning_the_demo_on_stops_the_hardware,
        test_the_hardware_stops_however_fast_the_demo_changes,
        test_the_hardware_stops_when_the_demo_switches_cameras_at_once,
        test_ids_names_and_the_active_camera_come_from_one_list,
        test_coming_back_from_settings_reports_a_new_answer,
        test_publishing_never_replaces_a_file,
    };
    const size_t count = sizeof tests / sizeof *tests;
    for (size_t i = 0; i < count; i++) {
        @autoreleasepool {
            tests[i]();
        }
    }
    if (g_failures == 0) printf("ok: %zu native tests\n", count);
    return g_failures == 0 ? 0 : 1;
}
