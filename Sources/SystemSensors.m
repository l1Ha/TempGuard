#import "SystemSensors.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <libproc.h>
#import <mach/mach_time.h>
#import <sys/proc_info.h>
#import <sys/sysctl.h>
#import <signal.h>
#import <unistd.h>
#import <stdatomic.h>

// Private IOHID thermal API declarations (standard on macOS Apple Silicon)
typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef double IOHIDFloat;

extern IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
extern int IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
extern CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client);
extern IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef, int64_t, int32_t, int64_t);
extern CFStringRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef property);
extern IOHIDFloat IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);

#define kIOHIDEventTypeTemperature 15
#define IOHIDEventFieldBase(type) (type << 16)

// Async-signal-safe table of PIDs paused by TempGuard
#define TG_MAX_TRACKED_PIDS 128
static _Atomic(pid_t) g_trackedPausedPIDs[TG_MAX_TRACKED_PIDS];

static void tg_register_paused_pid(pid_t pid) {
    if (pid <= 1) return;
    for (int i = 0; i < TG_MAX_TRACKED_PIDS; i++) {
        pid_t cur = atomic_load(&g_trackedPausedPIDs[i]);
        if (cur == pid) return;
    }
    for (int i = 0; i < TG_MAX_TRACKED_PIDS; i++) {
        pid_t expected = 0;
        if (atomic_compare_exchange_strong(&g_trackedPausedPIDs[i], &expected, pid)) {
            return;
        }
    }
}

static void tg_unregister_paused_pid(pid_t pid) {
    if (pid <= 1) return;
    for (int i = 0; i < TG_MAX_TRACKED_PIDS; i++) {
        pid_t cur = atomic_load(&g_trackedPausedPIDs[i]);
        if (cur == pid) {
            atomic_store(&g_trackedPausedPIDs[i], 0);
        }
    }
}

static void tg_emergency_resume_all_async_safe(void) {
    for (int i = 0; i < TG_MAX_TRACKED_PIDS; i++) {
        pid_t pid = atomic_exchange(&g_trackedPausedPIDs[i], 0);
        if (pid > 1) {
            kill(pid, SIGCONT);
        }
    }
}

static void tg_signal_handler(int sig) {
    tg_emergency_resume_all_async_safe();
    signal(sig, SIG_DFL);
    raise(sig);
}

static void tg_atexit_handler(void) {
    tg_emergency_resume_all_async_safe();
}

// AppleSMC fallback structures (primarily for Intel Macs)
typedef struct {
    char major;
    char minor;
    char build;
    char reserved[1];
    uint16_t release;
} TGSMCKeyDataVers;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} TGSMCKeyDataPLimit;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t dataAttributes;
} TGSMCKeyDataKeyInfo;

typedef struct {
    uint32_t key;
    TGSMCKeyDataVers vers;
    TGSMCKeyDataPLimit pLimitData;
    TGSMCKeyDataKeyInfo keyInfo;
    uint8_t result;
    uint8_t status;
    uint8_t data8;
    uint32_t data32;
    uint8_t bytes[32];
} TGSMCKeyData;

static uint32_t tg_fourcc(const char *s) {
    return ((uint32_t)(uint8_t)s[0] << 24) |
           ((uint32_t)(uint8_t)s[1] << 16) |
           ((uint32_t)(uint8_t)s[2] << 8)  |
           ((uint32_t)(uint8_t)s[3]);
}

@implementation TGSensorReading
@end

@implementation TGProcessSnapshot
@end

@interface TGPrevProcSample : NSObject
@property (nonatomic, assign) uint64_t totalCpuTicks;
@property (nonatomic, assign) uint64_t wallTimeNs;
@property (nonatomic, assign) uint64_t startTimeSec;
@end

@implementation TGPrevProcSample
@end

