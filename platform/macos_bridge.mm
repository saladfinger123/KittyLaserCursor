// Native macOS Objective-C++17 Cocoa / AppKit / CoreGraphics FFI bridge for KittyLaserCursor.
// Implements the same C-ABI surface declared in `win32.blood` so the entire Blood 3D engine,
// animation clips, CatController physics, drift FX, yarn ball, and event loop run natively on macOS.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreFoundation/CoreFoundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CommonCrypto/CommonDigest.h>

#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <mutex>
#include <string>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kTau = 6.28318530717958647692;

struct WinPoint {
    int32_t x;
    int32_t y;
};

struct WinMonitor {
    uint64_t handle;
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
    double dpi;
};

struct WinEvent {
    int32_t kind;
    int32_t x;
    int32_t y;
    int32_t delta_x;
    int32_t delta_y;
};

struct WinMenuState {
    int32_t coat_id;
    int32_t size_px;
    int32_t opacity;
    int32_t laser_size_pct;
    int32_t laser_color_id;
    int32_t anim_loading;
    int32_t anim_typing;
    int32_t is_paused;
    int32_t autostart_on;
};

struct WinActivity {
    int32_t cursor_kind;
    uint32_t last_input_tick;
    uint32_t last_mouse_tick;
};

enum EventKind : int32_t {
    EV_NONE = 0,
    EV_MOUSE_MOVE = 1,
    EV_LEFT_DOWN = 2,
    EV_LEFT_UP = 3,
    EV_RIGHT_DOWN = 4,
    EV_MIDDLE_DOWN = 5,
    EV_WHEEL = 6,
    EV_DISPLAY_CHANGED = 7,
    EV_TRAY_RIGHT_CLICK = 8,
    EV_TRAY_DOUBLE_CLICK = 9,
    EV_TASKBAR_CREATED = 10,
    EV_QUIT = 11,
    EV_UPDATE_CHECK_DONE = 12,
    EV_UPDATE_DOWNLOAD_DONE = 13,
};

enum CursorKind : int32_t {
    CUR_UNKNOWN = 0,
    CUR_WAIT = 1,
    CUR_APPSTARTING = 2,
    CUR_HAND = 3,
    CUR_IBEAM = 4,
    CUR_SIZE = 5,
    CUR_CROSS = 6,
};

static uint32_t monotonic_ms_u32() {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    uint64_t t = mach_absolute_time();
    uint64_t ns = (t / tb.denom) * tb.numer + ((t % tb.denom) * tb.numer) / tb.denom;
    return static_cast<uint32_t>(ns / 1000000ULL);
}

static NSString* ns_from_utf8(const uint8_t* ptr, size_t len) {
    if (!ptr || len == 0) return @"";
    NSString* s = [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding];
    return s ? [s autorelease] : @"";
}

static std::string str_from_utf8(const uint8_t* ptr, size_t len) {
    if (!ptr || len == 0) return std::string();
    return std::string(reinterpret_cast<const char*>(ptr), len);
}

static std::string ascii_lower_str(const std::string& s) {
    std::string out = s;
    for (char& ch : out) {
        if (ch >= 'A' && ch <= 'Z') ch = static_cast<char>(ch + 32);
    }
    return out;
}

static std::string sanitize_filename(const std::string& name) {
    std::string out;
    out.reserve(name.size());
    for (char ch : name) {
        bool ok = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
                  (ch >= '0' && ch <= '9') || ch == '.' || ch == '-' || ch == '_';
        if (ok) out.push_back(ch);
    }
    if (out.empty()) out = "KittyLaserCursor-Update.dmg";
    return out;
}

static std::string find_sha256_in_sums(const std::string& sums, const std::string& filename) {
    std::string want = ascii_lower_str(filename);
    size_t pos = 0;
    while (pos < sums.size()) {
        size_t eol = sums.find('\n', pos);
        if (eol == std::string::npos) eol = sums.size();
        std::string line = sums.substr(pos, eol - pos);
        pos = eol + 1;
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' || line.back() == '\t')) {
            line.pop_back();
        }
        size_t start = 0;
        while (start < line.size() && (line[start] == ' ' || line[start] == '\t')) start++;
        if (start >= line.size() || line[start] == '#') continue;
        size_t sp = line.find_first_of(" \t", start);
        if (sp == std::string::npos) continue;
        std::string hash = line.substr(start, sp - start);
        if (hash.size() != 64) continue;
        size_t fstart = line.find_first_not_of(" \t*", sp);
        if (fstart == std::string::npos) continue;
        std::string fname = ascii_lower_str(line.substr(fstart));
        if (fname == want) return ascii_lower_str(hash);
    }
    return std::string();
}

static std::string sha256_file_hex(const std::string& path) {
    FILE* f = fopen(path.c_str(), "rb");
    if (!f) return std::string();
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[16384];
    size_t n = 0;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) {
        CC_SHA256_Update(&ctx, buf, static_cast<CC_LONG>(n));
    }
    fclose(f);
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    static const char kHex[] = "0123456789abcdef";
    std::string out(64, '0');
    for (int i = 0; i < 32; ++i) {
        out[i * 2] = kHex[(digest[i] >> 4) & 0xF];
        out[i * 2 + 1] = kHex[digest[i] & 0xF];
    }
    return out;
}

static CGFloat primary_screen_height() {
    NSArray<NSScreen*>* screens = [NSScreen screens];
    if (screens && screens.count > 0) {
        return screens[0].frame.size.height;
    }
    CGRect main_b = CGDisplayBounds(CGMainDisplayID());
    return main_b.size.height > 0 ? main_b.size.height : 1080.0;
}

static CGFloat max_backing_scale() {
    if (!NSApp) return 2.0;
    CGFloat best = 2.0;
    NSArray<NSScreen*>* screens = [NSScreen screens];
    if (screens && screens.count > 0) {
        best = 1.0;
        for (NSScreen* s in screens) {
            if (s.backingScaleFactor > best) best = s.backingScaleFactor;
        }
    }
    return best;
}

static NSPoint top_left_cursor_pt() {
    if (!NSApp) return NSMakePoint(700.0, 500.0);
    NSPoint p = [NSEvent mouseLocation];
    CGFloat ph = primary_screen_height();
    return NSMakePoint(p.x, ph - p.y);
}

static std::string current_executable_path() {
    uint32_t sz = 0;
    _NSGetExecutablePath(nullptr, &sz);
    if (sz == 0) return std::string();
    std::string raw(sz, '\0');
    if (_NSGetExecutablePath(&raw[0], &sz) != 0) return std::string();
    char resolved[PATH_MAX];
    if (realpath(raw.c_str(), resolved)) {
        return std::string(resolved);
    }
    return std::string(raw.c_str());
}

static std::string launch_agent_plist_path() {
    const char* home = getenv("HOME");
    if (!home || !home[0]) return std::string();
    return std::string(home) + "/Library/LaunchAgents/com.saladfinger123.KittyLaserCursor.plist";
}

// ============================================================================
// Single-instance file lock wrapper & timer handle
// ============================================================================

struct HandleObj {
    enum Kind { LOCK_FD, TIMER } kind;
    int fd = -1;
    std::atomic<uint64_t> deadline_ns{0};
};

static uint64_t now_monotonic_ns() {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    uint64_t t = mach_absolute_time();
    return (t / tb.denom) * tb.numer + ((t % tb.denom) * tb.numer) / tb.denom;
}

// ============================================================================
// Floating laser-dot overlay (macOS does not permit global NSCursor override)
// ============================================================================

struct LaserCtx {
    NSWindow* win = nil;
    int32_t size_pct = 100;
    uint32_t rgb = 0xFF0000;
    double dpi_scale = 1.0;
    int32_t mode = 0;
    CGImageRef dot_img = nullptr;
    int32_t win_px = 48;
};

