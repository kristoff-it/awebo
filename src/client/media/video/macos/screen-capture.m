#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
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

void aweboScreenCapturePushFrame(void *, CVPixelBufferRef, UInt64);

void aweboScreenCaptureUpdate(void *);

// --------------------------

@interface ScreenCaptureManager : NSObject <SCContentSharingPickerObserver,
                                            SCStreamDelegate, SCStreamOutput>
@property(strong) SCContentSharingPicker *picker;
@property(strong) SCStream *stream;
@property void *userdata;
@property int32_t width;
@property int32_t height;
@property int32_t fps;
@end

@implementation ScreenCaptureManager

void *screenCaptureManagerInit(void *userdata) {
  NSLog(@"creating capture manager");
  ScreenCaptureManager *manager = [[ScreenCaptureManager alloc] init];
  manager.userdata = userdata;

  return (__bridge_retained void *)manager;
}

void screenCaptureManagerDeinit(void *ptr) {
  ScreenCaptureManager *scm = (__bridge_transfer ScreenCaptureManager *)ptr;
  DDAssertLastRef(scm);
}

void screenCaptureManagerShowPicker(void *manager, UInt32 width, UInt32 height,
                                    UInt8 fps) {
  ScreenCaptureManager *self = (__bridge ScreenCaptureManager *)manager;
  self.width = width;
  self.height = height;
  self.fps = fps;
  [self showPicker];
}

- (void)showPicker {
  NSLog(@"showing picker!");
  // Create the picker
  self.picker = [SCContentSharingPicker sharedPicker];

  // Set yourself as the observer
  [self.picker addObserver:self];

  // Show the picker (this is async, returns immediately)
  self.picker.active = YES;
  [self.picker present];

  // Alternative: Present from a specific window
  // [self.picker presentPickerForWindow:myNSWindow];
}

// MARK: - SCContentSharingPickerObserver

- (void)contentSharingPicker:(SCContentSharingPicker *)picker
          didCancelForStream:(SCStream *)stream {
  NSLog(@"User cancelled picker");
  aweboScreenCaptureUpdate(self.userdata);
}

- (void)contentSharingPicker:(SCContentSharingPicker *)picker
         didUpdateWithFilter:(SCContentFilter *)filter
                   forStream:(SCStream *)stream {
  NSLog(@"User selected content");

  aweboScreenCaptureUpdate(self.userdata);
  [self startCaptureWithFilter:filter];
}

- (void)contentSharingPickerStartDidFailWithError:(NSError *)error {
  NSLog(@"Picker failed to start: %@", error);
  aweboScreenCaptureUpdate(self.userdata);
}

// MARK: - Start Capture

- (void)startCaptureWithFilter:(SCContentFilter *)filter {

  // Configure the stream
  SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
  config.width = self.width;
  config.height = self.height;
  config.minimumFrameInterval = CMTimeMake(1, self.fps);

  // TODO: currently these values are hardcoded to match a hardcoded `.{ .yuv =
  // .bt709f }` in Awebo
  config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
  config.colorSpaceName = kCGColorSpaceITUR_709;
  config.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2;

  config.ignoreGlobalClipDisplay = true;
  config.ignoreGlobalClipSingleWindow = true;
  config.scalesToFit = true;
  config.preservesAspectRatio = false;
  // config.showMouseClicks = false;
  // config.showsCursor = true;

  // AUDIO CONFIGURATION
  config.capturesAudio = NO;
  config.sampleRate = 48000;
  config.channelCount = 2; // Stereo

  // Exclude your own app's audio from capture
  config.excludesCurrentProcessAudio = YES;

  // Create stream with the filter from picker
  self.stream = [[SCStream alloc] initWithFilter:filter
                                   configuration:config
                                        delegate:self];
  // Add output handler
  dispatch_queue_t queue = dispatch_queue_create(
      "awebo.awebo.awebo.screenshare", DISPATCH_QUEUE_SERIAL);

  NSError *error = nil;
  [self.stream addStreamOutput:self
                          type:SCStreamOutputTypeScreen
            sampleHandlerQueue:queue
                         error:&error];

  if (error) {
    NSLog(@"Failed to add video output: %@", error);
    aweboScreenCaptureUpdate(self.userdata);
    return;
  }

  // Add AUDIO output
  [self.stream addStreamOutput:self
                          type:SCStreamOutputTypeAudio
            sampleHandlerQueue:queue
                         error:&error];

  if (error) {
    NSLog(@"Failed to add audio output: %@", error);
    aweboScreenCaptureUpdate(self.userdata);
    return;
  }

  // Start the stream
  NSLog(@"stream is nil? %p", self.stream);
  [self.stream startCaptureWithCompletionHandler:^(NSError *error) {
    if (error) {
      aweboScreenCaptureUpdate(self.userdata);
      NSLog(@"Failed to start capture: %@", error);
    } else {
      NSLog(@"Capture started successfully");
    }
  }];
}

