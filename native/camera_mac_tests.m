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

static uint64_t read_le64(NSData *data, size_t *at) {
    const uint64_t low = read_le(data, at);
    return low | (uint64_t)read_le(data, at) << 32;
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

// ---- Gallery ----

static NSString *new_folder(void) {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL]);
    return dir;
}

static void remove_folder(NSString *dir) { CHECK([NSFileManager.defaultManager removeItemAtPath:dir error:NULL]); }

// The colours of the stored picture's quarters: top left, top right, bottom left, bottom right.
static const uint8_t kQuarters[4][3] = { { 255, 0, 0 }, { 0, 255, 0 }, { 0, 0, 255 }, { 255, 255, 255 } };

// Writes a `w` x `h` picture of four quarters, the last `alpha` opaque. An `orientation` of 0 is left out.
static void write_picture(NSString *path, UTType *type, uint32_t w, uint32_t h, uint32_t orientation, uint8_t alpha) {
    NSMutableData *px = [NSMutableData dataWithLength:(size_t)w * h * 4];
    uint8_t *at = px.mutableBytes;
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++, at += 4) {
            const int quarter = (y >= h / 2) * 2 + (x >= w / 2);
            memcpy(at, kQuarters[quarter], 3);
            at[3] = quarter == 3 ? alpha : 255;
        }
    }
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)px);
    CGBitmapInfo layout = (CGBitmapInfo)(uint32_t)(alpha == 255 ? kCGImageAlphaNoneSkipLast : kCGImageAlphaLast);
    CGImageRef image = CGImageCreate(w, h, 8, 32, (size_t)w * 4, srgb, layout, provider, NULL, false, kCGRenderingIntentDefault);
    NSMutableDictionary *about = [@{ (__bridge id)kCGImageDestinationLossyCompressionQuality : @1 } mutableCopy];
    if (orientation) about[(__bridge id)kCGImagePropertyOrientation] = @(orientation);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                                                 (__bridge CFStringRef)type.identifier, 1, NULL);
    CHECK(dest && image);
    CGImageDestinationAddImage(dest, image, (__bridge CFDictionaryRef)about);
    CHECK(CGImageDestinationFinalize(dest));
    CFRelease(dest);
    CGImageRelease(image);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(srgb);
}

static void set_changed(NSString *path, time_t seconds, long nanoseconds) {
    struct timespec times[2] = { { seconds, nanoseconds }, { seconds, nanoseconds } };
    CHECK(utimensat(AT_FDCWD, path.UTF8String, times, 0) == 0);
}

// The page of `limit` pictures from `offset` on, as packed; `total` gets how many there are in all.
static NSData *scan_page(NSString *dir, uint32_t offset, uint32_t limit, uint32_t *total) {
    NSData *path = [dir dataUsingEncoding:NSUTF8StringEncoding];
    *total = 77;
    uint64_t rev = 77;
    size_t len = glance_cam_scan_folder(path.bytes, path.length, offset, limit, total, &rev, NULL, 0);
    CHECK(*total != 77 && rev != 77 && (rev == 0) == (*total == 0));
    NSMutableData *out = [NSMutableData dataWithLength:len];
    if (len == 0) return out;
    // A short buffer is left alone.
    uint8_t *bytes = out.mutableBytes;
    bytes[0] = 77;
    CHECK(glance_cam_scan_folder(path.bytes, path.length, offset, limit, NULL, NULL, bytes, len - 1) == len && bytes[0] == 77);
    uint32_t again = 0;
    uint64_t same = 0;
    CHECK(glance_cam_scan_folder(path.bytes, path.length, offset, limit, &again, &same, bytes, len) == len && again == *total && same == rev);
    return out;
}

static NSData *scan(NSString *dir, uint32_t limit) {
    uint32_t total;
    return scan_page(dir, 0, limit, &total);
}