static CGImageRef build_laser_image(int32_t size_pct, uint32_t rgb, CGFloat backing_scale, int32_t* out_pt_size) {
    double scale = static_cast<double>(size_pct) / 100.0;
    if (scale < 0.5) scale = 0.5;
    if (scale > 1.6) scale = 1.6;
    int32_t pt = 44;
    if (out_pt_size) *out_pt_size = pt;
    int32_t w = static_cast<int32_t>(std::ceil(pt * backing_scale));
    int32_t h = w;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(
        nullptr, w, h, 8, w * 4, cs,
        kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst
    );
    CGColorSpaceRelease(cs);
    if (!ctx) return nullptr;

    CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
    CGContextScaleCTM(ctx, backing_scale, backing_scale);

    double cx = pt * 0.5;
    double cy = pt * 0.5;
    double halo_r = 12.0 * scale;
    double core_r = 3.2 * scale;
    double ring_r = 4.6 * scale;

    CGFloat cr = static_cast<CGFloat>((rgb >> 16) & 0xFF) / 255.0;
    CGFloat cg = static_cast<CGFloat>((rgb >> 8) & 0xFF) / 255.0;
    CGFloat cb = static_cast<CGFloat>(rgb & 0xFF) / 255.0;

    // Soft glowing outer halo
    CGColorSpaceRef gcs = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[12] = {
        cr, cg, cb, 0.88,
        cr, cg, cb, 0.42,
        cr, cg, cb, 0.0
    };
    CGFloat locs[3] = {0.0, 0.48, 1.0};
    CGGradientRef grad = CGGradientCreateWithColorComponents(gcs, comps, locs, 3);
    CGColorSpaceRelease(gcs);
    if (grad) {
        CGContextDrawRadialGradient(
            ctx, grad,
            CGPointMake(cx, cy), 0.0,
            CGPointMake(cx, cy), halo_r,
            0
        );
        CGGradientRelease(grad);
    }

    // Crisp white inner ring + bright core
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 0.92);
    CGContextSetLineWidth(ctx, std::max(1.0, 1.2 * scale));
    CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - ring_r, cy - ring_r, ring_r * 2.0, ring_r * 2.0));

    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 0.98);
    CGContextFillEllipseInRect(ctx, CGRectMake(cx - core_r, cy - core_r, core_r * 2.0, core_r * 2.0));

    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return img;
}

static NSWindow* create_overlay_window(NSInteger level) {
    NSWindow* w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 64, 64)
                  styleMask:NSWindowStyleMaskBorderless
                    backing:NSBackingStoreBuffered
                      defer:NO];
    if (!w) return nil;
    [w setOpaque:NO];
    [w setBackgroundColor:[NSColor clearColor]];
    [w setHasShadow:NO];
    [w setIgnoresMouseEvents:YES];
    [w setLevel:level];
    [w setCollectionBehavior:
        NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorStationary |
        NSWindowCollectionBehaviorFullScreenAuxiliary |
        NSWindowCollectionBehaviorIgnoresCycle];
    [w setHidesOnDeactivate:NO];
    NSView* v = w.contentView;
    [v setWantsLayer:YES];
    v.layer.contentsGravity = kCAGravityResize;
    v.layer.actions = @{
        @"contents": [NSNull null],
        @"bounds": [NSNull null],
        @"position": [NSNull null],
        @"opacity": [NSNull null]
    };
    return w;
}

static void position_laser_window(LaserCtx* lc) {
    if (!lc || !lc->win || lc->mode != 1) return;
    NSPoint p = [NSEvent mouseLocation];
    CGFloat half = lc->win_px * 0.5;
    NSRect frame = NSMakeRect(std::round(p.x - half), std::round(p.y - half), lc->win_px, lc->win_px);
    [lc->win setFrame:frame display:NO];
}

// ============================================================================
// Window / Event / StatusBar / Update context
// ============================================================================

struct WindowCtx;

} // namespace

@interface KLCMenuTarget : NSObject {
@public
    int32_t selectedTag;
    WindowCtx* owner;
}
- (void)menuItemClicked:(id)sender;
- (void)statusButtonClicked:(id)sender;
@end

namespace {

struct WindowCtx {
    int32_t benchmark = 0;
    NSWindow* cat_win = nil;
    NSWindow* yarn_win = nil;
    NSStatusItem* status_item = nil;
    KLCMenuTarget* menu_target = nil;
    id global_monitor = nil;
    id local_monitor = nil;
    id screen_observer = nil;
    id app_term_observer = nil;

    std::mutex ev_mtx;
    std::vector<WinEvent> queue;
    std::atomic<uint32_t> last_mouse_tick{0};

    std::mutex upd_mtx;
    bool update_in_flight = false;
    bool download_in_flight = false;
    std::string update_body;
    std::string download_path;

    void push_event(const WinEvent& ev) {
        std::lock_guard<std::mutex> lk(ev_mtx);
        if (ev.kind == EV_MOUSE_MOVE && !queue.empty() && queue.back().kind == EV_MOUSE_MOVE) {
            queue.back() = ev;
            return;
        }
        if (queue.size() < 256) queue.push_back(ev);
    }

    bool has_events() {
        std::lock_guard<std::mutex> lk(ev_mtx);
        return !queue.empty();
    }

    bool pop_event(WinEvent* out) {
        std::lock_guard<std::mutex> lk(ev_mtx);
        if (queue.empty()) return false;
        *out = queue.front();
        queue.erase(queue.begin());
        return true;
    }
};

static LaserCtx* g_active_laser = nullptr;

static NSImage* load_status_icon() {
    NSBundle* b = [NSBundle mainBundle];
    NSString* p = [b pathForResource:@"AppIcon" ofType:@"png"];
    NSImage* img = nil;
    if (p) {
        img = [[[NSImage alloc] initWithContentsOfFile:p] autorelease];
    }
    if (!img) {
        // Fallback minimal cat-head vector icon for standalone binary outside .app bundle.
        img = [[[NSImage alloc] initWithSize:NSMakeSize(18, 18)] autorelease];
        [img lockFocus];
        [[NSColor labelColor] setFill];
        NSBezierPath* head = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(2, 2, 14, 12)];
        [head fill];
        NSBezierPath* earL = [NSBezierPath bezierPath];
        [earL moveToPoint:NSMakePoint(3, 11)];
        [earL lineToPoint:NSMakePoint(4, 17)];
        [earL lineToPoint:NSMakePoint(8, 13)];
        [earL closePath];
        [earL fill];
        NSBezierPath* earR = [NSBezierPath bezierPath];
        [earR moveToPoint:NSMakePoint(15, 11)];
        [earR lineToPoint:NSMakePoint(14, 17)];
        [earR lineToPoint:NSMakePoint(10, 13)];
        [earR closePath];
        [earR fill];
        [[NSColor systemRedColor] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(13, 1, 4, 4)] fill];
        [img unlockFocus];
    } else {
        [img setSize:NSMakeSize(18, 18)];
    }
    return img;
}

static bool http_get_bytes(const std::string& url_str, int* out_status, std::string* out_body) {
    if (out_status) *out_status = 0;
    if (out_body) out_body->clear();
    if (url_str.rfind("https://", 0) != 0) return false;
    @autoreleasepool {
        NSURL* url = [NSURL URLWithString:[NSString stringWithUTF8String:url_str.c_str()]];
        if (!url) return false;
        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:15.0];
        [req setValue:@"KittyLaserCursor/2.4.0" forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSData* resp_data = nil;
        __block NSInteger status_code = 0;
        __block NSError* req_err = nil;

        NSURLSessionDataTask* task = [[NSURLSession sharedSession]
            dataTaskWithRequest:req
              completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
                  if (data) resp_data = [data retain];
                  if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                      status_code = ((NSHTTPURLResponse*)response).statusCode;
                  }
                  if (error) req_err = [error retain];
                  dispatch_semaphore_signal(sem);
              }];
        [task resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20LL * NSEC_PER_SEC));
        dispatch_release(sem);

        bool ok = (req_err == nil && status_code >= 200 && status_code < 300 && resp_data != nil);
        if (out_status) *out_status = static_cast<int>(status_code);
        if (resp_data && out_body) {
            out_body->assign(reinterpret_cast<const char*>(resp_data.bytes), resp_data.length);
        }
        if (resp_data) [resp_data release];
        if (req_err) [req_err release];
        return ok;
    }
}

