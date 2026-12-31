#import "PadTouchKeyboard.h"
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(NSInteger, PLKeyPage) {
    PLKeyPageLetters = 0,
    PLKeyPageNumbers = 1,
    PLKeyPageSymbols = 2,
};

typedef NS_ENUM(NSInteger, PLShiftState) {
    PLShiftOff = 0,
    PLShiftOnce = 1,
    PLShiftLocked = 2,
};

typedef NS_ENUM(NSInteger, PLKeyAction) {
    PLKeyActionVirtualKey = 0,
    PLKeyActionUnicode,
    PLKeyActionShift,
    PLKeyActionBackspace,
    PLKeyActionReturn,
    PLKeyActionSpace,
    PLKeyActionGlobe,
    PLKeyActionPageNumbers,
    PLKeyActionPageSymbols,
    PLKeyActionPageLetters,
    PLKeyActionHide,
    PLKeyActionShortcut,
};

@interface PLKeySpec : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *zhLabel;
@property (nonatomic, copy) NSString *flickLabel;
@property (nonatomic, assign) PLKeyAction action;
@property (nonatomic, assign) CGKeyCode keyCode;
@property (nonatomic, assign) CGEventFlags keyFlags;
@property (nonatomic, copy) NSString *unicodeText;
@property (nonatomic, assign) BOOL hasFlick;
@property (nonatomic, assign) CGKeyCode flickKeyCode;
@property (nonatomic, assign) CGEventFlags flickFlags;
@property (nonatomic, copy) NSString *flickUnicode;
@property (nonatomic, assign) CGFloat weight;
@property (nonatomic, assign) BOOL isSpecialStyle;
@property (nonatomic, assign) BOOL isNumberRowKey;
@property (nonatomic, assign) BOOL repeatable;
@property (nonatomic, assign) NSRect frame;
@end

@implementation PLKeySpec
@end

static PLKeySpec *mkKey(NSString *label, CGKeyCode code, CGEventFlags flags, CGFloat weight, BOOL special) {
    PLKeySpec *k = [[PLKeySpec alloc] init];
    k.label = label;
    k.action = PLKeyActionVirtualKey;
    k.keyCode = code;
    k.keyFlags = flags;
    k.weight = weight;
    k.isSpecialStyle = special;
    return k;
}

static PLKeySpec *mkNumberKey(NSString *digit, CGKeyCode code, NSString *flickSym, CGEventFlags flickFlags) {
    PLKeySpec *k = mkKey(digit, code, 0, 1.0, NO);
    k.isNumberRowKey = YES;
    if (flickSym.length > 0) {
        k.hasFlick = YES;
        k.flickLabel = flickSym;
        k.flickKeyCode = code;
        k.flickFlags = flickFlags;
    }
    return k;
}

static PLKeySpec *mkLetter(NSString *label, CGKeyCode code, NSString *flickLabel, CGKeyCode flickCode, CGEventFlags flickFlags) {
    PLKeySpec *k = mkKey(label, code, 0, 1.0, NO);
    if (flickLabel.length > 0) {
        k.hasFlick = YES;
        k.flickLabel = flickLabel;
        k.flickKeyCode = flickCode;
        k.flickFlags = flickFlags;
    }
    return k;
}

static PLKeySpec *mkUnicodeKey(NSString *label, NSString *text, CGFloat weight) {
    PLKeySpec *k = [[PLKeySpec alloc] init];
    k.label = label;
    k.action = PLKeyActionUnicode;
    k.unicodeText = text;
    k.weight = weight;
    k.isSpecialStyle = NO;
    return k;
}

static PLKeySpec *mkAction(NSString *label, PLKeyAction act, CGFloat weight, BOOL special, BOOL repeatable) {
    PLKeySpec *k = [[PLKeySpec alloc] init];
    k.label = label;
    k.action = act;
    k.weight = weight;
    k.isSpecialStyle = special;
    k.repeatable = repeatable;
    return k;
}

static PLKeySpec *mkShortcut(NSString *label, CGKeyCode code, CGEventFlags flags, CGFloat weight) {
    PLKeySpec *k = mkKey(label, code, flags, weight, YES);
    k.action = PLKeyActionShortcut;
    return k;
}

static const int64_t kPadLinkSyntheticTag = 0x504C4E4BLL; // 'PLNK'

static void postSingleKeyEvent(CGEventSourceRef src, CGKeyCode code, BOOL keyDown, CGEventFlags flags) {
    CGEventRef ev = CGEventCreateKeyboardEvent(src, code, keyDown);
    if (!ev) return;
    CGEventSetFlags(ev, flags);
    CGEventSetIntegerValueField(ev, kCGEventSourceUserData, kPadLinkSyntheticTag);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

void PadLinkPostVirtualKey(CGKeyCode keyCode, CGEventFlags flags) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    if (flags & kCGEventFlagMaskCommand) {
        postSingleKeyEvent(src, kVK_Command, YES, flags);
    } else if (flags & kCGEventFlagMaskControl) {
        postSingleKeyEvent(src, kVK_Control, YES, flags);
    } else if (flags & kCGEventFlagMaskShift) {
        postSingleKeyEvent(src, kVK_Shift, YES, flags);
    } else if (flags & kCGEventFlagMaskAlternate) {
        postSingleKeyEvent(src, kVK_Option, YES, flags);
    }

    postSingleKeyEvent(src, keyCode, YES, flags);
    postSingleKeyEvent(src, keyCode, NO, flags);

    if (flags & kCGEventFlagMaskCommand) {
        postSingleKeyEvent(src, kVK_Command, NO, 0);
    } else if (flags & kCGEventFlagMaskControl) {
        postSingleKeyEvent(src, kVK_Control, NO, 0);
    } else if (flags & kCGEventFlagMaskShift) {
        postSingleKeyEvent(src, kVK_Shift, NO, 0);
    } else if (flags & kCGEventFlagMaskAlternate) {
        postSingleKeyEvent(src, kVK_Option, NO, 0);
    }
    if (src) CFRelease(src);
}

