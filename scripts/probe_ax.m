// Native x86_64 Objective-C AccessibilityProbe for WhatsApp Desktop.
// Allows verifying WhatsApp Accessibility permissions and AX tree even if Swift CLT is broken.
// Security: Never logs full message bodies; all strings are redacted to length + 2-char prefix.

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>

static NSString *redact(NSString *s) {
    if (!s) return @"";
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (t.length == 0) return @"";
    if (t.length <= 4) return [NSString stringWithFormat:@"<len:%lu>", (unsigned long)t.length];
    return [NSString stringWithFormat:@"%@***<len:%lu>", [t substringToIndex:2], (unsigned long)t.length];
}

static NSString *copyStrAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) return nil;
    NSString *res = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        res = (__bridge_transfer NSString *)val;
    } else if (CFGetTypeID(val) == CFAttributedStringGetTypeID()) {
        NSAttributedString *as = (__bridge_transfer NSAttributedString *)val;
        res = as.string;
    } else {
        CFRelease(val);
    }
    return res;
}

static BOOL copyFrame(AXUIElementRef el, CGRect *outRect) {
    CFTypeRef posVal = NULL, sizeVal = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXPositionAttribute, &posVal) != kAXErrorSuccess) return NO;
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &sizeVal) != kAXErrorSuccess) { CFRelease(posVal); return NO; }
    CGPoint pt = CGPointZero; CGSize sz = CGSizeZero;
    AXValueGetValue(posVal, kAXValueCGPointType, &pt);
    AXValueGetValue(sizeVal, kAXValueCGSizeType, &sz);
    CFRelease(posVal); CFRelease(sizeVal);
    *outRect = CGRectMake(pt.x, pt.y, sz.width, sz.height);
    return YES;
}

static int nodeCount = 0;
static NSMutableDictionary<NSString *, NSNumber *> *roleCounts;
static NSMutableArray<NSString *> *idSamples;
static NSMutableArray<NSString *> *textInputs;
static NSMutableArray<NSString *> *listNodes;
static NSMutableArray<NSString *> *staticTexts;

static void visit(AXUIElementRef el, int depth) {
    if (nodeCount >= 800 || depth > 16) return;
    nodeCount++;

    NSString *role = copyStrAttr(el, kAXRoleAttribute) ?: @"";
    NSString *subrole = copyStrAttr(el, kAXSubroleAttribute) ?: @"";
    NSString *title = copyStrAttr(el, kAXTitleAttribute) ?: @"";
    NSString *desc = copyStrAttr(el, kAXDescriptionAttribute) ?: @"";
    NSString *ident = copyStrAttr(el, kAXIdentifierAttribute) ?: @"";
    NSString *val = copyStrAttr(el, kAXValueAttribute) ?: @"";
    CGRect f = CGRectZero;
    BOOL hasFrame = copyFrame(el, &f);
    NSString *fStr = hasFrame ? [NSString stringWithFormat:@"(%.0f,%.0f,%.0fx%.0f)", f.origin.x, f.origin.y, f.size.width, f.size.height] : @"nil";

    roleCounts[role] = @([roleCounts[role] intValue] + 1);
    if (ident.length > 0 && ![idSamples containsObject:ident] && idSamples.count < 40) {
        [idSamples addObject:ident];
    }
    if ([role isEqualToString:@"AXTextArea"] || [role isEqualToString:@"AXTextField"]) {
        [textInputs addObject:[NSString stringWithFormat:@"d=%d role=%@ sub=%@ id=%@ desc=%@ val=%@ frame=%@", depth, role, subrole, ident, redact(desc), redact(val), fStr]];
    }
    if ([role isEqualToString:@"AXList"] || [role isEqualToString:@"AXTable"] || [role isEqualToString:@"AXOutline"] || [role isEqualToString:@"AXScrollArea"]) {
        [listNodes addObject:[NSString stringWithFormat:@"d=%d role=%@ id=%@ desc=%@ frame=%@", depth, role, ident, redact(desc), fStr]];
    }
    if ([role isEqualToString:@"AXStaticText"] && (val.length > 0 || title.length > 0 || desc.length > 0)) {
        if (staticTexts.count < 30) {
            [staticTexts addObject:[NSString stringWithFormat:@"d=%d id=%@ title=%@ desc=%@ val=%@ frame=%@", depth, ident, redact(title), redact(desc), redact(val), fStr]];
        }
    }

    CFTypeRef kidsRef = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXChildrenAttribute, &kidsRef) == kAXErrorSuccess && kidsRef) {
        NSArray *kids = (__bridge_transfer NSArray *)kidsRef;
        for (id child in kids) {
            if (nodeCount >= 800) break;
            visit((__bridge AXUIElementRef)child, depth + 1);
        }
    }
}

