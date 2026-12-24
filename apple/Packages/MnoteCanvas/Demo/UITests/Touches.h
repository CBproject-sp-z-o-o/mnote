#import <XCTest/XCTest.h>

/// Real touches with several fingers, which XCUITest only offers as fixed gestures. Uses the event
/// synthesis XCUITest itself is built on (private, as WebDriverAgent does).
@interface Touches : NSObject
/// Each finger is a list of {x, y, t}: it goes down at the first and lifts at the last. Points are
/// screen points, t in seconds. Returns at once; `done` gets called when the fingers are up.
+ (void)perform:(NSArray<NSArray<NSArray<NSNumber *> *> *> *)fingers done:(void (^)(NSError *_Nullable))done;
@end
