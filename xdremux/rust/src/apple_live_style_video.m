#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Vision/Vision.h>
#include <stdbool.h>
#include <stdio.h>

typedef struct {
    int64_t value;
    int32_t scale;
} FrameTime;

// Vision sees the visible, upright frame. The MOV retains the original matrix.
typedef struct {
    uint32_t left, top, width, height;
    uint32_t orientation;
    uint32_t maskWidth, maskHeight;
} VisionConfig;

typedef struct {
    float box[4], confidence, pose[3];
    bool hasPose;
} Face;

typedef struct {
    const Face *faces;
    size_t count;
    const uint8_t *person, *skin, *sky;
} FrameAnalysis;

typedef bool (*ReceiveFrame)(void *context, FrameTime time, const float *rgba,
                             const FrameAnalysis *analysis);

// Match the matte raster's top-left pixel centers. Vision can return L8 or
// one-component float masks, each with its own padded stride.
static NSData *read_mask(CVPixelBufferRef buffer, VisionConfig config) {
    OSType format = CVPixelBufferGetPixelFormatType(buffer);
    if (format != kCVPixelFormatType_OneComponent8 && format != kCVPixelFormatType_OneComponent32Float)
        return nil;
    size_t w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer);
    size_t width = config.maskWidth, height = config.maskHeight;
    NSMutableData *data = [NSMutableData dataWithLength:width * height];
    uint8_t *pixels = data.mutableBytes;
    if (CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess)
        return nil;
    const uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (size_t y = 0; y < height; y++) {
        const uint8_t *row = base + (y * h + h / 2) / height * stride;
        for (size_t x = 0; x < width; x++) {
            size_t col = (x * w + w / 2) / width;
            pixels[y * width + x] = format == kCVPixelFormatType_OneComponent8
                ? row[col] : (uint8_t)lrintf(fminf(1, fmaxf(0, ((const float *)row)[col])) * 255);
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return data;
}

// Run each segmentation request independently, as in the still texture
// adapter. Mixed Vision segmentation requests may share incompatible models.
static NSData *segment(CGImageRef frame, VisionConfig config, VNRequest *request, NSString *feature) {
    if (!request) return nil;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:frame options:@{}];
    if (![handler performRequests:@[request] error:NULL]) return nil;
    for (VNObservation *observation in request.results) {
        if (![observation isKindOfClass:VNPixelBufferObservation.class]) continue;
        VNPixelBufferObservation *mask = (VNPixelBufferObservation *)observation;
        if (!feature || [feature isEqual:mask.featureName]) {
            return read_mask(mask.pixelBuffer, config);
        }
    }
    return nil;
}

static NSString *observe_frame(CIContext *ci, CIImage *image, VisionConfig config,
                               ReceiveFrame receive, void *context, FrameTime time,
                               const float *rgba) {
    // CIImage uses bottom-left coordinates. Restrict the inference image to
    // the clean aperture before applying the rotation and any reflection.
    CGRect crop = CGRectMake(config.left, image.extent.size.height - config.top - config.height,
                             config.width, config.height);
    image = [[image imageByCroppingToRect:crop] imageByApplyingOrientation:config.orientation];
    CGFloat ratio = MIN(1.0, 640.0 / MAX(config.width, config.height));
    image = [image imageByApplyingTransform:CGAffineTransformMakeScale(ratio, ratio)];
    CGImageRef frame = [ci createCGImage:image fromRect:image.extent];
    if (!frame) return @"cannot render the visible video frame for Vision";
    @try {
        VNDetectFaceRectanglesRequest *faces = [VNDetectFaceRectanglesRequest new];
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:frame options:@{}];
        NSError *error = nil;
        if (![handler performRequests:@[faces] error:&error]) {
            return [NSString stringWithFormat:@"Vision face detection failed: %@", error.localizedDescription];
        }
        // A new handler for each frame prevents an old face from surviving
        // a cut or occlusion. An empty result is a successful observation.
        __attribute__((objc_precise_lifetime)) NSMutableData *boxes = [NSMutableData dataWithLength:faces.results.count * sizeof(Face)];
        Face *items = boxes.mutableBytes;
        size_t count = 0;
        for (VNFaceObservation *face in faces.results) {
            CGRect box = CGRectIntersection(face.boundingBox, CGRectMake(0, 0, 1, 1));
            if (CGRectIsEmpty(box)) continue;
            Face detection = {
                .box = {box.origin.x, 1.0 - CGRectGetMaxY(box), box.size.width, box.size.height},
                .confidence = face.confidence,
            };
            if (face.pitch && face.yaw && face.roll) {
                detection.hasPose = true;
                detection.pose[0] = face.pitch.floatValue * 180 / M_PI;
                detection.pose[1] = face.yaw.floatValue * 180 / M_PI;
                detection.pose[2] = face.roll.floatValue * 180 / M_PI;
            }
            items[count++] = detection;
        }
        // The synchronous Rust callback borrows these buffers only until it returns.
        __attribute__((objc_precise_lifetime)) NSData *person = nil;
        __attribute__((objc_precise_lifetime)) NSData *skin = nil;
        __attribute__((objc_precise_lifetime)) NSData *sky = nil;
        if (config.maskWidth) {
            VNGeneratePersonSegmentationRequest *people = [VNGeneratePersonSegmentationRequest new];
            people.qualityLevel = VNGeneratePersonSegmentationRequestQualityLevelAccurate;
            people.outputPixelFormat = kCVPixelFormatType_OneComponent8;
            person = segment(frame, config, people, nil);
#if TARGET_OS_OSX
            skin = segment(frame, config, [NSClassFromString(@"VNGenerateHumanAttributesSegmentationRequest") new],
                           @"human_attribute_skin");
            sky = segment(frame, config, [NSClassFromString(@"VNGenerateSkySegmentationRequest") new], nil);
#endif
        }
        FrameAnalysis analysis = {
            .faces = items, .count = count,
            .person = person.bytes, .skin = skin.bytes, .sky = sky.bytes,
        };
        if (!receive(context, time, rgba, &analysis)) return @"could not record video frame";
        return nil;
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"Vision video observation failed: %@", exception.reason];
    } @finally {
        CGImageRelease(frame);
    }
}

