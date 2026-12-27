// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), XDStylesNative/LivePhotoVideo.m.
#import "xdremux_texture.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <dlfcn.h>

@interface NSObject (XDLiveStyleVideoSPI)
+ (CGSize)hardwareStyleEngineCoefficientPixelBufferSizeForUseCase:(NSUInteger)useCase;
- (instancetype)initWithOptionalMetalCommandQueue:(id)queue
                                          useCase:(NSUInteger)useCase
                                   processingType:(NSUInteger)type
                   optionalExternalMemoryResource:(id)resource;
- (uint32_t)coefficientsPixelBufferPixelFormat;
- (int)computeOriginalUnstyledPixelBufferFrom:(CVPixelBufferRef)source
                     inputDeltaMapPixelBuffer:(CVPixelBufferRef)delta
                 inputCoefficientsPixelBuffer:(CVPixelBufferRef)coeff
                    outputUnstyledPixelBuffer:(CVPixelBufferRef)output;
@end

static void RequireVideo(BOOL condition, NSString *message) {
    if (!condition)
        @throw [NSException exceptionWithName:@"XDLiveStyleVideo" reason:message userInfo:nil];
}

static NSDictionary *VideoTime(CMTime time) {
    RequireVideo(CMTIME_IS_NUMERIC(time) && time.timescale > 0 && time.epoch == 0,
                 @"Video operation returned an invalid timestamp");
    return @{@"value" : @(time.value), @"scale" : @(time.timescale)};
}

