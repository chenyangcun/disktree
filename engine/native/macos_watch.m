#include "macos_scan.h"

#ifdef __APPLE__

#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <string.h>

#define DT_WATCH_QUEUE_CAP 32
#define DT_WATCH_PATH_CAP 1024

typedef struct {
    char items[DT_WATCH_QUEUE_CAP][DT_WATCH_PATH_CAP];
    int32_t head;
    int32_t tail;
    int32_t count;
} DTPathQueue;

static pthread_mutex_t g_watch_mu = PTHREAD_MUTEX_INITIALIZER;
static DTPathQueue g_dir_q;
static DTPathQueue g_trash_q;
static FSEventStreamRef g_dir_stream = NULL;
static FSEventStreamRef g_trash_stream = NULL;
static dispatch_queue_t g_watch_dq = nil;
static char g_trash_prefix[DT_WATCH_PATH_CAP];

static void q_push_unique(DTPathQueue *q, const char *path) {
    if (!path || path[0] == '\0') return;
    size_t len = strlen(path);
    if (len >= DT_WATCH_PATH_CAP) return;
    // Deduplicate against queued entries to avoid flooding incremental rescans.
    for (int32_t i = 0; i < q->count; i++) {
        int32_t idx = (q->head + i) % DT_WATCH_QUEUE_CAP;
        if (strcmp(q->items[idx], path) == 0) return;
    }
    if (q->count >= DT_WATCH_QUEUE_CAP) {
        // Drop oldest when saturated.
        q->head = (q->head + 1) % DT_WATCH_QUEUE_CAP;
        q->count--;
    }
    memcpy(q->items[q->tail], path, len + 1);
    q->tail = (q->tail + 1) % DT_WATCH_QUEUE_CAP;
    q->count++;
}

static int32_t q_pop(DTPathQueue *q, uint8_t *out, size_t cap) {
    if (q->count == 0 || !out || cap == 0) return 0;
    const char *src = q->items[q->head];
    size_t len = strlen(src);
    if (len > cap) len = cap;
    memcpy(out, src, len);
    q->head = (q->head + 1) % DT_WATCH_QUEUE_CAP;
    q->count--;
    return (int32_t)len;
}

static int is_noisy_path(const char *p) {
    if (!p) return 1;
    if (strstr(p, ".DS_Store") != NULL) return 1;
    if (strstr(p, "/Application Support/disktree/") != NULL) return 1;
    if (strstr(p, "/.git/objects/") != NULL) return 1;
    if (strstr(p, "/.Trash/") != NULL) return 1;
    if (strstr(p, "/Library/Metadata/") != NULL) return 1;
    if (strstr(p, "/Library/Biome/") != NULL) return 1;
    if (strstr(p, "/Library/Caches/CloudKit/") != NULL) return 1;
    if (strstr(p, "/Library/Containers/") != NULL) return 1;
    if (strstr(p, "/Library/Group Containers/") != NULL) return 1;
    if (strstr(p, "/Library/Logs/") != NULL) return 1;
    if (strstr(p, "/Application Support/LarkShell/") != NULL) return 1;
    if (strstr(p, "/Application Support/Google/") != NULL) return 1;
    if (strstr(p, "/Application Support/Slack/") != NULL) return 1;
    if (strstr(p, "/Library/Saved Application State/") != NULL) return 1;
    if (strstr(p, "/Library/HTTPStorages/") != NULL) return 1;
    return 0;
}

static void dir_fs_callback(
    ConstFSEventStreamRef streamRef,
    void *clientCallBackInfo,
    size_t numEvents,
    void *eventPaths,
    const FSEventStreamEventFlags eventFlags[],
    const FSEventStreamEventId eventIds[]
) {
    (void)streamRef;
    (void)clientCallBackInfo;
    (void)eventFlags;
    (void)eventIds;
    char **paths = (char **)eventPaths;
    pthread_mutex_lock(&g_watch_mu);
    for (size_t i = 0; i < numEvents; i++) {
        const char *p = paths[i];
        if (!p || is_noisy_path(p)) continue;
        // Trim trailing slash for consistent Tree.find_node matching.
        char buf[DT_WATCH_PATH_CAP];
        size_t len = strlen(p);
        if (len == 0 || len >= DT_WATCH_PATH_CAP) continue;
        memcpy(buf, p, len + 1);
        while (len > 1 && buf[len - 1] == '/') {
            buf[--len] = '\0';
        }
        q_push_unique(&g_dir_q, buf);
    }
    pthread_mutex_unlock(&g_watch_mu);
}

static void trash_fs_callback(
    ConstFSEventStreamRef streamRef,
    void *clientCallBackInfo,
    size_t numEvents,
    void *eventPaths,
    const FSEventStreamEventFlags eventFlags[],
    const FSEventStreamEventId eventIds[]
) {
    (void)streamRef;
    (void)clientCallBackInfo;
    (void)eventIds;
    char **paths = (char **)eventPaths;
    pthread_mutex_lock(&g_watch_mu);
    size_t tp_len = strlen(g_trash_prefix);
    for (size_t i = 0; i < numEvents; i++) {
        const char *p = paths[i];
        if (!p) continue;
        FSEventStreamEventFlags fl = eventFlags[i];
        int is_add = (fl & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed)) != 0;
        if (!is_add) continue;
        // Only watch top-level *.app bundles dropped into ~/.Trash (skip DiskTree.app).
        if (tp_len > 0 && strncmp(p, g_trash_prefix, tp_len) != 0) continue;
        const char *rel = p + tp_len;
        if (rel[0] == '/') rel++;
        if (strchr(rel, '/') != NULL) continue;
        size_t rlen = strlen(rel);
        if (rlen < 5 || strcmp(rel + rlen - 4, ".app") != 0) continue;
        if (strcmp(rel, "DiskTree.app") == 0) continue;
        // Verify it still exists in Trash (rename-out fires Renamed too).
        if (dt_mac_path_exists(p) <= 0) continue;
        q_push_unique(&g_trash_q, p);
    }
    pthread_mutex_unlock(&g_watch_mu);
}

