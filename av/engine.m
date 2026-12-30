// AVFoundation playback engine for bloodradio.
//
// The engine is main-thread affine: the app's main loop drives AVFoundation,
// exactly as a Cocoa app does. `av_pump_ms` spins the main CFRunLoop briefly so
// a terminal app (which owns the main thread) delivers AVFoundation's
// runloop-scheduled callbacks; a native window app already has that loop.
//
// Status is read live from AVPlayerItem / AVPlayer; the only stored state is
// the current ICY title, written by the metadata delegate on its own queue.

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {
    AV_STATUS_IDLE = 0,
    AV_STATUS_LOADING = 1,
    AV_STATUS_PLAYING = 2,
    AV_STATUS_PAUSED = 3,
    AV_STATUS_FAILED = 4,
};

static pthread_mutex_t gTitleLock = PTHREAD_MUTEX_INITIALIZER;
static char gTitle[512];
// Generation of the current stream, guarded by gTitleLock. Bumped on every
// play/stop; a metadata delegate only writes the title while its generation
// is still current, so groups queued by a previous stream (delivered on the
// serial meta queue, possibly after the switch) are dropped instead of
// landing under the new station.
static uint64_t gTitleGen = 0;

static uint64_t next_title_gen(void) {
    pthread_mutex_lock(&gTitleLock);
    uint64_t g = ++gTitleGen;
    pthread_mutex_unlock(&gTitleLock);
    return g;
}

static void clear_title(void) {
    pthread_mutex_lock(&gTitleLock);
    gTitle[0] = '\0';
    pthread_mutex_unlock(&gTitleLock);
}

static void set_title_if_current(uint64_t gen, const char *cs) {
    pthread_mutex_lock(&gTitleLock);
    if (gen == gTitleGen) {
        size_t cap = sizeof(gTitle) - 1;
        size_t total = strlen(cs);
        size_t n = total < cap ? total : cap;
        // Back off to a UTF-8 scalar boundary: a hard 511-byte cut through a
        // multi-byte sequence would make the whole title undecodable in
        // Blood (from_utf8_slice ?? ""), losing a perfectly good title.
        // When truncated, walk back over continuation bytes to the lead
        // byte; drop the partial sequence unless it fits whole in the cap.
        if (total > cap) {
            while (n > 0 && (((unsigned char)cs[n - 1]) & 0xC0) == 0x80) { n--; }
            if (n > 0) {
                unsigned char lead = (unsigned char)cs[n - 1];
                size_t want = (lead & 0xE0) == 0xC0 ? 2
                            : (lead & 0xF0) == 0xE0 ? 3
                            : (lead & 0xF8) == 0xF0 ? 4 : 1;
                if (want > 1 && (n - 1) + want > cap) { n--; }
            }
        }
        memcpy(gTitle, cs, n);
        gTitle[n] = '\0';
    }
    pthread_mutex_unlock(&gTitleLock);
}

@interface AvMetaDelegate : NSObject <AVPlayerItemMetadataOutputPushDelegate>
@property (assign) uint64_t gen;
@end

@implementation AvMetaDelegate
- (void)metadataOutput:(AVPlayerItemMetadataOutput *)output
    didOutputTimedMetadataGroups:(NSArray<AVTimedMetadataGroup *> *)groups
       fromPlayerItemTrack:(AVPlayerItemTrack *)track {
    (void)output;
    (void)track;
    for (AVTimedMetadataGroup *g in groups) {
        for (AVMetadataItem *m in g.items) {
            // ICY streams send several items per group (StreamTitle, StreamUrl, ...).
            // Only StreamTitle is a track title; StreamUrl is a station logo/blank art URL.
            NSString *key = m.key != nil ? [[m.key description] lowercaseString] : @"";
            NSString *ident = m.identifier != nil ? [m.identifier lowercaseString] : @"";
            BOOL isTitle = [key isEqualToString:@"streamtitle"] ||
                           [ident isEqualToString:@"icy/streamtitle"] ||
                           [ident hasSuffix:@"/streamtitle"];
            if (!isTitle) { continue; }
            NSString *v = m.stringValue;
            if (v == nil || v.length == 0) { continue; }
            NSString *lower = [v lowercaseString];
            if ([lower hasPrefix:@"http://"] || [lower hasPrefix:@"https://"]) { continue; }
            const char *cs = v.UTF8String;
            if (cs == NULL) { continue; }
            // Drop titles from a previous stream: the generation was bumped
            // when playback switched/stopped, this delegate is stale.
            set_title_if_current(self.gen, cs);
        }
    }
}
@end

