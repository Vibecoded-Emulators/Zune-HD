/*
 * mediahelper: the parts of the Zune media import that need macOS.
 *
 *   info FILE [ART]           tags, duration and codecs as JSON; cover to ART
 *   jpeg IN OUT MAX           picture as an upright JPEG, at most MAX pixels
 *   thumb IN OUT W H          picture cropped to W x H as the Zune's own BMP
 *                             (16 bits, top-down, masks f800/07c0/003e)
 *   frame VIDEO OUT           a frame from the first seconds, as JPEG
 *
 * Built by zunemedia.py on first use.
 *
 * SPDX-License-Identifier: GPL-2.0-only
 */
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <Foundation/Foundation.h>
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static int die(NSString *m)
{
    fprintf(stderr, "%s\n", m.UTF8String);
    return 1;
}

static CGImageRef load(NSString *path, int max)
{
    CGImageSourceRef s = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (!s) {
        return NULL;
    }
    CGImageRef i = CGImageSourceCreateThumbnailAtIndex(s, 0, (__bridge CFDictionaryRef)@{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @(max) });
    CFRelease(s);
    return i;
}

static CGContextRef canvas(int w, int h)
{
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
                                           kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(cs);
    CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
    CGContextSetRGBFillColor(c, 1, 1, 1, 1);
    CGContextFillRect(c, CGRectMake(0, 0, w, h));
    return c;
}

static bool save_jpeg(CGImageRef i, NSString *out)
{
    /* redraw: drops transparency, colour profiles and metadata */
    int w = (int)CGImageGetWidth(i), h = (int)CGImageGetHeight(i);
    CGContextRef c = canvas(w, h);
    CGContextDrawImage(c, CGRectMake(0, 0, w, h), i);
    CGImageRef flat = CGBitmapContextCreateImage(c);
    CGImageDestinationRef d = CGImageDestinationCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:out], CFSTR("public.jpeg"), 1, NULL);
    if (!d) {
        return false;
    }
    CGImageDestinationAddImage(d, flat, (__bridge CFDictionaryRef)@{
        (id)kCGImageDestinationLossyCompressionQuality: @0.88 });
    return CGImageDestinationFinalize(d);
}

static NSString *fourcc(FourCharCode c)
{
    char s[5] = { c >> 24, c >> 16, c >> 8, c, 0 };
    return [@(s) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] ?: @"";
}

static int info(NSString *path, NSString *art)
{
    AVURLAsset *a = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:path]];
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSDictionary *common = @{ AVMetadataCommonKeyTitle: @"title",
                              AVMetadataCommonKeyArtist: @"artist",
                              AVMetadataCommonKeyAlbumName: @"album",
                              AVMetadataCommonKeyType: @"genre" };

    double secs = CMTimeGetSeconds(a.duration);
    d[@"duration"] = @(isfinite(secs) ? (long)(secs * 1000) : 0);
    d[@"protected"] = @(a.hasProtectedContent);
    for (AVAssetTrack *t in a.tracks) {
        bool v = [t.mediaType isEqual:AVMediaTypeVideo];
        if (!v && ![t.mediaType isEqual:AVMediaTypeAudio]) {
            continue;
        }
        CMFormatDescriptionRef f = (__bridge CMFormatDescriptionRef)t.formatDescriptions.firstObject;
        if (v) {
            d[@"width"] = @((int)fabs(t.naturalSize.width));
            d[@"height"] = @((int)fabs(t.naturalSize.height));
        }
        d[v ? @"video" : @"audio"] = f ? fourcc(CMFormatDescriptionGetMediaSubType(f)) : @"?";
    }
    NSMutableArray *items = [a.commonMetadata mutableCopy];
    for (NSString *fmt in a.availableMetadataFormats) {
        [items addObjectsFromArray:[a metadataForFormat:fmt]];
    }
    for (AVMetadataItem *i in items) {
        NSString *k = i.commonKey ? common[i.commonKey] : nil;
        NSString *id_ = i.identifier ?: @"";
        if ([i.commonKey isEqual:AVMetadataCommonKeyArtwork] && art && i.dataValue && !d[@"art"]) {
            [i.dataValue writeToFile:art atomically:NO];
            d[@"art"] = @YES;
        }
        if ([id_ hasSuffix:@"/TRCK"] || [id_ hasSuffix:@"/TRK"]) {
            d[@"track"] = @(i.stringValue.intValue);
        } else if ([id_ isEqual:@"itsk/trkn"] && i.dataValue.length >= 4) {
            const uint8_t *b = i.dataValue.bytes;
            d[@"track"] = @(b[2] << 8 | b[3]);
        } else if ([id_ hasSuffix:@"/TCON"] || [id_ isEqual:@"itsk/%A9gen"]) {
            k = @"genre";
        } else if ([id_ hasSuffix:@"/TPE2"] || [id_ isEqual:@"itsk/aART"]) {
            k = @"albumartist";
        }
        if (k && !d[k] && i.stringValue.length) {
            d[k] = i.stringValue;
        }
    }
    NSData *j = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
    fwrite(j.bytes, 1, j.length, stdout);
    return 0;
}

