#import <Foundation/Foundation.h>
FOUNDATION_EXPORT void PJResetTimer(void);
FOUNDATION_EXPORT double PJPredictionSeconds(void);
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *PJRun(NSString *code, NSString *directory, int mode);
FOUNDATION_EXPORT NSString *PJDecodeBackground(NSString *raw, NSString *output, NSString *url, int scramble, BOOL decode);
FOUNDATION_EXPORT void PJWarm(void);
FOUNDATION_EXPORT int PJStage(void);
FOUNDATION_EXPORT double PJFirst(void);
FOUNDATION_EXPORT int PJTotal(void);
FOUNDATION_EXPORT int PJLimit(void);
FOUNDATION_EXPORT long long PJBytes(void);
FOUNDATION_EXPORT void PJCancel(void);
FOUNDATION_EXPORT int PJCount(void);
NS_ASSUME_NONNULL_END
NS_ASSUME_NONNULL_BEGIN
@interface PJModel : NSObject
- (nullable instancetype)initWithPath:(NSString *)path error:(NSError **)error;
- (nullable instancetype)initWithPath:(NSString *)path accelerate:(BOOL)accelerate error:(NSError **)error;
- (nullable NSData *)infer:(NSMutableData *)data width:(NSInteger)w height:(NSInteger)h channels:(NSInteger)c error:(NSError **)error;
- (nullable NSArray<NSData *> *)predict:(NSArray<NSData *> *)buffers width:(NSInteger)w height:(NSInteger)h error:(NSError **)error;
@end
NS_ASSUME_NONNULL_END

#import "PJPanelDetector.h"
