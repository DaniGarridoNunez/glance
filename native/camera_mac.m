// The Glance camera bridge for macOS. camera_bridge.h is the contract; this file is one
// GlanceCamera per handle, a table of handles and a table of encoded photos.
//
// Threads:
// - `_lock` guards every mutable field below it. It is held only for field access, never across
//   AVFoundation, pixel work or another lock.
// - `_sessionQueue` is the only place the AVCaptureSession is touched: starting one can take a second.
// - `_captureQueue` delivers frames.
//
// Every start, stop and switch takes a new `_epoch`. Work and frames carry the epoch they were made
// for and are dropped once it is stale, so a late callback cannot revive a stopped camera.
//
// Pictures are stamped with `_feedEpoch`, the only epoch the app sees. It moves with `_epoch`, and also
// when another app interrupts the camera: the run goes on, but nothing from before may be saved.

#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "camera_bridge.h"

enum { kRawEdgeMax = 16384 };
static const int64_t kTeardownWaitNs = 5 * (int64_t)NSEC_PER_SEC;

// ---- Small helpers ----

static void put_u32(uint32_t *out, uint32_t value) {
    if (out) *out = value;
}

static void put_u64(uint64_t *out, uint64_t value) {
    if (out) *out = value;
}

// The getter contract: always the full length, bytes only when they all fit.
static size_t put_data(NSData *data, uint8_t *out, size_t out_len) {
    size_t len = data.length;
    if (len > 0 && out && out_len >= len) memcpy(out, data.bytes, len);
    return len;
}

static size_t put_text(NSString *text, uint8_t *out, size_t out_len) {
    return put_data([text dataUsingEncoding:NSUTF8StringEncoding], out, out_len);
}

static void append_le(NSMutableData *data, uint32_t value) {
    const uint32_t little = CFSwapInt32HostToLittle(value);
    [data appendBytes:&little length:sizeof little];
}

static void append_le64(NSMutableData *data, uint64_t value) {
    const uint64_t little = CFSwapInt64HostToLittle(value);
    [data appendBytes:&little length:sizeof little];
}

// 64-bit FNV-1a, going on from `hash`.
static const uint64_t kHashStart = 0xCBF29CE484222325;

static uint64_t hash_bytes(uint64_t hash, const void *bytes, size_t len) {
    const uint8_t *at = bytes;
    for (size_t i = 0; i < len; i++) hash = (hash ^ at[i]) * 0x100000001B3;
    return hash;
}

