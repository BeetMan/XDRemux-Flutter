// SPDX-License-Identifier: GPL-3.0-only
// Adapted from 21Z121Z1/XDRemux (634f1066), XDStylesNative/Styles.m.
#import "xdremux_texture.h"
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdio.h>

typedef struct {
    int64_t width, height;
} XDNUSize;
@interface NSObject (XDStylesSPI)
+ (id)semanticStylePropertiesFromData:(NSData *)data
                            fromVideo:(BOOL)video
                              keyTime:(CMTime)time
                                error:(NSError **)error;
+ (id)reverseSettingsForSemanticStyleProperties:(id)properties size:(XDNUSize)size;
+ (id)displayP3ColorSpace;
+ (CIImage *)generateThumbnailForImage:(CIImage *)image
                            targetSize:(XDNUSize)size
                            colorSpace:(id)space
                         configuration:(id)config
                      tuningParameters:(id)tuning
                                 error:(NSError **)error;
+ (CIImage *)applyStyle:(CIImage *)style
                toImage:(CIImage *)image
              thumbnail:(CIImage *)thumbnail
                 target:(CIImage *)target
               deltaMap:(CIImage *)delta
           displacement:(CIImage *)displacement
             colorSpace:(id)space
          configuration:(id)config
       tuningParameters:(id)tuning
             noiseModel:(id)noise
                  error:(NSError **)error;
- (id)initWithConfigurationDictionary:(id)dictionary;
- (id)styleEngineConfiguration;
+ (CGSize)coefficientPixelBufferSizeForConfiguration:(id)configuration float16:(BOOL)half;
@end

static void Require(BOOL condition, NSString *message) {
    if (!condition)
        @throw [NSException exceptionWithName:@"XDStylesUnavailable" reason:message userInfo:nil];
}

// Compare logical Objective-C ABI types, independently of argument stack offsets.
// Struct names are compiler labels; their exact field layout is checked.
static BOOL TypeMatches(const char *actual, const char *expected) {
    while (*actual && strchr("rnNoORV", *actual))
        actual++;
    if (*expected == '{') {
        const char *a = strchr(actual, '='), *e = strchr(expected, '=');
        return *actual == '{' && a && e && strcmp(a, e) == 0;
    }
    return strcmp(actual, expected) == 0;
}
static void Check(Class cls, BOOL classMethod, SEL selector, const char *result, NSArray<NSString *> *args) {
    Method method = classMethod ? class_getClassMethod(cls, selector) : class_getInstanceMethod(cls, selector);
    Require(method != NULL,
            [NSString stringWithFormat:@"Missing Apple selector %@.%@", cls, NSStringFromSelector(selector)]);
    NSMethodSignature *s = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    Require(s.numberOfArguments == args.count + 2 && TypeMatches(s.methodReturnType, result),
            @"Unsupported Apple method ABI");
    for (NSUInteger i = 0; i < args.count; i++) {
        Require(TypeMatches([s getArgumentTypeAtIndex:i + 2], args[i].UTF8String),
                [NSString stringWithFormat:@"Unsupported argument ABI for %@: %s",
                                           NSStringFromSelector(selector), [s getArgumentTypeAtIndex:i + 2]]);
    }
}

