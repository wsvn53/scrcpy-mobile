//
//  ADBMediaDetector.m
//  Scrcpy Remote
//
//  Created by Ethan on 12/22/24.
//

#import "ADBMediaDetector.h"
#import "ADBClient.h"

@implementation ADBMediaDecoder

- (instancetype)initWithMediaType:(NSString *)mediaType decoderName:(NSString *)decoderName {
    self = [super init];
    if (self) {
        _mediaType = [mediaType copy];
        _decoderName = [decoderName copy];
    }
    return self;
}

@end

@implementation ADBMediaEncoder

- (instancetype)initWithMediaType:(NSString *)mediaType encoderName:(NSString *)encoderName {
    self = [super init];
    if (self) {
        _mediaType = [mediaType copy];
        _encoderName = [encoderName copy];
    }
    return self;
}

@end

@implementation ADBMediaDetector {
    NSMutableArray <ADBMediaDecoder *> *_mediaDecoders;
    NSMutableArray <ADBMediaEncoder *> *_mediaEncoders;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _mediaDecoders = [NSMutableArray array];
        _mediaEncoders = [NSMutableArray array];
    }
    return self;
}

- (NSArray<ADBMediaDecoder *> *)mediaDecoders {
    return [_mediaDecoders copy];
}

- (NSArray<ADBMediaEncoder *> *)mediaEncoders {
    return [_mediaEncoders copy];
}

static NSString *ADBMediaNormalizeHost(NSString *rawHost) {
    NSString *trimmed = [rawHost stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *lower = trimmed.lowercaseString;
    if ([lower hasPrefix:@"adb://"]) {
        trimmed = [trimmed substringFromIndex:6];
    } else if ([lower hasPrefix:@"vnc://"]) {
        trimmed = [trimmed substringFromIndex:6];
    }
    trimmed = [trimmed stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // Strip accidental path/query suffix if pasted
    NSRange slash = [trimmed rangeOfString:@"/"];
    if (slash.location != NSNotFound) {
        trimmed = [trimmed substringToIndex:slash.location];
    }
    // Strip outer brackets so we re-bracket consistently for IPv6
    if ([trimmed hasPrefix:@"["] && [trimmed hasSuffix:@"]"] && trimmed.length >= 2) {
        trimmed = [trimmed substringWithRange:NSMakeRange(1, trimmed.length - 2)];
    }
    return trimmed;
}

static NSString *ADBMediaFormatSerial(NSString *host, int port) {
    if ([host containsString:@":"]) {
        return [NSString stringWithFormat:@"[%@]:%d", host, port];
    }
    return [NSString stringWithFormat:@"%@:%d", host, port];
}

static BOOL ADBMediaConnectOutputIndicatesFailure(NSString * _Nullable output) {
    if (!output || output.length == 0) {
        return NO;
    }
    NSString *lower = output.lowercaseString;
    NSArray<NSString *> *failureTokens = @[
        @"failed to connect",
        @"cannot connect",
        @"unable to connect",
        @"connection refused",
        @"cannot resolve",
        @"no route to host",
        @"timed out",
        @"network is unreachable",
        @"failed to authenticate",
        @"unauthorized",
        @"offline",
        @"bad port"
    ];
    for (NSString *token in failureTokens) {
        if ([lower containsString:token]) {
            return YES;
        }
    }
    return NO;
}

static NSString *ADBMediaFriendlyError(NSString * _Nullable output, NSString *fallback) {
    if (!output || output.length == 0) {
        return fallback;
    }
    NSString *lower = output.lowercaseString;
    if ([lower containsString:@"unauthorized"] || [lower containsString:@"failed to authenticate"]) {
        return NSLocalizedString(@"Device authorization required. Please allow USB debugging on the device.", nil);
    }
    if ([lower containsString:@"connection refused"]) {
        return NSLocalizedString(@"Connection refused. Please verify Wireless Debugging is enabled and the host/port are correct.", nil);
    }
    if ([lower containsString:@"cannot resolve"]) {
        return NSLocalizedString(@"Cannot resolve host address. Please check the hostname or IP.", nil);
    }
    if ([lower containsString:@"timed out"] || [lower containsString:@"no route to host"] || [lower containsString:@"network is unreachable"]) {
        return NSLocalizedString(@"Connection timed out. Please verify both devices are on the same network.", nil);
    }
    if ([lower containsString:@"offline"]) {
        return NSLocalizedString(@"Device is offline. Please reconnect Wireless Debugging and try again.", nil);
    }
    if ([lower containsString:@"not found"] || [lower containsString:@"no devices"]) {
        return NSLocalizedString(@"Device not found. Please check the host and port, and ensure the device is connected.", nil);
    }
    return fallback;
}

- (void)detectMediaCodecsForHost:(NSString *)host port:(int)port completion:(void(^)(BOOL success, NSError * _Nullable error))completion {
    NSString *cleanHost = ADBMediaNormalizeHost(host ?: @"");
    if (cleanHost.length == 0 || port < 1 || port > 65535) {
        NSError *error = [NSError errorWithDomain:@"ADBMediaDetectorError"
                                             code:-2
                                         userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"Invalid host or port (1-65535).", nil)}];
        completion(NO, error);
        return;
    }

    ADBClient *adbClient = [ADBClient shared];
    if (![adbClient ensureADBLaunched]) {
        NSError *error = [NSError errorWithDomain:@"ADBMediaDetectorError"
                                             code:-3
                                         userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"ADB service is not ready yet. Please try again in a moment.", nil)}];
        completion(NO, error);
        return;
    }

    NSString *hostPort = ADBMediaFormatSerial(cleanHost, port);

    // First, explicitly establish the ADB connection and validate its outcome before running dumpsys.
    NSArray *connectCommands = @[@"connect", hostPort];
    [adbClient executeADBCommandAsync:connectCommands callback:^(NSString * _Nullable connectOutput, int connectReturnCode) {
        if (connectReturnCode != 0 || ADBMediaConnectOutputIndicatesFailure(connectOutput)) {
            NSString *message = ADBMediaFriendlyError(connectOutput, NSLocalizedString(@"Unable to establish ADB connection before querying encoders.", nil));
            NSError *error = [NSError errorWithDomain:@"ADBMediaDetectorError"
                                                 code:(connectReturnCode != 0 ? connectReturnCode : -4)
                                             userInfo:@{
                                                 NSLocalizedDescriptionKey: message,
                                                 @"ADBOutput": connectOutput ?: @"No output"
                                             }];
            completion(NO, error);
            return;
        }

        NSArray *dumpsysCommands = @[@"-s", hostPort, @"shell", @"dumpsys", @"media.player"];
        [adbClient executeADBCommandAsync:dumpsysCommands callback:^(NSString * _Nullable output, int returnCode) {
            if (returnCode != 0) {
                NSString *message = ADBMediaFriendlyError(output, NSLocalizedString(@"Failed to query media encoders from device.", nil));
                NSError *error = [NSError errorWithDomain:@"ADBMediaDetectorError"
                                                     code:returnCode
                                                 userInfo:@{
                                                     NSLocalizedDescriptionKey: message,
                                                     @"ADBOutput": output ?: @"No output"
                                                 }];
                completion(NO, error);
                return;
            }

            if (!output || output.length == 0) {
                NSError *error = [NSError errorWithDomain:@"ADBMediaDetectorError"
                                                     code:-1
                                                 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"No response from device. Please check your connection and try again.", nil)}];
                completion(NO, error);
                return;
            }

            [self parseMediaCodecsFromOutput:output];
            completion(YES, nil);
        }];
    }];
}