// Nil when it is not UTF-8.
static NSString *text_from(const uint8_t *utf8, size_t len) {
    if (!utf8) return nil;
    return [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
}

// Local time as "YYYY-MM-DD-HHMMSS". Returns the length, 0 when it can't be told.
static size_t format_stamp(time_t when, char *out, size_t cap) {
    struct tm local;
    return localtime_r(&when, &local) ? strftime(out, cap, "%Y-%m-%d-%H%M%S", &local) : 0;
}

static NSString *or_text(NSString *text, NSString *fallback) {
    return text.length > 0 ? text : fallback;
}

// macOS kills a process that uses the camera without this text, so everything that reaches
// AVCaptureDevice asks here first.
static bool has_usage_text(void) {
    id text = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSCameraUsageDescription"];
    return [text isKindOfClass:NSString.class] && [(NSString *)text length] > 0;
}

// ---- Frames ----

// An immutable opaque BGRA picture with tight rows, top row first. Published frames are never
// written again, so readers only need a reference and can work outside the lock.
@interface GlanceFrame : NSObject {
@public
    uint8_t *px;
    uint32_t w;
    uint32_t h;
}
+ (instancetype)frameWithWidth:(uint32_t)w height:(uint32_t)h;
- (vImage_Buffer)buffer;
@end

@implementation GlanceFrame

+ (instancetype)frameWithWidth:(uint32_t)w height:(uint32_t)h {
    if (w < 2 || h < 2 || w > kRawEdgeMax || h > kRawEdgeMax) return nil;
    GlanceFrame *frame = [[GlanceFrame alloc] init];
    frame->px = malloc((size_t)w * h * 4);
    if (!frame->px) return nil;
    frame->w = w;
    frame->h = h;
    return frame;
}

- (void)dealloc {
    free(px);
}

- (vImage_Buffer)buffer {
    return (vImage_Buffer){ .data = px, .height = h, .width = w, .rowBytes = (size_t)w * 4 };
}

@end

// Copies any BGRA rows into `frame`, making every pixel opaque. Mask bit 0 is the fourth byte.
static bool fill_opaque(GlanceFrame *frame, const void *src, size_t src_row_bytes) {
    vImage_Buffer from = { .data = (void *)(uintptr_t)src, .height = frame->h, .width = frame->w, .rowBytes = src_row_bytes };
    vImage_Buffer to = frame.buffer;
    return vImageOverwriteChannelsWithScalar_ARGB8888(255, &from, &to, 0x1, kvImageNoFlags) == kvImageNoError;
}

static GlanceFrame *frame_from_pixel_buffer(CVPixelBufferRef pixels) {
    if (CVPixelBufferGetPixelFormatType(pixels) != kCVPixelFormatType_32BGRA) return nil;
    size_t w = CVPixelBufferGetWidth(pixels);
    size_t h = CVPixelBufferGetHeight(pixels);
    if (w > kRawEdgeMax || h > kRawEdgeMax) return nil;
    GlanceFrame *frame = [GlanceFrame frameWithWidth:(uint32_t)w height:(uint32_t)h];
    if (!frame) return nil;
    if (CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return nil;
    const void *base = CVPixelBufferGetBaseAddress(pixels);
    bool ok = base && fill_opaque(frame, base, CVPixelBufferGetBytesPerRow(pixels));
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    return ok ? frame : nil;
}

// ---- Output transform ----

// Everything that decides the picture that leaves the bridge, read under the lock in one go.
@interface GlanceLook : NSObject {
@public
    GlanceFrame *raw;
    bool mirrored;
    float zoom;
    float aspect; // The shape to crop to; 0 for the whole picture.
    uint64_t generation;
    uint64_t epoch;
}
@end

@implementation GlanceLook
@end

// The raw side / zoom, rounded down to even. The nudge keeps 1280 / 1.6f from landing on 799.99.
static uint32_t crop_side(uint32_t raw, float zoom) {
    uint32_t side = (uint32_t)floor((double)raw / (double)zoom + 1e-3);
    if (side > raw) side = raw;
    side &= ~1u;
    return side < 2 ? 2 : side;
}

// The size of the picture that leaves the bridge: the zoomed centre, then the largest part of that
// with the shape asked for.
static void look_size(GlanceLook *look, uint32_t *out_w, uint32_t *out_h) {
    uint32_t w = crop_side(look->raw->w, look->zoom);
    uint32_t h = crop_side(look->raw->h, look->zoom);
    const double aspect = look->aspect;
    if (isfinite(aspect) && aspect > 0) {
        // To the nearest even side, so the photo is within a pixel of what the window shows.
        if ((double)w > (double)h * aspect) w = MIN(w, MAX(2u, (uint32_t)lround((double)h * aspect / 2) * 2));
        else h = MIN(h, MAX(2u, (uint32_t)lround(fmin((double)w / aspect, h) / 2) * 2));
    }
    *out_w = w;
    *out_h = h;
}

// Shrinks `w` x `h` until the longer side is at most `max_edge`, clamped to the THUMB_EDGE limits.
// Returns the limit used.
static uint32_t fit_edge(uint32_t max_edge, uint32_t *w, uint32_t *h) {
    const uint32_t edge = MIN(MAX(max_edge, GLANCE_CAM_THUMB_EDGE_MIN), GLANCE_CAM_THUMB_EDGE_MAX);
    const uint64_t longer = MAX(*w, *h);
    if (longer > edge) {
        *w = MAX(1u, (uint32_t)(((uint64_t)*w * edge + longer / 2) / longer));
        *h = MAX(1u, (uint32_t)(((uint64_t)*h * edge + longer / 2) / longer));
    }
    return edge;
}

static size_t bytes_needed(uint32_t w, uint32_t h, size_t stride) {
    return stride * (h - 1) + (size_t)w * 4;
}

// Writes the centre crop, mirrored if asked. `dst` must hold bytes_needed(look_size, stride).
static bool draw_look(GlanceLook *look, uint8_t *dst, size_t stride) {
    GlanceFrame *raw = look->raw;
    uint32_t w, h;
    look_size(look, &w, &h);
    size_t row = (size_t)raw->w * 4;
    uint8_t *first = raw->px + (size_t)((raw->h - h) / 2) * row + (size_t)((raw->w - w) / 2) * 4;
    vImage_Buffer from = { .data = first, .height = h, .width = w, .rowBytes = row };
    vImage_Buffer to = { .data = dst, .height = h, .width = w, .rowBytes = stride };
    vImage_Error err = look->mirrored ? vImageHorizontalReflect_ARGB8888(&from, &to, kvImageNoFlags)
                                      : vImageCopyBuffer(&from, &to, 4, kvImageNoFlags);
    return err == kvImageNoError;
}

static GlanceFrame *picture_from_look(GlanceLook *look) {
    uint32_t w, h;
    look_size(look, &w, &h);
    GlanceFrame *picture = [GlanceFrame frameWithWidth:w height:h];
    if (!picture || !draw_look(look, picture->px, (size_t)picture->w * 4)) return nil;
    return picture;
}

static void release_frame(void *info, const void *data, size_t size) {
    (void)data;
    (void)size;
    CFRelease(info);
}

static NSData *png_from_image(CGImageRef image) {
    if (!image) return nil;
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png,
                                                                  (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (!dest) return nil;
    CGImageDestinationAddImage(dest, image, NULL);
    bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && png.length > 0 ? png : nil;
}

static NSData *png_from_picture(GlanceFrame *picture) {
    size_t row = (size_t)picture->w * 4;
    CGDataProviderRef provider = CGDataProviderCreateWithData((void *)CFBridgingRetain(picture), picture->px,
                                                              row * picture->h, release_frame);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    // xRGB read as little-endian 32-bit words is B, G, R, x in memory.
    CGBitmapInfo layout = (CGBitmapInfo)((uint32_t)kCGImageAlphaNoneSkipFirst | (uint32_t)kCGBitmapByteOrder32Little);
    CGImageRef image = CGImageCreate(picture->w, picture->h, 8, 32, row, srgb, layout, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    NSData *png = png_from_image(image);
    CGImageRelease(image);
    CGColorSpaceRelease(srgb);
    CGDataProviderRelease(provider);
    return png;
}

// ---- Demo picture ----

typedef struct {
    CGFloat r, g, b;
} Tint;

static CGGradientRef create_fade(CGColorSpaceRef space, Tint tint, CGFloat from_alpha, CGFloat to_alpha) {
    CGFloat parts[8] = { tint.r, tint.g, tint.b, from_alpha, tint.r, tint.g, tint.b, to_alpha };
    return CGGradientCreateWithColorComponents(space, parts, NULL, 2);
}

// A soft disc of light, brightest in the middle.
static void draw_glow(CGContextRef ctx, CGColorSpaceRef space, CGPoint at, CGFloat radius, Tint tint, CGFloat alpha) {
    CGFloat parts[12] = {
        tint.r, tint.g, tint.b, alpha, tint.r, tint.g, tint.b, alpha * 0.32, tint.r, tint.g, tint.b, 0,
    };
    const CGFloat stops[3] = { 0, 0.42, 1 };
    CGGradientRef glow = CGGradientCreateWithColorComponents(space, parts, stops, 3);
    CGContextDrawRadialGradient(ctx, glow, at, 0, at, radius, 0);
    CGGradientRelease(glow);
}

static void draw_fall(CGContextRef ctx, CGColorSpaceRef space, Tint top, Tint bottom, CGFloat y0, CGFloat y1) {
    CGFloat parts[8] = { top.r, top.g, top.b, 1, bottom.r, bottom.g, bottom.b, 1 };
    CGGradientRef fall = CGGradientCreateWithColorComponents(space, parts, NULL, 2);
    CGContextDrawLinearGradient(ctx, fall, CGPointMake(0, y0), CGPointMake(0, y1),
                                kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(fall);
}

// Light catching the inside edge of `shape`: `left` from one side, `right` from the other.
static void draw_rim(CGContextRef ctx, CGColorSpaceRef space, CGPathRef shape, CGFloat unit, Tint left, Tint right) {
    enum { kSteps = 6 }; // Enough thin strokes that the falloff reads as a blur.
    CGRect box = CGPathGetBoundingBox(shape);
    CGFloat mid = CGRectGetMidX(box);
    CGGradientRef cool = create_fade(space, left, 1, 0);
    CGGradientRef warm = create_fade(space, right, 0, 1);
    for (int i = 0; i < kSteps; i++) {
        const CGFloat near = (CGFloat)i / (kSteps - 1); // 0 is the widest and faintest, 1 the edge itself.
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, shape);
        CGContextClip(ctx);
        CGContextAddPath(ctx, shape);
        CGContextSetLineWidth(ctx, (0.004 + 0.056 * (1 - near) * (1 - near)) * unit);
        CGContextReplacePathWithStrokedPath(ctx);
        CGContextClip(ctx);
        CGContextSetBlendMode(ctx, kCGBlendModePlusLighter);
        CGContextSetAlpha(ctx, 0.042 + 0.44 * near * near * near * near);
        CGContextDrawLinearGradient(ctx, cool, CGPointMake(CGRectGetMinX(box), 0),
                                    CGPointMake(mid - box.size.width * 0.10, 0), kCGGradientDrawsBeforeStartLocation);
        CGContextDrawLinearGradient(ctx, warm, CGPointMake(mid + box.size.width * 0.02, 0),
                                    CGPointMake(CGRectGetMaxX(box), 0), kCGGradientDrawsAfterEndLocation);
        CGContextRestoreGState(ctx);
    }
    CGGradientRelease(cool);
    CGGradientRelease(warm);
}

static void fill_shape(CGContextRef ctx, CGColorSpaceRef space, CGPathRef shape, Tint top, Tint bottom) {
    CGRect box = CGPathGetBoundingBox(shape);
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, shape);
    CGContextClip(ctx);
    draw_fall(ctx, space, top, bottom, CGRectGetMinY(box), CGRectGetMaxY(box));
    CGContextRestoreGState(ctx);
}

// Film grain of 0 to 3 levels, which also hides the banding of dark gradients in 8 bits.
static CGImageRef grain_tile(void) {
    static CGImageRef tile;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        enum { kEdge = 256 };
        NSMutableData *data = [NSMutableData dataWithLength:kEdge * kEdge * 4];
        uint8_t *px = data.mutableBytes;
        uint32_t x = 0x9E3779B9u;
        for (size_t i = 0; i < kEdge * kEdge; i++) {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            memset(px + i * 4, (int)(x >> 30), 3);
            px[i * 4 + 3] = 255;
        }
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGBitmapInfo layout = (CGBitmapInfo)((uint32_t)kCGImageAlphaNoneSkipFirst | (uint32_t)kCGBitmapByteOrder32Little);
        tile = CGImageCreate(kEdge, kEdge, 8, 32, kEdge * 4, srgb, layout, provider, NULL, false, kCGRenderingIntentDefault);
        CGColorSpaceRelease(srgb);
        CGDataProviderRelease(provider);
    });
    return tile;
}

// A studio portrait as a camera sees it. The key light and the lapel pin are on the subject's left,
// so on the right of this raw frame and on the left once mirrored. Depends on nothing but its
// arguments.
static GlanceFrame *render_demo(uint32_t w, uint32_t h, uint64_t t_ns) {
    GlanceFrame *frame = [GlanceFrame frameWithWidth:w height:h];
    if (!frame) return nil;
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo layout = (CGBitmapInfo)((uint32_t)kCGImageAlphaPremultipliedFirst | (uint32_t)kCGBitmapByteOrder32Little);
    CGContextRef ctx = CGBitmapContextCreate(frame->px, w, h, 8, (size_t)w * 4, space, layout);
    if (!ctx) {
        CGColorSpaceRelease(space);
        return nil;
    }

    const uint64_t period = 8 * NSEC_PER_SEC;
    const CGFloat phase = (CGFloat)(t_ns % period) / (CGFloat)period * 2 * M_PI;
    const CGFloat slow = sin(phase), quick = sin(phase * 3 + 0.7);
    const CGFloat W = w, H = h;
    // One unit is the frame height, or less when the frame is too narrow for the shoulders.
    const CGFloat u = fmin(H, W * 1.02);
    const CGFloat cx = W * 0.5;
    const CGFloat breath = slow * 0.0035 * u;

    const Tint key = { 1.00, 0.74, 0.42 };
    const Tint fill = { 0.36, 0.56, 0.92 };

    // Everything soft is drawn at a quarter of the size and scaled up: it looks the same and the big
    // gradients are most of the work.
    CGContextRef soft = CGBitmapContextCreate(NULL, (w + 3) / 4, (h + 3) / 4, 8, 0, space, layout);
    if (!soft) {
        CGContextRelease(ctx);
        CGColorSpaceRelease(space);
        return nil;
    }
    CGContextScaleCTM(soft, (CGFloat)((w + 3) / 4) / W, (CGFloat)((h + 3) / 4) / H);
    CGContextTranslateCTM(soft, 0, H);
    CGContextScaleCTM(soft, 1, -1);

    // Backdrop: a cool pool low on one side, a warm one behind the subject under the key light.
    draw_fall(soft, space, (Tint){ 0.066, 0.068, 0.082 }, (Tint){ 0.026, 0.028, 0.036 }, 0, H);
    CGContextSetBlendMode(soft, kCGBlendModePlusLighter);
    draw_glow(soft, space, CGPointMake(cx - (0.52 - slow * 0.03) * u, H * 0.62), 0.95 * u, fill, 0.17);
    draw_glow(soft, space, CGPointMake(cx + 0.10 * u, H * 0.40), 0.92 * u, (Tint){ 0.80, 0.60, 0.46 }, 0.27 + slow * 0.015);

    // The key light: a warm orb that breathes.
    const CGPoint orb = { W * 0.5 + fmin(W * 0.36, 0.62 * u), H * 0.5 - 0.29 * u };
    const CGFloat orb_r = 0.046 * u;
    draw_glow(soft, space, orb, (0.50 + quick * 0.018) * u, key, 0.34 + quick * 0.035);
    draw_glow(soft, space, orb, 0.135 * u, key, 0.62 + quick * 0.05);
    CGImageRef backdrop = CGBitmapContextCreateImage(soft);
    CGContextRelease(soft);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, W, H), backdrop);
    CGImageRelease(backdrop);

    CGContextTranslateCTM(ctx, 0, H);
    CGContextScaleCTM(ctx, 1, -1);
    CGContextSetRGBFillColor(ctx, 1.0, 0.90, 0.72, 1);
    CGContextFillEllipseInRect(ctx, CGRectMake(orb.x - orb_r, orb.y - orb_r, orb_r * 2, orb_r * 2));

    // The subject, measured from the chin so that tall frames keep the shoulders on the bottom edge.
    const CGFloat chin = H * 0.5 + 0.115 * u + breath;
    const CGFloat floor_y = fmax(H, chin + 0.5 * u) + 0.05 * u;
    const CGFloat head_w = 0.262 * u, head_h = 0.352 * u;
    const CGFloat collar = chin + 0.098 * u;

    CGMutablePathRef neck = CGPathCreateMutable();
    CGPathMoveToPoint(neck, NULL, cx - 0.070 * u, chin - 0.10 * u);
    CGPathAddCurveToPoint(neck, NULL, cx - 0.068 * u, chin + 0.03 * u, cx - 0.078 * u, chin + 0.07 * u, cx - 0.135 * u, collar + 0.02 * u);
    CGPathAddLineToPoint(neck, NULL, cx, collar + 0.23 * u);
    CGPathAddLineToPoint(neck, NULL, cx + 0.135 * u, collar + 0.02 * u);
    CGPathAddCurveToPoint(neck, NULL, cx + 0.078 * u, chin + 0.07 * u, cx + 0.068 * u, chin + 0.03 * u, cx + 0.070 * u, chin - 0.10 * u);
    CGPathCloseSubpath(neck);

    CGMutablePathRef head = CGPathCreateMutable();
    {
        const CGFloat x = head_w / 2, top = chin - head_h, brow = top + head_h * 0.42;
        CGPathMoveToPoint(head, NULL, cx, top);
        CGPathAddCurveToPoint(head, NULL, cx + x * 0.66, top, cx + x, top + head_h * 0.18, cx + x, brow);
        CGPathAddCurveToPoint(head, NULL, cx + x, top + head_h * 0.72, cx + x * 0.52, chin, cx, chin);
        CGPathAddCurveToPoint(head, NULL, cx - x * 0.52, chin, cx - x, top + head_h * 0.72, cx - x, brow);
        CGPathAddCurveToPoint(head, NULL, cx - x, top + head_h * 0.18, cx - x * 0.66, top, cx, top);
        CGPathCloseSubpath(head);
    }

    CGMutablePathRef hair = CGPathCreateMutable();
    {
        const CGFloat x = head_w / 2, top = chin - head_h;
        CGPathMoveToPoint(hair, NULL, cx - x * 0.995, top + head_h * 0.47);
        CGPathAddCurveToPoint(hair, NULL, cx - x * 1.13, top + head_h * 0.06, cx - x * 0.72, top - head_h * 0.10, cx + x * 0.04, top - head_h * 0.085);
        CGPathAddCurveToPoint(hair, NULL, cx + x * 0.80, top - head_h * 0.09, cx + x * 1.13, top + head_h * 0.10, cx + x * 0.995, top + head_h * 0.47);
        CGPathAddCurveToPoint(hair, NULL, cx + x * 0.98, top + head_h * 0.34, cx + x * 0.86, top + head_h * 0.25, cx + x * 0.52, top + head_h * 0.20);
        CGPathAddCurveToPoint(hair, NULL, cx + x * 0.10, top + head_h * 0.27, cx - x * 0.66, top + head_h * 0.20, cx - x * 0.86, top + head_h * 0.30);
        CGPathAddCurveToPoint(hair, NULL, cx - x * 0.96, top + head_h * 0.36, cx - x * 0.98, top + head_h * 0.41, cx - x * 0.995, top + head_h * 0.47);
        CGPathCloseSubpath(hair);
    }

    CGMutablePathRef coat = CGPathCreateMutable();
    CGPathMoveToPoint(coat, NULL, cx - 0.112 * u, collar - 0.028 * u);
    CGPathAddCurveToPoint(coat, NULL, cx - 0.20 * u, collar + 0.035 * u, cx - 0.375 * u, collar + 0.045 * u, cx - 0.432 * u, collar + 0.185 * u);
    CGPathAddCurveToPoint(coat, NULL, cx - 0.468 * u, collar + 0.27 * u, cx - 0.485 * u, collar + 0.38 * u, cx - 0.50 * u, floor_y);
    CGPathAddLineToPoint(coat, NULL, cx + 0.50 * u, floor_y);
    CGPathAddCurveToPoint(coat, NULL, cx + 0.485 * u, collar + 0.38 * u, cx + 0.468 * u, collar + 0.27 * u, cx + 0.432 * u, collar + 0.185 * u);
    CGPathAddCurveToPoint(coat, NULL, cx + 0.375 * u, collar + 0.045 * u, cx + 0.20 * u, collar + 0.035 * u, cx + 0.112 * u, collar - 0.028 * u);
    CGPathAddLineToPoint(coat, NULL, cx, collar + 0.235 * u);
    CGPathCloseSubpath(coat);

    fill_shape(ctx, space, neck, (Tint){ 0.092, 0.083, 0.086 }, (Tint){ 0.178, 0.160, 0.160 });
    draw_rim(ctx, space, neck, u * 0.6, (Tint){ 0.10, 0.16, 0.28 }, (Tint){ 0.42, 0.29, 0.17 });
    fill_shape(ctx, space, coat, (Tint){ 0.108, 0.114, 0.138 }, (Tint){ 0.034, 0.037, 0.048 });
    fill_shape(ctx, space, head, (Tint){ 0.250, 0.222, 0.216 }, (Tint){ 0.150, 0.132, 0.136 });

    // The key light wraps round the cheek and the shoulder nearest to it.
    CGContextSaveGState(ctx);
    CGContextAddPath(ctx, head);
    CGContextAddPath(ctx, coat);
    CGContextClip(ctx);
    CGContextSetBlendMode(ctx, kCGBlendModePlusLighter);
    draw_glow(ctx, space, CGPointMake(cx + 0.185 * u, chin - 0.215 * u), 0.27 * u, key, 0.36 + quick * 0.02);
    draw_glow(ctx, space, CGPointMake(cx + 0.44 * u, collar + 0.05 * u), 0.36 * u, key, 0.17 + quick * 0.012);
    draw_glow(ctx, space, CGPointMake(cx - 0.44 * u, collar + 0.10 * u), 0.30 * u, fill, 0.13);
    CGContextRestoreGState(ctx);

    draw_rim(ctx, space, coat, u, (Tint){ 0.30, 0.46, 0.78 }, (Tint){ 0.96, 0.70, 0.40 });
    draw_rim(ctx, space, head, u * 0.8, (Tint){ 0.22, 0.34, 0.60 }, (Tint){ 0.90, 0.64, 0.38 });
    fill_shape(ctx, space, hair, (Tint){ 0.070, 0.064, 0.072 }, (Tint){ 0.046, 0.043, 0.052 });
    draw_rim(ctx, space, hair, u * 0.9, (Tint){ 0.24, 0.38, 0.68 }, (Tint){ 1.00, 0.74, 0.44 });

    // Lapels, then the pin on the subject's left one.
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineWidth(ctx, 0.0035 * u);
    for (int side = -1; side <= 1; side += 2) {
        if (side < 0) CGContextSetRGBStrokeColor(ctx, 0.42, 0.52, 0.72, 0.30);
        else CGContextSetRGBStrokeColor(ctx, 0.95, 0.74, 0.50, 0.38);
        CGContextMoveToPoint(ctx, cx + side * 0.150 * u, collar + 0.008 * u);
        CGContextAddLineToPoint(ctx, cx + side * 0.205 * u, collar + 0.150 * u);
        CGContextAddLineToPoint(ctx, cx + side * 0.158 * u, collar + 0.168 * u);
        CGContextAddLineToPoint(ctx, cx + side * 0.030 * u, floor_y);
        CGContextStrokePath(ctx);
    }
    const CGPoint pin = { cx + 0.158 * u, collar + 0.105 * u };
    const CGFloat pin_r = 0.0165 * u;
    CGContextSetBlendMode(ctx, kCGBlendModePlusLighter);
    draw_glow(ctx, space, pin, pin_r * 3.6, key, 0.30 + quick * 0.10);
    CGContextSetBlendMode(ctx, kCGBlendModeNormal);
    CGContextSetRGBFillColor(ctx, 0.93, 0.68, 0.30, 1);
    CGContextFillEllipseInRect(ctx, CGRectMake(pin.x - pin_r, pin.y - pin_r, pin_r * 2, pin_r * 2));
    CGContextSetRGBFillColor(ctx, 1.0, 0.93, 0.76, 1);
    CGContextFillEllipseInRect(ctx, CGRectMake(pin.x - pin_r * 0.15, pin.y - pin_r * 0.62, pin_r * 0.72, pin_r * 0.72));

    // Vignette and grain.
    CGGradientRef edge = create_fade(space, (Tint){ 0.010, 0.011, 0.016 }, 0, 0.62);
    const CGPoint centre = { W * 0.5, H * 0.46 };
    CGContextDrawRadialGradient(ctx, edge, centre, 0.42 * hypot(W, H) * 0.9, centre, 0.62 * hypot(W, H),
                                kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(edge);
    CGContextSetBlendMode(ctx, kCGBlendModePlusLighter);
    CGContextDrawTiledImage(ctx, CGRectMake(0, 0, 256, 256), grain_tile());

    CGPathRelease(neck);
    CGPathRelease(head);
    CGPathRelease(hair);
    CGPathRelease(coat);
    CGContextRelease(ctx);
    CGColorSpaceRelease(space);
    return fill_opaque(frame, frame->px, (size_t)w * 4) ? frame : nil;
}

