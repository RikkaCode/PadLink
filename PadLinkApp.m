#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hid/IOHIDUsageTables.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <sys/sysctl.h>
#import "PadTouchKeyboard.h"
#import "PadUSBShare.h"

typedef unsigned char (*UAVKIsEnabledFn)(void);
typedef void (*UAVKSetEnabledFn)(unsigned char);
typedef bool (*CGSIsSymbolicHotKeyEnabledFn)(int hotKey);
typedef int (*CGSSetSymbolicHotKeyEnabledFn)(int hotKey, bool isEnabled);

static void logLine(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logLine(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    fprintf(stderr, "[%s] %s\n", [[df stringFromDate:[NSDate date]] UTF8String], [msg UTF8String]);
    fflush(stderr);
}

static BOOL isRunningOnPadDevice(void) {
    // Detect whether PadLink is running on the tablet hardware vs a standard Mac host
    int val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname("machdep.piano_cpufreq_perf", &val, &sz, NULL, 0) == 0) {
        return YES;
    }
    sz = sizeof(val);
    if (sysctlbyname("kern.piano_cpu.mode", &val, &sz, NULL, 0) == 0) {
        return YES;
    }
    size_t strSz = 0;
    if (sysctlbyname("kern.piano_bootargs", NULL, &strSz, NULL, 0) == 0 && strSz > 0) {
        return YES;
    }
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("PianoTouchScreen"));
    if (svc != IO_OBJECT_NULL) {
        IOObjectRelease(svc);
        return YES;
    }
    return NO;
}

static void disableSystemAssistiveKeyboardIfNeeded(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/UniversalAccess.framework/UniversalAccess", RTLD_LAZY);
    if (!h) return;
    UAVKIsEnabledFn isOn = (UAVKIsEnabledFn)dlsym(h, "UAVirtualKeyboardIsEnabled");
    UAVKSetEnabledFn setOn = (UAVKSetEnabledFn)dlsym(h, "UAVirtualKeyboardSetEnabled");
    if (isOn && setOn && isOn() != 0) {
        setOn(0);
        logLine(@"Disabled stock macOS Assistive Control virtual keyboard");
    }
}

static void enableControlSpaceSymbolicHotKey(void) {
    void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
    if (!cg) return;
    CGSIsSymbolicHotKeyEnabledFn isEnabled = (CGSIsSymbolicHotKeyEnabledFn)dlsym(cg, "CGSIsSymbolicHotKeyEnabled");
    CGSSetSymbolicHotKeyEnabledFn setEnabled = (CGSSetSymbolicHotKeyEnabledFn)dlsym(cg, "CGSSetSymbolicHotKeyEnabled");
    if (isEnabled && setEnabled) {
        if (!isEnabled(60)) {
            int rc = setEnabled(60, true);
            logLine(@"Enabled SymbolicHotKey 60 (Ctrl+Space): rc=%d after=%d", rc, isEnabled(60));
        }
    }
}

static BOOL getIntProp(io_registry_entry_t entry, CFStringRef key, int *outVal) {
    CFTypeRef prop = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!prop) return NO;
    BOOL ok = NO;
    if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
        ok = CFNumberGetValue((CFNumberRef)prop, kCFNumberIntType, outVal);
    } else if (CFGetTypeID(prop) == CFBooleanGetTypeID()) {
        *outVal = CFBooleanGetValue((CFBooleanRef)prop) ? 1 : 0;
        ok = YES;
    }
    CFRelease(prop);
    return ok;
}

static NSString *getStringProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef prop = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (!prop) return nil;
    NSString *res = nil;
    if (CFGetTypeID(prop) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)prop copy];
    }
    CFRelease(prop);
    return res;
}

static BOOL isMagneticCoverAttached(void) {
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("PianoKeyboard"));
    if (!svc) return NO;
    int val = 0;
    BOOL ok = getIntProp(svc, CFSTR("piano-keyboard-attached"), &val);
    IOObjectRelease(svc);
    return ok && (val != 0);
}

static BOOL readPianoTouchCounts(uint64_t *downsOut, uint64_t *upsOut) {
    char buf[512];
    size_t sz = sizeof(buf) - 1;
    if (sysctlbyname("machdep.piano_touch_native", buf, &sz, NULL, 0) != 0 || sz == 0) {
        return NO;
    }
    buf[sz] = '\0';
    const char *dp = strstr(buf, "downs=");
    const char *up = strstr(buf, "ups=");
    if (!dp && !up) return NO;
    if (downsOut) *downsOut = dp ? strtoull(dp + 6, NULL, 10) : 0;
    if (upsOut) *upsOut = up ? strtoull(up + 4, NULL, 10) : 0;
    return YES;
}

static BOOL isTerminalAppPID(pid_t pid) {
    if (pid <= 0) return NO;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bid = app.bundleIdentifier;
    if (!bid) return NO;
    return [bid isEqualToString:@"com.apple.Terminal"] ||
           [bid isEqualToString:@"com.googlecode.iterm2"] ||
           [bid isEqualToString:@"dev.warp.Warp-Stable"] ||
           [bid isEqualToString:@"com.mitchellh.ghostty"] ||
           [bid isEqualToString:@"org.alacritty"] ||
           [bid isEqualToString:@"net.kovidgoyal.kitty"] ||
           [bid isEqualToString:@"com.github.wez.wezterm"];
}

static BOOL needsManualAccessibilityForBundleID(NSString *bid) {
    if (bid.length == 0) return NO;
    NSString *low = bid.lowercaseString;
    return [low containsString:@"chrome"] ||
           [low containsString:@"edge"] ||
           [low containsString:@"brave"] ||
           [low containsString:@"chromium"] ||
           [low containsString:@"electron"] ||
           [low containsString:@"arc"] ||
           [low containsString:@"vivaldi"] ||
           [low containsString:@"opera"] ||
           [low containsString:@"vscode"] ||
           [low containsString:@"cursor"] ||
           [low containsString:@"antigravity"] ||
           [low containsString:@"obsidian"] ||
           [low containsString:@"notion"] ||
           [low containsString:@"wechat"] ||
           [low containsString:@"xinweave"] ||
           [low containsString:@"tencent"] ||
           [low containsString:@"qq"] ||
           [low containsString:@"telegram"] ||
           [low containsString:@"discord"] ||
           [low containsString:@"slack"] ||
           [low containsString:@"feishu"] ||
           [low containsString:@"lark"] ||
           [low containsString:@"dingtalk"] ||
           [low containsString:@"clash"];
}

static BOOL isBuiltInTabletHID(io_registry_entry_t svc) {
    if (IOObjectConformsTo(svc, "PianoKeyboardMT") ||
        IOObjectConformsTo(svc, "PianoKeyboardHID") ||
        IOObjectConformsTo(svc, "PianoTouchScreen") ||
        IOObjectConformsTo(svc, "PianoButtonsHID")) {
        return YES;
    }
    int builtIn = 0;
    if (getIntProp(svc, CFSTR(kIOHIDBuiltInKey), &builtIn) && builtIn != 0) return YES;
    int vid = 0;
    if (getIntProp(svc, CFSTR(kIOHIDVendorIDKey), &vid) && (vid == 6900 || vid == 0x0022)) return YES;
    NSString *prod = getStringProp(svc, CFSTR(kIOHIDProductKey));
    if (prod && ([prod hasPrefix:@"Piano "] ||
                 [prod hasPrefix:@"PianoTouch"] ||
                 [prod containsString:@"Xiaomi Pad 8 Pro Keyboard"] ||
                 [prod containsString:@"Focus Pen"])) {
        return YES;
    }
    return NO;
}

static NSUInteger countExternalHIDDevices(BOOL ignoreMouse, NSString **sampleNameOut) {
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iter) != KERN_SUCCESS) {
        return 0;
    }
    NSUInteger count = 0;
    io_registry_entry_t svc;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        if (!isBuiltInTabletHID(svc)) {
            int page = 0, usage = 0;
            getIntProp(svc, CFSTR(kIOHIDPrimaryUsagePageKey), &page);
            getIntProp(svc, CFSTR(kIOHIDPrimaryUsageKey), &usage);
            BOOL isKbd = (page == kHIDPage_GenericDesktop && (usage == kHIDUsage_GD_Keyboard || usage == kHIDUsage_GD_Keypad));
            BOOL isMouse = (page == kHIDPage_GenericDesktop && (usage == kHIDUsage_GD_Mouse || usage == kHIDUsage_GD_Pointer));
            if (isKbd || (!ignoreMouse && isMouse)) {
                count++;
                if (sampleNameOut && !*sampleNameOut) {
                    *sampleNameOut = getStringProp(svc, CFSTR(kIOHIDProductKey)) ?: @"ExternalHID";
                }
            }
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return count;
}

static BOOL isIMEWindowOwner(NSString *owner) {
    if (!owner) return NO;
    return [owner isEqualToString:@"SCIM"] ||
           [owner isEqualToString:@"TCIM"] ||
           [owner isEqualToString:@"TYIM"] ||
           [owner containsString:@"SCIM"] ||
           [owner containsString:@"TCIM"] ||
           [owner containsString:@"Pinyin"] ||
           [owner containsString:@"拼音"] ||
           [owner containsString:@"输入法"] ||
           [owner containsString:@"JapaneseIM"] ||
           [owner isEqualToString:@"KoreanIM"] ||
           [owner isEqualToString:@"PressAndHold"];
}

static BOOL isIMECandidateWindowVisible(void) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return NO;
    BOOL visible = NO;
    NSArray *windows = (__bridge NSArray *)list;
    for (NSDictionary *w in windows) {
        NSString *owner = w[(id)kCGWindowOwnerName];
        if (!isIMEWindowOwner(owner)) continue;
        NSDictionary *boundsDict = w[(id)kCGWindowBounds];
        CGRect r = CGRectZero;
        if (boundsDict && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &r)) {
            if (r.size.width > 10 && r.size.height > 10) {
                visible = YES;
                break;
            }
        }
    }
    CFRelease(list);
    return visible;
}

static BOOL isPointInsideIMECandidateWindow(CGPoint cgPoint) {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return NO;
    BOOL inside = NO;
    NSArray *windows = (__bridge NSArray *)list;
    for (NSDictionary *w in windows) {
        NSString *owner = w[(id)kCGWindowOwnerName];
        if (!isIMEWindowOwner(owner)) continue;
        NSDictionary *boundsDict = w[(id)kCGWindowBounds];
        CGRect r = CGRectZero;
        if (boundsDict && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &r)) {
            if (r.size.width > 10 && r.size.height > 10 && CGRectContainsPoint(CGRectInset(r, -8, -8), cgPoint)) {
                inside = YES;
                break;
            }
        }
    }
    CFRelease(list);
    return inside;
}

