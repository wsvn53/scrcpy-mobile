//
//  ADBClient.m
//  Scrcpy Remote
//
//  Created by Ethan on 12/16/24.
//

#import "ADBClient.h"
#import "adb_public.h"
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <poll.h>
#import <sys/socket.h>
#import <netinet/in.h>

// C++-exception-safe wrapper around adb_commandline_porting. Defined in
// porting/src/adb-safe-porting.cpp; catches std::system_error from
// std::thread::join() inside adb_server_cleanup → kick_all_transports →
// ReconnectHandler::Stop so a failed worker join no longer SIGABRTs the app.
extern int adb_commandline_porting_safe(char **output_buffer,
                                         size_t *output_buffer_size,
                                         int argc,
                                         const char **argv);

// Hot-rebinds or relaunches the local ADB smartsocket when iOS/iPadOS reclaims
// backgrounded listening sockets (defined in ADBDaemonRecovery.mm).
extern int adb_recover_local_daemon_on_port(int port);

#define kADBConnectStatusUpdated    @"ADBConnectStatusUpdated"

void adb_connect_status_updated(const char *serial, const char *status)
{
    if (serial == NULL || status == NULL) {
        return;
    }
    NSString *serialStr = [NSString stringWithUTF8String:serial] ?: @"";
    NSString *statusStr = [NSString stringWithUTF8String:status] ?: @"";
    NSLog(@"ADB Connect status updated: %@, %@", serialStr, statusStr);
    // Post Notification
    [[NSNotificationCenter defaultCenter] postNotificationName:kADBConnectStatusUpdated object:nil userInfo:@{
        @"serial": serialStr,
        @"status": statusStr
    }];
}

@implementation ADBDevice

- (instancetype)initWith:(NSString *)deviceLine
{
    self = [super init];
    if (self) {
        // Skip "List of devices attached"
        if ([deviceLine.lowercaseString isEqualToString:@"list of devices attached"]) { return nil; }
        // Device line format: "19071FDA600789    device"
        NSArray <NSString *> *components = [deviceLine componentsSeparatedByString:@"\t"];
        if (components.count != 2) { return nil; }
        self.serial = components[0];
        self.statusText = components[1];
    }
    return self;
}

- (void)setStatusText:(NSString *)statusText
{
    _statusText = statusText;
    _status = [self.class statusFromText:statusText];
}

+ (ADBDeviceStatus)statusFromText:(NSString *)text
{
    if ([text isEqualToString:@"device"]) {
        return ADBDeviceStatusDevice;
    }
    if ([text isEqualToString:@"offline"]) {
        return ADBDeviceStatusOffline;
    }
    if ([text isEqualToString:@"unauthorized"]) {
        return ADBDeviceStatusUnauthorized;
    }
    if ([text isEqualToString:@"recovery"]) {
        return ADBDeviceStatusRecovery;
    }
    if ([text isEqualToString:@"bootloader"]) {
        return ADBDeviceStatusBootloader;
    }
    return ADBDeviceStatusUnknown;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@: %@, %@", [super description], self.serial, self.statusText];
}

@end

@interface ADBClient ()

@property (nonatomic, strong)   NSMutableArray <ADBDevice *> *devicesInternal;
@property (nonatomic, strong)   NSRecursiveLock *commandLock;
@property (nonatomic, strong)   NSLock *stateLock;
@property (nonatomic, strong)   dispatch_queue_t statusUpdateQueue;
@property (nonatomic, assign)   BOOL statusUpdateScheduled;
@property (nonatomic, assign)   BOOL observersInstalled;
@property (nonatomic, assign)   CFAbsoluteTime lastRecoveryAttemptTime;
@property (nonatomic, assign)   BOOL isADBLaunchedInternal;
@property (nonatomic, assign)   int listenPortInternal;

@end

// Keep persistent C strings for C APIs that may retain raw `const char*` pointers.
static NSString *g_persistentServerPortString = nil;
static NSString *g_persistentHomeString = nil;

@implementation ADBClient

+ (instancetype)shared
{
    static ADBClient *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[ADBClient alloc] init];
    });
    return shared;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _commandLock = [[NSRecursiveLock alloc] init];
        _stateLock = [[NSLock alloc] init];
        _statusUpdateQueue = dispatch_queue_create("com.scrcpy.remote.adb.status-update", DISPATCH_QUEUE_SERIAL);
        [self setup];
    }
    return self;
}

- (BOOL)isADBLaunched
{
    [self.stateLock lock];
    BOOL launched = _isADBLaunchedInternal;
    [self.stateLock unlock];
    return launched;
}

- (void)setADBLaunchedFlag:(BOOL)launched
{
    [self.stateLock lock];
    _isADBLaunchedInternal = launched;
    [self.stateLock unlock];
}

- (int)listenPort
{
    [self.stateLock lock];
    int port = _listenPortInternal;
    [self.stateLock unlock];
    return port;
}

- (void)setListenPortValue:(int)port
{
    [self.stateLock lock];
    _listenPortInternal = port;
    [self.stateLock unlock];
}