void PadLinkPostControlSpaceHotkey(void) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        CGEventFlags ctrl = kCGEventFlagMaskControl;
        postSingleKeyEvent(src, kVK_Control, YES, ctrl);
        usleep(12000);
        postSingleKeyEvent(src, kVK_Space, YES, ctrl);
        usleep(18000);
        postSingleKeyEvent(src, kVK_Space, NO, ctrl);
        usleep(12000);
        postSingleKeyEvent(src, kVK_Control, NO, 0);
        if (src) CFRelease(src);
    });
}

static void postUnicodeString(NSString *str) {
    if (str.length == 0) return;
    NSUInteger len = str.length;
    unichar *buf = (unichar *)malloc(sizeof(unichar) * len);
    if (!buf) return;
    [str getCharacters:buf range:NSMakeRange(0, len)];
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down = CGEventCreateKeyboardEvent(src, 0, true);
    CGEventRef up = CGEventCreateKeyboardEvent(src, 0, false);
    if (down) {
        CGEventSetFlags(down, 0);
        CGEventKeyboardSetUnicodeString(down, (UniCharCount)len, buf);
        CGEventPost(kCGHIDEventTap, down);
        CFRelease(down);
    }
    if (up) {
        CGEventSetFlags(up, 0);
        CGEventKeyboardSetUnicodeString(up, (UniCharCount)len, buf);
        CGEventPost(kCGHIDEventTap, up);
        CFRelease(up);
    }
    if (src) CFRelease(src);
    free(buf);
}

@interface PLNonActivatingPanel : NSPanel
@end

@implementation PLNonActivatingPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@class PLKeyboardView;

@protocol PLKeyboardViewDelegate <NSObject>
- (void)keyboardViewWillSendReturn:(PLKeyboardView *)view;
- (void)keyboardViewDidTapGlobe:(PLKeyboardView *)view;
- (void)keyboardViewDidRequestHide:(PLKeyboardView *)view;
- (void)keyboardViewDidRequestResetPosition:(PLKeyboardView *)view;
- (void)keyboardViewDidDragPanel:(PLKeyboardView *)view;
@end

@interface PLKeyboardView : NSView
@property (nonatomic, weak) id<PLKeyboardViewDelegate> delegate;
@property (nonatomic, assign) PLKeyPage page;
@property (nonatomic, assign) PLShiftState shiftState;
@property (nonatomic, assign) BOOL chineseMode;
@property (nonatomic, assign) BOOL singleLineMode;
@property (nonatomic, assign) BOOL imeComposing;
@property (nonatomic, copy) NSString *imeShortLabel;

@property (nonatomic, strong) NSArray<PLKeySpec *> *toolbarKeys;
@property (nonatomic, strong) NSArray<NSArray<PLKeySpec *> *> *rows;
@property (nonatomic, strong) PLKeySpec *activeKey;
@property (nonatomic, assign) BOOL flickTriggered;
@property (nonatomic, assign) NSPoint mouseDownPt;
@property (nonatomic, assign) BOOL draggingPanel;
@property (nonatomic, assign) NSPoint dragStartScreenPt;
@property (nonatomic, assign) NSPoint dragStartWindowOrigin;
@property (nonatomic, assign) CFAbsoluteTime lastShiftTapTime;
@property (nonatomic, assign) CFAbsoluteTime lastGrabberTapTime;
@property (nonatomic, strong) NSTimer *repeatDelayTimer;
@property (nonatomic, strong) NSTimer *repeatFireTimer;
@property (nonatomic, assign) NSRect grabberRect;
- (void)rebuildKeys;
@end

@implementation PLKeyboardView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _page = PLKeyPageLetters;
        _shiftState = PLShiftOff;
        _imeShortLabel = @"EN";
        [self rebuildKeys];
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; }

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self layoutAllKeys];
}

- (void)setChineseMode:(BOOL)chineseMode {
    if (_chineseMode != chineseMode) {
        _chineseMode = chineseMode;
        [self setNeedsDisplay:YES];
    }
}

- (void)setSingleLineMode:(BOOL)singleLineMode {
    if (_singleLineMode != singleLineMode) {
        _singleLineMode = singleLineMode;
        [self setNeedsDisplay:YES];
    }
}

- (void)setImeComposing:(BOOL)imeComposing {
    if (_imeComposing != imeComposing) {
        _imeComposing = imeComposing;
        [self rebuildToolbar];
        [self layoutAllKeys];
        [self setNeedsDisplay:YES];
    }
}

- (void)setImeShortLabel:(NSString *)imeShortLabel {
    NSString *val = imeShortLabel ?: @"EN";
    if (![_imeShortLabel isEqualToString:val]) {
        _imeShortLabel = [val copy];
        [self setNeedsDisplay:YES];
    }
}

- (void)rebuildToolbar {
    NSMutableArray<PLKeySpec *> *tb = [NSMutableArray array];
    [tb addObject:mkShortcut(@"撤销", kVK_ANSI_Z, kCGEventFlagMaskCommand, 1.0)];
    [tb addObject:mkShortcut(@"剪切", kVK_ANSI_X, kCGEventFlagMaskCommand, 1.0)];
    [tb addObject:mkShortcut(@"复制", kVK_ANSI_C, kCGEventFlagMaskCommand, 1.0)];
    [tb addObject:mkShortcut(@"粘贴", kVK_ANSI_V, kCGEventFlagMaskCommand, 1.0)];
    [tb addObject:mkShortcut(@"全选", kVK_ANSI_A, kCGEventFlagMaskCommand, 1.0)];

    if (self.imeComposing) {
        [tb addObject:mkKey(@"◀ 上一页", kVK_ANSI_Minus, 0, 1.3, NO)];
        [tb addObject:mkKey(@"下一页 ▶", kVK_ANSI_Equal, 0, 1.3, NO)];
    }

    PLKeySpec *leftArrow = mkKey(@"◀", kVK_LeftArrow, 0, 0.85, YES);
    leftArrow.repeatable = YES;
    PLKeySpec *rightArrow = mkKey(@"▶", kVK_RightArrow, 0, 0.85, YES);
    rightArrow.repeatable = YES;
    [tb addObject:leftArrow];
    [tb addObject:rightArrow];
    [tb addObject:mkAction(@"⌨︎⌄", PLKeyActionHide, 1.0, YES, NO)];
    self.toolbarKeys = tb;
}