static CIContext *Context(CGColorSpaceRef space) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    Require(device != nil, @"Metal is unavailable; no rendered result can be produced");
    return [CIContext contextWithMTLDevice:device
                                   options:@{
                                       kCIContextWorkingColorSpace : space ? (__bridge id)space : NSNull.null,
                                       kCIContextOutputColorSpace : space ? (__bridge id)space : NSNull.null,
                                       kCIContextWorkingFormat : @(kCIFormatRGBAf),
                                       kCIContextCacheIntermediates : @NO
                                   }];
}
static CIImage *Image(NSString *path) {
    CIImage *image = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]
                                             options:@{
                                                 kCIImageApplyOrientationProperty : @NO,
                                                 kCIImageExpandToHDR : @NO
                                             }];
    Require(image != nil, [@"Cannot decode image: " stringByAppendingString:path]);
    return image;
}
static CIImage *RawImage(NSString *path) {
    CIImage *image = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]
                                             options:@{
                                                 kCIImageApplyOrientationProperty : @NO,
                                                 kCIImageExpandToHDR : @NO,
                                                 kCIImageColorSpace : NSNull.null
                                             }];
    Require(image != nil, @"Cannot decode Styles auxiliary image");
    return image;
}
static CIImage *Canvas(CIImage *image, CGSize size) {
    CGRect r = image.extent;
    Require(!CGRectIsInfinite(r) && !CGRectIsEmpty(r), @"Invalid decoded extent");
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-r.origin.x, -r.origin.y)];
    return [image imageByApplyingTransform:CGAffineTransformMakeScale(size.width / r.size.width,
                                                                      size.height / r.size.height)];
}
static NSDictionary *RenderRows(CIImage *image, CIContext *context, CGColorSpaceRef space, NSString *path,
                                size_t rowLimit) {
    NSDictionary *facts;
    @autoreleasepool {
        CGRect r = image.extent;
        size_t w = llround(r.size.width), h = llround(r.size.height);
        Require(w > 0 && h > 0 && w <= 32768 && h <= 32768 && w * h <= 100000000,
                @"Image geometry exceeds the supported render limit");
        image = Canvas(image, CGSizeMake(w, h));
        size_t rows = MIN(h, rowLimit);
        NSMutableData *data = [NSMutableData dataWithLength:w * rows * 16];
        BOOL nonzero = NO;
        NSString *temporary = [path stringByAppendingString:@".tmp"];
        FILE *file = fopen(temporary.fileSystemRepresentation, "wb");
        Require(file != NULL, @"Cannot open rendered pixel output");
        @try {
            for (size_t y = 0; y < h; y += rows) {
                @autoreleasepool {
                    size_t count = MIN(rows, h - y);
                    // Bitmap rows are top-down; Core Image bounds use a lower-left
                    // origin. Visit the top strip first to match full-frame readback.
                    [context render:image
                           toBitmap:data.mutableBytes
                           rowBytes:w * 16
                             bounds:CGRectMake(0, h - y - count, w, count)
                             format:kCIFormatRGBAf
                         colorSpace:space];
                    const float *p = data.bytes;
                    for (size_t i = 0; i < w * count; i++) {
                        if (p[i * 4] || p[i * 4 + 1] || p[i * 4 + 2]) {
                            nonzero = YES;
                            break;
                        }
                    }
                    Require(fwrite(data.bytes, 1, w * count * 16, file) == w * count * 16,
                            @"Cannot write rendered pixels");
                }
            }
            Require(nonzero, @"Apple render returned an empty image");
            int closed = fclose(file);
            file = NULL;
            Require(closed == 0, @"Cannot finish rendered pixel output");
            Require(rename(temporary.fileSystemRepresentation, path.fileSystemRepresentation) == 0,
                    @"Cannot publish rendered pixels");
        } @finally {
            if (file)
                fclose(file);
            remove(temporary.fileSystemRepresentation);
        }
        facts = @{@"width" : @(w), @"height" : @(h)};
    }
    return facts;
}

static NSDictionary *DeltmEncoding(NSDictionary *stored) {
    NSDictionary *i = stored[@"i"];
    Require([i isKindOfClass:NSDictionary.class], @"Missing styles.plist LinearThumbnail i.Gain / Range");
    NSMutableDictionary *encoding = [NSMutableDictionary dictionary];
    for (NSString *key in @[ @"Gain", @"OriginalRangeMin", @"OriginalRangeMax", @"4", @"h" ]) {
        BOOL styleKey = [key isEqualToString:@"4"] || [key isEqualToString:@"h"];
        id value = (styleKey ? stored : i)[key];
        Require(
            [value isKindOfClass:NSNumber.class] &&
                CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && isfinite([value doubleValue]),
            [NSString stringWithFormat:@"Missing or invalid styles.plist %@%@", styleKey ? @"" : @"i.", key]);
        encoding[key] = value;
    }
    return encoding;
}