@interface AvEngine : NSObject
@property (strong) AVPlayer *player;
@property (strong) AVPlayerItem *item;
@property (strong) AVPlayerItemMetadataOutput *meta;
@property (strong) AvMetaDelegate *delegate;
@property (strong) dispatch_queue_t metaQueue;
@property (assign) bool paused;
@property (assign) bool hasItem;
@end

@implementation AvEngine

- (instancetype)init {
    self = [super init];
    if (self) {
        _metaQueue = dispatch_queue_create("bloodradio.meta", DISPATCH_QUEUE_SERIAL);
        _delegate = nil; // created per-stream in play: (stamped with its generation)
    }
    return self;
}

- (int)status {
    if (!self.hasItem || self.item == nil) { return AV_STATUS_IDLE; }
    if (self.item.status == AVPlayerItemStatusFailed) { return AV_STATUS_FAILED; }
    if (self.paused) { return AV_STATUS_PAUSED; }
    if (self.player.timeControlStatus == AVPlayerTimeControlStatusPlaying) { return AV_STATUS_PLAYING; }
    return AV_STATUS_LOADING;
}

- (void)play:(NSString *)urlString volume:(int)volume {
    [self stop];
    NSURL *u = [NSURL URLWithString:urlString];
    if (u == nil) { return; }
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:u];
    AVPlayerItemMetadataOutput *out = [[AVPlayerItemMetadataOutput alloc] initWithIdentifiers:nil];
    // Fresh delegate per stream, stamped with the new generation: callbacks
    // still queued for the previous item carry the old generation and are
    // ignored by set_title_if_current.
    AvMetaDelegate *del = [[AvMetaDelegate alloc] init];
    del.gen = next_title_gen();
    self.delegate = del;
    [out setDelegate:del queue:self.metaQueue];
    [item addOutput:out];
    AVPlayer *p = [AVPlayer playerWithPlayerItem:item];
    p.volume = volume <= 0 ? 0.0f : (volume >= 100 ? 1.0f : volume / 100.0f);
    self.meta = out;
    self.item = item;
    self.player = p;
    self.hasItem = YES;
    self.paused = NO;
    clear_title();
    [p play];
}

- (void)togglePause {
    if (!self.hasItem || self.player == nil) { return; }
    self.paused = !self.paused;
    if (self.paused) {
        [self.player pause];
    } else {
        [self.player play];
    }
}

- (void)setVolume:(int)volume {
    if (self.player == nil) { return; }
    self.player.volume = volume <= 0 ? 0.0f : (volume >= 100 ? 1.0f : volume / 100.0f);
}

- (void)stop {
    self.hasItem = NO;
    self.paused = NO;
    if (self.player != nil) { [self.player pause]; }
    self.player = nil;
    self.item = nil;
    self.meta = nil;
    // Invalidate any queued metadata callbacks, then clear the title.
    (void)next_title_gen();
    clear_title();
}

@end

static AvEngine *gEngine = nil;

static AvEngine *engine(void) {
    if (gEngine == nil) { gEngine = [[AvEngine alloc] init]; }
    return gEngine;
}

void av_engine_start(void) { (void)engine(); }

void av_play(const char *url, size_t len, int volume) {
    if (url == NULL) { return; }
    char *copy = malloc(len + 1);
    if (copy == NULL) { return; }
    memcpy(copy, url, len);
    copy[len] = '\0';
    NSString *s = [NSString stringWithUTF8String:copy];
    free(copy);
    if (s == nil) { return; }
    [engine() play:s volume:volume];
}

int av_toggle_pause(void) {
    [engine() togglePause];
    return [engine() status] == AV_STATUS_PAUSED ? 1 : 0;
}

void av_set_volume(int volume) { [engine() setVolume:volume]; }

int av_status(void) { return [engine() status]; }

/// Runs the main run loop for `ms` milliseconds so AVFoundation callbacks fire.
void av_pump_ms(int ms) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, ms <= 0 ? 0.001 : ms / 1000.0, false);
}

int av_title(char *buf, size_t cap) {
    if (buf == NULL || cap == 0) { return 0; }
    pthread_mutex_lock(&gTitleLock);
    size_t n = strlen(gTitle);
    if (n > cap - 1) { n = cap - 1; }
    memcpy(buf, gTitle, n);
    buf[n] = '\0';
    pthread_mutex_unlock(&gTitleLock);
    return (int)n;
}
