#import "PadUSBShare.h"
#import <Carbon/Carbon.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDParameter.h>
#import <IOKit/hidsystem/event_status_driver.h>
#import <IOKit/serial/IOSerialKeys.h>
#import <sys/ioctl.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <termios.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <time.h>

static const uint16_t kPadLinkUDPPort = 49271;

typedef struct __attribute__((packed)) {
    char magic[4];      // "PLMV"
    int32_t dx100;      // delta X * 100 in screen points
    int32_t dy100;      // delta Y * 100 in screen points
    uint8_t btns;       // bit0=L, bit1=R, bit2=M
    int8_t  wy;         // discrete wheel Y
    int8_t  wx;         // discrete wheel X
    uint8_t flags;      // reserved
} PLNetMovePkt;

typedef struct __attribute__((packed)) {
    char magic[4];      // "PLMB"
    uint8_t btn;        // 0=left, 1=right, 2=other
    uint8_t down;       // 1=down, 0=up
    uint8_t clickCount; // 1, 2, 3...
    uint8_t allBtns;    // current button bitmask
    uint64_t cgFlags;   // CGEventFlags
} PLNetBtnPkt;

typedef struct __attribute__((packed)) {
    char magic[4];      // "PLKB"
    uint16_t keycode;   // macOS CGKeyCode
    uint8_t kind;       // 1=down, 2=up, 3=flagsChanged, 4=ctrlSpaceIME, 5=releaseAll
    uint8_t isRepeat;
    uint64_t cgFlags;   // CGEventFlags
} PLNetKeyPkt;

static const CGEventFlags kPLSafeModMask = (
    kCGEventFlagMaskAlphaShift |
    kCGEventFlagMaskShift |
    kCGEventFlagMaskControl |
    kCGEventFlagMaskAlternate |
    kCGEventFlagMaskCommand |
    kCGEventFlagMaskSecondaryFn |
    kCGEventFlagMaskNumericPad
);

static BOOL isLinkLocalAddr(uint32_t s_addr_net) {
    return (ntohl(s_addr_net) & 0xFFFF0000u) == 0xA9FE0000u;
}

static unsigned int findLinkLocalInterfaceIndex(void) {
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0) return 0;
    unsigned int bestIdx = 0;
    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
        struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
        if (isLinkLocalAddr(sin->sin_addr.s_addr) && ifa->ifa_name) {
            unsigned int idx = if_nametoindex(ifa->ifa_name);
            if (idx > 0) {
                bestIdx = idx;
                // Prefer non-en0 (USB NCM is typically en8 on Mac, en1 on Pad) if multiple link-local interfaces exist
                if (strcmp(ifa->ifa_name, "en0") != 0) break;
            }
        }
    }
    freeifaddrs(ifap);
    return bestIdx;
}

typedef uint32_t (*CGSDefaultConnFn)(void);
typedef int (*CGSSetConnPropFn)(uint32_t cid, uint32_t targetCid, CFStringRef key, CFTypeRef value);
typedef bool (*CGCursorIsVisibleFn)(void);

static BOOL isSystemCursorVisible(void) {
    static CGCursorIsVisibleFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
        if (cg) fn = (CGCursorIsVisibleFn)dlsym(cg, "CGCursorIsVisible");
    });
    return fn ? (fn() ? YES : NO) : YES;
}

static NSCursor *transparentBlankCursor(void) {
    static NSCursor *cur = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(1, 1)];
        cur = [[NSCursor alloc] initWithImage:img hotSpot:NSZeroPoint];
    });
    return cur;
}

static void hideCursorOnAllDisplays(void) {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess && count > 0) {
        for (uint32_t i = 0; i < count; i++) CGDisplayHideCursor(displays[i]);
    } else {
        CGDisplayHideCursor(CGMainDisplayID());
    }
}

static void showCursorOnAllDisplays(void) {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess && count > 0) {
        for (uint32_t i = 0; i < count; i++) CGDisplayShowCursor(displays[i]);
    } else {
        CGDisplayShowCursor(CGMainDisplayID());
    }
}

static NSString *hostCurrentInputSourceID(void) {
    TISInputSourceRef src = TISCopyCurrentKeyboardInputSource();
    if (!src) return @"";
    CFStringRef sid = TISGetInputSourceProperty(src, kTISPropertyInputSourceID);
    NSString *res = sid ? [(__bridge NSString *)sid copy] : @"";
    CFRelease(src);
    return res;
}

static void hostSelectInputSourceByID(NSString *targetID) {
    if (targetID.length == 0) return;
    NSDictionary *filter = @{ (__bridge id)kTISPropertyInputSourceID: targetID };
    CFArrayRef list = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, false);
    if (list) {
        if (CFArrayGetCount(list) > 0) {
            TISInputSourceRef src = (TISInputSourceRef)CFArrayGetValueAtIndex(list, 0);
            TISSelectInputSource(src);
        }
        CFRelease(list);
    }
}

static BOOL hostGetCapsLockState(void) {
    NXEventHandle h = NXOpenEventStatus();
    if (!h) return NO;
    bool state = false;
    IOHIDGetModifierLockState(h, kIOHIDCapsLockState, &state);
    NXCloseEventStatus(h);
    return state ? YES : NO;
}

static void hostSetCapsLockState(BOOL on) {
    NXEventHandle h = NXOpenEventStatus();
    if (!h) return;
    IOHIDSetModifierLockState(h, kIOHIDCapsLockState, on ? true : false);
    NXCloseEventStatus(h);
}

static void hostPostLocalControlSpace(void) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef ctrlDown = CGEventCreateKeyboardEvent(src, kVK_Control, true);
    CGEventRef spDown   = CGEventCreateKeyboardEvent(src, kVK_Space, true);
    CGEventRef spUp     = CGEventCreateKeyboardEvent(src, kVK_Space, false);
    CGEventRef ctrlUp   = CGEventCreateKeyboardEvent(src, kVK_Control, false);
    if (ctrlDown && spDown && spUp && ctrlUp) {
        CGEventSetFlags(ctrlDown, kCGEventFlagMaskControl);
        CGEventSetFlags(spDown, kCGEventFlagMaskControl);
        CGEventSetFlags(spUp, kCGEventFlagMaskControl);
        CGEventSetFlags(ctrlUp, 0);
        CGEventPost(kCGHIDEventTap, ctrlDown);
        usleep(8000);
        CGEventPost(kCGHIDEventTap, spDown);
        usleep(12000);
        CGEventPost(kCGHIDEventTap, spUp);
        usleep(8000);
        CGEventPost(kCGHIDEventTap, ctrlUp);
    }
    if (ctrlDown) CFRelease(ctrlDown);
    if (spDown) CFRelease(spDown);
    if (spUp) CFRelease(spUp);
    if (ctrlUp) CFRelease(ctrlUp);
    if (src) CFRelease(src);
}

static void enableBackgroundCursorHiding(void) {
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
    if (!cg) return;
    CGSDefaultConnFn getCid = (CGSDefaultConnFn)dlsym(cg, "CGSMainConnectionID");
    if (!getCid) getCid = (CGSDefaultConnFn)dlsym(cg, "_CGSDefaultConnection");
    CGSSetConnPropFn setProp = (CGSSetConnPropFn)dlsym(cg, "CGSSetConnectionProperty");
    if (getCid && setProp) {
        uint32_t cid = getCid();
        (void)setProp(cid, cid, CFSTR("SetsCursorInBackground"), kCFBooleanTrue);
    }
}

static void shareLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void shareLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    fprintf(stderr, "[%s] [USBShare] %s\n", [[df stringFromDate:[NSDate date]] UTF8String], [msg UTF8String]);
    fflush(stderr);
}

#pragma mark - Mac CGKeyCode -> USB HID Usage ID Table

static uint8_t macKeyCodeToHIDUsage(CGKeyCode kc) {
    switch (kc) {
        case kVK_ANSI_A: return 0x04;
        case kVK_ANSI_B: return 0x05;
        case kVK_ANSI_C: return 0x06;
        case kVK_ANSI_D: return 0x07;
        case kVK_ANSI_E: return 0x08;
        case kVK_ANSI_F: return 0x09;
        case kVK_ANSI_G: return 0x0A;
        case kVK_ANSI_H: return 0x0B;
        case kVK_ANSI_I: return 0x0C;
        case kVK_ANSI_J: return 0x0D;
        case kVK_ANSI_K: return 0x0E;
        case kVK_ANSI_L: return 0x0F;
        case kVK_ANSI_M: return 0x10;
        case kVK_ANSI_N: return 0x11;
        case kVK_ANSI_O: return 0x12;
        case kVK_ANSI_P: return 0x13;
        case kVK_ANSI_Q: return 0x14;
        case kVK_ANSI_R: return 0x15;
        case kVK_ANSI_S: return 0x16;
        case kVK_ANSI_T: return 0x17;
        case kVK_ANSI_U: return 0x18;
        case kVK_ANSI_V: return 0x19;
        case kVK_ANSI_W: return 0x1A;
        case kVK_ANSI_X: return 0x1B;
        case kVK_ANSI_Y: return 0x1C;
        case kVK_ANSI_Z: return 0x1D;
        case kVK_ANSI_1: return 0x1E;
        case kVK_ANSI_2: return 0x1F;
        case kVK_ANSI_3: return 0x20;
        case kVK_ANSI_4: return 0x21;
        case kVK_ANSI_5: return 0x22;
        case kVK_ANSI_6: return 0x23;
        case kVK_ANSI_7: return 0x24;
        case kVK_ANSI_8: return 0x25;
        case kVK_ANSI_9: return 0x26;
        case kVK_ANSI_0: return 0x27;
        case kVK_Return: return 0x28;
        case kVK_Escape: return 0x29;
        case kVK_Delete: return 0x2A;
        case kVK_Tab: return 0x2B;
        case kVK_Space: return 0x2C;
        case kVK_ANSI_Minus: return 0x2D;
        case kVK_ANSI_Equal: return 0x2E;
        case kVK_ANSI_LeftBracket: return 0x2F;
        case kVK_ANSI_RightBracket: return 0x30;
        case kVK_ANSI_Backslash: return 0x31;
        case kVK_ANSI_Semicolon: return 0x33;
        case kVK_ANSI_Quote: return 0x34;
        case kVK_ANSI_Grave: return 0x35;
        case kVK_ANSI_Comma: return 0x36;
        case kVK_ANSI_Period: return 0x37;
        case kVK_ANSI_Slash: return 0x38;
        case kVK_CapsLock: return 0x39;
        case kVK_F1: return 0x3A;
        case kVK_F2: return 0x3B;
        case kVK_F3: return 0x3C;
        case kVK_F4: return 0x3D;
        case kVK_F5: return 0x3E;
        case kVK_F6: return 0x3F;
        case kVK_F7: return 0x40;
        case kVK_F8: return 0x41;
        case kVK_F9: return 0x42;
        case kVK_F10: return 0x43;
        case kVK_F11: return 0x44;
        case kVK_F12: return 0x45;
        case kVK_Home: return 0x4A;
        case kVK_PageUp: return 0x4B;
        case kVK_ForwardDelete: return 0x4C;
        case kVK_End: return 0x4D;
        case kVK_PageDown: return 0x4E;
        case kVK_RightArrow: return 0x4F;
        case kVK_LeftArrow: return 0x50;
        case kVK_DownArrow: return 0x51;
        case kVK_UpArrow: return 0x52;
        case kVK_ANSI_KeypadEnter: return 0x58;
        case kVK_ANSI_Keypad1: return 0x59;
        case kVK_ANSI_Keypad2: return 0x5A;
        case kVK_ANSI_Keypad3: return 0x5B;
        case kVK_ANSI_Keypad4: return 0x5C;
        case kVK_ANSI_Keypad5: return 0x5D;
        case kVK_ANSI_Keypad6: return 0x5E;
        case kVK_ANSI_Keypad7: return 0x5F;
        case kVK_ANSI_Keypad8: return 0x60;
        case kVK_ANSI_Keypad9: return 0x61;
        case kVK_ANSI_Keypad0: return 0x62;
        case kVK_ANSI_KeypadDecimal: return 0x63;
        case kVK_ANSI_KeypadDivide: return 0x54;
        case kVK_ANSI_KeypadMultiply: return 0x55;
        case kVK_ANSI_KeypadMinus: return 0x56;
        case kVK_ANSI_KeypadPlus: return 0x57;
        default: return 0;
    }
}

static uint8_t cgFlagsToHIDMods(CGEventFlags flags) {
    uint8_t m = 0;
    if (flags & kCGEventFlagMaskControl)   m |= 0x01;
    if (flags & kCGEventFlagMaskShift)     m |= 0x02;
    if (flags & kCGEventFlagMaskAlternate) m |= 0x04;
    if (flags & kCGEventFlagMaskCommand)   m |= 0x08;
    return m;
}

#pragma mark - USB Port Discovery & Serial Open

static NSString *findUSBInputPortPath(void) {
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iter) != KERN_SUCCESS) {
        return nil;
    }
    NSString *exactMatch = nil;
    NSMutableArray<NSString *> *fallbackMatches = [NSMutableArray array];

    io_registry_entry_t svc;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef calloutRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOCalloutDeviceKey), kCFAllocatorDefault, 0);
        NSString *callout = (calloutRef && CFGetTypeID(calloutRef) == CFStringGetTypeID())
            ? [(__bridge NSString *)calloutRef copy] : nil;
        if (calloutRef) CFRelease(calloutRef);

        if (callout) {
            io_registry_entry_t cur = svc;
            IOObjectRetain(cur);
            BOOL isTargetGadget = NO;
            BOOL isInputInterface = NO;
            for (int depth = 0; depth < 8; depth++) {
                CFTypeRef strRef = IORegistryEntryCreateCFProperty(cur, CFSTR("kUSBString"), kCFAllocatorDefault, 0);
                if (strRef && CFGetTypeID(strRef) == CFStringGetTypeID()) {
                    if ([(__bridge NSString *)strRef isEqualToString:@"piano input"]) isInputInterface = YES;
                }
                if (strRef) CFRelease(strRef);

                CFTypeRef prodRef = IORegistryEntryCreateCFProperty(cur, CFSTR("kUSBProductString"), kCFAllocatorDefault, 0);
                if (!prodRef) prodRef = IORegistryEntryCreateCFProperty(cur, CFSTR("USB Product Name"), kCFAllocatorDefault, 0);
                if (prodRef && CFGetTypeID(prodRef) == CFStringGetTypeID()) {
                    if ([(__bridge NSString *)prodRef isEqualToString:@"piano macOS debug"]) isTargetGadget = YES;
                }
                if (prodRef) CFRelease(prodRef);

                io_registry_entry_t parent = IO_OBJECT_NULL;
                kern_return_t kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
                IOObjectRelease(cur);
                if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) break;
                cur = parent;
            }
            if (isTargetGadget && isInputInterface) exactMatch = callout;
            else if (isTargetGadget) [fallbackMatches addObject:callout];
        }
        IOObjectRelease(svc);
        if (exactMatch) break;
    }
    IOObjectRelease(iter);

    if (exactMatch) return exactMatch;
    if (fallbackMatches.count >= 3) {
        [fallbackMatches sortUsingSelector:@selector(compare:)];
        return fallbackMatches[2];
    }
    return nil;
}