static BOOL isIgnoredKeyboardPID(pid_t pid) {
    if (pid <= 0) return NO;
    if (pid == getpid()) return YES;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bid = app.bundleIdentifier;
    if (!bid) return NO;
    return [bid isEqualToString:@"com.apple.AssistiveControl"] ||
           [bid isEqualToString:@"com.apple.inputmethod.AssistiveControl"] ||
           [bid isEqualToString:@"com.apple.KeyboardViewer"] ||
           [bid isEqualToString:@"org.piano.PianoTouchKeyboard"] ||
           [bid isEqualToString:@"org.piano.inputmethod.touchkeyboard"];
}

static NSString *copyAXStringAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef ref = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &ref) != kAXErrorSuccess || !ref) return nil;
    NSString *res = nil;
    if (CFGetTypeID(ref) == CFStringGetTypeID()) {
        res = [(__bridge NSString *)ref copy];
    }
    CFRelease(ref);
    return res;
}

static BOOL hasAXAttribute(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef ref = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &ref) == kAXErrorSuccess && ref) {
        CFRelease(ref);
        return YES;
    }
    return NO;
}

static BOOL hasActiveIMEComposition(AXUIElementRef el) {
    if (!el) return NO;
    CFTypeRef rangeRef = NULL;
    if (AXUIElementCopyAttributeValue(el, CFSTR("AXMarkedTextRange"), &rangeRef) == kAXErrorSuccess && rangeRef) {
        BOOL active = NO;
        if (CFGetTypeID(rangeRef) == AXValueGetTypeID() &&
            AXValueGetType((AXValueRef)rangeRef) == kAXValueCFRangeType) {
            CFRange r = {0, 0};
            if (AXValueGetValue((AXValueRef)rangeRef, kAXValueCFRangeType, &r) && r.length > 0) active = YES;
        }
        CFRelease(rangeRef);
        return active;
    }
    return NO;
}

static NSInteger getAXSelectedLength(AXUIElementRef el) {
    if (!el) return 0;
    CFTypeRef rangeRef = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute, &rangeRef) == kAXErrorSuccess && rangeRef) {
        NSInteger len = 0;
        if (CFGetTypeID(rangeRef) == AXValueGetTypeID() &&
            AXValueGetType((AXValueRef)rangeRef) == kAXValueCFRangeType) {
            CFRange r = {0, 0};
            if (AXValueGetValue((AXValueRef)rangeRef, kAXValueCFRangeType, &r) && r.length > 0) len = (NSInteger)r.length;
        }
        CFRelease(rangeRef);
        return len;
    }
    return 0;
}

static NSInteger getAXTextLength(AXUIElementRef el) {
    if (!el) return -1;
    CFTypeRef numRef = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute, &numRef) == kAXErrorSuccess && numRef) {
        NSInteger len = -1;
        if (CFGetTypeID(numRef) == CFNumberGetTypeID()) {
            long long v = 0;
            if (CFNumberGetValue((CFNumberRef)numRef, kCFNumberLongLongType, &v)) len = (NSInteger)v;
        }
        CFRelease(numRef);
        if (len >= 0) return len;
    }
    NSString *val = copyAXStringAttr(el, kAXValueAttribute);
    if (val) return (NSInteger)val.length;
    return -1;
}

static BOOL isSingleLineRole(NSString *role, NSString *subrole) {
    if ([subrole isEqualToString:(__bridge NSString *)kAXSecureTextFieldSubrole] ||
        [subrole isEqualToString:(__bridge NSString *)kAXSearchFieldSubrole]) {
        return YES;
    }
    return [role isEqualToString:(__bridge NSString *)kAXTextFieldRole] ||
           [role isEqualToString:(__bridge NSString *)kAXComboBoxRole] ||
           [role isEqualToString:@"AXSearchField"];
}

static BOOL isEditableAXElementCore(AXUIElementRef el, BOOL *outSingleLine) {
    if (outSingleLine) *outSingleLine = NO;
    if (!el) return NO;

    pid_t pid = 0;
    if (AXUIElementGetPid(el, &pid) == kAXErrorSuccess && isIgnoredKeyboardPID(pid)) return NO;

    NSString *role = copyAXStringAttr(el, kAXRoleAttribute);
    NSString *subrole = copyAXStringAttr(el, kAXSubroleAttribute);

    CFTypeRef enabledRef = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXEnabledAttribute, &enabledRef) == kAXErrorSuccess && enabledRef) {
        BOOL enabled = YES;
        if (CFGetTypeID(enabledRef) == CFBooleanGetTypeID()) enabled = CFBooleanGetValue((CFBooleanRef)enabledRef);
        CFRelease(enabledRef);
        if (!enabled) return NO;
    }

    Boolean valueSettable = false;
    AXUIElementIsAttributeSettable(el, kAXValueAttribute, &valueSettable);
    Boolean rangeSettable = false;
    AXUIElementIsAttributeSettable(el, kAXSelectedTextRangeAttribute, &rangeSettable);

    BOOL singleLine = isSingleLineRole(role, subrole);
    if (outSingleLine) *outSingleLine = singleLine;

    CFTypeRef editableRef = NULL;
    if (AXUIElementCopyAttributeValue(el, CFSTR("AXEditable"), &editableRef) == kAXErrorSuccess && editableRef) {
        BOOL editable = NO;
        if (CFGetTypeID(editableRef) == CFBooleanGetTypeID()) editable = CFBooleanGetValue((CFBooleanRef)editableRef);
        else if (CFGetTypeID(editableRef) == CFNumberGetTypeID()) {
            int v = 0;
            if (CFNumberGetValue((CFNumberRef)editableRef, kCFNumberIntType, &v)) editable = (v != 0);
        }
        CFRelease(editableRef);
        return editable;
    }

    if ([subrole isEqualToString:(__bridge NSString *)kAXSecureTextFieldSubrole] ||
        [subrole isEqualToString:(__bridge NSString *)kAXSearchFieldSubrole] ||
        [subrole isEqualToString:@"AXContentEditable"] ||
        [subrole isEqualToString:@"AXTextField"] ||
        [role isEqualToString:@"AXSearchField"] ||
        [role isEqualToString:@"AXDateField"]) {
        return YES;
    }

    if (singleLine) {
        // AXEnabled and explicit AXEditable==NO were already checked above; any enabled focused/hit AXTextField/AXComboBox/AXSearchField is an input box!
        return YES;
    }

    if ([role isEqualToString:(__bridge NSString *)kAXTextAreaRole]) {
        if (valueSettable || rangeSettable) return YES;
        if (hasAXAttribute(el, kAXInsertionPointLineNumberAttribute) ||
            hasAXAttribute(el, kAXPlaceholderValueAttribute) ||
            hasAXAttribute(el, kAXSelectedTextAttribute) ||
            isTerminalAppPID(pid)) {
            return YES;
        }
        return NO;
    }

    if (isTerminalAppPID(pid) &&
        ([role isEqualToString:(__bridge NSString *)kAXGroupRole] ||
         [role isEqualToString:(__bridge NSString *)kAXScrollAreaRole])) {
        if (outSingleLine) *outSingleLine = NO;
        return YES;
    }

    NSString *roleDesc = copyAXStringAttr(el, kAXRoleDescriptionAttribute);
    if (roleDesc.length > 0) {
        NSString *rd = roleDesc.lowercaseString;
        if ([rd containsString:@"text field"] ||
            [rd containsString:@"text entry"] ||
            [rd containsString:@"search text"] ||
            [rd containsString:@"edit text"] ||
            [rd containsString:@"combo box"] ||
            [rd containsString:@"文本"] ||
            [rd containsString:@"搜索栏"] ||
            [rd containsString:@"搜索框"] ||
            [rd containsString:@"输入框"]) {
            return YES;
        }
    }

    if (valueSettable && role &&
        ![role isEqualToString:@"AXWebArea"] &&
        ![role isEqualToString:(__bridge NSString *)kAXWindowRole] &&
        ![role isEqualToString:(__bridge NSString *)kAXScrollBarRole] &&
        ![role isEqualToString:(__bridge NSString *)kAXSliderRole] &&
        ![role isEqualToString:(__bridge NSString *)kAXCheckBoxRole] &&
        ![role isEqualToString:(__bridge NSString *)kAXRadioButtonRole] &&
        ![role isEqualToString:(__bridge NSString *)kAXPopUpButtonRole] &&
        ![role isEqualToString:(__bridge NSString *)kAXButtonRole]) {
        return YES;
    }
    return NO;
}

static BOOL isEditableAXElement(AXUIElementRef el, BOOL *outSingleLine, int maxParentHops) {
    if (isEditableAXElementCore(el, outSingleLine)) return YES;
    if (!el || maxParentHops <= 0) return NO;

    AXUIElementRef cur = el;
    CFRetain(cur);
    BOOL found = NO;
    for (int hop = 0; hop < maxParentHops; hop++) {
        NSString *role = copyAXStringAttr(cur, kAXRoleAttribute);
        if ([role isEqualToString:@"AXWebArea"] ||
            [role isEqualToString:(__bridge NSString *)kAXWindowRole] ||
            [role isEqualToString:(__bridge NSString *)kAXScrollAreaRole] ||
            [role isEqualToString:(__bridge NSString *)kAXApplicationRole]) {
            break;
        }
        CFTypeRef parentRef = NULL;
        if (AXUIElementCopyAttributeValue(cur, kAXParentAttribute, &parentRef) != kAXErrorSuccess ||
            !parentRef || CFGetTypeID(parentRef) != AXUIElementGetTypeID()) {
            if (parentRef) CFRelease(parentRef);
            break;
        }
        CFRelease(cur);
        cur = (AXUIElementRef)parentRef;
        if (isEditableAXElementCore(cur, outSingleLine)) {
            found = YES;
            break;
        }
    }
    CFRelease(cur);
    return found;
}

