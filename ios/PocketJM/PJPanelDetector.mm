#import <UIKit/UIKit.h>
#import "PJPanelDetector.h"
#include "onnxruntime_c_api.h"
#include "PanelLayout.hpp"

namespace {
using namespace pjpanels;
constexpr int side=576;
static double uptime() { return NSProcessInfo.processInfo.systemUptime; }

static bool ok(const OrtApi *ort,OrtStatus *status) {
    if(!status) return true;
    ort->ReleaseStatus(status);
    return false;
}

// Equivalent to a separable bilinear resize with a widened filter on reduction.
// Keep the 900 x 1275 ink plane independent of the 576 x 576 network input.
struct Tap { int index; double weight; };
using Kernel=vector<vector<Tap>>;
static Kernel weights(int from,int to,bool area) {
    Kernel result(to);
    double ratio=double(from)/to,radius=std::max(1.,ratio);
    for(int i=0;i<to;i++){
        double mid=(i+.5)*ratio, sum=0;
        int start=std::max(0,int(std::floor(mid-radius)));
        int end=std::min(from,int(std::ceil(mid+radius)));
        for(int j=start;j<end;j++) {
            double weight=area ? std::min(double(j+1),(i+1)*ratio)-std::max(double(j),i*ratio)
                               : 1.-std::abs((j+.5)-mid)/radius;
            if(weight>0) {result[i].push_back({j,weight});sum+=weight;}
        }
        for(auto &tap:result[i]) tap.weight/=sum;
    }
    return result;
}
static bool inputs(CGImageRef page,vector<float> &tensor,Gray &gray){
    int w=int(CGImageGetWidth(page)),h=int(CGImageGetHeight(page));
    if(w<=0||h<=0||w>h||h>2950) return false;
    Gray src(size_t(w)*h*4,255);
    CGColorSpaceRef space=CGColorSpaceCreateDeviceRGB();
    if(!space) return false;
    CGContextRef ctx=CGBitmapContextCreate(src.data(),w,h,8,w*4,space,
        static_cast<uint32_t>(kCGBitmapByteOrder32Big)|static_cast<uint32_t>(kCGImageAlphaPremultipliedLast));
    CGColorSpaceRelease(space);
    if(!ctx) return false;
    CGContextDrawImage(ctx,CGRectMake(0,0,w,h),page);
    CGContextRelease(ctx);
    const auto col=weights(w,side,false),row=weights(h,side,false);
    const auto cols=weights(w,W,true),rows=weights(h,H,true);
    Gray tmp(side*h*3);
    vector<float> line(W*h);
    for(int y=0;y<h;y++){
        const uint8_t *base=&src[y*w*4];
        for(int x=0;x<side;x++) for(int c=0;c<3;c++){
            double sum=0;
            for(Tap s:col[x]) sum+=s.weight*base[s.index*4+c];
            tmp[(y*side+x)*3+c]=uint8_t(sum+.5);
        }
        for(int x=0;x<W;x++){
            double sum=0;
            for(Tap s:cols[x]){
                auto p=base+s.index*4;
                sum+=s.weight*((299*p[0]+587*p[1]+114*p[2])/1000);
            }
            line[y*W+x]=float(sum);
        }
    }
    const float mean[]={.485f,.456f,.406f},dev[]={.229f,.224f,.225f};
    tensor.resize(3*side*side);
    for(int y=0;y<side;y++) for(int x=0;x<side;x++) for(int c=0;c<3;c++){
        double sum=0;
        for(Tap s:row[y]) sum+=s.weight*tmp[(s.index*side+x)*3+c];
        tensor[(c*side+y)*side+x]=(float(int(sum+.5))/255.f-mean[c])/dev[c];
    }
    gray.resize(W*H);
    for(int y=0;y<H;y++) for(int x=0;x<W;x++){
        double sum=0;
        for(Tap s:rows[y]) sum+=s.weight*line[s.index*W+x];
        gray[y*W+x]=uint8_t(sum+.5);
    }
    return true;
}
struct RunBuffers {
    const OrtApi *ort;
    OrtMemoryInfo *cpu=nullptr;
    OrtValue *input=nullptr,*out[2]={nullptr,nullptr};
    explicit RunBuffers(const OrtApi *api):ort(api){}
    ~RunBuffers(){
        for(auto result:out) if(result) ort->ReleaseValue(result);
        if(input) ort->ReleaseValue(input);
        if(cpu) ort->ReleaseMemoryInfo(cpu);
    }
    const float *get(int i,int columns) const {
        if(!out[i]) return nullptr;
        OrtTensorTypeAndShapeInfo *shape=nullptr;
        if(!ok(ort,ort->GetTensorTypeAndShape(out[i],&shape))) return nullptr;
        size_t rank=0;
        ONNXTensorElementDataType type;
        int64_t dims[3]={};
        void *p=nullptr;
        bool valid=ok(ort,ort->GetTensorElementType(shape,&type))&&type==ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT
            && ok(ort,ort->GetDimensionsCount(shape,&rank)) && rank==3
            && ok(ort,ort->GetDimensions(shape,dims,3)) && dims[0]==1 && dims[1]==300 && dims[2]==columns
            && ok(ort,ort->GetTensorMutableData(out[i],&p));
        ort->ReleaseTensorTypeAndShapeInfo(shape);
        return valid ? static_cast<const float *>(p) : nullptr;
    }
};
static NSArray<NSValue *> *valuesFor(const Boxes &boxes) {
    NSMutableArray<NSValue *> *result=[NSMutableArray arrayWithCapacity:boxes.size()];
    for(auto q:boxes) {
        CGRect rect=CGRectMake(q.l/300.,q.t/425.,q.length(0)/300.,q.length(1)/425.);
        [result addObject:[NSValue valueWithCGRect:rect]];
    }
    return result;
}
static Boxes detect(const OrtApi *ort,OrtSession *session,OrtRunOptions *request,
                    CGImageRef page,double deadline,PJPanelRequest *plan){
    vector<float> rgb;
    Gray gray;
    if(!inputs(page,rgb,gray)||uptime()>=deadline) return {};
    RunBuffers data(ort);
    const int64_t dims[]={1,3,side,side};
    if(!ok(ort,ort->CreateCpuMemoryInfo(OrtArenaAllocator,OrtMemTypeDefault,&data.cpu))||
       !ok(ort,ort->CreateTensorWithDataAsOrtValue(data.cpu,rgb.data(),rgb.size()*sizeof(float),dims,4,
                         ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,&data.input))) return {};
    const char *names[]={"input"},*outputs[]={"dets","labels"};
    const OrtValue *args[]={data.input};
    if(!ok(ort,ort->Run(session,request,names,args,1,outputs,2,data.out))||uptime()>=deadline) return {};
    const float *loc=data.get(0,4),*logits=data.get(1,5);
    if(!loc||!logits) return {};
    Frames raw;
    Boxes text;
    for(int i=0;i<300;i++) {
        auto p=loc+i*4;
        double score=1./(1.+std::exp(-double(logits[5*i+1])));
        double caption=1./(1.+std::exp(-double(logits[5*i+2])));
        if(!std::isfinite(score)||!std::isfinite(caption)) return {};
        if(score<.4&&caption<.5) continue;
        for(int j=0;j<4;j++) if(!std::isfinite(p[j])) return {};
        Box q{std::max(0.,(p[0]-p[2]*.5)*300),std::max(0.,(p[1]-p[3]*.5)*425),
              std::min(300.,(p[0]+p[2]*.5)*300),std::min(425.,(p[1]+p[3]*.5)*425)};
        if(q.area()<=0) return {};
        if(score>=.4) raw.push_back({q,score});
        if(caption>=.5) text.push_back(q);
    }
    double begin=uptime();
    int kind=0;
    auto views=pjpanels::windows(raw,text,gray,plan.orderMode,plan.leftFirst,&kind);
    plan.layoutKind=kind;
    plan.bodyPage=views.size()>=2 && (kind==2 || (kind==1 && !text.empty()));
    // Both options keep the existing seam and missing-ink checks. One model pass.
    if(kind==3 && plan.orderMode==0)
        plan.rowViews=valuesFor(pjpanels::windows(raw,text,gray,1,plan.leftFirst));
    plan.layoutMS=(uptime()-begin)*1000;
    return views;
}
}