- (BOOL)ensureADBLaunched
{
    [self.commandLock lock];
    @try {
        if ([self isADBLaunched]) {
            if ([self isLocalADBDaemonAlive]) {
                return YES;
            }
            // Retry once after short settle in case the device is waking from suspension
            usleep(80000);
            if ([self isLocalADBDaemonAlive]) {
                return YES;
            }
            NSLog(@"⚠️ [ADBClient] Local ADB daemon on port %d is not responding; recovering...", [self listenPort]);
            return [self recoverLocalADBDaemonIfNeeded];
        }
        [self setup];
        return [self isADBLaunched];
    } @finally {
        [self.commandLock unlock];
    }
}

- (BOOL)isLocalADBDaemonAlive
{
    int port = [self listenPort];
    if (port <= 0 || port > 65535) {
        return NO;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return NO;
    }

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    BOOL alive = NO;
    int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (rc == 0) {
        alive = YES;
    } else if (errno == EINPROGRESS) {
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        pfd.revents = 0;
        int pollRC = 0;
        do {
            pollRC = poll(&pfd, 1, 400);
        } while (pollRC < 0 && errno == EINTR);
        if (pollRC > 0 && (pfd.revents & POLLOUT)) {
            int soErr = 0;
            socklen_t len = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0) {
                alive = YES;
            }
        }
    }

    close(fd);
    return alive;
}

- (int)findAvailablePortPreferring:(int)preferredPort
{
    NSMutableArray<NSNumber *> *candidates = [NSMutableArray arrayWithCapacity:33];
    if (preferredPort >= 25037 && preferredPort < 25037 + 32) {
        [candidates addObject:@(preferredPort)];
    }
    for (int i = 0; i < 32; i++) {
        int port = 25037 + i;
        if (port != preferredPort) {
            [candidates addObject:@(port)];
        }
    }

    for (NSNumber *num in candidates) {
        int port = num.intValue;
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = htons((uint16_t)port);
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) { continue; }
        int reuse = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
        BOOL ok = (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
        close(fd);
        if (ok) {
            return port;
        }
    }
    return preferredPort > 0 ? preferredPort : 25037;
}

- (void)applyServerPortSpec:(int)port
{
    [self setListenPortValue:port];
    [self.stateLock lock];
    g_persistentServerPortString = [NSString stringWithFormat:@"%d", port];
    const char *cStr = g_persistentServerPortString.UTF8String;
    [self.stateLock unlock];
    adb_set_server_port(cStr);
}

- (BOOL)recoverLocalADBDaemonIfNeeded
{
    [self.commandLock lock];
    @try {
        if (![self isADBLaunched]) {
            [self setup];
            return [self isADBLaunched];
        }
        if ([self isLocalADBDaemonAlive]) {
            return YES;
        }

        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - _lastRecoveryAttemptTime < 3.0) {
            return [self isLocalADBDaemonAlive];
        }
        _lastRecoveryAttemptTime = now;

        int currentPort = [self listenPort];
        int targetPort = [self findAvailablePortPreferring:currentPort];
        NSLog(@"🔄 [ADBClient] Recovering reclaimed local ADB daemon on port %d (prev=%d)...", targetPort, currentPort);
        int rc = adb_recover_local_daemon_on_port(targetPort);
        if (rc == 0) {
            [self applyServerPortSpec:targetPort];
            if ([self isLocalADBDaemonAlive]) {
                NSLog(@"✅ [ADBClient] Local ADB daemon recovered and listening on tcp:%d", targetPort);
                return YES;
            }
        }

        // If preferred port failed (e.g. TIME_WAIT/in-use), try next available port once.
        int fallbackPort = [self findAvailablePortPreferring:(targetPort == 25037 ? 25038 : 25037)];
        if (fallbackPort != targetPort) {
            NSLog(@"🔄 [ADBClient] Retrying local ADB daemon recovery on fallback port %d...", fallbackPort);
            if (adb_recover_local_daemon_on_port(fallbackPort) == 0) {
                [self applyServerPortSpec:fallbackPort];
                if ([self isLocalADBDaemonAlive]) {
                    NSLog(@"✅ [ADBClient] Local ADB daemon recovered on fallback tcp:%d", fallbackPort);
                    return YES;
                }
            }
        }

        NSLog(@"❌ [ADBClient] Failed to recover local ADB daemon");
        return NO;
    } @finally {
        [self.commandLock unlock];
    }
}

- (void)onApplicationWillEnterForeground:(NSNotification *)notification
{
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        if (![self isADBLaunched]) {
            return;
        }
        if ([self isLocalADBDaemonAlive]) {
            return;
        }
        // Wait briefly for iOS socket subsystem to settle after wake before tearing down smartsockets.
        usleep(120000);
        if (![self isLocalADBDaemonAlive]) {
            NSLog(@"🌅 [ADBClient] App returned to foreground with dead local ADB daemon; auto-recovering...");
            [self recoverLocalADBDaemonIfNeeded];
        }
    });
}

