#import <TargetConditionals.h>
#import "EngineBridge.h"
#include "onnxruntime_c_api.h"

static _Thread_local double predictionSeconds;
void PJResetTimer(void) { predictionSeconds=0; }
double PJPredictionSeconds(void) { return predictionSeconds; }

@implementation PJModel {
    const OrtApi *api;
    OrtEnv *env;
    OrtSession *model;
    OrtAllocator *allocator;
    char *inputName, *outputName;
}
- (void)dealloc {
    if (!api) return;
    if (inputName) allocator->Free(allocator,inputName);
    if (outputName) allocator->Free(allocator,outputName);
    if (model) api->ReleaseSession(model);
    if (env) api->ReleaseEnv(env);
}
- (BOOL)check:(OrtStatus *)status error:(NSError **)error {
    if (!status) return YES;
    NSString *msg = [NSString stringWithUTF8String:api->GetErrorMessage(status)];
    if (error) *error=[NSError errorWithDomain:@"PocketJM" code:1 userInfo:@{NSLocalizedDescriptionKey:msg ?: @"模型运行失败"}];
    api->ReleaseStatus(status);
    return NO;
}
#define RUN(x) [self check:api->x error:error]
- (instancetype)initWithPath:(NSString *)path error:(NSError **)error {
    return [self initWithPath:path accelerate:NO error:error];
}
- (instancetype)initWithPath:(NSString *)path accelerate:(BOOL)accelerate error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!api) {
        if (error) *error=[NSError errorWithDomain:@"PocketJM" code:2 userInfo:@{NSLocalizedDescriptionKey:@"运行库版本不兼容"}];
        return nil;
    }
    OrtSessionOptions *opts=NULL;
    BOOL art=[path.lastPathComponent isEqualToString:@"art.onnx"];
    BOOL ok=RUN(CreateEnv(ORT_LOGGING_LEVEL_ERROR,"PocketJM",&env))
        && RUN(CreateSessionOptions(&opts))
        && RUN(SetIntraOpNumThreads(opts,3))
        && RUN(DisableCpuMemArena(opts))
        && RUN(GetAllocatorWithDefaultOptions(&allocator));
    if (ok && art) {
        ok=RUN(AddFreeDimensionOverrideByName(opts,"H",256)) && RUN(AddFreeDimensionOverrideByName(opts,"W",256));
    }
    if (ok && accelerate) {
#if TARGET_OS_SIMULATOR
        if (error) *error=[NSError errorWithDomain:@"PocketJM" code:4 userInfo:@{NSLocalizedDescriptionKey:@"请在真机测试 Core ML"}];
        ok=NO;
#else
        const char *keys[]={"ModelFormat","MLComputeUnits"};
        const char *vals[]={"MLProgram","ALL"};
        ok=RUN(SessionOptionsAppendExecutionProvider(opts,"CoreML",keys,vals,2));
#endif
    }
#if !TARGET_OS_SIMULATOR
    if (ok && art && ![NSUserDefaults.standardUserDefaults boolForKey:@"artCPU"]) {
        const char *keys[]={"ModelFormat","MLComputeUnits"};
        const char *vals[]={"MLProgram","ALL"};
        OrtStatus *st=api->SessionOptionsAppendExecutionProvider(opts,"CoreML",keys,vals,2);
        if (!st) st=api->CreateSession(env,path.fileSystemRepresentation,opts,&model);
        if (st) {
            api->ReleaseStatus(st);
            api->ReleaseSessionOptions(opts); opts=NULL;
            ok=RUN(CreateSessionOptions(&opts)) && RUN(SetIntraOpNumThreads(opts,3));
        }
    }