// Each picture as "name WxH", checking what else is said about it.
static NSArray<NSString *> *scanned_page(NSString *dir, uint32_t offset, uint32_t limit, uint32_t *total) {
    NSMutableArray<NSString *> *found = [NSMutableArray array];
    NSData *packed = scan_page(dir, offset, limit, total);
    if (packed.length == 0) return found;
    size_t at = 0;
    const uint32_t count = read_le(packed, &at);
    for (uint32_t i = 0; i < count; i++) {
        const uint64_t size = read_le64(packed, &at);
        CHECK(read_le64(packed, &at) != 0);
        const uint32_t w = read_le(packed, &at), h = read_le(packed, &at);
        NSString *path = read_text(packed, &at), *name = read_text(packed, &at), *stamp = read_text(packed, &at);
        CHECK([path isEqualToString:[[dir stringByAppendingString:@"/"] stringByAppendingString:name]]);
        NSDictionary *about = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
        CHECK(about.fileSize == size && size > 0);
        NSDateFormatter *format = [[NSDateFormatter alloc] init];
        format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        format.dateFormat = @"yyyy-MM-dd-HHmmss";
        CHECK([stamp isEqualToString:[format stringFromDate:about.fileModificationDate]]);
        [found addObject:[NSString stringWithFormat:@"%@ %ux%u", name, w, h]];
    }
    CHECK(at == packed.length);
    return found;
}

static NSArray<NSString *> *scanned(NSString *dir, uint32_t limit) {
    uint32_t total;
    return scanned_page(dir, 0, limit, &total);
}