@implementation TGSystemMonitorBridge {
    IOHIDEventSystemClientRef _hidClient;
    mach_timebase_info_data_t _timebase;
    NSMutableDictionary<NSNumber *, TGPrevProcSample *> *_prevSamples;
    NSLock *_lock;
    BOOL _handlersInstalled;
}

+ (instancetype)shared {
    static TGSystemMonitorBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[TGSystemMonitorBridge alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        mach_timebase_info(&_timebase);
        _prevSamples = [NSMutableDictionary dictionary];
        _lock = [[NSLock alloc] init];
        [self setupHIDClient];
    }
    return self;
}

- (void)dealloc {
    tg_emergency_resume_all_async_safe();
    if (_hidClient) {
        CFRelease(_hidClient);
        _hidClient = NULL;
    }
}

- (void)installSafetySignalHandlers {
    [_lock lock];
    if (!_handlersInstalled) {
        _handlersInstalled = YES;
        signal(SIGINT, tg_signal_handler);
        signal(SIGTERM, tg_signal_handler);
        signal(SIGHUP, tg_signal_handler);
        atexit(tg_atexit_handler);
    }
    [_lock unlock];
}

- (void)setupHIDClient {
    if (_hidClient) {
        CFRelease(_hidClient);
        _hidClient = NULL;
    }
    _hidClient = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    if (_hidClient) {
        NSDictionary *matching = @{
            @"PrimaryUsagePage": @(0xff00),
            @"PrimaryUsage": @(5)
        };
        IOHIDEventSystemClientSetMatching(_hidClient, (__bridge CFDictionaryRef)matching);
    }
}

- (TGSensorCategory)classifySensorName:(NSString *)name {
    NSString *lower = [name lowercaseString];
    if ([lower containsString:@"pmu2 tdie"] || [lower containsString:@"gpu"]) {
        return TGSensorCategoryGPU;
    }
    if ([lower containsString:@"pmu tdie"] ||
        [lower containsString:@"eacc"] ||
        [lower containsString:@"pacc"] ||
        [lower containsString:@"cpu"] ||
        [lower containsString:@"soc mtr"]) {
        return TGSensorCategoryCPU;
    }
    if ([lower containsString:@"battery"] || [lower containsString:@"gas gauge"]) {
        return TGSensorCategoryBattery;
    }
    if ([lower containsString:@"nand"] || [lower containsString:@"ssd"]) {
        return TGSensorCategoryStorage;
    }
    return TGSensorCategoryOther;
}

- (NSArray<TGSensorReading *> *)readHIDThermalSensors {
    NSMutableArray<TGSensorReading *> *results = [NSMutableArray array];
    if (!_hidClient) {
        [self setupHIDClient];
    }
    if (!_hidClient) return results;

    CFArrayRef servicesRef = IOHIDEventSystemClientCopyServices(_hidClient);
    if (!servicesRef) return results;

    NSArray *services = (__bridge_transfer NSArray *)servicesRef;
    NSMutableDictionary<NSString *, NSNumber *> *seenCount = [NSMutableDictionary dictionary];

    for (id svcObj in services) {
        IOHIDServiceClientRef svc = (__bridge IOHIDServiceClientRef)svcObj;
        CFStringRef nameRef = IOHIDServiceClientCopyProperty(svc, CFSTR("Product"));
        NSString *rawName = nameRef ? (__bridge_transfer NSString *)nameRef : @"Unknown";

        IOHIDEventRef evt = IOHIDServiceClientCopyEvent(svc, kIOHIDEventTypeTemperature, 0, 0);
        if (!evt) continue;

        double temp = IOHIDEventGetFloatValue(evt, IOHIDEventFieldBase(kIOHIDEventTypeTemperature));
        CFRelease(evt);

        // Filter disconnected / bogus thermal sensors (e.g., -1.55 C or 0.0 C)
        if (!isfinite(temp) || temp < 5.0 || temp > 145.0) {
            continue;
        }

        // Deduplicate repeated names such as multiple "gas gauge battery" entries
        NSNumber *cnt = seenCount[rawName];
        NSString *displayName = rawName;
        if (cnt != nil) {
            NSInteger nextIdx = cnt.integerValue + 1;
            seenCount[rawName] = @(nextIdx);
            if ([[rawName lowercaseString] containsString:@"gas gauge"]) {
                continue; // keep one battery reading
            }
            displayName = [NSString stringWithFormat:@"%@ #%ld", rawName, (long)nextIdx];
        } else {
            seenCount[rawName] = @(1);
        }

        TGSensorReading *reading = [[TGSensorReading alloc] init];
        reading.name = displayName;
        reading.temperature = temp;
        reading.category = [self classifySensorName:rawName];
        [results addObject:reading];
    }

    return results;
}