#endif
    ok=ok && (model || RUN(CreateSession(env,path.fileSystemRepresentation,opts,&model)))
        && RUN(GetAllocatorWithDefaultOptions(&allocator))
        && RUN(SessionGetInputName(model,0,allocator,&inputName))
        && RUN(SessionGetOutputName(model,0,allocator,&outputName));
    if (opts) api->ReleaseSessionOptions(opts);
    return ok ? self : nil;
}
- (NSData *)infer:(NSMutableData *)data width:(NSInteger)w height:(NSInteger)h channels:(NSInteger)c error:(NSError **)error {
    OrtMemoryInfo *info=NULL;
    OrtValue *tensor=NULL, *result=NULL;
    OrtTensorTypeAndShapeInfo *shape=NULL;
    size_t count=0;
    void *bytes=NULL;
    int64_t dims[]={1,c,h,w};
    const char *inputs[]={inputName}, *outputs[]={outputName};
    NSData *out=nil;
    if (RUN(CreateCpuMemoryInfo(OrtArenaAllocator,OrtMemTypeDefault,&info)) &&
        RUN(CreateTensorWithDataAsOrtValue(info,data.mutableBytes,data.length,dims,4,ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&tensor))) {
        const OrtValue *values[]={tensor};
        ONNXTensorElementDataType type;
        double started=NSProcessInfo.processInfo.systemUptime;
        BOOL predicted=RUN(Run(model,NULL,inputs,values,1,outputs,1,&result));
        predictionSeconds+=NSProcessInfo.processInfo.systemUptime-started;
        if (predicted
            && RUN(GetTensorTypeAndShape(result,&shape))
            && RUN(GetTensorElementType(shape,&type))
            && RUN(GetTensorShapeElementCount(shape,&count))
            && RUN(GetTensorMutableData(result,&bytes))) {
            if (type==ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT && count<=32000000)
                out=[NSData dataWithBytes:bytes length:count*sizeof(float)];
            else if (error) *error=[NSError errorWithDomain:@"PocketJM" code:3 userInfo:@{NSLocalizedDescriptionKey:@"输出类型不匹配"}];
        }
    }
    if (shape) api->ReleaseTensorTypeAndShapeInfo(shape);
    if (result) api->ReleaseValue(result);
    if (tensor) api->ReleaseValue(tensor);
    if (info) api->ReleaseMemoryInfo(info);
    return out;
}
- (NSArray<NSData *> *)predict:(NSArray<NSData *> *)buffers width:(NSInteger)w height:(NSInteger)h error:(NSError **)error {
    BOOL ref=buffers.count==1;
    size_t n=ref?1:4, m=ref?2:1;
    const char *names[]={"L_bw","sam_level0","sam_level1","wd14_embedding"}, *outs[]={"rgb_pred","sam_level1"};
    if (ref) { names[0]="rgb_input"; outs[0]="sam_level0"; }
    int64_t fH=ref || h==512 ? 64 : h/16, fW=ref || h==512 ? 64 : w/16;
    int64_t dims[][4]={{1,ref?3:1,h,w},{1,256,fH,fW},{1,256,fH/2,fW/2},{1,1024}};
    size_t ranks[]={4,4,4,2}, sizes[]={ref?256*64*64:(size_t)(3*w*h),256*32*32};
    OrtValue *t[4]={0}, *y[2]={0};
    const OrtValue *args[4]={0};
    OrtMemoryInfo *mem=NULL;
    NSMutableArray *result=[NSMutableArray array];
    BOOL ok=buffers.count==n && RUN(CreateCpuMemoryInfo(OrtArenaAllocator,OrtMemTypeDefault,&mem));
    for (size_t i=0;ok && i<n;i++) {
        ok=RUN(CreateTensorWithDataAsOrtValue(mem,(void *)buffers[i].bytes,buffers[i].length,dims[i],ranks[i],ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&t[i]));
        args[i]=t[i];
    }
    if (ok) {
        double started=NSProcessInfo.processInfo.systemUptime;
        ok=RUN(Run(model,NULL,names,args,n,outs,m,y));
        predictionSeconds+=NSProcessInfo.processInfo.systemUptime-started;
    }
    for (size_t i=0;ok && i<m;i++) {
        OrtTensorTypeAndShapeInfo *shape=NULL;
        ONNXTensorElementDataType type; size_t count=0; void *bytes=NULL;
        ok=RUN(GetTensorTypeAndShape(y[i],&shape)) && RUN(GetTensorElementType(shape,&type))
          && type==ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT && RUN(GetTensorShapeElementCount(shape,&count))
          && count==sizes[i] && RUN(GetTensorMutableData(y[i],&bytes));
        if(ok) [result addObject:[NSData dataWithBytes:bytes length:count*4]];
        if(shape) api->ReleaseTensorTypeAndShapeInfo(shape);
    }
    for(size_t i=0;i<n;i++) if(t[i]) api->ReleaseValue(t[i]);
    for(size_t i=0;i<m;i++) if(y[i]) api->ReleaseValue(y[i]);
    if(mem) api->ReleaseMemoryInfo(mem);
    if(!ok && error && !*error) *error=[NSError errorWithDomain:@"PocketJM" code:4 userInfo:nil];
    return ok?result:nil;
}
@end
