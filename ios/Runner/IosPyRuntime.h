#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Embedded CPython runtime bridge for iOS.
/// Dynamically loads `Frameworks/Python.framework/Python` with RTLD_GLOBAL,
/// configures PYTHONHOME/PYTHONPATH/SSL_CERT_FILE inside the app bundle,
/// and invokes functions on `py_spider_host` / `ios_py_shims` thread-safely.
@interface IosPyRuntime : NSObject

+ (BOOL)ensureStarted:(NSError * _Nullable * _Nullable)error;
+ (BOOL)isAvailable;
+ (NSString *)pythonVersion;
+ (NSString *)lastErrorMessage;

/// Calls `moduleName.funcName(*args)` where every arg is a UTF-8 string
/// and returns the resulting Python string.
+ (nullable NSString *)callModule:(NSString *)moduleName
                         function:(NSString *)funcName
                             args:(NSArray<NSString *> *)args
                            error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