+ (NSString *)lossyUTF8StringFromBytes:(const char *)bytes length:(size_t)length
{
    if (bytes == NULL || length == 0) {
        return @"";
    }

    // Fast path: valid UTF-8 data decodes directly with zero extra copies.
    NSString *direct = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (direct != nil) {
        return direct;
    }

    // Fallback: sanitize stray invalid UTF-8 bytes (e.g. un-terminated chunk tail
    // bytes from adb-mobile ShellProtocol capture_printf) into U+FFFD so valid
    // ASCII / CJK payloads are never discarded as nil.
    const uint8_t *src = (const uint8_t *)bytes;
    NSMutableData *cleaned = [NSMutableData dataWithCapacity:length + 16];
    static const uint8_t kReplacementUTF8[3] = {0xEF, 0xBF, 0xBD};

    size_t i = 0;
    while (i < length) {
        uint8_t c = src[i];
        if (c == 0x00) {
            i++;
            continue;
        }
        if (c < 0x80) {
            [cleaned appendBytes:&c length:1];
            i++;
        } else if ((c & 0xE0) == 0xC0 && i + 1 < length) {
            uint8_t c1 = src[i + 1];
            uint32_t cp = ((uint32_t)(c & 0x1F) << 6) | (uint32_t)(c1 & 0x3F);
            if ((c1 & 0xC0) == 0x80 && cp >= 0x80) {
                [cleaned appendBytes:src + i length:2];
                i += 2;
            } else {
                [cleaned appendBytes:kReplacementUTF8 length:3];
                i++;
            }
        } else if ((c & 0xF0) == 0xE0 && i + 2 < length) {
            uint8_t c1 = src[i + 1];
            uint8_t c2 = src[i + 2];
            uint32_t cp = ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)(c1 & 0x3F) << 6) | (uint32_t)(c2 & 0x3F);
            if ((c1 & 0xC0) == 0x80 && (c2 & 0xC0) == 0x80 && cp >= 0x800 && !(cp >= 0xD800 && cp <= 0xDFFF)) {
                [cleaned appendBytes:src + i length:3];
                i += 3;
            } else {
                [cleaned appendBytes:kReplacementUTF8 length:3];
                i++;
            }
        } else if ((c & 0xF8) == 0xF0 && i + 3 < length) {
            uint8_t c1 = src[i + 1];
            uint8_t c2 = src[i + 2];
            uint8_t c3 = src[i + 3];
            uint32_t cp = ((uint32_t)(c & 0x07) << 18) | ((uint32_t)(c1 & 0x3F) << 12) | ((uint32_t)(c2 & 0x3F) << 6) | (uint32_t)(c3 & 0x3F);
            if ((c1 & 0xC0) == 0x80 && (c2 & 0xC0) == 0x80 && (c3 & 0xC0) == 0x80 && cp >= 0x10000 && cp <= 0x10FFFF) {
                [cleaned appendBytes:src + i length:4];
                i += 4;
            } else {
                [cleaned appendBytes:kReplacementUTF8 length:3];
                i++;
            }
        } else {
            [cleaned appendBytes:kReplacementUTF8 length:3];
            i++;
        }
    }

    NSString *decoded = [[NSString alloc] initWithData:cleaned encoding:NSUTF8StringEncoding];
    return decoded ?: @"";
}

- (void)setup
{
    // Time to profile adb start up
    NSDate *start = [NSDate date];
    
    // Observe Notifications once
    if (!_observersInstalled) {
        _observersInstalled = YES;
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(adbConnectStatusUpdated:)
                                                     name:kADBConnectStatusUpdated
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onApplicationWillEnterForeground:)
                                                     name:UIApplicationWillEnterForegroundNotification
                                                   object:nil];
    }
    
    // Enable verbose trace
    // adb_enable_trace();

    // Find an available loopback port in range [25037, 25037 + 32)
    NSLog(@"Find an available port in range [25037, 25037 + 32)");
    for (int i = 0; i < 32; i++) {
        int port = 25037 + i;
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = htons((uint16_t)port);
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            NSLog(@"Check socket failed on port: %d, errno: %d", port, errno);
            continue;
        }
        int reuse = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
            NSLog(@"Check bind failed on port: %d, errno: %d", port, errno);
            close(fd);
            continue;
        }
        close(fd);
        [self applyServerPortSpec:port];
        NSLog(@"ADB Client port set to port: %d", port);
        break;
    }

    // Setup ADB home directory
    [self setupADBHomeDirectory];

    int returnCode = -1;
    NSString *output = [self executeADBCommandUnderlying:@[@"devices"] returnCode:&returnCode];
    if (returnCode != 0) {
        // Setup adb failed
        NSLog(@"❌ ADB Client setup failed: test `adb devices` command failed!");
        return;
    }
    NSLog(@"ADB Client setup success, output: %@", output);
    
    // Mark as launched
    [self setADBLaunchedFlag:YES];

    // Time to profile adb start up
    NSDate *end = [NSDate date];
    NSLog(@"ADB Client setup time: %f", [end timeIntervalSinceDate:start]);
}