static int openUSBSerialPort(NSString *path) {
    if (path.length == 0) return -1;
    int fd = open([path fileSystemRepresentation], O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (fd < 0) return -1;
    struct termios attrs;
    if (tcgetattr(fd, &attrs) == 0) {
        cfmakeraw(&attrs);
        attrs.c_cflag |= (CLOCAL | CREAD);
        attrs.c_cflag &= ~(unsigned long)CRTSCTS;
        cfsetispeed(&attrs, B115200);
        cfsetospeed(&attrs, B115200);
        tcsetattr(fd, TCSANOW, &attrs);
    }
    int m = TIOCM_DTR | TIOCM_RTS;
    ioctl(fd, TIOCMBIS, &m);
    return fd;
}

static void sendUDPToBroadcast(int replySock, const void *bytes, size_t len, uint16_t port) {
    if (replySock < 0 || !bytes || len == 0) return;
    // Never mutate IP_BOUND_IF on the live data socket! Use a dedicated local-port-matched or short-lived socket
    // by sending on replySock only when unbound, OR use a separate socket bound to same port via SO_REUSEPORT?
    // Even cleaner: extract replySock's local port? No, Pad replies to the sender's source port!
    // So use IP_BOUND_IF on a dedicated lock or ONLY bind replySock when NOT controllingPad — wait:
    // sendto with IP_PKTINFO (IP_BOUND_IF per-packet via sendmsg/cmsg) is 100% atomic and NEVER mutates socket state!
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) != 0) return;
    for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
        if (!(ifa->ifa_flags & IFF_UP) || (ifa->ifa_flags & IFF_LOOPBACK)) continue;
        if ((ifa->ifa_flags & IFF_BROADCAST) && ifa->ifa_dstaddr) {
            unsigned int ifidx = ifa->ifa_name ? if_nametoindex(ifa->ifa_name) : 0;
            struct sockaddr_in dst = *(struct sockaddr_in *)ifa->ifa_dstaddr;
            dst.sin_port = htons(port);
            if (ifidx > 0) {
                struct iovec iov = { .iov_base = (void *)bytes, .iov_len = len };
                char cbuf[CMSG_SPACE(sizeof(struct in_pktinfo))];
                memset(cbuf, 0, sizeof(cbuf));
                struct msghdr msg;
                memset(&msg, 0, sizeof(msg));
                msg.msg_name = &dst;
                msg.msg_namelen = sizeof(dst);
                msg.msg_iov = &iov;
                msg.msg_iovlen = 1;
                msg.msg_control = cbuf;
                msg.msg_controllen = sizeof(cbuf);
                struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
                cmsg->cmsg_level = IPPROTO_IP;
                cmsg->cmsg_type = IP_PKTINFO;
                cmsg->cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo));
                struct in_pktinfo *pi = (struct in_pktinfo *)CMSG_DATA(cmsg);
                pi->ipi_ifindex = ifidx;
                pi->ipi_spec_dst = ((struct sockaddr_in *)ifa->ifa_addr)->sin_addr;
                sendmsg(replySock, &msg, 0);
            } else {
                sendto(replySock, bytes, len, 0, (struct sockaddr *)&dst, sizeof(dst));
            }
        }
    }
    freeifaddrs(ifap);
}

static ssize_t sendUDPPinned(int sock, const void *bytes, size_t len, const struct sockaddr_in *dst, unsigned int linkLocalIfIdx) {
    if (sock < 0 || !bytes || len == 0 || !dst) return -1;
    if (isLinkLocalAddr(dst->sin_addr.s_addr) && linkLocalIfIdx > 0) {
        struct iovec iov = { .iov_base = (void *)bytes, .iov_len = len };
        char cbuf[CMSG_SPACE(sizeof(struct in_pktinfo))];
        memset(cbuf, 0, sizeof(cbuf));
        struct msghdr msg;
        memset(&msg, 0, sizeof(msg));
        msg.msg_name = (void *)dst;
        msg.msg_namelen = sizeof(*dst);
        msg.msg_iov = &iov;
        msg.msg_iovlen = 1;
        msg.msg_control = cbuf;
        msg.msg_controllen = sizeof(cbuf);
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        cmsg->cmsg_level = IPPROTO_IP;
        cmsg->cmsg_type = IP_PKTINFO;
        cmsg->cmsg_len = CMSG_LEN(sizeof(struct in_pktinfo));
        struct in_pktinfo *pi = (struct in_pktinfo *)CMSG_DATA(cmsg);
        pi->ipi_ifindex = linkLocalIfIdx;
        return sendmsg(sock, &msg, 0);
    }
    return sendto(sock, bytes, len, 0, (const struct sockaddr *)dst, sizeof(*dst));
}

#pragma mark - Multi-Display Helpers

typedef NS_ENUM(NSInteger, PLExitEdge) {
    PLExitEdgeNone   = 0,
    PLExitEdgeRight  = 1,
    PLExitEdgeLeft   = 2,
    PLExitEdgeBottom = 3,
};

static BOOL pointHasNeighborDisplay(CGPoint pt, PLExitEdge edge) {
    CGPoint probe = pt;
    if (edge == PLExitEdgeRight) probe.x += 24.0;
    else if (edge == PLExitEdgeLeft) probe.x -= 24.0;
    else if (edge == PLExitEdgeBottom) probe.y += 24.0;
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess) return NO;
    for (uint32_t i = 0; i < count; i++) {
        if (CGRectContainsPoint(CGDisplayBounds(displays[i]), probe)) return YES;
    }
    return NO;
}

static CGRect displayBoundsContainingPoint(CGPoint pt) {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; i++) {
            CGRect r = CGDisplayBounds(displays[i]);
            if (CGRectContainsPoint(r, pt)) return r;
        }
    }
    return CGDisplayBounds(CGMainDisplayID());
}

static CGRect rightmostMacDisplayBounds(void) {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    CGRect best = CGDisplayBounds(CGMainDisplayID());
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess && count > 0) {
        best = CGDisplayBounds(displays[0]);
        for (uint32_t i = 1; i < count; i++) {
            CGRect r = CGDisplayBounds(displays[i]);
            if (CGRectGetMaxX(r) > CGRectGetMaxX(best)) best = r;
        }
    }
    return best;
}

static CGRect leftmostMacDisplayBounds(void) {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    CGRect best = CGDisplayBounds(CGMainDisplayID());
    if (CGGetActiveDisplayList(16, displays, &count) == kCGErrorSuccess && count > 0) {
        best = CGDisplayBounds(displays[0]);
        for (uint32_t i = 1; i < count; i++) {
            CGRect r = CGDisplayBounds(displays[i]);
            if (CGRectGetMinX(r) < CGRectGetMinX(best)) best = r;
        }
    }
    return best;
}

#pragma mark - PadUSBShareHost (Mac Side — 100% Wired USB Real-Time HID)

@interface PLShieldView : NSView
@end
@implementation PLShieldView
- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:transparentBlankCursor()];
}
@end

@interface PLShieldWindow : NSWindow
@end
@implementation PLShieldWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
@end

@interface PadUSBShareHost () {
    int _usbFd;
    int _udpSock;
    struct sockaddr_in _peerAddr;
    BOOL _hasPeerAddr;
    unsigned int _peerLinkLocalIfIdx;
    uint8_t _pressedUsages[6];
    int _pressedCount;
    uint8_t _currentMods;
    uint8_t _mouseButtons;
    double _scrollAccumY;
    double _scrollAccumX;
    // Lock-protected high-frequency USB HID mouse accumulator + 120Hz pacer (zero allocs in event tap!)
    os_unfair_lock _motionLock;
    double _pendingMoveX;
    double _pendingMoveY;
    int _newMovesInTick;
    CFAbsoluteTime _lastMoveEventTime;
    double _inputDtEMA;
    int _pendingUSBWheelY;
    int _pendingUSBWheelX;
    // Session telemetry (logged once on return to Mac)
    uint64_t _sessInMoves;
    uint64_t _sessUSBFrames;
    uint64_t _sessScrollPkts;
    uint64_t _sessHorizScrollPkts;
    uint64_t _sessGestPkts;
    uint32_t _sessHidSeen[64];
    uint32_t _sessHidDropped[64];
    double _sessStartTime;
    BOOL _padLinearConfirmed;
    uint32_t _linearSessionGen;
    CFAbsoluteTime _lastPeerPongTime;
    CFAbsoluteTime _usbHoldUntil;
    NSString *_activeEntryEdgeName;
    // Virtual Pad cursor fallback (works 100% offline with zero Wi-Fi)
    double _virtX;
    double _virtY;
    // Pad real-cursor border state (reported via low-rate UDP when Pad cursor touches Left/Right/Top border)
    int _peerBorderFlags; // bit0=Left, bit1=Right, bit2=Top
    double _peerNormX;
    double _peerNormY;
    double _returnPushL;
    double _returnPushR;
    double _returnPushT;
    CFAbsoluteTime _lastReturnPushTime;
    // Mac outer-edge push pressure
    PLExitEdge _pushEdge;
    double _pushAccum;
    CFAbsoluteTime _lastPushTime;
    // Active crossing state
    PLExitEdge _activeExitEdge;
    CGRect _exitDisplayBounds;
    double _entryNormPos;
    CFAbsoluteTime _lastReturnTime;
    CFAbsoluteTime _enterGraceUntil;
    // Fail-safe triple-Esc tracking
    int _escTapCount;
    CFAbsoluteTime _lastEscTime;
    // MacBook 中/英 (CapsLock) & 🌐 (Fn) Chinese/English switch tracking
    BOOL _capsPairDown;
    BOOL _lastCapsAlphaOn;
    CFAbsoluteTime _capsDownTime;
    BOOL _fnIsDown;
    BOOL _fnSolo;
    CFAbsoluteTime _fnDownTime;
    CFAbsoluteTime _lastIMEKeyFireTime;
    // Mac IME & CapsLock LED isolation snapshot (restored whenever controlling Pad & on return!)
    NSString *_savedMacInputSourceID;
    BOOL _savedMacCapsLock;
    // One-shot gesture trackers
    BOOL _dockSwipeFired;
    double _magnifyAccum;
    CFAbsoluteTime _lastNetMoveSendTime;
    int _macHideDepth;
    BOOL _blankCursorPushed;
}
@property (nonatomic, copy) NSString *usbDevicePath;
@property (nonatomic, assign) BOOL usbConnected;
@property (nonatomic, assign) BOOL lanPeerDetected;
@property (nonatomic, assign) CGSize padScreenSize;
@property (nonatomic, assign) BOOL controllingPad;
@property (nonatomic, copy) NSString *lastErrorMessage;
@property (nonatomic, assign) CFMachPortRef eventTap;
@property (nonatomic, assign) CFRunLoopSourceRef eventTapSource;
@property (nonatomic, strong) NSMutableArray<NSWindow *> *shieldWindows;
@property (nonatomic, strong) NSRunningApplication *previousMacApp;
@property (nonatomic, strong) dispatch_queue_t ioQueue;
@property (nonatomic, strong) dispatch_source_t usbReadSource;
@property (nonatomic, strong) dispatch_source_t usbPaceTimer;
@property (nonatomic, strong) dispatch_source_t udpReadSource;
@property (nonatomic, strong) NSTimer *reconnectTimer;
@property (nonatomic, strong) NSTimer *pingTimer;
@property (nonatomic, strong) NSTimer *cursorGuardTimer;
- (CGEventRef)handleTapEvent:(CGEventRef)event type:(CGEventType)type;
@end

static CGEventRef hostEventTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    PadUSBShareHost *self = (__bridge PadUSBShareHost *)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (self.eventTap) CGEventTapEnable(self.eventTap, true);
        return event;
    }
    return [self handleTapEvent:event type:type];
}

@implementation PadUSBShareHost

- (instancetype)init {
    self = [super init];
    if (self) {
        _usbFd = -1;
        _udpSock = -1;
        _motionLock = OS_UNFAIR_LOCK_INIT;
        _inputDtEMA = 0.00833;
        _padScreenSize = CGSizeMake(1600, 1068);
        _edgeMode = (PLEdgeMode)[[NSUserDefaults standardUserDefaults] integerForKey:@"edgeMode"];
        _speedScale = [[NSUserDefaults standardUserDefaults] doubleForKey:@"speedScale"];
        id clipPref = [[NSUserDefaults standardUserDefaults] objectForKey:@"syncClipboard"];
        _syncClipboard = clipPref ? [clipPref boolValue] : YES;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _ioQueue = dispatch_queue_create("com.rikkacode.padlink.usbio", attr);
    }
    return self;
}

- (void)startMonitoring {
    enableBackgroundCursorHiding();
    [self setupUDPSocket];
    [self attemptUSBConnect];

    self.reconnectTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                           target:self
                                                         selector:@selector(checkUSBConnection)
                                                         userInfo:nil
                                                          repeats:YES];
    self.pingTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                      target:self
                                                    selector:@selector(sendLanPing)
                                                    userInfo:nil
                                                     repeats:YES];
    [self sendLanPing];
}

- (void)stopAll {
    if (self.controllingPad) [self returnToMacControl];
    self.sharingEnabled = NO;
    [self teardownEventTap];
    [self.reconnectTimer invalidate]; self.reconnectTimer = nil;
    [self.pingTimer invalidate]; self.pingTimer = nil;
    [self.cursorGuardTimer invalidate]; self.cursorGuardTimer = nil;
    [self stopUSBPaceTimer];
    [self closeUSBPort];
    if (self.udpReadSource) { dispatch_source_cancel(self.udpReadSource); self.udpReadSource = nil; }
    if (_udpSock >= 0) { close(_udpSock); _udpSock = -1; }
}

#pragma mark - Wired USB HID Port (Zero-Jitter Sub-Millisecond Transport)

- (void)closeUSBPort {
    if (self.usbReadSource) { dispatch_source_cancel(self.usbReadSource); self.usbReadSource = nil; }
    int fd = _usbFd;
    _usbFd = -1;
    if (fd >= 0) {
        const char rel[] = "R\n";
        (void)write(fd, rel, sizeof(rel) - 1);
        close(fd);
    }
    BOOL wasConnected = self.usbConnected;
    self.usbConnected = NO;
    self.usbDevicePath = nil;
    _padLinearConfirmed = NO;
    _linearSessionGen++;
    _hasPeerAddr = NO;
    _lastPeerPongTime = 0;
    self.lanPeerDetected = NO;
    if (self.controllingPad) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self returnToMacControl]; });
    }
    if (wasConnected) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate usbShareHostStateDidChange]; });
    }
}

- (void)attemptUSBConnect {
    if (_usbFd >= 0) return;
    NSString *path = findUSBInputPortPath();
    if (!path) return;
    int fd = openUSBSerialPort(path);
    if (fd < 0) return;

    _usbFd = fd;
    self.usbDevicePath = path;
    self.usbConnected = YES;
    shareLog(@"Connected to tablet USB HID channel: %@", path);

    dispatch_source_t rs = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.ioQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(rs, ^{
        PadUSBShareHost *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_usbFd < 0) return;
        char buf[1024];
        ssize_t n = read(strongSelf->_usbFd, buf, sizeof(buf));
        if (n == 0) {
            shareLog(@"USB HID port disconnected (EOF)");
            dispatch_async(dispatch_get_main_queue(), ^{ [strongSelf closeUSBPort]; });
        }
    });
    self.usbReadSource = rs;
    dispatch_resume(rs);

    [self writeUSBLineImmediate:@"R"];
    [self.delegate usbShareHostStateDidChange];
}

- (void)checkUSBConnection {
    if (_usbFd >= 0) {
        if (!self.usbDevicePath || access([self.usbDevicePath fileSystemRepresentation], F_OK) != 0) {
            shareLog(@"USB HID device node disappeared");
            [self closeUSBPort];
        }
    } else {
        [self attemptUSBConnect];
    }
}

- (void)writeRawBytesOnIOQueue:(const char *)bytes length:(size_t)len {
    int fd = _usbFd;
    if (fd < 0 || len == 0) return;
    size_t left = len;
    const char *p = bytes;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w > 0) { p += w; left -= (size_t)w; }
        else if (errno == EAGAIN || errno == EWOULDBLOCK) usleep(250);
        else {
            dispatch_async(dispatch_get_main_queue(), ^{ [self closeUSBPort]; });
            break;
        }
    }
}