static int thumb(NSString *in, NSString *out, int w, int h)
{
    CGImageRef i = load(in, 4 * MAX(w, h));
    if (!i) {
        return die(@"not a picture");
    }
    double iw = CGImageGetWidth(i), ih = CGImageGetHeight(i);
    double s = MAX(w / iw, h / ih);
    CGContextRef c = canvas(w, h);
    CGContextDrawImage(c, CGRectMake((w - iw * s) / 2, (h - ih * s) / 2, iw * s, ih * s), i);
    const uint8_t *px = CGBitmapContextGetData(c);
    int stride = (w * 2 + 3) & ~3;
    NSMutableData *d = [NSMutableData dataWithLength:0x42 + stride * h];
    uint8_t *o = d.mutableBytes;
    struct __attribute__((packed)) {
        char bm[2]; uint32_t size, res, off, hdr; int32_t w, h;
        uint16_t planes, bpp; uint32_t comp, rest[5], mask[3];
    } hd = { { 'B', 'M' }, (uint32_t)d.length, 0, 0x42, 0x28, w, -h, 1, 16, 3,
             { 0 }, { 0xf800, 0x07c0, 0x003e } };
    memcpy(o, &hd, sizeof(hd));
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            const uint8_t *p = px + (y * w + x) * 4;
            uint16_t v = (p[0] >> 3) << 11 | (p[1] >> 3) << 6 | (p[2] >> 3) << 1 | 1;
            o[0x42 + y * stride + x * 2] = v;
            o[0x43 + y * stride + x * 2] = v >> 8;
        }
    }
    return [d writeToFile:out atomically:NO] ? 0 : die(@"cannot write");
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        NSMutableArray<NSString *> *a = [NSMutableArray array];
        for (int i = 1; i < argc; i++) {
            [a addObject:@(argv[i])];
        }
        NSString *op = a.firstObject;
        if ([op isEqual:@"info"] && a.count >= 2) {
            return info(a[1], a.count > 2 ? a[2] : nil);
        }
        if ([op isEqual:@"jpeg"] && a.count == 4) {
            CGImageRef i = load(a[1], a[3].intValue);
            return i && save_jpeg(i, a[2]) ? 0 : die(@"not a picture");
        }
        if ([op isEqual:@"thumb"] && a.count == 5) {
            return thumb(a[1], a[2], a[3].intValue, a[4].intValue);
        }
        if ([op isEqual:@"frame"] && a.count == 3) {
            AVURLAsset *v = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:a[1]]];
            AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:v];
            g.appliesPreferredTrackTransform = YES;
            double t = MIN(5, CMTimeGetSeconds(v.duration) / 3);
            CGImageRef i = [g copyCGImageAtTime:CMTimeMakeWithSeconds(t, 600)
                                     actualTime:NULL error:NULL];
            return i && save_jpeg(i, a[2]) ? 0 : die(@"no video frame");
        }
        return die(@"usage: mediahelper info|jpeg|thumb|frame ...");
    }
}