- (void)setupADBHomeDirectory
{
    NSString *adbHome = [self getADBHomeDirectory];
    [self.stateLock lock];
    g_persistentHomeString = [adbHome copy];
    const char *homeCStr = g_persistentHomeString.UTF8String;
    [self.stateLock unlock];
    adb_set_home(homeCStr);
    NSLog(@"ADB home directory set to: %@", adbHome);
}

- (NSString *)executeADBCommandUnderlying:(NSArray <NSString *>*)commands returnCode:(int*)returnCode allowRecovery:(BOOL)allowRecovery
{
    [self.commandLock lock];
    @try {
        char *output = NULL;
        size_t output_size = 0;

        // Keep strong NSString copies alive for the duration of the C call so UTF8String pointers remain valid.
        NSMutableArray<NSString *> *stringArgs = [NSMutableArray arrayWithCapacity:commands.count];
        const char **argv = (const char **)malloc(sizeof(char *) * MAX(commands.count, (NSUInteger)1));
        for (NSUInteger i = 0; i < commands.count; i++) {
            NSString *argStr = [NSString stringWithFormat:@"%@", commands[i]];
            [stringArgs addObject:argStr];
            argv[i] = argStr.UTF8String;
        }

        int ret = adb_commandline_porting_safe(&output, &output_size, (int)commands.count, argv);
        free(argv);

        if (returnCode) { *returnCode = ret; }

        NSString *resultString = @"";
        if (output != NULL) {
            size_t safeLength = output_size > 0 ? output_size : strlen(output);
            resultString = [self.class lossyUTF8StringFromBytes:output length:safeLength];
            free(output);
            output = NULL;
        }

        NSLog(@"> adb_commandline_porting [%@]\n> return code: %d\n> output length: %lu",
              [commands componentsJoinedByString:@" "], ret, (unsigned long)resultString.length);

        // Only recover & retry when failure clearly indicates a reclaimed/dead local smartsocket;
        // never tear down a live daemon because an unrelated remote device is offline or refused.
        BOOL looksLikeDeadDaemon = ([resultString containsString:@"cannot connect to daemon"] ||
                                    [resultString containsString:@"daemon still not running"]);
        if (ret != 0 && allowRecovery && [self isADBLaunched] && looksLikeDeadDaemon && ![self isLocalADBDaemonAlive]) {
            NSLog(@"🔄 [ADBClient] Command [%@] failed with dead local daemon; recovering and retrying once...",
                  [commands componentsJoinedByString:@" "]);
            if ([self recoverLocalADBDaemonIfNeeded]) {
                return [self executeADBCommandUnderlying:commands returnCode:returnCode allowRecovery:NO];
            }
        }

        // Special for connect and disconnect commands, we need to update devices after executed
        if (commands.count > 0 && [@[@"connect", @"disconnect"] containsObject:commands[0]]) {
            [self updateDevices];
        }

        return resultString;
    } @finally {
        [self.commandLock unlock];
    }
}

- (NSString *)executeADBCommandUnderlying:(NSArray <NSString *>*)commands returnCode:(int*)returnCode
{
    return [self executeADBCommandUnderlying:commands returnCode:returnCode allowRecovery:YES];
}

- (NSString *)executeADBCommand:(NSArray <NSString *>*)commands returnCode:(int * __nullable)returnCode
{
    if (![self ensureADBLaunched]) {
        NSLog(@"❌ ADB Client not launched yet!");
        if (returnCode) { *returnCode = -1; }
        return nil;
    }
    return [self executeADBCommandUnderlying:commands returnCode:returnCode allowRecovery:YES];
}

- (void)executeADBCommandAsync:(NSArray<NSString *> *)commands callback:(ADBClientCallback)callback
{
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        if (![self ensureADBLaunched]) {
            NSLog(@"❌ ADB Client not launched yet!");
            if (callback) { callback(nil, -1); }
            return;
        }
        int returnCode = -1;
        NSString *output = [self executeADBCommand:commands returnCode:&returnCode];
        if (callback) { callback(output, returnCode); }
    });
}

- (void)pairDeviceWithHost:(NSString *)host
                      port:(NSInteger)port
               pairingCode:(NSString *)pairingCode
                completion:(ADBClientCallback)completion
{
    NSString *trimmedHost = [host stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *trimmedCode = [pairingCode stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (trimmedHost.length == 0 || port <= 0 || port > 65535 || trimmedCode.length == 0) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@"Failed: Invalid pairing host, port, or code.", -1);
            });
        }
        return;
    }

    // Wrap raw IPv6 literals in brackets for `adb pair [ipv6]:port code`
    NSString *formattedHost = trimmedHost;
    if ([trimmedHost containsString:@":"] && ![trimmedHost hasPrefix:@"["]) {
        formattedHost = [NSString stringWithFormat:@"[%@]", trimmedHost];
    }
    NSString *address = [NSString stringWithFormat:@"%@:%ld", formattedHost, (long)port];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        if (![self ensureADBLaunched]) {
            NSLog(@"❌ [ADBClient] Pair aborted: ADB server failed to launch");
            if (completion) {
                completion(@"Failed: ADB service is not ready.", -1);
            }
            return;
        }

        // Ensure RSA key pair exists so wireless TLS pairing has persistent credentials
        if (![self adbKeyPairExists]) {
            NSLog(@"🔑 [ADBClient] No ADB key pair found before pairing; generating new key pair...");
            [self generateNewADBKeyPair];
        }

        int returnCode = -1;
        NSString *output = [self executeADBCommand:@[@"pair", address, trimmedCode] returnCode:&returnCode];
        NSLog(@"🔐 [ADBClient] Pair result for %@ (code=%d): %@", address, returnCode, output ?: @"");
        if (completion) {
            completion(output, returnCode);
        }
    });
}

