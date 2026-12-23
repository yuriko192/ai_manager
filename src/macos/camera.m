#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#include <stdatomic.h>
#include <string.h>

// Nothing here waits for the user, so that camera.zig can poll and stop at any time.

// Keep in sync with check() in camera.zig.
enum {
    CAM_OK = 0,
    CAM_WAITING = 1,
    CAM_DENIED = 2,
    CAM_NONE = 3,
    CAM_FAILED = 4,
    CAM_TOO_LONG = 5,
};

@interface QrScanner : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(atomic, copy) NSString *payload;
@property(nonatomic, strong) AVCaptureSession *session;
@end

@implementation QrScanner

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {
    if (self.payload) return;
    CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixels) return;

    VNDetectBarcodesRequest *request = [[VNDetectBarcodesRequest alloc] init];
    request.symbologies = @[ VNBarcodeSymbologyQR ];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pixels options:@{}];
    if (![handler performRequests:@[ request ] error:nil]) return;

    for (VNBarcodeObservation *code in request.results) {
        if (code.payloadStringValue.length > 0) {
            self.payload = code.payloadStringValue;
            return;
        }
    }
}

@end

// Asks for permission the first time, and returns CAM_WAITING until the user has answered.
int cam_access(void) {
    static atomic_bool asking;
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]) {
    case AVAuthorizationStatusAuthorized:
        return CAM_OK;
    case AVAuthorizationStatusNotDetermined:
        if (!atomic_exchange(&asking, true)) {
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
                                     completionHandler:^(BOOL ok) {
                                       atomic_store(&asking, false);
                                     }];
        }
        return CAM_WAITING;
    default:
        return CAM_DENIED;
    }
}

// On CAM_OK, `out` holds a scanner that must be passed to cam_stop.
int cam_start(void **out) {
    @autoreleasepool {
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        if (!device) return CAM_NONE;
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:nil];
        if (!input) return CAM_FAILED;

        AVCaptureSession *session = [[AVCaptureSession alloc] init];
        if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720])
            session.sessionPreset = AVCaptureSessionPreset1280x720;
        if (![session canAddInput:input]) return CAM_FAILED;
        [session addInput:input];

        QrScanner *scanner = [[QrScanner alloc] init];
        scanner.session = session;
        AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
        // Frames that arrive while Vision is busy are dropped, so detection never falls behind.
        output.alwaysDiscardsLateVideoFrames = YES;
        [output setSampleBufferDelegate:scanner queue:dispatch_queue_create("qr-scan", DISPATCH_QUEUE_SERIAL)];
        if (![session canAddOutput:output]) return CAM_FAILED;
        [session addOutput:output];

        [session startRunning];
        if (!session.running) return CAM_FAILED;
        *out = (void *)CFBridgingRetain(scanner);
        return CAM_OK;
    }
}

// Copies the text of the first QR code seen, or returns CAM_WAITING.
int cam_read(void *handle, char *out, size_t cap, size_t *len) {
    @autoreleasepool {
        NSString *payload = ((__bridge QrScanner *)handle).payload;
        if (!payload) return CAM_WAITING;
        const char *utf8 = payload.UTF8String;
        if (!utf8) return CAM_FAILED;
        *len = strlen(utf8);
        if (*len > cap) return CAM_TOO_LONG;
        memcpy(out, utf8, *len);
        return CAM_OK;
    }
}

void cam_stop(void *handle) {
    @autoreleasepool {
        QrScanner *scanner = CFBridgingRelease(handle);
        [scanner.session stopRunning];
    }
}