static int observerCount = 0;
static void obsCallback(AXObserverRef observer, AXUIElementRef element, CFStringRef notification, void *refcon) {
    observerCount++;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL prompt = (argc > 1 && strcmp(argv[1], "--prompt") == 0);
        printf("==================================================\n");
        printf("ChatLingo AccessibilityProbe (x86_64 Native)\n");
        printf("==================================================\n");

        NSRunningApplication *wa = nil;
        for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
            if (app.activationPolicy == NSApplicationActivationPolicyRegular) {
                NSString *bid = app.bundleIdentifier.lowercaseString ?: @"";
                NSString *name = app.localizedName.lowercaseString ?: @"";
                if ([bid containsString:@"whatsapp"] || [name containsString:@"whatsapp"]) {
                    wa = app; break;
                }
            }
        }
        if (!wa) {
            printf("[1] Running WhatsApp: NO (Please open WhatsApp Desktop)\n");
            return 0;
        }
        printf("[1] Running WhatsApp: YES\n");
        printf("    Bundle ID : %s\n", wa.bundleIdentifier.UTF8String);
        printf("    Name      : %s\n", wa.localizedName.UTF8String);
        printf("    PID       : %d\n", wa.processIdentifier);

        NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @(prompt) };
        Boolean trusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
        printf("[2] AXIsProcessTrusted(): %s\n", trusted ? "YES" : "NO");

        AXUIElementRef appEl = AXUIElementCreateApplication(wa.processIdentifier);
        CFTypeRef winRef = NULL;
        AXError winErr = AXUIElementCopyAttributeValue(appEl, kAXMainWindowAttribute, &winRef);
        if (winErr != kAXErrorSuccess || !winRef) {
            CFTypeRef winsRef = NULL;
            AXError winsErr = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute, &winsRef);
            if (winsErr == kAXErrorSuccess && winsRef) {
                NSArray *wins = (__bridge_transfer NSArray *)winsRef;
                if (wins.count > 0) winRef = CFRetain((__bridge CFTypeRef)wins[0]);
            } else {
                printf("[3] MainWindow AXError=%d, Windows AXError=%d\n", (int)winErr, (int)winsErr);
            }
        }
        if (!winRef) {
            printf("[3] Could not obtain WhatsApp window. Grant Accessibility permission and retry.\n");
            CFRelease(appEl);
            return 0;
        }

        AXUIElementRef win = (AXUIElementRef)winRef;
        CGRect wf = CGRectZero;
        copyFrame(win, &wf);
        NSString *wTitle = copyStrAttr(win, kAXTitleAttribute) ?: @"(none)";
        printf("[3] Window FOUND: title=%s frame=(%.0f,%.0f,%.0fx%.0f)\n", redact(wTitle).UTF8String, wf.origin.x, wf.origin.y, wf.size.width, wf.size.height);

        roleCounts = [NSMutableDictionary new];
        idSamples = [NSMutableArray new];
        textInputs = [NSMutableArray new];
        listNodes = [NSMutableArray new];
        staticTexts = [NSMutableArray new];

        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
        visit(win, 0);
        double elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
        printf("[4] Traversed %d nodes in %.1f ms\n", nodeCount, elapsedMs);

        printf("    Role counts:\n");
        for (NSString *k in roleCounts) printf("      - %s: %d\n", k.UTF8String, [roleCounts[k] intValue]);
        printf("    Identifiers (%lu):\n", (unsigned long)idSamples.count);
        for (NSString *s in idSamples) printf("      - %s\n", s.UTF8String);
        printf("    TextInputs (%lu):\n", (unsigned long)textInputs.count);
        for (NSString *s in textInputs) printf("      - %s\n", s.UTF8String);
        printf("    Lists/Tables/ScrollAreas (%lu):\n", (unsigned long)listNodes.count);
        for (NSString *s in listNodes) printf("      - %s\n", s.UTF8String);
        printf("    StaticText samples (%lu):\n", (unsigned long)staticTexts.count);
        for (NSString *s in staticTexts) printf("      - %s\n", s.UTF8String);

        AXObserverRef obs = NULL;
        AXError obsErr = AXObserverCreate(wa.processIdentifier, obsCallback, &obs);
        printf("[5] AXObserverCreate AXError=%d\n", (int)obsErr);
        if (obsErr == kAXErrorSuccess && obs) {
            AXError e1 = AXObserverAddNotification(obs, appEl, kAXValueChangedNotification, NULL);
            AXError e2 = AXObserverAddNotification(obs, appEl, kAXCreatedNotification, NULL);
            AXError e3 = AXObserverAddNotification(obs, appEl, kAXTitleChangedNotification, NULL);
            printf("    AddNotification: ValueChanged=%d Created=%d TitleChanged=%d\n", (int)e1, (int)e2, (int)e3);
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.5, false);
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
            printf("    Events received in 1.5s: %d\n", observerCount);
            CFRelease(obs);
        }

        CFRelease(win);
        CFRelease(appEl);
    }
    return 0;
}