// The revision of the folder, asked for with a page of `limit` from `offset` on.
static uint64_t folder_rev(NSString *dir, uint32_t offset, uint32_t limit) {
    NSData *path = [dir dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t rev = 77;
    glance_cam_scan_folder(path.bytes, path.length, offset, limit, NULL, &rev, NULL, 0);
    return rev;
}

// The revision of the newest picture in the folder.
static uint64_t newest_rev(NSString *dir) {
    NSData *packed = scan(dir, 1);
    size_t at = 4 + 8;
    return read_le64(packed, &at);
}

static void test_a_folder_is_listed_newest_first(void) {
    NSString *dir = new_folder();
    NSString *(^in)(NSString *) = ^(NSString *name) { return [dir stringByAppendingPathComponent:name]; };
    write_picture(in(@"old.png"), UTTypePNG, 40, 20, 0, 255);
    write_picture(in(@"new é.JPG"), UTTypeJPEG, 64, 48, 0, 255);
    write_picture(in(@"turned.jpeg"), UTTypeJPEG, 40, 20, 6, 255);
    write_picture(in(@"same-a.png"), UTTypePNG, 8, 8, 0, 255);
    write_picture(in(@"same-b.png"), UTTypePNG, 8, 8, 0, 255);
    write_picture(in(@"flipped.jpg"), UTTypeJPEG, 40, 20, 3, 255);
    set_changed(in(@"old.png"), 1700000000, 0);
    set_changed(in(@"flipped.jpg"), 1700000100, 0);
    set_changed(in(@"same-a.png"), 1700000200, 0);
    set_changed(in(@"same-b.png"), 1700000200, 0);
    set_changed(in(@"turned.jpeg"), 1700000300, 5);
    set_changed(in(@"new é.JPG"), 1700000300, 6);

    // None of these is a picture to show, and all are newer.
    write_picture(in(@".Glance-tmp-1-2-3"), UTTypePNG, 8, 8, 0, 255);
    write_picture(in(@".hidden.png"), UTTypePNG, 8, 8, 0, 255);
    write_picture(in(@"picture.gif"), UTTypePNG, 8, 8, 0, 255);
    write_picture(in(@"flagged.png"), UTTypePNG, 8, 8, 0, 255);
    CHECK(chflags(in(@"flagged.png").UTF8String, UF_HIDDEN) == 0);
    CHECK([@"no" writeToFile:in(@"broken.png") atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK([NSData.data writeToFile:in(@"empty.heic") atomically:NO]);
    CHECK(symlink(in(@"old.png").UTF8String, in(@"link.png").UTF8String) == 0);
    CHECK(mkfifo(in(@"pipe.png").UTF8String, 0600) == 0);
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:in(@"folder.png") withIntermediateDirectories:NO attributes:nil error:NULL]);
    write_picture(in(@"folder.png/inside.png"), UTTypePNG, 8, 8, 0, 255);

    NSArray<NSString *> *all = @[ @"new é.JPG 64x48", @"turned.jpeg 20x40", @"same-b.png 8x8", @"same-a.png 8x8", @"flipped.jpg 40x20", @"old.png 40x20" ];
    // The same name can come back spelled with other code points.
    NSString *(^joined)(NSArray<NSString *> *) = ^(NSArray<NSString *> *names) {
        return [names componentsJoinedByString:@"|"].precomposedStringWithCanonicalMapping;
    };
    CHECK([joined(scanned(dir, 100)) isEqualToString:joined(all)]);
    CHECK([joined(scanned(dir, UINT32_MAX)) isEqualToString:joined(all)]);
    CHECK([joined(scanned(dir, 2)) isEqualToString:joined([all subarrayWithRange:NSMakeRange(0, 2)])]);
    CHECK(scanned(dir, 0).count == 0);
    // Page by page, and past the end. The total leaves out whatever is not listed.
    const struct { uint32_t offset, limit, count; } pages[] = { { 0, 0, 0 }, { 0, 4, 4 }, { 4, 4, 2 }, { 5, UINT32_MAX, 1 }, { 6, 4, 0 }, { UINT32_MAX, UINT32_MAX, 0 } };
    for (size_t i = 0; i < sizeof pages / sizeof *pages; i++) {
        uint32_t total;
        NSArray<NSString *> *page = scanned_page(dir, pages[i].offset, pages[i].limit, &total);
        CHECK(total == all.count && page.count == pages[i].count);
        if (page.count > 0) CHECK([joined(page) isEqualToString:joined([all subarrayWithRange:NSMakeRange(pages[i].offset, page.count)])]);
    }
    // Slashes at the end change nothing.
    CHECK([scan([dir stringByAppendingString:@"//"], 100) isEqualToData:scan(dir, 100)]);
    remove_folder(dir);
}

static void test_a_folder_without_pictures_lists_nothing(void) {
    NSString *dir = new_folder();
    CHECK(scan(dir, 10).length == 0);
    CHECK(scan([dir stringByAppendingPathComponent:@"none"], 10).length == 0);
    CHECK(scan(@"", 10).length == 0);
    uint32_t total = 7;
    uint64_t rev = 7;
    CHECK(glance_cam_scan_folder(NULL, 0, 0, 10, &total, &rev, NULL, 0) == 0 && total == 0 && rev == 0);
    total = 7;
    rev = 7;
    CHECK(glance_cam_scan_folder((const uint8_t *)"\xff\xfe", 2, 0, 10, &total, &rev, NULL, 0) == 0 && total == 0 && rev == 0);
    CHECK(glance_cam_scan_folder((const uint8_t *)"/tmp\0x", 6, 0, 10, NULL, NULL, NULL, 0) == 0);
    remove_folder(dir);
}

// More than the 1024 that were once all it listed.
static void test_a_large_folder_is_listed_to_its_last_picture(void) {
    enum { kMany = 1100, kPage = 256 };
    NSString *dir = new_folder(), *first = [dir stringByAppendingPathComponent:@"0000.png"];
    NSString *(^named)(uint32_t) = ^(uint32_t i) { return [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"%04u.png", i]]; };
    write_picture(first, UTTypePNG, 8, 4, 0, 255);
    for (uint32_t i = 1; i < kMany; i++) CHECK(link(first.UTF8String, named(i).UTF8String) == 0);
    // One file under many names has one time, so they go by name from last to first.
    uint32_t total, next = kMany, offset = 0;
    while (next > 0) {
        NSArray<NSString *> *page = scanned_page(dir, offset, kPage, &total);
        CHECK(total == kMany && page.count == MIN((uint32_t)kPage, next));
        if (page.count == 0) break;
        for (NSString *entry in page) {
            NSString *want = [NSString stringWithFormat:@"%04u.png 8x4", --next];
            CHECK([entry isEqualToString:want]);
        }
        offset += kPage;
    }
    CHECK(next == 0 && scanned_page(dir, kMany, kPage, &total).count == 0 && total == kMany);

    // Listed again, a photo that is gone moves the older ones up.
    CHECK(unlink(named(kMany - 1).UTF8String) == 0);
    CHECK([scanned_page(dir, kPage, 1, &total).firstObject isEqualToString:@"0842.png 8x4"] && total == kMany - 1);
    remove_folder(dir);
}

