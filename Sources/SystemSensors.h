#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, TGSensorCategory) {
    TGSensorCategoryCPU = 0,
    TGSensorCategoryGPU = 1,
    TGSensorCategoryBattery = 2,
    TGSensorCategoryStorage = 3,
    TGSensorCategoryOther = 4
};

@interface TGSensorReading : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) double temperature;
@property (nonatomic, assign) TGSensorCategory category;
@end

@interface TGProcessSnapshot : NSObject
@property (nonatomic, assign) pid_t pid;
@property (nonatomic, assign) uid_t uid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *executablePath;
@property (nonatomic, assign) double cpuPercent;
@property (nonatomic, assign) BOOL isStopped;
@property (nonatomic, assign) uint64_t startTimeSec;
@end

@interface TGSystemMonitorBridge : NSObject

+ (instancetype)shared;

/// Install async-signal-safe SIGINT/SIGTERM/SIGHUP handlers to resume any paused PIDs on exit.
- (void)installSafetySignalHandlers;

/// Read all valid temperature sensors (Apple Silicon IOHID + Intel AppleSMC fallback).
- (NSArray<TGSensorReading *> *)readAllTemperatureSensors;

/// Read per-process CPU usage (percentage across logical cores, matching Activity Monitor).
- (NSArray<TGProcessSnapshot *> *)sampleTopProcessesWithLimit:(NSUInteger)limit;

/// Current user UID.
- (uid_t)currentUserID;

/// Safely send SIGSTOP to a user-owned process and register it in the async-signal-safe emergency table.
- (BOOL)pauseProcess:(pid_t)pid expectedStartTime:(uint64_t)startTime;

/// Safely send SIGCONT to a process and remove it from the emergency table.
- (BOOL)resumeProcess:(pid_t)pid expectedStartTime:(uint64_t)startTime;

/// Immediately send SIGCONT to every PID registered in the emergency table.
- (void)resumeAllTrackedProcesses;

/// Hardware model identifier (e.g. "Mac15,12") and CPU brand string (e.g. "Apple M3").
- (NSString *)hardwareModel;
- (NSString *)cpuBrandString;

@end

NS_ASSUME_NONNULL_END