- (void)writeUSBLineImmediate:(NSString *)line {
    if (_usbFd < 0 || line.length == 0) return;
    NSData *data = [[line stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_async(self.ioQueue, ^{
        // Flush 100% of any pending mouse motion first so clicks/keys land on the exact pixel!
        os_unfair_lock_lock(&self->_motionLock);
        int sx = (int)trunc(self->_pendingMoveX);
        int sy = (int)trunc(self->_pendingMoveY);
        self->_pendingMoveX -= sx;
        self->_pendingMoveY -= sy;
        self->_newMovesInTick = 0;
        uint8_t btns = self->_mouseButtons;
        os_unfair_lock_unlock(&self->_motionLock);

        if (sx != 0 || sy != 0) {
            if (sx > 32767) sx = 32767; else if (sx < -32767) sx = -32767;
            if (sy > 32767) sy = 32767; else if (sy < -32767) sy = -32767;
            char mbuf[48];
            int mlen = snprintf(mbuf, sizeof(mbuf), "P %x %d %d\n", btns, sx, sy);
            if (mlen > 0) {
                [self writeRawBytesOnIOQueue:mbuf length:(size_t)mlen];
                self->_sessUSBFrames++;
            }
        }
        [self writeRawBytesOnIOQueue:(const char *)data.bytes length:data.length];
    });
}

- (void)sendMouseButtonChangeFrom:(uint8_t)oldBtns to:(uint8_t)newBtns {
    if (_usbFd < 0) return;
    dispatch_async(self.ioQueue, ^{
        os_unfair_lock_lock(&self->_motionLock);
        int sx = (int)trunc(self->_pendingMoveX);
        int sy = (int)trunc(self->_pendingMoveY);
        self->_pendingMoveX -= sx;
        self->_pendingMoveY -= sy;
        self->_newMovesInTick = 0;
        os_unfair_lock_unlock(&self->_motionLock);

        if (sx != 0 || sy != 0) {
            if (sx > 32767) sx = 32767; else if (sx < -32767) sx = -32767;
            if (sy > 32767) sy = 32767; else if (sy < -32767) sy = -32767;
            char mbuf[48];
            int mlen = snprintf(mbuf, sizeof(mbuf), "P %x %d %d\n", oldBtns, sx, sy);
            if (mlen > 0) {
                [self writeRawBytesOnIOQueue:mbuf length:(size_t)mlen];
                self->_sessUSBFrames++;
            }
        }
        char bbuf[32];
        int blen = snprintf(bbuf, sizeof(bbuf), "P %x 0 0\n", newBtns);
        if (blen > 0) [self writeRawBytesOnIOQueue:bbuf length:(size_t)blen];
    });
}

- (void)sendNetMouseMoveDX:(double)dx dy:(double)dy btns:(uint8_t)btns wy:(int)wy wx:(int)wx {
    if (_udpSock < 0 || !_hasPeerAddr) return;
    PLNetMovePkt pkt;
    memcpy(pkt.magic, "PLMV", 4);
    pkt.dx100 = (int32_t)llround(fmin(fmax(dx * 100.0, -3000000.0), 3000000.0));
    pkt.dy100 = (int32_t)llround(fmin(fmax(dy * 100.0, -3000000.0), 3000000.0));
    pkt.btns = btns;
    pkt.wy = (int8_t)(wy > 127 ? 127 : (wy < -127 ? -127 : wy));
    pkt.wx = (int8_t)(wx > 127 ? 127 : (wx < -127 ? -127 : wx));
    pkt.flags = 0;
    sendUDPPinned(_udpSock, &pkt, sizeof(pkt), &_peerAddr, _peerLinkLocalIfIdx);
}

- (void)sendNetMouseButton:(uint8_t)btnNum down:(BOOL)isDown clickCount:(int64_t)clickCount oldBtns:(uint8_t)oldBtns allBtns:(uint8_t)allBtns flags:(CGEventFlags)cgFlags {
    if (_udpSock < 0 || !_hasPeerAddr) return;
    os_unfair_lock_lock(&_motionLock);
    double rx = _pendingMoveX;
    double ry = _pendingMoveY;
    _pendingMoveX = 0;
    _pendingMoveY = 0;
    os_unfair_lock_unlock(&_motionLock);
    if (fabs(rx) >= 0.05 || fabs(ry) >= 0.05) {
        [self sendNetMouseMoveDX:rx dy:ry btns:oldBtns wy:0 wx:0];
        _lastNetMoveSendTime = CFAbsoluteTimeGetCurrent();
        _sessUSBFrames++;
    }
    PLNetBtnPkt pkt;
    memcpy(pkt.magic, "PLMB", 4);
    pkt.btn = btnNum;
    pkt.down = isDown ? 1 : 0;
    pkt.clickCount = (uint8_t)(clickCount < 1 ? 1 : (clickCount > 15 ? 15 : clickCount));
    pkt.allBtns = allBtns;
    pkt.cgFlags = (uint64_t)(cgFlags & kPLSafeModMask);
    sendUDPPinned(_udpSock, &pkt, sizeof(pkt), &_peerAddr, _peerLinkLocalIfIdx);
}

- (void)sendNetKeyCode:(uint16_t)keycode kind:(uint8_t)kind isRepeat:(BOOL)isRepeat flags:(CGEventFlags)cgFlags {
    if (_udpSock < 0 || !_hasPeerAddr) return;
    PLNetKeyPkt pkt;
    memcpy(pkt.magic, "PLKB", 4);
    pkt.keycode = keycode;
    pkt.kind = kind;
    pkt.isRepeat = isRepeat ? 1 : 0;
    pkt.cgFlags = (uint64_t)(cgFlags & kPLSafeModMask);
    sendUDPPinned(_udpSock, &pkt, sizeof(pkt), &_peerAddr, _peerLinkLocalIfIdx);
}

- (void)startUSBPaceTimer {
    if (self.usbPaceTimer) return;
    // Exact 120.0 Hz (8.333 ms) timer locked to Pad's 120 Hz display & 8000 us HID ReportInterval!
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, self.ioQueue);
    dispatch_source_set_timer(t,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              8333333ULL, // 8.333 ms = 120.0 Hz
                              400000ULL); // 0.4 ms leeway
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(t, ^{
        PadUSBShareHost *s = weakSelf;
        if (!s || !s.controllingPad) return;
        BOOL useSerial = (s->_usbFd >= 0);
        BOOL useNet = (!useSerial && s->_udpSock >= 0 && s->_hasPeerAddr);
        if (!useSerial && !useNet) return;

        // Hold initial USB relative deltas briefly until Pad finishes warping cursor to entry edge & ACKs PADLINK_LIN 1!
        if (useSerial && !s->_padLinearConfirmed && s->_usbHoldUntil > 0 && CFAbsoluteTimeGetCurrent() < s->_usbHoldUntil) {
            return;
        }

        os_unfair_lock_lock(&s->_motionLock);
        double remX = s->_pendingMoveX;
        double remY = s->_pendingMoveY;
        int newCnt = s->_newMovesInTick;
        double dtEMA = s->_inputDtEMA;
        uint8_t btns = s->_mouseButtons;
        int wy = s->_pendingUSBWheelY;
        int wx = s->_pendingUSBWheelX;
        s->_pendingUSBWheelY = 0;
        s->_pendingUSBWheelX = 0;
        s->_newMovesInTick = 0;

        if (useNet) {
            // In wired USB-NCM mode, 120Hz trackpad moves forward directly on arrival (zero beat jitter!).
            // This timer only flushes sub-5.5ms remainders (e.g. >180Hz gaming mice) or discrete wheel ticks.
            int32_t ix100 = (int32_t)llround(remX * 100.0);
            int32_t iy100 = (int32_t)llround(remY * 100.0);
            if (ix100 != 0 || iy100 != 0 || wy != 0 || wx != 0) {
                s->_pendingMoveX -= (double)ix100 / 100.0;
                s->_pendingMoveY -= (double)iy100 / 100.0;
                s->_lastNetMoveSendTime = CFAbsoluteTimeGetCurrent();
                os_unfair_lock_unlock(&s->_motionLock);
                [s sendNetMouseMoveDX:(double)ix100 / 100.0 dy:(double)iy100 / 100.0 btns:btns wy:wy wx:wx];
                s->_sessUSBFrames++;
            } else {
                os_unfair_lock_unlock(&s->_motionLock);
            }
            return;
        }

        double emitX = remX;
        double emitY = remY;
        if (newCnt > 0 && dtEMA > 0.0095 && (fabs(remX) >= 8.0 || fabs(remY) >= 8.0)) {
            emitX = remX * 0.55;
            emitY = remY * 0.55;
        }

        int ix = (int)trunc(emitX);
        int iy = (int)trunc(emitY);
        s->_pendingMoveX -= ix;
        s->_pendingMoveY -= iy;
        os_unfair_lock_unlock(&s->_motionLock);

        if (ix != 0 || iy != 0 || wy != 0 || wx != 0) {
            if (ix > 32767) ix = 32767; else if (ix < -32767) ix = -32767;
            if (iy > 32767) iy = 32767; else if (iy < -32767) iy = -32767;
            if (wy > 127) wy = 127; else if (wy < -127) wy = -127;
            if (wx > 127) wx = 127; else if (wx < -127) wx = -127;
            char buf[64];
            int n = (wy != 0 || wx != 0)
                ? snprintf(buf, sizeof(buf), "P %x %d %d %d %d\n", btns, ix, iy, wy, wx)
                : snprintf(buf, sizeof(buf), "P %x %d %d\n", btns, ix, iy);
            if (n > 0) {
                [s writeRawBytesOnIOQueue:buf length:(size_t)n];
                s->_sessUSBFrames++;
            }
        }
    });
    self.usbPaceTimer = t;
    dispatch_resume(t);
}

- (void)stopUSBPaceTimer {
    if (self.usbPaceTimer) {
        dispatch_source_cancel(self.usbPaceTimer);
        self.usbPaceTimer = nil;
    }
}

- (void)forwardRawCGEventToPeer:(CGEventRef)event {
    if (_udpSock < 0 || !_hasPeerAddr || !event) return;
    CFDataRef data = CGEventCreateData(kCFAllocatorDefault, event);
    if (!data) return;
    CFIndex len = CFDataGetLength(data);
    if (len > 0 && len <= 4092) {
        uint8_t pkt[4096];
        memcpy(pkt, "PLGE", 4);
        memcpy(pkt + 4, CFDataGetBytePtr(data), (size_t)len);
        sendUDPPinned(_udpSock, pkt, (size_t)(len + 4), &_peerAddr, _peerLinkLocalIfIdx);
    }
    CFRelease(data);
}

- (void)sendUSBShortcutMods:(uint8_t)mods usage:(uint8_t)usage {
    // Proper 4-step HID modifier-first sequence so macOS SymbolicHotKeys always recognize it (offline fallback)
    if (mods) {
        [self writeUSBLineImmediate:[NSString stringWithFormat:@"K %x", mods]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.010 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self writeUSBLineImmediate:[NSString stringWithFormat:@"K %x %x", mods, usage]];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.040 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self writeUSBLineImmediate:[NSString stringWithFormat:@"K %x", mods]];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.052 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self writeUSBLineImmediate:@"K 0"];
        });
    } else {
        [self writeUSBLineImmediate:[NSString stringWithFormat:@"K 0 %x", usage]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.032 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self writeUSBLineImmediate:@"K 0"];
        });
    }
}

#pragma mark - Low-Rate LAN Control Helper (Cursor Edge Align + Clipboard + Linear Mode ONLY)

- (void)setupUDPSocket {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one));
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    fcntl(s, F_SETFL, O_NONBLOCK);

    struct sockaddr_in bindAddr;
    memset(&bindAddr, 0, sizeof(bindAddr));
    bindAddr.sin_family = AF_INET;
    bindAddr.sin_addr.s_addr = htonl(INADDR_ANY);
    bindAddr.sin_port = htons(0);
    bind(s, (struct sockaddr *)&bindAddr, sizeof(bindAddr));
    _udpSock = s;

    dispatch_source_t rs = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)s, 0, dispatch_get_main_queue());
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(rs, ^{
        PadUSBShareHost *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_udpSock < 0) return;
        char buf[65500];
        struct sockaddr_in from;
        socklen_t fromLen = sizeof(from);
        ssize_t n = recvfrom(strongSelf->_udpSock, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&from, &fromLen);
        if (n <= 0) return;
        buf[n] = '\0';
        NSString *msg = [[NSString alloc] initWithBytes:buf length:(NSUInteger)n encoding:NSUTF8StringEncoding];
        if (msg) [strongSelf handleLanPacket:msg from:from];
    });
    self.udpReadSource = rs;
    dispatch_resume(rs);
}

- (void)sendLanPing {
    if (_udpSock < 0) return;
    if (_hasPeerAddr && _lastPeerPongTime > 0 && (CFAbsoluteTimeGetCurrent() - _lastPeerPongTime) > 10.0) {
        if (_padLinearConfirmed) {
            _padLinearConfirmed = NO;
            shareLog(@"Pad LAN heartbeat stale (>10s): falling back to unamplified 1.0x gain");
        }
        if (!self.usbConnected && self.lanPeerDetected) {
            self.lanPeerDetected = NO;
            _hasPeerAddr = NO;
            if (self.controllingPad) [self returnToMacControl];
            [self.delegate usbShareHostStateDidChange];
        }
    }
    const char ping[] = "PADLINK_PING";
    if (_hasPeerAddr) {
        if (isLinkLocalAddr(_peerAddr.sin_addr.s_addr)) _peerLinkLocalIfIdx = findLinkLocalInterfaceIndex();
        sendUDPPinned(_udpSock, ping, sizeof(ping) - 1, &_peerAddr, _peerLinkLocalIfIdx);
    }
    sendUDPToBroadcast(_udpSock, ping, sizeof(ping) - 1, kPadLinkUDPPort);
    if (self.controllingPad && self.usbConnected && !_padLinearConfirmed && _hasPeerAddr) {
        NSString *edgeName = _activeEntryEdgeName.length > 0 ? _activeEntryEdgeName : @"left";
        [self sendToPeer:[NSString stringWithFormat:@"PADLINK_LIN_REQ %u %@ %.4f", _linearSessionGen, edgeName, _entryNormPos]];
    }
}

- (void)sendToPeer:(NSString *)payload {
    if (_udpSock < 0 || !_hasPeerAddr || payload.length == 0) return;
    NSData *d = [payload dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length > 60000) return;
    sendUDPPinned(_udpSock, d.bytes, d.length, &_peerAddr, _peerLinkLocalIfIdx);
}

- (void)handleLanPacket:(NSString *)msg from:(struct sockaddr_in)from {
    if ([msg hasPrefix:@"PADLINK_PONG "]) {
        NSArray<NSString *> *parts = [msg componentsSeparatedByString:@" "];
        if (parts.count >= 3) {
            CGFloat pw = [parts[1] doubleValue];
            CGFloat ph = [parts[2] doubleValue];
            if (pw >= 400 && ph >= 300) self.padScreenSize = CGSizeMake(pw, ph);
        }
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL curLinkLocal = _hasPeerAddr && isLinkLocalAddr(_peerAddr.sin_addr.s_addr);
        BOOL newLinkLocal = isLinkLocalAddr(from.sin_addr.s_addr);
        // Always prefer wired USB-NCM link-local (169.254.x.x) over Wi-Fi if active within last 6s!
        if (!curLinkLocal || newLinkLocal || (now - _lastPeerPongTime) > 6.0) {
            BOOL addrChanged = (!_hasPeerAddr || _peerAddr.sin_addr.s_addr != from.sin_addr.s_addr);
            _peerAddr = from;
            _peerAddr.sin_port = htons(kPadLinkUDPPort);
            _hasPeerAddr = YES;
            _peerLinkLocalIfIdx = newLinkLocal ? findLinkLocalInterfaceIndex() : 0;
            if (addrChanged) {
                char ipbuf[INET_ADDRSTRLEN] = {0};
                inet_ntop(AF_INET, &from.sin_addr, ipbuf, sizeof(ipbuf));
                shareLog(@"Bound PadLink peer address: %s (%@, ifIdx=%u)", ipbuf, newLinkLocal ? @"wired USB-NCM" : @"LAN/Wi-Fi", _peerLinkLocalIfIdx);
            }
        }
        _lastPeerPongTime = now;
        if (!self.lanPeerDetected) {
            self.lanPeerDetected = YES;
            shareLog(@"Discovered PadLink companion (%.0fx%.0f)", self.padScreenSize.width, self.padScreenSize.height);
            [self.delegate usbShareHostStateDidChange];
        }
        if (self.controllingPad && self.usbConnected && !_padLinearConfirmed) {
            NSString *edgeName = _activeEntryEdgeName.length > 0 ? _activeEntryEdgeName : @"left";
            [self sendToPeer:[NSString stringWithFormat:@"PADLINK_LIN_REQ %u %@ %.4f", _linearSessionGen, edgeName, _entryNormPos]];
        }
    } else if ([msg hasPrefix:@"PADLINK_LIN "]) {
        NSArray<NSString *> *parts = [msg componentsSeparatedByString:@" "];
        BOOL linVal = (parts.count >= 2 && [parts[1] intValue] != 0);
        BOOL genMatches = (parts.count < 3) || ((uint32_t)[parts[2] longLongValue] == _linearSessionGen);
        if (self.controllingPad && genMatches) {
            BOOL prev = _padLinearConfirmed;
            _padLinearConfirmed = linVal;
            _usbHoldUntil = 0;
            if (prev != linVal) {
                shareLog(@"Pad linear mode handshake %@ (gen=%u -> USB gain=%.2fx)",
                         linVal ? @"CONFIRMED" : @"OFF", _linearSessionGen, [self effectiveUSBMouseScale]);
                if (linVal) {
                    // Pad has finished warping to entry edge; nudge 1px so hardware cursor appears right at entry edge!
                    [self writeUSBLineImmediate:@"P 0 1 0"];
                }
            }
        }
    } else if ([msg hasPrefix:@"PADLINK_BORDERS "]) {
        // Real Pad cursor border bitmask: bit0=Left, bit1=Right, bit2=Top + normalized (x, y)
        NSArray<NSString *> *parts = [msg componentsSeparatedByString:@" "];
        if (parts.count >= 4) {
            _peerBorderFlags = [parts[1] intValue];
            _peerNormX = [parts[2] doubleValue];
            _peerNormY = [parts[3] doubleValue];
            if (_peerBorderFlags == 0) {
                _returnPushL = _returnPushR = _returnPushT = 0;
            }
        }
    } else if ([msg hasPrefix:@"PADLINK_PEN_YIELD"]) {
        shareLog(@"Pad stylus took over locally -> returning Mac mouse cleanly");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.controllingPad) {
                NSString *fallbackPadEdge = @"left";
                if (self->_activeExitEdge == PLExitEdgeLeft) fallbackPadEdge = @"right";
                else if (self->_activeExitEdge == PLExitEdgeBottom) fallbackPadEdge = @"top";
                [self returnToMacAtPadExitEdge:fallbackPadEdge normPos:self->_entryNormPos notifyPeer:NO];
            }
        });
    } else if ([msg hasPrefix:@"PADLINK_REQ_TOGGLE"]) {
        shareLog(@"Received remote toggle request from Pad");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.controllingPad) [self returnToMacControl];
            else [self enterPadControlManually];
        });
    } else if ([msg hasPrefix:@"PADLINK_CLIP\n"]) {
        if (self.syncClipboard) {
            NSString *clip = [msg substringFromIndex:@"PADLINK_CLIP\n".length];
            if (clip.length > 0) {
                NSPasteboard *pb = [NSPasteboard generalPasteboard];
                [pb clearContents];
                [pb setString:clip forType:NSPasteboardTypeString];
                shareLog(@"Synced clipboard from Pad (%lu chars)", (unsigned long)clip.length);
            }
        }
    }
}