- (NSArray<PLKeySpec *> *)makeNumberRow {
    return @[
        mkNumberKey(@"1", kVK_ANSI_1, @"!", kCGEventFlagMaskShift),
        mkNumberKey(@"2", kVK_ANSI_2, @"@", kCGEventFlagMaskShift),
        mkNumberKey(@"3", kVK_ANSI_3, @"#", kCGEventFlagMaskShift),
        mkNumberKey(@"4", kVK_ANSI_4, @"$", kCGEventFlagMaskShift),
        mkNumberKey(@"5", kVK_ANSI_5, @"%", kCGEventFlagMaskShift),
        mkNumberKey(@"6", kVK_ANSI_6, @"^", kCGEventFlagMaskShift),
        mkNumberKey(@"7", kVK_ANSI_7, @"&", kCGEventFlagMaskShift),
        mkNumberKey(@"8", kVK_ANSI_8, @"*", kCGEventFlagMaskShift),
        mkNumberKey(@"9", kVK_ANSI_9, @"(", kCGEventFlagMaskShift),
        mkNumberKey(@"0", kVK_ANSI_0, @")", kCGEventFlagMaskShift),
    ];
}

- (void)rebuildKeys {
    [self rebuildToolbar];

    if (self.page == PLKeyPageLetters) {
        NSArray<PLKeySpec *> *r0 = [self makeNumberRow];
        NSArray<PLKeySpec *> *r1 = @[
            mkKey(@"Q", kVK_ANSI_Q, 0, 1.0, NO),
            mkKey(@"W", kVK_ANSI_W, 0, 1.0, NO),
            mkKey(@"E", kVK_ANSI_E, 0, 1.0, NO),
            mkKey(@"R", kVK_ANSI_R, 0, 1.0, NO),
            mkKey(@"T", kVK_ANSI_T, 0, 1.0, NO),
            mkKey(@"Y", kVK_ANSI_Y, 0, 1.0, NO),
            mkKey(@"U", kVK_ANSI_U, 0, 1.0, NO),
            mkKey(@"I", kVK_ANSI_I, 0, 1.0, NO),
            mkKey(@"O", kVK_ANSI_O, 0, 1.0, NO),
            mkKey(@"P", kVK_ANSI_P, 0, 1.0, NO),
        ];
        NSArray<PLKeySpec *> *r2 = @[
            mkLetter(@"A", kVK_ANSI_A, @"@", kVK_ANSI_2, kCGEventFlagMaskShift),
            mkLetter(@"S", kVK_ANSI_S, @"#", kVK_ANSI_3, kCGEventFlagMaskShift),
            mkLetter(@"D", kVK_ANSI_D, @"$", kVK_ANSI_4, kCGEventFlagMaskShift),
            mkLetter(@"F", kVK_ANSI_F, @"&", kVK_ANSI_7, kCGEventFlagMaskShift),
            mkLetter(@"G", kVK_ANSI_G, @"*", kVK_ANSI_8, kCGEventFlagMaskShift),
            mkLetter(@"H", kVK_ANSI_H, @"(", kVK_ANSI_9, kCGEventFlagMaskShift),
            mkLetter(@"J", kVK_ANSI_J, @")", kVK_ANSI_0, kCGEventFlagMaskShift),
            mkLetter(@"K", kVK_ANSI_K, @"'", kVK_ANSI_Quote, 0),
            mkLetter(@"L", kVK_ANSI_L, @"\"", kVK_ANSI_Quote, kCGEventFlagMaskShift),
        ];
        PLKeySpec *comma = mkKey(@",", kVK_ANSI_Comma, 0, 1.0, NO);
        comma.zhLabel = @"，";
        comma.hasFlick = YES;
        comma.flickLabel = @"!";
        comma.flickKeyCode = kVK_ANSI_1;
        comma.flickFlags = kCGEventFlagMaskShift;

        PLKeySpec *period = mkKey(@".", kVK_ANSI_Period, 0, 1.0, NO);
        period.zhLabel = @"。";
        period.hasFlick = YES;
        period.flickLabel = @"?";
        period.flickKeyCode = kVK_ANSI_Slash;
        period.flickFlags = kCGEventFlagMaskShift;

        NSArray<PLKeySpec *> *r3 = @[
            mkAction(@"⇧", PLKeyActionShift, 1.35, YES, NO),
            mkLetter(@"Z", kVK_ANSI_Z, @"%", kVK_ANSI_5, kCGEventFlagMaskShift),
            mkLetter(@"X", kVK_ANSI_X, @"-", kVK_ANSI_Minus, 0),
            mkLetter(@"C", kVK_ANSI_C, @"+", kVK_ANSI_Equal, kCGEventFlagMaskShift),
            mkLetter(@"V", kVK_ANSI_V, @"=", kVK_ANSI_Equal, 0),
            mkLetter(@"B", kVK_ANSI_B, @"/", kVK_ANSI_Slash, 0),
            mkLetter(@"N", kVK_ANSI_N, @";", kVK_ANSI_Semicolon, 0),
            mkLetter(@"M", kVK_ANSI_M, @":", kVK_ANSI_Semicolon, kCGEventFlagMaskShift),
            comma,
            period,
            mkAction(@"⌫", PLKeyActionBackspace, 1.55, YES, YES),
        ];
        NSArray<PLKeySpec *> *r4 = @[
            mkAction(@".?123", PLKeyActionPageNumbers, 1.40, YES, NO),
            mkAction(@"🌐", PLKeyActionGlobe, 1.35, YES, NO),
            mkAction(@"空格", PLKeyActionSpace, 5.10, NO, NO),
            mkAction(@".?123", PLKeyActionPageNumbers, 1.20, YES, NO),
            mkAction(@"⏎", PLKeyActionReturn, 1.95, YES, NO),
        ];
        self.rows = @[r0, r1, r2, r3, r4];
    } else if (self.page == PLKeyPageNumbers) {
        NSArray<PLKeySpec *> *r0 = [self makeNumberRow];
        NSArray<PLKeySpec *> *r1 = @[
            mkKey(@"@", kVK_ANSI_2, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"#", kVK_ANSI_3, kCGEventFlagMaskShift, 1.0, NO),
            mkUnicodeKey(@"¥", @"¥", 1.0),
            mkKey(@"&", kVK_ANSI_7, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"*", kVK_ANSI_8, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"(", kVK_ANSI_9, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@")", kVK_ANSI_0, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"'", kVK_ANSI_Quote, 0, 1.0, NO),
            mkKey(@"\"", kVK_ANSI_Quote, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"/", kVK_ANSI_Slash, 0, 1.0, NO),
        ];
        NSArray<PLKeySpec *> *r2 = @[
            mkKey(@"-", kVK_ANSI_Minus, 0, 1.0, NO),
            mkKey(@"+", kVK_ANSI_Equal, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"=", kVK_ANSI_Equal, 0, 1.0, NO),
            mkKey(@"_", kVK_ANSI_Minus, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@";", kVK_ANSI_Semicolon, 0, 1.0, NO),
            mkKey(@":", kVK_ANSI_Semicolon, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"!", kVK_ANSI_1, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"?", kVK_ANSI_Slash, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"%", kVK_ANSI_5, kCGEventFlagMaskShift, 1.0, NO),
            mkUnicodeKey(@"、", @"、", 1.0),
        ];
        NSArray<PLKeySpec *> *r3 = @[
            mkAction(@"#+=", PLKeyActionPageSymbols, 1.35, YES, NO),
            mkKey(@"[", kVK_ANSI_LeftBracket, 0, 1.0, NO),
            mkKey(@"]", kVK_ANSI_RightBracket, 0, 1.0, NO),
            mkKey(@"{", kVK_ANSI_LeftBracket, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"}", kVK_ANSI_RightBracket, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"<", kVK_ANSI_Comma, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@">", kVK_ANSI_Period, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@",", kVK_ANSI_Comma, 0, 1.0, NO),
            mkKey(@".", kVK_ANSI_Period, 0, 1.0, NO),
            mkAction(@"⌫", PLKeyActionBackspace, 1.55, YES, YES),
        ];
        NSArray<PLKeySpec *> *r4 = @[
            mkAction(@"ABC", PLKeyActionPageLetters, 1.40, YES, NO),
            mkAction(@"🌐", PLKeyActionGlobe, 1.35, YES, NO),
            mkAction(@"空格", PLKeyActionSpace, 5.10, NO, NO),
            mkAction(@"ABC", PLKeyActionPageLetters, 1.20, YES, NO),
            mkAction(@"⏎", PLKeyActionReturn, 1.95, YES, NO),
        ];
        self.rows = @[r0, r1, r2, r3, r4];
    } else {
        PLKeySpec *upArrow = mkKey(@"▲", kVK_UpArrow, 0, 0.90, YES);
        upArrow.repeatable = YES;
        PLKeySpec *downArrow = mkKey(@"▼", kVK_DownArrow, 0, 0.90, YES);
        downArrow.repeatable = YES;

        NSArray<PLKeySpec *> *r0 = [self makeNumberRow];
        NSArray<PLKeySpec *> *r1 = @[
            mkKey(@"~", kVK_ANSI_Grave, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"`", kVK_ANSI_Grave, 0, 1.0, NO),
            mkKey(@"|", kVK_ANSI_Backslash, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"\\", kVK_ANSI_Backslash, 0, 1.0, NO),
            mkKey(@"^", kVK_ANSI_6, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"$", kVK_ANSI_4, kCGEventFlagMaskShift, 1.0, NO),
            mkUnicodeKey(@"€", @"€", 1.0),
            mkUnicodeKey(@"£", @"£", 1.0),
            mkUnicodeKey(@"•", @"•", 1.0),
            mkUnicodeKey(@"—", @"—", 1.0),
        ];
        NSArray<PLKeySpec *> *r2 = @[
            mkUnicodeKey(@"「", @"「", 1.0),
            mkUnicodeKey(@"」", @"」", 1.0),
            mkUnicodeKey(@"《", @"《", 1.0),
            mkUnicodeKey(@"》", @"》", 1.0),
            mkUnicodeKey(@"【", @"【", 1.0),
            mkUnicodeKey(@"】", @"】", 1.0),
            mkUnicodeKey(@"…", @"…", 1.0),
            mkUnicodeKey(@"·", @"·", 1.0),
            mkKey(@"Tab", kVK_Tab, 0, 1.0, YES),
            mkKey(@"Esc", kVK_Escape, 0, 1.0, YES),
        ];
        NSArray<PLKeySpec *> *r3 = @[
            mkAction(@"123", PLKeyActionPageNumbers, 1.35, YES, NO),
            mkKey(@"_", kVK_ANSI_Minus, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"-", kVK_ANSI_Minus, 0, 1.0, NO),
            mkKey(@"+", kVK_ANSI_Equal, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"=", kVK_ANSI_Equal, 0, 1.0, NO),
            mkKey(@"/", kVK_ANSI_Slash, 0, 1.0, NO),
            mkKey(@";", kVK_ANSI_Semicolon, 0, 1.0, NO),
            mkKey(@":", kVK_ANSI_Semicolon, kCGEventFlagMaskShift, 1.0, NO),
            mkKey(@"?", kVK_ANSI_Slash, kCGEventFlagMaskShift, 1.0, NO),
            mkAction(@"⌫", PLKeyActionBackspace, 1.55, YES, YES),
        ];
        NSArray<PLKeySpec *> *r4 = @[
            mkAction(@"ABC", PLKeyActionPageLetters, 1.40, YES, NO),
            mkAction(@"🌐", PLKeyActionGlobe, 1.35, YES, NO),
            mkAction(@"空格", PLKeyActionSpace, 4.50, NO, NO),
            upArrow,
            downArrow,
            mkAction(@"⏎", PLKeyActionReturn, 1.95, YES, NO),
        ];
        self.rows = @[r0, r1, r2, r3, r4];
    }

    [self layoutAllKeys];
    [self setNeedsDisplay:YES];
}