// ---- Sound ----

enum { kSoundRate = 44100 };

static void put_le(uint8_t *at, uint32_t value, size_t bytes) {
    for (size_t i = 0; i < bytes; i++) at[i] = (uint8_t)(value >> (8 * i));
}

// A mono 16-bit WAV of `seconds`, with `sample(t)` in -1 to 1.
static NSData *render_wav(double seconds, double (^sample)(double t)) {
    const uint32_t count = (uint32_t)(seconds * kSoundRate);
    const uint32_t data_len = count * 2;
    NSMutableData *wav = [NSMutableData dataWithLength:44 + data_len];
    uint8_t *out = wav.mutableBytes;
    memcpy(out, "RIFF", 4);
    put_le(out + 4, 36 + data_len, 4);
    memcpy(out + 8, "WAVEfmt ", 8);
    put_le(out + 16, 16, 4);
    put_le(out + 20, 1, 2);
    put_le(out + 22, 1, 2);
    put_le(out + 24, kSoundRate, 4);
    put_le(out + 28, kSoundRate * 2, 4);
    put_le(out + 32, 2, 2);
    put_le(out + 34, 16, 2);
    memcpy(out + 36, "data", 4);
    put_le(out + 40, data_len, 4);
    for (uint32_t i = 0; i < count; i++) {
        double value = fmax(-1, fmin(1, sample((double)i / kSoundRate)));
        put_le(out + 44 + (size_t)i * 2, (uint32_t)(uint16_t)(int16_t)lrint(value * 32767), 2);
    }
    return wav;
}

// Two soft curtain clicks: filtered noise over a low thump.
static NSData *shutter_wav(void) {
    __block uint32_t seed = 0x2545F491u;
    __block double low = 0, lower = 0;
    return render_wav(0.16, ^double(double t) {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        double noise = (double)seed / UINT32_MAX * 2 - 1;
        low += 0.42 * (noise - low);
        lower += 0.06 * (low - lower);
        double band = low - lower;
        double out = 0;
        const double at[2] = { 0.002, 0.066 }, loud[2] = { 0.62, 0.44 };
        for (int i = 0; i < 2; i++) {
            double s = t - at[i];
            if (s < 0) continue;
            double attack = fmin(1, s / 0.0012);
            out += loud[i] * attack * (band * exp(-s / 0.011) + 0.34 * sin(2 * M_PI * (190 - 25 * i) * s) * exp(-s / 0.020));
        }
        return out * fmin(1, (0.16 - t) / 0.02);
    });
}

// A small wooden tick.
static NSData *tick_wav(void) {
    return render_wav(0.09, ^double(double t) {
        double attack = fmin(1, t / 0.0010);
        double body = sin(2 * M_PI * 1180 * t) * exp(-t / 0.012);
        double ring = sin(2 * M_PI * 2790 * t) * exp(-t / 0.005);
        return 0.30 * attack * (body + 0.35 * ring) * fmin(1, (0.09 - t) / 0.02);
    });
}

// ---- Cameras ----

@interface GlanceDevice : NSObject
@property (nonatomic, copy, readonly) NSString *uid;
@property (nonatomic, copy, readonly) NSString *name;
@end

@implementation GlanceDevice

+ (instancetype)deviceWithID:(NSString *)uid name:(NSString *)name {
    GlanceDevice *device = [[GlanceDevice alloc] init];
    device->_uid = [uid copy];
    device->_name = [name copy];
    return device;
}

- (BOOL)isEqual:(id)other {
    if (![other isKindOfClass:GlanceDevice.class]) return NO;
    GlanceDevice *device = other;
    return [device.uid isEqualToString:self.uid] && [device.name isEqualToString:self.name];
}

- (NSUInteger)hash {
    return self.uid.hash;
}

@end

