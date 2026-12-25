#import "Touches.h"
#import <objc/message.h>

@implementation Touches
+ (void)perform:(NSArray<NSArray<NSArray<NSNumber *> *> *> *)fingers done:(void (^)(NSError *_Nullable))done {
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    id record = ((id (*)(id, SEL, id, long))objc_msgSend)(
        [recordClass alloc], NSSelectorFromString(@"initWithName:interfaceOrientation:"), @"touches",
        (long)UIInterfaceOrientationPortrait);
    for (NSArray<NSArray<NSNumber *> *> *finger in fingers) {
        CGPoint first = CGPointMake(finger[0][0].doubleValue, finger[0][1].doubleValue);
        id path = ((id (*)(id, SEL, CGPoint, double))objc_msgSend)(
            [pathClass alloc], NSSelectorFromString(@"initForTouchAtPoint:offset:"), first, finger[0][2].doubleValue);
        for (NSUInteger i = 1; i < finger.count; i++) {
            CGPoint p = CGPointMake(finger[i][0].doubleValue, finger[i][1].doubleValue);
            ((void (*)(id, SEL, CGPoint, double))objc_msgSend)(
                path, NSSelectorFromString(@"moveToPoint:atOffset:"), p, finger[i][2].doubleValue);
        }
        ((void (*)(id, SEL, double))objc_msgSend)(
            path, NSSelectorFromString(@"liftUpAtOffset:"), finger.lastObject[2].doubleValue + 0.01);
        ((void (*)(id, SEL, id))objc_msgSend)(record, NSSelectorFromString(@"addPointerEventPath:"), path);
    }
    id synthesizer = [XCUIDevice.sharedDevice valueForKey:@"eventSynthesizer"];
    ((id (*)(id, SEL, id, id))objc_msgSend)(
        synthesizer, NSSelectorFromString(@"synthesizeEvent:completion:"), record, ^(BOOL ok, NSError *error) {
            done(error);
        });
}
@end