- (NSArray<TGSensorReading *> *)readSMCFallbackSensors {
    NSMutableArray<TGSensorReading *> *results = [NSMutableArray array];
    io_service_t smcService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!smcService) return results;

    io_connect_t conn = 0;
    kern_return_t kr = IOServiceOpen(smcService, mach_task_self(), 0, &conn);
    IOObjectRelease(smcService);
    if (kr != KERN_SUCCESS) return results;

    const char *keys[] = {"TC0P", "TC0D", "TC0E", "TC0F", "TCXC", "Tp01", "Tp09", "Tp0T", "Te05"};
    const char *labels[] = {"CPU Proximity", "CPU Die", "CPU Core E", "CPU Core F", "CPU PECI", "CPU Core 1", "CPU Core 2", "CPU Core 3", "CPU Eff Core"};
    size_t keyCount = sizeof(keys) / sizeof(keys[0]);

    for (size_t i = 0; i < keyCount; i++) {
        TGSMCKeyData inS = {0}, outS = {0};
        size_t outSize = sizeof(outS);
        inS.key = tg_fourcc(keys[i]);
        inS.data8 = 9; // kSMCGetKeyInfo
        if (IOConnectCallStructMethod(conn, 2, &inS, sizeof(inS), &outS, &outSize) != KERN_SUCCESS) {
            continue;
        }
        uint32_t dataType = outS.keyInfo.dataType;
        uint32_t dataSize = outS.keyInfo.dataSize;
        if (dataSize == 0) continue;

        inS.data8 = 5; // kSMCReadKey
        inS.keyInfo.dataSize = dataSize;
        outSize = sizeof(outS);
        if (IOConnectCallStructMethod(conn, 2, &inS, sizeof(inS), &outS, &outSize) != KERN_SUCCESS) {
            continue;
        }

        double temp = -1.0;
        if (dataType == tg_fourcc("sp78") && dataSize >= 2) {
            int16_t raw = (int16_t)(((uint16_t)outS.bytes[0] << 8) | outS.bytes[1]);
            temp = raw / 256.0;
        } else if (dataType == tg_fourcc("flt ") && dataSize >= 4) {
            float f = 0.0f;
            memcpy(&f, outS.bytes, 4);
            temp = (double)f;
        }

        if (isfinite(temp) && temp >= 5.0 && temp <= 145.0) {
            TGSensorReading *reading = [[TGSensorReading alloc] init];
            reading.name = [NSString stringWithUTF8String:labels[i]];
            reading.temperature = temp;
            reading.category = TGSensorCategoryCPU;
            [results addObject:reading];
        }
    }

    IOServiceClose(conn);
    return results;
}

- (NSArray<TGSensorReading *> *)readAllTemperatureSensors {
    [_lock lock];
    NSArray<TGSensorReading *> *readings = [self readHIDThermalSensors];
    if (readings.count == 0) {
        readings = [self readSMCFallbackSensors];
    }
    [_lock unlock];

    return [readings sortedArrayUsingComparator:^NSComparisonResult(TGSensorReading *a, TGSensorReading *b) {
        if (a.category != b.category) {
            return a.category < b.category ? NSOrderedAscending : NSOrderedDescending;
        }
        return [a.name localizedStandardCompare:b.name];
    }];
}

