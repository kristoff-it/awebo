#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>

typedef struct {
  UInt32 width;
  UInt32 height;
  UInt32 fps;
  UInt32 bit_rate;
  UInt8 color_repr;
} Config;

void aweboProcessEncodedFrame(void *userdata, const char *data, UInt32 data_len,
                              UInt64 pts_ms, bool keyframe);

@interface EncoderManager : NSObject
@property void *userdata;
@property Config config;
@property CFDataRef extradata;
@property bool force_keyframe;
@property(nonatomic, assign) VTCompressionSessionRef session;
@end

@implementation EncoderManager
void *encoderManagerInit(void *userdata, const Config *config,
                         CMVideoCodecType *codecOut,
                         const void **extradataPtrOut,
                         UInt32 *extradataLenOut) {
  CMVideoCodecType selectedCodec = kCMVideoCodecType_H264;
  // TODO: use HEVC if supported; temporarily disabled to have all clients use
  // h264 if (@available(macOS 10.13, *)) {
  //   if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
  //     selectedCodec = kCMVideoCodecType_HEVC;
  //   }
  // }

  *codecOut = selectedCodec;

  EncoderManager *manager = [[EncoderManager alloc] init];

  VTCompressionSessionRef session;
  OSStatus status = VTCompressionSessionCreate(
      kCFAllocatorDefault, config->width, config->height, selectedCodec,
      NULL, // encoderSpecification (`NULL` = let VT choose)
      NULL, // sourceImageBufferAttributes
      NULL, // compressedDataAllocator
      NULL, // callback (`NULL` because we use
            // `VTCompressionSessionEncodeFrameWithOutputHandler`)
      NULL, // refcon (`NULL` because callback is `NULL`)
      &session);

  if (status != noErr) {
    NSLog(@"VTCompressionSessionCreate failed: %d", (int)status);
    return NULL;
  }

  VTSessionSetProperty(session, kVTCompressionPropertyKey_ExpectedFrameRate,
                       (__bridge CFTypeRef) @(config->fps));

  VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime,
                       kCFBooleanTrue);

  VTSessionSetProperty(session, kVTCompressionPropertyKey_AverageBitRate,
                       (__bridge CFTypeRef) @(config->bit_rate));

  VTSessionSetProperty(session, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                       (__bridge CFTypeRef) @(60));

  VTSessionSetProperty(
      session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
      kCFBooleanTrue);

  // TODO: h264-specific
  // No B-frames
  VTSessionSetProperty(session, kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanFalse);

  // TODO: h264-specific
  // fast encoding
  VTSessionSetProperty(
      session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
      kCFBooleanTrue);

  if (config->color_repr == 0) { // BT.601
    VTSessionSetProperty(session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_601_4);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_SMPTE_C);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
  } else if (config->color_repr == 1) { // BT.709
    VTSessionSetProperty(session, kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
  } else {
    NSLog(@"Zig requested unknown color_repr: %d", (int)config->color_repr);
    __builtin_unreachable();
  }

  status = VTCompressionSessionPrepareToEncodeFrames(session);
  if (status != noErr) {
    NSLog(@"CTCompressionsessionPrepareToEncodeFrames failed: %d", (int)status);
    return NULL;
  }

  // We need to retrieve the extradata for this stream. Unfortunately, this
  // VideoToolkit compression API literally does not give us access to that
  // information until we encode a frame (at which point we can retrieve it from
  // the sample buffer). ffmpeg (libavcodec) solves this problem by creating a
  // second encoder with an identical configuration, sending it a dummy frame,
  // and using that sample buffer's extradata; this relies on the assumption
  // that the extradata will be the same between the two sessions, which is a
  // reasonable assumption, but one we would ideally not make. Therefore, we use
  // a slightly safer (and slightly more efficient!) strategy here: we send our
  // *main* encoder a dummy frame and use *its* extradata.
  {
    CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(session);
    CVPixelBufferRef tmp_pix_buf;
    status = CVPixelBufferPoolCreatePixelBuffer(NULL, pool, &tmp_pix_buf);
    if (status != noErr) {
      NSLog(@"CVPixelBufferPoolCreatePixelBuffer failed: %d", (int)status);
      return NULL;
    }
    VTCompressionSessionEncodeFrameWithOutputHandler(
        session, tmp_pix_buf, CMTimeMake(0, 1000), kCMTimeInvalid, NULL, NULL,
        ^(OSStatus status, VTEncodeInfoFlags flags,
          CMSampleBufferRef sampleBuffer) {
          if (status != noErr) {
            NSLog(@"Encode error: %d", (int)status);
          } else {
            CFDataRef frameExtradata = GetSampleBufferExtradata(sampleBuffer);
            manager.extradata = CFDataCreateCopy(NULL, frameExtradata);
          }
        });
    VTCompressionSessionCompleteFrames(session, kCMTimeIndefinite);
  }
  // The dummy frame we just encoded will have been made a keyframe, so the next
  // frame (which will be our first "real" frame) is not guaranteed to be a
  // keyframe. To ensure that it is anyway, set our `force_keyframe` flag now to
  // request the next frame be encoded as a keyframe.
  manager.force_keyframe = true;

  if (manager.extradata == NULL) {
    NSLog(@"failed to retrieve extradata");
    return NULL;
  }

  *extradataPtrOut = CFDataGetBytePtr(manager.extradata);
  *extradataLenOut = CFDataGetLength(manager.extradata);

  manager.userdata = userdata;
  manager.config = *config;
  manager.session = session;
  return (__bridge_retained void *)manager;
}
void encoderManagerDeinit(void *ptr) {
  EncoderManager *manager = (__bridge_transfer EncoderManager *)ptr;
  VTCompressionSessionCompleteFrames(manager.session, kCMTimeIndefinite);
  VTCompressionSessionInvalidate(manager.session);
  CFRelease(manager.session);
  CFRelease(manager.extradata);
  manager.session = NULL;
  manager.extradata = NULL;
}
void encoderManagerFrame(void *ptr, CVPixelBufferRef pixelBuffer,
                         UInt64 pts_ms) {
  EncoderManager *manager = (__bridge EncoderManager *)ptr;

  CFDictionaryRef frameProperties = NULL; // NULL = defaults
  if (manager.force_keyframe) {
    manager.force_keyframe = false;
    const void *keys[1] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
    const void *values[1] = {kCFBooleanTrue};
    frameProperties = CFDictionaryCreate(NULL, keys, values, 1, NULL, NULL);
  }
  OSStatus status = VTCompressionSessionEncodeFrameWithOutputHandler(
      manager.session, pixelBuffer, CMTimeMake(pts_ms, 1000),
      CMTimeMake(1, manager.config.fps), frameProperties,
      NULL, // infoFlagsOut
      ^(OSStatus status, VTEncodeInfoFlags flags,
        CMSampleBufferRef sampleBuffer) {
        if (status != noErr) {
          NSLog(@"Encode error: %d", (int)status);
        } else {
          ProcessEncodedFrame(sampleBuffer, manager.userdata);
        }
      });

  if (status != noErr) {
    NSLog(@"VTCompressionSessionEncodeFrame failed: %d", (int)status);
  }
}