- (void)layoutAllKeys {
    CGFloat W = self.bounds.size.width;
    CGFloat H = self.bounds.size.height;
    if (W < 100 || H < 100) return;

    CGFloat padX = 12.0;
    CGFloat padTop = 8.0;
    CGFloat padBottom = 10.0;
    CGFloat toolbarH = 34.0;
    CGFloat toolbarGap = 8.0;
    CGFloat gapX = 7.0;
    CGFloat gapY = 8.0;

    NSUInteger tbCount = self.toolbarKeys.count;
    NSUInteger leftCount = 5;
    NSUInteger rightCount = 3;
    CGFloat pillW = 54.0;
    CGFloat pillGap = 6.0;
    CGFloat xL = padX;
    for (NSUInteger i = 0; i < leftCount && i < tbCount; i++) {
        self.toolbarKeys[i].frame = NSMakeRect(xL, padTop, pillW, toolbarH);
        xL += pillW + pillGap;
    }

    CGFloat rightBtnW = 48.0;
    CGFloat xR = W - padX - (rightCount * rightBtnW + (rightCount - 1) * pillGap);
    NSUInteger rightStart = tbCount >= rightCount ? tbCount - rightCount : tbCount;
    CGFloat curR = xR;
    for (NSUInteger i = rightStart; i < tbCount; i++) {
        self.toolbarKeys[i].frame = NSMakeRect(curR, padTop, rightBtnW, toolbarH);
        curR += rightBtnW + pillGap;
    }

    CGFloat centerAvailX = xL + 10.0;
    CGFloat centerAvailW = xR - 10.0 - centerAvailX;
    if (self.imeComposing && tbCount > (leftCount + rightCount)) {
        NSUInteger midStart = leftCount;
        NSUInteger midCount = rightStart - midStart;
        CGFloat dW = MIN(96.0, (centerAvailW - (midCount - 1) * 8.0) / (CGFloat)midCount);
        CGFloat totalMid = midCount * dW + (midCount - 1) * 8.0;
        CGFloat mx = centerAvailX + (centerAvailW - totalMid) * 0.5;
        for (NSUInteger i = 0; i < midCount; i++) {
            self.toolbarKeys[midStart + i].frame = NSMakeRect(mx, padTop, dW, toolbarH);
            mx += dW + 8.0;
        }
        self.grabberRect = NSZeroRect;
    } else {
        CGFloat gw = MIN(240.0, MAX(100.0, centerAvailW));
        self.grabberRect = NSMakeRect(centerAvailX + (centerAvailW - gw) * 0.5, padTop, gw, toolbarH);
    }

    CGFloat gridTop = padTop + toolbarH + toolbarGap;
    CGFloat gridH = H - gridTop - padBottom;
    NSUInteger numRows = self.rows.count;
    CGFloat totalRowFactor = (numRows == 5) ? (0.80 + 4.0) : (CGFloat)numRows;
    CGFloat baseRowH = (gridH - (numRows - 1) * gapY) / totalRowFactor;
    CGFloat usableW = W - padX * 2.0;

    CGFloat y = gridTop;
    for (NSUInteger r = 0; r < numRows; r++) {
        NSArray<PLKeySpec *> *row = self.rows[r];
        CGFloat rowH = (numRows == 5 && r == 0) ? (baseRowH * 0.80) : baseRowH;
        CGFloat totalWeight = 0;
        for (PLKeySpec *k in row) totalWeight += k.weight;

        CGFloat sideIndent = 0.0;
        if (r == 2 && self.page == PLKeyPageLetters) {
            sideIndent = usableW * 0.048;
        }

        CGFloat rowW = usableW - sideIndent * 2.0;
        CGFloat totalGaps = (row.count > 1 ? (row.count - 1) * gapX : 0);
        CGFloat unitW = (rowW - totalGaps) / totalWeight;
        CGFloat x = padX + sideIndent;

        for (PLKeySpec *k in row) {
            CGFloat kw = k.weight * unitW;
            k.frame = NSMakeRect(floor(x), floor(y), floor(kw), floor(rowH));
            x += kw + gapX;
        }
        y += rowH + gapY;
    }
}