- (uint64_t)nowMonotonicNs {
    uint64_t ticks = mach_absolute_time();
    return (uint64_t)(((__uint128_t)ticks * _timebase.numer) / _timebase.denom);
}

- (NSArray<TGProcessSnapshot *> *)sampleTopProcessesWithLimit:(NSUInteger)limit {
    [_lock lock];
    uint64_t nowNs = [self nowMonotonicNs];

    int estimatedBytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (estimatedBytes <= 0) {
        [_lock unlock];
        return @[];
    }

    int pidCapacity = (estimatedBytes / (int)sizeof(pid_t)) + 64;
    pid_t *pids = (pid_t *)calloc((size_t)pidCapacity, sizeof(pid_t));
    if (!pids) {
        [_lock unlock];
        return @[];
    }

    int actualBytes = proc_listpids(PROC_ALL_PIDS, 0, pids, pidCapacity * (int)sizeof(pid_t));
    int count = actualBytes > 0 ? (actualBytes / (int)sizeof(pid_t)) : 0;

    NSMutableSet<NSNumber *> *alivePids = [NSMutableSet setWithCapacity:(NSUInteger)count];
    NSMutableArray<TGProcessSnapshot *> *snapshots = [NSMutableArray array];

    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 1) continue;

        struct proc_bsdinfo bsdInfo;
        int bsdRet = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, sizeof(bsdInfo));
        if (bsdRet != sizeof(bsdInfo)) continue;

        struct proc_taskinfo taskInfo;
        int taskRet = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, sizeof(taskInfo));
        if (taskRet != sizeof(taskInfo)) continue;

        NSNumber *pidKey = @(pid);
        [alivePids addObject:pidKey];

        uint64_t totalTicks = taskInfo.pti_total_user + taskInfo.pti_total_system;
        uint64_t startTimeSec = bsdInfo.pbi_start_tvsec;

        double cpuPct = 0.0;
        TGPrevProcSample *prev = _prevSamples[pidKey];
        if (prev != nil && prev.startTimeSec == startTimeSec && nowNs > prev.wallTimeNs && totalTicks >= prev.totalCpuTicks) {
            uint64_t deltaTicks = totalTicks - prev.totalCpuTicks;
            uint64_t deltaCpuNs = (uint64_t)(((__uint128_t)deltaTicks * _timebase.numer) / _timebase.denom);
            uint64_t deltaWallNs = nowNs - prev.wallTimeNs;
            if (deltaWallNs > 50000000ULL) { // >= 50ms window
                cpuPct = ((double)deltaCpuNs / (double)deltaWallNs) * 100.0;
            }
        }

        TGPrevProcSample *nextSample = [[TGPrevProcSample alloc] init];
        nextSample.totalCpuTicks = totalTicks;
        nextSample.wallTimeNs = nowNs;
        nextSample.startTimeSec = startTimeSec;
        _prevSamples[pidKey] = nextSample;

        BOOL isStopped = (bsdInfo.pbi_status == SSTOP);
        // Keep processes with meaningful CPU usage or currently stopped
        if (cpuPct < 0.5 && !isStopped) continue;

        char pathBuf[PROC_PIDPATHINFO_MAXSIZE];
        memset(pathBuf, 0, sizeof(pathBuf));
        NSString *execPath = @"";
        if (proc_pidpath(pid, pathBuf, sizeof(pathBuf)) > 0) {
            execPath = [NSString stringWithUTF8String:pathBuf] ?: @"";
        }

        NSString *procName = [NSString stringWithUTF8String:bsdInfo.pbi_name];
        if (procName.length == 0) {
            procName = [NSString stringWithUTF8String:bsdInfo.pbi_comm];
        }
        if (execPath.length > 0 && procName.length >= 15) {
            // pbi_name / pbi_comm can be truncated; use lastPathComponent if cleaner
            NSString *lastComp = execPath.lastPathComponent;
            if (lastComp.length > 0) procName = lastComp;
        }
        if (procName.length == 0) procName = [NSString stringWithFormat:@"PID %d", pid];

        TGProcessSnapshot *snap = [[TGProcessSnapshot alloc] init];
        snap.pid = pid;
        snap.uid = bsdInfo.pbi_uid;
        snap.name = procName;
        snap.executablePath = execPath;
        snap.cpuPercent = cpuPct;
        snap.isStopped = isStopped;
        snap.startTimeSec = startTimeSec;
        [snapshots addObject:snap];
    }

    free(pids);

    // Prune exited PIDs from sample cache
    NSArray<NSNumber *> *allKeys = [_prevSamples allKeys];
    for (NSNumber *k in allKeys) {
        if (![alivePids containsObject:k]) {
            [_prevSamples removeObjectForKey:k];
        }
    }

    [_lock unlock];

    [snapshots sortUsingComparator:^NSComparisonResult(TGProcessSnapshot *a, TGProcessSnapshot *b) {
        if (a.cpuPercent != b.cpuPercent) {
            return a.cpuPercent > b.cpuPercent ? NSOrderedAscending : NSOrderedDescending;
        }
        return a.pid < b.pid ? NSOrderedAscending : NSOrderedDescending;
    }];

    if (limit > 0 && snapshots.count > limit) {
        return [snapshots subarrayWithRange:NSMakeRange(0, limit)];
    }
    return snapshots;
}