static AXUIElementRef copyFocusedElement(AXError *outErr) {
    AXUIElementRef sysWide = AXUIElementCreateSystemWide();
    CFTypeRef focusedRef = NULL;
    AXError err = AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute, &focusedRef);
    if (err == kAXErrorSuccess && focusedRef && CFGetTypeID(focusedRef) == AXUIElementGetTypeID()) {
        CFRelease(sysWide);
        if (outErr) *outErr = kAXErrorSuccess;
        return (AXUIElementRef)focusedRef;
    }
    if (focusedRef) CFRelease(focusedRef);

    CFTypeRef appRef = NULL;
    AXError appErr = AXUIElementCopyAttributeValue(sysWide, kAXFocusedApplicationAttribute, &appRef);
    CFRelease(sysWide);
    if (appErr == kAXErrorSuccess && appRef && CFGetTypeID(appRef) == AXUIElementGetTypeID()) {
        CFTypeRef subRef = NULL;
        AXError subErr = AXUIElementCopyAttributeValue((AXUIElementRef)appRef, kAXFocusedUIElementAttribute, &subRef);
        CFRelease(appRef);
        if (subErr == kAXErrorSuccess && subRef && CFGetTypeID(subRef) == AXUIElementGetTypeID()) {
            if (outErr) *outErr = kAXErrorSuccess;
            return (AXUIElementRef)subRef;
        }
        if (subRef) CFRelease(subRef);
        if (outErr) *outErr = subErr;
        return NULL;
    }
    if (appRef) CFRelease(appRef);

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (front && !isIgnoredKeyboardPID(front.processIdentifier)) {
        AXUIElementRef fApp = AXUIElementCreateApplication(front.processIdentifier);
        if (fApp) {
            CFTypeRef subRef = NULL;
            AXError subErr = AXUIElementCopyAttributeValue(fApp, kAXFocusedUIElementAttribute, &subRef);
            if (subErr == kAXErrorSuccess && subRef && CFGetTypeID(subRef) == AXUIElementGetTypeID()) {
                CFRelease(fApp);
                if (outErr) *outErr = kAXErrorSuccess;
                return (AXUIElementRef)subRef;
            }
            if (subRef) CFRelease(subRef);

            // Fallback: query focused UI element on the frontmost app's focused window
            CFTypeRef winRef = NULL;
            if (AXUIElementCopyAttributeValue(fApp, kAXFocusedWindowAttribute, &winRef) == kAXErrorSuccess &&
                winRef && CFGetTypeID(winRef) == AXUIElementGetTypeID()) {
                CFTypeRef wSubRef = NULL;
                AXError wSubErr = AXUIElementCopyAttributeValue((AXUIElementRef)winRef, kAXFocusedUIElementAttribute, &wSubRef);
                CFRelease(winRef);
                if (wSubErr == kAXErrorSuccess && wSubRef && CFGetTypeID(wSubRef) == AXUIElementGetTypeID()) {
                    CFRelease(fApp);
                    if (outErr) *outErr = kAXErrorSuccess;
                    return (AXUIElementRef)wSubRef;
                }
                if (wSubRef) CFRelease(wSubRef);
            } else if (winRef) {
                CFRelease(winRef);
            }

            CFRelease(fApp);
            if (outErr) *outErr = subErr;
            return NULL;
        }
    }
    if (outErr) *outErr = err;
    return NULL;
}

static NSString *currentInputSourceID(void) {
    TISInputSourceRef src = TISCopyCurrentKeyboardInputSource();
    if (!src) return @"";
    CFStringRef sid = TISGetInputSourceProperty(src, kTISPropertyInputSourceID);
    NSString *res = sid ? [(__bridge NSString *)sid copy] : @"";
    CFRelease(src);
    return res;
}

static BOOL isChineseInputSourceID(NSString *sid) {
    if (!sid) return NO;
    return [sid containsString:@"SCIM"] || [sid containsString:@"TCIM"] ||
           [sid containsString:@"Chinese"] || [sid containsString:@"Pinyin"] ||
           [sid containsString:@"Wubi"] || [sid containsString:@"Shuangpin"] ||
           [sid containsString:@"wetype"] || [sid containsString:@"sogou"] ||
           [sid containsString:@"rime"];
}

#pragma mark - Unified PadLinkAppController (Auto-Adapts to Mac Host vs Pad Client)

@interface PadLinkAppController : NSObject <NSApplicationDelegate, PadTouchKeyboardDelegate, PadUSBShareHostDelegate, PadUSBShareClientDelegate>
@property (nonatomic, assign) BOOL padMode;
@property (nonatomic, strong) NSStatusItem *statusItem;

// Mac Host mode objects
@property (nonatomic, strong) PadUSBShareHost *usbHost;
@property (nonatomic, strong) NSWindow *hostWindow;
@property (nonatomic, strong) NSTextField *winStatusLabel;
@property (nonatomic, strong) NSButton *winToggleShareBtn;
@property (nonatomic, strong) NSButton *winJumpBtn;
@property (nonatomic, strong) NSSegmentedControl *winEdgeSeg;
@property (nonatomic, strong) NSSegmentedControl *winSpeedSeg;
@property (nonatomic, strong) NSButton *winClipCheck;
@property (nonatomic, strong) NSButton *winAXBtn;
@property (nonatomic, strong) NSButton *winListenBtn;
@property (nonatomic, strong) NSTextField *winErrLabel;
@property (nonatomic, strong) NSTimer *hostAXPollTimer;
@property (nonatomic, strong) NSMenuItem *hostStatusItem;
@property (nonatomic, strong) NSMenuItem *hostToggleShareItem;
@property (nonatomic, strong) NSMenuItem *hostJumpNowItem;
@property (nonatomic, strong) NSMenuItem *hostClipItem;
@property (nonatomic, strong) NSArray<NSMenuItem *> *edgeModeItems;
@property (nonatomic, strong) NSArray<NSMenuItem *> *speedItems;

// Pad Client mode objects
@property (nonatomic, strong) PadTouchKeyboard *touchKeyboard;
@property (nonatomic, strong) PadUSBShareClient *usbClient;
@property (nonatomic, strong) NSMenuItem *padToggleKBItem;
@property (nonatomic, strong) NSMenuItem *padShareStatusItem;
@property (nonatomic, strong) NSMenuItem *padRequestShareItem;
@property (nonatomic, strong) NSMenuItem *padHIDStatusItem;
@property (nonatomic, strong) NSMenuItem *padIgnoreMouseItem;
@property (nonatomic, strong) NSMenuItem *padAXStatusItem;

@property (nonatomic, assign) IONotificationPortRef notifyPort;
@property (nonatomic, assign) io_iterator_t addedIter;
@property (nonatomic, assign) io_iterator_t removedIter;
@property (nonatomic, assign) AXObserverRef currentObserver;
@property (nonatomic, assign) pid_t observedPid;
@property (nonatomic, assign) AXUIElementRef lastWatchedFocusedEl;
@property (nonatomic, strong) id mouseMonitor;
@property (nonatomic, strong) id mouseMoveMonitor;
@property (nonatomic, strong) id bgTouchMonitor;
@property (nonatomic, assign) BOOL axReady;
@property (nonatomic, assign) BOOL ignoreMouse;
@property (nonatomic, assign) BOOL pendingForceShow;
@property (nonatomic, assign) BOOL pendingFromFinger;
@property (nonatomic, assign) BOOL shownByFingerTouch;
@property (nonatomic, assign) BOOL openedViaHitTestOnly;
@property (nonatomic, assign) uint64_t lastTouchDowns;
@property (nonatomic, assign) uint64_t lastTouchUps;
@property (nonatomic, assign) CFAbsoluteTime lastFingerTouchTime;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *manualAXPids;
@property (nonatomic, assign) CGPoint lastUserTapPoint;
@property (nonatomic, assign) CFAbsoluteTime lastDirectPointTime;
@property (nonatomic, assign) CFAbsoluteTime lastUserTapTime;
@property (nonatomic, assign) CFAbsoluteTime lastShowTime;
@property (nonatomic, assign) CFAbsoluteTime lastReturnHideTime;
@property (nonatomic, assign) CFAbsoluteTime lastUSBMouseMoveTime;
@property (nonatomic, assign) int recentMouseMoveBurst;
@property (nonatomic, strong) NSTimer *pendingEvalTimer;
@property (nonatomic, strong) NSTimer *pendingReturnTimer;
@property (nonatomic, strong) NSTimer *trustPollTimer;
@property (nonatomic, strong) NSTimer *imePollTimer;
@property (nonatomic, strong) NSTimer *focusWatchTimer;

- (void)handleExternalHIDChange;
- (void)scheduleEvaluationAfter:(NSTimeInterval)delay reason:(NSString *)reason forceShowIfFocused:(BOOL)forceShow;
- (void)scheduleEvaluationAfter:(NSTimeInterval)delay reason:(NSString *)reason forceShowIfFocused:(BOOL)forceShow fromFinger:(BOOL)fromFinger isRetry:(BOOL)isRetry;
@end

static void drainIterator(io_iterator_t iter) {
    io_object_t obj;
    while ((obj = IOIteratorNext(iter)) != IO_OBJECT_NULL) IOObjectRelease(obj);
}

static void hidServiceNotification(void *refcon, io_iterator_t iter) {
    drainIterator(iter);
    PadLinkAppController *self = (__bridge PadLinkAppController *)refcon;
    [self handleExternalHIDChange];
}

static void axNotificationCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    (void)observer; (void)element;
    PadLinkAppController *self = (__bridge PadLinkAppController *)refcon;
    if (self.usbClient.remoteControlActive) return;
    [self scheduleEvaluationAfter:0.06 reason:(__bridge NSString *)notification forceShowIfFocused:NO];
}

@implementation PadLinkAppController

- (instancetype)init {
    self = [super init];
    if (self) {
        _padMode = isRunningOnPadDevice();
        _ignoreMouse = [[NSUserDefaults standardUserDefaults] boolForKey:@"ignoreMouse"];
    }
    return self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    if (!self.padMode) {
        freopen("/tmp/padlink-mac.log", "a", stderr);
    }
    logLine(@"PadLink 1.0 starting (mode=%@, uid=%u, ax=%d, listen=%d)",
            self.padMode ? @"Pad" : @"MacHost", getuid(),
            AXIsProcessTrusted(), CGPreflightListenEventAccess());
    if (self.padMode) {
        [self startPadMode];
    } else {
        [self startMacHostMode];
    }
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender; (void)flag;
    if (!self.padMode) {
        [self showHostControlWindow];
    }
    return YES;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    if (!self.padMode && !self.usbHost.controllingPad && (!self.hostWindow || !self.hostWindow.isVisible)) {
        [self showHostControlWindow];
    }
}

#pragma mark - MAC HOST MODE (USB KVM Sharing to Pad)

- (void)setupMacMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"PadLink"];
    NSMenuItem *hideItem = [[NSMenuItem alloc] initWithTitle:@"隐藏 PadLink"
                                                      action:@selector(hide:)
                                               keyEquivalent:@"h"];
    [appMenu addItem:hideItem];
    [appMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 PadLink"
                                                      action:@selector(terminate:)
                                               keyEquivalent:@"q"];
    [appMenu addItem:quitItem];
    appMenuItem.submenu = appMenu;

    NSMenuItem *winMenuItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:winMenuItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    NSMenuItem *closeItem = [[NSMenuItem alloc] initWithTitle:@"关闭窗口"
                                                       action:@selector(performClose:)
                                                keyEquivalent:@"w"];
    [winMenu addItem:closeItem];
    NSMenuItem *miniItem = [[NSMenuItem alloc] initWithTitle:@"最小化"
                                                      action:@selector(performMiniaturize:)
                                               keyEquivalent:@"m"];
    [winMenu addItem:miniItem];
    winMenuItem.submenu = winMenu;

    [NSApp setMainMenu:mainMenu];
}

- (void)startMacHostMode {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"AppIcon" ofType:@"icns"];
    if (iconPath) {
        NSImage *appIcon = [[NSImage alloc] initWithContentsOfFile:iconPath];
        if (appIcon) {
            [NSApp setApplicationIconImage:appIcon];
            [[NSApp dockTile] display];
        }
    }
    [self setupMacMainMenu];
    self.usbHost = [[PadUSBShareHost alloc] init];
    self.usbHost.delegate = self;
    [self setupMacHostMenu];
    [self buildHostControlWindow];
    [self.usbHost startMonitoring];
    [self refreshMacHostMenu];
    [self showHostControlWindow];

    // Poll AX + Input Monitoring trust every 1.5s so badges update live
    self.hostAXPollTimer = [NSTimer scheduledTimerWithTimeInterval:1.5
                                                            target:self
                                                          selector:@selector(pollHostAXTrust)
                                                          userInfo:nil
                                                           repeats:YES];
}

