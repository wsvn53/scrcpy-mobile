// Run on macOS: xcrun clang -fobjc-arc -framework Foundation tests/pin-input.m -o /tmp/scrcpy-pin-tests && /tmp/scrcpy-pin-tests
#import <Foundation/Foundation.h>
#import "../scrcpy-app/ADBClient/PINInput.h"

int main(void) {
    @autoreleasepool {
        for (NSString *invalid in @[@"", @"123", @"12345678901234567", @"１２３４", @"١٢٣٤", @"12 34", @"1234\n", @"1234;id"]) {
            NSCAssert(!ScrcpyIsValidPIN(invalid), @"Reject invalid input");
        }
        NSCAssert(!ScrcpyIsValidPIN(nil), @"Reject missing input");
        NSCAssert(ScrcpyIsValidPIN(@"0000"), @"Accept leading zeros");
        NSCAssert(ScrcpyIsValidPIN(@"1234567890123456"), @"Accept maximum length");

        // ADB only opens and inspects the keypad; adbd logs every `shell <command>` line to logcat.
        NSCAssert(ScrcpyPINOpenPadArguments(@"") == nil && ScrcpyPINPadProbeArguments(@"") == nil, @"Require an explicit target");
        for (NSArray *args in @[ScrcpyPINOpenPadArguments(@"device with spaces;ignored"),
                                ScrcpyPINPadProbeArguments(@"device with spaces;ignored")]) {
            NSCAssert(args.count == 4 && [args[0] isEqual:@"-s"] && [args[1] isEqual:@"device with spaces;ignored"] && [args[2] isEqual:@"shell"], @"Target stays a separate argument");
        }
        NSString *open = ScrcpyPINOpenPadArguments(@"t:5555")[3];
        NSCAssert([open containsString:@"input keyevent 82"] && [open containsString:@"input swipe"], @"MENU alone only raises the fingerprint prompt on Pixel; swipe up for the keypad");

        // The UI dump is judged on the device: adb-mobile feeds shell output to a printf
        // format, so screen text (a notification with "%n") must never come back.
        NSString *probe = ScrcpyPINPadProbeArguments(@"t:5555")[3];
        NSCAssert(![probe containsString:@"cat "], @"Never print the UI dump");
        for (NSString *needle in @[@"keyguard_pin_view", @"key0", @"keyguard_sim_(pin|puk)_view", @"/data/local/tmp/"]) {
            NSCAssert([probe containsString:needle], @"Probe checks %@", needle);
        }
        NSCAssert(ScrcpyPINPadProbeResult(@"SCRCPY_PIN_PAD\n") == 1, @"Keypad confirmed");
        NSCAssert(ScrcpyPINPadProbeResult(@"SCRCPY_NO_PIN_PAD\r\n") == 0, @"Keypad not on screen");
        for (NSString *other in @[@"", @"ERROR: could not get idle state.", @"SCRCPY_PIN_PAD SCRCPY_PIN_PAD", @"xSCRCPY_PIN_PAD"]) {
            NSCAssert(ScrcpyPINPadProbeResult(other) == -1, @"Anything else is a failed probe");
        }
        NSCAssert(ScrcpyPINPadProbeResult(nil) == -1, @"No output is a failed probe");

        // Sessions where the digits would not land on the checked keypad, or would be logged.
        NSCAssert(ScrcpyPINSessionSupported(@[@"scrcpy", @"--keyboard=sdk", @"--display-id=0", @"--verbosity=info", @"-s", @"t:5555"]), @"Default session");
        for (NSArray *args in @[@[@"--raw-key-events"], @[@"--keyboard=uhid"], @[@"--keyboard", @"aoa"], @[@"-K"],
                                @[@"--keyboard=disabled"], @[@"--new-display"], @[@"--new-display=1920x1080"],
                                @[@"--display-id=2"], @[@"--display-id", @"2"], @[@"--verbosity=verbose"],
                                @[@"--verbosity", @"verbose"], @[@"-Vverbose"], @[@"-V", @"verbose"],
                                @[@"--no-control"], @[@"-n"], @[@"--video-source=camera"], @[@"--video-source", @"camera"]]) {
            NSCAssert(!ScrcpyPINSessionSupported([@[@"scrcpy"] arrayByAddingObjectsFromArray:args]), @"Refuse %@", args);
        }

        // Digits go through the scrcpy control socket as text, one static string per digit.
        for (unichar c = '0'; c <= '9'; c++) {
            const char *text = ScrcpyPINDigitText(c);
            NSCAssert(text && text[0] == c && text[1] == '\0', @"One digit per text event");
            NSCAssert(text == ScrcpyPINDigitText(c), @"Static storage: nothing to free or wipe");
        }
        NSCAssert(ScrcpyPINDigitText('a') == NULL && ScrcpyPINDigitText(';') == NULL, @"Digits only");
        puts("PIN input checks passed");
    }
    return 0;
}
