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
@property(nonatomic, assign) CMVideoFormatDescriptionRef format;
@end

@implementation DecoderManager
void *decoderManagerInit() {
  DecoderManager *manager = [[DecoderManager alloc] init];
  return (__bridge_retained void *)manager;
}

void decoderManagerDeinit(void *ptr) {
  DecoderManager *manager = (__bridge_transfer DecoderManager *)ptr;
  decoderManagerReset(ptr);
  DDAssertLastRef(manager);
}

void decoderManagerReset(void *ptr) {
  DecoderManager *manager = (__bridge DecoderManager *)ptr;
  VTDecompressionSessionInvalidate(manager.session);
  CFRelease(manager.session);
  manager.session = NULL;
  manager.format = NULL;
}

BOOL decoderManagerFrame(void *ptr, size_t pts, UInt8 *data, size_t data_len,
                         size_t params_len, const UInt8 *params[],
                         size_t params_sizes[], CVImageBufferRef imgOut) {
  DecoderManager *manager = (__bridge DecoderManager *)ptr;

  if (manager.session == NULL) {
    BOOL ok = [manager createSession:params_len
                          withParams:params
                           withSizes:params_sizes];
    if (!ok) {
      return false;
    }
  }

  CMBlockBufferRef block = NULL;
  OSStatus status = CMBlockBufferCreateWithMemoryBlock(
      kCFAllocatorDefault, (void *)data, data_len,
      kCFAllocatorNull, // we own this memory
      NULL, 0, data_len, 0, &block);

  CMSampleTimingInfo timing = {.presentationTimeStamp = pts};

  CMSampleBufferRef sampleBuffer = NULL;
  status = CMSampleBufferCreateReady(NULL, block, manager.format, 1, 1, &timing,
                                     1, &data_len, &sampleBuffer);
  if (status != noErr) {
    NSLog(@"failed to create sample buffer for decoding: %d", (int)status);
    return NO;
  }

  __block CVImageBufferRef imgOutTemp = NULL;

  status = VTDecompressionSessionDecodeFrameWithOutputHandler(
      manager.session, sampleBuffer, 0, 0,
      ^(OSStatus status, VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer,
        CMTime pts, CMTime duration) {
        if (status == noErr && !(flags & kVTDecodeInfo_FrameDropped)) {
          CVPixelBufferRetain(imageBuffer);
          imgOutTemp = imageBuffer;
        }
      });

  if (status != noErr) {
    NSLog(@"failed to decode frame: %d", (int)status);
    return NO;
  }

  imgOut = imgOutTemp;
  return YES;
}

- (BOOL)createSession:(size_t)params_len
           withParams:(const UInt8 **)params
            withSizes:(size_t *)params_sizes {

  NSAssert(params_len == 2, @"TODO: support non h264 session creation");
  NSAssert(params != NULL,
           @"no decoder session but tried to decode non-keyframe");

  CMVideoFormatDescriptionRef format = NULL;
  OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
      kCFAllocatorDefault, params_len, params, params_sizes, 4, &format);
  if (status != noErr) {
    NSLog(@"Failed to create h264 format: %d", (int)status);
    return NO;
  }

  VTDecompressionSessionRef session = NULL;
  status = VTDecompressionSessionCreate(kCFAllocatorDefault, format, NULL, NULL,
                                        NULL, &session);

  if (status != noErr) {
    NSLog(@"Failed to create decoder session: %d", (int)status);
    return NO;
  }

  status = VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime,
                                kCFBooleanTrue);

  if (status != noErr) {
    NSLog(@"warning: failed to set decoder to realtime: %d", (int)status);
  }

  self.format = format;
  self.session = session;

  return YES;
}

@end