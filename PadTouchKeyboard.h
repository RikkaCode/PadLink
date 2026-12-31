#import <Cocoa/Cocoa.h>

@protocol PadTouchKeyboardDelegate <NSObject>
- (void)touchKeyboardWillSendReturn;
- (void)touchKeyboardDidTapGlobe;
- (void)touchKeyboardDidRequestHide;
@end

void PadLinkPostVirtualKey(CGKeyCode keyCode, CGEventFlags flags);
void PadLinkPostControlSpaceHotkey(void);

@interface PadTouchKeyboard : NSObject

@property (nonatomic, weak) id<PadTouchKeyboardDelegate> delegate;
@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, readonly) CGRect cgWindowFrame;
@property (nonatomic, assign) BOOL chineseMode;
@property (nonatomic, assign) BOOL singleLineMode;
@property (nonatomic, assign) BOOL imeComposing;
@property (nonatomic, copy) NSString *imeShortLabel;

- (void)showAnimated:(BOOL)animated;
- (void)hideAnimated:(BOOL)animated;
- (void)resetToDefaultPosition;
- (BOOL)containsCGPoint:(CGPoint)cgPoint;

@end