#pragma mark - Getter & Setter

- (NSArray<ADBDevice *> *)adbDevices
{
    [self.stateLock lock];
    NSArray<ADBDevice *> *copy = [self.devicesInternal copy] ?: @[];
    [self.stateLock unlock];
    return copy;
}

- (NSMutableArray<ADBDevice *> *)devicesInternal
{
    if (!_devicesInternal) {
        _devicesInternal = [NSMutableArray array];
    }
    return _devicesInternal;
}

#pragma mark - ADB Key Management

- (NSString *)getADBHomeDirectory
{
    NSArray <NSString *> *documentPaths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return documentPaths.lastObject;
}

- (NSString *)getADBAndroidDirectory
{
    NSString *adbHome = [self getADBHomeDirectory];
    return [adbHome stringByAppendingPathComponent:@".android"];
}

- (BOOL)ensureADBAndroidDirectoryExists
{
    NSString *androidDir = [self getADBAndroidDirectory];
    NSFileManager *fileManager = [NSFileManager defaultManager];
    
    if (![fileManager fileExistsAtPath:androidDir]) {
        NSError *error;
        BOOL success = [fileManager createDirectoryAtPath:androidDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:&error];
        if (!success) {
            NSLog(@"Error creating .android directory: %@", error.localizedDescription);
            return NO;
        }
        NSLog(@"Created .android directory at: %@", androidDir);
    }
    return YES;
}

- (NSString *)readADBPrivateKey
{
    NSString *keyPath = [[self getADBAndroidDirectory] stringByAppendingPathComponent:@"adbkey"];
    NSError *error;
    NSString *content = [NSString stringWithContentsOfFile:keyPath encoding:NSUTF8StringEncoding error:&error];
    if (error) {
        NSLog(@"Error reading ADB private key: %@", error.localizedDescription);
        return nil;
    }
    return content;
}

- (NSString *)readADBPublicKey
{
    NSString *keyPath = [[self getADBAndroidDirectory] stringByAppendingPathComponent:@"adbkey.pub"];
    NSError *error;
    NSString *content = [NSString stringWithContentsOfFile:keyPath encoding:NSUTF8StringEncoding error:&error];
    if (error) {
        NSLog(@"Error reading ADB public key: %@", error.localizedDescription);
        return nil;
    }
    return content;
}

- (BOOL)writeADBPrivateKey:(NSString *)privateKey
{
    if (!privateKey || privateKey.length == 0) {
        NSLog(@"Error: Private key content is empty");
        return NO;
    }
    
    // Ensure .android directory exists
    if (![self ensureADBAndroidDirectoryExists]) {
        return NO;
    }
    
    NSString *keyPath = [[self getADBAndroidDirectory] stringByAppendingPathComponent:@"adbkey"];
    NSError *error;
    BOOL success = [privateKey writeToFile:keyPath atomically:YES encoding:NSUTF8StringEncoding error:&error];
    if (!success) {
        NSLog(@"Error writing ADB private key: %@", error.localizedDescription);
        return NO;
    }
    
    // Set proper file permissions (0600 - read/write for owner only)
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSDictionary *attributes = @{NSFilePosixPermissions: @(0600)};
    [fileManager setAttributes:attributes ofItemAtPath:keyPath error:&error];
    if (error) {
        NSLog(@"Warning: Could not set file permissions for private key: %@", error.localizedDescription);
    }
    
    NSLog(@"ADB private key saved successfully to: %@", keyPath);
    return YES;
}

- (BOOL)writeADBPublicKey:(NSString *)publicKey
{
    if (!publicKey || publicKey.length == 0) {
        NSLog(@"Error: Public key content is empty");
        return NO;
    }
    
    // Ensure .android directory exists
    if (![self ensureADBAndroidDirectoryExists]) {
        return NO;
    }
    
    NSString *keyPath = [[self getADBAndroidDirectory] stringByAppendingPathComponent:@"adbkey.pub"];
    NSError *error;
    BOOL success = [publicKey writeToFile:keyPath atomically:YES encoding:NSUTF8StringEncoding error:&error];
    if (!success) {
        NSLog(@"Error writing ADB public key: %@", error.localizedDescription);
        return NO;
    }
    
    // Set proper file permissions (0644 - read/write for owner, read for others)
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSDictionary *attributes = @{NSFilePosixPermissions: @(0644)};
    [fileManager setAttributes:attributes ofItemAtPath:keyPath error:&error];
    if (error) {
        NSLog(@"Warning: Could not set file permissions for public key: %@", error.localizedDescription);
    }
    
    NSLog(@"ADB public key saved successfully to: %@", keyPath);
    return YES;
}

