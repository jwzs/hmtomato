#import "IosPyRuntime.h"
#include <dlfcn.h>
#include <stdlib.h>

typedef void (*Py_InitializeEx_t)(int);
typedef int (*Py_IsInitialized_t)(void);
typedef void *(*PyEval_SaveThread_t)(void);
typedef int (*PyGILState_Ensure_t)(void);
typedef void (*PyGILState_Release_t)(int);
typedef int (*PyRun_SimpleString_t)(const char *);
typedef void *(*PyImport_ImportModule_t)(const char *);
typedef void *(*PyObject_GetAttrString_t)(void *, const char *);
typedef void *(*PyObject_CallObject_t)(void *, void *);
typedef void *(*PyTuple_New_t)(ssize_t);
typedef int (*PyTuple_SetItem_t)(void *, ssize_t, void *);
typedef void *(*PyUnicode_FromString_t)(const char *);
typedef const char *(*PyUnicode_AsUTF8_t)(void *);
typedef void *(*PyObject_Str_t)(void *);
typedef void (*Py_DecRef_t)(void *);
typedef void *(*PyErr_Occurred_t)(void);
typedef void *(*PyErr_GetRaisedException_t)(void);
typedef void (*PyErr_Fetch_t)(void **, void **, void **);
typedef void (*PyErr_NormalizeException_t)(void **, void **, void **);
typedef void (*PyErr_Clear_t)(void);

static void *gPyHandle = NULL;
static BOOL gPyInitialized = NO;
static NSString *gPyVersion = @"";
static NSString *gLastError = @"";

static Py_InitializeEx_t fn_Py_InitializeEx = NULL;
static Py_IsInitialized_t fn_Py_IsInitialized = NULL;
static PyEval_SaveThread_t fn_PyEval_SaveThread = NULL;
static PyGILState_Ensure_t fn_PyGILState_Ensure = NULL;
static PyGILState_Release_t fn_PyGILState_Release = NULL;
static PyRun_SimpleString_t fn_PyRun_SimpleString = NULL;
static PyImport_ImportModule_t fn_PyImport_ImportModule = NULL;
static PyObject_GetAttrString_t fn_PyObject_GetAttrString = NULL;
static PyObject_CallObject_t fn_PyObject_CallObject = NULL;
static PyTuple_New_t fn_PyTuple_New = NULL;
static PyTuple_SetItem_t fn_PyTuple_SetItem = NULL;
static PyUnicode_FromString_t fn_PyUnicode_FromString = NULL;
static PyUnicode_AsUTF8_t fn_PyUnicode_AsUTF8 = NULL;
static PyObject_Str_t fn_PyObject_Str = NULL;
static Py_DecRef_t fn_Py_DecRef = NULL;
static PyErr_Occurred_t fn_PyErr_Occurred = NULL;
static PyErr_GetRaisedException_t fn_PyErr_GetRaisedException = NULL;
static PyErr_Fetch_t fn_PyErr_Fetch = NULL;
static PyErr_NormalizeException_t fn_PyErr_NormalizeException = NULL;
static PyErr_Clear_t fn_PyErr_Clear = NULL;

static NSError *MakePyError(NSString *message) {
  gLastError = message ?: @"Python 运行时错误";
  return [NSError errorWithDomain:@"IosPyRuntime"
                             code:1
                         userInfo:@{NSLocalizedDescriptionKey : gLastError}];
}

static NSString *FindPythonStdlibDir(NSString *rootDir) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSString *libDir = [rootDir stringByAppendingPathComponent:@"lib"];
  NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:libDir error:nil];
  for (NSString *item in items) {
    if ([item hasPrefix:@"python3."]) {
      NSString *candidate = [libDir stringByAppendingPathComponent:item];
      BOOL isDir = NO;
      if ([fm fileExistsAtPath:candidate isDirectory:&isDir] && isDir) {
        return candidate;
      }
    }
  }
  return nil;
}

