#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, PLEdgeMode) {
    PLEdgeModeAdaptive = 0, // Auto-detect Left / Right / Bottom edge push
    PLEdgeModeRight    = 1,
    PLEdgeModeLeft     = 2,
    PLEdgeModeBottom   = 3,
    PLEdgeModeManual   = 4, // Only via menu button or Ctrl+Opt+Tab
};

@protocol PadUSBShareHostDelegate <NSObject>
- (void)usbShareHostStateDidChange;
@end

@interface PadUSBShareHost : NSObject
@property (nonatomic, weak) id<PadUSBShareHostDelegate> delegate;
@property (nonatomic, readonly) BOOL usbConnected;
@property (nonatomic, readonly, copy) NSString *usbDevicePath;
@property (nonatomic, readonly) BOOL lanPeerDetected;
@property (nonatomic, readonly) CGSize padScreenSize;
@property (nonatomic, assign) BOOL sharingEnabled;     // Master ON/OFF ("开始共享键鼠")
@property (nonatomic, readonly) BOOL controllingPad;   // Currently capturing Mac input -> Pad
@property (nonatomic, readonly, copy) NSString *lastErrorMessage;
@property (nonatomic, assign) PLEdgeMode edgeMode;
@property (nonatomic, assign) CGFloat speedScale;      // 0.0 = adaptive, else multiplier
@property (nonatomic, assign) BOOL syncClipboard;

- (void)startMonitoring;
- (void)stopAll;
- (BOOL)toggleSharingEnabled;
- (void)enterPadControlManually;
- (void)returnToMacControl;
@end

@protocol PadUSBShareClientDelegate <NSObject>
- (void)usbShareClientRemoteControlChanged:(BOOL)active;
@end

@interface PadUSBShareClient : NSObject
@property (nonatomic, weak) id<PadUSBShareClientDelegate> delegate;
@property (nonatomic, readonly) BOOL remoteControlActive;
@property (nonatomic, readonly) BOOL hostPeerReachable;
- (void)startListening;
- (void)stopListening;
- (void)requestHostToggleSharing;
- (void)ensurePadCursorVisible;
- (void)handleLocalPadPointerEvent:(NSEvent *)event;
- (void)handleLocalPadStylusDown;
@end