static void test_a_file_written_again_is_read_again(void) {
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"p.png"], *other = [dir stringByAppendingPathComponent:@"q.png"];
    write_picture(path, UTTypePNG, 40, 20, 0, 255);
    set_changed(path, 1700000000, 0);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 40x20" ]]);
    // In place, then by another file with the same time.
    write_picture(path, UTTypePNG, 64, 48, 0, 255);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 64x48" ]]);
    set_changed(path, 1700000000, 0);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 64x48" ]]);
    write_picture(other, UTTypePNG, 48, 64, 0, 255);
    set_changed(other, 1700000000, 0);
    CHECK(rename(other.UTF8String, path.UTF8String) == 0);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 48x64" ]]);
    // One that did not read as a picture may do so later.
    CHECK([@"no" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(scanned(dir, 9).count == 0);
    write_picture(path, UTTypePNG, 16, 8, 0, 255);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 16x8" ]]);
    remove_folder(dir);
}

// Writes over the file at `path` without replacing it, and gives it back its modification time.
static void overwrite(NSString *path, NSData *bytes, time_t seconds) {
    struct stat before, after;
    CHECK(stat(path.UTF8String, &before) == 0);
    int fd = open(path.UTF8String, O_WRONLY);
    CHECK(fd >= 0 && pwrite(fd, bytes.bytes, bytes.length, 0) == (ssize_t)bytes.length && close(fd) == 0);
    set_changed(path, seconds, 0);
    // Nothing but the status change time tells.
    CHECK(stat(path.UTF8String, &after) == 0 && before.st_ino == after.st_ino && before.st_size == after.st_size);
    CHECK(before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec);
}

static void test_a_file_replaced_by_one_just_like_it_has_another_revision(void) {
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"p.png"], *other = [dir stringByAppendingPathComponent:@"q.tmp"];
    // Bitmaps are not compressed: with as many pixels they are as long. The kind goes by what is in the file.
    write_picture(path, UTTypeBMP, 40, 20, 0, 255);
    set_changed(path, 1700000000, 0);
    NSMutableData *recoloured = [NSMutableData dataWithContentsOfFile:path];
    memset((uint8_t *)recoloured.mutableBytes + recoloured.length - 30, 0x55, 30);
    write_picture(other, UTTypeBMP, 20, 40, 0, 255);
    NSData *turned = [NSData dataWithContentsOfFile:other];
    CHECK(turned.length == recoloured.length);

    uint64_t file = newest_rev(dir), folder = folder_rev(dir, 0, 9);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 40x20" ]] && newest_rev(dir) == file && folder_rev(dir, 0, 9) == folder);

    // The same size in pixels and bytes, and the same time: only the picture is another.
    overwrite(path, recoloured, 1700000000);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 40x20" ]]);
    CHECK(newest_rev(dir) != file && folder_rev(dir, 0, 9) != folder);
    file = newest_rev(dir);
    folder = folder_rev(dir, 0, 9);

    // With another shape one sees that the header was not remembered.
    overwrite(path, turned, 1700000000);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 20x40" ]]);
    CHECK(newest_rev(dir) != file && folder_rev(dir, 0, 9) != folder);
    file = newest_rev(dir);
    folder = folder_rev(dir, 0, 9);

    // Another file, with the same bytes even, takes its name.
    CHECK([turned writeToFile:other atomically:NO]);
    set_changed(other, 1700000000, 0);
    CHECK(rename(other.UTF8String, path.UTF8String) == 0);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"p.png 20x40" ]]);
    CHECK(newest_rev(dir) != file && folder_rev(dir, 0, 9) != folder);
    remove_folder(dir);
}