static NSDictionary *ReadStyles(NSData *plist) {
    Require(plist != nil, @"Missing styles.plist");
    NSError *error = nil;
    NSDictionary *stored = [NSPropertyListSerialization propertyListWithData:plist
                                                                     options:NSPropertyListImmutable
                                                                      format:NULL
                                                                       error:&error];
    Require([stored isKindOfClass:NSDictionary.class], error.description ?: @"Invalid Styles property list");
    Require([@[ @8, @9, @15, @16 ] containsObject:stored[@"0"]],
            [NSString stringWithFormat:@"Unsupported Styles metadata version 0.%@", stored[@"0"]]);
    return stored;
}

static NSDictionary *Decode(NSString *inputPath, NSString *dir) {
    NSData *plist = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"styles.plist"]];
    NSDictionary *stored = ReadStyles(plist);
    NSError *error = nil;
    NSDictionary *deltmEncoding = DeltmEncoding(stored);
    NSData *coeff = stored[@"1"];
    Require([coeff isKindOfClass:NSData.class] && coeff.length > 0, @"Missing Styles coefficients");
    Require(dlopen("/System/Library/PrivateFrameworks/NeutrinoCore.framework/NeutrinoCore",
                   RTLD_NOW | RTLD_LOCAL) != NULL,
            @"NeutrinoCore is unavailable");
    Class propertiesClass = NSClassFromString(@"_NUSemanticStyleProperties"),
          reverse = NSClassFromString(@"NUStyleTransferReverseNode"),
          thumb = NSClassFromString(@"_NUStyleTransferThumbnailProcessor"),
          apply = NSClassFromString(@"_NUStyleTransferApplyProcessor"),
          configClass = NSClassFromString(@"_NUStyleEngineConfiguration"),
          processor = NSClassFromString(@"CMIStyleEngineProcessor"),
          spaceClass = NSClassFromString(@"NUColorSpace");
    Check(propertiesClass, YES, @selector(semanticStylePropertiesFromData:fromVideo:keyTime:error:), "@",
          @[ @"@", @"B", @"{CMTime=qiIq}", @"^@" ]);
    Check(reverse, YES, @selector(reverseSettingsForSemanticStyleProperties:size:), "@",
          @[ @"@", @"{XDNUSize=qq}" ]);
    Check(spaceClass, YES, @selector(displayP3ColorSpace), "@", @[]);
    Check(configClass, NO, @selector(initWithConfigurationDictionary:), "@", @[ @"@" ]);
    Check(configClass, NO, @selector(styleEngineConfiguration), "@", @[]);
    Check(processor, YES, @selector(coefficientPixelBufferSizeForConfiguration:float16:), "{CGSize=dd}",
          @[ @"@", @"B" ]);
    Check(thumb, YES,
          @selector(generateThumbnailForImage:targetSize:colorSpace:configuration:tuningParameters:error:), "@",
          @[ @"@", @"{XDNUSize=qq}", @"@", @"@", @"@", @"^@" ]);
    Check(apply, YES,
          @selector(applyStyle:
                       toImage:thumbnail:target:deltaMap:displacement:colorSpace:configuration:tuningParameters
                              :noiseModel:error:),
          "@", @[ @"@", @"@", @"@", @"@", @"@", @"@", @"@", @"@", @"@", @"@", @"^@" ]);
    id properties = [propertiesClass semanticStylePropertiesFromData:plist
                                                           fromVideo:NO
                                                             keyTime:kCMTimeInvalid
                                                               error:&error];
    Require(properties != nil, error.description ?: @"Apple rejected Styles metadata");
    CIImage *input = Image(inputPath);
    NSDictionary *settings =
        [reverse reverseSettingsForSemanticStyleProperties:properties
                                                      size:(XDNUSize){llround(input.extent.size.width),
                                                                      llround(input.extent.size.height)}];
    NSDictionary *configuration = nil, *tuning = nil;
    for (id value in settings.allValues)
        if ([value isKindOfClass:NSDictionary.class]) {
            if (value[@"spotlightCountX"])
                configuration = value;
            if (value[@"WeightPlaneStandardDeviation"])
                tuning = value;
        }
    Require(configuration && tuning, @"Apple did not supply a supported reverse configuration");
    id cfg = [[configClass alloc] initWithConfigurationDictionary:configuration];
    BOOL half = [stored[@"2"] boolValue];
    CGSize coeffSize = [processor coefficientPixelBufferSizeForConfiguration:[cfg styleEngineConfiguration]
                                                                     float16:half];
    Require(coeffSize.width > 0 && coeffSize.height > 0 &&
                coeffSize.width * coeffSize.height * (half ? 2 : 4) == coeff.length,
            @"Styles coefficient length disagrees with native configuration");
    CIImage *style = [CIImage imageWithBitmapData:coeff
                                      bytesPerRow:llround(coeffSize.width) * (half ? 2 : 4)size:coeffSize
                                           format:half ? kCIFormatRh : kCIFormatRf
                                       colorSpace:NULL];
    CGSize canvas = input.extent.size;
    input = Canvas(input, canvas);
    // Auxiliary dimensions may differ from the primary. Map each independently.
    CIImage *delta = Canvas(RawImage([dir stringByAppendingPathComponent:@"delta.heic"]), canvas);
    id space = [spaceClass displayP3ColorSpace];
    XDNUSize thumbSize = {[configuration[@"thumbnailWidth"] longLongValue],
                          [configuration[@"thumbnailHeight"] longLongValue]};
    Require(thumbSize.width > 0 && thumbSize.height > 0, @"Invalid native reverse thumbnail size");
    CIImage *thumbnail = [thumb generateThumbnailForImage:input
                                               targetSize:thumbSize
                                               colorSpace:space
                                            configuration:configuration
                                         tuningParameters:tuning
                                                    error:&error];
    Require(thumbnail != nil, error.description ?: @"Native reverse thumbnail failed");
    CIImage *unstyled = [apply applyStyle:style
                                  toImage:input
                                thumbnail:thumbnail
                                   target:nil
                                 deltaMap:delta
                             displacement:nil
                               colorSpace:space
                            configuration:configuration
                         tuningParameters:tuning
                               noiseModel:nil
                                    error:&error];
    Require(unstyled != nil, error.description ?: @"Native reverse Apply failed");
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
    CIContext *context = Context(linear), *unmanaged = Context(NULL);
    @try {
        NSDictionary *u =
            RenderRows(unstyled, context, linear, [dir stringByAppendingPathComponent:@"unstyled.f32"], 128);
        [context clearCaches];
        NSDictionary *sdr =
            RenderRows(input, context, linear, [dir stringByAppendingPathComponent:@"original_sdr.f32"], 128);
        [context clearCaches];
        NSMutableDictionary *sourceHDR = [NSMutableDictionary dictionary];
        @autoreleasepool {
            CIImage *hdr = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:inputPath]
                                                   options:@{
                                                       kCIImageApplyOrientationProperty : @NO,
                                                       kCIImageExpandToHDR : @YES
                                                   }];
            Require(hdr != nil && isfinite(hdr.contentHeadroom),
                    @"Cannot observe the source HDR representation");
            sourceHDR[@"content_headroom"] = @(hdr.contentHeadroom);
            if (hdr.contentHeadroom > 1.0) {
                Require(CGSizeEqualToSize(hdr.extent.size, canvas),
                        @"Source HDR geometry differs from coded SDR");
                sourceHDR[@"raster"] =
                    RenderRows(Canvas(hdr, canvas), context, linear,
                               [dir stringByAppendingPathComponent:@"original_hdr.f32"], 128);
            }
        }
        [context clearCaches];
        CIImage *lt = RawImage([dir stringByAppendingPathComponent:@"linear.heic"]);
        NSDictionary *l =
            RenderRows(lt, unmanaged, NULL, [dir stringByAppendingPathComponent:@"thumbnail_codes.f32"], 128);
        return @{
            @"schema_version" : @2,
            @"unstyled" : u,
            @"sdr" : sdr,
            @"thumbnail" : l,
            @"source_hdr" : sourceHDR,
            @"linear_thumbnail_encoding" : deltmEncoding
        };
    } @finally {
        CGColorSpaceRelease(linear);
    }
}