static void ProcessEncodedFrame(CMSampleBufferRef sampleBuffer,
                                void *userdata) {
  if (!sampleBuffer)
    return;

  bool keyframe = false;

  CFArrayRef attachments =
      CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef attachment = CFArrayGetValueAtIndex(attachments, 0);
    CFBooleanRef notSync =
        CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_NotSync);
    keyframe = (notSync == NULL || !CFBooleanGetValue(notSync));
  }

  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
  size_t totalLength = 0;
  char *dataPointer = NULL;
  CMBlockBufferGetDataPointer(block, 0, NULL, &totalLength, &dataPointer);

  CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
  UInt64 pts_ms = pts.value * 1000 / pts.timescale;
  aweboProcessEncodedFrame(userdata, dataPointer, totalLength, pts_ms,
                           keyframe);
}

static CFDataRef GetSampleBufferExtradata(CMSampleBufferRef sampleBuffer) {
  if (!sampleBuffer)
    return NULL;

  CMFormatDescriptionRef format =
      CMSampleBufferGetFormatDescription(sampleBuffer);

  if (!format)
    return NULL;

  CFDictionaryRef atoms = CMFormatDescriptionGetExtension(
      format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);

  if (!atoms)
    return NULL;

  return CFDictionaryGetValue(atoms, CFSTR("avcC"));
}

void encoderManagerDumpCodecs(void) {
  CFArrayRef encoders = NULL;
  VTCopyVideoEncoderList(NULL, &encoders);

  NSArray *encoderList = CFBridgingRelease(encoders);
  NSLog(@"\n=== Available Video Encoders (%lu) ===", encoderList.count);

  for (NSDictionary *encoder in encoderList) {
    NSLog(@"  [%@] %@\n"
          @"       CodecType : %@\n"
          @"       ID        : %@\n"
          @"       Hardware  : %@",
          encoder[(id)kVTVideoEncoderList_CodecName],
          encoder[(id)kVTVideoEncoderList_EncoderName],
          encoder[(id)kVTVideoEncoderList_CodecType],
          encoder[(id)kVTVideoEncoderList_EncoderID],
          encoder[(id)kVTVideoEncoderList_IsHardwareAccelerated] ?: @NO);
  }

  // // --- Decoder codecs ---
  // CFArrayRef decoders = NULL;
  // VTCopyVideoDecoderList(NULL, &decoders);

  // NSArray *decoderList = CFBridgingRelease(decoders);
  // NSLog(@"\n=== Available Video Decoders (%lu) ===", decoderList.count);

  // for (NSDictionary *decoder in decoderList) {
  //   NSLog(@"  [%@]\n"
  //         @"       CodecType : %@\n"
  //         @"       ID        : %@",
  //         decoder[(id)kVTDecoderList_DecoderName],
  //         decoder[(id)kVTDecoderList_CodecType],
  //         decoder[(id)kVTDecoderList_DecoderID]);
  // }
}

@end
