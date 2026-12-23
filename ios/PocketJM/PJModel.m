#import "EngineBridge.h"
#include "onnxruntime_c_api.h"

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
    self = [super init];
    if (!self) return nil;
    api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if (!api) {
        if (error) *error=[NSError errorWithDomain:@"PocketJM" code:2 userInfo:@{NSLocalizedDescriptionKey:@"运行库版本不兼容"}];
        return nil;
    }
    OrtSessionOptions *opts=NULL;
    BOOL ok=RUN(CreateEnv(ORT_LOGGING_LEVEL_ERROR,"PocketJM",&env))
        && RUN(CreateSessionOptions(&opts))
        && RUN(SetIntraOpNumThreads(opts,3))
        && RUN(DisableCpuMemArena(opts))
        && RUN(CreateSession(env,path.fileSystemRepresentation,opts,&model))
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
        if (RUN(Run(model,NULL,inputs,values,1,outputs,1,&result))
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
@end