static NSArray<AVCaptureDeviceType> *camera_types(void) {
    if (@available(macOS 14.0, *)) {
        return @[ AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeContinuityCamera, AVCaptureDeviceTypeExternal ];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return @[ AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternalUnknown ];
#pragma clang diagnostic pop
}

static NSArray<GlanceDevice *> *demo_devices(void) {
    return @[
        [GlanceDevice deviceWithID:@"demo-0" name:@"Studio Camera"],
        [GlanceDevice deviceWithID:@"demo-1" name:@"Desk Camera"],
    ];
}

@class GlanceCamera;

// Receives the frames of one epoch. The output does not retain it; GlanceCamera does.
@interface GlanceFrameSink : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
- (instancetype)initWithCamera:(GlanceCamera *)camera epoch:(uint64_t)epoch;
@end

@interface GlanceCamera : NSObject
- (void)receivePixels:(CVPixelBufferRef)pixels epoch:(uint64_t)epoch;
@end

@implementation GlanceFrameSink {
    __weak GlanceCamera *_camera;
    uint64_t _epoch;
}

- (instancetype)initWithCamera:(GlanceCamera *)camera epoch:(uint64_t)epoch {
    if ((self = [super init])) {
        _camera = camera;
        _epoch = epoch;
    }
    return self;
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
    if (pixels) [_camera receivePixels:pixels epoch:_epoch];
}

@end

@implementation GlanceCamera {
    dispatch_queue_t _sessionQueue;
    dispatch_queue_t _captureQueue;
    dispatch_queue_t _soundQueue;

    // Only on _sessionQueue.
    AVCaptureSession *_session;
    AVCaptureVideoDataOutput *_output;
    GlanceFrameSink *_sink;
    NSArray *_sessionObservers;

    // Only on _soundQueue.
    AVAudioPlayer *_shutterPlayer;
    AVAudioPlayer *_tickPlayer;

    // Held across a whole look for cameras, so that an older list cannot replace a newer one.
    NSLock *_discovery;

    // Everything below is guarded by _lock.
    os_unfair_lock _lock;
    bool _closed;
    int _wakeRead;
    int _wakeWrite;
    uint32_t _pending;

    bool _demo;
    bool _wantRunning; // The app asked to run, so a camera that comes back starts again.
    uint64_t _epoch;
    uint64_t _feedEpoch;
    bool _interrupted; // Another app has the camera, so any frame that arrives is an old one.
    uint32_t _state;
    NSString *_lastError;

    NSArray<GlanceDevice *> *_devices;
    NSString *_activeID; // May name a camera that was unplugged.
    NSArray *_deviceObservers;

    uint32_t _permission; // As last read; see permissionStatus.
    id _activeObserver;

    GlanceFrame *_raw;
    uint64_t _rawEpoch; // The `_feedEpoch` when `_raw` was made.
    GlanceFrame *_lastPhoto; // The picture last given by capturePNG, for the thumbnail.
    uint64_t _generation;
    bool _mirrored;
    bool _frozen;
    float _zoom;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _wakeRead = -1; // So that dealloc closes nothing when pipe fails.
    _wakeWrite = -1;
    int ends[2];
    if (pipe(ends) != 0) return nil;
    _wakeRead = ends[0];
    _wakeWrite = ends[1];
    for (int i = 0; i < 2; i++) {
        int flags = fcntl(ends[i], F_GETFL);
        if (flags < 0 || fcntl(ends[i], F_SETFL, flags | O_NONBLOCK) < 0 || fcntl(ends[i], F_SETFD, FD_CLOEXEC) < 0) {
            return nil; // dealloc closes both ends.
        }
    }
    dispatch_queue_attr_t live = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_attr_t prompt = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    _captureQueue = dispatch_queue_create("com.glance.camera.capture", live);
    _sessionQueue = dispatch_queue_create("com.glance.camera.session", prompt);
    _soundQueue = dispatch_queue_create("com.glance.camera.sound", prompt);
    _discovery = [[NSLock alloc] init];
    _lock = OS_UNFAIR_LOCK_INIT;
    _devices = @[];
    _mirrored = true;
    _zoom = GLANCE_CAM_ZOOM_MIN;
    return self;
}

- (void)dealloc {
    [self closePipeLocked];
}

- (void)closePipeLocked {
    if (_closed) return;
    _closed = true;
    close(_wakeRead);
    close(_wakeWrite);
    _wakeRead = -1;
    _wakeWrite = -1;
}

- (void)teardown {
    os_unfair_lock_lock(&_lock);
    NSMutableArray *observers = [NSMutableArray array];
    if (_deviceObservers) [observers addObjectsFromArray:_deviceObservers];
    if (_activeObserver) [observers addObject:_activeObserver];
    _deviceObservers = nil;
    _activeObserver = nil;
    _wantRunning = false;
    [self newEpochLocked];
    _raw = nil;
    _lastPhoto = nil;
    [self closePipeLocked];
    os_unfair_lock_unlock(&_lock);

    for (id observer in observers) [NSNotificationCenter.defaultCenter removeObserver:observer];

    // Stale epochs and `_closed` already make late callbacks harmless. The wait is bounded because
    // a camera driver that hangs must not hang the app's exit.
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(_sessionQueue, ^{
        [self discardSession];
        dispatch_sync(self->_captureQueue, ^{});
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, kTeardownWaitNs));
    dispatch_async(_soundQueue, ^{
        [self->_shutterPlayer stop];
        [self->_tickPlayer stop];
    });
}

// ---- Wake pipe ----

// Writes a byte only when nothing was pending, so the pipe never holds more than one.
- (void)raiseLocked:(uint32_t)events {
    if (_closed || events == 0) return;
    if (_pending == 0) {
        const uint8_t byte = 1;
        while (write(_wakeWrite, &byte, 1) < 0 && errno == EINTR) {}
    }
    _pending |= events;
}

- (int32_t)wakeFD {
    os_unfair_lock_lock(&_lock);
    int fd = _wakeRead;
    os_unfair_lock_unlock(&_lock);
    return fd;
}

- (uint32_t)drainWake {
    os_unfair_lock_lock(&_lock);
    uint32_t events = _pending;
    _pending = 0;
    if (!_closed) {
        uint8_t bytes[16];
        ssize_t got;
        do {
            got = read(_wakeRead, bytes, sizeof bytes);
        } while (got > 0 || (got < 0 && errno == EINTR));
    }
    os_unfair_lock_unlock(&_lock);
    return events;
}

// ---- State ----

- (void)setStateLocked:(uint32_t)state {
    if (_state == state) return;
    _state = state;
    [self raiseLocked:GLANCE_CAM_EVENT_SESSION];
}

- (uint64_t)newEpochLocked {
    _feedEpoch++;
    _interrupted = false;
    return ++_epoch;
}

- (bool)isLiveLocked {
    return _state == GLANCE_CAM_SESSION_STARTING || _state == GLANCE_CAM_SESSION_RUNNING;
}

- (uint32_t)state {
    os_unfair_lock_lock(&_lock);
    uint32_t state = _state;
    os_unfair_lock_unlock(&_lock);
    return state;
}

- (bool)isRunning {
    os_unfair_lock_lock(&_lock);
    bool live = [self isLiveLocked];
    os_unfair_lock_unlock(&_lock);
    return live;
}

- (bool)isDemo {
    os_unfair_lock_lock(&_lock);
    bool demo = _demo;
    os_unfair_lock_unlock(&_lock);
    return demo;
}

- (bool)isCurrent:(uint64_t)epoch {
    os_unfair_lock_lock(&_lock);
    bool current = !_closed && _epoch == epoch;
    os_unfair_lock_unlock(&_lock);
    return current;
}

- (NSString *)lastError {
    os_unfair_lock_lock(&_lock);
    NSString *text = _lastError;
    os_unfair_lock_unlock(&_lock);
    return text;
}

- (int32_t)failWith:(NSString *)text {
    os_unfair_lock_lock(&_lock);
    _lastError = [text copy];
    os_unfair_lock_unlock(&_lock);
    return GLANCE_CAM_ERR_FAILED;
}

// ---- Capture ----

- (int32_t)start {
    os_unfair_lock_lock(&_lock);
    bool demo = _demo;
    bool live = [self isLiveLocked];
    if (demo) {
        _wantRunning = true;
        [self setStateLocked:GLANCE_CAM_SESSION_RUNNING];
    }
    os_unfair_lock_unlock(&_lock);
    if (demo) return GLANCE_CAM_OK;

    if (!has_usage_text()) return GLANCE_CAM_ERR_NO_USAGE_TEXT;
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusAuthorized) {
        return GLANCE_CAM_ERR_PERMISSION;
    }
    if (live) return GLANCE_CAM_OK;

    [self lookForDevicesWithout:nil repick:true];
    os_unfair_lock_lock(&_lock);
    int32_t result = GLANCE_CAM_OK;
    if (_demo || _closed) {
        result = GLANCE_CAM_ERR_INVALID;
    } else if ([self activeIndexLocked] < 0) {
        _wantRunning = true;
        [self setStateLocked:GLANCE_CAM_SESSION_NO_CAMERA];
        result = GLANCE_CAM_ERR_NO_DEVICE;
    } else {
        [self beginLocked];
    }
    os_unfair_lock_unlock(&_lock);
    return result;
}

- (void)beginLocked {
    uint64_t epoch = [self newEpochLocked];
    NSString *uid = _activeID;
    _wantRunning = true;
    _lastError = nil;
    [self dropPictureLocked];
    [self setStateLocked:GLANCE_CAM_SESSION_STARTING];
    dispatch_async(_sessionQueue, ^{
        [self runSessionWithDevice:uid epoch:epoch];
    });
}

// The picture belongs to a camera that is gone, so nothing may show or save it again.
- (void)dropPictureLocked {
    _raw = nil;
    _frozen = false;
}

// Takes a new epoch and turns the camera off. Always, however many changes follow: the queue is serial,
// so what this discards is what ran before it, and a later start builds a session of its own.
- (void)endLocked {
    [self newEpochLocked];
    dispatch_async(_sessionQueue, ^{ [self discardSession]; });
}

- (void)stop {
    os_unfair_lock_lock(&_lock);
    bool wasLive = [self isLiveLocked];
    _wantRunning = false;
    if (wasLive && !_demo) [self endLocked];
    [self setStateLocked:GLANCE_CAM_SESSION_IDLE];
    os_unfair_lock_unlock(&_lock);
}

- (void)forgetSessionObservers {
    for (id observer in _sessionObservers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    _sessionObservers = nil;
}

// Never called between beginConfiguration and commitConfiguration, where stopRunning throws.
- (void)discardSession {
    [self forgetSessionObservers];
    [_output setSampleBufferDelegate:nil queue:NULL];
    @try {
        if (_session.isRunning) [_session stopRunning];
    } @catch (NSException *exception) {
        // Letting go of the session below turns the camera off too.
        NSLog(@"Glance: the camera session did not stop: %@", exception.reason);
    }
    _session = nil;
    _output = nil;
    _sink = nil;
}

- (void)failEpoch:(uint64_t)epoch text:(NSString *)text {
    os_unfair_lock_lock(&_lock);
    bool current = !_closed && _epoch == epoch && [self isLiveLocked];
    if (current) {
        _wantRunning = false;
        _lastError = [text copy];
        [self dropPictureLocked];
        [self endLocked];
        [self setStateLocked:GLANCE_CAM_SESSION_ERROR];
    }
    os_unfair_lock_unlock(&_lock);
}

// On _sessionQueue. Builds the session the first time and only swaps the input after that.
- (void)runSessionWithDevice:(NSString *)uid epoch:(uint64_t)epoch {
    if (![self isCurrent:epoch]) return;
    @autoreleasepool {
        @try {
            NSString *problem = [self configureDevice:uid epoch:epoch];
            if (!problem) {
                if (!_session.isRunning) [_session startRunning];
                if (!_session.isRunning) problem = @"The camera did not start.";
            }
            if (problem) [self failEpoch:epoch text:problem];
        } @catch (NSException *exception) {
            // The configuration was committed on the way here, but the session is in an unknown state.
            [self discardSession];
            [self failEpoch:epoch text:or_text(exception.reason, @"The camera did not start.")];
        }
    }
}

- (NSString *)configureDevice:(NSString *)uid epoch:(uint64_t)epoch {
    AVCaptureDevice *device = [AVCaptureDevice deviceWithUniqueID:uid];
    if (!device) return @"The camera is no longer connected.";
    NSError *error = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
    if (!input) return or_text(error.localizedDescription, @"The camera could not be opened.");

    if (!_session) _session = [[AVCaptureSession alloc] init];
    return [self useInput:input ofDevice:device epoch:epoch];
}

// Gives `_session` its new input. The configuration is always committed, also when AVFoundation
// throws halfway: stopRunning throws NSGenericException inside an open one.
- (NSString *)useInput:(AVCaptureDeviceInput *)input ofDevice:(AVCaptureDevice *)device epoch:(uint64_t)epoch {
    // What the last camera still has to say must not be taken for news of this one.
    [self forgetSessionObservers];
    AVCaptureSession *session = _session;
    NSString *problem = nil;
    BOOL configuring = NO;
    @try {
        [session beginConfiguration];
        configuring = YES;
        for (AVCaptureInput *old in session.inputs) [session removeInput:old];
        // Every camera supports High. The last camera's preset could refuse this one.
        session.sessionPreset = AVCaptureSessionPresetHigh;
        if ([session canAddInput:input]) {
            [session addInput:input];
            for (AVCaptureSessionPreset preset in @[ AVCaptureSessionPreset1920x1080, AVCaptureSessionPreset1280x720 ]) {
                if ([device supportsAVCaptureSessionPreset:preset] && [session canSetSessionPreset:preset]) {
                    session.sessionPreset = preset;
                    break;
                }
            }
        } else {
            problem = @"The camera could not be added.";
        }
        if (!_output) {
            AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
            output.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA) };
            output.alwaysDiscardsLateVideoFrames = YES;
            if ([session canAddOutput:output]) {
                [session addOutput:output];
                _output = output;
            } else {
                problem = @"The camera gives no video.";
            }
        }
        _sink = [[GlanceFrameSink alloc] initWithCamera:self epoch:epoch];
        [_output setSampleBufferDelegate:_sink queue:_captureQueue];
        // Mirroring is ours to do; some cameras would otherwise mirror by themselves.
        AVCaptureConnection *connection = [_output connectionWithMediaType:AVMediaTypeVideo];
        if (connection.isVideoMirroringSupported) {
            connection.automaticallyAdjustsVideoMirroring = NO;
            connection.videoMirrored = NO;
        }
    } @finally {
        if (configuring) [session commitConfiguration];
    }
    [self observeSession:session epoch:epoch];
    return problem;
}

// One session serves every camera in turn, so the notifications of each run carry its epoch.
- (void)observeSession:(AVCaptureSession *)session epoch:(uint64_t)epoch {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __weak GlanceCamera *weak = self;
    _sessionObservers = @[
        [center addObserverForName:AVCaptureSessionRuntimeErrorNotification object:session queue:nil usingBlock:^(NSNotification *note) {
            NSError *error = note.userInfo[AVCaptureSessionErrorKey];
            NSString *text = or_text(error.localizedDescription, @"The camera stopped working.");
            [weak heardFrom:note.object epoch:epoch then:^(GlanceCamera *camera) { [camera failEpoch:epoch text:text]; }];
        }],
        [center addObserverForName:AVCaptureSessionWasInterruptedNotification object:session queue:nil usingBlock:^(NSNotification *note) {
            (void)note;
            // Here and now, not on _sessionQueue: until that queue gets to it, the old picture could be saved.
            [weak interruptEpoch:epoch];
        }],
        [center addObserverForName:AVCaptureSessionInterruptionEndedNotification object:session queue:nil usingBlock:^(NSNotification *note) {
            [weak heardResumeFrom:note.object epoch:epoch];
        }],
        // Should the system restart the session without saying that the interruption ended.
        [center addObserverForName:AVCaptureSessionDidStartRunningNotification object:session queue:nil usingBlock:^(NSNotification *note) {
            [weak heardResumeFrom:note.object epoch:epoch];
        }],
    ];
}

