#!/bin/zsh
# Face ID for testRemoteLock, in a simulator: enrolls a face, then answers each Face ID the test asks for with the
# enrolled face or another one, as Simulator's Features > Face ID menu does:
#
#   iOSUITests/face-id-driver.sh start DIR UDID     # DIR as for remote-test-servers.sh, UDID the simulator's, booted
#   iOSUITests/face-id-driver.sh stop DIR
#
# Start it after the simulator boots: a boot forgets the enrolled face. The test writes "match" or "nomatch" to
# DIR/face-id once the system's Face ID shows, and waits for the file to go. The faces are Darwin notifications in the
# simulator (com.apple.BiometricKit_Sim.pearl.match and .nomatch), posted through CoreSimulator's SimDevice by a small
# program built here into DIR, which is how Simulator posts them: posted with `xcrun simctl spawn UDID notifyutil -p`
# they reached the simulator but Face ID never took them (Xcode 27.3, iOS 27.2, 2026-12-28).
set -eu
action=$1
dir=${2:A}

case $action in
start)
    udid=$3
    mkdir -p $dir
    cat > $dir/sim-notify.m <<'EOF'
// sim-notify UDID NAME [STATE]: sets the Darwin notification's state, if given, and posts it, in that simulator.
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <objc/message.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: sim-notify UDID NAME [STATE]\n"); return 2; }
        if (!dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW)) { fprintf(stderr, "no CoreSimulator\n"); return 1; }
        NSError *error = nil;
        NSString *developer = NSProcessInfo.processInfo.environment[@"DEVELOPER_DIR"] ?: @"/Applications/Xcode.app/Contents/Developer";
        id context = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(NSClassFromString(@"SimServiceContext"),
            NSSelectorFromString(@"sharedServiceContextForDeveloperDir:error:"), developer, &error);
        id set = context ? ((id (*)(id, SEL, NSError **))objc_msgSend)(context, NSSelectorFromString(@"defaultDeviceSetWithError:"), &error) : nil;
        id device = nil;
        for (id candidate in [set valueForKey:@"devices"]) {
            if ([[[candidate valueForKey:@"UDID"] UUIDString] isEqualToString:@(argv[1])]) device = candidate;
        }
        if (!device) { fprintf(stderr, "no simulator %s %s\n", argv[1], error.description.UTF8String ?: ""); return 1; }
        NSString *name = @(argv[2]);
        if (argc > 3 && !((BOOL (*)(id, SEL, unsigned long long, id, NSError **))objc_msgSend)(device,
                NSSelectorFromString(@"darwinNotificationSetState:name:error:"), strtoull(argv[3], NULL, 10), name, &error)) {
            fprintf(stderr, "%s\n", error.description.UTF8String); return 1;
        }
        if (!((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(device, NSSelectorFromString(@"postDarwinNotification:error:"), name, &error)) {
            fprintf(stderr, "%s\n", error.description.UTF8String); return 1;
        }
        return 0;
    }
}
EOF
    xcrun clang -fobjc-arc -framework Foundation $dir/sim-notify.m -o $dir/sim-notify
    $dir/sim-notify $udid com.apple.BiometricKit.enrollmentChanged 1
    rm -f $dir/face-id
    (
        while true; do
            if [[ -f $dir/face-id ]]; then
                answer=$(<$dir/face-id)
                $dir/sim-notify $udid com.apple.BiometricKit_Sim.pearl.$answer
                # The enrolled face twice: Face ID can show a moment before it looks.
                [[ $answer == match ]] && { sleep 0.6; $dir/sim-notify $udid com.apple.BiometricKit_Sim.pearl.match; }
                rm -f $dir/face-id
            fi
            sleep 0.2
        done
    ) > /dev/null 2>&1 &
    print $! > $dir/face-id-driver.pid
    ;;
stop)
    [[ -f $dir/face-id-driver.pid ]] && kill $(cat $dir/face-id-driver.pid) 2>/dev/null || true
    rm -f $dir/face-id-driver.pid $dir/face-id
    ;;
esac