- (BOOL)isDarkAppearance {
    NSAppearanceName name = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameAqua, NSAppearanceNameDarkAqua
    ]];
    return [name isEqualToString:NSAppearanceNameDarkAqua];
}

- (void)drawKey:(PLKeySpec *)k isToolbar:(BOOL)isToolbar dark:(BOOL)dark {
    BOOL pressed = (k == self.activeKey);
    BOOL flicked = (pressed && self.flickTriggered && k.hasFlick);
    BOOL isReturnAccent = (k.action == PLKeyActionReturn && self.singleLineMode && !self.imeComposing);
    BOOL isShiftActive = (k.action == PLKeyActionShift && self.shiftState != PLShiftOff);

    NSRect r = k.frame;
    CGFloat radius = isToolbar ? 8.0 : 9.0;

    if (!isToolbar && !pressed) {
        NSRect shadowRect = NSOffsetRect(r, 0, 1.0);
        NSBezierPath *sp = [NSBezierPath bezierPathWithRoundedRect:shadowRect xRadius:radius yRadius:radius];
        [(dark ? [NSColor colorWithWhite:0.0 alpha:0.38] : [NSColor colorWithWhite:0.0 alpha:0.16]) setFill];
        [sp fill];
    }

    NSColor *bgColor = nil;
    NSColor *fgColor = dark ? [NSColor colorWithWhite:0.97 alpha:1.0] : [NSColor colorWithWhite:0.08 alpha:1.0];

    if (isReturnAccent) {
        bgColor = pressed ? [NSColor colorWithSRGBRed:0.0 green:0.38 blue:0.86 alpha:1.0]
                          : [NSColor colorWithSRGBRed:0.04 green:0.52 blue:1.0 alpha:1.0];
        fgColor = [NSColor whiteColor];
    } else if (isShiftActive) {
        bgColor = dark ? [NSColor colorWithWhite:0.92 alpha:1.0] : [NSColor whiteColor];
        fgColor = [NSColor colorWithWhite:0.08 alpha:1.0];
    } else if (pressed) {
        if (flicked) {
            bgColor = [NSColor colorWithSRGBRed:0.04 green:0.52 blue:1.0 alpha:0.96];
            fgColor = [NSColor whiteColor];
        } else {
            bgColor = dark ? [NSColor colorWithWhite:0.52 alpha:1.0] : [NSColor colorWithWhite:0.78 alpha:1.0];
        }
    } else if (isToolbar) {
        if (k.isSpecialStyle) {
            bgColor = dark ? [NSColor colorWithWhite:0.26 alpha:0.92] : [NSColor colorWithWhite:0.84 alpha:0.92];
        } else {
            bgColor = dark ? [NSColor colorWithSRGBRed:0.12 green:0.42 blue:0.85 alpha:0.95]
                           : [NSColor colorWithSRGBRed:0.06 green:0.49 blue:0.98 alpha:0.95];
            fgColor = [NSColor whiteColor];
        }
    } else if (k.isNumberRowKey && self.imeComposing && ![k.label isEqualToString:@"0"]) {
        bgColor = dark ? [NSColor colorWithSRGBRed:0.16 green:0.35 blue:0.62 alpha:0.98]
                       : [NSColor colorWithSRGBRed:0.86 green:0.93 blue:1.0 alpha:1.0];
        fgColor = dark ? [NSColor whiteColor] : [NSColor colorWithSRGBRed:0.0 green:0.36 blue:0.82 alpha:1.0];
    } else if (k.isSpecialStyle) {
        bgColor = dark ? [NSColor colorWithWhite:0.24 alpha:0.98] : [NSColor colorWithWhite:0.76 alpha:0.98];
    } else {
        bgColor = dark ? [NSColor colorWithWhite:0.36 alpha:0.98] : [NSColor colorWithWhite:0.99 alpha:1.0];
    }

    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [bgColor setFill];
    [path fill];

    NSString *title = k.label;
    if (k.zhLabel.length > 0 && self.chineseMode) {
        title = k.zhLabel;
    } else if (k.action == PLKeyActionReturn) {
        if (self.imeComposing) title = @"确认";
        else if (self.singleLineMode) title = @"完成";
        else title = @"换行";
    } else if (k.action == PLKeyActionShift) {
        title = (self.shiftState == PLShiftLocked) ? @"⇪" : @"⇧";
    } else if (k.action == PLKeyActionGlobe) {
        title = [NSString stringWithFormat:@"🌐 %@", self.imeShortLabel ?: @"EN"];
    } else if (k.action == PLKeyActionSpace) {
        title = self.chineseMode ? @"空格" : @"space";
    } else if (self.page == PLKeyPageLetters && k.action == PLKeyActionVirtualKey && title.length == 1) {
        unichar ch = [title characterAtIndex:0];
        if (ch >= 'A' && ch <= 'Z' && self.shiftState == PLShiftOff) {
            title = [title lowercaseString];
        }
    }

    if (k.hasFlick && k.flickLabel.length > 0) {
        if (flicked) {
            NSDictionary *fAttrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:23 weight:NSFontWeightSemibold],
                NSForegroundColorAttributeName: [NSColor whiteColor]
            };
            NSSize fsz = [k.flickLabel sizeWithAttributes:fAttrs];
            [k.flickLabel drawAtPoint:NSMakePoint(NSMidX(r) - fsz.width * 0.5, NSMidY(r) - fsz.height * 0.5) withAttributes:fAttrs];
            return;
        }
        NSColor *hintColor = dark ? [NSColor colorWithWhite:0.70 alpha:0.85] : [NSColor colorWithWhite:0.45 alpha:0.85];
        NSDictionary *hAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: hintColor
        };
        NSSize hsz = [k.flickLabel sizeWithAttributes:hAttrs];
        [k.flickLabel drawAtPoint:NSMakePoint(NSMaxX(r) - hsz.width - 7.0, NSMinY(r) + 3.5) withAttributes:hAttrs];
    }

    CGFloat fontSize = isToolbar ? 13.0 : (k.isNumberRowKey ? 18.0 : (title.length > 2 ? 15.0 : (title.length == 2 ? 16.0 : 21.0)));
    NSFontWeight weight = (isToolbar || k.isSpecialStyle || k.isNumberRowKey) ? NSFontWeightMedium : NSFontWeightRegular;
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:fontSize weight:weight],
        NSForegroundColorAttributeName: fgColor
    };
    NSSize sz = [title sizeWithAttributes:attrs];
    CGFloat yOffset = (k.hasFlick && !isToolbar) ? (k.isNumberRowKey ? 2.5 : 4.0) : 0.0;
    [title drawAtPoint:NSMakePoint(NSMidX(r) - sz.width * 0.5, NSMidY(r) - sz.height * 0.5 + yOffset) withAttributes:attrs];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL dark = [self isDarkAppearance];

    // Zero-blur GPU-friendly crisp translucent dock fill (saves WindowServer full-window backdrop blur cost!)
    NSBezierPath *bgPath = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:18.0 yRadius:18.0];
    NSColor *dockBg = dark ? [NSColor colorWithSRGBRed:0.12 green:0.125 blue:0.14 alpha:0.95]
                           : [NSColor colorWithSRGBRed:0.84 green:0.85 blue:0.875 alpha:0.95];
    [dockBg setFill];
    [bgPath fill];

    NSBezierPath *outer = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 0.5, 0.5) xRadius:18.0 yRadius:18.0];
    [(dark ? [NSColor colorWithWhite:1.0 alpha:0.16] : [NSColor colorWithWhite:0.0 alpha:0.12]) setStroke];
    [outer setLineWidth:1.0];
    [outer stroke];

    if (!NSIsEmptyRect(self.grabberRect)) {
        NSRect gr = self.grabberRect;
        NSRect bar = NSMakeRect(NSMidX(gr) - 26.0, NSMinY(gr) + 5.0, 52.0, 4.0);
        NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:bar xRadius:2.0 yRadius:2.0];
        [(dark ? [NSColor colorWithWhite:0.75 alpha:0.45] : [NSColor colorWithWhite:0.35 alpha:0.35]) setFill];
        [bp fill];

        NSString *hint = self.chineseMode ? @"1–9 直接选拼音候选词 · 拖动移动" : @"Drag to move · Double-tap to center";
        NSDictionary *ha = @{
            NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular],
            NSForegroundColorAttributeName: (dark ? [NSColor colorWithWhite:0.75 alpha:0.78] : [NSColor colorWithWhite:0.35 alpha:0.85])
        };
        NSSize hsz = [hint sizeWithAttributes:ha];
        [hint drawAtPoint:NSMakePoint(NSMidX(gr) - hsz.width * 0.5, NSMinY(gr) + 14.0) withAttributes:ha];
    }

    for (PLKeySpec *k in self.toolbarKeys) {
        [self drawKey:k isToolbar:YES dark:dark];
    }
    for (NSArray<PLKeySpec *> *row in self.rows) {
        for (PLKeySpec *k in row) {
            [self drawKey:k isToolbar:NO dark:dark];
        }
    }
}