- (void)pollHostAXTrust {
    [self refreshMacHostMenu];
    if (AXIsProcessTrusted() && CGPreflightListenEventAccess()) {
        [self.hostAXPollTimer invalidate];
        self.hostAXPollTimer = nil;
    }
}

- (void)buildHostControlWindow {
    NSRect frame = NSMakeRect(0, 0, 420, 404);
    self.hostWindow = [[NSWindow alloc] initWithContentRect:frame
                                                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable)
                                                    backing:NSBackingStoreBuffered
                                                      defer:NO];
    self.hostWindow.title = @"PadLink — USB 键鼠共享";
    self.hostWindow.releasedWhenClosed = NO;
    [self.hostWindow center];

    NSView *cv = self.hostWindow.contentView;

    NSTextField *titleLbl = [NSTextField labelWithString:@"PadLink USB 键鼠共享"];
    titleLbl.font = [NSFont systemFontOfSize:18 weight:NSFontWeightSemibold];
    titleLbl.frame = NSMakeRect(22, 360, 376, 26);
    [cv addSubview:titleLbl];

    self.winStatusLabel = [NSTextField labelWithString:@"正在检测平板 USB 连接..."];
    self.winStatusLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
    self.winStatusLabel.textColor = [NSColor secondaryLabelColor];
    self.winStatusLabel.frame = NSMakeRect(22, 334, 376, 20);
    [cv addSubview:self.winStatusLabel];

    self.winToggleShareBtn = [NSButton buttonWithTitle:@"▶ 开始共享键鼠到平板 (USB)"
                                                target:self
                                                action:@selector(hostToggleSharing:)];
    self.winToggleShareBtn.bezelStyle = NSBezelStyleRounded;
    self.winToggleShareBtn.controlSize = NSControlSizeLarge;
    self.winToggleShareBtn.keyEquivalent = @"\r";
    self.winToggleShareBtn.frame = NSMakeRect(20, 282, 380, 40);
    [cv addSubview:self.winToggleShareBtn];

    self.winJumpBtn = [NSButton buttonWithTitle:@"⚡ 立即切入平板控制 (⌃⌥Tab)"
                                         target:self
                                         action:@selector(hostJumpNow:)];
    self.winJumpBtn.bezelStyle = NSBezelStyleRounded;
    self.winJumpBtn.controlSize = NSControlSizeLarge;
    self.winJumpBtn.frame = NSMakeRect(20, 240, 380, 34);
    [cv addSubview:self.winJumpBtn];

    NSTextField *edgeLbl = [NSTextField labelWithString:@"边缘切屏方向"];
    edgeLbl.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    edgeLbl.textColor = [NSColor secondaryLabelColor];
    edgeLbl.frame = NSMakeRect(22, 208, 120, 18);
    [cv addSubview:edgeLbl];

    self.winEdgeSeg = [NSSegmentedControl segmentedControlWithLabels:@[@"自适应", @"右侧", @"左侧", @"下方", @"手动"]
                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                              target:self
                                                              action:@selector(winEdgeChanged:)];
    self.winEdgeSeg.frame = NSMakeRect(20, 176, 380, 28);
    [cv addSubview:self.winEdgeSeg];

    NSTextField *spLbl = [NSTextField labelWithString:@"指针移动速度"];
    spLbl.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    spLbl.textColor = [NSColor secondaryLabelColor];
    spLbl.frame = NSMakeRect(22, 146, 120, 18);
    [cv addSubview:spLbl];

    self.winSpeedSeg = [NSSegmentedControl segmentedControlWithLabels:@[@"自适应", @"偏慢", @"标准", @"较快"]
                                                         trackingMode:NSSegmentSwitchTrackingSelectOne
                                                               target:self
                                                               action:@selector(winSpeedChanged:)];
    self.winSpeedSeg.frame = NSMakeRect(20, 114, 380, 28);
    [cv addSubview:self.winSpeedSeg];

    self.winClipCheck = [NSButton checkboxWithTitle:@"切屏时自动双向同步剪贴板文字"
                                             target:self
                                             action:@selector(hostToggleClipboard:)];
    self.winClipCheck.frame = NSMakeRect(22, 86, 360, 20);
    [cv addSubview:self.winClipCheck];

    // Two explicit macOS permission buttons side by side: Accessibility + Input Monitoring
    self.winAXBtn = [NSButton buttonWithTitle:@"辅助功能：检查中"
                                       target:self
                                       action:@selector(openAXSettings:)];
    self.winAXBtn.bezelStyle = NSBezelStyleRounded;
    self.winAXBtn.controlSize = NSControlSizeSmall;
    self.winAXBtn.frame = NSMakeRect(20, 52, 184, 24);
    [cv addSubview:self.winAXBtn];

    self.winListenBtn = [NSButton buttonWithTitle:@"输入监控：检查中"
                                           target:self
                                           action:@selector(openListenSettings:)];
    self.winListenBtn.bezelStyle = NSBezelStyleRounded;
    self.winListenBtn.controlSize = NSControlSizeSmall;
    self.winListenBtn.frame = NSMakeRect(216, 52, 184, 24);
    [cv addSubview:self.winListenBtn];

    self.winErrLabel = [NSTextField labelWithString:@""];
    self.winErrLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    self.winErrLabel.textColor = [NSColor systemOrangeColor];
    self.winErrLabel.frame = NSMakeRect(22, 30, 376, 18);
    [cv addSubview:self.winErrLabel];

    NSTextField *tipLbl = [NSTextField labelWithString:@"提示：按 ⌃⌥Tab 秒切，连按 3 次 Esc 随时收回 Mac（关闭窗口后台仍运行）"];
    tipLbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
    tipLbl.textColor = [NSColor tertiaryLabelColor];
    tipLbl.frame = NSMakeRect(22, 10, 380, 16);
    [cv addSubview:tipLbl];
}

- (void)showHostControlWindow {
    if (!self.hostWindow) [self buildHostControlWindow];
    self.hostWindow.collectionBehavior = (NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary);

    // Center on whichever screen currently holds the mouse pointer (works great on multi-monitor Mac!)
    NSPoint mouseLoc = [NSEvent mouseLocation];
    NSScreen *targetScr = [NSScreen mainScreen] ?: NSScreen.screens.firstObject;
    for (NSScreen *s in NSScreen.screens) {
        if (NSPointInRect(mouseLoc, s.frame)) { targetScr = s; break; }
    }
    if (targetScr) {
        NSRect vf = targetScr.visibleFrame;
        NSRect wf = self.hostWindow.frame;
        CGFloat x = vf.origin.x + floor((vf.size.width - wf.size.width) * 0.5);
        CGFloat y = vf.origin.y + floor((vf.size.height - wf.size.height) * 0.5);
        [self.hostWindow setFrameOrigin:NSMakePoint(x, y)];
    }

    [self refreshMacHostMenu];
    [self.hostWindow orderFrontRegardless];
    [self.hostWindow makeKeyAndOrderFront:nil];
    [NSApp activate];
}

- (void)winEdgeChanged:(NSSegmentedControl *)sender {
    NSInteger idx = sender.selectedSegment;
    if (idx < 0 || idx > 4) return;
    self.usbHost.edgeMode = (PLEdgeMode)idx;
    [[NSUserDefaults standardUserDefaults] setInteger:idx forKey:@"edgeMode"];
    [self refreshMacHostMenu];
}

- (void)winSpeedChanged:(NSSegmentedControl *)sender {
    static const double vals[4] = {0.0, 0.75, 1.0, 1.35};
    NSInteger idx = sender.selectedSegment;
    if (idx < 0 || idx > 3) return;
    self.usbHost.speedScale = vals[idx];
    [[NSUserDefaults standardUserDefaults] setDouble:vals[idx] forKey:@"speedScale"];
    [self refreshMacHostMenu];
}

