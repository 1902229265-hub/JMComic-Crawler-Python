#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *PJRun(NSString *code, NSString *directory, int mode);
FOUNDATION_EXPORT int PJTotal(void);
FOUNDATION_EXPORT int PJLimit(void);
FOUNDATION_EXPORT long long PJBytes(void);
FOUNDATION_EXPORT void PJCancel(void);
FOUNDATION_EXPORT int PJCount(void);
NS_ASSUME_NONNULL_END