#pragma mark - Event Tap & Capture Shield

- (BOOL)ensureEventTap {
    if (self.eventTap) {
        CGEventTapEnable(self.eventTap, true);
        return YES;
    }
    CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) |
                       CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseUp) |
                       CGEventMaskBit(kCGEventLeftMouseDragged) |
                       CGEventMaskBit(kCGEventRightMouseDown) |
                       CGEventMaskBit(kCGEventRightMouseUp) |
                       CGEventMaskBit(kCGEventRightMouseDragged) |
                       CGEventMaskBit(kCGEventOtherMouseDown) |
                       CGEventMaskBit(kCGEventOtherMouseUp) |
                       CGEventMaskBit(kCGEventOtherMouseDragged) |
                       CGEventMaskBit(kCGEventScrollWheel) |
                       CGEventMaskBit(kCGEventKeyDown) |
                       CGEventMaskBit(kCGEventKeyUp) |
                       CGEventMaskBit(kCGEventFlagsChanged) |
                       CGEventMaskBit(14) | // NX_SYSDEFINED (CapsLock / Globe IME switch isolation)
                       CGEventMaskBit(18) | CGEventMaskBit(19) | CGEventMaskBit(20) |
                       CGEventMaskBit(29) | CGEventMaskBit(30) | CGEventMaskBit(31) | CGEventMaskBit(32);

    self.eventTap = CGEventTapCreate(kCGHIDEventTap,
                                     kCGHeadInsertEventTap,
                                     kCGEventTapOptionDefault,
                                     mask,
                                     hostEventTapCallback,
                                     (__bridge void *)self);
    BOOL usedHID = (self.eventTap != NULL);
    if (!self.eventTap) {
        self.eventTap = CGEventTapCreate(kCGSessionEventTap,
                                         kCGHeadInsertEventTap,
                                         kCGEventTapOptionDefault,
                                         mask,
                                         hostEventTapCallback,
                                         (__bridge void *)self);
    }
    if (!self.eventTap) {
        BOOL ax = AXIsProcessTrusted();
        BOOL listen = CGPreflightListenEventAccess();
        shareLog(@"CGEventTapCreate failed! ax=%d listen=%d", ax, listen);
        if (!ax) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        }
        if (!listen) CGRequestListenEventAccess();
        if (!ax && !listen) self.lastErrorMessage = @"请开启「辅助功能」和「输入监控」权限后重试";
        else if (!ax) self.lastErrorMessage = @"请开启「辅助功能」权限（若已开，删掉旧条目重加并重启）";
        else if (!listen) self.lastErrorMessage = @"请开启「输入监控」权限后重试";
        else self.lastErrorMessage = @"事件监听启动失败，请退出并重新打开 PadLink";
        [self.delegate usbShareHostStateDidChange];
        return NO;
    }
    self.lastErrorMessage = nil;
    self.eventTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, self.eventTap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), self.eventTapSource, kCFRunLoopCommonModes);
    CGEventTapEnable(self.eventTap, true);
    shareLog(@"Mac CGEventTap active (%@)! ax=%d listen=%d",
             usedHID ? @"HID" : @"Session", AXIsProcessTrusted(), CGPreflightListenEventAccess());
    return YES;
}

- (void)teardownEventTap {
    if (self.eventTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), self.eventTapSource, kCFRunLoopCommonModes);
        CFRelease(self.eventTapSource);
        self.eventTapSource = NULL;
    }
    if (self.eventTap) {
        CFRelease(self.eventTap);
        self.eventTap = NULL;
    }
}

- (BOOL)toggleSharingEnabled {
    if (self.sharingEnabled) {
        if (self.controllingPad) [self returnToMacControl];
        self.sharingEnabled = NO;
        [self teardownEventTap];
        shareLog(@"USB sharing disabled");
        [self.delegate usbShareHostStateDidChange];
        return NO;
    } else {
        if (!self.usbConnected) [self attemptUSBConnect];
        if (![self ensureEventTap]) return NO;
        self.sharingEnabled = YES;
        [self sendLanPing];
        shareLog(@"USB sharing armed (100%% wired USB HID, edgeMode=%ld)", (long)self.edgeMode);
        [self.delegate usbShareHostStateDidChange];
        return YES;
    }
}

- (void)showMacCaptureShield {
    [self hideMacCaptureShield];
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (front && front.processIdentifier != getpid()) self.previousMacApp = front;

    NSPoint mouseLoc = [NSEvent mouseLocation];
    NSWindow *keyWin = nil;
    self.shieldWindows = [NSMutableArray array];
    for (NSScreen *scr in NSScreen.screens) {
        PLShieldWindow *w = [[PLShieldWindow alloc] initWithContentRect:scr.frame
                                                              styleMask:NSWindowStyleMaskBorderless
                                                                backing:NSBackingStoreBuffered
                                                                  defer:NO];
        PLShieldView *sv = [[PLShieldView alloc] initWithFrame:NSMakeRect(0, 0, scr.frame.size.width, scr.frame.size.height)];
        w.contentView = sv;
        w.opaque = NO;
        w.backgroundColor = [NSColor colorWithWhite:0.0 alpha:0.001];
        w.hasShadow = NO;
        w.ignoresMouseEvents = NO;
        w.releasedWhenClosed = NO;
        w.level = NSScreenSaverWindowLevel;
        w.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary |
                                NSWindowCollectionBehaviorStationary |
                                NSWindowCollectionBehaviorIgnoresCycle);
        [w orderFrontRegardless];
        [w invalidateCursorRectsForView:sv];
        [self.shieldWindows addObject:w];
        if (NSPointInRect(mouseLoc, scr.frame)) keyWin = w;
    }
    [[NSRunningApplication currentApplication] activateWithOptions:NSApplicationActivateAllWindows];
    [NSApp activateIgnoringOtherApps:YES];
    NSWindow *targetKey = keyWin ?: self.shieldWindows.firstObject;
    if (targetKey) [targetKey makeKeyAndOrderFront:nil];
}

- (void)hideMacCaptureShield {
    for (NSWindow *w in self.shieldWindows) [w orderOut:nil];
    [self.shieldWindows removeAllObjects];
}

- (void)engageMacCursorHidden {
    enableBackgroundCursorHiding();
    if (!_blankCursorPushed) {
        [transparentBlankCursor() push];
        _blankCursorPushed = YES;
    }
    hideCursorOnAllDisplays();
    _macHideDepth++;
    [self.cursorGuardTimer invalidate];
    self.cursorGuardTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                             target:self
                                                           selector:@selector(guardMacCursorHidden)
                                                           userInfo:nil
                                                            repeats:YES];
}

- (void)guardMacCursorHidden {
    if (!self.controllingPad) {
        [self.cursorGuardTimer invalidate];
        self.cursorGuardTimer = nil;
        return;
    }
    if (isSystemCursorVisible()) {
        enableBackgroundCursorHiding();
        [transparentBlankCursor() set];
        hideCursorOnAllDisplays();
        if (_macHideDepth < 8) _macHideDepth++;
    }
}

- (void)restoreMacCursorVisible {
    [self.cursorGuardTimer invalidate];
    self.cursorGuardTimer = nil;
    if (_blankCursorPushed) {
        [NSCursor pop];
        _blankCursorPushed = NO;
    }
    [[NSCursor arrowCursor] set];
    int count = (_macHideDepth > 0) ? _macHideDepth : 1;
    for (int i = 0; i < count; i++) showCursorOnAllDisplays();
    _macHideDepth = 0;
}

- (void)enterPadControlViaEdge:(PLExitEdge)edge normPos:(double)normPos displayBounds:(CGRect)exitBounds {
    if (self.controllingPad) return;
    if (!self.usbConnected) {
        [self attemptUSBConnect];
        if (!self.usbConnected && !(_hasPeerAddr && self.lanPeerDetected)) return;
    }
    if (![self ensureEventTap]) return;

    _activeExitEdge = edge;
    _exitDisplayBounds = (exitBounds.size.width > 100) ? exitBounds : CGDisplayBounds(CGMainDisplayID());
    _entryNormPos = fmin(fmax(normPos, 0.05), 0.95);
    _pressedCount = 0;
    _currentMods = 0;
    _mouseButtons = 0;
    _scrollAccumX = _scrollAccumY = 0;
    os_unfair_lock_lock(&_motionLock);
    _pendingMoveX = _pendingMoveY = 0;
    _newMovesInTick = 0;
    _lastMoveEventTime = 0;
    _lastNetMoveSendTime = 0;
    _inputDtEMA = 0.00833;
    _pendingUSBWheelX = _pendingUSBWheelY = 0;
    os_unfair_lock_unlock(&_motionLock);
    _sessInMoves = 0;
    _sessUSBFrames = 0;
    _sessScrollPkts = 0;
    _sessHorizScrollPkts = 0;
    _sessGestPkts = 0;
    memset(_sessHidSeen, 0, sizeof(_sessHidSeen));
    memset(_sessHidDropped, 0, sizeof(_sessHidDropped));
    _sessStartTime = CFAbsoluteTimeGetCurrent();
    _linearSessionGen++;
    _padLinearConfirmed = NO; // Wait for Pad's PADLINK_LIN 1 <gen> ACK before enabling 4.167x linear gain!
    _peerBorderFlags = 0;
    _returnPushL = _returnPushR = _returnPushT = 0;
    _escTapCount = 0;
    _savedMacInputSourceID = hostCurrentInputSourceID();
    _savedMacCapsLock = hostGetCapsLockState();
    _capsPairDown = NO;
    _lastCapsAlphaOn = ((CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & kCGEventFlagMaskAlphaShift) != 0);
    _fnIsDown = NO;
    _fnSolo = NO;
    _dockSwipeFired = NO;
    _magnifyAccum = 0;

    double pw = self.padScreenSize.width;
    double ph = self.padScreenSize.height;
    NSString *padEntryName = @"left";
    if (edge == PLExitEdgeRight) {
        _virtX = 28.0; _virtY = _entryNormPos * ph; padEntryName = @"left";
    } else if (edge == PLExitEdgeLeft) {
        _virtX = pw - 28.0; _virtY = _entryNormPos * ph; padEntryName = @"right";
    } else if (edge == PLExitEdgeBottom) {
        _virtX = _entryNormPos * pw; _virtY = 28.0; padEntryName = @"top";
    } else {
        _virtX = pw * 0.5; _virtY = ph * 0.5; padEntryName = @"center";
    }

    _activeEntryEdgeName = padEntryName;
    [self showMacCaptureShield];
    CGAssociateMouseAndMouseCursorPosition(false);
    [self engageMacCursorHidden];

    _enterGraceUntil = CFAbsoluteTimeGetCurrent() + 0.35;
    _usbHoldUntil = (self.usbConnected && _hasPeerAddr) ? (CFAbsoluteTimeGetCurrent() + 0.14) : 0;
    self.controllingPad = YES;
    [self startUSBPaceTimer];

    // Tell Pad companion to warp initial cursor, disable double acceleration (linear 1:1), hide VK!
    // Keep PADLINK_ENTER tiny (<64B, never fragmented!) and send clipboard separately!
    uint32_t gen = _linearSessionGen;
    if (_hasPeerAddr) {
        NSString *enterMsg = [NSString stringWithFormat:@"PADLINK_ENTER %@ %.4f %u\n", padEntryName, _entryNormPos, gen];
        [self sendToPeer:enterMsg];
        if (self.syncClipboard) {
            NSString *s = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
            if (s.length > 0 && s.length < 32000) {
                [self sendToPeer:[NSString stringWithFormat:@"PADLINK_CLIP\n%@", s]];
            }
        }
        // Redundant copy after 25ms in case a packet is dropped
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.025 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.controllingPad && self->_linearSessionGen == gen && !self->_padLinearConfirmed) {
                [self sendToPeer:[NSString stringWithFormat:@"PADLINK_ENTER %@ %.4f %u\n", padEntryName, self->_entryNormPos, gen]];
            }
        });
    } else {
        // Peer not yet discovered (e.g. Pad just booted); broadcast ping so companion wakes & warps asap
        [self sendLanPing];
        [self writeUSBLineImmediate:@"P 0 1 0"];
    }

    shareLog(@"Entered Pad control (wired USB 120Hz, entry=%@, norm=%.2f, gen=%u, holding USB until Pad warp+linear ACK)", padEntryName, _entryNormPos, gen);
    [self.delegate usbShareHostStateDidChange];
}

- (void)enterPadControlManually {
    if (!self.sharingEnabled) {
        if (![self toggleSharingEnabled]) return;
    }
    PLExitEdge edge = PLExitEdgeRight;
    if (self.edgeMode == PLEdgeModeLeft) edge = PLExitEdgeLeft;
    else if (self.edgeMode == PLEdgeModeBottom) edge = PLExitEdgeBottom;
    [self enterPadControlViaEdge:edge normPos:0.5 displayBounds:CGDisplayBounds(CGMainDisplayID())];
}

- (void)returnToMacAtPadExitEdge:(NSString *)padEdge normPos:(double)normPos {
    [self returnToMacAtPadExitEdge:padEdge normPos:normPos notifyPeer:YES];
}