- (void)setupMacHostMenu {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *btn = self.statusItem.button;
    if (btn) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"ipad.and.iphone" accessibilityDescription:@"PadLink"];
        if (!img) img = [NSImage imageWithSystemSymbolName:@"display.2" accessibilityDescription:@"PadLink"];
        if (img) {
            img.template = YES;
            btn.image = img;
        } else {
            btn.title = @"PadLink";
        }
    }

    NSMenu *menu = [[NSMenu alloc] init];

    NSMenuItem *openPanelItem = [[NSMenuItem alloc] initWithTitle:@"打开 PadLink 控制面板..."
                                                           action:@selector(menuOpenHostPanel:)
                                                    keyEquivalent:@""];
    openPanelItem.target = self;
    [menu addItem:openPanelItem];
    [menu addItem:[NSMenuItem separatorItem]];

    self.hostStatusItem = [[NSMenuItem alloc] initWithTitle:@"平板 USB：检测中..." action:nil keyEquivalent:@""];
    self.hostStatusItem.enabled = NO;
    [menu addItem:self.hostStatusItem];

    self.hostToggleShareItem = [[NSMenuItem alloc] initWithTitle:@"▶ 开始共享键鼠到平板 (USB)"
                                                          action:@selector(hostToggleSharing:)
                                                   keyEquivalent:@""];
    self.hostToggleShareItem.target = self;
    [menu addItem:self.hostToggleShareItem];

    self.hostJumpNowItem = [[NSMenuItem alloc] initWithTitle:@"⚡ 立即切换控制平板 (⌃⌥Tab)"
                                                      action:@selector(hostJumpNow:)
                                               keyEquivalent:@""];
    self.hostJumpNowItem.target = self;
    [menu addItem:self.hostJumpNowItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Adaptive Edge Mode submenu
    NSMenuItem *edgeRoot = [[NSMenuItem alloc] initWithTitle:@"切屏方向（边缘自适应）" action:nil keyEquivalent:@""];
    NSMenu *edgeMenu = [[NSMenu alloc] init];
    NSArray<NSString *> *edgeTitles = @[
        @"自适应（左 / 右 / 下边缘自动感知）",
        @"仅右侧边缘",
        @"仅左侧边缘",
        @"仅下方边缘",
        @"仅按钮与快捷键 (⌃⌥Tab)"
    ];
    NSMutableArray<NSMenuItem *> *eItems = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)edgeTitles.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:edgeTitles[i] action:@selector(hostSelectEdgeMode:) keyEquivalent:@""];
        it.target = self;
        it.tag = i;
        [edgeMenu addItem:it];
        [eItems addObject:it];
    }
    self.edgeModeItems = eItems;
    edgeRoot.submenu = edgeMenu;
    [menu addItem:edgeRoot];

    // Pointer Speed submenu
    NSMenuItem *speedRoot = [[NSMenuItem alloc] initWithTitle:@"指针速度" action:nil keyEquivalent:@""];
    NSMenu *speedMenu = [[NSMenu alloc] init];
    NSArray<NSString *> *spTitles = @[@"自适应分辨率（推荐）", @"偏慢 (0.75x)", @"标准 (1.0x)", @"较快 (1.35x)"];
    NSArray<NSNumber *> *spTags = @[@0, @75, @100, @135];
    NSMutableArray<NSMenuItem *> *sItems = [NSMutableArray array];
    for (NSUInteger i = 0; i < spTitles.count; i++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:spTitles[i] action:@selector(hostSelectSpeed:) keyEquivalent:@""];
        it.target = self;
        it.tag = spTags[i].integerValue;
        [speedMenu addItem:it];
        [sItems addObject:it];
    }
    self.speedItems = sItems;
    speedRoot.submenu = speedMenu;
    [menu addItem:speedRoot];

    self.hostClipItem = [[NSMenuItem alloc] initWithTitle:@"切屏自动同步剪贴板文字" action:@selector(hostToggleClipboard:) keyEquivalent:@""];
    self.hostClipItem.target = self;
    [menu addItem:self.hostClipItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *tipItem = [[NSMenuItem alloc] initWithTitle:@"提示：⌃⌥Tab 或连按 3 次 Esc 随时回 Mac" action:nil keyEquivalent:@""];
    tipItem.enabled = NO;
    [menu addItem:tipItem];

    NSMenuItem *axItem = [[NSMenuItem alloc] initWithTitle:@"打开 Mac 辅助功能设置..." action:@selector(openAXSettings:) keyEquivalent:@""];
    axItem.target = self;
    [menu addItem:axItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 PadLink" action:@selector(menuQuit:) keyEquivalent:@""];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)refreshMacHostMenu {
    BOOL linkReady = self.usbHost.usbConnected || self.usbHost.lanPeerDetected;
    if (self.usbHost.usbConnected) {
        NSString *lanHint = self.usbHost.lanPeerDetected ? @" · 精准对齐+剪贴板已就绪" : @" · 纯 USB 模式";
        self.hostStatusItem.title = [NSString stringWithFormat:@"平板 USB：已连接%@", lanHint];
    } else if (self.usbHost.lanPeerDetected) {
        self.hostStatusItem.title = @"平板 USB 网卡：已连接 · 120Hz 共享+剪贴板就绪";
    } else {
        self.hostStatusItem.title = @"平板 USB：未检测到（请插线并在平板启动 PadLink）";
    }

    if (self.usbHost.sharingEnabled) {
        self.hostToggleShareItem.title = self.usbHost.controllingPad
            ? @"⏹ 停止共享键鼠（当前正在控制平板）"
            : @"⏹ 停止共享键鼠（边缘滑屏已就绪）";
        self.hostJumpNowItem.title = self.usbHost.controllingPad
            ? @"↩ 切回 Mac (⌃⌥Tab)"
            : @"⚡ 立即切换控制平板 (⌃⌥Tab)";
    } else {
        self.hostToggleShareItem.title = @"▶ 开始共享键鼠到平板 (USB)";
        self.hostJumpNowItem.title = @"⚡ 开启并立即控制平板 (⌃⌥Tab)";
    }

    for (NSMenuItem *it in self.edgeModeItems) {
        it.state = (it.tag == (NSInteger)self.usbHost.edgeMode) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSInteger spTag = (NSInteger)llround(self.usbHost.speedScale * 100.0);
    for (NSMenuItem *it in self.speedItems) {
        it.state = (it.tag == spTag) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    self.hostClipItem.state = self.usbHost.syncClipboard ? NSControlStateValueOn : NSControlStateValueOff;

    // Subtle visual dot in menu bar when sharing is armed
    NSStatusBarButton *btn = self.statusItem.button;
    if (btn) {
        btn.appearsDisabled = !linkReady;
        btn.title = self.usbHost.controllingPad ? @" →Pad" : (self.usbHost.sharingEnabled ? @" ●" : @"");
    }

    // Sync desktop Control Panel window controls
    if (self.hostWindow) {
        if (self.usbHost.usbConnected) {
            NSString *extra = self.usbHost.lanPeerDetected
                ? [NSString stringWithFormat:@" · %.0f×%.0f 精准对齐+剪贴板就绪", self.usbHost.padScreenSize.width, self.usbHost.padScreenSize.height]
                : @" · 纯 USB 模式";
            self.winStatusLabel.stringValue = [NSString stringWithFormat:@"🟢 平板 USB 已连接%@", extra];
        } else if (self.usbHost.lanPeerDetected) {
            self.winStatusLabel.stringValue = [NSString stringWithFormat:@"🟢 平板已连接 (USB 网卡 120Hz) · %.0f×%.0f 精准对齐+剪贴板就绪",
                                               self.usbHost.padScreenSize.width, self.usbHost.padScreenSize.height];
        } else {
            self.winStatusLabel.stringValue = @"🟠 未检测到平板（请插线并在平板启动 PadLink）";
        }

        if (self.usbHost.sharingEnabled) {
            self.winToggleShareBtn.title = self.usbHost.controllingPad
                ? @"⏹ 停止共享键鼠（正在控制平板）"
                : @"⏹ 停止共享键鼠（滑出边缘即可切入平板）";
            self.winJumpBtn.title = self.usbHost.controllingPad
                ? @"↩ 切回 Mac (⌃⌥Tab)"
                : @"⚡ 立即切入平板控制 (⌃⌥Tab)";
        } else {
            self.winToggleShareBtn.title = @"▶ 开始共享键鼠到平板 (USB)";
            self.winJumpBtn.title = @"⚡ 开启并立即控制平板 (⌃⌥Tab)";
        }

        self.winEdgeSeg.selectedSegment = (NSInteger)self.usbHost.edgeMode;
        NSInteger spIdx = 0;
        if (spTag == 75) spIdx = 1;
        else if (spTag == 100) spIdx = 2;
        else if (spTag == 135) spIdx = 3;
        self.winSpeedSeg.selectedSegment = spIdx;
        self.winClipCheck.state = self.usbHost.syncClipboard ? NSControlStateValueOn : NSControlStateValueOff;

        BOOL trusted = AXIsProcessTrusted();
        BOOL listen = CGPreflightListenEventAccess();
        self.winAXBtn.title = trusted ? @"辅助功能：已授权 ✓" : @"⚠️ 开启「辅助功能」";
        self.winAXBtn.enabled = !trusted;
        self.winListenBtn.title = listen ? @"输入监控：已授权 ✓" : @"⚠️ 开启「输入监控」";
        self.winListenBtn.enabled = !listen;
        self.winErrLabel.stringValue = self.usbHost.lastErrorMessage ?: @"";
    }
}

- (void)openListenSettings:(id)sender {
    (void)sender;
    CGRequestListenEventAccess();
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)menuOpenHostPanel:(id)sender {
    (void)sender;
    [self showHostControlWindow];
}

- (void)usbShareHostStateDidChange {
    [self refreshMacHostMenu];
}

- (void)hostToggleSharing:(id)sender {
    (void)sender;
    [self.usbHost toggleSharingEnabled];
    [self refreshMacHostMenu];
}

- (void)hostJumpNow:(id)sender {
    (void)sender;
    if (self.usbHost.controllingPad) [self.usbHost returnToMacControl];
    else [self.usbHost enterPadControlManually];
    [self refreshMacHostMenu];
}

- (void)hostSelectEdgeMode:(NSMenuItem *)sender {
    self.usbHost.edgeMode = (PLEdgeMode)sender.tag;
    [[NSUserDefaults standardUserDefaults] setInteger:sender.tag forKey:@"edgeMode"];
    [self refreshMacHostMenu];
}

- (void)hostSelectSpeed:(NSMenuItem *)sender {
    double s = sender.tag / 100.0;
    self.usbHost.speedScale = s;
    [[NSUserDefaults standardUserDefaults] setDouble:s forKey:@"speedScale"];
    [self refreshMacHostMenu];
}

- (void)hostToggleClipboard:(id)sender {
    (void)sender;
    self.usbHost.syncClipboard = !self.usbHost.syncClipboard;
    [[NSUserDefaults standardUserDefaults] setBool:self.usbHost.syncClipboard forKey:@"syncClipboard"];
    [self refreshMacHostMenu];
}

#pragma mark - PAD CLIENT MODE (Touch Keyboard + USB Share Receiver)

- (void)startPadMode {
    disableSystemAssistiveKeyboardIfNeeded();
    enableControlSpaceSymbolicHotKey();

    self.touchKeyboard = [[PadTouchKeyboard alloc] init];
    self.touchKeyboard.delegate = self;

    self.usbClient = [[PadUSBShareClient alloc] init];
    self.usbClient.delegate = self;
    [self.usbClient startListening];

    [self setupPadMenu];
    [self syncInputSourceState];

    [[NSDistributedNotificationCenter defaultCenter] addObserver:self
                                                        selector:@selector(inputSourceChanged:)
                                                            name:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged
                                                          object:nil];

    [self setupHIDNotifications];
    [self refreshPadMenu];

    NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
    if (AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts)) {
        [self startAccessibilityMonitoring];
    } else {
        logLine(@"Waiting for Accessibility permission...");
        self.trustPollTimer = [NSTimer scheduledTimerWithTimeInterval:2.0
                                                               target:self
                                                             selector:@selector(pollTrust)
                                                             userInfo:nil
                                                              repeats:YES];
    }
}

- (void)setupPadMenu {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *btn = self.statusItem.button;
    if (btn) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"keyboard" accessibilityDescription:@"PadLink"];
        if (img) { img.template = YES; btn.image = img; }
        else btn.title = @"⌨︎";
    }

    NSMenu *menu = [[NSMenu alloc] init];
    self.padToggleKBItem = [[NSMenuItem alloc] initWithTitle:@"显示触控键盘" action:@selector(padMenuToggleKB:) keyEquivalent:@""];
    self.padToggleKBItem.target = self;
    [menu addItem:self.padToggleKBItem];

    NSMenuItem *resetItem = [[NSMenuItem alloc] initWithTitle:@"重置键盘到底部居中" action:@selector(padMenuResetPos:) keyEquivalent:@""];
    resetItem.target = self;
    [menu addItem:resetItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.padShareStatusItem = [[NSMenuItem alloc] initWithTitle:@"Mac 键鼠共享：未连接" action:nil keyEquivalent:@""];
    self.padShareStatusItem.enabled = NO;
    [menu addItem:self.padShareStatusItem];

    self.padRequestShareItem = [[NSMenuItem alloc] initWithTitle:@"▶ 从 Mac 开始共享键鼠 (USB)" action:@selector(padMenuRequestShare:) keyEquivalent:@""];
    self.padRequestShareItem.target = self;
    [menu addItem:self.padRequestShareItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.padHIDStatusItem = [[NSMenuItem alloc] initWithTitle:@"外设：未连接" action:nil keyEquivalent:@""];
    self.padHIDStatusItem.enabled = NO;
    [menu addItem:self.padHIDStatusItem];

    self.padIgnoreMouseItem = [[NSMenuItem alloc] initWithTitle:@"仅检测外接键盘（忽略鼠标）" action:@selector(padMenuToggleIgnoreMouse:) keyEquivalent:@""];
    self.padIgnoreMouseItem.target = self;
    [menu addItem:self.padIgnoreMouseItem];

    [menu addItem:[NSMenuItem separatorItem]];

    self.padAXStatusItem = [[NSMenuItem alloc] initWithTitle:@"打开辅助功能设置..." action:@selector(openAXSettings:) keyEquivalent:@""];
    self.padAXStatusItem.target = self;
    [menu addItem:self.padAXStatusItem];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 PadLink" action:@selector(menuQuit:) keyEquivalent:@""];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)refreshPadMenu {
    self.padToggleKBItem.title = self.touchKeyboard.isVisible ? @"收起触控键盘" : @"显示触控键盘";

    if (self.usbClient.remoteControlActive) {
        self.padShareStatusItem.title = @"Mac 键鼠共享：正在由 Mac 控制 ✓";
        self.padRequestShareItem.title = @"↩ 结束 Mac 控制（退回 Mac）";
        self.padRequestShareItem.enabled = YES;
    } else if (self.usbClient.hostPeerReachable) {
        self.padShareStatusItem.title = @"Mac 键鼠共享：已与 Mac 联机待命";
        self.padRequestShareItem.title = @"▶ 开始共享 Mac 键鼠到本机 (USB)";
        self.padRequestShareItem.enabled = YES;
    } else {
        self.padShareStatusItem.title = @"Mac 键鼠共享：等待 Mac 端 PadLink";
        self.padRequestShareItem.title = @"▶ 请在 Mac 端打开 PadLink 开始共享";
        self.padRequestShareItem.enabled = NO;
    }

    NSString *sample = nil;
    NSUInteger c = countExternalHIDDevices(self.ignoreMouse, &sample);
    BOOL cover = isMagneticCoverAttached();
    if (cover) self.padHIDStatusItem.title = @"外设：已连接磁吸键盘（手指点输入框仍可唤起软键盘）";
    else if (c > 0) self.padHIDStatusItem.title = [NSString stringWithFormat:@"外设：已连接 (%@)（手指点输入框仍可唤起软键盘）", sample ?: @"HID"];
    else self.padHIDStatusItem.title = @"外设：未连接（触控自动弹出已就绪）";

    self.padIgnoreMouseItem.state = self.ignoreMouse ? NSControlStateValueOn : NSControlStateValueOff;
    self.padAXStatusItem.title = self.axReady ? @"辅助功能权限：已授权 ✓" : @"辅助功能权限：未授权（点击开启）";
}

- (void)usbShareClientRemoteControlChanged:(BOOL)active {
    logLine(@"Remote Mac USB control -> %d", active);
    if (active && self.touchKeyboard.isVisible && !self.shownByFingerTouch) {
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
    } else if (!active) {
        // Clear remote-mouse move burst timestamp so touching Pad right after returning to Mac works immediately!
        self.lastUSBMouseMoveTime = 0;
        self.recentMouseMoveBurst = 0;
        [self syncInputSourceState];
    }
    [self refreshPadMenu];
}

- (void)padMenuToggleKB:(id)sender {
    (void)sender;
    [self setVirtualKeyboardVisible:!self.touchKeyboard.isVisible autoTriggered:NO];
}

- (void)padMenuResetPos:(id)sender {
    (void)sender;
    [self.touchKeyboard resetToDefaultPosition];
}

- (void)padMenuRequestShare:(id)sender {
    (void)sender;
    [self.usbClient requestHostToggleSharing];
}

- (void)padMenuToggleIgnoreMouse:(id)sender {
    (void)sender;
    self.ignoreMouse = !self.ignoreMouse;
    [[NSUserDefaults standardUserDefaults] setBool:self.ignoreMouse forKey:@"ignoreMouse"];
    [self refreshPadMenu];
    [self handleExternalHIDChange];
}

- (void)openAXSettings:(id)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [[NSWorkspace sharedWorkspace] openURL:url];
}

- (void)menuQuit:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

- (void)inputSourceChanged:(NSNotification *)note {
    (void)note;
    if (self.usbClient.remoteControlActive) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.usbClient.remoteControlActive) [self syncInputSourceState];
    });
}