- (void)parseMediaCodecsFromOutput:(NSString *)output {
    NSLog(@"[ADBMediaDetector] Starting parse, clearing existing data. Previous counts - Decoders: %lu, Encoders: %lu", 
          (unsigned long)_mediaDecoders.count, (unsigned long)_mediaEncoders.count);
    
    [_mediaDecoders removeAllObjects];
    [_mediaEncoders removeAllObjects];
    
    NSArray *lines = [output componentsSeparatedByString:@"\n"];
    
    typedef NS_ENUM(NSInteger, ParseState) {
        ParseStateNone,
        ParseStateDecoders,
        ParseStateEncoders
    };
    
    ParseState currentState = ParseStateNone;
    ADBMediaDecoder *currentDecoder = nil;
    ADBMediaEncoder *currentEncoder = nil;
    
    static NSRegularExpression *decoderSectionRegex = nil;
    static NSRegularExpression *encoderSectionRegex = nil;
    static NSRegularExpression *mediaTypeRegex = nil;
    static NSRegularExpression *decoderNameRegex = nil;
    static NSRegularExpression *encoderNameRegex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        decoderSectionRegex = [NSRegularExpression regularExpressionWithPattern:@"Decoder.*media types" options:NSRegularExpressionCaseInsensitive error:nil];
        encoderSectionRegex = [NSRegularExpression regularExpressionWithPattern:@"Encoder.*media types" options:NSRegularExpressionCaseInsensitive error:nil];
        mediaTypeRegex = [NSRegularExpression regularExpressionWithPattern:@"Media type '(.+)'" options:0 error:nil];
        decoderNameRegex = [NSRegularExpression regularExpressionWithPattern:@"Decoder \"(.+)\" supports" options:0 error:nil];
        encoderNameRegex = [NSRegularExpression regularExpressionWithPattern:@"Encoder \"(.+)\" supports" options:0 error:nil];
    });

    for (NSString *line in lines) {
        NSString *trimmedLine = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange lineRange = NSMakeRange(0, trimmedLine.length);

        if ([decoderSectionRegex numberOfMatchesInString:trimmedLine options:0 range:lineRange] > 0) {
            currentState = ParseStateDecoders;
            continue;
        }

        if ([encoderSectionRegex numberOfMatchesInString:trimmedLine options:0 range:lineRange] > 0) {
            currentState = ParseStateEncoders;
            continue;
        }

        if (currentState == ParseStateDecoders) {
            NSTextCheckingResult *mediaTypeMatch = [mediaTypeRegex firstMatchInString:trimmedLine options:0 range:lineRange];
            if (mediaTypeMatch) {
                NSString *mediaType = [trimmedLine substringWithRange:[mediaTypeMatch rangeAtIndex:1]];
                currentDecoder = [[ADBMediaDecoder alloc] initWithMediaType:mediaType decoderName:@""];
                continue;
            }

            NSTextCheckingResult *decoderNameMatch = [decoderNameRegex firstMatchInString:trimmedLine options:0 range:lineRange];
            if (decoderNameMatch && currentDecoder) {
                NSString *decoderName = [trimmedLine substringWithRange:[decoderNameMatch rangeAtIndex:1]];
                currentDecoder.decoderName = decoderName;
                [_mediaDecoders addObject:currentDecoder];
                currentDecoder = nil;
                continue;
            }
        }

        if (currentState == ParseStateEncoders) {
            NSTextCheckingResult *mediaTypeMatch = [mediaTypeRegex firstMatchInString:trimmedLine options:0 range:lineRange];
            if (mediaTypeMatch) {
                NSString *mediaType = [trimmedLine substringWithRange:[mediaTypeMatch rangeAtIndex:1]];
                currentEncoder = [[ADBMediaEncoder alloc] initWithMediaType:mediaType encoderName:@""];
                continue;
            }

            NSTextCheckingResult *encoderNameMatch = [encoderNameRegex firstMatchInString:trimmedLine options:0 range:lineRange];
            if (encoderNameMatch && currentEncoder) {
                NSString *encoderName = [trimmedLine substringWithRange:[encoderNameMatch rangeAtIndex:1]];
                currentEncoder.encoderName = encoderName;
                [_mediaEncoders addObject:currentEncoder];
                currentEncoder = nil;
                continue;
            }
        }
    }
    
    NSLog(@"[ADBMediaDetector] Parse completed. Before final deduplication - Decoders: %lu, Encoders: %lu", 
          (unsigned long)_mediaDecoders.count, (unsigned long)_mediaEncoders.count);
    
    // Final deduplication pass to ensure no duplicates remain
    [self removeDuplicateCodecs];
}