- (uid_t)currentUserID {
    return getuid();
}

- (BOOL)verifyProcess:(pid_t)pid expectedStartTime:(uint64_t)startTime requireOwned:(BOOL)requireOwned {
    if (pid <= 1 || pid == getpid()) return NO;
    struct proc_bsdinfo bsdInfo;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, sizeof(bsdInfo)) != sizeof(bsdInfo)) {
        return NO;
    }
    if (requireOwned && bsdInfo.pbi_uid != getuid()) {
        return NO;
    }
    if (startTime != 0 && bsdInfo.pbi_start_tvsec != startTime) {
        return NO;
    }
    return YES;
}

- (BOOL)pauseProcess:(pid_t)pid expectedStartTime:(uint64_t)startTime {
    if (![self verifyProcess:pid expectedStartTime:startTime requireOwned:YES]) {
        return NO;
    }
    tg_register_paused_pid(pid);
    if (kill(pid, SIGSTOP) == 0) {
        return YES;
    }
    tg_unregister_paused_pid(pid);
    return NO;
}

- (BOOL)resumeProcess:(pid_t)pid expectedStartTime:(uint64_t)startTime {
    tg_unregister_paused_pid(pid);
    if (![self verifyProcess:pid expectedStartTime:startTime requireOwned:YES]) {
        return NO;
    }
    return kill(pid, SIGCONT) == 0;
}

- (void)resumeAllTrackedProcesses {
    tg_emergency_resume_all_async_safe();
}

- (NSString *)sysctlStringForKey:(NSString *)key {
    size_t size = 0;
    if (sysctlbyname(key.UTF8String, NULL, &size, NULL, 0) != 0 || size == 0) {
        return @"Unknown";
    }
    char *buf = (char *)malloc(size);
    if (!buf) return @"Unknown";
    NSString *result = @"Unknown";
    if (sysctlbyname(key.UTF8String, buf, &size, NULL, 0) == 0) {
        result = [NSString stringWithUTF8String:buf] ?: @"Unknown";
    }
    free(buf);
    return result;
}

- (NSString *)hardwareModel {
    return [self sysctlStringForKey:@"hw.model"];
}

- (NSString *)cpuBrandString {
    return [self sysctlStringForKey:@"machdep.cpu.brand_string"];
}

@end
