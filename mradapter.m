// mradapter.m — tiny helper that reads macOS "Now Playing" (MediaRemote) and prints JSON.
// Loaded into /usr/bin/perl (an Apple-signed process), which MediaRemote still answers on
// recent macOS where third-party apps are refused. Runs in the constructor, prints, exits.
//
// Usage (done by NotchBar):   perl -e 'require DynaLoader; DynaLoader::dl_load_file($ARGV[0],1); sleep 3' mradapter.dylib
//   MR_CMD=<n> in the environment sends a command instead (0 play, 1 pause, 2 toggle, 4 next, 5 previous).

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

typedef void (*MRGetInfoFn)(dispatch_queue_t, void (^)(CFDictionaryRef));
typedef void (*MRIsPlayingFn)(dispatch_queue_t, void (^)(Boolean));
typedef Boolean (*MRSendCommandFn)(int, CFDictionaryRef);

static void emit(NSDictionary *out) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
    if (json) fwrite(json.bytes, 1, json.length, stdout);
    printf("\n");
    fflush(stdout);
}

__attribute__((constructor))
static void mradapter_main(void) {
    @autoreleasepool {
        void *h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
        if (!h) { emit(@{@"error": @"no MediaRemote"}); exit(0); }

        const char *cmd = getenv("MR_CMD");
        if (cmd && *cmd) {
            MRSendCommandFn send = (MRSendCommandFn)dlsym(h, "MRMediaRemoteSendCommand");
            if (send) send(atoi(cmd), NULL);
            usleep(250000);
            emit(@{@"ok": @YES});
            exit(0);
        }

        MRGetInfoFn get = (MRGetInfoFn)dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
        if (!get) { emit(@{@"error": @"no symbol"}); exit(0); }

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSDictionary *info = nil;
        get(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(CFDictionaryRef d) {
            if (d) info = [(__bridge NSDictionary *)d copy];
            dispatch_semaphore_signal(sem);
        });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));

        // Authoritative play state (the info dictionary's playback rate is often missing).
        MRIsPlayingFn isPlaying = (MRIsPlayingFn)dlsym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        __block Boolean playing = NO;
        __block BOOL gotPlaying = NO;
        if (isPlaying) {
            dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
            isPlaying(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(Boolean p) {
                playing = p;
                gotPlaying = YES;
                dispatch_semaphore_signal(sem2);
            });
            dispatch_semaphore_wait(sem2, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_SEC));
        }

        NSMutableDictionary *out = [NSMutableDictionary new];
        if (gotPlaying) out[@"playing"] = @(playing);
        if (info) {
            id t = info[@"kMRMediaRemoteNowPlayingInfoTitle"];        if ([t isKindOfClass:NSString.class]) out[@"title"] = t;
            id a = info[@"kMRMediaRemoteNowPlayingInfoArtist"];       if ([a isKindOfClass:NSString.class]) out[@"artist"] = a;
            id al = info[@"kMRMediaRemoteNowPlayingInfoAlbum"];       if ([al isKindOfClass:NSString.class]) out[@"album"] = al;
            id r = info[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"]; if ([r isKindOfClass:NSNumber.class]) out[@"rate"] = r;
            id art = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
            if ([art isKindOfClass:NSData.class]) out[@"artwork"] = [(NSData *)art base64EncodedStringWithOptions:0];
        }
        emit(out);
        exit(0);
    }
}
