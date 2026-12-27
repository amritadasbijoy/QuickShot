#import "SafeText.h"

NSSize QSSafeTextSize(NSString *text, NSDictionary<NSAttributedStringKey, id> *attributes) {
    @try {
        return [text sizeWithAttributes:attributes];
    } @catch (NSException *exception) {
        NSLog(@"QuickShot: could not measure overlay text: %@", exception.reason);
        return NSZeroSize;
    }
}

void QSSafeDrawText(NSString *text, NSPoint point, NSDictionary<NSAttributedStringKey, id> *attributes) {
    @try {
        [text drawAtPoint:point withAttributes:attributes];
    } @catch (NSException *exception) {
        NSLog(@"QuickShot: could not draw overlay text: %@", exception.reason);
    }
}
