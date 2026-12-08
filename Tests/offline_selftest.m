#import <Foundation/Foundation.h>
#import "../Sources/HHAdvertisement.h"
#import "../Sources/HHRecoveryEngine.h"
#include <stdio.h>

int main(int argc, const char *argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        int adv = HHAdvertisementRunSelfTests();
        if (adv != 0) {
            fprintf(stderr, "FAIL: HHAdvertisementRunSelfTests returned %d\n", adv);
            return 1;
        }
        NSString *err = [HHRecoveryEngine runOfflineSelfTests];
        if (err != nil) {
            fprintf(stderr, "FAIL: HHRecoveryEngine.runOfflineSelfTests: %s\n", err.UTF8String);
            return 1;
        }
        puts("PASS: All HunghohoRecoveryIOS offline C & Obj-C self-tests succeeded.");
        return 0;
    }
}