- (PLKeySpec *)keyAtPoint:(NSPoint)pt {
    for (PLKeySpec *k in self.toolbarKeys) {
        if (NSPointInRect(pt, NSInsetRect(k.frame, -3, -3))) return k;
    }
    for (NSArray<PLKeySpec *> *row in self.rows) {
        for (PLKeySpec *k in row) {
            if (NSPointInRect(pt, NSInsetRect(k.frame, -3, -4))) return k;
        }
    }
    return nil;
}

- (void)stopRepeatTimers {
    [self.repeatDelayTimer invalidate];
    self.repeatDelayTimer = nil;
    [self.repeatFireTimer invalidate];
    self.repeatFireTimer = nil;
}

- (void)fireRepeatableActiveKey {
    PLKeySpec *k = self.activeKey;
    if (!k) { [self stopRepeatTimers]; return; }
    if (k.action == PLKeyActionBackspace) {
        PadLinkPostVirtualKey(kVK_Delete, 0);
    } else if (k.action == PLKeyActionVirtualKey) {
        PadLinkPostVirtualKey(k.keyCode, k.keyFlags);
    }
}

- (void)startRepeatFire {
    self.repeatDelayTimer = nil;
    if (!self.activeKey || !self.activeKey.repeatable) return;
    self.repeatFireTimer = [NSTimer scheduledTimerWithTimeInterval:0.065
                                                            target:self
                                                          selector:@selector(fireRepeatableActiveKey)
                                                          userInfo:nil
                                                           repeats:YES];
}

