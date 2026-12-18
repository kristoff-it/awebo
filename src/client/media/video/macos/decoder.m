#import <AVFoundation/AVFoundation.h>
#include <CoreMedia/CMFormatDescription.h>
#include <CoreMedia/CMSampleBuffer.h>
#include <VideoToolbox/VTDecompressionSession.h>
#import <VideoToolbox/VideoToolbox.h>

// Used to check if the deinit function truly deinits an objective c manager
// object.
#ifdef DEBUG
#define DDAssertLastRef(obj)                                                   \
  do {                                                                         \
    __weak __typeof__(obj) _weak = (obj);                                      \
    (obj) = nil;                                                               \
    NSCAssert(_weak == nil,                                                    \
              @"" #obj " still has live references after release");            \
  } while (0)
#else
#define DDAssertLastRef(obj) ((obj) = nil)
#endif

@interface DecoderManager : NSObject
@property(nonatomic, assign) VTDecompressionSessionRef session;
@property(nonatomic, assign) CMVideoFormatDescriptionRef formatDescription;
@end

@implementation DecoderManager
void *decoderManagerInit(UInt32 width, UInt32 height, void *extradata_ptr,
                         size_t extradata_len) {
  DecoderManager *manager = [[DecoderManager alloc] init];

  CMVideoFormatDescriptionRef formatDescription;
  {
    // We're able to use `CFDataCreateWithBytesNoCopy` here to avoid an extra
    // copy, because `CMVideoFormatDescriptionCreate` is documented to perform a
    // deep copy of `extensions`, meaning we're allowed to free the memory after
    // it returns.
    CFDataRef extradata = CFDataCreateWithBytesNoCopy(
        NULL, extradata_ptr, extradata_len,
        kCFAllocatorNull); // stop CoreFoundation from trying to free our memory

    if (!extradata) return NULL;

    const void *atoms_keys[1] = {CFSTR("avcC")};
    const void *atoms_values[1] = {extradata};
    CFDictionaryRef atoms = CFDictionaryCreate(NULL, atoms_keys, atoms_values, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    if (!atoms) {
      CFRelease(extradata);
      return NULL;
    }

    const void *ext_keys[1] = {kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms};
    const void *ext_values[1] = {atoms};
    CFDictionaryRef extensions = CFDictionaryCreate(NULL, ext_keys, ext_values, 1,
                                                    &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    if (!extensions) {
      CFRelease(atoms);
      CFRelease(extradata);
      return NULL;
    }

    OSStatus status = CMVideoFormatDescriptionCreate(NULL,
                                                     kCMVideoCodecType_H264,
                                                     width, height, extensions,
                                                     &formatDescription);

    CFRelease(extensions);
    CFRelease(atoms);
    CFRelease(extradata);

    if (status != noErr) {
      NSLog(@"CMVideoFormatDescriptionCreate failed: %d", (int)status);
      return NULL;
    }
  }

  VTDecompressionSessionRef session;
  OSStatus status = VTDecompressionSessionCreate(NULL, formatDescription, NULL,
                                                 NULL, NULL, &session);
  if (status != noErr) {
    NSLog(@"VTDecompressionSessionCreate failed: %d", (int)status);
    CFRelease(formatDescription);
    return NULL;
  }

  status = VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime,
                                kCFBooleanTrue);

  if (status != noErr) {
    NSLog(@"warning: failed to set decoder to realtime: %d", (int)status);
  }

  manager.session = session;
  manager.formatDescription = formatDescription;

  return (__bridge_retained void *)manager;
}

void decoderManagerReset(void *ptr) {
  DecoderManager *manager = (__bridge DecoderManager *)ptr;
  // TODO: I don't *think* there's anything we need to do here? This function
  // just needs to ensure that we're able to continue using the decoder after an
  // error (starting from the next keyframe), and I believe this API is fine
  // with us doing that. Apparently it doesn't like mid-stream SPS changes (see
  // https://ffmpeg.org/pipermail/ffmpeg-devel/2017-February/207287.html), but
  // that's stored in extradata which in Awebo never changes mid-stream.
  (void)manager;
}

void decoderManagerDeinit(void *ptr) {
  DecoderManager *manager = (__bridge_transfer DecoderManager *)ptr;
  VTDecompressionSessionInvalidate(manager.session);
  CFRelease(manager.session);
  CFRelease(manager.formatDescription);
  DDAssertLastRef(manager);
}

CVPixelBufferRef decoderManagerFrame(void *ptr, UInt8 *data, size_t data_len) {
  DecoderManager *manager = (__bridge DecoderManager *)ptr;

  CMSampleBufferRef sampleBuffer;
  {
    CMBlockBufferRef block;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        NULL, data, data_len,
        kCFAllocatorNull, // stop CoreFoundation from trying to free our memory
        NULL, 0, data_len, 0, &block);
    if (status != noErr) {
      NSLog(@"failed to create block buffer for decoding: %d", (int)status);
      return NULL;
    }

    status = CMSampleBufferCreateReady(NULL, block, manager.formatDescription,
                                       1, 0, NULL, 1, &data_len, &sampleBuffer);

    CFRelease(block); // now retained by the `sampleBuffer`

    if (status != noErr) {
      NSLog(@"failed to create sample buffer for decoding: %d", (int)status);
      return NULL;
    }
  }

  __block CVPixelBufferRef pixelBuffer = NULL;
  OSStatus status = VTDecompressionSessionDecodeFrameWithOutputHandler(
      manager.session, sampleBuffer, 0, 0,
      ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer,
        CMTime pts, CMTime duration) {
        if (status == noErr && !(flags & kVTDecodeInfo_FrameDropped)) {
          CFRetain(imageBuffer);
          pixelBuffer = imageBuffer;
        }
      });

  // The sample buffer is now retained by the decompression session as long as
  // it needs it, so our retain isn't necessary.
  CFRelease(sampleBuffer);

  if (status != noErr) {
    NSLog(@"failed to decode frame: %d", (int)status);
    if (pixelBuffer != NULL) CFRelease(pixelBuffer);
    return NULL;
  }
  if (pixelBuffer == NULL) {
    NSLog(@"failed to decode frame: no pixel buffer");
    return NULL;
  }

  CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
  return pixelBuffer; // returning the pixel buffer so no call to `CFRelease`
}

@end