- (void)returnToMacAtPadExitEdge:(NSString *)padEdge normPos:(double)normPos notifyPeer:(BOOL)notifyPeer {
    if (!self.controllingPad) return;
    self.controllingPad = NO;
    _padLinearConfirmed = NO;
    _linearSessionGen++;
    [self stopUSBPaceTimer];
    _lastReturnTime = CFAbsoluteTimeGetCurrent();
    double dur = fmax(_lastReturnTime - _sessStartTime, 0.001);
    double inDtMs = _inputDtEMA * 1000.0;
    uint64_t inM = _sessInMoves, usbF = _sessUSBFrames, scP = _sessScrollPkts, hScP = _sessHorizScrollPkts, gsP = _sessGestPkts;
    NSMutableString *hidSummary = [NSMutableString string];
    for (int i = 0; i < 64; i++) {
        if (_sessHidSeen[i] > 0) {
            if (hidSummary.length > 0) [hidSummary appendString:@","];
            if (_sessHidDropped[i] > 0) [hidSummary appendFormat:@"%d:%u(drop %u)", i, _sessHidSeen[i], _sessHidDropped[i]];
            else [hidSummary appendFormat:@"%d:%u", i, _sessHidSeen[i]];
        }
    }
    _pressedCount = 0;
    _currentMods = 0;
    os_unfair_lock_lock(&_motionLock);
    _mouseButtons = 0;
    _pendingMoveX = _pendingMoveY = 0;
    _pendingUSBWheelX = _pendingUSBWheelY = 0;
    os_unfair_lock_unlock(&_motionLock);
    _pushAccum = 0;
    _returnPushL = _returnPushR = _returnPushT = 0;

    if (self.usbConnected) {
        [self writeUSBLineImmediate:@"R"];
    } else if (_hasPeerAddr) {
        [self sendNetKeyCode:0 kind:5 isRepeat:NO flags:0];
    }
    if (notifyPeer && _hasPeerAddr) {
        [self sendToPeer:@"PADLINK_LEAVE"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.025 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.controllingPad) [self sendToPeer:@"PADLINK_LEAVE"];
        });
    }

    double pos = fmin(fmax(normPos, 0.05), 0.95);
    CGPoint retPt;
    if ([padEdge isEqualToString:@"left"]) {
        CGRect b = rightmostMacDisplayBounds();
        retPt = CGPointMake(CGRectGetMaxX(b) - 48.0, b.origin.y + pos * b.size.height);
    } else if ([padEdge isEqualToString:@"right"]) {
        CGRect b = leftmostMacDisplayBounds();
        retPt = CGPointMake(b.origin.x + 48.0, b.origin.y + pos * b.size.height);
    } else if ([padEdge isEqualToString:@"top"]) {
        CGRect b = (_exitDisplayBounds.size.width > 100) ? _exitDisplayBounds : CGDisplayBounds(CGMainDisplayID());
        retPt = CGPointMake(b.origin.x + pos * b.size.width, CGRectGetMaxY(b) - 48.0);
    } else {
        CGRect b = (_exitDisplayBounds.size.width > 100) ? _exitDisplayBounds : CGDisplayBounds(CGMainDisplayID());
        retPt = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
    }

    [self hideMacCaptureShield];
    CGAssociateMouseAndMouseCursorPosition(true);
    CGWarpMouseCursorPosition(retPt);
    [self restoreMacCursorVisible];

    if (self.previousMacApp && !self.previousMacApp.terminated) {
        [self.previousMacApp activateWithOptions:0];
    }

    // Restore Mac's original CapsLock LED & input source so Pad IME switches NEVER leak to Mac!
    NSString *savedIME = [_savedMacInputSourceID copy];
    BOOL savedCaps = _savedMacCapsLock;
    hostSetCapsLockState(savedCaps);
    if (savedIME.length > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.09 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (self.controllingPad) return;
            hostSetCapsLockState(savedCaps);
            NSString *curIME = hostCurrentInputSourceID();
            if (![curIME isEqualToString:savedIME]) {
                // First try clean Ctrl+Space if Mac has 2 sources (avoids macOS FB12095679 CJKV inactive bug!)
                NSDictionary *flt = @{
                    (__bridge id)kTISPropertyInputSourceCategory: (__bridge id)kTISCategoryKeyboardInputSource,
                    (__bridge id)kTISPropertyInputSourceIsSelectCapable: @YES,
                    (__bridge id)kTISPropertyInputSourceIsEnabled: @YES
                };
                CFArrayRef srcs = TISCreateInputSourceList((__bridge CFDictionaryRef)flt, false);
                CFIndex cnt = srcs ? CFArrayGetCount(srcs) : 0;
                if (srcs) CFRelease(srcs);
                if (cnt == 2) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                        hostPostLocalControlSpace();
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            if (!self.controllingPad && ![hostCurrentInputSourceID() isEqualToString:savedIME]) {
                                hostSelectInputSourceByID(savedIME);
                            }
                        });
                    });
                } else {
                    hostSelectInputSourceByID(savedIME);
                }
                shareLog(@"Restored Mac IME on return: %@ -> %@", curIME, savedIME);
            }
        });
    }

    shareLog(@"Returned control to Mac (from Pad %@ edge, norm=%.2f | dur=%.1fs inMoves=%llu inDt=%.1fms usbFrames=%llu scroll=%llu(h=%llu) gest=%llu hid=[%@])",
             padEdge, pos, dur, (unsigned long long)inM, inDtMs, (unsigned long long)usbF,
             (unsigned long long)scP, (unsigned long long)hScP, (unsigned long long)gsP,
             hidSummary.length > 0 ? hidSummary : @"-");
    [self.delegate usbShareHostStateDidChange];
}

- (void)returnToMacControl {
    NSString *fallbackPadEdge = @"left";
    if (_activeExitEdge == PLExitEdgeLeft) fallbackPadEdge = @"right";
    else if (_activeExitEdge == PLExitEdgeBottom) fallbackPadEdge = @"top";
    [self returnToMacAtPadExitEdge:fallbackPadEdge normPos:_entryNormPos];
}

#pragma mark - Event Handling (100% Wired USB HID Mouse, Scroll, Keys & Gestures)

- (double)effectiveUSBMouseScale {
    double userMul = (self.speedScale > 0.1) ? self.speedScale : 1.08; // Adaptive: matches 1600pt Pad to 1470pt Mac
    if (!self.usbConnected) {
        // Wired USB-NCM UDP mode injects direct macOS screen points (no HID CPI curve): exact 1:1 tracking!
        return userMul;
    }
    // Piano USB Pointer declares HIDPointerResolution = 400 CPI.
    // Under Pad linear mode (HIDMouseAcceleration = -1.0), macOS scales HID counts by 96/400 = 0.2400!
    // Multiply by exact inverse (400/96 = 4.1666667) so 1 pt on Mac == 1.000 pt on Pad with sub-pixel smoothness!
    if (_padLinearConfirmed) {
        return (400.0 / 96.0) * userMul;
    }
    // Pre-linear / Pad-booting fallback: Pad still uses macOS default acceleration curve, so keep 1.0x gain (no speed spike!)
    return 1.00 * userMul;
}

- (void)sendCurrentKeyboardReport {
    NSMutableString *cmd = [NSMutableString stringWithFormat:@"K %x", _currentMods];
    for (int i = 0; i < _pressedCount; i++) [cmd appendFormat:@" %x", _pressedUsages[i]];
    [self writeUSBLineImmediate:cmd];
}

- (BOOL)edgeAllowed:(PLExitEdge)edge {
    if (self.edgeMode == PLEdgeModeManual) return NO;
    if (self.edgeMode == PLEdgeModeAdaptive) return YES;
    if (self.edgeMode == PLEdgeModeRight) return edge == PLExitEdgeRight;
    if (self.edgeMode == PLEdgeModeLeft) return edge == PLExitEdgeLeft;
    if (self.edgeMode == PLEdgeModeBottom) return edge == PLExitEdgeBottom;
    return NO;
}