static NSString *FetchPythonExceptionLocked(void) {
  if (!fn_PyErr_Occurred || !fn_PyErr_Occurred()) {
    return @"未知 Python 错误";
  }
  NSString *message = @"Python 执行异常";
  if (fn_PyErr_GetRaisedException) {
    void *exc = fn_PyErr_GetRaisedException();
    if (exc) {
      void *strObj = fn_PyObject_Str(exc);
      if (strObj) {
        const char *utf8 = fn_PyUnicode_AsUTF8(strObj);
        if (utf8 && utf8[0] != '\0') {
          message = [NSString stringWithUTF8String:utf8];
        }
        fn_Py_DecRef(strObj);
      }
      fn_Py_DecRef(exc);
    }
  } else if (fn_PyErr_Fetch) {
    void *ptype = NULL, *pvalue = NULL, *ptraceback = NULL;
    fn_PyErr_Fetch(&ptype, &pvalue, &ptraceback);
    if (fn_PyErr_NormalizeException) {
      fn_PyErr_NormalizeException(&ptype, &pvalue, &ptraceback);
    }
    void *target = pvalue ? pvalue : ptype;
    if (target) {
      void *strObj = fn_PyObject_Str(target);
      if (strObj) {
        const char *utf8 = fn_PyUnicode_AsUTF8(strObj);
        if (utf8 && utf8[0] != '\0') {
          message = [NSString stringWithUTF8String:utf8];
        }
        fn_Py_DecRef(strObj);
      }
    }
    if (ptype) fn_Py_DecRef(ptype);
    if (pvalue) fn_Py_DecRef(pvalue);
    if (ptraceback) fn_Py_DecRef(ptraceback);
  }
  if (fn_PyErr_Clear) fn_PyErr_Clear();
  return message;
}

@implementation IosPyRuntime

