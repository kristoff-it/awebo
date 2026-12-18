#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

typedef struct {
  UInt8 image_format;
  UInt8 *ptr1;
  UInt8 *ptr2;
  UInt8 *ptr3;
  UInt32 stride1;
  UInt32 stride2;
  UInt32 stride3;
} InMemoryImage;

InMemoryImage frameGetImage(CVPixelBufferRef pixelBuffer) {
  OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);

  switch (pixelFormat) {
  case kCVPixelFormatType_420YpCbCr8Planar: {
    // --- Plane 0: Luma (Y) ---
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    uint8_t *yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);

    // --- Plane 1: Cb ---
    size_t cbStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    uint8_t *cbPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);

    // --- Plane 2: Cr ---
    size_t crStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 2);
    uint8_t *crPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 2);

    return (InMemoryImage){0, yPlane,  cbPlane,  crPlane,
                              yStride, cbStride, crStride};
  }
  case kCVPixelFormatType_420YpCbCr8PlanarFullRange: {
    // --- Plane 0: Luma (Y) ---
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    uint8_t *yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);

    // --- Plane 1: Cb ---
    size_t cbStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    uint8_t *cbPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);

    // --- Plane 2: Cr ---
    size_t crStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 2);
    uint8_t *crPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 2);

    return (InMemoryImage){1, yPlane,  cbPlane,  crPlane,
                              yStride, cbStride, crStride};
  }
  case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: {
    // --- Plane 0: Luma (Y) ---
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    uint8_t *yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);

    // --- Plane 1: Chroma (CbCr, interleaved) ---
    size_t cbcrStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    uint8_t *cbcrPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);

    return (InMemoryImage){2, yPlane,  cbcrPlane,  NULL,
                              yStride, cbcrStride, 0};
  }
  case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: {
    // --- Plane 0: Luma (Y) ---
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
    uint8_t *yPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);

    // --- Plane 1: Chroma (CbCr, interleaved) ---
    size_t cbcrStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
    uint8_t *cbcrPlane = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);

    return (InMemoryImage){3, yPlane,  cbcrPlane,  NULL,
                              yStride, cbcrStride, 0};
  }

  case kCVPixelFormatType_32BGRA: {
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
    void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
    uint8_t *pixels = (uint8_t *)baseAddress;

    return (InMemoryImage){4, pixels,      NULL, NULL,
                              bytesPerRow, 0,    0};
  }

  default:
    NSLog(@"requested unsupported pixel format: %c%c%c%c",
          *((UInt8 *)&pixelFormat), *(((UInt8 *)&pixelFormat) + 1),
          *(((UInt8 *)&pixelFormat) + 2), *(((UInt8 *)&pixelFormat) + 3));
    __builtin_unreachable();
  }
}

UInt32 frameGetWidth(CVPixelBufferRef pixelBuffer) {
  return (UInt32)CVPixelBufferGetWidth(pixelBuffer);
}

UInt32 frameGetHeight(CVPixelBufferRef pixelBuffer) {
  return (UInt32)CVPixelBufferGetHeight(pixelBuffer);
}

void frameRelease(CVPixelBufferRef pixelBuffer) {
  CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
  CFRelease(pixelBuffer);
}