- (BOOL)generateNewADBKeyPair
{
    // Ensure .android directory exists before generating keys
    if (![self ensureADBAndroidDirectoryExists]) {
        return NO;
    }
    
    // Execute ADB keygen command to generate new key pair
    // The keygen command should create keys in the .android subdirectory
    NSString *androidDir = [self getADBAndroidDirectory];
    int returnCode = -1;
    NSString *output = [self executeADBCommandUnderlying:@[@"keygen", [androidDir stringByAppendingString:@"/adbkey"]] returnCode:&returnCode];
    
    if (returnCode == 0) {
        NSLog(@"ADB key pair generated successfully: %@", output);
        return YES;
    } else {
        NSLog(@"Failed to generate ADB key pair. Return code: %d, Output: %@", returnCode, output);
        return NO;
    }
}

- (BOOL)exportADBKeysToDirectory:(NSString *)directoryPath
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error;
    
    // Ensure destination directory exists
    if (![fileManager fileExistsAtPath:directoryPath]) {
        BOOL created = [fileManager createDirectoryAtPath:directoryPath withIntermediateDirectories:YES attributes:nil error:&error];
        if (!created) {
            NSLog(@"Error creating export directory: %@", error.localizedDescription);
            return NO;
        }
    }
    
    NSString *androidDir = [self getADBAndroidDirectory];
    NSString *privateKeySource = [androidDir stringByAppendingPathComponent:@"adbkey"];
    NSString *publicKeySource = [androidDir stringByAppendingPathComponent:@"adbkey.pub"];
    
    NSString *privateKeyDest = [directoryPath stringByAppendingPathComponent:@"adbkey"];
    NSString *publicKeyDest = [directoryPath stringByAppendingPathComponent:@"adbkey.pub"];
    
    // Export private key
    if ([fileManager fileExistsAtPath:privateKeySource]) {
        BOOL success = [fileManager copyItemAtPath:privateKeySource toPath:privateKeyDest error:&error];
        if (!success) {
            NSLog(@"Error exporting private key: %@", error.localizedDescription);
            return NO;
        }
    } else {
        NSLog(@"Private key file does not exist at: %@", privateKeySource);
        return NO;
    }
    
    // Export public key
    if ([fileManager fileExistsAtPath:publicKeySource]) {
        BOOL success = [fileManager copyItemAtPath:publicKeySource toPath:publicKeyDest error:&error];
        if (!success) {
            NSLog(@"Error exporting public key: %@", error.localizedDescription);
            return NO;
        }
    } else {
        NSLog(@"Public key file does not exist at: %@", publicKeySource);
        return NO;
    }
    
    NSLog(@"ADB keys exported successfully to: %@", directoryPath);
    return YES;
}

- (BOOL)importADBKeysFromDirectory:(NSString *)directoryPath
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error;

    NSString *privateKeySource = [directoryPath stringByAppendingPathComponent:@"adbkey"];
    NSString *publicKeySource = [directoryPath stringByAppendingPathComponent:@"adbkey.pub"];

    // Check if both key files exist in source directory
    if (![fileManager fileExistsAtPath:privateKeySource]) {
        NSLog(@"Private key file does not exist at: %@", privateKeySource);
        return NO;
    }

    if (![fileManager fileExistsAtPath:publicKeySource]) {
        NSLog(@"Public key file does not exist at: %@", publicKeySource);
        return NO;
    }

    // Ensure .android directory exists
    if (![self ensureADBAndroidDirectoryExists]) {
        return NO;
    }

    NSString *androidDir = [self getADBAndroidDirectory];
    NSString *privateKeyDest = [androidDir stringByAppendingPathComponent:@"adbkey"];
    NSString *publicKeyDest = [androidDir stringByAppendingPathComponent:@"adbkey.pub"];

    // Remove existing keys if present
    if ([fileManager fileExistsAtPath:privateKeyDest]) {
        [fileManager removeItemAtPath:privateKeyDest error:&error];
        if (error) {
            NSLog(@"Error removing existing private key: %@", error.localizedDescription);
            return NO;
        }
    }

    if ([fileManager fileExistsAtPath:publicKeyDest]) {
        [fileManager removeItemAtPath:publicKeyDest error:&error];
        if (error) {
            NSLog(@"Error removing existing public key: %@", error.localizedDescription);
            return NO;
        }
    }

    // Import private key
    BOOL success = [fileManager copyItemAtPath:privateKeySource toPath:privateKeyDest error:&error];
    if (!success) {
        NSLog(@"Error importing private key: %@", error.localizedDescription);
        return NO;
    }

    // Set proper file permissions for private key (0600 - read/write for owner only)
    NSDictionary *privateKeyAttributes = @{NSFilePosixPermissions: @(0600)};
    [fileManager setAttributes:privateKeyAttributes ofItemAtPath:privateKeyDest error:&error];
    if (error) {
        NSLog(@"Warning: Could not set file permissions for private key: %@", error.localizedDescription);
    }

    // Import public key
    success = [fileManager copyItemAtPath:publicKeySource toPath:publicKeyDest error:&error];
    if (!success) {
        NSLog(@"Error importing public key: %@", error.localizedDescription);
        // Clean up private key since import failed
        [fileManager removeItemAtPath:privateKeyDest error:nil];
        return NO;
    }

    // Set proper file permissions for public key (0644 - read/write for owner, read for others)
    NSDictionary *publicKeyAttributes = @{NSFilePosixPermissions: @(0644)};
    [fileManager setAttributes:publicKeyAttributes ofItemAtPath:publicKeyDest error:&error];
    if (error) {
        NSLog(@"Warning: Could not set file permissions for public key: %@", error.localizedDescription);
    }

    NSLog(@"ADB keys imported successfully from: %@", directoryPath);
    return YES;
}

