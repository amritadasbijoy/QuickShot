#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Text size, or zero when the system text code throws an exception.
/// macOS has crashed the app this way in the capture overlay, and Swift cannot catch it.
NSSize QSSafeTextSize(NSString *text, NSDictionary<NSAttributedStringKey, id> *attributes);

/// Draws the text, or nothing when the system text code throws an exception.
void QSSafeDrawText(NSString *text, NSPoint point, NSDictionary<NSAttributedStringKey, id> *attributes);

NS_ASSUME_NONNULL_END