// Runs `act` on _sessionQueue, after any switch already queued, and only if `session` is still the
// one in use and still on the run it was heard from.
- (void)heardFrom:(AVCaptureSession *)session epoch:(uint64_t)epoch then:(void (^)(GlanceCamera *camera))act {
    dispatch_async(_sessionQueue, ^{
        if (session && session == self->_session && [self isCurrent:epoch]) act(self);
    });
}

// Another process holds the camera. The picture goes, frozen or not, and the first frame after the
// interruption makes the camera RUNNING again. Safe on any thread, and done when it returns. The epoch
// alone says that the news is of the session in use, because every run observes its session anew.
- (void)interruptEpoch:(uint64_t)epoch {
    os_unfair_lock_lock(&_lock);
    if (!_demo && _epoch == epoch && [self isLiveLocked]) {
        _feedEpoch++;
        _interrupted = true;
        [self dropPictureLocked];
        [self setStateLocked:GLANCE_CAM_SESSION_STARTING];
    }
    os_unfair_lock_unlock(&_lock);
}

// `session` runs again. Notes the feed as the news arrives, so that an interruption that comes before the
// queues get to it outranks it.
- (void)heardResumeFrom:(AVCaptureSession *)session epoch:(uint64_t)epoch {
    os_unfair_lock_lock(&_lock);
    uint64_t feed = _feedEpoch;
    os_unfair_lock_unlock(&_lock);
    [self heardFrom:session epoch:epoch then:^(GlanceCamera *camera) { [camera resumeEpoch:epoch feed:feed]; }];
}

// On _sessionQueue.
- (void)resumeEpoch:(uint64_t)epoch feed:(uint64_t)feed {
    os_unfair_lock_lock(&_lock);
    bool live = !_demo && _epoch == epoch && _feedEpoch == feed && [self isLiveLocked];
    os_unfair_lock_unlock(&_lock);
    if (!live) return;
    // Behind the frames still waiting there, which are from before the interruption.
    dispatch_async(_captureQueue, ^{ [self takeFramesAgainInFeed:feed]; });
    if (_session.isRunning) return;
    @try {
        [_session startRunning];
    } @catch (NSException *exception) {
        [self failEpoch:epoch text:or_text(exception.reason, @"The camera did not start.")];
    }
}

- (void)takeFramesAgainInFeed:(uint64_t)feed {
    os_unfair_lock_lock(&_lock);
    if (_feedEpoch == feed) _interrupted = false;
    os_unfair_lock_unlock(&_lock);
}

- (void)receivePixels:(CVPixelBufferRef)pixels epoch:(uint64_t)epoch {
    @autoreleasepool {
        os_unfair_lock_lock(&_lock);
        bool current = !_closed && !_demo && _epoch == epoch && !_interrupted && [self isLiveLocked];
        uint64_t feed = _feedEpoch;
        bool frozen = _frozen;
        if (current && frozen) [self setStateLocked:GLANCE_CAM_SESSION_RUNNING];
        os_unfair_lock_unlock(&_lock);
        if (!current || frozen) return;

        GlanceFrame *frame = frame_from_pixel_buffer(pixels);
        if (!frame) return;

        // Freed after the lock is released: it can be eight megabytes.
        GlanceFrame *old = nil;
        os_unfair_lock_lock(&_lock);
        // The feed moves with every new epoch, and when the camera was interrupted during the copy.
        if (!_closed && !_demo && _feedEpoch == feed && [self isLiveLocked]) {
            [self setStateLocked:GLANCE_CAM_SESSION_RUNNING];
            if (!_frozen) {
                old = _raw;
                [self showLocked:frame];
            }
        }
        os_unfair_lock_unlock(&_lock);
        (void)old;
    }
}

- (void)showLocked:(GlanceFrame *)frame {
    _raw = frame;
    _rawEpoch = _feedEpoch;
    [self pictureChangedLocked];
}

- (void)pictureChangedLocked {
    _generation++;
    [self raiseLocked:GLANCE_CAM_EVENT_FRAME];
}

// ---- Permission ----

- (uint32_t)permissionStatus {
    if (self.isDemo) return GLANCE_CAM_PERMISSION_AUTHORIZED;
    uint32_t now = [self readPermission];
    os_unfair_lock_lock(&_lock);
    _permission = now;
    os_unfair_lock_unlock(&_lock);
    if (now != GLANCE_CAM_PERMISSION_AUTHORIZED) [self observeReturns];
    return now;
}

// Asks the system, without a prompt.
- (uint32_t)readPermission {
    // Without the text the app can never be allowed; request_permission says why.
    if (!has_usage_text()) return GLANCE_CAM_PERMISSION_NOT_DETERMINED;
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]) {
        case AVAuthorizationStatusNotDetermined: return GLANCE_CAM_PERMISSION_NOT_DETERMINED;
        case AVAuthorizationStatusRestricted: return GLANCE_CAM_PERMISSION_RESTRICTED;
        case AVAuthorizationStatusDenied: return GLANCE_CAM_PERMISSION_DENIED;
        case AVAuthorizationStatusAuthorized: return GLANCE_CAM_PERMISSION_AUTHORIZED;
    }
    return GLANCE_CAM_PERMISSION_DENIED;
}

// macOS says nothing when the switch in System Settings moves, so look again whenever the person
// comes back to Glance.
- (void)observeReturns {
    os_unfair_lock_lock(&_lock);
    bool wanted = !_closed && !_activeObserver;
    os_unfair_lock_unlock(&_lock);
    if (!wanted) return;

    __weak GlanceCamera *weak = self;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification
                                                                 object:nil
                                                                  queue:NSOperationQueue.mainQueue
                                                             usingBlock:^(NSNotification *note) {
        (void)note;
        [weak recheckPermission];
    }];
    os_unfair_lock_lock(&_lock);
    bool kept = !_closed && !_activeObserver;
    if (kept) _activeObserver = observer;
    os_unfair_lock_unlock(&_lock);
    if (!kept) [NSNotificationCenter.defaultCenter removeObserver:observer];
}

- (void)recheckPermission {
    os_unfair_lock_lock(&_lock);
    bool waiting = !_closed && !_demo && _permission != GLANCE_CAM_PERMISSION_AUTHORIZED;
    os_unfair_lock_unlock(&_lock);
    if (!waiting) return;
    uint32_t now = [self readPermission];
    os_unfair_lock_lock(&_lock);
    if (!_demo && now != _permission) {
        _permission = now;
        [self raiseLocked:GLANCE_CAM_EVENT_PERMISSION];
    }
    os_unfair_lock_unlock(&_lock);
}

- (int32_t)requestPermission {
    if (self.isDemo) return GLANCE_CAM_OK;
    if (!has_usage_text()) return GLANCE_CAM_ERR_NO_USAGE_TEXT;
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusNotDetermined) {
        return GLANCE_CAM_OK;
    }
    __weak GlanceCamera *weak = self;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        (void)granted; // The app reads permission_status when it sees the event.
        [weak permissionAnswered];
    }];
    return GLANCE_CAM_OK;
}

- (void)permissionAnswered {
    os_unfair_lock_lock(&_lock);
    [self raiseLocked:GLANCE_CAM_EVENT_PERMISSION];
    os_unfair_lock_unlock(&_lock);
}

// ---- Devices ----

- (int32_t)indexLocked:(NSString *)uid {
    if (!uid) return -1;
    NSUInteger at = [_devices indexOfObjectPassingTest:^BOOL(GlanceDevice *device, NSUInteger i, BOOL *stop) {
        (void)i;
        (void)stop;
        return [device.uid isEqualToString:uid];
    }];
    return at == NSNotFound ? -1 : (int32_t)at;
}

- (int32_t)activeIndexLocked {
    return [self indexLocked:_activeID];
}

- (uint32_t)deviceCount {
    os_unfair_lock_lock(&_lock);
    uint32_t count = (uint32_t)_devices.count;
    os_unfair_lock_unlock(&_lock);
    return count;
}

// The layout of glance_cam_copy_devices. One lock covers the list and the active camera, and a list is
// never changed once it is in place, so the names, the ids and the active one always belong together.
- (NSData *)packedDevices {
    os_unfair_lock_lock(&_lock);
    NSArray<GlanceDevice *> *devices = _devices;
    int32_t active = [self activeIndexLocked];
    os_unfair_lock_unlock(&_lock);

    NSMutableData *packed = [NSMutableData data];
    append_le(packed, (uint32_t)devices.count);
    append_le(packed, active < 0 ? GLANCE_CAM_NO_DEVICE : (uint32_t)active);
    for (GlanceDevice *device in devices) {
        for (NSString *text in @[ device.uid, device.name ]) {
            NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
            append_le(packed, (uint32_t)utf8.length);
            [packed appendData:utf8];
        }
    }
    return packed;
}

- (uint32_t)refreshDevices {
    if (!self.isDemo && has_usage_text()) [self lookForDevicesWithout:nil repick:false];
    return self.deviceCount;
}

// Reads the cameras and settles which one is active. `gone` was just unplugged and may still be
// listed. `repick` lets the default camera replace one that is missing.
- (void)lookForDevicesWithout:(NSString *)gone repick:(bool)repick {
    [_discovery lock];
    [self observeDevices];
    AVCaptureDeviceDiscoverySession *found =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:camera_types()
                                                               mediaType:AVMediaTypeVideo
                                                                position:AVCaptureDevicePositionUnspecified];
    NSMutableArray<GlanceDevice *> *devices = [NSMutableArray array];
    for (AVCaptureDevice *device in found.devices) {
        if (!device.isConnected || (gone && [device.uniqueID isEqualToString:gone])) continue;
        [devices addObject:[GlanceDevice deviceWithID:device.uniqueID name:device.localizedName]];
    }
    NSString *preferred = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo].uniqueID;

    os_unfair_lock_lock(&_lock);
    if (!_demo && !_closed) {
        int32_t before = [self activeIndexLocked];
        bool changed = ![_devices isEqualToArray:devices];
        _devices = [devices copy];
        bool waiting = _state == GLANCE_CAM_SESSION_DISCONNECTED && !repick;
        if ([self activeIndexLocked] < 0) {
            // An unplugged camera reports ERROR or nothing first, depending on the driver.
            bool lost = _activeID && ([self isLiveLocked] || (gone && [gone isEqualToString:_activeID] && _state == GLANCE_CAM_SESSION_ERROR));
            if (lost) {
                [self dropPictureLocked];
                [self endLocked];
                _wantRunning = true;
                [self setStateLocked:GLANCE_CAM_SESSION_DISCONNECTED];
            } else if (!waiting) {
                _activeID = [self indexLocked:preferred] >= 0 ? preferred : _devices.firstObject.uid;
            }
        }
        if (changed || before != [self activeIndexLocked]) [self raiseLocked:GLANCE_CAM_EVENT_DEVICES];
    }
    os_unfair_lock_unlock(&_lock);
    [_discovery unlock];
}

// With _discovery held.
- (void)observeDevices {
    os_unfair_lock_lock(&_lock);
    bool wanted = !_closed && !_deviceObservers;
    os_unfair_lock_unlock(&_lock);
    if (!wanted) return;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __weak GlanceCamera *weak = self;
    NSArray *observers = @[
        [center addObserverForName:AVCaptureDeviceWasConnectedNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            (void)note;
            [weak devicesMovedWithout:nil];
        }],
        [center addObserverForName:AVCaptureDeviceWasDisconnectedNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            AVCaptureDevice *device = [note.object isKindOfClass:AVCaptureDevice.class] ? note.object : nil;
            [weak devicesMovedWithout:device.uniqueID];
        }],
    ];
    os_unfair_lock_lock(&_lock);
    bool closed = _closed;
    if (!closed) _deviceObservers = observers;
    os_unfair_lock_unlock(&_lock);
    if (closed) {
        for (id observer in observers) [center removeObserver:observer];
    }
}