- (CGEventRef)handleTapEvent:(CGEventRef)event type:(CGEventType)type {
    if (!self.sharingEnabled) return event;

    if (type == kCGEventKeyDown) {
        CGKeyCode kc = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        CGEventFlags fl = CGEventGetFlags(event);
        BOOL ctrlOpt = ((fl & (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) == (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate));
        if (kc == kVK_Tab && ctrlOpt && !(fl & kCGEventFlagMaskCommand)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.controllingPad) [self returnToMacControl];
                else [self enterPadControlManually];
            });
            return NULL;
        }
    }

    // 1. Not controlling Pad -> watch Mac outer borders
    if (!self.controllingPad) {
        BOOL canCross = self.usbConnected || (self.lanPeerDetected && _hasPeerAddr);
        if (type == kCGEventMouseMoved && canCross && self.edgeMode != PLEdgeModeManual) {
            if ((CFAbsoluteTimeGetCurrent() - _lastReturnTime) < 0.45) return event;
            CGPoint loc = CGEventGetLocation(event);
            double dx = (double)CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
            double dy = (double)CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
            CGRect b = displayBoundsContainingPoint(loc);

            PLExitEdge hit = PLExitEdgeNone;
            double push = 0;
            double norm = 0.5;
            if (loc.x >= CGRectGetMaxX(b) - 2.0 && dx >= 0 && [self edgeAllowed:PLExitEdgeRight] && !pointHasNeighborDisplay(loc, PLExitEdgeRight)) {
                hit = PLExitEdgeRight; push = fmax(dx, 4.0); norm = (loc.y - b.origin.y) / fmax(b.size.height, 1.0);
            } else if (loc.x <= b.origin.x + 2.0 && dx <= 0 && [self edgeAllowed:PLExitEdgeLeft] && !pointHasNeighborDisplay(loc, PLExitEdgeLeft)) {
                hit = PLExitEdgeLeft; push = fmax(-dx, 4.0); norm = (loc.y - b.origin.y) / fmax(b.size.height, 1.0);
            } else if (loc.y >= CGRectGetMaxY(b) - 2.0 && dy >= 0 && [self edgeAllowed:PLExitEdgeBottom] && !pointHasNeighborDisplay(loc, PLExitEdgeBottom)) {
                hit = PLExitEdgeBottom; push = fmax(dy, 4.0); norm = (loc.x - b.origin.x) / fmax(b.size.width, 1.0);
            }

            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (hit != PLExitEdgeNone) {
                if (hit != _pushEdge || (now - _lastPushTime) > 0.40) {
                    _pushEdge = hit; _pushAccum = 0;
                }
                _pushAccum += push;
                _lastPushTime = now;
                if (_pushAccum >= 18.0) {
                    _pushAccum = 0;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self enterPadControlViaEdge:hit normPos:norm displayBounds:b];
                    });
                }
            } else if ((now - _lastPushTime) > 0.25) {
                _pushAccum = 0;
            }
        }
        return event;
    }

    // 2. Actively controlling Pad -> 100% wired USB HID (zero Wi-Fi jitter!) & swallow on Mac!
    switch ((int)type) {
        case kCGEventMouseMoved:
        case kCGEventLeftMouseDragged:
        case kCGEventRightMouseDragged:
        case kCGEventOtherMouseDragged: {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            double rawDX = (double)CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
            double rawDY = (double)CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
            if (fabs(rawDX) > 320.0 || fabs(rawDY) > 320.0) return NULL;

            double scale = [self effectiveUSBMouseScale];
            double scaledDX = rawDX * scale;
            double scaledDY = rawDY * scale;

            // Adaptive Return-Edge detection (plain move only, after 0.35s entry grace!)
            if (type == kCGEventMouseMoved && now >= _enterGraceUntil) {
                BOOL allEdges = (self.edgeMode == PLEdgeModeAdaptive);
                BOOL canL = allEdges || (_activeExitEdge == PLExitEdgeRight);
                BOOL canR = allEdges || (_activeExitEdge == PLExitEdgeLeft);
                BOOL canT = allEdges || (_activeExitEdge == PLExitEdgeBottom);
                NSString *exitEdge = nil;
                double exitNorm = 0.5;

                if (_hasPeerAddr) {
                    if (now - _lastReturnPushTime > 0.35) _returnPushL = _returnPushR = _returnPushT = 0;
                    if ((_peerBorderFlags & 1) && rawDX < 0 && canL) {
                        _returnPushL += -rawDX; _returnPushR = _returnPushT = 0; _lastReturnPushTime = now;
                        if (_returnPushL >= 28.0) { exitEdge = @"left"; exitNorm = _peerNormY; }
                    } else if ((_peerBorderFlags & 2) && rawDX > 0 && canR) {
                        _returnPushR += rawDX; _returnPushL = _returnPushT = 0; _lastReturnPushTime = now;
                        if (_returnPushR >= 28.0) { exitEdge = @"right"; exitNorm = _peerNormY; }
                    } else if ((_peerBorderFlags & 4) && rawDY < 0 && canT) {
                        _returnPushT += -rawDY; _returnPushL = _returnPushR = 0; _lastReturnPushTime = now;
                        if (_returnPushT >= 34.0) { exitEdge = @"top"; exitNorm = _peerNormX; }
                    } else {
                        _returnPushL = _returnPushR = _returnPushT = 0;
                    }
                } else {
                    double pw = self.padScreenSize.width;
                    double ph = self.padScreenSize.height;
                    double userMul = (self.speedScale > 0.1) ? self.speedScale : 1.08;
                    _virtX += rawDX * userMul; _virtY += rawDY * userMul;
                    if (_virtX < -40.0 && canL) { exitEdge = @"left"; exitNorm = _virtY / fmax(ph, 1.0); }
                    else if (_virtX > pw + 40.0 && canR) { exitEdge = @"right"; exitNorm = _virtY / fmax(ph, 1.0); }
                    else if (_virtY < -40.0 && canT) { exitEdge = @"top"; exitNorm = _virtX / fmax(pw, 1.0); }
                    _virtX = fmin(fmax(_virtX, -45.0), pw + 45.0);
                    _virtY = fmin(fmax(_virtY, -45.0), ph + 45.0);
                }

                if (exitEdge) {
                    _returnPushL = _returnPushR = _returnPushT = 0;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [self returnToMacAtPadExitEdge:exitEdge normPos:exitNorm];
                    });
                    return NULL;
                }
            }

            if (rawDX != 0.0 || rawDY != 0.0) {
                BOOL sendNow = NO;
                double sendDX = 0, sendDY = 0;
                uint8_t sendBtns = 0;
                int sendWY = 0, sendWX = 0;
                os_unfair_lock_lock(&_motionLock);
                _pendingMoveX += scaledDX;
                _pendingMoveY += scaledDY;
                _newMovesInTick++;
                _sessInMoves++;
                if (_lastMoveEventTime > 0) {
                    double dt = now - _lastMoveEventTime;
                    if (dt >= 0.0005 && dt <= 0.05) {
                        _inputDtEMA = _inputDtEMA * 0.85 + dt * 0.15;
                    }
                }
                _lastMoveEventTime = now;
                if (!self.usbConnected && _udpSock >= 0 && _hasPeerAddr && (now - _lastNetMoveSendTime) >= 0.0055) {
                    sendDX = _pendingMoveX;
                    sendDY = _pendingMoveY;
                    _pendingMoveX = 0;
                    _pendingMoveY = 0;
                    sendBtns = _mouseButtons;
                    sendWY = _pendingUSBWheelY;
                    sendWX = _pendingUSBWheelX;
                    _pendingUSBWheelY = 0;
                    _pendingUSBWheelX = 0;
                    _lastNetMoveSendTime = now;
                    sendNow = YES;
                }
                os_unfair_lock_unlock(&_motionLock);
                if (sendNow) {
                    [self sendNetMouseMoveDX:sendDX dy:sendDY btns:sendBtns wy:sendWY wx:sendWX];
                    _sessUSBFrames++;
                }
            }
            return NULL;
        }
        case kCGEventLeftMouseDown: {
            os_unfair_lock_lock(&_motionLock); uint8_t oldB = _mouseButtons; _mouseButtons |= 0x01; uint8_t newB = _mouseButtons; os_unfair_lock_unlock(&_motionLock);
            if (self.usbConnected) [self sendMouseButtonChangeFrom:oldB to:newB];
            else [self sendNetMouseButton:0 down:YES clickCount:CGEventGetIntegerValueField(event, kCGMouseEventClickState) oldBtns:oldB allBtns:newB flags:CGEventGetFlags(event)];
            return NULL;
        }
        case kCGEventLeftMouseUp: {
            os_unfair_lock_lock(&_motionLock); uint8_t oldB = _mouseButtons; _mouseButtons &= (uint8_t)~0x01; uint8_t newB = _mouseButtons; os_unfair_lock_unlock(&_motionLock);
            if (self.usbConnected) [self sendMouseButtonChangeFrom:oldB to:newB];
            else [self sendNetMouseButton:0 down:NO clickCount:CGEventGetIntegerValueField(event, kCGMouseEventClickState) oldBtns:oldB allBtns:newB flags:CGEventGetFlags(event)];
            return NULL;
        }
        case kCGEventRightMouseDown: {
            os_unfair_lock_lock(&_motionLock); uint8_t oldB = _mouseButtons; _mouseButtons |= 0x02; uint8_t newB = _mouseButtons; os_unfair_lock_unlock(&_motionLock);
            if (self.usbConnected) [self sendMouseButtonChangeFrom:oldB to:newB];
            else [self sendNetMouseButton:1 down:YES clickCount:CGEventGetIntegerValueField(event, kCGMouseEventClickState) oldBtns:oldB allBtns:newB flags:CGEventGetFlags(event)];
            return NULL;
        }
        case kCGEventRightMouseUp: {
            os_unfair_lock_lock(&_motionLock); uint8_t oldB = _mouseButtons; _mouseButtons &= (uint8_t)~0x02; uint8_t newB = _mouseButtons; os_unfair_lock_unlock(&_motionLock);
            if (self.usbConnected) [self sendMouseButtonChangeFrom:oldB to:newB];
            else [self sendNetMouseButton:1 down:NO clickCount:CGEventGetIntegerValueField(event, kCGMouseEventClickState) oldBtns:oldB allBtns:newB flags:CGEventGetFlags(event)];
            return NULL;
        }
        case kCGEventOtherMouseDown: {
            os_unfair_lock_lock(&_motionLock); uint8_t oldB = _mouseButtons; _mouseButtons |= 0x04; uint8_t newB = _mouseButtons; os_unfair_lock_unlock(&_motionLock);
            if (self.usbConnected) [self sendMouseButtonChangeFrom:oldB to:newB];
            else [self sendNetMouseButton:2 down:YES clickCount:CGEventGetIntegerValueField(event, kCGMouseEventClickState) oldBtns:oldB allBtns:newB flags:CGEventGetFlags(event)];
            return NULL;
        }
        case kCGEventOtherMouseUp: {
            os_unfair_lock_lock(&_motionLock); uint8_t oldB = _mouseButtons; _mouseButtons &= (uint8_t)~0x04; uint8_t newB = _mouseButtons; os_unfair_lock_unlock(&_motionLock);
            if (self.usbConnected) [self sendMouseButtonChangeFrom:oldB to:newB];
            else [self sendNetMouseButton:2 down:NO clickCount:CGEventGetIntegerValueField(event, kCGMouseEventClickState) oldBtns:oldB allBtns:newB flags:CGEventGetFlags(event)];
            return NULL;
        }
        case kCGEventScrollWheel: {
            int64_t isCont = CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous);
            int64_t sPhase = CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase);
            int64_t mPhase = CGEventGetIntegerValueField(event, kCGScrollWheelEventMomentumPhase);
            if ((isCont || sPhase != 0 || mPhase != 0) && _hasPeerAddr) {
                // 100% lossless native macOS 27.3 continuous scroll + phase boundaries (MayBegin/Began/Ended) + momentum!
                [self forwardRawCGEventToPeer:event];
                _sessScrollPkts++;
                if (CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2) != 0 ||
                    CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2) != 0) {
                    _sessHorizScrollPkts++;
                }
            } else {
                // Discrete mouse wheel or offline pure-USB fallback -> paced cleanly inside the 120Hz USB tick!
                int wy = 0, wx = 0;
                if (isCont) {
                    double py = (double)CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1);
                    double px = (double)CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis2);
                    _scrollAccumY += py / 10.0;
                    _scrollAccumX += px / 10.0;
                    wy = (int)trunc(_scrollAccumY);
                    wx = (int)trunc(_scrollAccumX);
                    _scrollAccumY -= wy;
                    _scrollAccumX -= wx;
                } else {
                    wy = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis1);
                    wx = (int)CGEventGetIntegerValueField(event, kCGScrollWheelEventDeltaAxis2);
                }
                if (wy != 0 || wx != 0) {
                    os_unfair_lock_lock(&_motionLock);
                    _pendingUSBWheelY += wy;
                    _pendingUSBWheelX += wx;
                    os_unfair_lock_unlock(&_motionLock);
                }
            }
            return NULL;
        }
        case 18: // Rotate
        case 19: // BeginGesture
        case 20: // EndGesture
        case 29: // NSEventTypeGesture (3/4-finger Mission Control, Spaces, Show Desktop, Pinch, NavSwipe)
        case 30: // Magnify
        case 31: // Swipe
        case 32: // SmartMagnify
        {
            if ((int)type == 29) {
                // MacBook trackpads fire type 29 with hidType 0/1/11 at 240Hz during plain 1-finger cursor movement!
                // Forward ALL real multi-finger gestures & Begin/End boundaries (including 61=GestureStarted & 62=GestureEnded
                // required by Chrome HistorySwiper / Safari / AppKit!), while dropping only 1-finger touch noise.
                int64_t hidType = CGEventGetIntegerValueField(event, (CGEventField)110);
                int idx = (hidType >= 0 && hidType < 64) ? (int)hidType : 63;
                _sessHidSeen[idx]++;
                BOOL keep = (hidType == 5  || // Rotation
                             hidType == 6  || // Scroll gesture
                             hidType == 8  || // Zoom / Pinch
                             hidType == 16 || // NavigationSwipe (2/3-finger page back/forward)
                             hidType == 22 || // ZoomToggle (Smart Zoom)
                             hidType == 23 || // DockSwipe (3/4-finger Spaces / Mission Control / Show Desktop)
                             hidType == 25 || // NavSwipe
                             hidType == 27 || // FluidTouchGesture
                             hidType == 28 || // BoundaryScroll
                             hidType == 29 || // Gesture / FluidTouch
                             hidType == 30 || // DockControl
                             hidType == 31 || // Swipe
                             hidType == 32 || // SmartMagnify
                             hidType == 61 || // kCGHIDEventTypeGestureStarted (beginGestureWithEvent:)
                             hidType == 62);  // kCGHIDEventTypeGestureEnded (endGestureWithEvent:)
                if (!keep) {
                    _sessHidDropped[idx]++;
                    return NULL;
                }
            }
            if (_hasPeerAddr) {
                // Lossless native macOS 27.3 multi-finger trackpad gesture replay on Pad's dedicated high-priority netQueue!
                [self forwardRawCGEventToPeer:event];
                _sessGestPkts++;
            } else if ((int)type == 29) {
                // Offline pure-USB fallback
                int64_t hidType = CGEventGetIntegerValueField(event, (CGEventField)110);
                int64_t phase = CGEventGetIntegerValueField(event, (CGEventField)132);
                if (hidType == 23) {
                    int64_t motion = CGEventGetIntegerValueField(event, (CGEventField)123);
                    double progress = CGEventGetDoubleValueField(event, (CGEventField)124);
                    if (phase == 1) _dockSwipeFired = NO;
                    else if (!_dockSwipeFired && fabs(progress) >= 0.16) {
                        _dockSwipeFired = YES;
                        if (motion == 2) [self sendUSBShortcutMods:0x01 usage:(progress > 0 ? 0x52 : 0x51)];
                        else if (motion == 1) [self sendUSBShortcutMods:0x01 usage:(progress > 0 ? 0x50 : 0x4F)];
                        else if (motion == 3 && progress > 0) [self sendUSBShortcutMods:0x00 usage:0x44];
                    } else if (phase == 4 || phase == 8) {
                        _dockSwipeFired = NO;
                    }
                } else if (hidType == 8) {
                    double mag = CGEventGetDoubleValueField(event, (CGEventField)113);
                    if (phase == 1) _magnifyAccum = 0;
                    _magnifyAccum += mag;
                    if (_magnifyAccum >= 0.14) { _magnifyAccum = 0; [self sendUSBShortcutMods:0x08 usage:0x2E]; }
                    else if (_magnifyAccum <= -0.14) { _magnifyAccum = 0; [self sendUSBShortcutMods:0x08 usage:0x2D]; }
                }
            }
            return NULL;
        }
        case 14: {
            // NX_SYSDEFINED: swallow Mac CapsLock/Globe input-switch system events while controlling Pad
            NSEvent *nsEv = [NSEvent eventWithCGEvent:event];
            short sub = nsEv ? nsEv.subtype : 0;
            if (sub == 19 || sub == 21) {
                return NULL;
            }
            return event;
        }
        case kCGEventFlagsChanged: {
            CGKeyCode kc = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            CGEventFlags fl = CGEventGetFlags(event);
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

            if (kc == kVK_CapsLock) {
                // Chinese MacBook "中/英" (Caps Lock) key -> instant wired USB Ctrl+Space switch on Pad!
                // Handles both press+release pairs (CapsLock switch mode) and single toggle events cleanly,
                // AND immediately restores Mac's own CapsLock LED + input source so Mac stays 100% isolated!
                BOOL triggered = NO;
                BOOL alphaOn = ((fl & kCGEventFlagMaskAlphaShift) != 0);
                if (alphaOn != _lastCapsAlphaOn) {
                    _lastCapsAlphaOn = alphaOn;
                    _capsPairDown = NO;
                    if ((now - _lastIMEKeyFireTime) > 0.18) {
                        _lastIMEKeyFireTime = now;
                        triggered = YES;
                        if (self.usbConnected) [self sendUSBShortcutMods:0x01 usage:0x2C];
                        else [self sendNetKeyCode:kVK_Space kind:4 isRepeat:NO flags:0];
                        shareLog(@"IME switch: CapsLock toggle -> Pad Ctrl+Space");
                    }
                } else {
                    if (!_capsPairDown || (now - _capsDownTime) > 0.45) {
                        _capsPairDown = YES;
                        _capsDownTime = now;
                        if ((now - _lastIMEKeyFireTime) > 0.18) {
                            _lastIMEKeyFireTime = now;
                            triggered = YES;
                            if (self.usbConnected) [self sendUSBShortcutMods:0x01 usage:0x2C];
                            else [self sendNetKeyCode:kVK_Space kind:4 isRepeat:NO flags:0];
                            shareLog(@"IME switch: CapsLock (中/英) tap -> Pad Ctrl+Space");
                        }
                    } else {
                        // Matching key-up within 450ms -> consume without double-firing
                        _capsPairDown = NO;
                    }
                }
                if (triggered) {
                    BOOL savedCaps = self->_savedMacCapsLock;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        if (self.controllingPad) hostSetCapsLockState(savedCaps);
                    });
                }
                return NULL;
            }

            if (kc == kVK_Function) {
                // MacBook "🌐 Fn" (Globe) solo tap -> instant wired USB Ctrl+Space switch on Pad!
                BOOL fnDown = ((fl & kCGEventFlagMaskSecondaryFn) != 0);
                if (fnDown) {
                    _fnIsDown = YES;
                    _fnSolo = YES;
                    _fnDownTime = now;
                } else if (_fnIsDown) {
                    _fnIsDown = NO;
                    if (_fnSolo && (now - _fnDownTime) < 0.45 && (now - _lastIMEKeyFireTime) > 0.18) {
                        _lastIMEKeyFireTime = now;
                        if (self.usbConnected) [self sendUSBShortcutMods:0x01 usage:0x2C];
                        else [self sendNetKeyCode:kVK_Space kind:4 isRepeat:NO flags:0];
                        shareLog(@"IME switch: Globe/Fn tap -> Pad Ctrl+Space");
                    }
                    _fnSolo = NO;
                }
                return NULL;
            }

            _fnSolo = NO;
            if (!self.usbConnected) {
                [self sendNetKeyCode:(uint16_t)kc kind:3 isRepeat:NO flags:fl];
                return NULL;
            }
            uint8_t newMods = cgFlagsToHIDMods(fl);
            if (newMods != _currentMods) {
                _currentMods = newMods;
                [self sendCurrentKeyboardReport];
            }
            return NULL;
        }
        case kCGEventKeyDown: {
            _fnSolo = NO;
            CGKeyCode kc = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            BOOL isRep = (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0);
            if (kc == kVK_Escape && !isRep) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - _lastEscTime < 0.35) _escTapCount++;
                else _escTapCount = 1;
                _lastEscTime = now;
                if (_escTapCount >= 3) {
                    _escTapCount = 0;
                    dispatch_async(dispatch_get_main_queue(), ^{ [self returnToMacControl]; });
                    return NULL;
                }
            }
            if (!self.usbConnected) {
                CGEventFlags fl = CGEventGetFlags(event);
                BOOL onlyCtrl = ((fl & (kCGEventFlagMaskControl | kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift)) == kCGEventFlagMaskControl);
                if (kc == kVK_Space && onlyCtrl && !isRep) {
                    [self sendNetKeyCode:kVK_Space kind:4 isRepeat:NO flags:0];
                    shareLog(@"IME switch: Ctrl+Space -> Pad IME toggle");
                    return NULL;
                }
                [self sendNetKeyCode:(uint16_t)kc kind:1 isRepeat:isRep flags:fl];
                return NULL;
            }
            uint8_t usage = macKeyCodeToHIDUsage(kc);
            _currentMods = cgFlagsToHIDMods(CGEventGetFlags(event));
            if (usage != 0) {
                BOOL exists = NO;
                for (int i = 0; i < _pressedCount; i++) if (_pressedUsages[i] == usage) { exists = YES; break; }
                if (!exists && _pressedCount < 6) _pressedUsages[_pressedCount++] = usage;
                [self sendCurrentKeyboardReport];
            }
            return NULL;
        }
        case kCGEventKeyUp: {
            CGKeyCode kc = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
            if (!self.usbConnected) {
                [self sendNetKeyCode:(uint16_t)kc kind:2 isRepeat:NO flags:CGEventGetFlags(event)];
                return NULL;
            }
            uint8_t usage = macKeyCodeToHIDUsage(kc);
            _currentMods = cgFlagsToHIDMods(CGEventGetFlags(event));
            if (usage != 0) {
                for (int i = 0; i < _pressedCount; i++) {
                    if (_pressedUsages[i] == usage) {
                        for (int j = i; j < _pressedCount - 1; j++) _pressedUsages[j] = _pressedUsages[j + 1];
                        _pressedCount--;
                        break;
                    }
                }
                [self sendCurrentKeyboardReport];
            }
            return NULL;
        }
        default:
            return event;
    }
}

@end

#pragma mark - PadUSBShareClient (Pad Side — Linear 1:1 Mouse Mode + Border Watcher + Clipboard)

static BOOL padSetLinearMouseAcceleration(BOOL linear, double *savedAccelOut, double restoreVal) {
    NXEventHandle h = NXOpenEventStatus();
    if (!h) return NO;
    CFStringRef key = CFSTR("HIDMouseAcceleration");
    BOOL ok = NO;
    if (linear) {
        double cur = 0.6875;
        if (IOHIDGetAccelerationWithKey(h, key, &cur) == KERN_SUCCESS) {
            if (savedAccelOut) *savedAccelOut = cur;
        }
        kern_return_t kr = IOHIDSetAccelerationWithKey(h, key, -1.0);
        ok = (kr == KERN_SUCCESS);
        shareLog(@"Pad mouse accel -> LINEAR (-1.0), prev=%.4f kr=%d", cur, (int)kr);
    } else {
        if (restoreVal >= 0.0) {
            kern_return_t kr = IOHIDSetAccelerationWithKey(h, key, restoreVal);
            ok = (kr == KERN_SUCCESS);
            shareLog(@"Pad mouse accel restored -> %.4f kr=%d", restoreVal, (int)kr);
        }
    }
    NXCloseEventStatus(h);
    return ok;
}

@interface PadUSBShareClient () {
    int _udpSock;
    struct sockaddr_in _hostAddr;
    BOOL _hasHostAddr;
    unsigned int _hostLinkLocalIfIdx;
    double _savedMouseAccel;
    BOOL _hasSavedAccel;
    int _lastSentBorderFlags;
    CFAbsoluteTime _lastEnterTime;
    CFAbsoluteTime _lastLeaveTime;
    BOOL _padCursorHidden;
    CGPoint _cachedPadLoc;
    CFAbsoluteTime _cachedLocTime;
    CFAbsoluteTime _lastPenEventTime;
    CFAbsoluteTime _lastNonPenMouseTime;
    CGPoint _lastNonPenMouseLoc;
    // Direct USB-NCM UDP KVM state (used when sm8750-usb-hid=0, e.g. counhopig release builds)
    double _netX;
    double _netY;
    CGRect _padBounds;
    CGEventSourceRef _netEventSource;
    CFAbsoluteTime _lastNetMoveTime;
    CFAbsoluteTime _lastBorderSendTime;
    uint8_t _netBtns;
    CGEventFlags _netFlags;
    uint16_t _netDownKeys[16];
    int _netDownCount;
    // Per-session diagnostics (logged once on PADLINK_LEAVE, zero steady-state overhead)
    uint64_t _padMovesPosted;
    uint64_t _padMovesCoalesced;
    uint64_t _padGestsPosted;
    double _padPostTotalMs;
    double _padPostMaxMs;
}
@property (nonatomic, assign) BOOL remoteControlActive;
@property (nonatomic, assign) BOOL hostPeerReachable;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_source_t udpReadSource;
@property (nonatomic, strong) NSTimer *borderWatchTimer;
@end