static bool http_download_file(const std::string& url_str, const std::string& dest_path) {
    if (url_str.rfind("https://", 0) != 0) return false;
    @autoreleasepool {
        NSURL* url = [NSURL URLWithString:[NSString stringWithUTF8String:url_str.c_str()]];
        if (!url) return false;
        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:60.0];
        [req setValue:@"KittyLaserCursor/2.4.0" forHTTPHeaderField:@"User-Agent"];

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block bool ok = false;
        NSString* dest_ns = [NSString stringWithUTF8String:dest_path.c_str()];

        NSURLSessionDownloadTask* task = [[NSURLSession sharedSession]
            downloadTaskWithRequest:req
                  completionHandler:^(NSURL* location, NSURLResponse* response, NSError* error) {
                      NSInteger sc = 0;
                      if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                          sc = ((NSHTTPURLResponse*)response).statusCode;
                      }
                      if (!error && sc >= 200 && sc < 300 && location) {
                          NSFileManager* fm = [NSFileManager defaultManager];
                          [fm removeItemAtPath:dest_ns error:nil];
                          NSError* mv_err = nil;
                          if ([fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:dest_ns] error:&mv_err]) {
                              ok = true;
                          }
                      }
                      dispatch_semaphore_signal(sem);
                  }];
        [task resume];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 120LL * NSEC_PER_SEC));
        dispatch_release(sem);
        return ok;
    }
}

// ============================================================================
// CoreGraphics offscreen vector canvas matching `d2d_*` semantics
// ============================================================================

struct MacCanvas {
    CGContextRef ctx = nullptr;
    CGColorSpaceRef cs = nullptr;
    CGMutablePathRef path = nullptr;
    int32_t width = 0;
    int32_t height = 0;
    int32_t px_w = 0;
    int32_t px_h = 0;
    CGFloat backing_scale = 2.0;
    double cur_alpha = 1.0;
    std::vector<double> alpha_stack;
    bool has_subpath = false;
    double cur_x = 0.0;
    double cur_y = 0.0;

    void reset_path() {
        if (path) CGPathRelease(path);
        path = CGPathCreateMutable();
        has_subpath = false;
    }

    bool ensure_context(int32_t w, int32_t h, CGFloat scale) {
        if (w <= 0 || h <= 0) return false;
        int32_t pw = static_cast<int32_t>(std::ceil(w * scale));
        int32_t ph = static_cast<int32_t>(std::ceil(h * scale));
        if (ctx && pw == px_w && ph == px_h && width == w && height == h && backing_scale == scale) {
            return true;
        }
        if (ctx) { CGContextRelease(ctx); ctx = nullptr; }
        if (!cs) cs = CGColorSpaceCreateDeviceRGB();
        ctx = CGBitmapContextCreate(
            nullptr, pw, ph, 8, pw * 4, cs,
            kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst
        );
        if (!ctx) return false;
        width = w;
        height = h;
        px_w = pw;
        px_h = ph;
        backing_scale = scale;
        return true;
    }

    void add_arc_cubic(double cx, double cy, double rx, double ry, double a0, double a1) {
        if (!path) path = CGPathCreateMutable();
        double total = a1 - a0;
        if (std::fabs(total) < 1e-9) return;
        int segs = static_cast<int>(std::ceil(std::fabs(total) / (kPi * 0.5)));
        if (segs < 1) segs = 1;
        if (segs > 16) segs = 16;
        double step = total / segs;
        double k = (4.0 / 3.0) * std::tan(step * 0.25);

        double sx = cx + rx * std::cos(a0);
        double sy = cy + ry * std::sin(a0);
        if (!has_subpath) {
            CGPathMoveToPoint(path, nullptr, sx, sy);
            has_subpath = true;
        } else {
            CGPathAddLineToPoint(path, nullptr, sx, sy);
        }

        double cur = a0;
        for (int i = 0; i < segs; ++i) {
            double nxt = cur + step;
            double c0 = std::cos(cur), s0 = std::sin(cur);
            double c1 = std::cos(nxt), s1 = std::sin(nxt);
            double p1x = cx + rx * (c0 - k * s0);
            double p1y = cy + ry * (s0 + k * c0);
            double p2x = cx + rx * (c1 + k * s1);
            double p2y = cy + ry * (s1 - k * c1);
            double ex = cx + rx * c1;
            double ey = cy + ry * s1;
            CGPathAddCurveToPoint(path, nullptr, p1x, p1y, p2x, p2y, ex, ey);
            cur = nxt;
            cur_x = ex;
            cur_y = ey;
        }
    }

    ~MacCanvas() {
        if (path) CGPathRelease(path);
        if (ctx) CGContextRelease(ctx);
        if (cs) CGColorSpaceRelease(cs);
    }
};

} // namespace

@implementation KLCMenuTarget
- (void)menuItemClicked:(id)sender {
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        selectedTag = static_cast<int32_t>([(NSMenuItem*)sender tag]);
    }
}
- (void)statusButtonClicked:(id)sender {
    (void)sender;
    if (!owner) return;
    NSEvent* ev = [NSApp currentEvent];
    WinEvent we{};
    if (ev && (ev.modifierFlags & NSEventModifierFlagOption)) {
        we.kind = EV_TRAY_DOUBLE_CLICK;
    } else {
        we.kind = EV_TRAY_RIGHT_CLICK;
    }
    owner->push_event(we);
}
@end

// ============================================================================
// C-ABI FFI surface matching `win32.blood`
// ============================================================================

extern "C" {

int32_t win_init_dpi_and_com(void) {
    return 1;
}

void win_uninit_com(void) {
}

uint64_t win_acquire_single_instance(void) {
    char path[128];
    snprintf(path, sizeof(path), "/tmp/kittylasercursor-%u.lock", static_cast<unsigned>(getuid()));
    int fd = open(path, O_CREAT | O_RDWR, 0600);
    if (fd < 0) return 0;
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return 0;
    }
    auto* h = new HandleObj();
    h->kind = HandleObj::LOCK_FD;
    h->fd = fd;
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(h));
}

void win_close_handle(uint64_t handle) {
    if (!handle) return;
    auto* h = reinterpret_cast<HandleObj*>(static_cast<uintptr_t>(handle));
    if (h->kind == HandleObj::LOCK_FD && h->fd >= 0) {
        flock(h->fd, LOCK_UN);
        close(h->fd);
    }
    delete h;
}

int32_t win_restore_cursor_scheme(void) {
    // macOS uses a non-invasive floating laser overlay and never mutates the system cursor.
    return 1;
}

int32_t win_guard_wait(uint64_t parent_handle, uint64_t active_handle) {
    (void)parent_handle;
    (void)active_handle;
    return 0;
}

uint64_t win_laser_init(void) {
    @autoreleasepool {
        auto* lc = new LaserCtx();
        lc->win = create_overlay_window(CGShieldingWindowLevel() + 2);
        CGFloat scale = max_backing_scale();
        lc->dot_img = build_laser_image(lc->size_pct, lc->rgb, scale, &lc->win_px);
        if (lc->win && lc->dot_img) {
            lc->win.contentView.layer.contents = (id)lc->dot_img;
            lc->win.contentView.layer.contentsScale = scale;
        }
        g_active_laser = lc;
        return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(lc));
    }
}

uint64_t win_laser_guard_handle(uint64_t laser_handle) {
    (void)laser_handle;
    return 0;
}