- (void)devicesMovedWithout:(NSString *)gone {
    dispatch_async(_sessionQueue, ^{
        @autoreleasepool {
            if (self.isDemo) return;
            [self lookForDevicesWithout:gone repick:false];
            // Go on by itself when the camera the app was waiting for is back.
            os_unfair_lock_lock(&self->_lock);
            bool waiting = self->_state == GLANCE_CAM_SESSION_DISCONNECTED || self->_state == GLANCE_CAM_SESSION_NO_CAMERA;
            if (!self->_demo && !self->_closed && self->_wantRunning && waiting && [self activeIndexLocked] >= 0) [self beginLocked];
            os_unfair_lock_unlock(&self->_lock);
        }
    });
}

- (int32_t)selectDeviceWithID:(NSString *)uid {
    if (!self.isDemo && !has_usage_text()) return GLANCE_CAM_ERR_NO_USAGE_TEXT;
    os_unfair_lock_lock(&_lock);
    int32_t result = GLANCE_CAM_ERR_NO_DEVICE;
    if ([self indexLocked:uid] >= 0) {
        result = GLANCE_CAM_OK;
        _frozen = false;
        bool same = [uid isEqualToString:_activeID];
        if (!same) {
            _activeID = [uid copy];
            [self dropPictureLocked];
            [self raiseLocked:GLANCE_CAM_EVENT_DEVICES];
        }
        if (!_demo && _wantRunning && (!same || ![self isLiveLocked])) [self beginLocked];
        if (_demo && !same) {
            [self newEpochLocked];
            if (_state == GLANCE_CAM_SESSION_RUNNING) [self setStateLocked:GLANCE_CAM_SESSION_STARTING];
        }
    }
    os_unfair_lock_unlock(&_lock);
    return result;
}

// ---- Picture controls ----

- (void)setMirrored:(bool)mirrored {
    os_unfair_lock_lock(&_lock);
    bool changed = _mirrored != mirrored;
    _mirrored = mirrored;
    if (changed && _raw) [self pictureChangedLocked];
    os_unfair_lock_unlock(&_lock);
}

- (float)setZoom:(float)zoom {
    os_unfair_lock_lock(&_lock);
    if (!isnan(zoom)) {
        float before = _zoom;
        _zoom = fminf(fmaxf(zoom, GLANCE_CAM_ZOOM_MIN), GLANCE_CAM_ZOOM_MAX);
        if (_raw && (crop_side(_raw->w, before) != crop_side(_raw->w, _zoom) || crop_side(_raw->h, before) != crop_side(_raw->h, _zoom))) {
            [self pictureChangedLocked];
        }
    }
    float now = _zoom;
    os_unfair_lock_unlock(&_lock);
    return now;
}

- (int32_t)setFrozen:(bool)frozen {
    os_unfair_lock_lock(&_lock);
    int32_t result = frozen && !_raw ? GLANCE_CAM_ERR_NO_FRAME : GLANCE_CAM_OK;
    if (result == GLANCE_CAM_OK) _frozen = frozen;
    os_unfair_lock_unlock(&_lock);
    return result;
}

// ---- Pictures out ----

// Nil before the first frame.
- (GlanceLook *)look {
    return [self lookForPhotoOfEpoch:NULL result:NULL];
}

// With `epoch`, nil also unless a photo of that epoch may be taken now. All decided under one lock, so
// that no interruption fits between the check and the picture.
- (GlanceLook *)lookForPhotoOfEpoch:(const uint64_t *)epoch result:(int32_t *)out_result {
    GlanceLook *look = [[GlanceLook alloc] init];
    os_unfair_lock_lock(&_lock);
    look->raw = _raw;
    look->mirrored = _mirrored;
    look->zoom = _zoom;
    look->generation = _generation;
    look->epoch = _rawEpoch;
    bool fresh = !_closed && (_demo || _state == GLANCE_CAM_SESSION_RUNNING) && epoch && _rawEpoch == *epoch && _feedEpoch == *epoch;
    os_unfair_lock_unlock(&_lock);
    int32_t result = !look->raw ? GLANCE_CAM_ERR_NO_FRAME : epoch && !fresh ? GLANCE_CAM_ERR_STALE : GLANCE_CAM_OK;
    if (out_result) *out_result = result;
    return result == GLANCE_CAM_OK ? look : nil;
}

- (uint64_t)generation {
    os_unfair_lock_lock(&_lock);
    uint64_t generation = _generation;
    os_unfair_lock_unlock(&_lock);
    return generation;
}

- (NSData *)capturePNGOfEpoch:(uint64_t)epoch aspect:(float)aspect picture:(GlanceFrame **)out_picture result:(int32_t *)out_result {
    GlanceLook *look = [self lookForPhotoOfEpoch:&epoch result:out_result];
    if (!look) return nil;
    look->aspect = aspect;
    GlanceFrame *picture = picture_from_look(look);
    NSData *png = picture ? png_from_picture(picture) : nil;
    if (!picture || !png) {
        *out_result = [self failWith:@"The photo could not be encoded."];
        return nil;
    }
    os_unfair_lock_lock(&_lock);
    if (!_closed) _lastPhoto = picture;
    os_unfair_lock_unlock(&_lock);
    *out_picture = picture;
    *out_result = GLANCE_CAM_OK;
    return png;
}

// The last photo, so that a thumbnail matches its file while the live picture moves on. Before the
// first photo, the current picture.
- (GlanceFrame *)thumbSource {
    os_unfair_lock_lock(&_lock);
    GlanceFrame *photo = _lastPhoto;
    os_unfair_lock_unlock(&_lock);
    if (photo) return photo;
    GlanceLook *look = self.look;
    return look ? picture_from_look(look) : nil;
}

// ---- Sound ----

- (void)playShutter:(bool)shutter {
    if (self.isDemo) return;
    dispatch_async(_soundQueue, ^{
        @autoreleasepool {
            AVAudioPlayer *player = shutter ? self->_shutterPlayer : self->_tickPlayer;
            if (!player) {
                // Nil when there is no sound hardware, and then there is nothing to do.
                player = [[AVAudioPlayer alloc] initWithData:shutter ? shutter_wav() : tick_wav() error:NULL];
                if (shutter) self->_shutterPlayer = player;
                else self->_tickPlayer = player;
            }
            player.currentTime = 0;
            [player play];
        }
    });
}

// ---- Demo ----

- (void)setDemo:(bool)demo {
    os_unfair_lock_lock(&_lock);
    if (_demo != demo && !_closed) {
        [self endLocked];
        _demo = demo;
        _wantRunning = false;
        [self dropPictureLocked];
        _lastPhoto = nil;
        _lastError = nil;
        _devices = demo ? demo_devices() : @[];
        _activeID = _devices.firstObject.uid;
        [self setStateLocked:GLANCE_CAM_SESSION_IDLE];
        [self raiseLocked:GLANCE_CAM_EVENT_DEVICES];
    }
    os_unfair_lock_unlock(&_lock);
}

- (int32_t)renderDemoWidth:(uint32_t)w height:(uint32_t)h time:(uint64_t)t_ns {
    bool fits = w >= GLANCE_CAM_DEMO_EDGE_MIN && h >= GLANCE_CAM_DEMO_EDGE_MIN && w <= GLANCE_CAM_DEMO_EDGE_MAX &&
                h <= GLANCE_CAM_DEMO_EDGE_MAX && w % 2 == 0 && h % 2 == 0;
    if (!fits || !self.isDemo) return GLANCE_CAM_ERR_INVALID;
    GlanceFrame *frame = render_demo(w, h, t_ns);
    if (!frame) return [self failWith:@"The demo picture could not be drawn."];
    os_unfair_lock_lock(&_lock);
    if (_demo && !_closed && !_frozen) {
        // After a switch, as with real cameras, the first frame says that the camera is on.
        if (_state == GLANCE_CAM_SESSION_STARTING) [self setStateLocked:GLANCE_CAM_SESSION_RUNNING];
        [self showLocked:frame];
    }
    os_unfair_lock_unlock(&_lock);
    return GLANCE_CAM_OK;
}

@end

// ---- Handles and photo tokens ----

@interface GlancePhoto : NSObject {
@public
    NSData *bytes;
    uint64_t owner; // The camera's handle; 0 for a file from the gallery.
}
@end

@implementation GlancePhoto
@end

// Guards the two tables and the counter. Never held while taking a camera's own lock.
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, GlanceCamera *> *g_cameras;
static NSMutableDictionary<NSNumber *, GlancePhoto *> *g_photos;
static uint64_t g_next = 1; // Shared, so a handle is never a token either.

// Blood has no autorelease pool of its own, so every entry point opens one, and this hands back a
// plain +1 reference instead of an autoreleased one.
static GlanceCamera *camera_for(uint64_t cam) __attribute__((ns_returns_retained));
static GlanceCamera *camera_for(uint64_t cam) {
    if (cam == 0) return nil;
    os_unfair_lock_lock(&g_lock);
    GlanceCamera *camera = g_cameras[@(cam)];
    os_unfair_lock_unlock(&g_lock);
    return camera;
}

// With g_lock held.
static uint64_t add_photo_locked(NSData *png, uint64_t owner) {
    GlancePhoto *photo = [[GlancePhoto alloc] init];
    photo->bytes = png;
    photo->owner = owner;
    if (!g_photos) g_photos = [NSMutableDictionary dictionary];
    uint64_t token = g_next++;
    g_photos[@(token)] = photo;
    return token;
}

uint64_t glance_cam_create(void) {
    @autoreleasepool {
        GlanceCamera *camera = [[GlanceCamera alloc] init];
        if (!camera) return 0;
        os_unfair_lock_lock(&g_lock);
        if (!g_cameras) g_cameras = [NSMutableDictionary dictionary];
        uint64_t cam = g_next++;
        g_cameras[@(cam)] = camera;
        os_unfair_lock_unlock(&g_lock);
        return cam;
    }
}

void glance_cam_destroy(uint64_t cam) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_lock);
        GlanceCamera *camera = g_cameras[@(cam)];
        [g_cameras removeObjectForKey:@(cam)];
        if (camera) {
            NSSet *owned = [g_photos keysOfEntriesPassingTest:^BOOL(NSNumber *token, GlancePhoto *photo, BOOL *stop) {
                (void)token;
                (void)stop;
                return photo->owner == cam;
            }];
            [g_photos removeObjectsForKeys:owned.allObjects];
        }
        os_unfair_lock_unlock(&g_lock);
        [camera teardown];
    }
}

int32_t glance_cam_start(uint64_t cam) {
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        return camera ? [camera start] : GLANCE_CAM_ERR_INVALID;
    }
}

void glance_cam_stop(uint64_t cam) {
    @autoreleasepool {
        [camera_for(cam) stop];
    }
}

bool glance_cam_is_running(uint64_t cam) {
    @autoreleasepool {
        return [camera_for(cam) isRunning];
    }
}

uint32_t glance_cam_session_state(uint64_t cam) {
    @autoreleasepool {
        return [camera_for(cam) state];
    }
}

size_t glance_cam_last_error(uint64_t cam, uint8_t *out, size_t out_len) {
    @autoreleasepool {
        return put_text([camera_for(cam) lastError], out, out_len);
    }
}

int32_t glance_cam_wake_fd(uint64_t cam) {
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        return camera ? [camera wakeFD] : -1;
    }
}

uint32_t glance_cam_drain_wake(uint64_t cam) {
    @autoreleasepool {
        return [camera_for(cam) drainWake];
    }
}

uint32_t glance_cam_permission_status(uint64_t cam) {
    @autoreleasepool {
        return [camera_for(cam) permissionStatus];
    }
}

int32_t glance_cam_request_permission(uint64_t cam) {
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        return camera ? [camera requestPermission] : GLANCE_CAM_ERR_INVALID;
    }
}

bool glance_cam_open_privacy_settings(void) {
    @autoreleasepool {
        NSURL *page = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"];
        return page && [NSWorkspace.sharedWorkspace openURL:page];
    }
}

size_t glance_cam_copy_devices(uint64_t cam, uint8_t *out, size_t out_len) {
    @autoreleasepool {
        return put_data([camera_for(cam) packedDevices], out, out_len);
    }
}

