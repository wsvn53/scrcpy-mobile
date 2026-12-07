#ifndef SCRCPY_PIN_INPUT_H
#define SCRCPY_PIN_INPUT_H

#import <Foundation/Foundation.h>

// The PIN itself never goes into an ADB command: adbd logs the command line of
// every `adb shell <command>` to logcat ("adbd service requested ..."). ADB only
// opens and inspects the keypad; the digits travel as scrcpy text events over
// its control socket.

// Keep validation shared by the dialog and the sender.
static inline BOOL ScrcpyIsValidPIN(NSString *pin) {
    if (pin.length < 4 || pin.length > 16) { return NO; }
    NSCharacterSet *nonDigits = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    return [pin rangeOfCharacterFromSet:nonDigits].location == NSNotFound;
}

// Wake the screen and bring up the PIN keypad. On Pixel (Android 17) MENU alone
// only raises the fingerprint prompt (alternate_bouncer); a swipe up from there
// opens the keypad. The swipe is sized from `wm size` (the last line wins, so an
// override size beats the physical one).
static inline NSArray<NSString *> *ScrcpyPINOpenPadArguments(NSString *serial) {
    if (!serial.length) { return nil; }
    NSString *command = @"input keyevent 224; input keyevent 82; sleep 0.7; "
        @"set -- $(wm size | sed -n 's/.*: *\\([0-9]*\\)x\\([0-9]*\\).*/\\1 \\2/p' | tail -n 1); "
        @"input swipe $(($1 / 2)) $(($2 * 4 / 5)) $(($1 / 2)) $(($2 / 4)) 300";
    return @[@"-s", serial, @"shell", command];
}

// Dump the current UI and judge it on the device, printing only a fixed token:
// adb-mobile feeds shell output to a printf format, so screen text (a lock-screen
// notification containing "%n") must never come back. The old dump is removed
// first because uiautomator can exit 0 without writing; /data/local/tmp works
// before the first unlock after a reboot, when /sdcard is not available yet.
// The SIM PIN/PUK screens have the same digit keys; typing the device PIN there
// burns SIM attempts towards a PUK lock.
static inline NSArray<NSString *> *ScrcpyPINPadProbeArguments(NSString *serial) {
    if (!serial.length) { return nil; }
    NSString *command = @"f=/data/local/tmp/scrcpy-pin.xml; rm -f $f && uiautomator dump $f >/dev/null && "
        @"if grep -q 'com.android.systemui:id/keyguard_pin_view\"' $f && grep -q 'com.android.systemui:id/key0\"' $f && "
        @"! grep -qE 'com.android.systemui:id/keyguard_sim_(pin|puk)_view' $f; "
        @"then echo SCRCPY_PIN_PAD; else echo SCRCPY_NO_PIN_PAD; fi; rm -f $f";
    return @[@"-s", serial, @"shell", command];
}

// 1: the device PIN keypad is on screen, 0: it is not, -1: the probe failed.
static inline int ScrcpyPINPadProbeResult(NSString *output) {
    NSString *token = [output stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([token isEqualToString:@"SCRCPY_PIN_PAD"]) { return 1; }
    if ([token isEqualToString:@"SCRCPY_NO_PIN_PAD"]) { return 0; }
    return -1;
}

// Sessions where typed digits would not reach the keypad that was checked, or would
// be logged: digits go as text, which raw key events and the UHID/AOA keyboards drop;
// the keypad is checked on the main display only; verbose scrcpy logs every
// injected text; no control or a camera source takes no input at all.
static inline BOOL ScrcpyPINSessionSupported(NSArray<NSString *> *args) {
    for (NSUInteger i = 0; i < args.count; i++) {
        NSString *arg = args[i];
        NSString *next = i + 1 < args.count ? args[i + 1] : @"";
        NSString *value = nil;
        for (NSString *option in @[@"--keyboard", @"--display-id", @"--verbosity", @"--video-source"]) {
            if ([arg isEqualToString:option]) { value = next; }
            else if ([arg hasPrefix:[option stringByAppendingString:@"="]]) { value = [arg substringFromIndex:option.length + 1]; }
            if (!value) { continue; }
            if ([option isEqualToString:@"--keyboard"] && ![value isEqualToString:@"sdk"]) { return NO; }
            if ([option isEqualToString:@"--display-id"] && ![value isEqualToString:@"0"]) { return NO; }
            if ([option isEqualToString:@"--verbosity"] && [value isEqualToString:@"verbose"]) { return NO; }
            if ([option isEqualToString:@"--video-source"] && [value isEqualToString:@"camera"]) { return NO; }
            value = nil;
        }
        if ([@[@"--raw-key-events", @"-K", @"--no-control", @"-n", @"-Vverbose"] containsObject:arg] ||
            [arg isEqualToString:@"--new-display"] || [arg hasPrefix:@"--new-display="] ||
            ([arg isEqualToString:@"-V"] && [next isEqualToString:@"verbose"])) {
            return NO;
        }
    }
    return YES;
}

// One static string per digit for SDL text events: SDL does not own or free
// them, and no copy of the PIN is left on the heap.
static inline const char *ScrcpyPINDigitText(unichar c) {
    static const char *const digits[] = {"0", "1", "2", "3", "4", "5", "6", "7", "8", "9"};
    return (c >= '0' && c <= '9') ? digits[c - '0'] : NULL;
}

#endif