int32_t win_laser_configure(uint64_t laser_handle, int32_t size_pct, uint32_t rgb, double dpi_scale) {
    auto* lc = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!lc) return 0;
    if (lc->size_pct == size_pct && lc->rgb == rgb && std::fabs(lc->dpi_scale - dpi_scale) < 1e-4 && lc->dot_img) {
        return 1;
    }
    @autoreleasepool {
        CGFloat scale = max_backing_scale();
        int32_t new_px = 44;
        CGImageRef img = build_laser_image(size_pct, rgb, scale, &new_px);
        if (!img) return 0;
        if (lc->dot_img) CGImageRelease(lc->dot_img);
        lc->dot_img = img;
        lc->size_pct = size_pct;
        lc->rgb = rgb;
        lc->dpi_scale = dpi_scale;
        lc->win_px = new_px;
        if (lc->win) {
            lc->win.contentView.layer.contents = (id)lc->dot_img;
            lc->win.contentView.layer.contentsScale = scale;
            position_laser_window(lc);
        }
    }
    return 1;
}

int32_t win_laser_set(uint64_t laser_handle, int32_t target) {
    auto* lc = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!lc) return 0;
    @autoreleasepool {
        lc->mode = target;
        if (!lc->win) return 1;
        if (target == 1) {
            position_laser_window(lc);
            [lc->win orderFrontRegardless];
        } else {
            [lc->win orderOut:nil];
        }
    }
    return 1;
}

void win_laser_invalidate(uint64_t laser_handle) {
    auto* lc = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!lc) return;
    @autoreleasepool {
        position_laser_window(lc);
    }
}

void win_laser_destroy(uint64_t laser_handle) {
    auto* lc = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!lc) return;
    @autoreleasepool {
        if (g_active_laser == lc) g_active_laser = nullptr;
        if (lc->win) {
            [lc->win orderOut:nil];
            [lc->win close];
            [lc->win release];
        }
        if (lc->dot_img) CGImageRelease(lc->dot_img);
    }
    delete lc;
}

uint64_t win_windows_init(int32_t benchmark) {
    @autoreleasepool {
        auto* ctx = new WindowCtx();
        ctx->benchmark = benchmark;
        ctx->last_mouse_tick.store(monotonic_ms_u32());

        if (!benchmark) {
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
            if (![NSApp isRunning]) {
                [NSApp finishLaunching];
            }
            NSInteger base_level = CGShieldingWindowLevel();
            ctx->cat_win = create_overlay_window(base_level);
            ctx->yarn_win = create_overlay_window(base_level + 1);
            ctx->menu_target = [[KLCMenuTarget alloc] init];
            ctx->menu_target->owner = ctx;
            ctx->menu_target->selectedTag = 0;

            ctx->status_item = [[[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength] retain];
            if (ctx->status_item && ctx->status_item.button) {
                ctx->status_item.button.image = load_status_icon();
                ctx->status_item.button.toolTip = @"KittyLaserCursor";
                ctx->status_item.button.target = ctx->menu_target;
                ctx->status_item.button.action = @selector(statusButtonClicked:);
                [ctx->status_item.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
            }

            NSEventMask mask =
                NSEventMaskMouseMoved |
                NSEventMaskLeftMouseDragged |
                NSEventMaskRightMouseDragged |
                NSEventMaskOtherMouseDragged |
                NSEventMaskLeftMouseDown |
                NSEventMaskLeftMouseUp |
                NSEventMaskRightMouseDown |
                NSEventMaskOtherMouseDown |
                NSEventMaskScrollWheel;

            ctx->global_monitor = [[NSEvent addGlobalMonitorForEventsMatchingMask:mask handler:^(NSEvent* ev) {
                NSPoint p = top_left_cursor_pt();
                WinEvent we{};
                we.x = static_cast<int32_t>(std::lround(p.x));
                we.y = static_cast<int32_t>(std::lround(p.y));
                ctx->last_mouse_tick.store(monotonic_ms_u32());
                switch (ev.type) {
                    case NSEventTypeMouseMoved:
                    case NSEventTypeLeftMouseDragged:
                    case NSEventTypeRightMouseDragged:
                    case NSEventTypeOtherMouseDragged:
                        we.kind = EV_MOUSE_MOVE;
                        position_laser_window(g_active_laser);
                        break;
                    case NSEventTypeLeftMouseDown:
                        we.kind = EV_LEFT_DOWN;
                        break;
                    case NSEventTypeLeftMouseUp:
                        we.kind = EV_LEFT_UP;
                        break;
                    case NSEventTypeRightMouseDown:
                        we.kind = EV_RIGHT_DOWN;
                        break;
                    case NSEventTypeOtherMouseDown:
                        if (ev.buttonNumber == 2) we.kind = EV_MIDDLE_DOWN;
                        break;
                    case NSEventTypeScrollWheel:
                        we.kind = EV_WHEEL;
                        we.delta_x = static_cast<int32_t>(std::lround(ev.scrollingDeltaX * 12.0));
                        we.delta_y = static_cast<int32_t>(std::lround(ev.scrollingDeltaY * 12.0));
                        break;
                    default:
                        break;
                }
                if (we.kind != EV_NONE) ctx->push_event(we);
            }] retain];

            ctx->screen_observer = [[[NSNotificationCenter defaultCenter]
                addObserverForName:NSApplicationDidChangeScreenParametersNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification* note) {
                            (void)note;
                            WinEvent we{};
                            we.kind = EV_DISPLAY_CHANGED;
                            ctx->push_event(we);
                        }] retain];

            ctx->app_term_observer = [[[NSNotificationCenter defaultCenter]
                addObserverForName:NSApplicationWillTerminateNotification
                            object:nil
                             queue:nil
                        usingBlock:^(NSNotification* note) {
                            (void)note;
                            WinEvent we{};
                            we.kind = EV_QUIT;
                            ctx->push_event(we);
                        }] retain];
        }

        return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx));
    }
}

uint64_t win_windows_cat_hwnd(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    return ctx ? static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx->cat_win)) : 0;
}

uint64_t win_windows_yarn_hwnd(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    return ctx ? static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx->yarn_win)) : 0;
}

void win_windows_destroy(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx) return;
    @autoreleasepool {
        if (ctx->global_monitor) {
            [NSEvent removeMonitor:ctx->global_monitor];
            [ctx->global_monitor release];
        }
        if (ctx->local_monitor) {
            [NSEvent removeMonitor:ctx->local_monitor];
            [ctx->local_monitor release];
        }
        if (ctx->screen_observer) {
            [[NSNotificationCenter defaultCenter] removeObserver:ctx->screen_observer];
            [ctx->screen_observer release];
        }
        if (ctx->app_term_observer) {
            [[NSNotificationCenter defaultCenter] removeObserver:ctx->app_term_observer];
            [ctx->app_term_observer release];
        }
        if (ctx->status_item) {
            [[NSStatusBar systemStatusBar] removeStatusItem:ctx->status_item];
            [ctx->status_item release];
        }
        if (ctx->menu_target) {
            ctx->menu_target->owner = nullptr;
            [ctx->menu_target release];
        }
        if (ctx->cat_win) {
            [ctx->cat_win orderOut:nil];
            [ctx->cat_win close];
            [ctx->cat_win release];
        }
        if (ctx->yarn_win) {
            [ctx->yarn_win orderOut:nil];
            [ctx->yarn_win close];
            [ctx->yarn_win release];
        }
    }
    delete ctx;
}

int32_t win_set_pointer_capture(uint64_t ctx_handle, int32_t on) {
    (void)ctx_handle;
    (void)on;
    return 1;
}

int32_t win_pump_messages(uint64_t ctx_handle, int32_t max_msgs) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if ((ctx && ctx->benchmark) || !NSApp) return 0;
    @autoreleasepool {
        int32_t n = 0;
        while (n < max_msgs) {
            NSEvent* ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                             untilDate:[NSDate distantPast]
                                                inMode:NSDefaultRunLoopMode
                                               dequeue:YES];
            if (!ev) break;
            [NSApp sendEvent:ev];
            n++;
        }
        position_laser_window(g_active_laser);
        return n;
    }
}

