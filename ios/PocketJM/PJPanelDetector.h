#import <Foundation/Foundation.h>
#import <UIKit/UIImage.h>

NS_ASSUME_NONNULL_BEGIN
// Per-request cancellation cannot accidentally terminate the following page.
@interface PJPanelRequest : NSObject
- (void)cancel;
@end

@interface PJPanelDetector : NSObject
- (NSArray<NSValue *> *)windowsForImage:(UIImage *)image
                               request:(PJPanelRequest *)request
                              deadline:(NSTimeInterval)deadline
    NS_SWIFT_NAME(windows(image:request:deadline:));
@end
NS_ASSUME_NONNULL_END