- (BOOL)adbKeyPairExists
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *androidDir = [self getADBAndroidDirectory];
    NSString *privateKeyPath = [androidDir stringByAppendingPathComponent:@"adbkey"];
    NSString *publicKeyPath = [androidDir stringByAppendingPathComponent:@"adbkey.pub"];

    return [fileManager fileExistsAtPath:privateKeyPath] && [fileManager fileExistsAtPath:publicKeyPath];
}

#pragma mark - Utils

- (void)updateDevices
{
    int returnCode = -1;
    NSString *output = [self executeADBCommand:@[@"devices"] returnCode:&returnCode];
    if (returnCode != 0) {
        NSLog(@"❌ ADB Client update devices failed: test `adb devices` command failed!");
        return;
    }

    // Parse devices off stateLock, then merge atomically under stateLock.
    NSMutableArray<ADBDevice *> *parsed = [NSMutableArray array];
    NSArray<NSString *> *lines = [output componentsSeparatedByString:@"\n"];
    for (int i = 1; i < lines.count; i++) {
        ADBDevice *device = [[ADBDevice alloc] initWith:lines[i]];
        if (device == nil) { continue; }
        [parsed addObject:device];
    }

    [self.stateLock lock];
    for (ADBDevice *device in parsed) {
        ADBDevice *foundDevice = [self findDeviceLocked:device.serial];
        if (foundDevice) {
            foundDevice.statusText = device.statusText;
        } else {
            [self.devicesInternal addObject:device];
        }
    }
    [self.stateLock unlock];
}

- (ADBDevice *)findDeviceLocked:(NSString *)serial
{
    for (ADBDevice *device in self.devicesInternal) {
        if ([device.serial isEqualToString:serial]) {
            return device;
        }
    }
    return nil;
}

- (void)scheduleCoalescedDevicesRefresh
{
    [self.stateLock lock];
    if (self.statusUpdateScheduled) {
        [self.stateLock unlock];
        return;
    }
    self.statusUpdateScheduled = YES;
    [self.stateLock unlock];

    // Never run `adb devices` synchronously on the main thread!
    // Coalesce bursts of status updates on a dedicated serial background queue.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), self.statusUpdateQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { return; }
        [strongSelf.stateLock lock];
        strongSelf.statusUpdateScheduled = NO;
        [strongSelf.stateLock unlock];
        [strongSelf updateDevices];
    });
}

#pragma mark - Notification

- (void)adbConnectStatusUpdated:(NSNotification *)notification
{
    NSDictionary *userInfo = notification.userInfo;
    NSString *serial = userInfo[@"serial"];
    NSString *status = userInfo[@"status"];
    NSLog(@"💬 ADB Connect status updated: %@, %@", serial, status);

    [self scheduleCoalescedDevicesRefresh];
}

@end

#pragma mark - Action Execution

@implementation ADBClient (ActionExecution)

- (void)executeHomeKeyOnDevice:(NSString *)deviceSerial completion:(ADBClientCallback)completion {
    NSLog(@"🏠 [ADBClient] Executing home key on device: %@", deviceSerial);
    
    NSArray *command = @[@"-s", deviceSerial, @"shell", @"input", @"keyevent", @"KEYCODE_HOME"];
    
    [self executeADBCommandAsync:command callback:^(NSString *output, int returnCode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (returnCode == 0) {
                NSLog(@"✅ [ADBClient] Home key executed successfully on device: %@", deviceSerial);
            } else {
                NSLog(@"❌ [ADBClient] Home key failed on device %@: %@", deviceSerial, output ?: @"Unknown error");
            }
            if (completion) completion(output, returnCode);
        });
    }];
}