int32_t win_pop_event(uint64_t ctx_handle, WinEvent* out) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !out) return 0;
    return ctx->pop_event(out) ? 1 : 0;
}

int32_t win_get_cursor_pos(WinPoint* out) {
    if (!out) return 0;
    @autoreleasepool {
        NSPoint p = top_left_cursor_pt();
        out->x = static_cast<int32_t>(std::lround(p.x));
        out->y = static_cast<int32_t>(std::lround(p.y));
    }
    return 1;
}

int32_t win_is_left_button_down(void) {
    return ([NSEvent pressedMouseButtons] & 1ULL) ? 1 : 0;
}

int32_t win_monitor_from_point(int32_t x, int32_t y, WinMonitor* out) {
    if (!out) return 0;
    if (!NSApp) {
        out->handle = 1ULL;
        out->left = 0;
        out->top = 0;
        out->right = 1440;
        out->bottom = 900;
        out->dpi = 1.0;
        return 1;
    }
    @autoreleasepool {
        CGFloat ph = primary_screen_height();
        NSPoint cocoa_pt = NSMakePoint(static_cast<CGFloat>(x), ph - static_cast<CGFloat>(y));
        NSArray<NSScreen*>* screens = [NSScreen screens];
        NSScreen* picked = nil;
        if (screens && screens.count > 0) {
            for (NSScreen* s in screens) {
                if (NSPointInRect(cocoa_pt, s.frame)) {
                    picked = s;
                    break;
                }
            }
            if (!picked) picked = screens[0];
        }
        if (picked) {
            NSRect f = picked.frame;
            NSNumber* num = picked.deviceDescription[@"NSScreenNumber"];
            uint64_t did = num ? static_cast<uint64_t>(num.unsignedIntValue) : 1ULL;
            out->handle = did ? did : 1ULL;
            out->left = static_cast<int32_t>(std::lround(f.origin.x));
            out->top = static_cast<int32_t>(std::lround(ph - (f.origin.y + f.size.height)));
            out->right = out->left + static_cast<int32_t>(std::lround(f.size.width));
            out->bottom = out->top + static_cast<int32_t>(std::lround(f.size.height));
            // Coordinates are in macOS points; CGBitmapContext renders at native Retina backingScale.
            out->dpi = 1.0;
            return 1;
        }
        out->handle = 1ULL;
        out->left = 0;
        out->top = 0;
        out->right = 1440;
        out->bottom = 900;
        out->dpi = 1.0;
        return 1;
    }
}

int32_t win_sample_activity(uint64_t ctx_handle, WinActivity* out) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !out) return 0;
    uint32_t now_tick = monotonic_ms_u32();
    uint32_t m_tick = ctx->last_mouse_tick.load();

    // Non-invasive typing timing via CoreGraphics event source idle seconds (never reads keystrokes).
    CFTimeInterval key_idle = CGEventSourceSecondsSinceLastEventType(
        kCGEventSourceStateCombinedSessionState, kCGEventKeyDown);
    CFTimeInterval mouse_idle = CGEventSourceSecondsSinceLastEventType(
        kCGEventSourceStateCombinedSessionState, kCGEventMouseMoved);

    uint32_t last_in = m_tick;
    if (key_idle >= 0.0 && key_idle < 60.0) {
        uint32_t key_ms = static_cast<uint32_t>(key_idle * 1000.0);
        uint32_t key_tick = now_tick - key_ms;
        if (mouse_idle < 0.0 || key_idle + 0.03 < mouse_idle) {
            last_in = key_tick;
        }
    }

    out->cursor_kind = CUR_UNKNOWN;
    out->last_mouse_tick = m_tick;
    out->last_input_tick = last_in;
    return 1;
}

void win_layer_hide(uint64_t hwnd_val) {
    if (!hwnd_val) return;
    @autoreleasepool {
        NSWindow* w = reinterpret_cast<NSWindow*>(static_cast<uintptr_t>(hwnd_val));
        [w orderOut:nil];
    }
}

void win_layer_order(uint64_t hwnd_val, uint64_t other_val, int32_t above) {
    if (!hwnd_val || !other_val) return;
    @autoreleasepool {
        NSWindow* w = reinterpret_cast<NSWindow*>(static_cast<uintptr_t>(hwnd_val));
        NSWindow* o = reinterpret_cast<NSWindow*>(static_cast<uintptr_t>(other_val));
        [w orderWindow:(above ? NSWindowAbove : NSWindowBelow) relativeTo:[o windowNumber]];
    }
}

int32_t win_tray_set_tip(uint64_t ctx_handle, const uint8_t* tip_ptr, size_t tip_len) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->status_item || !ctx->status_item.button) return 0;
    @autoreleasepool {
        ctx->status_item.button.toolTip = ns_from_utf8(tip_ptr, tip_len);
    }
    return 1;
}

int32_t win_tray_readd(uint64_t ctx_handle) {
    (void)ctx_handle;
    return 1;
}

static NSMenuItem* make_item(NSString* title, int32_t tag, bool checked, KLCMenuTarget* target) {
    NSMenuItem* item = [[[NSMenuItem alloc] initWithTitle:title
                                                   action:@selector(menuItemClicked:)
                                            keyEquivalent:@""] autorelease];
    [item setTag:tag];
    [item setTarget:target];
    [item setState:(checked ? NSControlStateValueOn : NSControlStateValueOff)];
    return item;
}