@implementation PadUSBShareClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _udpSock = -1;
        _savedMouseAccel = 0.6875;
        _lastSentBorderFlags = -1;
        _cachedPadLoc = CGPointMake(800, 534);
        _lastNonPenMouseLoc = CGPointMake(800, 534);
        _padBounds = CGDisplayBounds(CGMainDisplayID());
        if (_padBounds.size.width < 100) _padBounds = CGRectMake(0, 0, 1600, 1068);
        _netEventSource = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        if (_netEventSource) {
            CGEventSourceSetLocalEventsSuppressionInterval(_netEventSource, 0.0);
        }
        _netX = _padBounds.size.width * 0.5;
        _netY = _padBounds.size.height * 0.5;
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _netQueue = dispatch_queue_create("com.rikkacode.padlink.padnet", attr);
    }
    return self;
}

- (void)dealloc {
    if (_netEventSource) { CFRelease(_netEventSource); _netEventSource = NULL; }
}

- (void)releaseAllNetInputOnNetQueue {
    CGPoint pt = CGPointMake(_netX, _netY);
    if (_netBtns & 0x01) {
        CGEventRef ev = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, pt, kCGMouseButtonLeft);
        if (ev) { CGEventPost(kCGHIDEventTap, ev); CFRelease(ev); }
    }
    if (_netBtns & 0x02) {
        CGEventRef ev = CGEventCreateMouseEvent(NULL, kCGEventRightMouseUp, pt, kCGMouseButtonRight);
        if (ev) { CGEventPost(kCGHIDEventTap, ev); CFRelease(ev); }
    }
    if (_netBtns & 0x04) {
        CGEventRef ev = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseUp, pt, kCGMouseButtonCenter);
        if (ev) { CGEventPost(kCGHIDEventTap, ev); CFRelease(ev); }
    }
    _netBtns = 0;
    for (int i = 0; i < _netDownCount; i++) {
        CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)_netDownKeys[i], false);
        if (ev) { CGEventSetFlags(ev, 0); CGEventPost(kCGHIDEventTap, ev); CFRelease(ev); }
    }
    _netDownCount = 0;
    if (_netFlags != 0) {
        _netFlags = 0;
        CGEventRef ev = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)kVK_Command, false);
        if (ev) { CGEventSetType(ev, kCGEventFlagsChanged); CGEventSetFlags(ev, 0); CGEventPost(kCGHIDEventTap, ev); CFRelease(ev); }
    }
}