static void test_a_folder_has_another_revision_after_any_change(void) {
    NSString *dir = new_folder();
    NSString *(^in)(NSString *) = ^(NSString *name) { return [dir stringByAppendingPathComponent:name]; };
    CHECK(folder_rev(dir, 0, 9) == 0);
    for (int i = 0; i < 5; i++) {
        NSString *path = in([NSString stringWithFormat:@"%d.png", i]);
        write_picture(path, UTTypePNG, 8, 4, 0, 255);
        set_changed(path, 1700000000 + i, 0);
    }
    __block uint64_t last = folder_rev(dir, 0, 9);
    CHECK(last != 0);
    // Whichever page is asked for, and what is not listed does not count.
    CHECK([@"no" writeToFile:in(@"notes.txt") atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(folder_rev(dir, 0, 0) == last && folder_rev(dir, 3, 1) == last && folder_rev(dir, 99, 9) == last);
    void (^changed)(NSString *) = ^(NSString *now) {
        const uint64_t rev = folder_rev(dir, 0, 1);
        CHECK(rev != 0 && rev != last && rev == folder_rev(dir, 2, 2));
        last = rev;
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (NSString *entry in scanned(dir, 9)) [names addObject:[entry substringToIndex:1]];
        CHECK([[names componentsJoinedByString:@""] isEqualToString:now]);
    };
    // Renamed in its place.
    CHECK(rename(in(@"3.png").UTF8String, in(@"x.png").UTF8String) == 0);
    changed(@"4x210");
    // Two change places around a third, which stays where it is.
    set_changed(in(@"x.png"), 1700000001, 0);
    set_changed(in(@"1.png"), 1700000003, 0);
    changed(@"412x0");
    // Replaced, removed and added.
    write_picture(in(@"new.tmp"), UTTypePNG, 8, 4, 0, 255);
    set_changed(in(@"new.tmp"), 1700000002, 0);
    CHECK(rename(in(@"new.tmp").UTF8String, in(@"2.png").UTF8String) == 0);
    changed(@"412x0");
    CHECK(unlink(in(@"0.png").UTF8String) == 0);
    changed(@"412x");
    write_picture(in(@"5.png"), UTTypePNG, 8, 4, 0, 255);
    changed(@"5412x");
    remove_folder(dir);

    // The names count by themselves, also on a disk where a new one leaves the file's times alone.
    uint64_t (^named)(NSArray<NSString *> *) = ^(NSArray<NSString *> *names) {
        NSMutableArray<GlanceFile *> *files = [NSMutableArray array];
        for (NSString *name in names) {
            GlanceFile *file = [[GlanceFile alloc] init];
            file->name = name;
            [files addObject:file];
        }
        return folder_revision(files);
    };
    const uint64_t ab = named(@[ @"a", @"b" ]);
    CHECK(ab == named(@[ @"a", @"b" ]) && ab != named(@[ @"b", @"a" ]) && ab != named(@[ @"a", @"c" ]) && ab != named(@[ @"ab" ]));
}

static int32_t load_rgba(NSString *path, uint32_t edge, NSMutableData *px, uint32_t *w, uint32_t *h) {
    NSData *name = [path dataUsingEncoding:NSUTF8StringEncoding];
    return glance_cam_load_image_rgba(name.bytes, name.length, edge, px.mutableBytes, px.length, w, h);
}

// Whether two pictures of the same size differ by no more than `slack` anywhere.
static bool is_close(NSData *a, NSData *b, int slack) {
    if (a.length != b.length) return false;
    const uint8_t *left = a.bytes, *right = b.bytes;
    for (size_t i = 0; i < a.length; i++) {
        if (abs(left[i] - right[i]) > slack) return false;
    }
    return true;
}

static bool has_pixel(NSData *px, uint32_t w, uint32_t x, uint32_t y, const uint8_t rgb[3], uint8_t alpha, int slack) {
    const uint8_t *at = (const uint8_t *)px.bytes + ((size_t)y * w + x) * 4;
    for (int i = 0; i < 3; i++) {
        if (abs(at[i] - rgb[i]) > slack) return false;
    }
    return abs(at[3] - alpha) <= slack;
}

static void test_a_picture_file_is_scaled_to_fit_and_never_up(void) {
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"p.png"];
    write_picture(path, UTTypePNG, 400, 200, 0, 255);
    const struct { uint32_t edge, w, h; } cases[] = {
        { 100, 100, 50 }, { 0, 16, 8 }, { 399, 399, 200 }, { 400, 400, 200 }, { UINT32_MAX, 400, 200 },
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        const uint32_t cw = cases[i].w, ch = cases[i].h;
        uint32_t w = 7, h = 7;
        CHECK(load_rgba(path, cases[i].edge, nil, &w, &h) == GLANCE_CAM_ERR_BUFFER_TOO_SMALL && w == cw && h == ch);
        NSMutableData *px = [NSMutableData dataWithLength:(size_t)cw * ch * 4 - 1];
        memset(px.mutableBytes, 77, px.length);
        CHECK(load_rgba(path, cases[i].edge, px, &w, &h) == GLANCE_CAM_ERR_BUFFER_TOO_SMALL && w == cw && h == ch);
        CHECK(((const uint8_t *)px.bytes)[0] == 77);
        // One byte more than needed, which stays as it was.
        px.length += 2;
        ((uint8_t *)px.mutableBytes)[px.length - 1] = 77;
        CHECK(load_rgba(path, cases[i].edge, px, &w, &h) == GLANCE_CAM_OK && w == cw && h == ch);
        CHECK(((const uint8_t *)px.bytes)[px.length - 1] == 77);
        CHECK(has_pixel(px, w, 0, 0, kQuarters[0], 255, 2) && has_pixel(px, w, w - 1, 0, kQuarters[1], 255, 2));
        CHECK(has_pixel(px, w, 0, h - 1, kQuarters[2], 255, 2) && has_pixel(px, w, w - 1, h - 1, kQuarters[3], 255, 2));
    }
    remove_folder(dir);
}

static void test_a_transparent_picture_keeps_its_colours(void) {
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"p.png"];
    write_picture(path, UTTypePNG, 32, 32, 0, 128);
    NSMutableData *px = [NSMutableData dataWithLength:32 * 32 * 4];
    uint32_t w, h;
    CHECK(load_rgba(path, 32, px, &w, &h) == GLANCE_CAM_OK);
    // White at half opacity, not grey.
    CHECK(has_pixel(px, 32, 31, 31, kQuarters[3], 128, 2) && has_pixel(px, 32, 0, 0, kQuarters[0], 255, 2));
    remove_folder(dir);
}