int32_t dt_mac_watch_start(const char *home_path) {
    if (!home_path || home_path[0] == '\0') return -1;
    dt_mac_watch_stop();

    @autoreleasepool {
        NSString *home = [NSString stringWithUTF8String:home_path];
        if (!home) return -1;
        NSString *trash = [home stringByAppendingPathComponent:@".Trash"];

        pthread_mutex_lock(&g_watch_mu);
        memset(&g_dir_q, 0, sizeof(g_dir_q));
        memset(&g_trash_q, 0, sizeof(g_trash_q));
        const char *t_utf8 = trash.UTF8String;
        size_t tl = strlen(t_utf8);
        if (tl >= DT_WATCH_PATH_CAP) tl = DT_WATCH_PATH_CAP - 1;
        memcpy(g_trash_prefix, t_utf8, tl);
        g_trash_prefix[tl] = '\0';
        pthread_mutex_unlock(&g_watch_mu);

        if (!g_watch_dq) {
            g_watch_dq = dispatch_queue_create("com.disktree.fsevents", DISPATCH_QUEUE_SERIAL);
        }

        // Directory-level coalesced FSEvents on home (30.0s latency = very calm & low CPU).
        NSArray *dirPaths = @[home];
        g_dir_stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            dir_fs_callback,
            NULL,
            (__bridge CFArrayRef)dirPaths,
            kFSEventStreamEventIdSinceNow,
            30.0,
            kFSEventStreamCreateFlagNone
        );
        if (g_dir_stream) {
            FSEventStreamSetDispatchQueue(g_dir_stream, g_watch_dq);
            FSEventStreamStart(g_dir_stream);
        }

        // File-level FSEvents on ~/.Trash for instant Sentinel .app drop alerts.
        NSArray *trashPaths = @[trash];
        g_trash_stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            trash_fs_callback,
            NULL,
            (__bridge CFArrayRef)trashPaths,
            kFSEventStreamEventIdSinceNow,
            0.5,
            kFSEventStreamCreateFlagFileEvents
        );
        if (g_trash_stream) {
            FSEventStreamSetDispatchQueue(g_trash_stream, g_watch_dq);
            FSEventStreamStart(g_trash_stream);
        }
    }
    return 0;
}

void dt_mac_watch_stop(void) {
    if (g_dir_stream) {
        FSEventStreamStop(g_dir_stream);
        FSEventStreamInvalidate(g_dir_stream);
        FSEventStreamRelease(g_dir_stream);
        g_dir_stream = NULL;
    }
    if (g_trash_stream) {
        FSEventStreamStop(g_trash_stream);
        FSEventStreamInvalidate(g_trash_stream);
        FSEventStreamRelease(g_trash_stream);
        g_trash_stream = NULL;
    }
}

int32_t dt_mac_watch_has_dir(void) {
    return __atomic_load_n(&g_dir_q.count, __ATOMIC_RELAXED) > 0 ? 1 : 0;
}

int32_t dt_mac_watch_has_trash(void) {
    return __atomic_load_n(&g_trash_q.count, __ATOMIC_RELAXED) > 0 ? 1 : 0;
}

int32_t dt_mac_watch_poll_dir(uint8_t *out_path, size_t out_cap) {
    pthread_mutex_lock(&g_watch_mu);
    int32_t n = q_pop(&g_dir_q, out_path, out_cap);
    pthread_mutex_unlock(&g_watch_mu);
    return n;
}

int32_t dt_mac_watch_poll_trashed_app(uint8_t *out_path, size_t out_cap) {
    pthread_mutex_lock(&g_watch_mu);
    int32_t n = q_pop(&g_trash_q, out_path, out_cap);
    pthread_mutex_unlock(&g_watch_mu);
    return n;
}

int32_t dt_mac_move_item_safe(const char *src_path, const char *dst_path) {
    if (!src_path || !dst_path) return -1;
    @autoreleasepool {
        NSString *src = [NSString stringWithUTF8String:src_path];
        NSString *dst = [NSString stringWithUTF8String:dst_path];
        if (!src || !dst) return -1;
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dstParent = [dst stringByDeletingLastPathComponent];
        if (dstParent.length > 0 && ![fm fileExistsAtPath:dstParent]) {
            NSError *mkErr = nil;
            if (![fm createDirectoryAtPath:dstParent withIntermediateDirectories:YES attributes:nil error:&mkErr]) {
                return -2;
            }
        }
        NSError *mvErr = nil;
        if (![fm moveItemAtPath:src toPath:dst error:&mvErr]) {
            return -3;
        }
        return 0;
    }
}

#else

int32_t dt_mac_watch_start(const char *home_path) { (void)home_path; return 0; }
void dt_mac_watch_stop(void) {}
int32_t dt_mac_watch_has_dir(void) { return 0; }
int32_t dt_mac_watch_has_trash(void) { return 0; }
int32_t dt_mac_watch_poll_dir(uint8_t *out_path, size_t out_cap) { (void)out_path; (void)out_cap; return 0; }
int32_t dt_mac_watch_poll_trashed_app(uint8_t *out_path, size_t out_cap) { (void)out_path; (void)out_cap; return 0; }
int32_t dt_mac_move_item_safe(const char *src_path, const char *dst_path) { (void)src_path; (void)dst_path; return -1; }

#endif