- (void)handleNetMovePacket:(const PLNetMovePkt *)pkt {
    if (!pkt || !self.remoteControlActive) return;
    CGRect b = _padBounds;
    double dx = (double)pkt->dx100 / 100.0;
    double dy = (double)pkt->dy100 / 100.0;
    _netX = fmin(fmax(_netX + dx, b.origin.x), CGRectGetMaxX(b) - 1.0);
    _netY = fmin(fmax(_netY + dy, b.origin.y), CGRectGetMaxY(b) - 1.0);
    _netBtns = pkt->btns;
    CGPoint pt = CGPointMake(_netX, _netY);

    CGEventType evType = kCGEventMouseMoved;
    CGMouseButton cgBtn = kCGMouseButtonLeft;
    if (pkt->btns & 0x01) { evType = kCGEventLeftMouseDragged; cgBtn = kCGMouseButtonLeft; }
    else if (pkt->btns & 0x02) { evType = kCGEventRightMouseDragged; cgBtn = kCGMouseButtonRight; }
    else if (pkt->btns & 0x04) { evType = kCGEventOtherMouseDragged; cgBtn = kCGMouseButtonCenter; }

    if (pkt->dx100 != 0 || pkt->dy100 != 0) {
        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        CGEventRef ev = CGEventCreateMouseEvent(_netEventSource, evType, pt, cgBtn);
        if (ev) {
            CGEventSetIntegerValueField(ev, kCGMouseEventDeltaX, (int64_t)llround(dx));
            CGEventSetIntegerValueField(ev, kCGMouseEventDeltaY, (int64_t)llround(dy));
            CGEventSetFlags(ev, _netFlags);
            CGEventSetTimestamp(ev, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
            CGEventPost(kCGHIDEventTap, ev);
            CFRelease(ev);
        }
        double postMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
        _padMovesPosted++;
        _padPostTotalMs += postMs;
        if (postMs > _padPostMaxMs) _padPostMaxMs = postMs;
    }
    if (pkt->wy != 0 || pkt->wx != 0) {
        CGEventRef sw = CGEventCreateScrollWheelEvent(_netEventSource, kCGScrollEventUnitLine, 2, (int32_t)pkt->wy, (int32_t)pkt->wx);
        if (sw) {
            CGEventSetLocation(sw, pt);
            CGEventSetFlags(sw, _netFlags);
            CGEventSetTimestamp(sw, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
            CGEventPost(kCGHIDEventTap, sw);
            CFRelease(sw);
        }
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    _cachedPadLoc = pt;
    _lastNonPenMouseLoc = pt;
    _cachedLocTime = now;
    _lastNonPenMouseTime = now;
    _lastNetMoveTime = now;

    // Instant border report back to Mac on state change (throttled to 33Hz while holding border)
    int flags = 0;
    if (pt.x <= b.origin.x + 2.0) flags |= 1;
    if (pt.x >= CGRectGetMaxX(b) - 2.0) flags |= 2;
    if (pt.y <= b.origin.y + 2.0) flags |= 4;
    if ((flags != _lastSentBorderFlags || (flags != 0 && (now - _lastBorderSendTime) >= 0.03)) && _hasHostAddr) {
        _lastSentBorderFlags = flags;
        _lastBorderSendTime = now;
        double nx = fmin(fmax((pt.x - b.origin.x) / fmax(b.size.width, 1.0), 0.05), 0.95);
        double ny = fmin(fmax((pt.y - b.origin.y) / fmax(b.size.height, 1.0), 0.05), 0.95);
        [self sendReply:[NSString stringWithFormat:@"PADLINK_BORDERS %d %.4f %.4f", flags, nx, ny] to:_hostAddr];
    }
}

- (void)handleNetBtnPacket:(const PLNetBtnPkt *)pkt {
    if (!pkt || !self.remoteControlActive) return;
    _netBtns = pkt->allBtns;
    _netFlags = (CGEventFlags)(pkt->cgFlags & kPLSafeModMask);
    CGPoint pt = CGPointMake(_netX, _netY);
    CGEventType evType = kCGEventLeftMouseDown;
    CGMouseButton cgBtn = kCGMouseButtonLeft;
    if (pkt->btn == 0) {
        evType = pkt->down ? kCGEventLeftMouseDown : kCGEventLeftMouseUp;
        cgBtn = kCGMouseButtonLeft;
    } else if (pkt->btn == 1) {
        evType = pkt->down ? kCGEventRightMouseDown : kCGEventRightMouseUp;
        cgBtn = kCGMouseButtonRight;
    } else {
        evType = pkt->down ? kCGEventOtherMouseDown : kCGEventOtherMouseUp;
        cgBtn = kCGMouseButtonCenter;
    }
    CGEventRef ev = CGEventCreateMouseEvent(_netEventSource, evType, pt, cgBtn);
    if (ev) {
        CGEventSetIntegerValueField(ev, kCGMouseEventClickState, pkt->clickCount);
        CGEventSetFlags(ev, _netFlags);
        CGEventSetTimestamp(ev, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

- (void)handleNetKeyPacket:(const PLNetKeyPkt *)pkt {
    if (!pkt) return;
    if (pkt->kind == 5) {
        [self releaseAllNetInputOnNetQueue];
        return;
    }
    if (!self.remoteControlActive) return;
    if (pkt->kind == 4) {
        // Instant (<20ms) native TIS input-source toggle on Pad main thread (avoids 1.4s Ctrl+Space HUD stall!)
        CFAbsoluteTime tRecv = CFAbsoluteTimeGetCurrent();
        dispatch_async(dispatch_get_main_queue(), ^{
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
            NSString *beforeID = hostCurrentInputSourceID();
            NSDictionary *filter = @{
                (__bridge id)kTISPropertyInputSourceCategory: (__bridge id)kTISCategoryKeyboardInputSource,
                (__bridge id)kTISPropertyInputSourceIsSelectCapable: @YES,
                (__bridge id)kTISPropertyInputSourceIsEnabled: @YES
            };
            CFArrayRef list = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, false);
            if (list) {
                CFIndex n = CFArrayGetCount(list);
                if (n >= 2) {
                    CFIndex curIdx = -1;
                    for (CFIndex i = 0; i < n; i++) {
                        TISInputSourceRef s = (TISInputSourceRef)CFArrayGetValueAtIndex(list, i);
                        CFStringRef sid = TISGetInputSourceProperty(s, kTISPropertyInputSourceID);
                        if (sid && [(__bridge NSString *)sid isEqualToString:beforeID]) { curIdx = i; break; }
                    }
                    TISInputSourceRef nextSrc = (TISInputSourceRef)CFArrayGetValueAtIndex(list, (curIdx >= 0) ? ((curIdx + 1) % n) : 0);
                    CFStringRef nextSid = TISGetInputSourceProperty(nextSrc, kTISPropertyInputSourceID);
                    NSString *nextID = nextSid ? [(__bridge NSString *)nextSid copy] : @"?";
                    OSStatus st = TISSelectInputSource(nextSrc);
                    CFAbsoluteTime t1 = CFAbsoluteTimeGetCurrent();
                    shareLog(@"Pad IME switched (instant TIS, rc=%d, wait=%.1fms, switch=%.1fms): %@ -> %@",
                             (int)st, (t0 - tRecv) * 1000.0, (t1 - t0) * 1000.0, beforeID, nextID);
                }
                CFRelease(list);
            }
        });
        return;
    }
    _netFlags = (CGEventFlags)(pkt->cgFlags & kPLSafeModMask);
    if (pkt->kind == 3) {
        CGEventRef ev = CGEventCreateKeyboardEvent(_netEventSource, (CGKeyCode)pkt->keycode, true);
        if (ev) {
            CGEventSetType(ev, kCGEventFlagsChanged);
            CGEventSetFlags(ev, _netFlags);
            CGEventSetTimestamp(ev, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
            CGEventPost(kCGHIDEventTap, ev);
            CFRelease(ev);
        }
        return;
    }
    BOOL isDown = (pkt->kind == 1);
    if (isDown) {
        BOOL found = NO;
        for (int i = 0; i < _netDownCount; i++) if (_netDownKeys[i] == pkt->keycode) { found = YES; break; }
        if (!found && _netDownCount < 16) _netDownKeys[_netDownCount++] = pkt->keycode;
    } else {
        for (int i = 0; i < _netDownCount; i++) {
            if (_netDownKeys[i] == pkt->keycode) {
                for (int j = i; j < _netDownCount - 1; j++) _netDownKeys[j] = _netDownKeys[j + 1];
                _netDownCount--;
                break;
            }
        }
    }
    CGEventRef ev = CGEventCreateKeyboardEvent(_netEventSource, (CGKeyCode)pkt->keycode, isDown);
    if (ev) {
        CGEventSetFlags(ev, _netFlags);
        if (pkt->isRepeat) CGEventSetIntegerValueField(ev, kCGKeyboardEventAutorepeat, 1);
        CGEventSetTimestamp(ev, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
        CGEventPost(kCGHIDEventTap, ev);
        CFRelease(ev);
    }
}

- (void)replayRawGestureBytes:(const uint8_t *)bytes length:(size_t)len {
    if (!bytes || len == 0 || !self.remoteControlActive) return;
    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, bytes, (CFIndex)len, kCFAllocatorNull);
    if (!data) return;
    CGEventRef ev = CGEventCreateFromData(kCFAllocatorDefault, data);
    CFRelease(data);
    if (!ev) return;

    // In wired USB-NCM direct mode, (_netX, _netY) is already exact — skip 80Hz synchronous CGEventCreate(NULL) WindowServer RPCs!
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_lastNetMoveTime > 0 && (now - _lastNetMoveTime) < 30.0) {
        _cachedPadLoc = CGPointMake(_netX, _netY);
        _cachedLocTime = now;
    } else {
        BOOL forceRefresh = NO;
        CGEventType t = CGEventGetType(ev);
        if (t == kCGEventScrollWheel) {
            int64_t ph = CGEventGetIntegerValueField(ev, kCGScrollWheelEventScrollPhase);
            if (ph == 1 || ph == 128) forceRefresh = YES;
        } else if ((int)t == 19 || (int)t == 29) {
            int64_t ph = CGEventGetIntegerValueField(ev, (CGEventField)132);
            if (ph == 1) forceRefresh = YES;
        }
        if (forceRefresh || (now - _cachedLocTime) > 0.012) {
            if ((now - _lastPenEventTime) < 0.85 || _lastNonPenMouseTime <= _lastPenEventTime) {
                _cachedPadLoc = _lastNonPenMouseLoc;
                _cachedLocTime = now;
            } else {
                CGEventRef tmp = CGEventCreate(NULL);
                if (tmp) {
                    _cachedPadLoc = CGEventGetLocation(tmp);
                    _lastNonPenMouseLoc = _cachedPadLoc;
                    CFRelease(tmp);
                    _cachedLocTime = now;
                }
            }
        }
    }

    CGEventType evT = CGEventGetType(ev);
    int64_t hidT = ((int)evT == 29 || (int)evT == 30) ? CGEventGetIntegerValueField(ev, (CGEventField)110) : -1;
    CGEventTapLocation tapLoc = ((int)evT == 30 || ((int)evT == 29 && hidT == 23)) ? kCGSessionEventTap : kCGHIDEventTap;
    CGEventSetLocation(ev, _cachedPadLoc);
    CGEventSetTimestamp(ev, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    CGEventPost(tapLoc, ev);
    CFRelease(ev);
    _padGestsPosted++;
}

- (void)startListening {
    if (_udpSock >= 0) return;
    enableBackgroundCursorHiding();
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
    fcntl(s, F_SETFL, O_NONBLOCK);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(kPadLinkUDPPort);
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(s);
        return;
    }
    _udpSock = s;

    // Dedicated high-priority netQueue so raw gestures & smooth scroll replay with zero main-thread lag!
    dispatch_source_t rs = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)s, 0, self.netQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(rs, ^{
        PadUSBShareClient *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_udpSock < 0) return;
        BOOL hasCoalMove = NO;
        PLNetMovePkt coalMove;
        memset(&coalMove, 0, sizeof(coalMove));
        for (;;) {
            uint8_t buf[65500];
            struct sockaddr_in from;
            socklen_t fromLen = sizeof(from);
            ssize_t n = recvfrom(strongSelf->_udpSock, buf, sizeof(buf) - 1, 0, (struct sockaddr *)&from, &fromLen);
            if (n <= 0) break;
            if (n == (ssize_t)sizeof(PLNetMovePkt) && memcmp(buf, "PLMV", 4) == 0) {
                PLNetMovePkt pkt;
                memcpy(&pkt, buf, sizeof(pkt));
                if (hasCoalMove && coalMove.btns == pkt.btns) {
                    coalMove.dx100 += pkt.dx100;
                    coalMove.dy100 += pkt.dy100;
                    int swy = (int)coalMove.wy + (int)pkt.wy;
                    int swx = (int)coalMove.wx + (int)pkt.wx;
                    coalMove.wy = (int8_t)(swy > 127 ? 127 : (swy < -127 ? -127 : swy));
                    coalMove.wx = (int8_t)(swx > 127 ? 127 : (swx < -127 ? -127 : swx));
                    strongSelf->_padMovesCoalesced++;
                } else {
                    if (hasCoalMove) [strongSelf handleNetMovePacket:&coalMove];
                    coalMove = pkt;
                    hasCoalMove = YES;
                }
                continue;
            }
            if (hasCoalMove) {
                [strongSelf handleNetMovePacket:&coalMove];
                hasCoalMove = NO;
            }
            if (n > 4 && memcmp(buf, "PLGE", 4) == 0) {
                [strongSelf replayRawGestureBytes:(buf + 4) length:(size_t)(n - 4)];
                continue;
            }
            if (n == (ssize_t)sizeof(PLNetBtnPkt) && memcmp(buf, "PLMB", 4) == 0) {
                PLNetBtnPkt pkt;
                memcpy(&pkt, buf, sizeof(pkt));
                [strongSelf handleNetBtnPacket:&pkt];
                continue;
            }
            if (n == (ssize_t)sizeof(PLNetKeyPkt) && memcmp(buf, "PLKB", 4) == 0) {
                PLNetKeyPkt pkt;
                memcpy(&pkt, buf, sizeof(pkt));
                [strongSelf handleNetKeyPacket:&pkt];
                continue;
            }
            buf[n] = '\0';
            NSString *msg = [[NSString alloc] initWithBytes:buf length:(NSUInteger)n encoding:NSUTF8StringEncoding];
            if (msg) {
                struct sockaddr_in fromCopy = from;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [strongSelf handlePacket:msg from:fromCopy];
                });
            }
        }
        if (hasCoalMove) {
            [strongSelf handleNetMovePacket:&coalMove];
        }
    });
    self.udpReadSource = rs;
    dispatch_resume(rs);
    shareLog(@"Pad companion UDP listener active on port %u (wired USB 120Hz mouse + native PLGE gestures)", kPadLinkUDPPort);
}

- (void)hidePadCursor {
    if (_padCursorHidden) return;
    enableBackgroundCursorHiding();
    CGDisplayHideCursor(CGMainDisplayID());
    _padCursorHidden = YES;
}

- (void)ensurePadCursorVisible {
    if (!_padCursorHidden) return;
    CGDisplayShowCursor(CGMainDisplayID());
    _padCursorHidden = NO;
}

- (void)handleLocalPadPointerEvent:(NSEvent *)event {
    if (!event) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSEventType et = event.type;
    BOOL isPen = (et == NSEventTypeTabletProximity ||
                  event.subtype == NSEventSubtypeTabletPoint ||
                  event.subtype == NSEventSubtypeTabletProximity);
    if (isPen) {
        _lastPenEventTime = now;
        [self ensurePadCursorVisible];
        if (self.remoteControlActive && _hasHostAddr && _lastSentBorderFlags != 0) {
            _lastSentBorderFlags = 0;
            [self sendReply:@"PADLINK_BORDERS 0 0.5000 0.5000" to:_hostAddr];
        }
        return;
    }
    _lastNonPenMouseTime = now;
    CGEventRef tmp = CGEventCreate(NULL);
    if (tmp) {
        _lastNonPenMouseLoc = CGEventGetLocation(tmp);
        CFRelease(tmp);
    }
    if (!self.remoteControlActive && _padCursorHidden && (now - _lastLeaveTime) > 0.45) {
        [self ensurePadCursorVisible];
    }
}

- (void)handleLocalPadStylusDown {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    _lastPenEventTime = now;
    [self ensurePadCursorVisible];
    if (!self.remoteControlActive) return;

    // Stylus touched down on Pad while Mac was holding remote control -> cleanly yield control back to Mac!
    _lastLeaveTime = now;
    [self.borderWatchTimer invalidate];
    self.borderWatchTimer = nil;
    _lastSentBorderFlags = 0;
    self.remoteControlActive = NO;
    if (_hasSavedAccel) {
        padSetLinearMouseAcceleration(NO, NULL, _savedMouseAccel);
        _hasSavedAccel = NO;
    }
    [self.delegate usbShareClientRemoteControlChanged:NO];
    if (_hasHostAddr) {
        [self sendReply:@"PADLINK_BORDERS 0 0.5000 0.5000" to:_hostAddr];
        [self sendReply:@"PADLINK_PEN_YIELD" to:_hostAddr];
        shareLog(@"Stylus active on Pad -> yielded remote mouse control back to Mac");
    }
}

- (void)stopListening {
    [self.borderWatchTimer invalidate]; self.borderWatchTimer = nil;
    [self ensurePadCursorVisible];
    if (_hasSavedAccel) {
        padSetLinearMouseAcceleration(NO, NULL, _savedMouseAccel);
        _hasSavedAccel = NO;
    }
    if (self.udpReadSource) { dispatch_source_cancel(self.udpReadSource); self.udpReadSource = nil; }
    if (_udpSock >= 0) { close(_udpSock); _udpSock = -1; }
}

- (void)sendReply:(NSString *)text to:(struct sockaddr_in)dst {
    if (_udpSock < 0 || text.length == 0) return;
    NSData *d = [text dataUsingEncoding:NSUTF8StringEncoding];
    unsigned int ifIdx = isLinkLocalAddr(dst.sin_addr.s_addr) ? (_hostLinkLocalIfIdx ?: findLinkLocalInterfaceIndex()) : 0;
    sendUDPPinned(_udpSock, d.bytes, d.length, &dst, ifIdx);
}

- (void)requestHostToggleSharing {
    if (_udpSock < 0 || !_hasHostAddr) return;
    [self sendReply:@"PADLINK_REQ_TOGGLE" to:_hostAddr];
}

- (void)warpPadCursorToEdge:(NSString *)edge norm:(double)norm reason:(NSString *)reason {
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    if (b.size.width >= 100) _padBounds = b;
    norm = fmin(fmax(norm, 0.05), 0.95);
    CGPoint before = CGPointZero;
    CGEventRef ev0 = CGEventCreate(NULL);
    if (ev0) { before = CGEventGetLocation(ev0); CFRelease(ev0); }

    CGPoint pt = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
    if ([edge isEqualToString:@"left"]) pt = CGPointMake(b.origin.x + 28.0, b.origin.y + norm * b.size.height);
    else if ([edge isEqualToString:@"right"]) pt = CGPointMake(CGRectGetMaxX(b) - 28.0, b.origin.y + norm * b.size.height);
    else if ([edge isEqualToString:@"top"]) pt = CGPointMake(b.origin.x + norm * b.size.width, b.origin.y + 28.0);

    // Explicitly disassociate -> warp -> post absolute HID move -> reassociate so IOHIDSystem drops any prior stylus location!
    CGAssociateMouseAndMouseCursorPosition(false);
    CGDisplayMoveCursorToPoint(CGMainDisplayID(), pt);
    CGWarpMouseCursorPosition(pt);
    CGAssociateMouseAndMouseCursorPosition(true);
    CGEventRef moveEv = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
    if (moveEv) {
        CGEventPost(kCGHIDEventTap, moveEv);
        CFRelease(moveEv);
    }

    _lastNonPenMouseLoc = pt;
    _cachedPadLoc = pt;
    _netX = pt.x;
    _netY = pt.y;
    _lastNonPenMouseTime = CFAbsoluteTimeGetCurrent();
    [self ensurePadCursorVisible];

    CGPoint after = pt;
    CGEventRef ev1 = CGEventCreate(NULL);
    if (ev1) { after = CGEventGetLocation(ev1); CFRelease(ev1); }
    shareLog(@"Pad cursor warp (%@ edge=%@ norm=%.2f): (%.0f,%.0f) -> target(%.0f,%.0f) actual(%.0f,%.0f)",
             reason, edge, norm, before.x, before.y, pt.x, pt.y, after.x, after.y);
}

- (void)handlePacket:(NSString *)msg from:(struct sockaddr_in)from {
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    if (isLinkLocalAddr(from.sin_addr.s_addr) && _hostLinkLocalIfIdx == 0) {
        _hostLinkLocalIfIdx = findLinkLocalInterfaceIndex();
    }
    if ([msg hasPrefix:@"PADLINK_CLIP\n"]) {
        NSString *clip = [msg substringFromIndex:@"PADLINK_CLIP\n".length];
        if (clip.length > 0) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setString:clip forType:NSPasteboardTypeString];
        }
        return;
    }
    if ([msg hasPrefix:@"PADLINK_PING"]) {
        _hostAddr = from;
        _hasHostAddr = YES;
        if (!self.hostPeerReachable) {
            self.hostPeerReachable = YES;
            [self.delegate usbShareClientRemoteControlChanged:self.remoteControlActive];
        }
        [self sendReply:[NSString stringWithFormat:@"PADLINK_PONG %.0f %.0f", b.size.width, b.size.height] to:from];
    } else if ([msg hasPrefix:@"PADLINK_LIN_REQ"]) {
        _hostAddr = from;
        _hasHostAddr = YES;
        NSArray<NSString *> *parts = [msg componentsSeparatedByString:@" "];
        NSString *genStr = (parts.count >= 2) ? parts[1] : @"0";
        NSString *edge = (parts.count >= 3) ? parts[2] : @"left";
        double norm = (parts.count >= 4) ? [parts[3] doubleValue] : 0.5;
        BOOL linOk = YES;
        if (!_hasSavedAccel) {
            linOk = padSetLinearMouseAcceleration(YES, &_savedMouseAccel, 0.6875);
            if (linOk) _hasSavedAccel = YES;
        } else {
            linOk = padSetLinearMouseAcceleration(YES, NULL, 0.6875);
        }
        if (!self.remoteControlActive) {
            [self warpPadCursorToEdge:edge norm:norm reason:@"LIN_REQ"];
            _lastSentBorderFlags = -1;
            self.remoteControlActive = YES;
            [self.delegate usbShareClientRemoteControlChanged:YES];
            [self.borderWatchTimer invalidate];
            self.borderWatchTimer = [NSTimer scheduledTimerWithTimeInterval:0.025
                                                                     target:self
                                                                   selector:@selector(pollBorders)
                                                                   userInfo:nil
                                                                    repeats:YES];
        } else {
            [self ensurePadCursorVisible];
            _lastNonPenMouseTime = CFAbsoluteTimeGetCurrent();
        }
        [self sendReply:[NSString stringWithFormat:@"PADLINK_LIN %d %@", linOk ? 1 : 0, genStr] to:from];
    } else if ([msg hasPrefix:@"PADLINK_ENTER "]) {
        _hostAddr = from;
        _hasHostAddr = YES;
        NSRange nl = [msg rangeOfString:@"\n"];
        NSString *header = (nl.location != NSNotFound) ? [msg substringToIndex:nl.location] : msg;
        NSString *clip = (nl.location != NSNotFound) ? [msg substringFromIndex:nl.location + 1] : @"";

        NSArray<NSString *> *parts = [header componentsSeparatedByString:@" "];
        NSString *edge = parts.count >= 2 ? parts[1] : @"left";
        double norm = parts.count >= 3 ? [parts[2] doubleValue] : 0.5;
        NSString *genStr = parts.count >= 4 ? parts[3] : @"0";
        norm = fmin(fmax(norm, 0.05), 0.95);

        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (self.remoteControlActive && (now - _lastEnterTime) < 0.25) {
            // Redundant duplicate packet within 250ms: re-ACK linear mode only without re-warping cursor!
            BOOL linOk = _hasSavedAccel ? YES : padSetLinearMouseAcceleration(YES, &_savedMouseAccel, 0.6875);
            if (linOk) _hasSavedAccel = YES;
            [self sendReply:[NSString stringWithFormat:@"PADLINK_LIN %d %@", linOk ? 1 : 0, genStr] to:from];
            return;
        }
        _lastEnterTime = now;

        // Disable Pad's secondary mouse acceleration AND warp cursor BEFORE sending PADLINK_LIN ACK so Mac's first USB delta starts at entry edge!
        BOOL linOk = YES;
        if (!_hasSavedAccel) {
            linOk = padSetLinearMouseAcceleration(YES, &_savedMouseAccel, 0.6875);
            if (linOk) _hasSavedAccel = YES;
        } else {
            linOk = padSetLinearMouseAcceleration(YES, NULL, 0.6875);
        }
        [self warpPadCursorToEdge:edge norm:norm reason:@"ENTER"];
        dispatch_async(self.netQueue, ^{
            self->_padMovesPosted = 0;
            self->_padMovesCoalesced = 0;
            self->_padGestsPosted = 0;
            self->_padPostTotalMs = 0;
            self->_padPostMaxMs = 0;
        });
        [self sendReply:[NSString stringWithFormat:@"PADLINK_LIN %d %@", linOk ? 1 : 0, genStr] to:from];

        if (clip.length > 0) {
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            [pb clearContents];
            [pb setString:clip forType:NSPasteboardTypeString];
        }

        _lastSentBorderFlags = -1;
        self.remoteControlActive = YES;
        [self.delegate usbShareClientRemoteControlChanged:YES];

        [self.borderWatchTimer invalidate];
        self.borderWatchTimer = [NSTimer scheduledTimerWithTimeInterval:0.025
                                                                 target:self
                                                               selector:@selector(pollBorders)
                                                               userInfo:nil
                                                                repeats:YES];
    } else if ([msg hasPrefix:@"PADLINK_LEAVE"]) {
        if (!self.remoteControlActive && !_hasSavedAccel) return;
        _lastLeaveTime = CFAbsoluteTimeGetCurrent();
        [self.borderWatchTimer invalidate];
        self.borderWatchTimer = nil;
        self.remoteControlActive = NO;
        dispatch_async(self.netQueue, ^{
            if (self->_padMovesPosted > 0 || self->_padGestsPosted > 0) {
                double avg = self->_padMovesPosted > 0 ? (self->_padPostTotalMs / (double)self->_padMovesPosted) : 0.0;
                shareLog(@"Pad session stats: moves=%llu coalesced=%llu gests=%llu postAvg=%.2fms postMax=%.2fms",
                         (unsigned long long)self->_padMovesPosted,
                         (unsigned long long)self->_padMovesCoalesced,
                         (unsigned long long)self->_padGestsPosted,
                         avg, self->_padPostMaxMs);
            }
            [self releaseAllNetInputOnNetQueue];
        });
        if (_hasSavedAccel) {
            padSetLinearMouseAcceleration(NO, NULL, _savedMouseAccel);
            _hasSavedAccel = NO;
        }
        // Keep Pad cursor visible if user was just using the stylus on Pad!
        if ((CFAbsoluteTimeGetCurrent() - _lastPenEventTime) > 1.5) {
            [self hidePadCursor];
        }
        [self.delegate usbShareClientRemoteControlChanged:NO];

        NSString *clip = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        if (clip.length > 0 && clip.length < 32000 && _hasHostAddr) {
            [self sendReply:[NSString stringWithFormat:@"PADLINK_CLIP\n%@", clip] to:_hostAddr];
        }
    }
}

- (void)pollBorders {
    if (!self.remoteControlActive || !_hasHostAddr) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // In direct USB-NCM UDP mouse mode, handleNetMovePacket already reports exact borders with 0ms lag!
    if ((now - _lastNetMoveTime) < 0.35) return;
    // Ignore global cursor position if the stylus recently moved/parked it (prevents false edge-region triggers!)
    if ((now - _lastPenEventTime) < 0.85 || _lastNonPenMouseTime <= _lastPenEventTime) {
        if (_lastSentBorderFlags != 0) {
            _lastSentBorderFlags = 0;
            [self sendReply:@"PADLINK_BORDERS 0 0.5000 0.5000" to:_hostAddr];
        }
        return;
    }
    CGEventRef ev = CGEventCreate(NULL);
    if (!ev) return;
    CGPoint pt = CGEventGetLocation(ev);
    CFRelease(ev);

    CGRect b = CGDisplayBounds(CGMainDisplayID());
    int flags = 0;
    if (pt.x <= b.origin.x + 2.0) flags |= 1;          // Left edge
    if (pt.x >= CGRectGetMaxX(b) - 2.0) flags |= 2;    // Right edge
    if (pt.y <= b.origin.y + 2.0) flags |= 4;          // Top edge

    // Only transmit UDP packet when border status changes OR while touching a border (zero idle Wi-Fi traffic!)
    if (flags != 0 || flags != _lastSentBorderFlags) {
        _lastSentBorderFlags = flags;
        double nx = fmin(fmax((pt.x - b.origin.x) / fmax(b.size.width, 1.0), 0.05), 0.95);
        double ny = fmin(fmax((pt.y - b.origin.y) / fmax(b.size.height, 1.0), 0.05), 0.95);
        [self sendReply:[NSString stringWithFormat:@"PADLINK_BORDERS %d %.4f %.4f", flags, nx, ny] to:_hostAddr];
    }
}

@end