@interface PJPanelRequest ()
- (OrtRunOptions *)start:(const OrtApi *)api until:(double)deadline;
@end

@implementation PJPanelRequest {
    const OrtApi *_api;
    OrtRunOptions *_run;
    BOOL _cancelled;
}
- (OrtRunOptions *)start:(const OrtApi *)api until:(double)deadline {
    @synchronized(self) {
        double remaining=deadline-uptime();
        if(_cancelled||_run||remaining<=0) return nullptr;
        _api=api;
        if(!ok(api,api->CreateRunOptions(&_run))) return nullptr;
        __weak PJPanelRequest *weakSelf=self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(remaining*NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{ [weakSelf cancel]; });
        return _run;
    }
}
- (void)cancel {
    @synchronized(self) {
        if(!_cancelled&&_run) ok(_api,_api->RunOptionsSetTerminate(_run));
        _cancelled=YES;
    }
}
- (void)dealloc { if(_run) _api->ReleaseRunOptions(_run); }
@end

// Lifetime is limited to the experimental reader. All access to the model
// happens inside Painter.shared, including lazy initialization.
@implementation PJPanelDetector {
    const OrtApi *_ort;
    OrtEnv *_env;
    OrtSession *_session;
    BOOL _attempted;
}
- (BOOL)openSession {
    if(_attempted) return _session!=nullptr;
    _attempted=YES;
    NSString *path=[[NSBundle mainBundle] pathForResource:@"manga-panel-rfdetr-med-576" ofType:@"onnx"];
    _ort=OrtGetApiBase()->GetApi(ORT_API_VERSION);
    if(!path||!_ort) return NO;
    OrtSessionOptions *opts=nullptr;
    bool ready=ok(_ort,_ort->CreateEnv(ORT_LOGGING_LEVEL_ERROR,"PocketJM-Panels",&_env))
        && ok(_ort,_ort->CreateSessionOptions(&opts))
        && ok(_ort,_ort->SetIntraOpNumThreads(opts,2))
        && ok(_ort,_ort->SetInterOpNumThreads(opts,1))
        && ok(_ort,_ort->DisableCpuMemArena(opts))
        && ok(_ort,_ort->CreateSession(_env,path.fileSystemRepresentation,opts,&_session));
    if(opts) _ort->ReleaseSessionOptions(opts);
    return ready;
}
- (NSArray<NSValue *> *)windowsForImage:(UIImage *)image request:(PJPanelRequest *)request
                              deadline:(NSTimeInterval)deadline {
    CGImageRef page=image.CGImage;
    if(!page||CGImageGetWidth(page)>CGImageGetHeight(page)||uptime()>=deadline) return @[];
    try {
        if(![self openSession]) return @[];
        OrtRunOptions *run=[request start:_ort until:deadline];
        if(!run) return @[];
        auto boxes=detect(_ort,_session,run,page,deadline,request);
        if(uptime()>=deadline) return @[];
        return valuesFor(boxes);
    } catch (...) {
        return @[];
    }
}
- (void)dealloc {
    if(_session) _ort->ReleaseSession(_session);
    if(_env) _ort->ReleaseEnv(_env);
}
@end