- (void)invalidateKeyRect:(PLKeySpec *)k {
    if (!k) return;
    [self setNeedsDisplayInRect:NSInsetRect(k.frame, -4, -4)];
}

- (void)mouseDown:(NSEvent *)event {
    [self stopRepeatTimers];
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    self.mouseDownPt = pt;
    self.flickTriggered = NO;
    self.draggingPanel = NO;

    PLKeySpec *k = [self keyAtPoint:pt];
    if (!k) {
        if (!NSIsEmptyRect(self.grabberRect) && NSPointInRect(pt, NSInsetRect(self.grabberRect, -24, -6))) {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - self.lastGrabberTapTime < 0.35) {
                self.lastGrabberTapTime = 0;
                [self.delegate keyboardViewDidRequestResetPosition:self];
                return;
            }
            self.lastGrabberTapTime = now;
            self.draggingPanel = YES;
            self.dragStartScreenPt = [NSEvent mouseLocation];
            self.dragStartWindowOrigin = self.window.frame.origin;
        }
        return;
    }

    PLKeySpec *prev = self.activeKey;
    self.activeKey = k;
    [self invalidateKeyRect:prev];
    [self invalidateKeyRect:k];

    if (k.repeatable) {
        [self fireRepeatableActiveKey];
        self.repeatDelayTimer = [NSTimer scheduledTimerWithTimeInterval:0.36
                                                                 target:self
                                                               selector:@selector(startRepeatFire)
                                                               userInfo:nil
                                                                repeats:NO];
    }
}

- (void)mouseDragged:(NSEvent *)event {
    if (self.draggingPanel) {
        NSPoint cur = [NSEvent mouseLocation];
        NSPoint newOrigin = NSMakePoint(
            self.dragStartWindowOrigin.x + (cur.x - self.dragStartScreenPt.x),
            self.dragStartWindowOrigin.y + (cur.y - self.dragStartScreenPt.y)
        );
        [self.window setFrameOrigin:newOrigin];
        [self.delegate keyboardViewDidDragPanel:self];
        return;
    }
    if (!self.activeKey || !self.activeKey.hasFlick) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat dy = pt.y - self.mouseDownPt.y;
    BOOL nowFlick = (dy >= 16.0);
    if (nowFlick != self.flickTriggered) {
        self.flickTriggered = nowFlick;
        [self invalidateKeyRect:self.activeKey];
    }
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    [self stopRepeatTimers];
    if (self.draggingPanel) {
        self.draggingPanel = NO;
        return;
    }

    PLKeySpec *k = self.activeKey;
    BOOL doFlick = self.flickTriggered;
    self.activeKey = nil;
    self.flickTriggered = NO;
    [self invalidateKeyRect:k];

    if (!k || k.repeatable) return;

    if (doFlick && k.hasFlick) {
        if (k.flickUnicode.length > 0) postUnicodeString(k.flickUnicode);
        else PadLinkPostVirtualKey(k.flickKeyCode, k.flickFlags);
        return;
    }

    switch (k.action) {
        case PLKeyActionVirtualKey: {
            CGEventFlags flags = k.keyFlags;
            BOOL consumeShift = NO;
            if (self.page == PLKeyPageLetters && !k.isNumberRowKey && self.shiftState != PLShiftOff && flags == 0) {
                flags |= kCGEventFlagMaskShift;
                consumeShift = (self.shiftState == PLShiftOnce);
            }
            PadLinkPostVirtualKey(k.keyCode, flags);
            if (consumeShift) {
                self.shiftState = PLShiftOff;
                [self setNeedsDisplay:YES];
            }
            break;
        }
        case PLKeyActionShortcut:
            PadLinkPostVirtualKey(k.keyCode, k.keyFlags);
            break;
        case PLKeyActionUnicode:
            postUnicodeString(k.unicodeText);
            break;
        case PLKeyActionSpace:
            PadLinkPostVirtualKey(kVK_Space, 0);
            break;
        case PLKeyActionReturn:
            [self.delegate keyboardViewWillSendReturn:self];
            break;
        case PLKeyActionShift: {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (self.shiftState == PLShiftOnce && (now - self.lastShiftTapTime) < 0.35) {
                self.shiftState = PLShiftLocked;
            } else if (self.shiftState == PLShiftOff) {
                self.shiftState = PLShiftOnce;
            } else {
                self.shiftState = PLShiftOff;
            }
            self.lastShiftTapTime = now;
            [self setNeedsDisplay:YES];
            break;
        }
        case PLKeyActionGlobe:
            [self.delegate keyboardViewDidTapGlobe:self];
            break;
        case PLKeyActionPageNumbers:
            self.page = PLKeyPageNumbers;
            self.shiftState = PLShiftOff;
            [self rebuildKeys];
            break;
        case PLKeyActionPageSymbols:
            self.page = PLKeyPageSymbols;
            self.shiftState = PLShiftOff;
            [self rebuildKeys];
            break;
        case PLKeyActionPageLetters:
            self.page = PLKeyPageLetters;
            [self rebuildKeys];
            break;
        case PLKeyActionHide:
            [self.delegate keyboardViewDidRequestHide:self];
            break;
        case PLKeyActionBackspace:
            break;
    }
}