int32_t glance_cam_select_device_by_id(uint64_t cam, const uint8_t *id, size_t id_len) {
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        return camera ? [camera selectDeviceWithID:text_from(id, id_len)] : GLANCE_CAM_ERR_INVALID;
    }
}

uint32_t glance_cam_refresh_devices(uint64_t cam) {
    @autoreleasepool {
        return [camera_for(cam) refreshDevices];
    }
}

void glance_cam_set_mirrored(uint64_t cam, bool mirrored) {
    @autoreleasepool {
        [camera_for(cam) setMirrored:mirrored];
    }
}

float glance_cam_set_zoom(uint64_t cam, float zoom) {
    @autoreleasepool {
        return [camera_for(cam) setZoom:zoom];
    }
}

int32_t glance_cam_set_frozen(uint64_t cam, bool frozen) {
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        return camera ? [camera setFrozen:frozen] : GLANCE_CAM_ERR_INVALID;
    }
}

uint64_t glance_cam_frame_generation(uint64_t cam) {
    @autoreleasepool {
        return [camera_for(cam) generation];
    }
}

int32_t glance_cam_frame_dims(uint64_t cam, uint32_t *out_w, uint32_t *out_h) {
    put_u32(out_w, 0);
    put_u32(out_h, 0);
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        if (!camera) return GLANCE_CAM_ERR_INVALID;
        GlanceLook *look = [camera look];
        if (!look) return GLANCE_CAM_ERR_NO_FRAME;
        uint32_t w, h;
        look_size(look, &w, &h);
        put_u32(out_w, w);
        put_u32(out_h, h);
        return GLANCE_CAM_OK;
    }
}

int32_t glance_cam_copy_frame_bgra(uint64_t cam, uint8_t *dst, size_t dst_len, uint32_t stride,
                                   uint32_t *out_w, uint32_t *out_h, uint64_t *out_generation,
                                   uint64_t *out_epoch) {
    put_u32(out_w, 0);
    put_u32(out_h, 0);
    put_u64(out_generation, 0);
    put_u64(out_epoch, 0);
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        if (!camera) return GLANCE_CAM_ERR_INVALID;
        GlanceLook *look = [camera look];
        if (!look) return GLANCE_CAM_ERR_NO_FRAME;
        uint32_t w, h;
        look_size(look, &w, &h);
        size_t row = stride == 0 ? (size_t)w * 4 : stride;
        if (row % 4 != 0 || row < (size_t)w * 4) return GLANCE_CAM_ERR_INVALID;
        put_u32(out_w, w);
        put_u32(out_h, h);
        put_u64(out_generation, look->generation);
        put_u64(out_epoch, look->epoch);
        if (!dst || dst_len < bytes_needed(w, h, row)) return GLANCE_CAM_ERR_BUFFER_TOO_SMALL;
        return draw_look(look, dst, row) ? GLANCE_CAM_OK : [camera failWith:@"The picture could not be copied."];
    }
}

int32_t glance_cam_capture_png(uint64_t cam, uint64_t epoch, float aspect, uint64_t *out_token,
                               uint64_t *out_len, uint32_t *out_w, uint32_t *out_h) {
    put_u64(out_token, 0);
    put_u64(out_len, 0);
    put_u32(out_w, 0);
    put_u32(out_h, 0);
    if (!out_token) return GLANCE_CAM_ERR_INVALID;
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        if (!camera) return GLANCE_CAM_ERR_INVALID;
        GlanceFrame *picture = nil;
        int32_t result = GLANCE_CAM_ERR_FAILED;
        NSData *png = [camera capturePNGOfEpoch:epoch aspect:aspect picture:&picture result:&result];
        if (!png) return result;
        os_unfair_lock_lock(&g_lock);
        // Destroyed meanwhile: nobody would free the token.
        uint64_t token = g_cameras[@(cam)] ? add_photo_locked(png, cam) : 0;
        os_unfair_lock_unlock(&g_lock);
        if (token == 0) return GLANCE_CAM_ERR_INVALID;
        put_u64(out_token, token);
        put_u64(out_len, png.length);
        put_u32(out_w, picture->w);
        put_u32(out_h, picture->h);
        return GLANCE_CAM_OK;
    }
}

size_t glance_cam_copy_bytes(uint64_t token, uint8_t *dst, size_t dst_len) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_lock);
        GlancePhoto *photo = g_photos[@(token)];
        os_unfair_lock_unlock(&g_lock);
        if (!photo || !dst || dst_len < photo->bytes.length) return 0;
        memcpy(dst, photo->bytes.bytes, photo->bytes.length);
        return photo->bytes.length;
    }
}

void glance_cam_free_bytes(uint64_t token) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_lock);
        [g_photos removeObjectForKey:@(token)];
        os_unfair_lock_unlock(&g_lock);
    }
}

int32_t glance_cam_copy_thumb_rgba(uint64_t cam, uint32_t max_edge, uint8_t *dst, size_t dst_len,
                                   uint32_t *out_w, uint32_t *out_h) {
    put_u32(out_w, 0);
    put_u32(out_h, 0);
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        if (!camera) return GLANCE_CAM_ERR_INVALID;
        GlanceFrame *source = [camera thumbSource];
        if (!source) return GLANCE_CAM_ERR_NO_FRAME;
        uint32_t w = source->w, h = source->h;
        (void)fit_edge(max_edge, &w, &h);
        put_u32(out_w, w);
        put_u32(out_h, h);
        if (!dst || dst_len < (size_t)w * h * 4) return GLANCE_CAM_ERR_BUFFER_TOO_SMALL;
        vImage_Buffer from = source.buffer;
        vImage_Buffer to = { .data = dst, .height = h, .width = w, .rowBytes = (size_t)w * 4 };
        const uint8_t bgra_to_rgba[4] = { 2, 1, 0, 3 };
        vImage_Error err = vImageScale_ARGB8888(&from, &to, NULL, kvImageHighQualityResampling);
        if (err == kvImageNoError) err = vImagePermuteChannels_ARGB8888(&to, &to, bgra_to_rgba, kvImageNoFlags);
        if (err == kvImageNoError) err = vImageOverwriteChannelsWithScalar_ARGB8888(255, &to, &to, 0x1, kvImageNoFlags);
        return err == kvImageNoError ? GLANCE_CAM_OK : [camera failWith:@"The thumbnail could not be made."];
    }
}

size_t glance_cam_local_timestamp(uint8_t *out, size_t out_len) {
    char text[32];
    size_t len = format_stamp(time(NULL), text, sizeof text);
    if (len > 0 && out && out_len >= len) memcpy(out, text, len);
    return len;
}

int32_t glance_cam_publish_exclusive(const uint8_t *from, size_t from_len, const uint8_t *to, size_t to_len) {
    @autoreleasepool {
        NSString *source = text_from(from, from_len);
        NSString *target = text_from(to, to_len);
        if (source.length == 0 || target.length == 0) return EINVAL;
        return renamex_np(source.UTF8String, target.UTF8String, RENAME_EXCL) == 0 ? 0 : errno;
    }
}

int32_t glance_cam_trash_file(const uint8_t *path, size_t path_len) {
    @autoreleasepool {
        NSString *text = text_from(path, path_len);
        if (text.length == 0) return EINVAL;
        NSError *error = nil;
        if ([NSFileManager.defaultManager trashItemAtURL:[NSURL fileURLWithPath:text] resultingItemURL:NULL error:&error]) return 0;
        for (NSError *cause = error; cause; cause = cause.userInfo[NSUnderlyingErrorKey]) {
            if ([cause.domain isEqualToString:NSPOSIXErrorDomain] && cause.code > 0) return (int32_t)cause.code;
            if (![cause.domain isEqualToString:NSCocoaErrorDomain]) continue;
            if (cause.code == NSFileNoSuchFileError || cause.code == NSFileReadNoSuchFileError) return ENOENT;
            if (cause.code == NSFileWriteNoPermissionError) return EACCES;
        }
        return EIO;
    }
}

// ---- Gallery ----

// Nil unless it is text that can name a file.
static NSString *path_from(const uint8_t *utf8, size_t len) {
    if (!utf8 || len == 0 || memchr(utf8, 0, len)) return nil;
    return text_from(utf8, len);
}

// Null unless `path` is a file, or a link to one, that ImageIO knows. Opening a pipe would never return.
static CGImageSourceRef create_source(NSString *path) CF_RETURNS_RETAINED {
    struct stat info;
    if (stat(path.UTF8String, &info) != 0 || !S_ISREG(info.st_mode)) return NULL;
    NSDictionary *options = @{ (__bridge id)kCGImageSourceShouldCache : @NO };
    return CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path isDirectory:NO],
                                      (__bridge CFDictionaryRef)options);
}

static uint32_t positive_u32(id number) {
    if (![number isKindOfClass:NSNumber.class]) return 0;
    long long value = [(NSNumber *)number longLongValue];
    return value > 0 && value <= UINT32_MAX ? (uint32_t)value : 0;
}

// The picture's size as shown, after its EXIF orientation, from the header alone.
static bool read_header(CGImageSourceRef source, uint32_t *out_w, uint32_t *out_h, uint32_t *out_orientation) {
    NSDictionary *about = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    uint32_t w = positive_u32(about[(__bridge id)kCGImagePropertyPixelWidth]);
    uint32_t h = positive_u32(about[(__bridge id)kCGImagePropertyPixelHeight]);
    if (w == 0 || h == 0) return false;
    uint32_t orientation = positive_u32(about[(__bridge id)kCGImagePropertyOrientation]);
    if (orientation < 1 || orientation > 8) orientation = 1;
    *out_w = orientation >= 5 ? h : w;
    *out_h = orientation >= 5 ? w : h;
    *out_orientation = orientation;
    return true;
}

static bool is_transparent(CGImageRef image) {
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    return alpha != kCGImageAlphaNone && alpha != kCGImageAlphaNoneSkipFirst && alpha != kCGImageAlphaNoneSkipLast;
}

// An empty sRGB canvas of RGBA bytes, over `px` or memory of its own when that is null.
static CGContextRef create_canvas(void *px, uint32_t w, uint32_t h, CGImageAlphaInfo alpha) CF_RETURNS_RETAINED {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo layout = (CGBitmapInfo)((uint32_t)alpha | (uint32_t)kCGBitmapByteOrder32Big);
    CGContextRef canvas = CGBitmapContextCreate(px, w, h, 8, (size_t)w * 4, srgb, layout);
    CGColorSpaceRelease(srgb);
    if (canvas) CGContextSetInterpolationQuality(canvas, kCGInterpolationHigh);
    return canvas;
}

// Places the unit square, where an image is drawn, so that a picture with this EXIF orientation fills
// `w` x `h` upright. Core Graphics counts y from the bottom.
static CGAffineTransform upright(uint32_t orientation, CGFloat w, CGFloat h) {
    switch (orientation) {
        case 2: return CGAffineTransformMake(-w, 0, 0, h, w, 0);  // Mirrored.
        case 3: return CGAffineTransformMake(-w, 0, 0, -h, w, h); // Upside down.
        case 4: return CGAffineTransformMake(w, 0, 0, -h, 0, h);
        case 5: return CGAffineTransformMake(0, -h, -w, 0, w, h);
        case 6: return CGAffineTransformMake(0, -h, w, 0, 0, h);  // Its top is on the right.
        case 7: return CGAffineTransformMake(0, h, w, 0, 0, 0);
        case 8: return CGAffineTransformMake(0, h, -w, 0, w, 0);  // Its top is on the left.
        default: return CGAffineTransformMake(w, 0, 0, h, 0, 0);
    }
}

@interface GlanceFile : NSObject {
@public
    NSString *name;
    struct timespec changed;        // Its contents.
    struct timespec status_changed; // Also its name or anything else about it; nobody can set this one back.
    uint64_t size;
    ino_t inode;
    dev_t disk;
    uint32_t w, h; // As shown; 0 x 0 when it does not read as a picture.
}
@end

@implementation GlanceFile