static NSMenuItem* make_submenu(NSString* title, NSMenu* sub) {
    NSMenuItem* item = [[[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""] autorelease];
    [item setSubmenu:sub];
    return item;
}

int32_t win_show_context_menu(
    uint64_t ctx_handle,
    const WinMenuState* st,
    const uint8_t* ver_ptr,
    size_t ver_len
) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !st || !ctx->menu_target || !ctx->status_item || !ctx->status_item.button) return 0;
    @autoreleasepool {
        ctx->menu_target->selectedTag = 0;
        NSMenu* m = [[[NSMenu alloc] initWithTitle:@"KittyLaserCursor"] autorelease];
        [m setAutoenablesItems:NO];

        NSMenu* coat_m = [[[NSMenu alloc] initWithTitle:@"猫咪花色"] autorelease];
        [coat_m addItem:make_item(@"黑猫", 1, st->coat_id == 0, ctx->menu_target)];
        [coat_m addItem:make_item(@"橘猫", 2, st->coat_id == 1, ctx->menu_target)];
        [coat_m addItem:make_item(@"三花", 201, st->coat_id == 2, ctx->menu_target)];
        [coat_m addItem:make_item(@"布偶", 202, st->coat_id == 3, ctx->menu_target)];
        [coat_m addItem:make_item(@"银渐层", 203, st->coat_id == 4, ctx->menu_target)];
        [coat_m addItem:make_item(@"金渐层", 204, st->coat_id == 5, ctx->menu_target)];
        [coat_m addItem:make_item(@"暹罗", 205, st->coat_id == 6, ctx->menu_target)];
        [m addItem:make_submenu(@"猫咪花色", coat_m)];

        NSMenu* size_m = [[[NSMenu alloc] initWithTitle:@"猫咪大小"] autorelease];
        [size_m addItem:make_item(@"小", 55, st->size_px == 55, ctx->menu_target)];
        [size_m addItem:make_item(@"中", 78, st->size_px == 78, ctx->menu_target)];
        [size_m addItem:make_item(@"大", 116, st->size_px == 116, ctx->menu_target)];
        [m addItem:make_submenu(@"猫咪大小", size_m)];

        NSMenu* op_m = [[[NSMenu alloc] initWithTitle:@"猫咪透明度"] autorelease];
        [op_m addItem:make_item(@"100%", 300, st->opacity == 100, ctx->menu_target)];
        [op_m addItem:make_item(@"85%", 301, st->opacity == 85, ctx->menu_target)];
        [op_m addItem:make_item(@"70%", 302, st->opacity == 70, ctx->menu_target)];
        [op_m addItem:make_item(@"55%", 303, st->opacity == 55, ctx->menu_target)];
        [op_m addItem:make_item(@"40%", 304, st->opacity == 40, ctx->menu_target)];
        [m addItem:make_submenu(@"猫咪透明度", op_m)];

        NSMenu* ls_m = [[[NSMenu alloc] initWithTitle:@"激光笔大小"] autorelease];
        [ls_m addItem:make_item(@"小", 401, st->laser_size_pct == 70, ctx->menu_target)];
        [ls_m addItem:make_item(@"中", 402, st->laser_size_pct == 100, ctx->menu_target)];
        [ls_m addItem:make_item(@"大", 403, st->laser_size_pct == 130, ctx->menu_target)];
        [m addItem:make_submenu(@"激光笔大小", ls_m)];

        NSMenu* lc_m = [[[NSMenu alloc] initWithTitle:@"激光笔颜色"] autorelease];
        [lc_m addItem:make_item(@"红", 501, st->laser_color_id == 0, ctx->menu_target)];
        [lc_m addItem:make_item(@"绿", 502, st->laser_color_id == 1, ctx->menu_target)];
        [lc_m addItem:make_item(@"蓝", 503, st->laser_color_id == 2, ctx->menu_target)];
        [lc_m addItem:make_item(@"紫", 504, st->laser_color_id == 3, ctx->menu_target)];
        [lc_m addItem:make_item(@"橙", 505, st->laser_color_id == 4, ctx->menu_target)];
        [m addItem:make_submenu(@"激光笔颜色", lc_m)];

        NSMenu* an_m = [[[NSMenu alloc] initWithTitle:@"状态动画"] autorelease];
        [an_m addItem:make_item(@"载入中", 601, st->anim_loading != 0, ctx->menu_target)];
        [an_m addItem:make_item(@"打字中", 602, st->anim_typing != 0, ctx->menu_target)];
        [m addItem:make_submenu(@"状态动画", an_m)];

        [m addItem:[NSMenuItem separatorItem]];
        [m addItem:make_item(@"喵一声 (Meow!)", 5, false, ctx->menu_target)];
        [m addItem:make_item(@"开机自动启动", 6, st->autostart_on != 0, ctx->menu_target)];
        NSString* ver = ns_from_utf8(ver_ptr, ver_len);
        if (ver.length == 0) ver = @"2.4.0";
        NSString* upd_title = [NSString stringWithFormat:@"检查更新 (v%@)...", ver];
        [m addItem:make_item(upd_title, 7, false, ctx->menu_target)];

        [m addItem:[NSMenuItem separatorItem]];
        [m addItem:make_item(st->is_paused ? @"恢复小猫与激光点" : @"暂停小猫与激光点", 3, false, ctx->menu_target)];
        [m addItem:make_item(@"退出", 4, false, ctx->menu_target)];

        NSStatusBarButton* btn = ctx->status_item.button;
        [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, btn.bounds.size.height + 4) inView:btn];
        return ctx->menu_target->selectedTag;
    }
}

int32_t win_arch_is_arm64(void) {
#if defined(__aarch64__) || defined(__arm64__)
    return 1;
#else
    return 0;
#endif
}

int32_t win_autostart_get(void) {
    std::string p = launch_agent_plist_path();
    if (p.empty()) return 0;
    struct stat st{};
    return stat(p.c_str(), &st) == 0 ? 1 : 0;
}

int32_t win_autostart_set(int32_t enabled) {
    std::string p = launch_agent_plist_path();
    if (p.empty()) return 0;
    if (!enabled) {
        unlink(p.c_str());
        return 1;
    }
    const char* home = getenv("HOME");
    if (!home || !home[0]) return 0;
    std::string dir = std::string(home) + "/Library/LaunchAgents";
    mkdir(dir.c_str(), 0755);
    std::string exe = current_executable_path();
    if (exe.empty()) return 0;

    FILE* f = fopen(p.c_str(), "wb");
    if (!f) return 0;
    fprintf(f,
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n"
        "<dict>\n"
        "  <key>Label</key><string>com.saladfinger123.KittyLaserCursor</string>\n"
        "  <key>ProgramArguments</key><array><string>%s</string></array>\n"
        "  <key>RunAtLoad</key><true/>\n"
        "</dict>\n"
        "</plist>\n",
        exe.c_str());
    fclose(f);
    return 1;
}

int32_t win_update_check_async(
    uint64_t ctx_handle,
    const uint8_t* owner_ptr, size_t owner_len,
    const uint8_t* repo_ptr, size_t repo_len,
    int32_t manual
) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx) return 0;
    {
        std::lock_guard<std::mutex> lk(ctx->upd_mtx);
        if (ctx->update_in_flight) return 0;
        ctx->update_in_flight = true;
    }
    std::string owner = str_from_utf8(owner_ptr, owner_len);
    std::string repo = str_from_utf8(repo_ptr, repo_len);
    std::string url = "https://api.github.com/repos/" + owner + "/" + repo + "/releases/latest";

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int status = 0;
        std::string body;
        http_get_bytes(url, &status, &body);
        {
            std::lock_guard<std::mutex> lk(ctx->upd_mtx);
            ctx->update_body = std::move(body);
            ctx->update_in_flight = false;
        }
        WinEvent ev{};
        ev.kind = EV_UPDATE_CHECK_DONE;
        ev.x = status;
        ev.y = manual;
        ctx->push_event(ev);
    });
    return 1;
}

int32_t win_update_result_len(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx) return 0;
    std::lock_guard<std::mutex> lk(ctx->upd_mtx);
    return static_cast<int32_t>(ctx->update_body.size());
}

int32_t win_update_take_result(uint64_t ctx_handle, uint8_t* buf, size_t buf_len) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !buf || buf_len == 0) return 0;
    std::lock_guard<std::mutex> lk(ctx->upd_mtx);
    size_t n = std::min(buf_len, ctx->update_body.size());
    if (n > 0) memcpy(buf, ctx->update_body.data(), n);
    ctx->update_body.clear();
    return static_cast<int32_t>(n);
}

int32_t win_update_download_async(
    uint64_t ctx_handle,
    const uint8_t* asset_url_ptr, size_t asset_url_len,
    const uint8_t* asset_name_ptr, size_t asset_name_len,
    const uint8_t* sha_url_ptr, size_t sha_url_len
) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx) return 0;
    {
        std::lock_guard<std::mutex> lk(ctx->upd_mtx);
        if (ctx->download_in_flight) return 0;
        ctx->download_in_flight = true;
    }
    std::string aurl = str_from_utf8(asset_url_ptr, asset_url_len);
    std::string aname = sanitize_filename(str_from_utf8(asset_name_ptr, asset_name_len));
    std::string surl = str_from_utf8(sha_url_ptr, sha_url_len);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        const char* home = getenv("HOME");
        std::string dir = (home && home[0]) ? (std::string(home) + "/Library/Caches/KittyLaserCursor") : "/tmp/KittyLaserCursor";
        mkdir(dir.c_str(), 0755);
        std::string dest = dir + "/" + aname;
        bool ok = http_download_file(aurl, dest);
        if (ok && !surl.empty()) {
            int st = 0;
            std::string sums;
            if (http_get_bytes(surl, &st, &sums)) {
                std::string want = find_sha256_in_sums(sums, aname);
                if (!want.empty()) {
                    std::string got = sha256_file_hex(dest);
                    if (got != want) {
                        unlink(dest.c_str());
                        ok = false;
                    }
                }
            }
        }
        {
            std::lock_guard<std::mutex> lk(ctx->upd_mtx);
            ctx->download_path = ok ? dest : std::string();
            ctx->download_in_flight = false;
        }
        WinEvent ev{};
        ev.kind = EV_UPDATE_DOWNLOAD_DONE;
        ev.x = ok ? 1 : 0;
        ctx->push_event(ev);
    });
    return 1;
}