// MARK: - SCStreamDelegate & SCStreamOutput

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  NSLog(@"Stream stopped: %@", error);
  aweboScreenCaptureUpdate(self.userdata);
}

- (void)stream:(SCStream *)stream
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
                   ofType:(SCStreamOutputType)type {
  if (type == SCStreamOutputTypeScreen) {
    [self processVideoFrame:sampleBuffer];
  } else if (type == SCStreamOutputTypeAudio) {
    [self processAudioBuffer:sampleBuffer];
  }
}

- (void)processVideoFrame:(CMSampleBufferRef)sampleBuffer {
  CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
  CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
  CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
  CFRetain(pixelBuffer); // freed by Zig code calling `frameRelease` (defined in
                         // `frame.m`)
  aweboScreenCapturePushFrame(self.userdata, pixelBuffer,
                              pts.value * 1000 / pts.timescale);
}

- (void)processAudioBuffer:(CMSampleBufferRef)audioBuffer {
  CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(audioBuffer);

  size_t lengthAtOffset;
  size_t totalLength;
  char *dataPointer;

  OSStatus status = CMBlockBufferGetDataPointer(blockBuffer, 0, &lengthAtOffset,
                                                &totalLength, &dataPointer);

  if (status == kCMBlockBufferNoErr) {
    // dataPointer now points to raw audio data
    // totalLength is the size in bytes

    // Get format info
    CMFormatDescriptionRef format =
        CMSampleBufferGetFormatDescription(audioBuffer);
    const AudioStreamBasicDescription *asbd =
        CMAudioFormatDescriptionGetStreamBasicDescription(format);

    // Typically:
    // asbd->mSampleRate = 48000
    // asbd->mChannelsPerFrame = 2
    // asbd->mFormatID = kAudioFormatLinearPCM
    // asbd->mFormatFlags = kAudioFormatFlagIsFloat

    // Copy or encode the audio
    // memcpy(yourBuffer, dataPointer, totalLength);
    // NSLog(@"received audio sample rate: %f", asbd->mSampleRate);
  } else {
    NSLog(@"error getting audio data: %i", (int)status);
  }
}

// MARK: - Cleanup
void screenCaptureManagerStopCapture(void *manager) {
  ScreenCaptureManager *self = (__bridge ScreenCaptureManager *)manager;
  aweboScreenCaptureUpdate(self.userdata);
  [self stopCapture];
}

- (void)stopCapture {
  dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
  [self.stream stopCaptureWithCompletionHandler:^(NSError *error) {
    if (error) {
      NSLog(@"Error stopping: %@", error);
    }
    dispatch_semaphore_signal(stopped);
  }];
  [self.picker removeObserver:self];
  dispatch_semaphore_wait(stopped, DISPATCH_TIME_FOREVER);
  // no dispatch_release call, we're using ARC
}

- (void)invalidate {
  if (_stream) {
    [_stream stopCaptureWithCompletionHandler:^(NSError *error) {
      if (error) {
        NSLog(@"Error stopping: %@", error);
      }
    }];
    _stream = NULL;
  }
}

- (void)dealloc {
  [self invalidate];
}

@end