static CMFormatDescriptionRef Format(AVAssetTrack *track) {
    RequireVideo(track.formatDescriptions.count == 1, @"Video track needs one format description");
    return (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
}

static NSDictionary *TrackProperties(AVAssetTrack *track) {
    return (__bridge NSDictionary *)CMFormatDescriptionGetExtensions(Format(track));
}

static AVAssetReaderTrackOutput *VideoReader(AVAsset *asset, AVAssetTrack *track, BOOL decode,
                                             AVAssetReader **owner) {
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    RequireVideo(reader != nil, error.localizedDescription ?: @"Cannot create video reader");
    NSDictionary *settings = decode ? @{
        (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_64RGBAHalf),
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    }
                                    : nil;
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track
                                                                        outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    RequireVideo([reader canAddOutput:output], @"Cannot attach the requested movie track reader");
    [reader addOutput:output];
    *owner = reader;
    if (decode)
        RequireVideo([reader startReading],
                     reader.error.localizedDescription ?: @"Cannot start video decoder");
    return output;
}

API_AVAILABLE(macos(26.0))
static CIImage *VideoImage(CVPixelBufferRef buffer, CGColorSpaceRef override) {
    RequireVideo(buffer != NULL, @"Native video decode returned no pixel buffer");
    CFDictionaryRef attachments =
        override ? NULL : CVBufferCopyAttachments(buffer, kCVAttachmentMode_ShouldPropagate);
    CGColorSpaceRef attached = attachments ? CVImageBufferCreateColorSpaceFromAttachments(attachments) : NULL;
    if (attachments)
        CFRelease(attachments);
    CGColorSpaceRef space = override ?: attached;
    RequireVideo(space != NULL, @"The source video color space is unavailable");
    CIImage *image = [CIImage imageWithCVPixelBuffer:buffer
                                             options:@{
                                                 kCIImageApplyCleanAperture : @NO,
                                                 kCIImageColorSpace : (__bridge id)space
                                             }];
    if (attached)
        CGColorSpaceRelease(attached);
    RequireVideo(image != nil, @"Cannot create a coded-canvas video image");
    return image;
}

static void SavePixels(CIImage *image, CIContext *context, CGColorSpaceRef space, CGRect canvas,
                       NSString *directory, NSString *role, NSUInteger index, BOOL half) {
    size_t w = (size_t)canvas.size.width, h = (size_t)canvas.size.height;
    RequireVideo(CGRectEqualToRect(image.extent, canvas),
                 @"Decoded image does not match the full coded canvas");
    size_t bytesPerRow = w * (half ? 8 : 16);
    NSMutableData *pixels = [NSMutableData dataWithLength:bytesPerRow * h];
    [context render:image
           toBitmap:pixels.mutableBytes
           rowBytes:bytesPerRow
             bounds:canvas
             format:half ? kCIFormatRGBAh : kCIFormatRGBAf
         colorSpace:space];
    NSString *name =
        [NSString stringWithFormat:@"%@-%lu.%@", role, (unsigned long)index, half ? @"f16" : @"f32"];
    NSError *error = nil;
    RequireVideo([pixels writeToFile:[directory stringByAppendingPathComponent:name] options:0 error:&error],
                 error.localizedDescription ?: @"Cannot write decoded frame");
}

static BOOL StyleBypassed(AVAsset *asset) {
    for (AVMetadataItem *item in asset.metadata) {
        if ([item.identifier hasSuffix:@"smartstyle.bypassed"])
            return [(id)item.value boolValue];
    }
    return NO;
}

static NSArray *StyleSamples(AVAsset *asset, CMTime *still) {
    NSMutableArray *styles = [NSMutableArray array];
    for (AVAssetTrack *track in asset.tracks) {
        if (![track.mediaType isEqual:AVMediaTypeMetadata])
            continue;
        AVAssetReader *reader;
        AVAssetReaderTrackOutput *output = VideoReader(asset, track, NO, &reader);
        AVAssetReaderOutputMetadataAdaptor *adaptor =
            [[AVAssetReaderOutputMetadataAdaptor alloc] initWithAssetReaderTrackOutput:output];
        RequireVideo([reader startReading],
                     reader.error.localizedDescription ?: @"Cannot read timed metadata");
        AVTimedMetadataGroup *group;
        while ((group = [adaptor nextTimedMetadataGroup]))
            @autoreleasepool {
                for (AVMetadataItem *item in group.items) {
                    if ([item.identifier hasSuffix:@"still-image-time"]) {
                        RequireVideo(!CMTIME_IS_VALID(*still), @"Duplicate still-image-time metadata");
                        *still = group.timeRange.start;
                    }
                    if (![item.identifier hasSuffix:@"smartstyle-info"])
                        continue;
                    RequireVideo([item.value isKindOfClass:NSData.class],
                                 @"Invalid smartstyle-info payload type");
                    NSDictionary *plist =
                        [NSPropertyListSerialization propertyListWithData:(NSData *)item.value
                                                                  options:NSPropertyListImmutable
                                                                   format:NULL
                                                                    error:NULL];
                    RequireVideo([plist isKindOfClass:NSDictionary.class] &&
                                     [plist[@"0"] isKindOfClass:NSNumber.class] &&
                                     [plist[@"0"] integerValue] == 16,
                                 @"Unsupported or missing smartstyle-info version 16");
                    for (NSString *key in @[ @"4", @"h" ]) {
                        NSNumber *value = plist[key];
                        RequireVideo(
                            [value isKindOfClass:NSNumber.class] && isfinite(value.doubleValue) &&
                                value.doubleValue > 0,
                            [@"Missing or invalid video smartstyle-info key " stringByAppendingString:key]);
                    }
                    RequireVideo([plist[@"3"] isKindOfClass:NSData.class] && [plist[@"3"] length] > 0 &&
                                     plist[@"5"] != nil,
                                 @"Missing smartstyle-info keys 3 or 5");
                    [styles addObject:@{
                        @"time" : [NSValue valueWithCMTime:group.timeRange.start],
                        @"plist" : plist
                    }];
                }
            }
        RequireVideo(reader.status == AVAssetReaderStatusCompleted,
                     reader.error.localizedDescription ?: @"Incomplete metadata decode");
    }
    RequireVideo(styles.count > 0 && CMTIME_IS_NUMERIC(*still),
                 @"Missing smartstyle-info or still-image-time");
    [styles sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return (NSComparisonResult)CMTimeCompare([a[@"time"] CMTimeValue], [b[@"time"] CMTimeValue]);
    }];
    for (NSUInteger i = 1; i < styles.count; i++) {
        CMTime previous = [styles[i - 1][@"time"] CMTimeValue];
        RequireVideo(CMTimeCompare(previous, [styles[i][@"time"] CMTimeValue]) < 0,
                     @"Duplicate smartstyle-info PTS");
    }
    return styles;
}

static CVPixelBufferRef AllocateVideoPixels(size_t width, size_t height, OSType format) CF_RETURNS_RETAINED;
static CVPixelBufferRef AllocateVideoPixels(size_t width, size_t height, OSType format) {
    CVPixelBufferRef buffer = NULL;
    CVReturn result = CVPixelBufferCreate(
        NULL, width, height, format,
        (__bridge CFDictionaryRef)
            @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{},
              (id)kCVPixelBufferMetalCompatibilityKey : @YES},
        &buffer);
    RequireVideo(result == kCVReturnSuccess && buffer != NULL, @"Metal video buffer allocation failed");
    return buffer;
}

