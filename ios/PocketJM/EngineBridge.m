#define PY_SSIZE_T_CLEAN
#include <Python/Python.h>
#import "EngineBridge.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonCryptor.h>
#include <stdatomic.h>

static atomic_bool stopped;
static atomic_int stage;
static atomic_llong firstMillis;
static double began;
int PJStage(void) {return atomic_load(&stage);}
double PJFirst(void) {return atomic_load(&firstMillis)/1000.0;}
static atomic_int pageCount, pageTotal, workerLimit;
static atomic_llong received;
int PJTotal(void) {return atomic_load(&pageTotal);}
int PJLimit(void) {return atomic_load(&workerLimit);}
long long PJBytes(void) {return atomic_load(&received);}
static PyObject *stats(PyObject *s,PyObject *args) {
    int total,limit;
    if (!PyArg_ParseTuple(args,"ii",&total,&limit)) return NULL;
    atomic_store(&pageTotal,total);
    atomic_store(&workerLimit,limit);
    Py_RETURN_NONE;
}
static NSURLSession *transport;
static int previousMode = -1;
void PJCancel(void) {
    @synchronized ([NSURLSession class]) {
        atomic_store(&stopped,true);
        [transport invalidateAndCancel];
        transport=nil;
    }
}
int PJCount(void) { return atomic_load(&pageCount); }
static PyObject *cancelled(PyObject *s,PyObject *a) {return PyBool_FromLong(atomic_load(&stopped));}
static PyObject *progress(PyObject *s,PyObject *a) {
    int pages=atomic_fetch_add(&pageCount,1)+1;
    if(pages==1) atomic_store(&firstMillis,(long long)((NSProcessInfo.processInfo.systemUptime-began)*1000));
    return PyLong_FromLong(pages);
}
static PyObject *fail(const char *reason) {PyErr_SetString(PyExc_ValueError,reason);return NULL;}
static PyObject *aes(PyObject *s,PyObject *args) {
    const char *key,*src;
    Py_ssize_t n,m;
    if (!PyArg_ParseTuple(args,"y#y#",&key,&n,&src,&m)) return NULL;
    if (m<16 || m%16 || m>33554432) return fail("Invalid block data");
    PyObject *out=PyBytes_FromStringAndSize(NULL,m);
    if (!out) return NULL;
    size_t written=0;
    CCCryptorStatus status=CCCrypt(kCCDecrypt,kCCAlgorithmAES,kCCOptionECBMode,key,n,NULL,src,m,PyBytes_AS_STRING(out),m,&written);
    if (status!=kCCSuccess || written!=m) {Py_DECREF(out);return fail("Invalid response");}
    return out;
}
// Per-worker context for the legacy foreground transport. Never pass request
// headers, paths, payloads, cookie values or NSError.userInfo to observers.
static NSString *traceBatch;
static _Thread_local int traceChapter, tracePage;
static PyObject *tracePosition(PyObject *s, PyObject *args) {
    if (!PyArg_ParseTuple(args,"ii",&traceChapter,&tracePage)) return NULL;
    Py_RETURN_NONE;
}
static PyObject *httpCall(PyObject *s,PyObject *args) {
    @autoreleasepool {
        const char *method,*address,*headers,*payload;
        if (!PyArg_ParseTuple(args,"ssss",&method,&address,&headers,&payload)) return NULL;
        NSURL *url=[NSURL URLWithString:@(address)];
        if (![url.scheme.lowercaseString isEqualToString:@"https"] || !url.host || url.user) return fail("HTTPS required");
        NSMutableURLRequest *req=[NSMutableURLRequest requestWithURL:url];
        BOOL page=[url.path hasPrefix:@"/media/"];
        if (!page) req.timeoutInterval=8;
        atomic_store(&stage,page ? 4 : [url.path containsString:@"album"] ? 2 : ([url.path containsString:@"photo"] || PJTotal()>0) ? 3 : 1);
        req.HTTPMethod=@(method);
        req.allHTTPHeaderFields=[NSJSONSerialization JSONObjectWithData:[@(headers) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (strlen(payload)) req.HTTPBody=[@(payload) dataUsingEncoding:NSUTF8StringEncoding];
        __block NSData *data;
        __block NSHTTPURLResponse *resp;
        __block NSError *problem;
        dispatch_semaphore_t done=dispatch_semaphore_create(0);
        NSURLSessionDataTask *task;
        @synchronized ([NSURLSession class]) {
        if (!transport || atomic_load(&stopped)) return fail("cancelled");
        task=[transport dataTaskWithRequest:req completionHandler:^(NSData *value, NSURLResponse *response, NSError *err) {
            data=value; resp=(NSHTTPURLResponse *)response; problem=err;
            dispatch_semaphore_signal(done);
        }];
        }
        if (!task) return fail("session closed");
        Py_BEGIN_ALLOW_THREADS
        [task resume];
        dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);
        Py_END_ALLOW_THREADS
        if (problem || !resp || resp.statusCode >= 400 || (page && tracePage > 0)) {
            NSURL *failed=problem.userInfo[NSURLErrorFailingURLErrorKey];
            NSError *cause=problem.userInfo[NSUnderlyingErrorKey];
            NSString *last=[failed isKindOfClass:NSURL.class] ? failed.host : resp.URL.host;
            NSMutableDictionary *event=[@{@"batch":traceBatch ?: @"-",
                @"chapter":@(traceChapter), @"page":@(tracePage), @"media":@(page),
                @"requested":url.host ?: @"", @"last":last ?: @"",
                @"status":@(resp.statusCode)} mutableCopy];
            if (problem) event[@"error"]=[NSError errorWithDomain:problem.domain code:problem.code userInfo:nil];
            if ([cause isKindOfClass:NSError.class])
                event[@"cause"]=[NSError errorWithDomain:cause.domain code:cause.code userInfo:nil];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"app.pocketjm.http.diagnostic"
                object:nil userInfo:event];
        }
        if (problem || !resp || data.length>33554432) {
            PyObject *detail=Py_BuildValue("(is)",(int)(problem ? problem.code : -1103),"transport");
            PyErr_SetObject(PyExc_OSError,detail);Py_DECREF(detail);return NULL;
        }
        atomic_fetch_add(&received,(long long)data.length);
        NSMutableDictionary *cookies=[NSMutableDictionary dictionary];
        for (NSHTTPCookie *c in [NSHTTPCookie cookiesWithResponseHeaderFields:resp.allHeaderFields forURL:resp.URL]) cookies[c.name]=c.value;
        NSDictionary *meta=@{@"url":resp.URL.absoluteString,@"status":@(resp.statusCode),@"headers":resp.allHeaderFields,@"cookies":cookies};
        NSData *json=[NSJSONSerialization dataWithJSONObject:meta options:0 error:nil];
        if (!json) return fail("Invalid response metadata");
        return Py_BuildValue("(y#y#)",data.bytes?data.bytes:"",(Py_ssize_t)data.length,json.bytes,(Py_ssize_t)json.length);
    }
}