static void test_files_that_are_not_pictures_are_refused(void) {
    NSString *dir = new_folder(), *text = [dir stringByAppendingPathComponent:@"t.png"], *pipe = [dir stringByAppendingPathComponent:@"f.png"];
    CHECK([@"no" writeToFile:text atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    CHECK(mkfifo(pipe.UTF8String, 0600) == 0);
    NSMutableData *px = [NSMutableData dataWithLength:64 * 64 * 4];
    NSDictionary<NSString *, NSNumber *> *cases = @{
        @"" : @GLANCE_CAM_ERR_INVALID, @"a\0b" : @GLANCE_CAM_ERR_INVALID, dir : @GLANCE_CAM_ERR_FAILED, text : @GLANCE_CAM_ERR_FAILED,
        pipe : @GLANCE_CAM_ERR_FAILED, [dir stringByAppendingPathComponent:@"none.png"] : @GLANCE_CAM_ERR_FAILED,
    };
    for (NSString *path in cases) {
        uint32_t w = 7, h = 7;
        CHECK(load_rgba(path, 64, px, &w, &h) == cases[path].intValue && w == 0 && h == 0);
        uint64_t token = 7, len = 7;
        NSData *name = [path dataUsingEncoding:NSUTF8StringEncoding];
        CHECK(glance_cam_load_image_png(name.bytes, name.length, &token, &len) == cases[path].intValue && token == 0 && len == 0);
    }
    uint64_t len = 7;
    CHECK(glance_cam_load_image_png((const uint8_t *)"/x", 2, NULL, &len) == GLANCE_CAM_ERR_INVALID && len == 0);
    remove_folder(dir);
}

// Encodes the file at `path` as a PNG through the bridge.
static NSData *load_png(NSString *path) {
    NSData *name = [path dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t token = 0, len = 0;
    CHECK(glance_cam_load_image_png(name.bytes, name.length, &token, &len) == GLANCE_CAM_OK && token != 0 && len > 8);
    NSMutableData *png = [NSMutableData dataWithLength:len];
    CHECK(glance_cam_copy_bytes(token, png.mutableBytes, len - 1) == 0);
    CHECK(glance_cam_copy_bytes(token, png.mutableBytes, len) == len);
    glance_cam_free_bytes(token);
    CHECK(glance_cam_copy_bytes(token, png.mutableBytes, len) == 0);
    glance_cam_free_bytes(token);
    CHECK(len > 8 && memcmp(png.bytes, "\x89PNG\r\n\x1a\n", 8) == 0);
    return png;
}

static void test_a_picture_file_becomes_an_upright_png(void) {
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"p"], *copy = [dir stringByAppendingPathComponent:@"copy.png"];
    // Which stored quarter each orientation shows at the top left, top right, bottom left and bottom right.
    const int shown[8][4] = { { 0, 1, 2, 3 }, { 1, 0, 3, 2 }, { 3, 2, 1, 0 }, { 2, 3, 0, 1 },
                              { 0, 2, 1, 3 }, { 2, 0, 3, 1 }, { 3, 1, 2, 0 }, { 1, 3, 0, 2 } };
    for (UTType *type in @[ UTTypeJPEG, UTTypePNG ]) {
        for (uint32_t orientation = 1; orientation <= 8; orientation++) {
            write_picture(path, type, 64, 32, orientation, 255);
            CHECK([load_png(path) writeToFile:copy atomically:NO]);
            const uint32_t want_w = orientation >= 5 ? 32 : 64, want_h = orientation >= 5 ? 64 : 32;
            NSMutableData *first = [NSMutableData dataWithLength:64 * 32 * 4], *second = [first mutableCopy];
            uint32_t w, h;
            CHECK(load_rgba(path, 64, first, &w, &h) == GLANCE_CAM_OK && w == want_w && h == want_h);
            // The copy says nothing about an orientation: it is already upright.
            CHECK(load_rgba(copy, 64, second, &w, &h) == GLANCE_CAM_OK && w == want_w && h == want_h);
            CHECK(is_close(first, second, 2));
            for (uint32_t i = 0; i < 4; i++) {
                CHECK(has_pixel(second, w, i % 2 ? w - 1 : 0, i / 2 ? h - 1 : 0, kQuarters[shown[orientation - 1][i]], 255, 6));
            }
        }
    }
    write_picture(path, UTTypePNG, 64, 32, 0, 128);
    CHECK([load_png(path) writeToFile:copy atomically:NO]);
    NSMutableData *px = [NSMutableData dataWithLength:64 * 32 * 4];
    uint32_t w, h;
    CHECK(load_rgba(copy, 64, px, &w, &h) == GLANCE_CAM_OK && has_pixel(px, w, w - 1, h - 1, kQuarters[3], 128, 2));
    remove_folder(dir);
}

// Lists, loads and copies the only picture in `dir`, `name`, whose corners are the quarters' colours, the last
// `alpha` opaque and each to within `slack`.
static void check_format(NSString *dir, NSString *name, uint32_t w, uint32_t h, uint8_t alpha, int slack) {
    NSString *path = [dir stringByAppendingPathComponent:name], *copy = [dir stringByAppendingPathComponent:@"copy.png"];
    NSString *listed = [NSString stringWithFormat:@"%@ %ux%u", name, w, h];
    CHECK([scanned(dir, 9) isEqualToArray:@[ listed ]]);
    CHECK([load_png(path) writeToFile:copy atomically:NO]);
    for (NSString *file in @[ path, copy ]) {
        NSMutableData *px = [NSMutableData dataWithLength:(size_t)w * h * 4];
        uint32_t got_w = 0, got_h = 0;
        CHECK(load_rgba(file, MAX(w, h), px, &got_w, &got_h) == GLANCE_CAM_OK && got_w == w && got_h == h);
        for (uint32_t i = 0; i < 4; i++) {
            CHECK(has_pixel(px, w, i % 2 ? w - 1 : 0, i / 2 ? h - 1 : 0, kQuarters[i], i == 3 ? alpha : 255, slack));
        }
    }
    CHECK([NSFileManager.defaultManager removeItemAtPath:copy error:NULL]);
}

static void test_a_heic_picture_is_listed_loaded_and_copied(void) {
    NSArray *writable = CFBridgingRelease(CGImageDestinationCopyTypeIdentifiers());
    if (![writable containsObject:UTTypeHEIC.identifier]) {
        printf("skipped: this Mac can't write HEIC\n");
        return;
    }
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"IMG_1.HEIC"];
    write_picture(path, UTTypeHEIC, 128, 64, 0, 255);
    NSData *file = [NSData dataWithContentsOfFile:path];
    CHECK(file.length > 12 && memcmp((const uint8_t *)file.bytes + 4, "ftyp", 4) == 0);
    check_format(dir, @"IMG_1.HEIC", 128, 64, 255, 12);
    // On its side, as a phone writes it.
    write_picture(path, UTTypeHEIC, 128, 64, 6, 255);
    CHECK([scanned(dir, 9) isEqualToArray:@[ @"IMG_1.HEIC 64x128" ]]);
    uint32_t w = 0, h = 0;
    NSMutableData *px = [NSMutableData dataWithLength:64 * 128 * 4];
    CHECK(load_rgba(path, 128, px, &w, &h) == GLANCE_CAM_OK && w == 64 && h == 128);
    CHECK(has_pixel(px, w, 0, 0, kQuarters[2], 255, 12) && has_pixel(px, w, w - 1, 0, kQuarters[0], 255, 12));
    remove_folder(dir);
}

static void test_a_webp_picture_is_listed_loaded_and_copied(void) {
    // 2 x 2, lossless (VP8L), from `cwebp -lossless -exact`: the quarters' colours, the last half opaque.
    static const uint8_t webp[] = {
        0x52, 0x49, 0x46, 0x46, 0x30, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4c, 0x23, 0x00, 0x00,
        0x00, 0x2f, 0x01, 0x40, 0x00, 0x10, 0x1f, 0x20, 0x10, 0x48, 0xde, 0x1f, 0x3a, 0x8d, 0xf9, 0x17, 0x10, 0x14, 0xfc,
        0x1f, 0x9d, 0x80, 0xa0, 0xe8, 0xba, 0xe5, 0x22, 0x66, 0x0f, 0xc2, 0x0d, 0x18, 0x22, 0xfa, 0x1f, 0x02, 0x00,
    };
    NSString *dir = new_folder(), *path = [dir stringByAppendingPathComponent:@"p.webp"];
    CHECK([[NSData dataWithBytes:webp length:sizeof webp] writeToFile:path atomically:NO]);
    check_format(dir, @"p.webp", 2, 2, 128, 2);
    // Cut short it is refused, not half shown.
    CHECK([[NSData dataWithBytes:webp length:24] writeToFile:path atomically:NO]);
    uint32_t w = 7, h = 7;
    NSMutableData *px = [NSMutableData dataWithLength:2 * 2 * 4];
    CHECK(load_rgba(path, 16, px, &w, &h) == GLANCE_CAM_ERR_FAILED && w == 0 && h == 0);
    remove_folder(dir);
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
        test_a_folder_is_listed_newest_first,
        test_a_folder_without_pictures_lists_nothing,
        test_a_large_folder_is_listed_to_its_last_picture,
        test_a_file_written_again_is_read_again,
        test_a_file_replaced_by_one_just_like_it_has_another_revision,
        test_a_folder_has_another_revision_after_any_change,
        test_a_picture_file_is_scaled_to_fit_and_never_up,
        test_a_transparent_picture_keeps_its_colours,
        test_files_that_are_not_pictures_are_refused,
        test_a_picture_file_becomes_an_upright_png,
        test_a_heic_picture_is_listed_loaded_and_copied,
        test_a_webp_picture_is_listed_loaded_and_copied,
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
