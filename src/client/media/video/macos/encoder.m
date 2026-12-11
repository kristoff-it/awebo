#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>

typedef struct {
  UInt32 width;
  UInt32 height;
  UInt32 fps;
  UInt8 color_repr;
} Config;

void aweboProcessEncodedFrame(
  void *userdata,
  const char *data,
  UInt32 data_len,
  const char *extradata,
  UInt32 extradata_len,
  UInt64 pts_ms);

@interface EncoderManager : NSObject
@property void *userdata;
@property Config config;
@property(nonatomic, assign) VTCompressionSessionRef session;
@end

@implementation EncoderManager
void *encoderManagerInit(void *userdata, const Config *config, CMVideoCodecType *codecOut) {
  CMVideoCodecType selectedCodec = kCMVideoCodecType_H264;
  // TODO: use HEVC if supported; temporarily disabled to have all clients use h264
  // if (@available(macOS 10.13, *)) {
  //   if (VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)) {
  //     selectedCodec = kCMVideoCodecType_HEVC;
  //   }
  // }

  *codecOut = selectedCodec;

  EncoderManager *manager = [[EncoderManager alloc] init];

  VTCompressionSessionRef session;
  OSStatus status = VTCompressionSessionCreate(
      kCFAllocatorDefault,
      config->width,
      config->height,
      selectedCodec,
      NULL,                     // encoderSpecification (nil = let VT choose)
      NULL,                     // sourceImageBufferAttributes
      NULL,                     // compressedDataAllocator
      EncodedFrameCallback,     // output callback
      (__bridge void *)manager, // refcon
      &session);

  if (status != noErr) {
    NSLog(@"VTCompressionSessionCreate failed: %d", (int)status);
    return NULL;
  }

  VTSessionSetProperty(session,
                       kVTCompressionPropertyKey_ExpectedFrameRate,
                       (__bridge CFTypeRef) @(config->fps));

  // Real-time encoding priority
  VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime,
                       kCFBooleanTrue);

  // Constant bitrate ~3 Mbps
  VTSessionSetProperty(session,
                       kVTCompressionPropertyKey_AverageBitRate,
                       (__bridge CFTypeRef) @(3000000));

  // Keyframe interval (2 seconds at 30fps)
  VTSessionSetProperty(session,
                       kVTCompressionPropertyKey_MaxKeyFrameInterval,
                       (__bridge CFTypeRef) @(60));

  // Prefer hardware
  VTSessionSetProperty(
      session,
      kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
      kCFBooleanTrue);

  // TODO: h264-specific
  // No B-frames
  VTSessionSetProperty(session,
                       kVTCompressionPropertyKey_AllowFrameReordering,
                       kCFBooleanFalse);

  // TODO: h264-specific
  // fast encoding
  VTSessionSetProperty(
      session,
      kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
      kCFBooleanTrue);

  if (config->color_repr == 0) { // BT.601
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_601_4);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_SMPTE_C);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_TransferFunction,
                         kCVImageBufferTransferFunction_ITU_R_709_2);
  } else if (config->color_repr == 1) { // BT.709
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_YCbCrMatrix,
                         kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_ColorPrimaries,
                         kCVImageBufferColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(session,
                         kVTCompressionPropertyKey_TransferFunction,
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
  manager.session = NULL;
}
void encoderManagerFrame(void *ptr, CVPixelBufferRef pixelBuffer, UInt64 pts_ms) {
  EncoderManager *manager = (__bridge EncoderManager *)ptr;

  VTEncodeInfoFlags flags;
  OSStatus status = VTCompressionSessionEncodeFrame(
      manager.session,
      pixelBuffer,
      CMTimeMake(pts_ms, 1000),
      CMTimeMake(1, manager.config.fps),
      NULL, // frameProperties (nil = defaults)
      NULL, // sourceFrameRefCon
      &flags);

  if (status != noErr) {
    NSLog(@"VTCompressionSessionEncodeFrame failed: %d", (int)status);
  }
}

static void EncodedFrameCallback(void *outputCallbackRefCon,
                                 void *sourceFrameRefCon, OSStatus status,
                                 VTEncodeInfoFlags infoFlags,
                                 CMSampleBufferRef sampleBuffer) {
  EncoderManager *manager = (__bridge EncoderManager *)outputCallbackRefCon;

  if (status != noErr || !sampleBuffer) {
    NSLog(@"Encode error: %d", (int)status);
    return;
  }
  
  BOOL isKeyFrame = NO;
  NSData *extradata = NULL;

  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef attachment = CFArrayGetValueAtIndex(attachments, 0);
    CFBooleanRef notSync = CFDictionaryGetValue(attachment, kCMSampleAttachmentKey_NotSync);
    isKeyFrame = (notSync == NULL || !CFBooleanGetValue(notSync));
    extradata = GetExtraData(sampleBuffer);
  }

  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
  size_t totalLength = 0;
  char *dataPointer = NULL;
  CMBlockBufferGetDataPointer(block, 0, NULL, &totalLength, &dataPointer);

  // NSLog(@"%@ frame encoded, size: %zu bytes", isKeyFrame ? @" Key" : @" Delta", totalLength);
  
  CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
  UInt64 pts_ms = pts.value * 1000 / pts.timescale;
  if (isKeyFrame) {
    aweboProcessEncodedFrame(manager.userdata, dataPointer, totalLength,
        extradata.bytes, extradata.length, pts_ms);
  } else {
    aweboProcessEncodedFrame(manager.userdata, dataPointer, totalLength,
        NULL, 0, pts_ms);
  }
}

static NSData *GetExtraData(CMSampleBufferRef sampleBuffer) {
  CMFormatDescriptionRef format =
      CMSampleBufferGetFormatDescription(sampleBuffer);

  if (!format)
    return nil;

  CFDictionaryRef atoms = CMFormatDescriptionGetExtension(
      format, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);

  if (!atoms)
    return nil;

  CFDataRef avcC = CFDictionaryGetValue(atoms, CFSTR("avcC"));

  if (!avcC)
    return nil;

  return [(__bridge NSData *)avcC copy];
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
