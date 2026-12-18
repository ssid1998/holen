#import "Foundation/Foundation.h"

// Safari Web Extension principal class for the Holen Safari appex.
//
// All extension logic lives in the shared web-extension JavaScript
// (background.js, content.js, popup) that also ships to Chromium and
// Search. Safari only requires the appex bundle to name a principal
// class; this handler intentionally does nothing with native requests --
// Safari routes web-extension work to the JavaScript in Resources/.

@interface SafariExtensionHandler : NSObject
- (void)beginRequestWithExtensionContext:(id)extensionContext;
@end

@implementation SafariExtensionHandler
- (void)beginRequestWithExtensionContext:(id)extensionContext {
    [extensionContext completeRequestReturningItems:@[] completionHandler:nil];
}
@end

// Safari launches app-extension executables as plain Mach-O executables
// (same shape as Xcode-built appexes), so the binary needs an entry point
// even though Safari only loads the principal class above and never runs
// this main in anger.
int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    return 0;
}