- (void)syncInputSourceState {
    NSString *sid = currentInputSourceID();
    BOOL zh = isChineseInputSourceID(sid);
    self.touchKeyboard.chineseMode = zh;
    self.touchKeyboard.imeShortLabel = zh ? @"中" : @"EN";
}

- (void)pollTrust {
    if (AXIsProcessTrusted()) {
        [self.trustPollTimer invalidate];
        self.trustPollTimer = nil;
        logLine(@"Accessibility permission granted!");
        [self startAccessibilityMonitoring];
    }
}

- (void)setupHIDNotifications {
    self.notifyPort = IONotificationPortCreate(kIOMainPortDefault);
    if (!self.notifyPort) return;
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(self.notifyPort), kCFRunLoopDefaultMode);

    if (IOServiceAddMatchingNotification(self.notifyPort, kIOMatchedNotification,
                                         IOServiceMatching("IOHIDDevice"),
                                         hidServiceNotification, (__bridge void *)self, &_addedIter) == KERN_SUCCESS) {
        drainIterator(self.addedIter);
    }
    if (IOServiceAddMatchingNotification(self.notifyPort, kIOTerminatedNotification,
                                         IOServiceMatching("IOHIDDevice"),
                                         hidServiceNotification, (__bridge void *)self, &_removedIter) == KERN_SUCCESS) {
        drainIterator(self.removedIter);
    }
}

- (BOOL)isSuppressedByExternalOrRemoteInput {
    if (self.usbClient.remoteControlActive) return YES;
    if (isMagneticCoverAttached()) return YES;
    if (countExternalHIDDevices(self.ignoreMouse, NULL) > 0) return YES;
    // Offline pure-USB mouse hover burst suppression (last 6s)
    if ((CFAbsoluteTimeGetCurrent() - self.lastUSBMouseMoveTime) < 6.0) return YES;
    return NO;
}

- (void)handleExternalHIDChange {
    [self refreshPadMenu];
    if ([self isSuppressedByExternalOrRemoteInput] && self.touchKeyboard.isVisible && !self.shownByFingerTouch) {
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
    }
}

- (void)startIMEPollIfNeeded {
    if (self.imePollTimer) return;
    // Lighter 0.35s cadence for minimal WindowServer IPC overhead
    self.imePollTimer = [NSTimer scheduledTimerWithTimeInterval:0.35
                                                         target:self
                                                       selector:@selector(pollIMEState)
                                                       userInfo:nil
                                                        repeats:YES];
}

- (void)stopIMEPoll {
    [self.imePollTimer invalidate];
    self.imePollTimer = nil;
}

- (void)pollIMEState {
    if (!self.touchKeyboard.isVisible) {
        [self stopIMEPoll];
        return;
    }
    [self syncInputSourceState];

    BOOL composing = isIMECandidateWindowVisible();
    if (!composing && self.axReady) {
        AXError err = kAXErrorSuccess;
        AXUIElementRef focusedEl = copyFocusedElement(&err);
        if (focusedEl) {
            composing = hasActiveIMEComposition(focusedEl);
            CFRelease(focusedEl);
        }
    }
    self.touchKeyboard.imeComposing = composing;
}

- (void)setVirtualKeyboardVisible:(BOOL)visible autoTriggered:(BOOL)autoTriggered {
    if (visible) {
        self.lastShowTime = CFAbsoluteTimeGetCurrent();
        [self syncInputSourceState];
        if (!self.touchKeyboard.isVisible) {
            [self.touchKeyboard showAnimated:YES];
            logLine(@"TouchVK SHOW (auto=%d, singleLine=%d)", autoTriggered, self.touchKeyboard.singleLineMode);
        }
        [self startIMEPollIfNeeded];
    } else {
        self.shownByFingerTouch = NO;
        self.openedViaHitTestOnly = NO;
        if (self.touchKeyboard.isVisible) {
            [self.touchKeyboard hideAnimated:YES];
            logLine(@"TouchVK HIDE");
        }
        [self stopIMEPoll];
    }
    [self refreshPadMenu];
}

#pragma mark - PadTouchKeyboardDelegate

- (void)touchKeyboardWillSendReturn {
    BOOL imeActive = isIMECandidateWindowVisible();
    BOOL singleLine = self.touchKeyboard.singleLineMode;
    BOOL editable = NO;
    NSInteger beforeLen = -1;
    NSInteger beforeSelLen = 0;
    pid_t beforePid = 0;

    if (self.axReady) {
        AXError err = kAXErrorSuccess;
        AXUIElementRef el = copyFocusedElement(&err);
        if (el) {
            editable = isEditableAXElement(el, &singleLine, 1);
            if (editable) {
                if (!imeActive) imeActive = hasActiveIMEComposition(el);
                beforeLen = getAXTextLength(el);
                beforeSelLen = getAXSelectedLength(el);
                AXUIElementGetPid(el, &beforePid);
            }
            CFRelease(el);
        }
    }

    PadLinkPostVirtualKey(kVK_Return, 0);

    if (imeActive) return;
    if (!editable) return;

    [self.pendingReturnTimer invalidate];
    NSDictionary *ctx = @{
        @"singleLine": @(singleLine),
        @"beforeLen": @(beforeLen),
        @"beforeSelLen": @(beforeSelLen),
        @"beforePid": @(beforePid)
    };
    self.pendingReturnTimer = [NSTimer scheduledTimerWithTimeInterval:0.18
                                                               target:self
                                                             selector:@selector(evaluateAfterReturnTimer:)
                                                             userInfo:ctx
                                                              repeats:NO];
}

- (void)evaluateAfterReturnTimer:(NSTimer *)timer {
    NSDictionary *ctx = timer.userInfo;
    BOOL wasSingleLine = [ctx[@"singleLine"] boolValue];
    NSInteger beforeLen = [ctx[@"beforeLen"] integerValue];
    NSInteger beforeSelLen = [ctx[@"beforeSelLen"] integerValue];
    pid_t beforePid = [ctx[@"beforePid"] intValue];
    self.pendingReturnTimer = nil;

    if (!self.touchKeyboard.isVisible) return;

    if (wasSingleLine) {
        self.lastReturnHideTime = CFAbsoluteTimeGetCurrent();
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
        return;
    }

    AXError err = kAXErrorSuccess;
    AXUIElementRef el = copyFocusedElement(&err);
    BOOL stillEditable = NO, nowSingleLine = NO;
    NSInteger afterLen = -1;
    pid_t afterPid = 0;
    if (el) {
        stillEditable = isEditableAXElement(el, &nowSingleLine, 1);
        if (stillEditable) {
            afterLen = getAXTextLength(el);
            AXUIElementGetPid(el, &afterPid);
        }
        CFRelease(el);
    }

    if (!stillEditable) {
        self.lastReturnHideTime = CFAbsoluteTimeGetCurrent();
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
        return;
    }

    NSInteger expectedMinNewlineLen = beforeLen - beforeSelLen;
    if (expectedMinNewlineLen < 0) expectedMinNewlineLen = 0;
    if (beforePid == afterPid && beforeLen > 0 && afterLen >= 0 &&
        (afterLen == 0 || (expectedMinNewlineLen >= 2 && afterLen + 1 < expectedMinNewlineLen))) {
        self.lastReturnHideTime = CFAbsoluteTimeGetCurrent();
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
    }
}