static id UnstyleUtility(id<MTLDevice> device, CVPixelBufferRef *coefficients) {
    RequireVideo(dlopen("/System/Library/PrivateFrameworks/CMImaging.framework/CMImaging",
                        RTLD_NOW | RTLD_LOCAL) != NULL,
                 @"CMImaging is unavailable");
    dlopen("/System/Library/PrivateFrameworks/NeutrinoCore.framework/NeutrinoCore", RTLD_NOW | RTLD_LOCAL);
    Class cls = NSClassFromString(@"CMISmartStyleUtilitiesV1");
    RequireVideo(
        [cls respondsToSelector:@selector(hardwareStyleEngineCoefficientPixelBufferSizeForUseCase:)] &&
            [cls instancesRespondToSelector:@selector
                 (initWithOptionalMetalCommandQueue:
                                            useCase:processingType:optionalExternalMemoryResource:)] &&
            [cls instancesRespondToSelector:@selector(coefficientsPixelBufferPixelFormat)] &&
            [cls instancesRespondToSelector:@selector
                 (computeOriginalUnstyledPixelBufferFrom:
                                inputDeltaMapPixelBuffer:inputCoefficientsPixelBuffer
                                                        :outputUnstyledPixelBuffer:)],
        @"CMISmartStyleUtilitiesV1 useCase 2 is unavailable");
    id<MTLCommandQueue> queue = [device newCommandQueue];
    RequireVideo(queue != nil, @"Cannot create the style reversal Metal command queue");
    id utility = [[cls alloc] initWithOptionalMetalCommandQueue:queue
                                                        useCase:2
                                                 processingType:0
                                 optionalExternalMemoryResource:nil];
    CGSize size = [cls hardwareStyleEngineCoefficientPixelBufferSizeForUseCase:2];
    RequireVideo(utility != nil && size.width > 0 && size.width <= 1024 && size.height > 0 &&
                     size.height <= 1024 &&
                     [utility coefficientsPixelBufferPixelFormat] == kCVPixelFormatType_OneComponent32Float,
                 @"Unsupported native video reversal coefficient geometry");
    *coefficients = AllocateVideoPixels(size.width, size.height, kCVPixelFormatType_OneComponent32Float);
    return utility;
}

static void ReverseVideo(id utility, CVPixelBufferRef coefficients, NSData *stored, CVPixelBufferRef styled,
                         CVPixelBufferRef delta, CVPixelBufferRef neutral) {
    size_t w = CVPixelBufferGetWidth(coefficients), h = CVPixelBufferGetHeight(coefficients);
    RequireVideo([stored isKindOfClass:NSData.class] && stored.length == w * h * 2,
                 @"Missing or invalid smartstyle-info key 1 for native reversal");
    RequireVideo(CVPixelBufferLockBaseAddress(coefficients, 0) == kCVReturnSuccess,
                 @"Cannot map style coefficients");
    const __fp16 *values = stored.bytes;
    float *base = CVPixelBufferGetBaseAddress(coefficients);
    size_t stride = CVPixelBufferGetBytesPerRow(coefficients) / sizeof(float);
    for (size_t y = 0; y < h; ++y)
        for (size_t x = 0; x < w; ++x)
            base[y * stride + x] = values[y * w + x];
    CVPixelBufferUnlockBaseAddress(coefficients, 0);
    int status = [utility computeOriginalUnstyledPixelBufferFrom:styled
                                        inputDeltaMapPixelBuffer:delta
                                    inputCoefficientsPixelBuffer:coefficients
                                       outputUnstyledPixelBuffer:neutral];
    RequireVideo(status == 0, [NSString stringWithFormat:@"Native useCase 2 reversal failed (%d)", status]);
}