static PyObject *dimensions(PyObject *s,PyObject *args) {
    @autoreleasepool {
        const char *src; Py_ssize_t len;
        if (!PyArg_ParseTuple(args,"y#",&src,&len)) return NULL;
        CGImageSourceRef image=CGImageSourceCreateWithData((__bridge CFDataRef)[NSData dataWithBytes:src length:len],NULL);
        if (!image) return fail("Bad image");
        NSDictionary *props=CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(image,0,NULL));
        CFRelease(image);
        int w=[props[(__bridge NSString *)kCGImagePropertyPixelWidth] intValue];
        int h=[props[(__bridge NSString *)kCGImagePropertyPixelHeight] intValue];
        if (w<1 || h<1 || w>32000000/h) return fail("Oversize image");
        return Py_BuildValue("(ii)",w,h);
    }
}
static PyObject *render(PyObject *s,PyObject *args) {
    @autoreleasepool {
        const char *src,*plan,*path;Py_ssize_t len;
        if (!PyArg_ParseTuple(args,"y#ss",&src,&len,&plan,&path)) return NULL;
        UIImage *image=[UIImage imageWithData:[NSData dataWithBytes:src length:len]];
        NSArray *ops=[NSJSONSerialization JSONObjectWithData:[@(plan) dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (!image || !ops) return fail("Invalid image");
        static dispatch_semaphore_t slots;
        static dispatch_once_t once;
        dispatch_once(&once, ^{slots=dispatch_semaphore_create(2);});
        NSString *destination=@(path);
        BOOL saved=NO;
        Py_BEGIN_ALLOW_THREADS
        dispatch_semaphore_wait(slots,DISPATCH_TIME_FOREVER);
        @autoreleasepool {
        NSData *result;
        if (!ops.count) result=[NSData dataWithBytes:src length:len];
        else {
            UIGraphicsImageRendererFormat *format=[UIGraphicsImageRendererFormat defaultFormat];
            format.scale=1;format.opaque=YES;
            UIGraphicsImageRenderer *r=[[UIGraphicsImageRenderer alloc] initWithSize:image.size format:format];
            result=[r JPEGDataWithCompressionQuality:0.96 actions:^(UIGraphicsImageRendererContext *ctx) {
                CGContextSetInterpolationQuality(ctx.CGContext,kCGInterpolationNone);
                for (NSArray *op in ops) {
                    NSArray *from=op[0],*to=op[1];
                    CGRect dst=CGRectMake([to[0] doubleValue],[to[1] doubleValue],[to[2] doubleValue]-[to[0] doubleValue],[to[3] doubleValue]-[to[1] doubleValue]);
                    CGContextSaveGState(ctx.CGContext);
                    CGContextClipToRect(ctx.CGContext,dst);
                    [image drawAtPoint:CGPointMake(dst.origin.x-[from[0] doubleValue],dst.origin.y-[from[1] doubleValue])];
                    CGContextRestoreGState(ctx.CGContext);
                }
            }];
        }
        saved=[result writeToFile:destination atomically:YES];
        }
        dispatch_semaphore_signal(slots);
        Py_END_ALLOW_THREADS
        if (!saved) return fail("Image write failed");
        Py_RETURN_NONE;
    }
}
static PyObject *sample(PyObject *s,PyObject *a) {
    @autoreleasepool {
        UIGraphicsImageRenderer *r=[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(128,170)];
        NSData *data=[r PNGDataWithActions:^(UIGraphicsImageRendererContext *c) {
            [[UIColor systemTealColor] setFill];
            UIRectFill(CGRectMake(0,0,128,170));
        }];
        return PyBytes_FromStringAndSize(data.bytes,data.length);
    }
}
static PyMethodDef methods[]={
    {"trace_position",tracePosition,METH_VARARGS,NULL},
    {"http",httpCall,METH_VARARGS,NULL},{"aes",aes,METH_VARARGS,NULL},
    {"dimensions",dimensions,METH_VARARGS,NULL},{"render",render,METH_VARARGS,NULL},
    {"sample",sample,METH_NOARGS,NULL},{"cancelled",cancelled,METH_NOARGS,NULL},
    {"stats",stats,METH_VARARGS,NULL},{"progress",progress,METH_NOARGS,NULL},{NULL,NULL,0,NULL}};
static struct PyModuleDef module={PyModuleDef_HEAD_INIT,"_pocket",NULL,-1,methods};
static PyObject *makePocket(void){return PyModule_Create(&module);}

static BOOL initialized;
static NSString *startEngine(void) {
    if (initialized) return nil;
    if (PyImport_AppendInittab("_pocket",makePocket)<0) return @"模块注册失败";
    PyPreConfig pre;
    PyPreConfig_InitIsolatedConfig(&pre);
    pre.utf8_mode=1;
    if (PyStatus_Exception(Py_PreInitialize(&pre))) return @"Python 预初始化失败";
    PyConfig cfg;
    PyConfig_InitIsolatedConfig(&cfg);
    cfg.write_bytecode=0;
    cfg.buffered_stdio=0;
    cfg.install_signal_handlers=0;
    NSString *root=NSBundle.mainBundle.resourcePath;
    NSString *home=[root stringByAppendingPathComponent:@"python"];
    PyStatus status=PyConfig_SetBytesString(&cfg,&cfg.home,home.fileSystemRepresentation);
    if (!PyStatus_Exception(status)) status=Py_InitializeFromConfig(&cfg);
    PyConfig_Clear(&cfg);
    if (PyStatus_Exception(status)) return @"Python 运行库初始化失败";
    PyObject *path=PyUnicode_FromString([root stringByAppendingPathComponent:@"Embedded"].fileSystemRepresentation);
    PyList_Insert(PySys_GetObject("path"),0,path);
    Py_DECREF(path);
    initialized=YES;
    PyEval_SaveThread();
    return nil;
}
void PJWarm(void) {
    @synchronized ([NSBundle mainBundle]) {
        if (startEngine()) return;
        PyGILState_STATE state=PyGILState_Ensure();
        PyObject *engine=PyImport_ImportModule("pocket");
        Py_XDECREF(engine);
        PyErr_Clear();
        PyGILState_Release(state);
    }
}
NSString *PJRun(NSString *code,NSString *directory,int mode) {
    atomic_store(&stopped,false);
    @synchronized ([NSBundle mainBundle]) {
        traceBatch=[NSUUID.UUID.UUIDString substringToIndex:8];
        began=NSProcessInfo.processInfo.systemUptime;
        atomic_store(&stage,0);atomic_store(&firstMillis,0);
        atomic_store(&pageCount,0);
        atomic_store(&received,0);atomic_store(&pageTotal,0);atomic_store(&workerLimit,0);
        @synchronized ([NSURLSession class]) {
        if (atomic_load(&stopped)) return @"{}";
        int transportMode = mode < 0 ? -1 : mode;
        if (!transport || previousMode != transportMode) {
        [transport finishTasksAndInvalidate];
        previousMode=transportMode;
        NSURLSessionConfiguration *config=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.HTTPMaximumConnectionsPerHost=mode>0 ? MIN(mode,16) : 10;
        config.timeoutIntervalForRequest=20;
        config.timeoutIntervalForResource=45;
        config.HTTPShouldSetCookies=NO;
        config.URLCache=nil;
        config.URLCredentialStorage=nil;
        transport=[NSURLSession sessionWithConfiguration:config];
        }
        }
        NSString *failure=startEngine();
        if (failure) return [NSString stringWithFormat:@"{\"error\":\"%@\"}",failure];
        PyGILState_STATE state=PyGILState_Ensure();
        PyObject *engine=PyImport_ImportModule("pocket");
        PyObject *value=engine ? PyObject_CallMethod(engine,mode == -2 ? "background_refresh" : mode < 0 ? "background_plan" : "run","ssi",code.UTF8String,directory.fileSystemRepresentation,mode):NULL;
        NSString *answer=@"{\"error\":\"Python 模块载入失败\"}";
        if (value && PyUnicode_Check(value)) answer=[NSString stringWithUTF8String:PyUnicode_AsUTF8(value)];
        if (PyErr_Occurred()) {
            if ([code isEqualToString:@"sample"]) PyErr_Print();
            else PyErr_Clear();
        }
        Py_XDECREF(value); Py_XDECREF(engine);
        PyGILState_Release(state);
        atomic_store(&stage,5);
        return answer;
    }
}

NSString *PJDecodeBackground(NSString *raw, NSString *output, NSString *url, int scramble, BOOL decode) {
    @synchronized ([NSBundle mainBundle]) {
        NSString *failure=startEngine();
        if (failure) return failure;
        PyGILState_STATE state=PyGILState_Ensure();
        PyObject *engine=PyImport_ImportModule("pocket");
        PyObject *value=engine ? PyObject_CallMethod(engine,"background_decode","sssii",raw.fileSystemRepresentation,output.fileSystemRepresentation,url.UTF8String,scramble,(int)decode):NULL;
        NSString *answer=@"图片还原引擎失败";
        if (value && PyUnicode_Check(value)) answer=[NSString stringWithUTF8String:PyUnicode_AsUTF8(value)];
        PyErr_Clear();
        Py_XDECREF(value); Py_XDECREF(engine);
        PyGILState_Release(state);
        return answer;
    }
}