int32_t win_update_download_path_len(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx) return 0;
    std::lock_guard<std::mutex> lk(ctx->upd_mtx);
    return static_cast<int32_t>(ctx->download_path.size());
}

int32_t win_update_take_download_path(uint64_t ctx_handle, uint8_t* buf, size_t buf_len) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !buf || buf_len == 0) return 0;
    std::lock_guard<std::mutex> lk(ctx->upd_mtx);
    size_t n = std::min(buf_len, ctx->download_path.size());
    if (n > 0) memcpy(buf, ctx->download_path.data(), n);
    ctx->download_path.clear();
    return static_cast<int32_t>(n);
}

int32_t win_http_get_sync(const uint8_t* url_ptr, size_t url_len, uint8_t* buf, size_t buf_len) {
    if (!url_ptr || url_len == 0 || !buf || buf_len == 0) return -1;
    std::string url = str_from_utf8(url_ptr, url_len);
    int status = 0;
    std::string body;
    if (!http_get_bytes(url, &status, &body)) return -2;
    size_t n = std::min(buf_len, body.size());
    if (n > 0) memcpy(buf, body.data(), n);
    return static_cast<int32_t>(n);
}

int32_t win_launch_installer(const uint8_t* path_ptr, size_t path_len) {
    @autoreleasepool {
        NSString* p = ns_from_utf8(path_ptr, path_len);
        if (p.length == 0) return 0;
        NSURL* u = [NSURL fileURLWithPath:p];
        return [[NSWorkspace sharedWorkspace] openURL:u] ? 1 : 0;
    }
}

uint64_t win_timer_create(void) {
    auto* h = new HandleObj();
    h->kind = HandleObj::TIMER;
    h->deadline_ns.store(0);
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(h));
}

int32_t win_timer_set_relative_100ns(uint64_t timer_handle, int64_t due_100ns) {
    auto* h = reinterpret_cast<HandleObj*>(static_cast<uintptr_t>(timer_handle));
    if (!h) return 0;
    int64_t rel_100ns = due_100ns < 0 ? -due_100ns : due_100ns;
    h->deadline_ns.store(now_monotonic_ns() + static_cast<uint64_t>(rel_100ns) * 100ULL);
    return 1;
}

void win_timer_cancel(uint64_t timer_handle) {
    auto* h = reinterpret_cast<HandleObj*>(static_cast<uintptr_t>(timer_handle));
    if (h) h->deadline_ns.store(0);
}

int32_t win_wait_timer_or_input(uint64_t ctx_handle, uint64_t timer_handle, uint64_t guard_handle) {
    (void)guard_handle;
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    auto* tm = reinterpret_cast<HandleObj*>(static_cast<uintptr_t>(timer_handle));
    if (ctx && ctx->has_events()) return 2;

    uint64_t dl = tm ? tm->deadline_ns.load() : 0;
    uint64_t now = now_monotonic_ns();
    double wait_s = 0.016;
    if (dl > 0) {
        if (now >= dl) return 0;
        wait_s = static_cast<double>(dl - now) / 1e9;
        if (wait_s > 0.25) wait_s = 0.25;
    }

    if ((ctx && ctx->benchmark) || !NSApp) {
        if (wait_s > 0.0005) {
            usleep(static_cast<useconds_t>(wait_s * 1e6));
        }
        return 0;
    }

    @autoreleasepool {
        NSDate* until = [NSDate dateWithTimeIntervalSinceNow:wait_s];
        NSEvent* ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                         untilDate:until
                                            inMode:NSDefaultRunLoopMode
                                           dequeue:YES];
        if (ev) {
            [NSApp sendEvent:ev];
            return 2;
        }
        if (ctx && ctx->has_events()) return 2;
    }
    return 0;
}

void win_show_error_box(const uint8_t* title_ptr, size_t title_len, const uint8_t* msg_ptr, size_t msg_len) {
    @autoreleasepool {
        NSAlert* a = [[[NSAlert alloc] init] autorelease];
        [a setAlertStyle:NSAlertStyleCritical];
        [a setMessageText:ns_from_utf8(title_ptr, title_len)];
        [a setInformativeText:ns_from_utf8(msg_ptr, msg_len)];
        [a runModal];
    }
}

void win_show_info_box(const uint8_t* title_ptr, size_t title_len, const uint8_t* msg_ptr, size_t msg_len) {
    @autoreleasepool {
        NSAlert* a = [[[NSAlert alloc] init] autorelease];
        [a setAlertStyle:NSAlertStyleInformational];
        [a setMessageText:ns_from_utf8(title_ptr, title_len)];
        [a setInformativeText:ns_from_utf8(msg_ptr, msg_len)];
        [a runModal];
    }
}

int32_t win_ask_yes_no(const uint8_t* title_ptr, size_t title_len, const uint8_t* msg_ptr, size_t msg_len) {
    @autoreleasepool {
        NSAlert* a = [[[NSAlert alloc] init] autorelease];
        [a setAlertStyle:NSAlertStyleInformational];
        [a setMessageText:ns_from_utf8(title_ptr, title_len)];
        [a setInformativeText:ns_from_utf8(msg_ptr, msg_len)];
        [a addButtonWithTitle:@"是"];
        [a addButtonWithTitle:@"否"];
        return [a runModal] == NSAlertFirstButtonReturn ? 1 : 0;
    }
}

int32_t win_open_url(const uint8_t* url_ptr, size_t url_len) {
    @autoreleasepool {
        NSString* s = ns_from_utf8(url_ptr, url_len);
        if (![s hasPrefix:@"https://"]) return 0;
        NSURL* u = [NSURL URLWithString:s];
        return u && [[NSWorkspace sharedWorkspace] openURL:u] ? 1 : 0;
    }
}

// ============================================================================
// CoreGraphics 2D vector canvas (`d2d_*` FFI)
// ============================================================================

uint64_t d2d_create(void) {
    auto* c = new MacCanvas();
    c->cs = CGColorSpaceCreateDeviceRGB();
    c->path = CGPathCreateMutable();
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(c));
}

void d2d_destroy(uint64_t handle) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    delete c;
}

int32_t d2d_begin(uint64_t handle, int32_t width, int32_t height) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return 0;
    CGFloat scale = max_backing_scale();
    if (!c->ensure_context(width, height, scale)) return 0;
    c->alpha_stack.clear();
    c->cur_alpha = 1.0;
    c->reset_path();

    CGContextSaveGState(c->ctx);
    CGContextClearRect(c->ctx, CGRectMake(0, 0, c->px_w, c->px_h));
    // Flip to top-down logical coordinates matching Direct2D / Canvas2D.
    CGContextTranslateCTM(c->ctx, 0.0, static_cast<CGFloat>(c->px_h));
    CGContextScaleCTM(c->ctx, scale, -scale);
    CGContextSetLineCap(c->ctx, kCGLineCapRound);
    CGContextSetLineJoin(c->ctx, kCGLineJoinRound);
    CGContextSetMiterLimit(c->ctx, 10.0);
    CGContextSetShouldAntialias(c->ctx, true);
    CGContextSetAllowsAntialiasing(c->ctx, true);
    return 1;
}