- (NSComparisonResult)compareNewestFirst:(GlanceFile *)other {
    if (changed.tv_sec != other->changed.tv_sec) return changed.tv_sec > other->changed.tv_sec ? NSOrderedAscending : NSOrderedDescending;
    if (changed.tv_nsec != other->changed.tv_nsec) return changed.tv_nsec > other->changed.tv_nsec ? NSOrderedAscending : NSOrderedDescending;
    return [other->name compare:name options:NSLiteralSearch];
}

// Whether `other`, of the same name, is the same file with nothing written to it since.
- (bool)isUnchanged:(GlanceFile *)other {
    return disk == other->disk && inode == other->inode && size == other->size && changed.tv_sec == other->changed.tv_sec &&
           changed.tv_nsec == other->changed.tv_nsec && status_changed.tv_sec == other->status_changed.tv_sec &&
           status_changed.tv_nsec == other->status_changed.tv_nsec;
}

// All that isUnchanged compares, as one number. Never 0.
- (uint64_t)revision {
    const uint64_t parts[] = {
        (uint64_t)disk, (uint64_t)inode, size, (uint64_t)changed.tv_sec, (uint64_t)changed.tv_nsec,
        (uint64_t)status_changed.tv_sec, (uint64_t)status_changed.tv_nsec,
    };
    const uint64_t hash = hash_bytes(kHashStart, parts, sizeof parts);
    return hash ? hash : 1;
}

@end

// The files in `folder`, which ends in a slash, that are named like pictures.
static NSArray<GlanceFile *> *files_named_like_pictures(NSString *folder) {
    NSSet<NSString *> *kinds = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"heic", @"webp", nil];
    NSMutableArray<GlanceFile *> *files = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:NULL]) {
        if ([name hasPrefix:@"."] || ![kinds containsObject:name.pathExtension.lowercaseString]) continue;
        struct stat info;
        if (lstat([folder stringByAppendingString:name].UTF8String, &info) != 0 || !S_ISREG(info.st_mode)) continue;
        if (info.st_flags & (UF_HIDDEN | SF_DATALESS)) continue;
        GlanceFile *file = [[GlanceFile alloc] init];
        file->name = name;
        file->changed = info.st_mtimespec;
        file->status_changed = info.st_ctimespec;
        file->size = info.st_size > 0 ? (uint64_t)info.st_size : 0;
        file->inode = info.st_ino;
        file->disk = info.st_dev;
        [files addObject:file];
    }
    return files;
}

// The folder listed last and its files by name, so that listing it again reads only the headers of files
// that are new or have changed. Guarded by `g_lock`.
static NSString *g_listed_folder;
static NSDictionary<NSString *, GlanceFile *> *g_listed_files;

// The pictures in `folder`, which ends in a slash, newest first.
static NSArray<GlanceFile *> *picture_files(NSString *folder) {
    NSArray<GlanceFile *> *files = files_named_like_pictures(folder);
    os_unfair_lock_lock(&g_lock);
    NSDictionary<NSString *, GlanceFile *> *known = [folder isEqualToString:g_listed_folder] ? g_listed_files : nil;
    os_unfair_lock_unlock(&g_lock);
    NSMutableArray<GlanceFile *> *unread = [NSMutableArray array];
    NSMutableDictionary<NSString *, GlanceFile *> *by_name = [NSMutableDictionary dictionaryWithCapacity:files.count];
    for (GlanceFile *file in files) {
        GlanceFile *before = known[file->name];
        if (before && before->w > 0 && [file isUnchanged:before]) {
            file->w = before->w;
            file->h = before->h;
        } else {
            [unread addObject:file];
        }
        by_name[file->name] = file;
    }
    // On all cores, because a folder can hold thousands. Each file is written to by one of them only.
    dispatch_apply(unread.count, DISPATCH_APPLY_AUTO, ^(size_t i) {
        @autoreleasepool {
            GlanceFile *file = unread[i];
            CGImageSourceRef source = create_source([folder stringByAppendingString:file->name]);
            if (!source) return;
            uint32_t w, h, orientation;
            if (read_header(source, &w, &h, &orientation)) {
                file->w = w;
                file->h = h;
            }
            CFRelease(source);
        }
    });
    os_unfair_lock_lock(&g_lock);
    g_listed_folder = folder;
    g_listed_files = by_name;
    os_unfair_lock_unlock(&g_lock);

    NSMutableArray<GlanceFile *> *pictures = [NSMutableArray arrayWithCapacity:files.count];
    for (GlanceFile *file in files) {
        if (file->w > 0) [pictures addObject:file];
    }
    [pictures sortUsingSelector:@selector(compareNewestFirst:)];
    return pictures;
}

static void append_text(NSMutableData *data, NSString *text) {
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    append_le(data, (uint32_t)utf8.length);
    [data appendData:utf8];
}

// Appends `file` as scan_folder writes it.
static void append_file(NSMutableData *data, GlanceFile *file, NSString *folder) {
    char stamp[32];
    if (format_stamp(file->changed.tv_sec, stamp, sizeof stamp) == 0) strlcpy(stamp, "unknown", sizeof stamp);
    append_le64(data, file->size);
    append_le64(data, [file revision]);
    append_le(data, file->w);
    append_le(data, file->h);
    append_text(data, [folder stringByAppendingString:file->name]);
    append_text(data, file->name);
    append_text(data, @(stamp));
}

// The revision of the list `pictures`: 0 when it is empty, and never otherwise.
static uint64_t folder_revision(NSArray<GlanceFile *> *pictures) {
    if (pictures.count == 0) return 0;
    uint64_t hash = kHashStart;
    for (GlanceFile *file in pictures) {
        NSData *name = [file->name dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
        // The length keeps the end of a name apart from what follows it.
        const uint64_t len = name.length, revision = [file revision];
        hash = hash_bytes(hash, &len, sizeof len);
        hash = hash_bytes(hash, name.bytes, name.length);
        hash = hash_bytes(hash, &revision, sizeof revision);
    }
    return hash ? hash : 1;
}

size_t glance_cam_scan_folder(const uint8_t *dir, size_t dir_len, uint32_t offset, uint32_t limit,
                              uint32_t *out_total, uint64_t *out_folder_rev, uint8_t *out, size_t out_len) {
    put_u32(out_total, 0);
    put_u64(out_folder_rev, 0);
    @autoreleasepool {
        NSString *folder = path_from(dir, dir_len);
        if (!folder) return 0;
        // The paths are spelled as Glance spells those of its own photos.
        while ([folder hasSuffix:@"/"]) folder = [folder substringToIndex:folder.length - 1];
        folder = [folder stringByAppendingString:@"/"];
        NSArray<GlanceFile *> *pictures = picture_files(folder);
        const uint32_t total = (uint32_t)MIN(pictures.count, UINT32_MAX);
        put_u32(out_total, total);
        put_u64(out_folder_rev, folder_revision(pictures));
        if (offset >= total || limit == 0) return 0;
        const uint32_t count = MIN(limit, total - offset);
        NSMutableData *page = [NSMutableData data];
        append_le(page, count);
        for (GlanceFile *file in [pictures subarrayWithRange:NSMakeRange(offset, count)]) append_file(page, file, folder);
        return put_data(page, out, out_len);
    }
}

int32_t glance_cam_load_image_rgba(const uint8_t *path, size_t path_len, uint32_t max_edge, uint8_t *dst,
                                   size_t dst_len, uint32_t *out_w, uint32_t *out_h) {
    put_u32(out_w, 0);
    put_u32(out_h, 0);
    @autoreleasepool {
        NSString *file = path_from(path, path_len);
        if (!file) return GLANCE_CAM_ERR_INVALID;
        CGImageSourceRef source = create_source(file);
        if (!source) return GLANCE_CAM_ERR_FAILED;
        uint32_t w, h, orientation;
        if (!read_header(source, &w, &h, &orientation)) {
            CFRelease(source);
            return GLANCE_CAM_ERR_FAILED;
        }
        const uint32_t edge = fit_edge(max_edge, &w, &h);
        const size_t needed = (size_t)w * h * 4; // At most THUMB_EDGE_MAX squared.
        if (!dst || dst_len < needed) {
            CFRelease(source);
            put_u32(out_w, w);
            put_u32(out_h, h);
            return GLANCE_CAM_ERR_BUFFER_TOO_SMALL;
        }
        NSDictionary *options = @{
            (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
            (__bridge id)kCGImageSourceCreateThumbnailWithTransform : @YES,
            (__bridge id)kCGImageSourceThumbnailMaxPixelSize : @(edge),
        };
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        CFRelease(source);
        if (!image) return GLANCE_CAM_ERR_FAILED;
        const bool transparent = is_transparent(image);
        // The canvas only adds to what is there.
        memset(dst, 0, needed);
        CGContextRef canvas = create_canvas(dst, w, h, kCGImageAlphaPremultipliedLast);
        // ImageIO rounds the shorter side its own way, so this may stretch it by a pixel.
        if (canvas) CGContextDrawImage(canvas, CGRectMake(0, 0, w, h), image);
        bool ok = canvas != NULL;
        CGContextRelease(canvas);
        CGImageRelease(image);
        // A canvas can't hold straight alpha, which is what the window takes.
        vImage_Buffer px = { .data = dst, .height = h, .width = w, .rowBytes = (size_t)w * 4 };
        if (ok && transparent) ok = vImageUnpremultiplyData_RGBA8888(&px, &px, kvImageNoFlags) == kvImageNoError;
        if (!ok) return GLANCE_CAM_ERR_FAILED;
        put_u32(out_w, w);
        put_u32(out_h, h);
        return GLANCE_CAM_OK;
    }
}

int32_t glance_cam_load_image_png(const uint8_t *path, size_t path_len, uint64_t *out_token, uint64_t *out_len) {
    put_u64(out_token, 0);
    put_u64(out_len, 0);
    @autoreleasepool {
        NSString *file = path_from(path, path_len);
        if (!file || !out_token) return GLANCE_CAM_ERR_INVALID;
        CGImageSourceRef source = create_source(file);
        if (!source) return GLANCE_CAM_ERR_FAILED;
        uint32_t w, h, orientation;
        bool fits = read_header(source, &w, &h, &orientation) && w <= kRawEdgeMax && h <= kRawEdgeMax;
        CGImageRef stored = fits ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
        CFRelease(source);
        if (!stored) return GLANCE_CAM_ERR_FAILED;
        CGContextRef canvas = create_canvas(NULL, w, h, is_transparent(stored) ? kCGImageAlphaPremultipliedLast : kCGImageAlphaNoneSkipLast);
        if (canvas) {
            CGContextConcatCTM(canvas, upright(orientation, w, h));
            CGContextDrawImage(canvas, CGRectMake(0, 0, 1, 1), stored);
        }
        CGImageRelease(stored);
        CGImageRef turned = canvas ? CGBitmapContextCreateImage(canvas) : NULL;
        NSData *png = png_from_image(turned);
        CGImageRelease(turned);
        CGContextRelease(canvas);
        if (!png) return GLANCE_CAM_ERR_FAILED;
        os_unfair_lock_lock(&g_lock);
        uint64_t token = add_photo_locked(png, 0);
        os_unfair_lock_unlock(&g_lock);
        put_u64(out_token, token);
        put_u64(out_len, png.length);
        return GLANCE_CAM_OK;
    }
}

void glance_cam_play_shutter_sound(uint64_t cam) {
    @autoreleasepool {
        [camera_for(cam) playShutter:true];
    }
}

void glance_cam_play_tick_sound(uint64_t cam) {
    @autoreleasepool {
        [camera_for(cam) playShutter:false];
    }
}

void glance_cam_set_demo_mode(uint64_t cam, bool enabled) {
    @autoreleasepool {
        [camera_for(cam) setDemo:enabled];
    }
}

int32_t glance_cam_render_demo_frame(uint64_t cam, uint32_t w, uint32_t h, uint64_t t_ns) {
    @autoreleasepool {
        GlanceCamera *camera = camera_for(cam);
        return camera ? [camera renderDemoWidth:w height:h time:t_ns] : GLANCE_CAM_ERR_INVALID;
    }
}
