#import <Foundation/Foundation.h>
#import "AgentDeckTestObserverHook.h"

void agentdeck_test_observer_hook_anchor(void) {}

@interface AgentDeckTestObserverAutoLoader : NSObject
@end

@implementation AgentDeckTestObserverAutoLoader

+ (void)load {
    Class observerClass = NSClassFromString(@"AgentDeckXCTestEventObserver");
    if (observerClass == Nil) {
        return;
    }
    SEL installSel = NSSelectorFromString(@"installIfConfigured");
    if ([observerClass respondsToSelector:installSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        [observerClass performSelector:installSel];
#pragma clang diagnostic pop
    }
}

@end