static FrameTime frame_time(CMTime time) {
    return (FrameTime){time.value, CMTIME_IS_NUMERIC(time) ? time.timescale : 0};
}

static NSString *decode_frames(NSURL *url, int32_t track_id, uint32_t width, uint32_t height,
                               VisionConfig config, ReceiveFrame receive, void *context, FrameTime *end) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    AVAssetTrack *track = [asset trackWithTrackID:track_id];
    if (![track.mediaType isEqualToString:AVMediaTypeVideo]) {
        return @"primary video track is unavailable";
    }
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (!reader) return error.localizedDescription ?: @"cannot create video reader";

    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc]
        initWithTrack:track outputSettings:@{(NSString *)kCVPixelBufferPixelFormatTypeKey:
                                                @(kCVPixelFormatType_64RGBAHalf)}];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) return @"cannot attach the video decoder";
    [reader addOutput:output];

    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    if (!space) return @"extended linear Rec.2020 is unavailable";
    CIContext *ci = [CIContext contextWithOptions:@{
        kCIContextWorkingColorSpace: (__bridge id)space,
        kCIContextCacheIntermediates: @NO,
    }];
    size_t row_bytes = width * 4 * sizeof(float);
    NSMutableData *bitmap = [NSMutableData dataWithLength:row_bytes * height];
    NSString *failure = nil;
    if (![reader startReading]) {
        failure = reader.error.localizedDescription ?: @"video decoder did not start";
    } else {
        for (;;) {
            @autoreleasepool {
                CMSampleBufferRef sample = [output copyNextSampleBuffer];
                if (!sample) break;
                CMTime timestamp = CMSampleBufferGetPresentationTimeStamp(sample);
                // AVAssetReader can emit a synthetic image for an empty edit.
                if (CMTIME_IS_NUMERIC(timestamp) && [track segmentForTrackTime:timestamp].isEmpty) {
                    CFRelease(sample);
                    continue;
                }
                FrameTime time = frame_time(timestamp);
                CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
                if (pixels && time.scale > 0) {
                    // Keep coded orientation. The MOV carries the display transform.
                    CIImage *image = [CIImage imageWithCVPixelBuffer:pixels];
                    CGRect extent = image.extent;
                    if (CGRectIsNull(extent) || CGRectIsEmpty(extent) || CGRectIsInfinite(extent) ||
                        CGRectGetWidth(extent) < 1.0 || CGRectGetHeight(extent) < 1.0) {
                        failure = @"video decoder returned a frame with an invalid extent";
                    } else {
                        image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(
                            -CGRectGetMinX(extent), -CGRectGetMinY(extent))];
                        CIImage *source = image;
                        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(
                            width / CGRectGetWidth(extent), height / CGRectGetHeight(extent))];
                        [ci render:image toBitmap:bitmap.mutableBytes rowBytes:row_bytes
                            bounds:CGRectMake(0, 0, width, height) format:kCIFormatRGBAf colorSpace:space];
                        if (config.orientation) {
                            failure = observe_frame(ci, source, config, receive, context, time, bitmap.bytes);
                        } else if (!receive(context, time, bitmap.bytes, NULL)) {
                            failure = @"could not record video frame";
                        }
                    }
                } else {
                    failure = @"video decoder returned a frame without pixels or a presentation time";
                }
                CFRelease(sample);
                if (failure) {
                    [reader cancelReading];
                    break;
                }
            }
        }
        if (!failure && reader.status != AVAssetReaderStatusCompleted) {
            failure = reader.error.localizedDescription ?: @"video decoder did not finish";
        }
    }
    *end = frame_time(CMTimeRangeGetEnd(track.timeRange));
    CGColorSpaceRelease(space);
    return failure;
}

// The pairing entry point has the finished MOV in memory. AVAssetReader takes
// a file URL, so stage it in a per-call directory for the duration of decoding.
bool xdremux_observe_live_style_video(const uint8_t *movie, size_t size, int32_t track_id,
                                    uint32_t width, uint32_t height, VisionConfig config,
                                    ReceiveFrame receive,
                                    void *context, FrameTime *end, char *error, size_t error_size) {
    @autoreleasepool {
        NSFileManager *files = NSFileManager.defaultManager;
        NSURL *directory = [files.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString
                                                                      isDirectory:YES];
        NSError *file_error = nil;
        if (![files createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:nil
                                  error:&file_error]) {
            if (error && error_size > 0) {
                snprintf(error, error_size, "%s",
                         file_error.localizedDescription.UTF8String ?: "cannot create staging directory");
            }
            return false;
        }
        NSURL *url = [directory URLByAppendingPathComponent:@"paired.mov"];
        NSData *bytes = [NSData dataWithBytesNoCopy:(void *)movie length:size freeWhenDone:NO];
        NSString *failure = [bytes writeToURL:url options:0 error:&file_error]
            ? decode_frames(url, track_id, width, height, config, receive, context, end)
            : (file_error.localizedDescription ?: @"cannot write staged movie");
        [files removeItemAtURL:directory error:NULL];
        if (failure && error && error_size > 0) {
            snprintf(error, error_size, "%s", failure.UTF8String ?: "video decode failed");
        }
        return failure == nil;
    }
}