API_AVAILABLE(macos(26.0))
static NSDictionary *DecodeVideo(NSString *input, NSString *directory, BOOL unstyle) {
    NSURL *url = [NSURL fileURLWithPath:input];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url
                                            options:@{
                                                AVURLAssetPreferPreciseDurationAndTimingKey : @YES
                                            }];
    AVAssetTrack *primary = nil, *thumbnail = nil, *delta = nil;
    for (AVAssetTrack *track in asset.tracks) {
        if (![track.mediaType isEqual:AVMediaTypeVideo])
            continue;
        RequireVideo(primary == nil, @"Ambiguous primary video track");
        primary = track;
    }
    RequireVideo(primary != nil, @"Missing primary video track");
    CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(Format(primary));
    RequireVideo(size.width >= 2 && size.height >= 2 && size.width <= 8192 && size.height <= 8192,
                 @"Unsupported coded video dimensions");
    CGRect canvas = CGRectMake(0, 0, size.width, size.height);
    CGRect clean = CMVideoFormatDescriptionGetCleanAperture(Format(primary), YES);
    RequireVideo(CGRectContainsRect(canvas, clean) && !CGRectIsEmpty(clean),
                 @"Invalid source clean aperture");
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    RequireVideo(device != nil, @"Metal is unavailable for Live Photo video");
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
    RequireVideo(linear != NULL, @"Extended linear Display P3 unavailable");
    CVPixelBufferRef coefficients = NULL, neutral = NULL;
    @try {
        CIContext *context = [CIContext contextWithMTLDevice:device
                                                     options:@{
                                                         kCIContextWorkingColorSpace : (__bridge id)linear,
                                                         kCIContextWorkingFormat : @(kCIFormatRGBAf),
                                                         kCIContextCacheIntermediates : @NO
                                                     }];
        BOOL bypass = NO, reverse = NO;
        CMTime still = kCMTimeInvalid;
        NSArray *styles = nil;
        id utility = nil;
        bypass = StyleBypassed(asset);
        reverse = !bypass && unstyle;
        for (AVAssetTrack *track in asset.tracks) {
            if (![track.mediaType isEqual:AVMediaTypeAuxiliaryPicture])
                continue;
            NSDictionary *format = TrackProperties(track);
            CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(Format(track));
            if ([format[@"LogTransferFunction"] isEqual:@"com.apple.rec2020.apple-log"]) {
                RequireVideo(thumbnail == nil &&
                                 [format[@"CVImageBufferColorPrimaries"] isEqual:@"ITU_R_2020"],
                             @"Ambiguous LinearThumbnail or unexpected video Apple Log primaries");
                thumbnail = track;
            } else if ([format[@"CVImageBufferTransferFunction"] isEqual:@"Linear"] &&
                       dims.width == size.width && dims.height == size.height) {
                RequireVideo(delta == nil, @"Ambiguous full-resolution Style Delta track");
                delta = track;
            }
        }
        RequireVideo(thumbnail != nil, @"Missing video Apple Log LinearThumbnail track");
        RequireVideo(!reverse || delta != nil,
                     @"Missing full-resolution Style Delta track required for video unstyling");
        styles = StyleSamples(asset, &still);
        if (reverse) {
            utility = UnstyleUtility(device, &coefficients);
            neutral = AllocateVideoPixels(size.width, size.height, kCVPixelFormatType_64RGBAHalf);
        }

        AVAssetReader *reader, *deltaReader = nil;
        AVAssetReaderTrackOutput *output = VideoReader(asset, primary, YES, &reader);
        AVAssetReaderTrackOutput *deltaOutput = reverse ? VideoReader(asset, delta, YES, &deltaReader) : nil;
        NSMutableArray *frames = [NSMutableArray array], *observations = [NSMutableArray array];
        CMTime previous = kCMTimeInvalid;
        CMSampleBufferRef sample;
        while ((sample = [output copyNextSampleBuffer]))
            @autoreleasepool {
                CMSampleBufferRef ds = NULL;
                @try {
                    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
                    NSDictionary *time = VideoTime(pts);
                    RequireVideo(!CMTIME_IS_VALID(previous) || CMTimeCompare(pts, previous) > 0,
                                 @"Primary video frames are not in presentation order");
                    previous = pts;
                    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
                    CIImage *image = VideoImage(pixels, NULL);
                    NSUInteger index = frames.count;
                    SavePixels(image, context, linear, canvas, directory, @"sdr", index, YES);
                    if (reverse) {
                        RequireVideo(index < styles.count &&
                                         CMTimeCompare([styles[index][@"time"] CMTimeValue], pts) == 0,
                                     @"Missing exact smartstyle-info frame PTS for video unstyling");
                        NSDictionary *plist = styles[index][@"plist"];
                        RequireVideo([plist[@"1"] isKindOfClass:NSData.class] && [plist[@"1"] length] > 0,
                                     @"Missing smartstyle-info key 1 on a non-bypass clip");
                        ds = [deltaOutput copyNextSampleBuffer];
                        RequireVideo(ds &&
                                         CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(ds), pts) == 0,
                                     @"Missing exact Style Delta PTS");
                        ReverseVideo(utility, coefficients, plist[@"1"], pixels,
                                     CMSampleBufferGetImageBuffer(ds), neutral);
                        SavePixels(VideoImage(neutral, image.colorSpace), context, linear, canvas, directory,
                                   @"unstyled", index, YES);
                    }
                    [frames addObject:time];
                } @finally {
                    if (ds)
                        CFRelease(ds);
                    CFRelease(sample);
                }
            }
        RequireVideo(reader.status == AVAssetReaderStatusCompleted && frames.count > 0,
                     reader.error.localizedDescription ?: @"Incomplete coded video decode");
        if (reverse) {
            RequireVideo(frames.count == styles.count, @"Video and smartstyle-info frame counts differ");
            CMSampleBufferRef extra = [deltaOutput copyNextSampleBuffer];
            if (extra)
                CFRelease(extra);
            RequireVideo(extra == NULL && deltaReader.status == AVAssetReaderStatusCompleted,
                         @"Style Delta sample timeline differs from the primary video");
        }
        if (thumbnail) {
            CIContext *rawContext = [CIContext contextWithMTLDevice:device
                                                            options:@{
                                                                kCIContextWorkingColorSpace : NSNull.null,
                                                                kCIContextOutputColorSpace : NSNull.null,
                                                                kCIContextWorkingFormat : @(kCIFormatRGBAf),
                                                                kCIContextCacheIntermediates : @NO
                                                            }];
            AVAssetReader *thumbReader;
            AVAssetReaderTrackOutput *thumbOutput = VideoReader(asset, thumbnail, YES, &thumbReader);
            // On bypassed captures the camera may lower the rate of both
            // auxiliary tracks. Only actual Log observations need exposure.
            NSUInteger style = 0;
            while ((sample = [thumbOutput copyNextSampleBuffer]))
                @autoreleasepool {
                    @try {
                        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
                        while (style < styles.count &&
                               CMTimeCompare([styles[style][@"time"] CMTimeValue], pts) < 0)
                            ++style;
                        RequireVideo(style < styles.count &&
                                         CMTimeCompare([styles[style][@"time"] CMTimeValue], pts) == 0,
                                     @"Missing exact smartstyle-info PTS for video LinearThumbnail");
                        NSDictionary *plist = styles[style][@"plist"];
                        CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
                        RequireVideo(pixels != NULL, @"Video LinearThumbnail decoder returned no image");
                        size_t width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels);
                        RequireVideo(width >= 32 && height >= 32 && width <= (size_t)size.width &&
                                         height <= (size_t)size.height,
                                     @"Invalid video LinearThumbnail dimensions");
                        CIImage *image = [CIImage imageWithCVPixelBuffer:pixels
                                                                 options:@{
                                                                     kCIImageColorSpace : NSNull.null,
                                                                     kCIImageApplyCleanAperture : @NO
                                                                 }];
                        SavePixels(image, rawContext, NULL, CGRectMake(0, 0, width, height), directory,
                                   @"thumbnail", observations.count, NO);
                        [observations addObject:@{
                            @"pts" : VideoTime(pts),
                            @"key4" : plist[@"4"],
                            @"h" : plist[@"h"],
                            @"width" : @(width),
                            @"height" : @(height)
                        }];
                    } @finally {
                        CFRelease(sample);
                    }
                }
            RequireVideo(thumbReader.status == AVAssetReaderStatusCompleted && observations.count > 0,
                         thumbReader.error.localizedDescription
                             ?: @"No complete video LinearThumbnail observations");
        }
        return @{
            @"schema_version" : @2,
            @"track_id" : @(primary.trackID),
            @"width" : @(size.width),
            @"height" : @(size.height),
            @"frames" : frames,
            @"end" : VideoTime(CMTimeRangeGetEnd(primary.timeRange)),
            @"clean" : @[ @(clean.origin.x), @(clean.origin.y), @(clean.size.width), @(clean.size.height) ],
            @"thumbnails" : observations,
            @"still_time" : VideoTime(still),
            @"bypassed" : @(bypass),
            @"reversed" : @(reverse)
        };
    } @finally {
        if (neutral)
            CFRelease(neutral);
        if (coefficients)
            CFRelease(coefficients);
        CGColorSpaceRelease(linear);
    }
}

int xdremux_hdr_look_video(const char *input, const char *directory, int unstyle) {
    @autoreleasepool {
        @try {
            if (@available(macOS 26.0, *)) {
                NSDictionary *facts = DecodeVideo([NSString stringWithUTF8String:input],
                                                  [NSString stringWithUTF8String:directory], unstyle != 0);
                NSData *json = [NSJSONSerialization dataWithJSONObject:facts options:0 error:NULL];
                RequireVideo(json != nil, @"Cannot encode Live Photo observations");
                [NSFileHandle.fileHandleWithStandardOutput writeData:json];
                return 0;
            }
            return 3;
        } @catch (NSException *error) {
            fprintf(stderr, "Live Photo: %s\n", error.reason.UTF8String);
            return 1;
        }
    }
}