- (void)executeSwitchKeyOnDevice:(NSString *)deviceSerial completion:(ADBClientCallback)completion {
    NSLog(@"🔄 [ADBClient] Executing switch key on device: %@", deviceSerial);
    
    NSArray *command = @[@"-s", deviceSerial, @"shell", @"input", @"keyevent", @"KEYCODE_APP_SWITCH"];
    
    [self executeADBCommandAsync:command callback:^(NSString *output, int returnCode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (returnCode == 0) {
                NSLog(@"✅ [ADBClient] Switch key executed successfully on device: %@", deviceSerial);
            } else {
                NSLog(@"❌ [ADBClient] Switch key failed on device %@: %@", deviceSerial, output ?: @"Unknown error");
            }
            if (completion) completion(output, returnCode);
        });
    }];
}

- (void)executeKeySequence:(NSArray<NSNumber *> *)keys onDevice:(NSString *)deviceSerial interval:(NSInteger)interval completion:(void (^)(NSInteger successCount, NSString *error))completion {
    NSLog(@"⌨️ [ADBClient] Executing key sequence on device: %@ with %lu keys", deviceSerial, (unsigned long)keys.count);
    
    if (keys.count == 0) {
        if (completion) completion(0, nil);
        return;
    }
    
    // 保存 weak reference 避免 retain cycle
    __weak typeof(self) weakSelf = self;
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            if (completion) completion(0, @"ADBClient instance deallocated");
            return;
        }
        
        NSInteger successCount = 0;
        NSString *lastError = nil;
        
        for (NSUInteger i = 0; i < keys.count; i++) {
            NSString *key = [keys[i] stringValue];
            NSArray *command = @[@"-s", deviceSerial, @"shell", @"input", @"keyevent", key];
            
            int returnCode = -1;
            NSString *output = [strongSelf executeADBCommand:command returnCode:&returnCode];
            
            if (returnCode == 0) {
                successCount++;
            } else {
                lastError = [NSString stringWithFormat:@"Key input failed on device %@: %@", deviceSerial, output ?: @"Unknown error"];
                NSLog(@"❌ [ADBClient] Key %@ failed, continuing with remaining keys", key);
            }
            
            if (i < keys.count - 1 && interval > 0) {
                [NSThread sleepForTimeInterval:interval / 1000.0];
            }
        }
        
        dispatch_async(dispatch_get_main_queue(), ^{
            if (successCount == keys.count) {
                NSLog(@"✅ [ADBClient] Key sequence executed successfully on device: %@ (%ld/%lu keys)", deviceSerial, (long)successCount, (unsigned long)keys.count);
            } else {
                NSLog(@"❌ [ADBClient] Key sequence partially failed on device: %@ (%ld/%lu keys succeeded). Last error: %@", deviceSerial, (long)successCount, (unsigned long)keys.count, lastError);
            }
            if (completion) completion(successCount, lastError);
        });
    });
}

- (void)executeShellCommands:(NSArray<NSString *> *)commands onDevice:(NSString *)deviceSerial interval:(NSInteger)interval completion:(void (^)(BOOL success, NSString *error))completion {
    NSLog(@"🔧 [ADBClient] Executing shell commands on device: %@ with %lu commands", deviceSerial, (unsigned long)commands.count);
    
    if (commands.count == 0) {
        if (completion) completion(YES, nil);
        return;
    }
    
    // 保存 weak reference 避免 retain cycle
    __weak typeof(self) weakSelf = self;
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            if (completion) completion(NO, @"ADBClient instance deallocated");
            return;
        }
        
        BOOL overallSuccess = YES;
        NSString *lastError = nil;
        
        for (NSUInteger i = 0; i < commands.count && overallSuccess; i++) {
            NSString *command = commands[i];
            NSMutableArray *fullCommand = [NSMutableArray arrayWithArray:@[@"-s", deviceSerial, @"shell"]];
            [fullCommand addObjectsFromArray:[command componentsSeparatedByString:@" "]];
            
            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            __block BOOL stepSuccess = YES;
            __block NSString *stepError = nil;
            
            [strongSelf executeADBCommandAsync:fullCommand callback:^(NSString *output, int returnCode) {
                if (returnCode != 0) {
                    stepSuccess = NO;
                    stepError = [NSString stringWithFormat:@"Shell command failed on device %@: %@", deviceSerial, output ?: @"Unknown error"];
                }
                dispatch_semaphore_signal(semaphore);
            }];
            
            dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
            
            if (!stepSuccess) {
                overallSuccess = NO;
                lastError = stepError;
            }
            
            if (overallSuccess && i < commands.count - 1 && interval > 0) {
                [NSThread sleepForTimeInterval:interval / 1000.0];
            }
        }
        
        dispatch_async(dispatch_get_main_queue(), ^{
            if (overallSuccess) {
                NSLog(@"✅ [ADBClient] Shell commands executed successfully on device: %@", deviceSerial);
            } else {
                NSLog(@"❌ [ADBClient] Shell commands failed: %@", lastError);
            }
            if (completion) completion(overallSuccess, lastError);
        });
    });
}

@end