- (void)touchKeyboardDidTapGlobe {
    NSString *beforeID = currentInputSourceID();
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
            TISSelectInputSource(nextSrc);
        }
        CFRelease(list);
    }
    [self syncInputSourceState];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self syncInputSourceState];
    });
}

- (void)touchKeyboardDidRequestHide {
    self.lastReturnHideTime = CFAbsoluteTimeGetCurrent();
    [self setVirtualKeyboardVisible:NO autoTriggered:NO];
}

#pragma mark - Pad Accessibility Monitoring (Smooth Safari Mode)

- (BOOL)enableManualAccessibilityForPID:(pid_t)pid {
    if (pid <= 0 || isIgnoredKeyboardPID(pid)) return NO;
    if (!self.manualAXPids) self.manualAXPids = [NSMutableSet set];
    NSNumber *key = @(pid);
    if ([self.manualAXPids containsObject:key]) return NO;
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bid = app.bundleIdentifier ?: @"";
    if (!needsManualAccessibilityForBundleID(bid)) return NO;
    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (appEl) {
        AXUIElementSetMessagingTimeout(appEl, 0.25f);
        // Electron apps use AXManualAccessibility; Google Chrome / Chromium / Firefox / Qt web & chat apps require AXEnhancedUserInterface
        // to build the web DOM accessibility tree (so <input>/<textarea>/contenteditable expose AXFocusedUIElement!).
        // Safari is excluded from needsManualAccessibilityForBundleID so Safari scrolling stays untouched.
        AXError e1 = AXUIElementSetAttributeValue(appEl, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
        AXError e2 = AXUIElementSetAttributeValue(appEl, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        CFRelease(appEl);
        logLine(@"Enabled web/app AX tree for %@ (pid=%d, manual=%d, enhanced=%d)", bid, pid, (int)e1, (int)e2);
    }
    [self.manualAXPids addObject:key];
    return YES;
}

- (void)startAccessibilityMonitoring {
    if (self.axReady) return;
    self.axReady = YES;
    self.manualAXPids = [NSMutableSet set];
    uint64_t initDowns = 0, initUps = 0;
    if (readPianoTouchCounts(&initDowns, &initUps)) {
        self.lastTouchDowns = initDowns;
        self.lastTouchUps = initUps;
    }
    [self refreshPadMenu];

    [[[NSWorkspace sharedWorkspace] notificationCenter] addObserver:self
                                                           selector:@selector(activeAppDidChange:)
                                                               name:NSWorkspaceDidActivateApplicationNotification
                                                             object:nil];
    [self attachObserverToFrontmostApp];

    __weak typeof(self) weakSelf = self;
    // 1. Primary macOS 27.3 native DirectTouch background touch monitor!
    // Signature is void (^)(void) (zero arguments, fires on main runloop whenever a finger touches any other app window).
    typedef id (*PLAddBgTouchMonitorFn)(id, SEL, void (^)(void));
    SEL bgTouchSel = NSSelectorFromString(@"addBackgroundTouchMonitorWithHandler:");
    if ([NSEvent respondsToSelector:bgTouchSel]) {
        PLAddBgTouchMonitorFn addBg = (PLAddBgTouchMonitorFn)objc_msgSend;
        self.bgTouchMonitor = addBg([NSEvent class], bgTouchSel, ^{
            PadLinkAppController *strongSelf = weakSelf;
            if (!strongSelf) return;

            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            uint64_t tDowns = 0, tUps = 0;
            if (readPianoTouchCounts(&tDowns, &tUps)) {
                strongSelf.lastTouchDowns = tDowns;
                strongSelf.lastTouchUps = tUps;
            }
            // Coalesce rapid touch stream notifications within 80ms
            if ((now - strongSelf.lastFingerTouchTime) < 0.08) return;

            strongSelf.lastFingerTouchTime = now;
            strongSelf.lastUserTapTime = now;
            [strongSelf scheduleEvaluationAfter:0.12 reason:@"BgTouch" forceShowIfFocused:YES fromFinger:YES isRetry:NO];
        });
    }

    // 2. Secondary mouse/touch click monitor
    self.mouseMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseUp | NSEventMaskDirectTouch)
                                                               handler:^(NSEvent *event) {
        PadLinkAppController *strongSelf = weakSelf;
        if (!strongSelf || !event) return;
        if (event.type == NSEventTypeDirectTouch) {
            BOOL hasEnded = NO;
            for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseEnded inView:nil]) { (void)t; hasEnded = YES; break; }
            if (!hasEnded) return;
        }

        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL isFingerTouch = (event.type == NSEventTypeDirectTouch);
        uint64_t tDowns = 0, tUps = 0;
        BOOL touchDelta = NO;
        if (readPianoTouchCounts(&tDowns, &tUps)) {
            if (tDowns > strongSelf.lastTouchDowns || tUps > strongSelf.lastTouchUps) {
                strongSelf.lastTouchDowns = tDowns;
                strongSelf.lastTouchUps = tUps;
                touchDelta = YES;
                isFingerTouch = YES;
            } else if ((now - strongSelf.lastFingerTouchTime) < 0.25) {
                isFingerTouch = YES;
            }
        }
        if (!isFingerTouch && (event.subtype == NSEventSubtypeTabletPoint || event.subtype == NSEventSubtypeTabletProximity)) {
            return;
        }

        NSPoint loc = [NSEvent mouseLocation];
        CGFloat mainHeight = NSScreen.screens.count > 0 ? NSScreen.screens[0].frame.size.height : 1068.0;
        CGPoint cgPt = CGPointMake(loc.x, mainHeight - loc.y);

        if ([strongSelf.touchKeyboard containsCGPoint:cgPt] || isPointInsideIMECandidateWindow(cgPt)) return;
        if (cgPt.y < 32.0) return;

        if (touchDelta || event.type == NSEventTypeDirectTouch) {
            strongSelf.lastFingerTouchTime = now;
        }

        // If NOT a finger touch (i.e. Mac remote mouse / external mouse click) while remote or external HID is active:
        // do NOT pop up virtual keyboard (zero overhead during normal Mac mouse clicks!).
        if (!isFingerTouch && [strongSelf isSuppressedByExternalOrRemoteInput]) {
            return;
        }

        strongSelf.lastUserTapPoint = cgPt;
        strongSelf.lastDirectPointTime = now;
        strongSelf.lastUserTapTime = now;
        NSString *rsn = isFingerTouch ? @"FingerTouch" : @"LeftMouseUp";
        [strongSelf scheduleEvaluationAfter:0.08 reason:rsn forceShowIfFocused:YES fromFinger:isFingerTouch isRetry:NO];
    }];

    // Detect continuous hover MouseMoved (non-stylus mouse only!) + track stylus hover/touch to prevent PadLink edge conflicts
    NSEventMask ptrMask = NSEventMaskMouseMoved | NSEventMaskLeftMouseDown | NSEventMaskLeftMouseDragged | NSEventMaskTabletProximity;
    self.mouseMoveMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:ptrMask
                                                                   handler:^(NSEvent *event) {
        PadLinkAppController *strongSelf = weakSelf;
        if (!strongSelf || !event) return;

        NSEventType et = event.type;
        BOOL isPen = (et == NSEventTypeTabletProximity ||
                      event.subtype == NSEventSubtypeTabletPoint ||
                      event.subtype == NSEventSubtypeTabletProximity);
        if (isPen) {
            [strongSelf.usbClient handleLocalPadPointerEvent:event];
            if (et == NSEventTypeLeftMouseDown || et == NSEventTypeLeftMouseDragged) {
                [strongSelf.usbClient handleLocalPadStylusDown];
            }
            return; // Never treat stylus hover/drawing as an external USB mouse burst
        }
        // Skip redundant 120Hz main-thread CGEventCreate(NULL) calls while Mac remote control is active!
        if (strongSelf.usbClient.remoteControlActive) return;
        [strongSelf.usbClient handleLocalPadPointerEvent:event];
        if (et != NSEventTypeMouseMoved) return;

        static CFAbsoluteTime burstStart = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - burstStart > 0.4) {
            burstStart = now;
            strongSelf.recentMouseMoveBurst = 1;
        } else {
            strongSelf.recentMouseMoveBurst++;
            if (strongSelf.recentMouseMoveBurst >= 5) {
                strongSelf.lastUSBMouseMoveTime = now;
                if (strongSelf.touchKeyboard.isVisible && !strongSelf.shownByFingerTouch) {
                    [strongSelf setVirtualKeyboardVisible:NO autoTriggered:NO];
                }
            }
        }
    }];

    // Lightweight 0.22s focus-change + kernel touch counter safety-net watcher
    self.focusWatchTimer = [NSTimer scheduledTimerWithTimeInterval:0.22
                                                            target:self
                                                          selector:@selector(watchFocusedElementChange)
                                                          userInfo:nil
                                                           repeats:YES];

    logLine(@"PadLink touch keyboard + smooth focus monitor active (postEvent=%d, extHID=%lu, cover=%d, fingerOverride=1, bgTouch=%d)",
            CGPreflightPostEventAccess(),
            (unsigned long)countExternalHIDDevices(self.ignoreMouse, NULL),
            isMagneticCoverAttached(),
            self.bgTouchMonitor != nil);
}

- (void)activeAppDidChange:(NSNotification *)note {
    (void)note;
    [self attachObserverToFrontmostApp];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL recentTap = (now - self.lastUserTapTime) < 0.7;
    BOOL recentFinger = (now - self.lastFingerTouchTime) < 0.7;
    [self scheduleEvaluationAfter:0.14 reason:@"AppActivate" forceShowIfFocused:recentTap fromFinger:recentFinger isRetry:NO];
}

- (void)detachObserver {
    if (self.currentObserver) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(self.currentObserver), kCFRunLoopDefaultMode);
        CFRelease(self.currentObserver);
        self.currentObserver = NULL;
        self.observedPid = 0;
    }
}

- (void)attachObserverToFrontmostApp {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (!front) return;
    pid_t pid = front.processIdentifier;
    if (isIgnoredKeyboardPID(pid)) return;
    if (pid == self.observedPid && self.currentObserver) return;
    [self detachObserver];

    AXObserverRef obs = NULL;
    if (AXObserverCreate(pid, axNotificationCallback, &obs) != kAXErrorSuccess || !obs) return;

    [self enableManualAccessibilityForPID:pid];
    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (appEl) {
        AXUIElementSetMessagingTimeout(appEl, 0.15f);
        AXObserverAddNotification(obs, appEl, kAXFocusedUIElementChangedNotification, (__bridge void *)self);
        AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification, (__bridge void *)self);
        CFRelease(appEl);
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
    self.currentObserver = obs;
    self.observedPid = pid;
}