int xdremux_hdr_look_decode(const char *input, const char *directory) {
    @autoreleasepool {
        @try {
            NSDictionary *facts =
                Decode([NSString stringWithUTF8String:input], [NSString stringWithUTF8String:directory]);
            NSData *json = [NSJSONSerialization dataWithJSONObject:facts options:0 error:NULL];
            Require(json != nil, @"Cannot encode native HDR observations");
            [NSFileHandle.fileHandleWithStandardOutput writeData:json];
            return 0;
        } @catch (NSException *error) {
            fprintf(stderr, "De-LTM: %s\n", error.reason.UTF8String);
            return 1;
        }
    }
}

// Compare in storage coordinates. The MOV track matrix rotates both images
// for display only after the still and its cover frame have been registered.
static NSDictionary *ReadAnchor(NSString *path, NSString *dir, CGSize size) {
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
    @try {
        CIContext *context = Context(linear);
        RenderRows(Canvas(Image(path), size), context, linear,
                   [dir stringByAppendingPathComponent:@"published_sdr.f32"], 128);
        [context clearCaches];
        CIImage *hdr = [CIImage imageWithContentsOfURL:[NSURL fileURLWithPath:path]
                                              options:@{ kCIImageApplyOrientationProperty : @NO,
                                                         kCIImageExpandToHDR : @YES }];
        Require(hdr && isfinite(hdr.contentHeadroom) && hdr.contentHeadroom > 1,
                @"Cannot expand the paired HDR still");
        RenderRows(Canvas(hdr, size), context, linear,
                   [dir stringByAppendingPathComponent:@"published_hdr.f32"], 128);
        NSMutableDictionary *facts = [@{ @"hdr_content_headroom" : @(hdr.contentHeadroom) } mutableCopy];
        NSString *thumbnail = [dir stringByAppendingPathComponent:@"linear.heic"];
        if ([NSFileManager.defaultManager fileExistsAtPath:thumbnail]) {
            NSData *plist = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"styles.plist"]];
            facts[@"linear_thumbnail_encoding"] = DeltmEncoding(ReadStyles(plist));
            facts[@"thumbnail"] = RenderRows(RawImage(thumbnail), Context(NULL), NULL,
                                             [dir stringByAppendingPathComponent:@"thumbnail_codes.f32"], 128);
        }
        return facts;
    } @finally {
        CGColorSpaceRelease(linear);
    }
}

int xdremux_hdr_look_anchor(const char *input, const char *directory, uint32_t width, uint32_t height) {
    @autoreleasepool {
        @try {
            NSDictionary *facts = ReadAnchor([NSString stringWithUTF8String:input],
                                             [NSString stringWithUTF8String:directory], CGSizeMake(width, height));
            NSData *json = [NSJSONSerialization dataWithJSONObject:facts options:0 error:NULL];
            Require(json != nil, @"Cannot encode the Live Photo anchor");
            [NSFileHandle.fileHandleWithStandardOutput writeData:json];
            return 0;
        } @catch (NSException *error) {
            fprintf(stderr, "HDR anchor: %s\n", error.reason.UTF8String);
            return 1;
        }
    }
}