/// Remove duplicate codecs from the arrays to prevent UI duplication issues
- (void)removeDuplicateCodecs {
    // Deduplicate decoders
    NSMutableArray *uniqueDecoders = [NSMutableArray array];
    NSMutableSet *decoderKeys = [NSMutableSet set];
    
    for (ADBMediaDecoder *decoder in _mediaDecoders) {
        NSString *key = [NSString stringWithFormat:@"%@|%@", decoder.decoderName, decoder.mediaType];
        if (![decoderKeys containsObject:key]) {
            [decoderKeys addObject:key];
            [uniqueDecoders addObject:decoder];
        }
    }
    
    [_mediaDecoders removeAllObjects];
    [_mediaDecoders addObjectsFromArray:uniqueDecoders];
    
    // Deduplicate encoders
    NSMutableArray *uniqueEncoders = [NSMutableArray array];
    NSMutableSet *encoderKeys = [NSMutableSet set];
    
    for (ADBMediaEncoder *encoder in _mediaEncoders) {
        NSString *key = [NSString stringWithFormat:@"%@|%@", encoder.encoderName, encoder.mediaType];
        if (![encoderKeys containsObject:key]) {
            [encoderKeys addObject:key];
            [uniqueEncoders addObject:encoder];
        }
    }
    
    [_mediaEncoders removeAllObjects];
    [_mediaEncoders addObjectsFromArray:uniqueEncoders];
    
    NSLog(@"[ADBMediaDetector] After deduplication: %lu decoders, %lu encoders", 
          (unsigned long)_mediaDecoders.count, (unsigned long)_mediaEncoders.count);
}

@end