@end

@interface PadTouchKeyboard () <PLKeyboardViewDelegate>
@property (nonatomic, strong) PLNonActivatingPanel *panel;
@property (nonatomic, strong) PLKeyboardView *kbView;
@property (nonatomic, assign) BOOL userMoved;
@property (nonatomic, assign) BOOL visibleState;
@end

@implementation PadTouchKeyboard

- (instancetype)init {
    self = [super init];
    if (self) {
        _imeShortLabel = @"EN";
        [self buildPanel];
    }
    return self;
}

- (NSRect)defaultPanelFrame {
    NSScreen *scr = [NSScreen mainScreen] ?: (NSScreen.screens.firstObject);
    NSRect vf = scr ? scr.frame : NSMakeRect(0, 0, 1440, 960);
    CGFloat w = MIN(vf.size.width - 24.0, 1100.0);
    if (w < 680.0) w = vf.size.width - 12.0;
    CGFloat h = MIN(MAX(vf.size.height * 0.39, 355.0), 392.0);
    CGFloat x = vf.origin.x + floor((vf.size.width - w) * 0.5);
    CGFloat y = vf.origin.y + 10.0;
    return NSMakeRect(x, y, floor(w), floor(h));
}

- (void)buildPanel {
    NSRect frame = [self defaultPanelFrame];
    self.panel = [[PLNonActivatingPanel alloc] initWithContentRect:frame
                                                         styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                           backing:NSBackingStoreBuffered
                                                             defer:NO];
    self.panel.opaque = NO;
    self.panel.backgroundColor = [NSColor clearColor];
    self.panel.hasShadow = YES;
    self.panel.floatingPanel = YES;
    self.panel.becomesKeyOnlyIfNeeded = YES;
    self.panel.hidesOnDeactivate = NO;
    self.panel.releasedWhenClosed = NO;
    self.panel.level = NSStatusWindowLevel + 4;
    self.panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                     NSWindowCollectionBehaviorFullScreenAuxiliary |
                                     NSWindowCollectionBehaviorStationary |
                                     NSWindowCollectionBehaviorIgnoresCycle);

    self.kbView = [[PLKeyboardView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    self.kbView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.kbView.delegate = self;
    self.panel.contentView = self.kbView;
}

- (BOOL)isVisible { return self.visibleState; }

- (CGRect)cgWindowFrame {
    if (!self.visibleState || !self.panel) return CGRectZero;
    NSRect f = self.panel.frame;
    CGFloat mainH = NSScreen.screens.count > 0 ? NSScreen.screens[0].frame.size.height : 960.0;
    return CGRectMake(f.origin.x, mainH - (f.origin.y + f.size.height), f.size.width, f.size.height);
}

- (BOOL)containsCGPoint:(CGPoint)cgPoint {
    if (!self.visibleState) return NO;
    CGRect r = [self cgWindowFrame];
    if (r.size.width < 10 || r.size.height < 10) return NO;
    return CGRectContainsPoint(CGRectInset(r, -10, -10), cgPoint);
}

- (void)setChineseMode:(BOOL)chineseMode { _chineseMode = chineseMode; self.kbView.chineseMode = chineseMode; }
- (void)setSingleLineMode:(BOOL)singleLineMode { _singleLineMode = singleLineMode; self.kbView.singleLineMode = singleLineMode; }
- (void)setImeComposing:(BOOL)imeComposing { _imeComposing = imeComposing; self.kbView.imeComposing = imeComposing; }
- (void)setImeShortLabel:(NSString *)imeShortLabel { _imeShortLabel = [imeShortLabel copy]; self.kbView.imeShortLabel = imeShortLabel; }

- (void)resetToDefaultPosition {
    self.userMoved = NO;
    [self.panel setFrame:[self defaultPanelFrame] display:YES animate:YES];
}

- (void)showAnimated:(BOOL)animated {
    if (!self.userMoved) {
        [self.panel setFrame:[self defaultPanelFrame] display:NO];
    }
    self.visibleState = YES;
    if (animated) {
        NSRect target = self.panel.frame;
        NSRect start = NSOffsetRect(target, 0, -24.0);
        [self.panel setFrame:start display:NO];
        [self.panel setAlphaValue:0.0];
        [self.panel orderFrontRegardless];
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.12;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [self.panel.animator setFrame:target display:YES];
            [self.panel.animator setAlphaValue:1.0];
        } completionHandler:nil];
    } else {
        [self.panel setAlphaValue:1.0];
        [self.panel orderFrontRegardless];
    }
}

- (void)hideAnimated:(BOOL)animated {
    if (!self.visibleState && !self.panel.isVisible) return;
    self.visibleState = NO;
    if (animated) {
        NSRect cur = self.panel.frame;
        NSRect end = NSOffsetRect(cur, 0, -18.0);
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.10;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
            [self.panel.animator setFrame:end display:YES];
            [self.panel.animator setAlphaValue:0.0];
        } completionHandler:^{
            if (!self.visibleState) {
                [self.panel orderOut:nil];
                [self.panel setFrame:cur display:NO];
                [self.panel setAlphaValue:1.0];
            }
        }];
    } else {
        [self.panel orderOut:nil];
    }
}

- (void)keyboardViewWillSendReturn:(PLKeyboardView *)view { (void)view; [self.delegate touchKeyboardWillSendReturn]; }
- (void)keyboardViewDidTapGlobe:(PLKeyboardView *)view { (void)view; [self.delegate touchKeyboardDidTapGlobe]; }
- (void)keyboardViewDidRequestHide:(PLKeyboardView *)view { (void)view; [self.delegate touchKeyboardDidRequestHide]; }
- (void)keyboardViewDidRequestResetPosition:(PLKeyboardView *)view { (void)view; [self resetToDefaultPosition]; }
- (void)keyboardViewDidDragPanel:(PLKeyboardView *)view { (void)view; self.userMoved = YES; }

@end