int32_t d2d_end_present(uint64_t handle, uint64_t hwnd_val, int32_t x, int32_t y, int32_t alpha, int32_t show_window) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->ctx) return 0;
    while (!c->alpha_stack.empty()) {
        CGContextRestoreGState(c->ctx);
        c->alpha_stack.pop_back();
    }
    CGContextRestoreGState(c->ctx);

    if (!hwnd_val) {
        CGImageRef img = CGBitmapContextCreateImage(c->ctx);
        if (!img) return 0;
        CGImageRelease(img);
        return 1;
    }
    @autoreleasepool {
        CGImageRef img = CGBitmapContextCreateImage(c->ctx);
        if (!img) return 0;
        NSWindow* w = reinterpret_cast<NSWindow*>(static_cast<uintptr_t>(hwnd_val));
        CGFloat ph = primary_screen_height();
        NSRect frame = NSMakeRect(
            static_cast<CGFloat>(x),
            ph - static_cast<CGFloat>(y) - static_cast<CGFloat>(c->height),
            static_cast<CGFloat>(c->width),
            static_cast<CGFloat>(c->height)
        );
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [w setFrame:frame display:NO];
        w.contentView.layer.contents = (id)img;
        w.contentView.layer.contentsScale = c->backing_scale;
        CGFloat a = static_cast<CGFloat>(alpha) / 255.0;
        if (a < 0.0) a = 0.0;
        if (a > 1.0) a = 1.0;
        [w setAlphaValue:a];
        if (show_window) {
            [w orderFrontRegardless];
        }
        [CATransaction commit];
        CGImageRelease(img);
    }
    return 1;
}

void d2d_save(uint64_t handle) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->ctx) return;
    CGContextSaveGState(c->ctx);
    c->alpha_stack.push_back(c->cur_alpha);
}

void d2d_restore(uint64_t handle) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->ctx || c->alpha_stack.empty()) return;
    CGContextRestoreGState(c->ctx);
    c->cur_alpha = c->alpha_stack.back();
    c->alpha_stack.pop_back();
}

void d2d_translate(uint64_t handle, double tx, double ty) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (c && c->ctx) CGContextTranslateCTM(c->ctx, tx, ty);
}

void d2d_scale(uint64_t handle, double sx, double sy) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (c && c->ctx) CGContextScaleCTM(c->ctx, sx, sy);
}

void d2d_rotate(uint64_t handle, double rad) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (c && c->ctx) CGContextRotateCTM(c->ctx, rad);
}

void d2d_transform(uint64_t handle, double a, double b, double c_m, double d, double e, double f) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (c && c->ctx) {
        CGContextConcatCTM(c->ctx, CGAffineTransformMake(a, b, c_m, d, e, f));
    }
}

void d2d_set_alpha(uint64_t handle, double alpha) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    if (alpha < 0.0) alpha = 0.0;
    if (alpha > 1.0) alpha = 1.0;
    c->cur_alpha = alpha;
}

double d2d_get_alpha(uint64_t handle) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    return c ? c->cur_alpha : 1.0;
}

void d2d_path_begin(uint64_t handle) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (c) c->reset_path();
}

void d2d_move_to(uint64_t handle, double x, double y) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->path) return;
    CGPathMoveToPoint(c->path, nullptr, x, y);
    c->cur_x = x;
    c->cur_y = y;
    c->has_subpath = true;
}

void d2d_line_to(uint64_t handle, double x, double y) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->path) return;
    if (!c->has_subpath) {
        CGPathMoveToPoint(c->path, nullptr, x, y);
        c->has_subpath = true;
    } else {
        CGPathAddLineToPoint(c->path, nullptr, x, y);
    }
    c->cur_x = x;
    c->cur_y = y;
}

void d2d_quad_to(uint64_t handle, double cpx, double cpy, double x, double y) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->path) return;
    if (!c->has_subpath) {
        CGPathMoveToPoint(c->path, nullptr, cpx, cpy);
        c->has_subpath = true;
    }
    CGPathAddQuadCurveToPoint(c->path, nullptr, cpx, cpy, x, y);
    c->cur_x = x;
    c->cur_y = y;
}

void d2d_bezier_to(uint64_t handle, double c1x, double c1y, double c2x, double c2y, double x, double y) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->path) return;
    if (!c->has_subpath) {
        CGPathMoveToPoint(c->path, nullptr, c1x, c1y);
        c->has_subpath = true;
    }
    CGPathAddCurveToPoint(c->path, nullptr, c1x, c1y, c2x, c2y, x, y);
    c->cur_x = x;
    c->cur_y = y;
}

void d2d_arc(uint64_t handle, double cx, double cy, double r, double a0, double a1) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || r <= 0.0) return;
    c->add_arc_cubic(cx, cy, r, r, a0, a1);
}

void d2d_ellipse(uint64_t handle, double cx, double cy, double rx, double ry) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || rx <= 0.0 || ry <= 0.0) return;
    c->has_subpath = false;
    c->add_arc_cubic(cx, cy, rx, ry, 0.0, kTau);
    CGPathCloseSubpath(c->path);
    c->has_subpath = false;
}

void d2d_close_path(uint64_t handle) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->path) return;
    CGPathCloseSubpath(c->path);
    c->has_subpath = false;
}

void d2d_polygon(uint64_t handle, const double* xy, size_t len) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->path || !xy || len < 6) return;
    CGPathMoveToPoint(c->path, nullptr, xy[0], xy[1]);
    for (size_t i = 2; i + 1 < len; i += 2) {
        CGPathAddLineToPoint(c->path, nullptr, xy[i], xy[i + 1]);
    }
    CGPathCloseSubpath(c->path);
    c->has_subpath = false;
}

void d2d_smooth_loop(uint64_t handle, const double* xy, size_t len) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    size_t n = len & ~static_cast<size_t>(1);
    if (!c || !c->path || !xy || n < 4) return;
    CGPathMoveToPoint(c->path, nullptr, (xy[n - 2] + xy[0]) * 0.5, (xy[n - 1] + xy[1]) * 0.5);
    for (size_t i = 0; i < n; i += 2) {
        size_t k = (i + 2 < n) ? (i + 2) : 0;
        CGPathAddQuadCurveToPoint(
            c->path, nullptr,
            xy[i], xy[i + 1],
            (xy[i] + xy[k]) * 0.5, (xy[i + 1] + xy[k + 1]) * 0.5
        );
    }
    CGPathCloseSubpath(c->path);
    c->has_subpath = false;
}

void d2d_fill(uint64_t handle, uint32_t rgb, double alpha, int32_t evenodd) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->ctx || !c->path || CGPathIsEmpty(c->path)) return;
    double a = alpha * c->cur_alpha;
    if (a <= 0.0) return;
    if (a > 1.0) a = 1.0;
    CGContextSetRGBFillColor(
        c->ctx,
        static_cast<CGFloat>((rgb >> 16) & 0xFF) / 255.0,
        static_cast<CGFloat>((rgb >> 8) & 0xFF) / 255.0,
        static_cast<CGFloat>(rgb & 0xFF) / 255.0,
        static_cast<CGFloat>(a)
    );
    CGContextBeginPath(c->ctx);
    CGContextAddPath(c->ctx, c->path);
    if (evenodd) CGContextEOFillPath(c->ctx);
    else CGContextFillPath(c->ctx);
}

void d2d_stroke(uint64_t handle, uint32_t rgb, double alpha, double width) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->ctx || !c->path || CGPathIsEmpty(c->path) || width <= 0.0) return;
    double a = alpha * c->cur_alpha;
    if (a <= 0.0) return;
    if (a > 1.0) a = 1.0;
    CGContextSetRGBStrokeColor(
        c->ctx,
        static_cast<CGFloat>((rgb >> 16) & 0xFF) / 255.0,
        static_cast<CGFloat>((rgb >> 8) & 0xFF) / 255.0,
        static_cast<CGFloat>(rgb & 0xFF) / 255.0,
        static_cast<CGFloat>(a)
    );
    CGContextSetLineWidth(c->ctx, static_cast<CGFloat>(width));
    CGContextBeginPath(c->ctx);
    CGContextAddPath(c->ctx, c->path);
    CGContextStrokePath(c->ctx);
}

void d2d_clip(uint64_t handle, int32_t evenodd) {
    auto* c = reinterpret_cast<MacCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !c->ctx || !c->path || CGPathIsEmpty(c->path)) return;
    CGContextBeginPath(c->ctx);
    CGContextAddPath(c->ctx, c->path);
    if (evenodd) CGContextEOClip(c->ctx);
    else CGContextClip(c->ctx);
}

} // extern "C"