- (void)watchFocusedElementChange {
    if (!self.axReady) return;
    // 3. Kernel-level touch safety net: if a finger tap happened that bypassed AppKit event monitors, trigger immediate finger check!
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    uint64_t tDowns = 0, tUps = 0;
    if (readPianoTouchCounts(&tDowns, &tUps)) {
        if (tUps > self.lastTouchUps) {
            self.lastTouchDowns = tDowns;
            self.lastTouchUps = tUps;
            // Only use SysctlTouch fallback to WAKE a hidden keyboard (taps on our own VK panel don't fire bgTouchMonitor).
            if (!self.touchKeyboard.isVisible && (now - self.lastFingerTouchTime) > 0.25) {
                self.lastFingerTouchTime = now;
                self.lastUserTapTime = now;
                logLine(@"SysctlTouch fallback detected: downs=%llu ups=%llu", (unsigned long long)tDowns, (unsigned long long)tUps);
                [self scheduleEvaluationAfter:0.05 reason:@"SysctlTouch" forceShowIfFocused:YES fromFinger:YES isRetry:NO];
                return;
            }
        }
    }

    BOOL suppressed = [self isSuppressedByExternalOrRemoteInput];
    // When suppressed (Mac remote control / external HID / magnetic keyboard):
    // do not auto-open on passive focus changes; only track auto-hide if finger-opened VK loses focus to a non-editable element.
    if (suppressed && !(self.touchKeyboard.isVisible && self.shownByFingerTouch)) return;
    if (self.touchKeyboard.isVisible && self.openedViaHitTestOnly) return;

    AXError err = kAXErrorSuccess;
    AXUIElementRef focusedEl = copyFocusedElement(&err);
    if (focusedEl) {
        pid_t fpid = 0;
        if (AXUIElementGetPid(focusedEl, &fpid) == kAXErrorSuccess && isIgnoredKeyboardPID(fpid)) {
            CFRelease(focusedEl);
            return;
        }
    }

    BOOL same = (focusedEl == NULL && self.lastWatchedFocusedEl == NULL) ||
                (focusedEl != NULL && self.lastWatchedFocusedEl != NULL && CFEqual(focusedEl, self.lastWatchedFocusedEl));
    if (same) {
        if (focusedEl) CFRelease(focusedEl);
        return;
    }

    if (self.lastWatchedFocusedEl) { CFRelease(self.lastWatchedFocusedEl); self.lastWatchedFocusedEl = NULL; }
    if (focusedEl) self.lastWatchedFocusedEl = (AXUIElementRef)CFRetain(focusedEl);

    BOOL editable = NO, singleLine = NO;
    if (focusedEl) {
        editable = isEditableAXElement(focusedEl, &singleLine, 2);
        CFRelease(focusedEl);
    }

    if (editable) {
        self.touchKeyboard.singleLineMode = singleLine;
        if (!suppressed && !self.touchKeyboard.isVisible && (CFAbsoluteTimeGetCurrent() - self.lastReturnHideTime) > 0.8) {
            [self setVirtualKeyboardVisible:YES autoTriggered:YES];
        }
    } else if (self.touchKeyboard.isVisible && (CFAbsoluteTimeGetCurrent() - self.lastShowTime) > 0.55) {
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
    }
}

- (void)scheduleEvaluationAfter:(NSTimeInterval)delay reason:(NSString *)reason forceShowIfFocused:(BOOL)forceShow {
    [self scheduleEvaluationAfter:delay reason:reason forceShowIfFocused:forceShow fromFinger:NO isRetry:NO];
}

- (void)scheduleEvaluationAfter:(NSTimeInterval)delay reason:(NSString *)reason forceShowIfFocused:(BOOL)forceShow fromFinger:(BOOL)fromFinger isRetry:(BOOL)isRetry {
    if (forceShow) self.pendingForceShow = YES;
    if (fromFinger) self.pendingFromFinger = YES;
    BOOL effectiveForce = self.pendingForceShow;
    BOOL effectiveFinger = self.pendingFromFinger;
    [self.pendingEvalTimer invalidate];
    NSDictionary *info = @{
        @"reason": reason ?: @"",
        @"forceShow": @(effectiveForce),
        @"fromFinger": @(effectiveFinger),
        @"isRetry": @(isRetry)
    };
    self.pendingEvalTimer = [NSTimer scheduledTimerWithTimeInterval:delay
                                                             target:self
                                                           selector:@selector(evaluateFocusTimer:)
                                                           userInfo:info
                                                            repeats:NO];
}

- (void)evaluateFocusTimer:(NSTimer *)timer {
    NSDictionary *info = timer.userInfo;
    NSString *reason = info[@"reason"];
    BOOL forceShow = [info[@"forceShow"] boolValue];
    BOOL fromFinger = [info[@"fromFinger"] boolValue];
    BOOL isRetry = [info[@"isRetry"] boolValue];
    self.pendingEvalTimer = nil;
    self.pendingForceShow = NO;
    self.pendingFromFinger = NO;

    // Finger touch on the Pad touchscreen ALWAYS bypasses remote/external keyboard/mouse suppression!
    if (!fromFinger && [self isSuppressedByExternalOrRemoteInput]) {
        if (self.touchKeyboard.isVisible && !self.shownByFingerTouch) {
            [self setVirtualKeyboardVisible:NO autoTriggered:NO];
        }
        return;
    }

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    BOOL justEnabledAX = front ? [self enableManualAccessibilityForPID:front.processIdentifier] : NO;

    AXError err = kAXErrorSuccess;
    AXUIElementRef focusedEl = copyFocusedElement(&err);
    BOOL editable = NO, singleLine = NO, focusedWasEditable = NO;
    NSString *focusedRoleStr = nil;
    NSString *focusedSubStr = nil;
    if (focusedEl) {
        pid_t fpid = 0;
        if (AXUIElementGetPid(focusedEl, &fpid) == kAXErrorSuccess) {
            if (isIgnoredKeyboardPID(fpid)) {
                CFRelease(focusedEl);
                return;
            }
            if ([self enableManualAccessibilityForPID:fpid]) justEnabledAX = YES;
        }
        editable = isEditableAXElement(focusedEl, &singleLine, 6);
        focusedWasEditable = editable;
        if (!editable && fromFinger) {
            focusedRoleStr = copyAXStringAttr(focusedEl, kAXRoleAttribute);
            focusedSubStr = copyAXStringAttr(focusedEl, kAXSubroleAttribute);
        }
        if (self.lastWatchedFocusedEl) CFRelease(self.lastWatchedFocusedEl);
        self.lastWatchedFocusedEl = (AXUIElementRef)CFRetain(focusedEl);
        CFRelease(focusedEl);
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL hasDirectClickPoint = ((self.lastUserTapPoint.x > 1.0 || self.lastUserTapPoint.y > 1.0) &&
                                (now - self.lastDirectPointTime) < 0.8 &&
                                ![reason isEqualToString:@"BgTouch"] &&
                                ![reason isEqualToString:@"SysctlTouch"]);
    BOOL recentTap = (now - self.lastUserTapTime) < 0.7;
    if (!editable && hasDirectClickPoint && (forceShow || recentTap || fromFinger)) {
        AXUIElementRef sysWide = AXUIElementCreateSystemWide();
        AXUIElementSetMessagingTimeout(sysWide, 0.15f);
        AXUIElementRef hitEl = NULL;
        if (AXUIElementCopyElementAtPosition(sysWide, (float)self.lastUserTapPoint.x, (float)self.lastUserTapPoint.y, &hitEl) == kAXErrorSuccess && hitEl) {
            pid_t hpid = 0;
            if (AXUIElementGetPid(hitEl, &hpid) == kAXErrorSuccess) {
                if ([self enableManualAccessibilityForPID:hpid]) justEnabledAX = YES;
            }
            if (isEditableAXElement(hitEl, &singleLine, 6)) {
                editable = YES;
            } else if (forceShow && (isRetry || !fromFinger)) {
                NSString *hr = copyAXStringAttr(hitEl, kAXRoleAttribute);
                NSString *hs = copyAXStringAttr(hitEl, kAXSubroleAttribute);
                logLine(@"Tap eval (%@ finger=%d) at (%.0f,%.0f): focusRole=%@ hitRole=%@ sub=%@ editable=0",
                        reason, fromFinger, self.lastUserTapPoint.x, self.lastUserTapPoint.y,
                        focusedRoleStr ?: @"-", hr ?: @"-", hs ?: @"-");
            }
            CFRelease(hitEl);
        }
        CFRelease(sysWide);
    } else if (!editable && fromFinger && isRetry) {
        logLine(@"Finger eval (%@): front=%@ axErr=%d focusRole=%@ sub=%@ editable=0",
                reason, front.bundleIdentifier ?: @"-", (int)err, focusedRoleStr ?: @"-", focusedSubStr ?: @"-");
    }

    if (editable) {
        self.touchKeyboard.singleLineMode = singleLine;
        if (fromFinger) {
            self.shownByFingerTouch = YES;
            self.openedViaHitTestOnly = !focusedWasEditable;
        }
        if (!fromFinger && !forceShow && !recentTap && (now - self.lastReturnHideTime) < 0.8) return;
        if (!self.touchKeyboard.isVisible && (fromFinger || forceShow || recentTap || ![reason isEqualToString:@"AppActivate"])) {
            [self setVirtualKeyboardVisible:YES autoTriggered:YES];
        }
    } else if (fromFinger && (!isRetry || justEnabledAX)) {
        // Web/React/Electron/Chrome AX wakeup can take 120-200ms after touch-up: do one quick retry!
        [self scheduleEvaluationAfter:(justEnabledAX ? 0.22 : 0.16) reason:reason forceShowIfFocused:forceShow fromFinger:YES isRetry:YES];
    } else if (self.touchKeyboard.isVisible && (now - self.lastShowTime) > 0.35) {
        [self setVirtualKeyboardVisible:NO autoTriggered:NO];
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    if (self.usbHost) [self.usbHost stopAll];
    if (self.usbClient) [self.usbClient stopListening];
    [self stopIMEPoll];
    [self.focusWatchTimer invalidate];
    if (self.lastWatchedFocusedEl) { CFRelease(self.lastWatchedFocusedEl); self.lastWatchedFocusedEl = NULL; }
    [self detachObserver];
    if (self.bgTouchMonitor) [NSEvent removeMonitor:self.bgTouchMonitor];
    if (self.mouseMonitor) [NSEvent removeMonitor:self.mouseMonitor];
    if (self.mouseMoveMonitor) [NSEvent removeMonitor:self.mouseMoveMonitor];
    if (self.addedIter) IOObjectRelease(self.addedIter);
    if (self.removedIter) IOObjectRelease(self.removedIter);
    if (self.notifyPort) IONotificationPortDestroy(self.notifyPort);
}

@end

int main(int argc, const char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        if (isRunningOnPadDevice()) {
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        } else {
            [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        }
        PadLinkAppController *delegate = [[PadLinkAppController alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