+ (BOOL)ensureStarted:(NSError * _Nullable * _Nullable)error {
  @synchronized (self) {
    if (gPyInitialized) {
      return YES;
    }

    NSBundle *mainBundle = [NSBundle mainBundle];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *frameworksDir = [mainBundle privateFrameworksPath]
        ?: [[mainBundle bundlePath] stringByAppendingPathComponent:@"Frameworks"];
    NSString *pyFrameworkDir = [frameworksDir stringByAppendingPathComponent:@"Python.framework"];
    NSString *pyBinary = [pyFrameworkDir stringByAppendingPathComponent:@"Python"];

    if (![fm fileExistsAtPath:pyBinary]) {
      NSError *err = MakePyError(@"安装包缺少 Python.framework");
      if (error) *error = err;
      return NO;
    }

    if (!gPyHandle) {
      gPyHandle = dlopen([pyBinary fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
      if (!gPyHandle) {
        const char *dlErr = dlerror();
        NSString *msg = [NSString stringWithFormat:@"加载 Python.framework 失败：%s",
                         dlErr ? dlErr : "unknown"];
        NSError *err = MakePyError(msg);
        if (error) *error = err;
        return NO;
      }
    }

#define RESOLVE_SYM(name)                                                       \
  do {                                                                          \
    fn_##name = (name##_t)dlsym(gPyHandle, #name);                              \
    if (!fn_##name) {                                                           \
      NSError *err = MakePyError(@"Python.framework 缺少符号 " #name);           \
      if (error) *error = err;                                                  \
      return NO;                                                                \
    }                                                                           \
  } while (0)

    RESOLVE_SYM(Py_InitializeEx);
    RESOLVE_SYM(Py_IsInitialized);
    RESOLVE_SYM(PyEval_SaveThread);
    RESOLVE_SYM(PyGILState_Ensure);
    RESOLVE_SYM(PyGILState_Release);
    RESOLVE_SYM(PyRun_SimpleString);
    RESOLVE_SYM(PyImport_ImportModule);
    RESOLVE_SYM(PyObject_GetAttrString);
    RESOLVE_SYM(PyObject_CallObject);
    RESOLVE_SYM(PyTuple_New);
    RESOLVE_SYM(PyTuple_SetItem);
    RESOLVE_SYM(PyUnicode_FromString);
    RESOLVE_SYM(PyUnicode_AsUTF8);
    RESOLVE_SYM(PyObject_Str);
    RESOLVE_SYM(Py_DecRef);
    RESOLVE_SYM(PyErr_Occurred);
    RESOLVE_SYM(PyErr_Clear);
#undef RESOLVE_SYM

    fn_PyErr_GetRaisedException =
        (PyErr_GetRaisedException_t)dlsym(gPyHandle, "PyErr_GetRaisedException");
    fn_PyErr_Fetch = (PyErr_Fetch_t)dlsym(gPyHandle, "PyErr_Fetch");
    fn_PyErr_NormalizeException =
        (PyErr_NormalizeException_t)dlsym(gPyHandle, "PyErr_NormalizeException");

    NSString *resourceRoot = [mainBundle resourcePath] ?: [mainBundle bundlePath];
    NSString *runtimeDir = [resourceRoot stringByAppendingPathComponent:@"PythonRuntime"];
    NSString *hostDir = [runtimeDir stringByAppendingPathComponent:@"host"];
    NSString *sitePackagesDir = [runtimeDir stringByAppendingPathComponent:@"site-packages"];

    // Locate stdlib inside Python.framework (PEP 730) or PythonRuntime/python.
    NSString *pythonHome = pyFrameworkDir;
    NSString *stdlibDir = FindPythonStdlibDir(pyFrameworkDir);
    if (!stdlibDir) {
      NSString *altHome = [runtimeDir stringByAppendingPathComponent:@"python"];
      stdlibDir = FindPythonStdlibDir(altHome);
      if (stdlibDir) {
        pythonHome = altHome;
      } else {
        NSString *directStdlib = [runtimeDir stringByAppendingPathComponent:@"stdlib"];
        if ([fm fileExistsAtPath:directStdlib]) {
          pythonHome = runtimeDir;
          stdlibDir = directStdlib;
        }
      }
    }

    if (!stdlibDir) {
      NSError *err = MakePyError(@"安装包缺少 Python 标准库 (lib/python3.x)");
      if (error) *error = err;
      return NO;
    }

    NSString *dynloadDir = [stdlibDir stringByAppendingPathComponent:@"lib-dynload"];
    NSMutableArray<NSString *> *pathParts = [NSMutableArray array];
    if ([fm fileExistsAtPath:hostDir]) [pathParts addObject:hostDir];
    if ([fm fileExistsAtPath:sitePackagesDir]) [pathParts addObject:sitePackagesDir];
    [pathParts addObject:stdlibDir];
    if ([fm fileExistsAtPath:dynloadDir]) [pathParts addObject:dynloadDir];
    NSString *pythonPath = [pathParts componentsJoinedByString:@":"];

    NSString *execPath = [mainBundle executablePath];
    if (execPath.length > 0) {
      setenv("PYTHONEXECUTABLE", [execPath fileSystemRepresentation], 1);
    }
    setenv("PYTHONHOME", [pythonHome fileSystemRepresentation], 1);
    setenv("PYTHONPATH", [pythonPath fileSystemRepresentation], 1);
    setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
    setenv("PYTHONUTF8", "1", 1);
    setenv("PYTHONNOUSERSITE", "1", 1);

    NSString *certFile = [sitePackagesDir stringByAppendingPathComponent:@"certifi/cacert.pem"];
    if ([fm fileExistsAtPath:certFile]) {
      setenv("SSL_CERT_FILE", [certFile fileSystemRepresentation], 1);
      setenv("REQUESTS_CA_BUNDLE", [certFile fileSystemRepresentation], 1);
    }

    NSArray<NSString *> *supportDirs =
        NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *writableHome = supportDirs.firstObject ?: NSTemporaryDirectory();
    NSString *pyHomeWritable = [writableHome stringByAppendingPathComponent:@"python_home"];
    [fm createDirectoryAtPath:pyHomeWritable
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    setenv("HOME", [pyHomeWritable fileSystemRepresentation], 1);

    if (!fn_Py_IsInitialized()) {
      fn_Py_InitializeEx(0);
    }
    if (!fn_Py_IsInitialized()) {
      NSError *err = MakePyError(@"CPython 解释器初始化失败");
      if (error) *error = err;
      return NO;
    }

    // Install iOS compatibility shims & read sys.version while holding the GIL.
    const char *bootstrap =
        "import sys, os\n"
        "try:\n"
        "    import ios_py_shims\n"
        "    ios_py_shims.install_shims()\n"
        "except Exception:\n"
        "    pass\n";
    fn_PyRun_SimpleString(bootstrap);

    void *sysMod = fn_PyImport_ImportModule("sys");
    if (sysMod) {
      void *verObj = fn_PyObject_GetAttrString(sysMod, "version");
      if (verObj) {
        const char *verStr = fn_PyUnicode_AsUTF8(verObj);
        if (verStr) {
          NSString *full = [NSString stringWithUTF8String:verStr];
          gPyVersion = [[full componentsSeparatedByString:@"\n"] firstObject] ?: full;
        }
        fn_Py_DecRef(verObj);
      }
      fn_Py_DecRef(sysMod);
    }

    // Release the main thread GIL so worker queues can acquire it safely.
    fn_PyEval_SaveThread();
    gPyInitialized = YES;
    gLastError = @"";
    return YES;
  }
}

+ (BOOL)isAvailable {
  return [self ensureStarted:nil];
}

+ (NSString *)pythonVersion {
  if (!gPyInitialized) {
    [self ensureStarted:nil];
  }
  return gPyVersion ?: @"";
}

+ (NSString *)lastErrorMessage {
  return gLastError ?: @"";
}

+ (nullable NSString *)callModule:(NSString *)moduleName
                         function:(NSString *)funcName
                             args:(NSArray<NSString *> *)args
                            error:(NSError * _Nullable * _Nullable)error {
  if (![self ensureStarted:error]) {
    return nil;
  }

  int gstate = fn_PyGILState_Ensure();
  NSString *output = nil;
  NSError *callError = nil;

  void *mod = fn_PyImport_ImportModule([moduleName UTF8String]);
  if (!mod) {
    callError = MakePyError(FetchPythonExceptionLocked());
  } else {
    void *fn = fn_PyObject_GetAttrString(mod, [funcName UTF8String]);
    if (!fn) {
      callError = MakePyError(FetchPythonExceptionLocked());
    } else {
      void *tuple = fn_PyTuple_New((ssize_t)args.count);
      if (!tuple) {
        callError = MakePyError(FetchPythonExceptionLocked());
      } else {
        BOOL argOk = YES;
        for (NSUInteger i = 0; i < args.count; i++) {
          NSString *arg = args[i] ?: @"";
          void *pyStr = fn_PyUnicode_FromString([arg UTF8String]);
          if (!pyStr) {
            callError = MakePyError(FetchPythonExceptionLocked());
            argOk = NO;
            break;
          }
          // PyTuple_SetItem steals reference to pyStr.
          fn_PyTuple_SetItem(tuple, (ssize_t)i, pyStr);
        }
        if (argOk) {
          void *res = fn_PyObject_CallObject(fn, tuple);
          if (!res) {
            callError = MakePyError(FetchPythonExceptionLocked());
          } else {
            void *strObj = fn_PyObject_Str(res);
            if (strObj) {
              const char *utf8 = fn_PyUnicode_AsUTF8(strObj);
              output = utf8 ? [NSString stringWithUTF8String:utf8] : @"";
              fn_Py_DecRef(strObj);
            } else {
              output = @"";
            }
            fn_Py_DecRef(res);
          }
        }
        fn_Py_DecRef(tuple);
      }
      fn_Py_DecRef(fn);
    }
    fn_Py_DecRef(mod);
  }

  fn_PyGILState_Release(gstate);
  if (callError && error) {
    *error = callError;
  }
  return output;
}

@end
