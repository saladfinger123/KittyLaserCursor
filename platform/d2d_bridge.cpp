// Thin C++17 Win32 + Direct2D FFI bridge for KittyLaserCursor (Windows ARM64 & x64).
// All 3D skeleton, animation clips, CatController physics, SDF silhouette tracing,
// yarn ball simulation, preferences, and event-loop scheduling live in Blood.

// Hybrid static VC++ runtime (libcmt + libvcruntime + libcpmt) with OS-provided UCRT,
// so standalone executables never require VC++ Redistributable (VCRUNTIME140*.dll / MSVCP140.dll).
#ifdef _DLL
#undef _DLL
#endif
#pragma comment(linker, "/NODEFAULTLIB:msvcrt.lib")
#pragma comment(linker, "/NODEFAULTLIB:vcruntime.lib")
#pragma comment(linker, "/NODEFAULTLIB:msvcprt.lib")
#pragma comment(linker, "/NODEFAULTLIB:libucrt.lib")

#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN

#include <windows.h>
#include <shellapi.h>
#include <shellscalingapi.h>
#include <objbase.h>
#include <d2d1.h>
#include <winhttp.h>
#include <bcrypt.h>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

// Embed only the 140 KB application icon so tray icon works even without external files.
__asm__(
    ".section .rdata,\"dr\"\n"
    ".balign 8\n"
    ".globl catcursor_icon_start\n"
    "catcursor_icon_start:\n"
    ".incbin \"Assets/AppIcon.ico\"\n"
    ".globl catcursor_icon_end\n"
    "catcursor_icon_end:\n"
);

extern "C" {
extern const uint8_t catcursor_icon_start[];
extern const uint8_t catcursor_icon_end[];
}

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
    EV_UPDATE_DOWNLOAD_DONE = 13
};

constexpr UINT WM_CAT_UPDATE_CHECK_DONE = WM_APP + 2;
constexpr UINT WM_CAT_UPDATE_DOWNLOAD_DONE = WM_APP + 3;

struct UpdateSlot {
    std::mutex mu;
    std::atomic<bool> alive{true};
    std::atomic<bool> busy{false};
    HWND notify_hwnd = nullptr;
    std::string check_body;
    std::string download_path;
};

constexpr uint32_t kEventQueueCap = 512;

// After pointer motion, let further motion accumulate this long before waking the loop again.
// 250 Hz still resolves every stroke for the shake detector; 1-8 kHz mice would otherwise
// wake the process once per report.
constexpr int64_t kPointerPoll100ns = 40000;

struct LaserCtx {
    HANDLE active = nullptr;
    HANDLE guard = nullptr;
    HCURSOR dot_normal = nullptr;
    HCURSOR dot_hand = nullptr;
    HCURSOR dot_busy = nullptr;
    int32_t mode = 0;
    bool initial_restored = false;
    int32_t cur_n = 0;
    int32_t cur_size_pct = 100;
    uint32_t cur_rgb = 0xFF0000u;
};

struct WindowCtx {
    HWND control = nullptr;
    HWND cat_hwnd = nullptr;
    HWND yarn_hwnd = nullptr;
    HICON tray_icon = nullptr;
    NOTIFYICONDATAW tray{};
    UINT taskbar_msg = 0;
    int32_t benchmark = 0;
    int32_t tray_added = 0;
    HANDLE poll_timer = nullptr;
    int32_t pointer_burst = 0;
    int32_t raw_input_on = 0;
    HCURSOR hc_wait = nullptr;
    HCURSOR hc_appstarting = nullptr;
    HCURSOR hc_hand = nullptr;
    HCURSOR hc_ibeam = nullptr;
    HCURSOR hc_cross = nullptr;
    HCURSOR hc_sizenwse = nullptr;
    HCURSOR hc_sizenesw = nullptr;
    HCURSOR hc_sizewe = nullptr;
    HCURSOR hc_sizens = nullptr;
    HCURSOR hc_sizeall = nullptr;
    uint32_t last_mouse_tick = 0;
    WinEvent queue[kEventQueueCap]{};
    uint32_t q_head = 0;
    uint32_t q_tail = 0;
    std::shared_ptr<UpdateSlot> updater;
};

enum class CmdOp : uint8_t {
    MoveTo,
    LineTo,
    QuadTo,
    BezierTo,
    Close
};

struct PathCmd {
    CmdOp op;
    float x1, y1, x2, y2, x3, y3;
};

struct SaveState {
    D2D1_MATRIX_3X2_F transform;
    double alpha;
    size_t clip_depth;
};

struct D2DCanvas {
    ID2D1Factory* factory = nullptr;
    ID2D1DCRenderTarget* rt = nullptr;
    ID2D1SolidColorBrush* brush = nullptr;
    ID2D1StrokeStyle* round_stroke = nullptr;
    HDC mem_dc = nullptr;
    HBITMAP dib = nullptr;
    HGDIOBJ old_bmp = nullptr;
    int32_t width = 0;
    int32_t height = 0;

    D2D1_MATRIX_3X2_F cur_transform = D2D1::Matrix3x2F::Identity();
    double cur_alpha = 1.0;
    bool has_subpath = false;
    float cur_x = 0.0f;
    float cur_y = 0.0f;

    std::vector<PathCmd> cmds;
    std::vector<SaveState> stack;
    size_t layer_depth = 0;

    // Geometry of the current path, shared by consecutive fill/stroke/clip calls.
    ID2D1PathGeometry* geo = nullptr;
    int32_t geo_evenodd = 0;
    bool bound = false;

    void drop_geometry() {
        if (geo) {
            geo->Release();
            geo = nullptr;
        }
    }

    void add_cmd(const PathCmd& c) {
        drop_geometry();
        cmds.push_back(c);
    }

    void reset_path() {
        drop_geometry();
        cmds.clear();
        has_subpath = false;
    }

    // The surface is a small CPU bitmap handed to UpdateLayeredWindow, so a GPU target would pay a
    // synchronous readback every frame; rasterise on the CPU and fall back to the default target.
    bool create_target() {
        const D2D1_RENDER_TARGET_TYPE types[] = {D2D1_RENDER_TARGET_TYPE_SOFTWARE, D2D1_RENDER_TARGET_TYPE_DEFAULT};
        for (D2D1_RENDER_TARGET_TYPE type : types) {
            D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
                type,
                D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED),
                96.0f,
                96.0f,
                D2D1_RENDER_TARGET_USAGE_NONE,
                D2D1_FEATURE_LEVEL_DEFAULT
            );
            if (FAILED(factory->CreateDCRenderTarget(&props, &rt)) || !rt) {
                rt = nullptr;
                continue;
            }
            rt->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
            if (SUCCEEDED(rt->CreateSolidColorBrush(D2D1::ColorF(D2D1::ColorF::Black), &brush)) && brush) {
                bound = false;
                return true;
            }
            brush = nullptr;
            rt->Release();
            rt = nullptr;
        }
        return false;
    }

    void release_target() {
        if (brush) brush->Release();
        if (rt) rt->Release();
        brush = nullptr;
        rt = nullptr;
        bound = false;
    }

    bool ensure_size(int32_t w, int32_t h) {
        if (w < 1) w = 1;
        if (h < 1) h = 1;
        if (dib && width == w && height == h) return true;
        bound = false;
        if (dib) {
            SelectObject(mem_dc, old_bmp);
            DeleteObject(dib);
            dib = nullptr;
            old_bmp = nullptr;
        }
        BITMAPINFO bi{};
        bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bi.bmiHeader.biWidth = w;
        bi.bmiHeader.biHeight = -h;
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        void* bits = nullptr;
        dib = CreateDIBSection(nullptr, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
        if (!dib) return false;
        old_bmp = SelectObject(mem_dc, dib);
        width = w;
        height = h;
        return true;
    }

    // Borrowed pointer to the current path's geometry; figures are always fillable, which does not
    // affect strokes.
    ID2D1PathGeometry* geometry(int32_t evenodd) {
        if (geo && geo_evenodd == evenodd) return geo;
        drop_geometry();
        geo = build_geometry(evenodd);
        geo_evenodd = evenodd;
        return geo;
    }

    ID2D1PathGeometry* build_geometry(int32_t evenodd) {
        if (cmds.empty()) return nullptr;
        ID2D1PathGeometry* geo = nullptr;
        if (FAILED(factory->CreatePathGeometry(&geo)) || !geo) return nullptr;
        ID2D1GeometrySink* sink = nullptr;
        if (FAILED(geo->Open(&sink)) || !sink) {
            geo->Release();
            return nullptr;
        }
        sink->SetFillMode(evenodd ? D2D1_FILL_MODE_ALTERNATE : D2D1_FILL_MODE_WINDING);
        bool in_figure = false;
        const D2D1_FIGURE_BEGIN fig_begin = D2D1_FIGURE_BEGIN_FILLED;
        for (const PathCmd& c : cmds) {
            switch (c.op) {
                case CmdOp::MoveTo:
                    if (in_figure) {
                        sink->EndFigure(D2D1_FIGURE_END_OPEN);
                        in_figure = false;
                    }
                    sink->BeginFigure(D2D1::Point2F(c.x1, c.y1), fig_begin);
                    in_figure = true;
                    break;
                case CmdOp::LineTo:
                    if (!in_figure) {
                        sink->BeginFigure(D2D1::Point2F(c.x1, c.y1), fig_begin);
                        in_figure = true;
                    } else {
                        sink->AddLine(D2D1::Point2F(c.x1, c.y1));
                    }
                    break;
                case CmdOp::QuadTo:
                    if (!in_figure) {
                        sink->BeginFigure(D2D1::Point2F(c.x1, c.y1), fig_begin);
                        in_figure = true;
                    }
                    sink->AddQuadraticBezier(D2D1::QuadraticBezierSegment(
                        D2D1::Point2F(c.x1, c.y1),
                        D2D1::Point2F(c.x2, c.y2)
                    ));
                    break;
                case CmdOp::BezierTo:
                    if (!in_figure) {
                        sink->BeginFigure(D2D1::Point2F(c.x1, c.y1), fig_begin);
                        in_figure = true;
                    }
                    sink->AddBezier(D2D1::BezierSegment(
                        D2D1::Point2F(c.x1, c.y1),
                        D2D1::Point2F(c.x2, c.y2),
                        D2D1::Point2F(c.x3, c.y3)
                    ));
                    break;
                case CmdOp::Close:
                    if (in_figure) {
                        sink->EndFigure(D2D1_FIGURE_END_CLOSED);
                        in_figure = false;
                    }
                    break;
            }
        }
        if (in_figure) {
            sink->EndFigure(D2D1_FIGURE_END_OPEN);
        }
        HRESULT hr = sink->Close();
        sink->Release();
        if (FAILED(hr)) {
            geo->Release();
            return nullptr;
        }
        return geo;
    }

    void add_arc_cubic(double cx, double cy, double rx, double ry, double a0, double a1) {
        double sweep = a1 - a0;
        if (std::abs(sweep) < 1e-9) return;
        if (sweep > kTau) sweep = kTau;
        if (sweep < -kTau) sweep = -kTau;
        int segs = static_cast<int>(std::ceil(std::abs(sweep) / (kPi * 0.5)));
        if (segs < 1) segs = 1;
        double step = sweep / static_cast<double>(segs);
        double k = (4.0 / 3.0) * std::tan(step * 0.25);

        double sx = cx + rx * std::cos(a0);
        double sy = cy + ry * std::sin(a0);
        if (!has_subpath) {
            add_cmd({CmdOp::MoveTo, (float)sx, (float)sy, 0, 0, 0, 0});
            has_subpath = true;
        } else {
            add_cmd({CmdOp::LineTo, (float)sx, (float)sy, 0, 0, 0, 0});
        }

        double ang = a0;
        for (int i = 0; i < segs; i++) {
            double next = ang + step;
            double c0 = std::cos(ang), s0 = std::sin(ang);
            double c1 = std::cos(next), s1 = std::sin(next);
            double x1 = cx + rx * (c0 - k * s0);
            double y1 = cy + ry * (s0 + k * c0);
            double x2 = cx + rx * (c1 + k * s1);
            double y2 = cy + ry * (s1 - k * c1);
            double x3 = cx + rx * c1;
            double y3 = cy + ry * s1;
            add_cmd({CmdOp::BezierTo, (float)x1, (float)y1, (float)x2, (float)y2, (float)x3, (float)y3});
            cur_x = (float)x3;
            cur_y = (float)y3;
            ang = next;
        }
    }

    D2D1_COLOR_F make_color(uint32_t rgb, double alpha) const {
        double a = alpha * cur_alpha;
        if (a < 0.0) a = 0.0;
        if (a > 1.0) a = 1.0;
        float r = static_cast<float>((rgb >> 16) & 0xFF) / 255.0f;
        float g = static_cast<float>((rgb >> 8) & 0xFF) / 255.0f;
        float b = static_cast<float>(rgb & 0xFF) / 255.0f;
        return D2D1::ColorF(r, g, b, static_cast<float>(a));
    }

    void pop_layers_to(size_t target_depth) {
        while (layer_depth > target_depth) {
            rt->PopLayer();
            layer_depth--;
        }
    }
};

void utf8_to_wide(const uint8_t* src, size_t len, wchar_t* dst, int dst_cap) {
    if (dst_cap <= 0) return;
    if (!src || len == 0) {
        dst[0] = L'\0';
        return;
    }
    int n = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(src), static_cast<int>(len), dst, dst_cap - 1);
    if (n < 0) n = 0;
    if (n >= dst_cap) n = dst_cap - 1;
    dst[n] = L'\0';
}

void queue_push(WindowCtx* ctx, int32_t kind, int32_t x, int32_t y, int32_t dx = 0, int32_t dy = 0) {
    if (!ctx) return;
    if (kind == EV_MOUSE_MOVE && ctx->q_head != ctx->q_tail) {
        // Moves handled in one batch all read the same live cursor position: keep the newest only.
        WinEvent& last = ctx->queue[(ctx->q_tail + kEventQueueCap - 1u) % kEventQueueCap];
        if (last.kind == EV_MOUSE_MOVE) {
            last.x = x;
            last.y = y;
            return;
        }
    }
    uint32_t next = (ctx->q_tail + 1u) % kEventQueueCap;
    if (next == ctx->q_head) {
        if (kind == EV_MOUSE_MOVE) return;
        ctx->q_head = (ctx->q_head + 1u) % kEventQueueCap;
    }
    ctx->queue[ctx->q_tail] = {kind, x, y, dx, dy};
    ctx->q_tail = next;
}

HICON load_embedded_tray_icon() {
    HINSTANCE inst = GetModuleHandleW(nullptr);
    int cx = GetSystemMetrics(SM_CXSMICON);
    int cy = GetSystemMetrics(SM_CYSMICON);
    if (cx <= 0) cx = 16;
    if (cy <= 0) cy = 16;

    HICON res_icon = reinterpret_cast<HICON>(LoadImageW(inst, MAKEINTRESOURCEW(101), IMAGE_ICON, cx, cy, LR_DEFAULTCOLOR));
    if (res_icon) return res_icon;

    const uint8_t* ico = catcursor_icon_start;
    size_t ico_len = static_cast<size_t>(catcursor_icon_end - catcursor_icon_start);
    if (ico_len >= 22) {
        uint16_t count = static_cast<uint16_t>(ico[4] | (static_cast<uint16_t>(ico[5]) << 8));
        size_t best_off = 0;
        uint32_t best_size = 0;
        int best_diff = 1 << 30;
        for (uint16_t i = 0; i < count; i++) {
            size_t e = 6u + static_cast<size_t>(i) * 16u;
            if (e + 16u > ico_len) break;
            int w = ico[e] == 0 ? 256 : static_cast<int>(ico[e]);
            int h = ico[e + 1] == 0 ? 256 : static_cast<int>(ico[e + 1]);
            uint32_t bytes_in_res = static_cast<uint32_t>(ico[e + 8])
                | (static_cast<uint32_t>(ico[e + 9]) << 8)
                | (static_cast<uint32_t>(ico[e + 10]) << 16)
                | (static_cast<uint32_t>(ico[e + 11]) << 24);
            uint32_t img_off = static_cast<uint32_t>(ico[e + 12])
                | (static_cast<uint32_t>(ico[e + 13]) << 8)
                | (static_cast<uint32_t>(ico[e + 14]) << 16)
                | (static_cast<uint32_t>(ico[e + 15]) << 24);
            if (static_cast<size_t>(img_off) + static_cast<size_t>(bytes_in_res) > ico_len) continue;
            int diff = std::abs(w - cx) + std::abs(h - cy);
            if (diff < best_diff) {
                best_diff = diff;
                best_off = static_cast<size_t>(img_off);
                best_size = bytes_in_res;
            }
        }
        if (best_size > 0) {
            HICON icon = CreateIconFromResourceEx(
                const_cast<PBYTE>(ico + best_off),
                best_size,
                TRUE,
                0x00030000,
                cx,
                cy,
                LR_DEFAULTCOLOR
            );
            if (icon) return icon;
        }
    }
    return LoadIconW(nullptr, IDI_APPLICATION);
}

double smooth_ramp(double e0, double e1, double x) {
    double t = (x - e0) / (e1 - e0);
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return t * t * (3.0 - 2.0 * t);
}

int cursor_metric_for_dpi(double dpi_scale) {
    int n = 0;
    if (dpi_scale > 0.0) {
        UINT dpi = static_cast<UINT>(std::lround(dpi_scale * 96.0));
        if (dpi < 96) dpi = 96;
        if (dpi > 480) dpi = 480;
        n = GetSystemMetricsForDpi(SM_CXCURSOR, dpi);
    }
    if (n <= 0) n = GetSystemMetrics(SM_CXCURSOR);
    if (n <= 0) n = 32;
    return n;
}

// variant: 0 = OCR_NORMAL dot, 1 = OCR_HAND dot + ring (r=9.5, w=1.5), 2 = OCR_APPSTARTING dot + 270deg arc (r=9.5, w=2.0, top-right gap)
HCURSOR make_laser_cursor(int32_t variant, int n, int32_t size_pct, uint32_t rgb) {
    if (n <= 0) n = 32;
    if (size_pct < 50) size_pct = 50;
    if (size_pct > 135) size_pct = 135;
    double scale = static_cast<double>(size_pct) / 100.0;

    BITMAPINFO bi{};
    bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biWidth = n;
    bi.bmiHeader.biHeight = -n;
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;

    void* data = nullptr;
    HBITMAP color = CreateDIBSection(nullptr, &bi, DIB_RGB_COLORS, &data, nullptr, 0);
    HBITMAP mask = CreateBitmap(n, n, 1, 1, nullptr);
    if (!color || !mask || !data) {
        if (color) DeleteObject(color);
        if (mask) DeleteObject(mask);
        return nullptr;
    }

    HDC dc = CreateCompatibleDC(nullptr);
    HGDIOBJ old = SelectObject(dc, mask);
    PatBlt(dc, 0, 0, n, n, BLACKNESS);
    SelectObject(dc, old);
    DeleteDC(dc);

    auto* px = static_cast<uint32_t*>(data);
    double half = static_cast<double>(n / 2);
    double base_r = static_cast<double>((rgb >> 16) & 0xFFu);
    double base_g = static_cast<double>((rgb >> 8) & 0xFFu);
    double base_b = static_cast<double>(rgb & 0xFFu);
    double px_unit = 32.0 / static_cast<double>(n) / scale;

    for (int y = 0; y < n; y++) {
        for (int x = 0; x < n; x++) {
            double dx = static_cast<double>(x) - half;
            double dy = static_cast<double>(y) - half;
            double r = std::hypot(dx, dy) * px_unit;
            double a_f = 0.0;
            if (r <= 5.0) {
                a_f = 1.0;
            } else if (r < 12.0) {
                a_f = (12.0 - r) * 17.0 / 255.0;
                if (a_f > 1.0) a_f = 1.0;
                if (a_f < 0.0) a_f = 0.0;
            }
            double core = 1.0 - smooth_ramp(0.85, 1.45, r);
            double ring = smooth_ramp(3.2, 3.75, r) * (1.0 - smooth_ramp(4.65, 5.2, r));
            double wt = core > ring ? core : ring;

            // Semantic outer ring / 270deg arc for Hand and AppStarting.
            double accent_a = 0.0;
            double accent_wt = 0.0;
            if (variant == 1 || variant == 2) {
                double half_w = (variant == 1) ? 0.75 : 1.0;
                double d_ring = std::fabs(r - 9.5);
                double band = 1.0 - smooth_ramp(half_w - 0.35, half_w + 0.45, d_ring);
                if (variant == 2 && band > 0.0) {
                    // Gap in top-right quadrant: dx > 0 and dy < 0 (angle in [-pi/2, 0]).
                    double ang = std::atan2(dy, dx);
                    bool in_gap = (ang > -kPi * 0.5 && ang < 0.0);
                    if (in_gap) band = 0.0;
                }
                if (band > 0.0) {
                    accent_a = band * 0.92;
                    // Subtle inner highlight along ring center for crisp visibility on dark & light backgrounds.
                    accent_wt = (1.0 - smooth_ramp(0.0, half_w * 0.75, d_ring)) * 0.45;
                }
            }

            double final_a = a_f + accent_a * (1.0 - a_f);
            int a = static_cast<int>(std::lround(final_a * 255.0));
            if (a <= 0) {
                px[y * n + x] = 0;
                continue;
            }
            if (a > 255) a = 255;
            double w_blend = (accent_a > a_f) ? accent_wt : wt;
            uint32_t cr = static_cast<uint32_t>(std::lround(base_r + (255.0 - base_r) * w_blend));
            uint32_t cg = static_cast<uint32_t>(std::lround(base_g + (255.0 - base_g) * w_blend));
            uint32_t cb = static_cast<uint32_t>(std::lround(base_b + (255.0 - base_b) * w_blend));
            px[y * n + x] = (static_cast<uint32_t>(a) << 24) | (cr << 16) | (cg << 8) | cb;
        }
    }

    ICONINFO icon{};
    icon.fIcon = FALSE;
    icon.xHotspot = static_cast<DWORD>(n / 2);
    icon.yHotspot = static_cast<DWORD>(n / 2);
    icon.hbmMask = mask;
    icon.hbmColor = color;
    HCURSOR c = CreateIconIndirect(&icon);
    DeleteObject(color);
    DeleteObject(mask);
    return c;
}

void destroy_laser_masters(LaserCtx* ctx) {
    if (!ctx) return;
    if (ctx->dot_normal) { DestroyCursor(ctx->dot_normal); ctx->dot_normal = nullptr; }
    if (ctx->dot_hand) { DestroyCursor(ctx->dot_hand); ctx->dot_hand = nullptr; }
    if (ctx->dot_busy) { DestroyCursor(ctx->dot_busy); ctx->dot_busy = nullptr; }
}

void handle_raw_input(WindowCtx* ctx, HRAWINPUT hraw) {
    if (!ctx || ctx->benchmark) return;
    RAWINPUT ri{};
    UINT len = sizeof(ri);
    if (GetRawInputData(hraw, RID_INPUT, &ri, &len, sizeof(RAWINPUTHEADER)) == static_cast<UINT>(-1)) return;
    if (ri.header.dwType != RIM_TYPEMOUSE) return;

    USHORT f = ri.data.mouse.usButtonFlags;
    if (!f && ri.data.mouse.lLastX == 0 && ri.data.mouse.lLastY == 0) return;

    ctx->last_mouse_tick = GetTickCount();

    POINT pt{0, 0};
    GetCursorPos(&pt);

    if (ri.data.mouse.lLastX != 0 || ri.data.mouse.lLastY != 0) {
        queue_push(ctx, EV_MOUSE_MOVE, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y));
        ctx->pointer_burst = 1;
    }
    if (f & RI_MOUSE_LEFT_BUTTON_DOWN) {
        queue_push(ctx, EV_LEFT_DOWN, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y));
    }
    if (f & RI_MOUSE_LEFT_BUTTON_UP) {
        queue_push(ctx, EV_LEFT_UP, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y));
    }
    if (f & RI_MOUSE_RIGHT_BUTTON_DOWN) {
        queue_push(ctx, EV_RIGHT_DOWN, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y));
    }
    if (f & RI_MOUSE_MIDDLE_BUTTON_DOWN) {
        queue_push(ctx, EV_MIDDLE_DOWN, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y));
    }
    if (f & RI_MOUSE_WHEEL) {
        int32_t wheel = static_cast<int16_t>(ri.data.mouse.usButtonData);
        // Negate so scrolling down matches browser positive deltaY.
        queue_push(ctx, EV_WHEEL, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y), 0, -wheel);
    }
    if (f & RI_MOUSE_HWHEEL) {
        int32_t hwheel = static_cast<int16_t>(ri.data.mouse.usButtonData);
        queue_push(ctx, EV_WHEEL, static_cast<int32_t>(pt.x), static_cast<int32_t>(pt.y), hwheel, 0);
    }
}

bool set_raw_mouse(WindowCtx* ctx, bool on) {
    RAWINPUTDEVICE mouse{1, 2, static_cast<DWORD>(on ? RIDEV_INPUTSINK : RIDEV_REMOVE), on ? ctx->control : nullptr};
    if (!RegisterRawInputDevices(&mouse, 1, sizeof(mouse))) return false;
    ctx->raw_input_on = on ? 1 : 0;
    return true;
}

LRESULT CALLBACK catcursor_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(GetWindowLongPtrW(hwnd, GWLP_USERDATA)));
    if (ctx) {
        if (msg == WM_INPUT) {
            handle_raw_input(ctx, reinterpret_cast<HRAWINPUT>(lp));
        } else if (hwnd == ctx->control
            && (msg == WM_DISPLAYCHANGE || msg == WM_DPICHANGED || (msg == WM_SETTINGCHANGE && wp == SPI_SETCURSORS))) {
            queue_push(ctx, EV_DISPLAY_CHANGED, 0, 0);
        } else if (msg == WM_APP + 1) {
            if (lp == WM_RBUTTONUP) queue_push(ctx, EV_TRAY_RIGHT_CLICK, 0, 0);
            if (lp == WM_LBUTTONDBLCLK) queue_push(ctx, EV_TRAY_DOUBLE_CLICK, 0, 0);
        } else if (hwnd == ctx->control && msg == WM_CAT_UPDATE_CHECK_DONE) {
            queue_push(ctx, EV_UPDATE_CHECK_DONE, static_cast<int32_t>(wp), static_cast<int32_t>(lp));
            return 0;
        } else if (hwnd == ctx->control && msg == WM_CAT_UPDATE_DOWNLOAD_DONE) {
            queue_push(ctx, EV_UPDATE_DOWNLOAD_DONE, static_cast<int32_t>(wp), static_cast<int32_t>(lp));
            return 0;
        } else if (hwnd == ctx->control && msg == ctx->taskbar_msg && ctx->taskbar_msg != 0 && !ctx->benchmark) {
            queue_push(ctx, EV_TASKBAR_CREATED, 0, 0);
        } else if (msg == WM_CLOSE || (msg == WM_ENDSESSION && wp != 0)) {
            queue_push(ctx, EV_QUIT, 0, 0);
            return 0;
        }
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

} // namespace

extern "C" {

int32_t win_init_dpi_and_com(void) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    HRESULT hr = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    return (SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE) ? 1 : 0;
}

void win_uninit_com(void) {
    CoUninitialize();
}

uint64_t win_acquire_single_instance(void) {
    HANDLE m = CreateMutexW(nullptr, FALSE, L"Local\\KittyLaserCursor.Windows");
    if (!m) return 0;
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        CloseHandle(m);
        return 0;
    }
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(m));
}

void win_close_handle(uint64_t handle) {
    if (handle != 0) {
        CloseHandle(reinterpret_cast<HANDLE>(static_cast<uintptr_t>(handle)));
    }
}

int32_t win_restore_cursor_scheme(void) {
    return SystemParametersInfoW(SPI_SETCURSORS, 0, nullptr, 0) ? 1 : 0;
}

int32_t win_guard_wait(uint64_t parent_handle, uint64_t active_handle) {
    HANDLE parent = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(parent_handle));
    HANDLE active = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(active_handle));
    if (!parent || !active) return 1;
    if (WaitForSingleObject(parent, INFINITE) == WAIT_OBJECT_0 &&
        WaitForSingleObject(active, 0) == WAIT_OBJECT_0) {
        win_restore_cursor_scheme();
    }
    return 0;
}

uint64_t win_laser_init(void) {
    auto* ctx = new (std::nothrow) LaserCtx();
    if (!ctx) return 0;

    int n = cursor_metric_for_dpi(0.0);
    ctx->cur_n = n;
    ctx->cur_size_pct = 100;
    ctx->cur_rgb = 0xFF0000u;
    ctx->dot_normal = make_laser_cursor(0, n, ctx->cur_size_pct, ctx->cur_rgb);
    ctx->dot_hand = make_laser_cursor(1, n, ctx->cur_size_pct, ctx->cur_rgb);
    ctx->dot_busy = make_laser_cursor(2, n, ctx->cur_size_pct, ctx->cur_rgb);
    if (!ctx->dot_normal || !ctx->dot_hand || !ctx->dot_busy) {
        destroy_laser_masters(ctx);
        delete ctx;
        return 0;
    }

    SECURITY_ATTRIBUTES sa{};
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    ctx->active = CreateEventW(&sa, TRUE, FALSE, nullptr);
    HANDLE parent = OpenProcess(SYNCHRONIZE, TRUE, GetCurrentProcessId());
    if (!ctx->active || !parent) {
        if (parent) CloseHandle(parent);
        if (ctx->active) CloseHandle(ctx->active);
        destroy_laser_masters(ctx);
        delete ctx;
        return 0;
    }

    wchar_t exe[MAX_PATH]{};
    wchar_t cmd[2 * MAX_PATH]{};
    DWORD len = GetModuleFileNameW(nullptr, exe, MAX_PATH);
    if (len == 0 || len >= MAX_PATH) {
        CloseHandle(parent);
        CloseHandle(ctx->active);
        destroy_laser_masters(ctx);
        delete ctx;
        return 0;
    }

    swprintf(
        cmd,
        2 * MAX_PATH,
        L"\"%ls\" --guard %llu %llu",
        exe,
        static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(parent)),
        static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(ctx->active))
    );

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    PROCESS_INFORMATION pi{};
    BOOL ok = CreateProcessW(exe, cmd, nullptr, nullptr, TRUE, 0, nullptr, nullptr, &si, &pi);
    CloseHandle(parent);
    if (!ok) {
        CloseHandle(ctx->active);
        destroy_laser_masters(ctx);
        delete ctx;
        return 0;
    }
    CloseHandle(pi.hThread);
    ctx->guard = pi.hProcess;
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx));
}

uint64_t win_laser_guard_handle(uint64_t laser_handle) {
    auto* ctx = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    return ctx ? static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx->guard)) : 0;
}

int32_t win_laser_configure(uint64_t laser_handle, int32_t size_pct, uint32_t rgb, double dpi_scale) {
    auto* ctx = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!ctx) return 0;
    int n = cursor_metric_for_dpi(dpi_scale);
    if (ctx->cur_n == n && ctx->cur_size_pct == size_pct && ctx->cur_rgb == rgb) {
        return 1;
    }
    HCURSOR next_normal = make_laser_cursor(0, n, size_pct, rgb);
    HCURSOR next_hand = make_laser_cursor(1, n, size_pct, rgb);
    HCURSOR next_busy = make_laser_cursor(2, n, size_pct, rgb);
    if (!next_normal || !next_hand || !next_busy) {
        if (next_normal) DestroyCursor(next_normal);
        if (next_hand) DestroyCursor(next_hand);
        if (next_busy) DestroyCursor(next_busy);
        return 0;
    }
    destroy_laser_masters(ctx);
    ctx->dot_normal = next_normal;
    ctx->dot_hand = next_hand;
    ctx->dot_busy = next_busy;
    ctx->cur_n = n;
    ctx->cur_size_pct = size_pct;
    ctx->cur_rgb = rgb;
    if (ctx->mode == 1) {
        ctx->mode = -1;
    }
    return 1;
}

int32_t win_laser_set(uint64_t laser_handle, int32_t target) {
    auto* ctx = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!ctx) return 0;
    int32_t norm_target = (target == 0) ? 0 : 1;
    if (ctx->mode == norm_target) return 1;
    if (norm_target == 0) {
        if (win_restore_cursor_scheme()) {
            ResetEvent(ctx->active);
            ctx->mode = 0;
            return 1;
        }
        return 0;
    }
    // Restore once before first activation so any leftover cursors from an older version return to native.
    if (!ctx->initial_restored) {
        win_restore_cursor_scheme();
        ctx->initial_restored = true;
    }
    SetEvent(ctx->active);
    struct CursorSlot { DWORD id; HCURSOR src; };
    CursorSlot slots[3] = {
        { 32512u, ctx->dot_normal }, // OCR_NORMAL
        { 32649u, ctx->dot_hand },   // OCR_HAND
        { 32650u, ctx->dot_busy }    // OCR_APPSTARTING
    };
    for (const auto& slot : slots) {
        HCURSOR copy = CopyCursor(slot.src);
        if (!copy) {
            ctx->mode = -1;
            return 0;
        }
        if (!SetSystemCursor(copy, slot.id)) {
            DestroyCursor(copy);
            ctx->mode = -1;
            return 0;
        }
    }
    ctx->mode = 1;
    return 1;
}

// Windows reloads the user's cursor scheme on display/theme changes; make the next set re-apply ours.
void win_laser_invalidate(uint64_t laser_handle) {
    auto* ctx = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (ctx && ctx->mode != 0) ctx->mode = -1;
}

void win_laser_destroy(uint64_t laser_handle) {
    auto* ctx = reinterpret_cast<LaserCtx*>(static_cast<uintptr_t>(laser_handle));
    if (!ctx) return;
    win_laser_set(laser_handle, 0);
    destroy_laser_masters(ctx);
    if (ctx->guard) CloseHandle(ctx->guard);
    if (ctx->active) CloseHandle(ctx->active);
    delete ctx;
}

uint64_t win_windows_init(int32_t benchmark) {
    auto* ctx = new (std::nothrow) WindowCtx();
    if (!ctx) return 0;

    ctx->benchmark = benchmark;
    ctx->taskbar_msg = RegisterWindowMessageW(L"TaskbarCreated");

    HINSTANCE inst = GetModuleHandleW(nullptr);
    const wchar_t* cls_name = L"KittyLaserCursor.Blood.D2D";
    WNDCLASSW cls{};
    cls.lpfnWndProc = catcursor_wndproc;
    cls.hInstance = inst;
    cls.lpszClassName = cls_name;
    ATOM atom = RegisterClassW(&cls);
    if (!atom && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
        delete ctx;
        return 0;
    }

    DWORD overlay = WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_LAYERED | WS_EX_TOPMOST;
    ctx->control = CreateWindowExW(WS_EX_TOOLWINDOW, cls_name, L"KittyLaserCursor", WS_POPUP, 0, 0, 1, 1, nullptr, nullptr, inst, nullptr);
    ctx->cat_hwnd = CreateWindowExW(WS_EX_TOOLWINDOW | overlay, cls_name, L"KittyLaserCursor", WS_POPUP, 0, 0, 1, 1, nullptr, nullptr, inst, nullptr);
    ctx->yarn_hwnd = CreateWindowExW(WS_EX_TOOLWINDOW | overlay, cls_name, L"KittyLaserCursor", WS_POPUP, 0, 0, 1, 1, nullptr, nullptr, inst, nullptr);
    if (!ctx->control || !ctx->cat_hwnd || !ctx->yarn_hwnd) {
        if (ctx->yarn_hwnd) DestroyWindow(ctx->yarn_hwnd);
        if (ctx->cat_hwnd) DestroyWindow(ctx->cat_hwnd);
        if (ctx->control) DestroyWindow(ctx->control);
        delete ctx;
        return 0;
    }

    SetWindowLongPtrW(ctx->control, GWLP_USERDATA, static_cast<LONG_PTR>(reinterpret_cast<uintptr_t>(ctx)));
    SetWindowLongPtrW(ctx->cat_hwnd, GWLP_USERDATA, static_cast<LONG_PTR>(reinterpret_cast<uintptr_t>(ctx)));
    SetWindowLongPtrW(ctx->yarn_hwnd, GWLP_USERDATA, static_cast<LONG_PTR>(reinterpret_cast<uintptr_t>(ctx)));

    ctx->updater = std::make_shared<UpdateSlot>();
    ctx->updater->notify_hwnd = ctx->control;
    ctx->hc_wait = LoadCursorW(nullptr, IDC_WAIT);
    ctx->hc_appstarting = LoadCursorW(nullptr, IDC_APPSTARTING);
    ctx->hc_hand = LoadCursorW(nullptr, IDC_HAND);
    ctx->hc_ibeam = LoadCursorW(nullptr, IDC_IBEAM);
    ctx->hc_cross = LoadCursorW(nullptr, IDC_CROSS);
    ctx->hc_sizenwse = LoadCursorW(nullptr, IDC_SIZENWSE);
    ctx->hc_sizenesw = LoadCursorW(nullptr, IDC_SIZENESW);
    ctx->hc_sizewe = LoadCursorW(nullptr, IDC_SIZEWE);
    ctx->hc_sizens = LoadCursorW(nullptr, IDC_SIZENS);
    ctx->hc_sizeall = LoadCursorW(nullptr, IDC_SIZEALL);
    ctx->last_mouse_tick = GetTickCount();

    if (!benchmark) {
        ctx->poll_timer = CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
        if (!set_raw_mouse(ctx, true)) {
            if (ctx->poll_timer) CloseHandle(ctx->poll_timer);
            DestroyWindow(ctx->yarn_hwnd);
            DestroyWindow(ctx->cat_hwnd);
            DestroyWindow(ctx->control);
            delete ctx;
            return 0;
        }

        ctx->tray_icon = load_embedded_tray_icon();
        ctx->tray.cbSize = sizeof(ctx->tray);
        ctx->tray.hWnd = ctx->control;
        ctx->tray.uID = 1;
        ctx->tray.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        ctx->tray.uCallbackMessage = WM_APP + 1;
        ctx->tray.hIcon = ctx->tray_icon;
        wcsncpy(ctx->tray.szTip, L"KittyLaserCursor", 127);
        ctx->tray.szTip[127] = L'\0';
        if (!Shell_NotifyIconW(NIM_ADD, &ctx->tray)) {
            if (ctx->tray_icon) DestroyIcon(ctx->tray_icon);
            if (ctx->poll_timer) CloseHandle(ctx->poll_timer);
            DestroyWindow(ctx->yarn_hwnd);
            DestroyWindow(ctx->cat_hwnd);
            DestroyWindow(ctx->control);
            delete ctx;
            return 0;
        }
        ctx->tray_added = 1;
    }

    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx));
}

uint64_t win_windows_cat_hwnd(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    return ctx ? static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx->cat_hwnd)) : 0;
}

uint64_t win_windows_yarn_hwnd(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    return ctx ? static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ctx->yarn_hwnd)) : 0;
}

void win_windows_destroy(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx) return;
    if (ctx->updater) {
        ctx->updater->alive.store(false);
        std::lock_guard<std::mutex> lk(ctx->updater->mu);
        ctx->updater->notify_hwnd = nullptr;
    }
    if (ctx->tray_added) Shell_NotifyIconW(NIM_DELETE, &ctx->tray);
    if (ctx->tray_icon) DestroyIcon(ctx->tray_icon);
    if (ctx->yarn_hwnd) DestroyWindow(ctx->yarn_hwnd);
    if (ctx->cat_hwnd) DestroyWindow(ctx->cat_hwnd);
    if (ctx->control) DestroyWindow(ctx->control);
    if (ctx->poll_timer) CloseHandle(ctx->poll_timer);
    delete ctx;
}

int32_t win_set_pointer_capture(uint64_t ctx_handle, int32_t on) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || ctx->benchmark) return 0;
    if (ctx->raw_input_on == (on ? 1 : 0)) return 1;
    ctx->pointer_burst = 0;
    return set_raw_mouse(ctx, on != 0) ? 1 : 0;
}

int32_t win_pump_messages(uint64_t ctx_handle, int32_t max_msgs) {
    (void)ctx_handle;
    MSG msg;
    int32_t count = 0;
    while (count < max_msgs && PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
        count++;
    }
    return count;
}

int32_t win_pop_event(uint64_t ctx_handle, WinEvent* out) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !out || ctx->q_head == ctx->q_tail) return 0;
    *out = ctx->queue[ctx->q_head];
    ctx->q_head = (ctx->q_head + 1u) % kEventQueueCap;
    return 1;
}

int32_t win_get_cursor_pos(WinPoint* out) {
    if (!out) return 0;
    POINT pt{0, 0};
    if (!GetCursorPos(&pt)) return 0;
    out->x = static_cast<int32_t>(pt.x);
    out->y = static_cast<int32_t>(pt.y);
    return 1;
}

int32_t win_is_left_button_down(void) {
    return (GetAsyncKeyState(VK_LBUTTON) & 0x8000) ? 1 : 0;
}

int32_t win_monitor_from_point(int32_t x, int32_t y, WinMonitor* out) {
    if (!out) return 0;
    POINT pt{static_cast<LONG>(x), static_cast<LONG>(y)};
    HMONITOR mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(mon, &info)) return 0;
    UINT dpi_x = 96, dpi_y = 96;
    GetDpiForMonitor(mon, MDT_EFFECTIVE_DPI, &dpi_x, &dpi_y);
    out->handle = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(mon));
    out->left = static_cast<int32_t>(info.rcMonitor.left);
    out->top = static_cast<int32_t>(info.rcMonitor.top);
    out->right = static_cast<int32_t>(info.rcMonitor.right);
    out->bottom = static_cast<int32_t>(info.rcMonitor.bottom);
    out->dpi = static_cast<double>(dpi_x) / 96.0;
    return 1;
}

int32_t win_sample_activity(uint64_t ctx_handle, WinActivity* out) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !out) return 0;
    out->cursor_kind = 0;
    out->last_input_tick = 0;
    out->last_mouse_tick = ctx->last_mouse_tick;

    CURSORINFO ci{};
    ci.cbSize = sizeof(ci);
    if (GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING) && ci.hCursor) {
        if (ci.hCursor == ctx->hc_wait) out->cursor_kind = 1;
        else if (ci.hCursor == ctx->hc_appstarting) out->cursor_kind = 2;
        else if (ci.hCursor == ctx->hc_hand) out->cursor_kind = 3;
        else if (ci.hCursor == ctx->hc_ibeam) out->cursor_kind = 4;
        else if (ci.hCursor == ctx->hc_sizenwse
            || ci.hCursor == ctx->hc_sizenesw
            || ci.hCursor == ctx->hc_sizewe
            || ci.hCursor == ctx->hc_sizens
            || ci.hCursor == ctx->hc_sizeall) out->cursor_kind = 5;
        else if (ci.hCursor == ctx->hc_cross) out->cursor_kind = 6;
    }

    LASTINPUTINFO lii{};
    lii.cbSize = sizeof(lii);
    if (GetLastInputInfo(&lii)) {
        out->last_input_tick = lii.dwTime;
    }
    return 1;
}

void win_layer_hide(uint64_t hwnd_val) {
    HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(hwnd_val));
    if (hwnd) ShowWindow(hwnd, SW_HIDE);
}

// Stack `hwnd` directly above or below `other` without moving, resizing or activating either.
void win_layer_order(uint64_t hwnd_val, uint64_t other_val, int32_t above) {
    HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(hwnd_val));
    HWND other = reinterpret_cast<HWND>(static_cast<uintptr_t>(other_val));
    if (!hwnd || !other) return;
    HWND lower = above ? other : hwnd;
    HWND upper = above ? hwnd : other;
    SetWindowPos(lower, upper, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER);
}

int32_t win_tray_set_tip(uint64_t ctx_handle, const uint8_t* tip_ptr, size_t tip_len) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->tray_added) return 0;
    utf8_to_wide(tip_ptr, tip_len, ctx->tray.szTip, 128);
    return Shell_NotifyIconW(NIM_MODIFY, &ctx->tray) ? 1 : 0;
}

int32_t win_tray_readd(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || ctx->benchmark) return 0;
    return Shell_NotifyIconW(NIM_ADD, &ctx->tray) ? 1 : 0;
}

int32_t win_show_context_menu(
    uint64_t ctx_handle,
    const WinMenuState* st,
    const uint8_t* ver_ptr,
    size_t ver_len
) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !st) return 0;
    HMENU m = CreatePopupMenu();
    if (!m) return 0;

    wchar_t ver_w[32];
    utf8_to_wide(ver_ptr, ver_len, ver_w, 32);
    wchar_t update_label[96];
    swprintf(update_label, 96, L"\x68C0\x67E5\x66F4\x65B0 (v%ls)...", ver_w[0] ? ver_w : L"2.4.0");

    // 猫咪花色 ▸
    HMENU coat_menu = CreatePopupMenu();
    if (coat_menu) {
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 0 ? MF_CHECKED : 0), 1, L"\x9ED1\x732B");
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 1 ? MF_CHECKED : 0), 2, L"\x6A58\x732B");
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 2 ? MF_CHECKED : 0), 201, L"\x4E09\x82B1");
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 3 ? MF_CHECKED : 0), 202, L"\x5E03\x5076");
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 4 ? MF_CHECKED : 0), 203, L"\x94F6\x6E10\x5C42");
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 5 ? MF_CHECKED : 0), 204, L"\x91D1\x6E10\x5C42");
        AppendMenuW(coat_menu, MF_STRING | (st->coat_id == 6 ? MF_CHECKED : 0), 205, L"\x66B9\x7F57");
        AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(coat_menu), L"\x732B\x54AA\x82B1\x8272");
    }

    // 猫咪大小 ▸
    HMENU size_menu = CreatePopupMenu();
    if (size_menu) {
        AppendMenuW(size_menu, MF_STRING | (st->size_px == 55 ? MF_CHECKED : 0), 55, L"\x5C0F");
        AppendMenuW(size_menu, MF_STRING | (st->size_px == 78 ? MF_CHECKED : 0), 78, L"\x4E2D");
        AppendMenuW(size_menu, MF_STRING | (st->size_px == 116 ? MF_CHECKED : 0), 116, L"\x5927");
        AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(size_menu), L"\x732B\x54AA\x5927\x5C0F");
    }

    // 猫咪透明度 ▸
    HMENU opacity_menu = CreatePopupMenu();
    if (opacity_menu) {
        AppendMenuW(opacity_menu, MF_STRING | (st->opacity == 100 ? MF_CHECKED : 0), 300, L"100%");
        AppendMenuW(opacity_menu, MF_STRING | (st->opacity == 85 ? MF_CHECKED : 0), 301, L"85%");
        AppendMenuW(opacity_menu, MF_STRING | (st->opacity == 70 ? MF_CHECKED : 0), 302, L"70%");
        AppendMenuW(opacity_menu, MF_STRING | (st->opacity == 55 ? MF_CHECKED : 0), 303, L"55%");
        AppendMenuW(opacity_menu, MF_STRING | (st->opacity == 40 ? MF_CHECKED : 0), 304, L"40%");
        AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(opacity_menu), L"\x732B\x54AA\x900F\x660E\x5EA6");
    }

    // 激光笔大小 ▸
    HMENU laser_size_menu = CreatePopupMenu();
    if (laser_size_menu) {
        AppendMenuW(laser_size_menu, MF_STRING | (st->laser_size_pct == 70 ? MF_CHECKED : 0), 401, L"\x5C0F");
        AppendMenuW(laser_size_menu, MF_STRING | (st->laser_size_pct == 100 ? MF_CHECKED : 0), 402, L"\x4E2D");
        AppendMenuW(laser_size_menu, MF_STRING | (st->laser_size_pct == 130 ? MF_CHECKED : 0), 403, L"\x5927");
        AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(laser_size_menu), L"\x6FC0\x5149\x7B14\x5927\x5C0F");
    }

    // 激光笔颜色 ▸
    HMENU laser_color_menu = CreatePopupMenu();
    if (laser_color_menu) {
        AppendMenuW(laser_color_menu, MF_STRING | (st->laser_color_id == 0 ? MF_CHECKED : 0), 501, L"\x7EA2\x8272");
        AppendMenuW(laser_color_menu, MF_STRING | (st->laser_color_id == 1 ? MF_CHECKED : 0), 502, L"\x7EFF\x8272");
        AppendMenuW(laser_color_menu, MF_STRING | (st->laser_color_id == 2 ? MF_CHECKED : 0), 503, L"\x84DD\x8272");
        AppendMenuW(laser_color_menu, MF_STRING | (st->laser_color_id == 3 ? MF_CHECKED : 0), 504, L"\x7D2B\x8272");
        AppendMenuW(laser_color_menu, MF_STRING | (st->laser_color_id == 4 ? MF_CHECKED : 0), 505, L"\x6A59\x8272");
        AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(laser_color_menu), L"\x6FC0\x5149\x7B14\x989C\x8272");
    }

    // 状态动画 ▸
    HMENU anim_menu = CreatePopupMenu();
    if (anim_menu) {
        AppendMenuW(anim_menu, MF_STRING | (st->anim_loading ? MF_CHECKED : 0), 601, L"\x8F7D\x5165\x4E2D");
        AppendMenuW(anim_menu, MF_STRING | (st->anim_typing ? MF_CHECKED : 0), 602, L"\x6253\x5B57\x4E2D");
        AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(anim_menu), L"\x72B6\x6001\x52A8\x753B");
    }

    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, 5, L"\x55B5\x4E00\x58F0 (Meow!)");
    AppendMenuW(m, MF_STRING | (st->autostart_on ? MF_CHECKED : 0), 6, L"\x5F00\x673A\x81EA\x52A8\x542F\x52A8");
    AppendMenuW(m, MF_STRING, 7, update_label);
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(
        m,
        MF_STRING,
        3,
        st->is_paused
            ? L"\x6062\x590D KittyLaserCursor"
            : L"\x6682\x505C\x5E76\x6062\x590D\x7CFB\x7EDF\x6307\x9488"
    );
    AppendMenuW(m, MF_STRING, 4, L"\x9000\x51FA");

    POINT pt{0, 0};
    GetCursorPos(&pt);
    SetForegroundWindow(ctx->control);
    int cmd = static_cast<int>(TrackPopupMenu(m, TPM_RETURNCMD | TPM_RIGHTBUTTON, pt.x, pt.y, 0, ctx->control, nullptr));
    DestroyMenu(m);
    PostMessageW(ctx->control, WM_NULL, 0, 0);
    return static_cast<int32_t>(cmd);
}

int32_t win_arch_is_arm64(void) {
#if defined(_M_ARM64) || defined(__aarch64__)
    return 1;
#else
    return 0;
#endif
}

namespace {

constexpr wchar_t kRunRegPath[] = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kRunValueName[] = L"KittyLaserCursor";
constexpr wchar_t kLegacyRunValueName[] = L"CatCursor";

bool reg_has_named_value(HKEY root, const wchar_t* value_name) {
    HKEY key = nullptr;
    if (RegOpenKeyExW(root, kRunRegPath, 0, KEY_QUERY_VALUE, &key) != ERROR_SUCCESS) return false;
    DWORD type = 0;
    DWORD size = 0;
    LONG rc = RegQueryValueExW(key, value_name, nullptr, &type, nullptr, &size);
    RegCloseKey(key);
    return rc == ERROR_SUCCESS && (type == REG_SZ || type == REG_EXPAND_SZ) && size > sizeof(wchar_t);
}

bool reg_has_autostart(HKEY root) {
    return reg_has_named_value(root, kRunValueName) || reg_has_named_value(root, kLegacyRunValueName);
}

std::wstring utf8_to_wstring(const uint8_t* src, size_t len) {
    if (!src || len == 0) return {};
    int need = MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(src), static_cast<int>(len), nullptr, 0);
    if (need <= 0) return {};
    std::wstring out(static_cast<size_t>(need), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, reinterpret_cast<const char*>(src), static_cast<int>(len), out.data(), need);
    return out;
}

std::string wstring_to_utf8(const std::wstring& w) {
    if (w.empty()) return {};
    int need = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    if (need <= 0) return {};
    std::string out(static_cast<size_t>(need), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), out.data(), need, nullptr, nullptr);
    return out;
}

std::wstring sanitize_filename(const std::wstring& name) {
    std::wstring clean;
    clean.reserve(name.size());
    for (wchar_t c : name) {
        if ((c >= L'A' && c <= L'Z') || (c >= L'a' && c <= L'z') ||
            (c >= L'0' && c <= L'9') || c == L'.' || c == L'_' || c == L'-') {
            clean.push_back(c);
        }
    }
    if (clean.empty() || clean[0] == L'.') return L"KittyLaserCursor-Setup.exe";
    return clean;
}

bool winhttp_fetch_bytes(const std::wstring& url, size_t max_bytes, std::string& out_body, int32_t& out_status) {
    out_body.clear();
    out_status = 0;

    URL_COMPONENTSW uc{};
    uc.dwStructSize = sizeof(uc);
    wchar_t host[256]{};
    wchar_t path[1024]{};
    uc.lpszHostName = host;
    uc.dwHostNameLength = 256;
    uc.lpszUrlPath = path;
    uc.dwUrlPathLength = 1024;
    if (!WinHttpCrackUrl(url.c_str(), static_cast<DWORD>(url.size()), 0, &uc)) return false;
    if (uc.nScheme != INTERNET_SCHEME_HTTPS) return false;

    HINTERNET hSession = WinHttpOpen(
        L"KittyLaserCursor/2.4.0",
        WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
        WINHTTP_NO_PROXY_NAME,
        WINHTTP_NO_PROXY_BYPASS,
        0
    );
    if (!hSession) return false;

    WinHttpSetTimeouts(hSession, 5000, 5000, 5000, 15000);
    DWORD redirect = WINHTTP_OPTION_REDIRECT_POLICY_DISALLOW_HTTPS_TO_HTTP;
    WinHttpSetOption(hSession, WINHTTP_OPTION_REDIRECT_POLICY, &redirect, sizeof(redirect));

    HINTERNET hConnect = WinHttpConnect(hSession, host, uc.nPort, 0);
    if (!hConnect) {
        WinHttpCloseHandle(hSession);
        return false;
    }

    HINTERNET hRequest = WinHttpOpenRequest(
        hConnect,
        L"GET",
        path[0] ? path : L"/",
        nullptr,
        WINHTTP_NO_REFERER,
        WINHTTP_DEFAULT_ACCEPT_TYPES,
        WINHTTP_FLAG_SECURE
    );
    if (!hRequest) {
        WinHttpCloseHandle(hConnect);
        WinHttpCloseHandle(hSession);
        return false;
    }

    const wchar_t* headers = L"Accept: application/vnd.github+json\r\nX-GitHub-Api-Version: 2022-11-28\r\n";
    bool ok = false;
    if (WinHttpSendRequest(hRequest, headers, static_cast<DWORD>(-1L), WINHTTP_NO_REQUEST_DATA, 0, 0, 0)
        && WinHttpReceiveResponse(hRequest, nullptr)) {
        DWORD status = 0;
        DWORD status_sz = sizeof(status);
        if (WinHttpQueryHeaders(
                hRequest,
                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                WINHTTP_HEADER_NAME_BY_INDEX,
                &status,
                &status_sz,
                WINHTTP_NO_HEADER_INDEX)) {
            out_status = static_cast<int32_t>(status);
        }
        char chunk[8192];
        DWORD avail = 0;
        while (WinHttpQueryDataAvailable(hRequest, &avail) && avail > 0) {
            DWORD to_read = avail < sizeof(chunk) ? avail : static_cast<DWORD>(sizeof(chunk));
            DWORD read_bytes = 0;
            if (!WinHttpReadData(hRequest, chunk, to_read, &read_bytes) || read_bytes == 0) break;
            if (out_body.size() + read_bytes > max_bytes) {
                out_body.clear();
                ok = false;
                goto done;
            }
            out_body.append(chunk, read_bytes);
        }
        ok = (out_status == 200);
    }

done:
    WinHttpCloseHandle(hRequest);
    WinHttpCloseHandle(hConnect);
    WinHttpCloseHandle(hSession);
    return ok;
}

std::string ascii_lower_str(const std::string& s) {
    std::string r = s;
    for (char& c : r) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c + 32);
    }
    return r;
}

std::string find_sha256_in_sums(const std::string& sums, const std::string& filename) {
    std::string want = ascii_lower_str(filename);
    size_t pos = 0;
    while (pos < sums.size()) {
        size_t eol = sums.find('\n', pos);
        if (eol == std::string::npos) eol = sums.size();
        std::string line = sums.substr(pos, eol - pos);
        pos = eol + 1;
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' || line.back() == '\t')) line.pop_back();
        size_t first_ws = line.find_first_of(" \t");
        if (first_ws != 64) continue;
        std::string hash = ascii_lower_str(line.substr(0, 64));
        bool hex_ok = true;
        for (char c : hash) {
            if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) { hex_ok = false; break; }
        }
        if (!hex_ok) continue;
        size_t name_start = line.find_first_not_of(" \t*", first_ws);
        if (name_start == std::string::npos) continue;
        std::string fname = ascii_lower_str(line.substr(name_start));
        if (fname == want) return hash;
    }
    return {};
}

bool winhttp_download_installer(
    const std::wstring& asset_url,
    const std::wstring& asset_name,
    const std::wstring& sha256_url,
    std::wstring& out_final_path
) {
    out_final_path.clear();

    std::string expected_sha;
    if (!sha256_url.empty()) {
        std::string sums_body;
        int32_t sums_status = 0;
        if (winhttp_fetch_bytes(sha256_url, 65536, sums_body, sums_status)) {
            expected_sha = find_sha256_in_sums(sums_body, wstring_to_utf8(asset_name));
        }
    }

    URL_COMPONENTSW uc{};
    uc.dwStructSize = sizeof(uc);
    wchar_t host[256]{};
    wchar_t path[1024]{};
    uc.lpszHostName = host;
    uc.dwHostNameLength = 256;
    uc.lpszUrlPath = path;
    uc.dwUrlPathLength = 1024;
    if (!WinHttpCrackUrl(asset_url.c_str(), static_cast<DWORD>(asset_url.size()), 0, &uc)) return false;
    if (uc.nScheme != INTERNET_SCHEME_HTTPS) return false;

    wchar_t temp_root[MAX_PATH]{};
    DWORD tn = GetTempPathW(MAX_PATH, temp_root);
    if (tn == 0 || tn >= MAX_PATH - 64) return false;
    std::wstring dir = std::wstring(temp_root) + L"KittyLaserCursor-Update";
    CreateDirectoryW(dir.c_str(), nullptr);

    std::wstring clean_name = sanitize_filename(asset_name);
    std::wstring final_path = dir + L"\\" + clean_name;
    std::wstring part_path = final_path + L".part";
    DeleteFileW(part_path.c_str());

    HINTERNET hSession = WinHttpOpen(
        L"KittyLaserCursor/2.4.0",
        WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
        WINHTTP_NO_PROXY_NAME,
        WINHTTP_NO_PROXY_BYPASS,
        0
    );
    if (!hSession) return false;
    WinHttpSetTimeouts(hSession, 5000, 10000, 10000, 30000);
    DWORD redirect = WINHTTP_OPTION_REDIRECT_POLICY_DISALLOW_HTTPS_TO_HTTP;
    WinHttpSetOption(hSession, WINHTTP_OPTION_REDIRECT_POLICY, &redirect, sizeof(redirect));

    HINTERNET hConnect = WinHttpConnect(hSession, host, uc.nPort, 0);
    HINTERNET hRequest = hConnect
        ? WinHttpOpenRequest(hConnect, L"GET", path[0] ? path : L"/", nullptr, WINHTTP_NO_REFERER, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE)
        : nullptr;
    HANDLE hFile = INVALID_HANDLE_VALUE;
    BCRYPT_ALG_HANDLE hAlg = nullptr;
    BCRYPT_HASH_HANDLE hHash = nullptr;
    bool ok = false;

    if (hRequest && WinHttpSendRequest(hRequest, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0)
        && WinHttpReceiveResponse(hRequest, nullptr)) {
        DWORD status = 0;
        DWORD status_sz = sizeof(status);
        WinHttpQueryHeaders(
            hRequest,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            WINHTTP_HEADER_NAME_BY_INDEX,
            &status,
            &status_sz,
            WINHTTP_NO_HEADER_INDEX
        );
        if (status == 200) {
            hFile = CreateFileW(part_path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
            if (hFile != INVALID_HANDLE_VALUE &&
                BCryptOpenAlgorithmProvider(&hAlg, BCRYPT_SHA256_ALGORITHM, nullptr, 0) == 0 &&
                BCryptCreateHash(hAlg, &hHash, nullptr, 0, nullptr, 0, 0) == 0) {
                uint8_t buf[32768];
                DWORD avail = 0;
                uint64_t total = 0;
                bool header_checked = false;
                bool mz_ok = false;
                bool io_ok = true;

                while (io_ok && WinHttpQueryDataAvailable(hRequest, &avail) && avail > 0) {
                    DWORD to_read = avail < sizeof(buf) ? avail : static_cast<DWORD>(sizeof(buf));
                    DWORD got = 0;
                    if (!WinHttpReadData(hRequest, buf, to_read, &got) || got == 0) break;
                    if (!header_checked) {
                        header_checked = true;
                        mz_ok = (got >= 2 && buf[0] == 'M' && buf[1] == 'Z');
                    }
                    total += got;
                    if (!mz_ok || total > 128ull * 1024ull * 1024ull) {
                        io_ok = false;
                        break;
                    }
                    DWORD written = 0;
                    if (!WriteFile(hFile, buf, got, &written, nullptr) || written != got) {
                        io_ok = false;
                        break;
                    }
                    if (BCryptHashData(hHash, buf, got, 0) != 0) {
                        io_ok = false;
                        break;
                    }
                }

                if (io_ok && mz_ok && total >= 65536) {
                    uint8_t digest[32]{};
                    if (BCryptFinishHash(hHash, digest, sizeof(digest), 0) == 0) {
                        char hex[65]{};
                        static const char kHex[] = "0123456789abcdef";
                        for (int i = 0; i < 32; ++i) {
                            hex[i * 2] = kHex[(digest[i] >> 4) & 0xF];
                            hex[i * 2 + 1] = kHex[digest[i] & 0xF];
                        }
                        if (expected_sha.empty() || expected_sha == hex) {
                            ok = true;
                        }
                    }
                }
            }
        }
    }

    if (hHash) BCryptDestroyHash(hHash);
    if (hAlg) BCryptCloseAlgorithmProvider(hAlg, 0);
    if (hFile != INVALID_HANDLE_VALUE) CloseHandle(hFile);
    if (hRequest) WinHttpCloseHandle(hRequest);
    if (hConnect) WinHttpCloseHandle(hConnect);
    if (hSession) WinHttpCloseHandle(hSession);

    if (ok) {
        if (MoveFileExW(part_path.c_str(), final_path.c_str(), MOVEFILE_REPLACE_EXISTING)) {
            out_final_path = final_path;
            return true;
        }
    }
    DeleteFileW(part_path.c_str());
    return false;
}

struct CheckJobArgs {
    std::shared_ptr<UpdateSlot> slot;
    std::wstring url;
    int32_t manual;
};

DWORD WINAPI update_check_thread(LPVOID param) {
    std::unique_ptr<CheckJobArgs> args(static_cast<CheckJobArgs*>(param));
    std::string body;
    int32_t status = 0;
    winhttp_fetch_bytes(args->url, 262144, body, status);

    HWND hwnd = nullptr;
    {
        std::lock_guard<std::mutex> lk(args->slot->mu);
        args->slot->check_body = std::move(body);
        hwnd = args->slot->notify_hwnd;
    }
    args->slot->busy.store(false);
    if (args->slot->alive.load() && hwnd) {
        PostMessageW(hwnd, WM_CAT_UPDATE_CHECK_DONE, static_cast<WPARAM>(status), static_cast<LPARAM>(args->manual));
    }
    return 0;
}

struct DownloadJobArgs {
    std::shared_ptr<UpdateSlot> slot;
    std::wstring asset_url;
    std::wstring asset_name;
    std::wstring sha256_url;
};

DWORD WINAPI update_download_thread(LPVOID param) {
    std::unique_ptr<DownloadJobArgs> args(static_cast<DownloadJobArgs*>(param));
    std::wstring final_path;
    bool ok = winhttp_download_installer(args->asset_url, args->asset_name, args->sha256_url, final_path);

    HWND hwnd = nullptr;
    {
        std::lock_guard<std::mutex> lk(args->slot->mu);
        args->slot->download_path = ok ? wstring_to_utf8(final_path) : std::string();
        hwnd = args->slot->notify_hwnd;
    }
    args->slot->busy.store(false);
    if (args->slot->alive.load() && hwnd) {
        PostMessageW(hwnd, WM_CAT_UPDATE_DOWNLOAD_DONE, static_cast<WPARAM>(ok ? 1 : 0), 0);
    }
    return 0;
}

} // namespace

int32_t win_autostart_get(void) {
    if (reg_has_autostart(HKEY_CURRENT_USER)) return 1;
    if (reg_has_autostart(HKEY_LOCAL_MACHINE)) return 1;
    return 0;
}

int32_t win_autostart_set(int32_t enabled) {
    if (enabled) {
        wchar_t exe_path[MAX_PATH]{};
        DWORD len = GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
        if (len == 0 || len >= MAX_PATH - 4) return 0;
        std::wstring val = std::wstring(L"\"") + exe_path + L"\"";
        HKEY key = nullptr;
        if (RegCreateKeyExW(HKEY_CURRENT_USER, kRunRegPath, 0, nullptr, 0, KEY_SET_VALUE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
            return 0;
        }
        LONG rc = RegSetValueExW(
            key,
            kRunValueName,
            0,
            REG_SZ,
            reinterpret_cast<const BYTE*>(val.c_str()),
            static_cast<DWORD>((val.size() + 1) * sizeof(wchar_t))
        );
        RegDeleteValueW(key, kLegacyRunValueName);
        RegCloseKey(key);
        return rc == ERROR_SUCCESS ? 1 : 0;
    }

    bool ok = true;
    HKEY hkcu = nullptr;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunRegPath, 0, KEY_SET_VALUE, &hkcu) == ERROR_SUCCESS) {
        LONG rc1 = RegDeleteValueW(hkcu, kRunValueName);
        LONG rc2 = RegDeleteValueW(hkcu, kLegacyRunValueName);
        if ((rc1 != ERROR_SUCCESS && rc1 != ERROR_FILE_NOT_FOUND)
            || (rc2 != ERROR_SUCCESS && rc2 != ERROR_FILE_NOT_FOUND)) {
            ok = false;
        }
        RegCloseKey(hkcu);
    }
    if (reg_has_autostart(HKEY_LOCAL_MACHINE)) {
        HKEY hklm = nullptr;
        if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, kRunRegPath, 0, KEY_SET_VALUE, &hklm) == ERROR_SUCCESS) {
            LONG rc1 = RegDeleteValueW(hklm, kRunValueName);
            LONG rc2 = RegDeleteValueW(hklm, kLegacyRunValueName);
            if ((rc1 != ERROR_SUCCESS && rc1 != ERROR_FILE_NOT_FOUND)
                || (rc2 != ERROR_SUCCESS && rc2 != ERROR_FILE_NOT_FOUND)) {
                ok = false;
            }
            RegCloseKey(hklm);
        } else {
            ok = false;
        }
    }
    return ok ? 1 : 0;
}

int32_t win_update_check_async(
    uint64_t ctx_handle,
    const uint8_t* owner_ptr,
    size_t owner_len,
    const uint8_t* repo_ptr,
    size_t repo_len,
    int32_t manual
) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->updater || ctx->benchmark) return 0;
    bool expected = false;
    if (!ctx->updater->busy.compare_exchange_strong(expected, true)) return 0;

    std::wstring owner = utf8_to_wstring(owner_ptr, owner_len);
    std::wstring repo = utf8_to_wstring(repo_ptr, repo_len);
    auto* args = new (std::nothrow) CheckJobArgs{
        ctx->updater,
        L"https://api.github.com/repos/" + owner + L"/" + repo + L"/releases/latest",
        manual
    };
    if (!args) {
        ctx->updater->busy.store(false);
        return 0;
    }
    HANDLE th = CreateThread(nullptr, 0, update_check_thread, args, 0, nullptr);
    if (!th) {
        delete args;
        ctx->updater->busy.store(false);
        return 0;
    }
    CloseHandle(th);
    return 1;
}

int32_t win_update_result_len(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->updater) return 0;
    std::lock_guard<std::mutex> lk(ctx->updater->mu);
    return static_cast<int32_t>(ctx->updater->check_body.size());
}

int32_t win_update_take_result(uint64_t ctx_handle, uint8_t* buf, size_t buf_len) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->updater || !buf || buf_len == 0) return 0;
    std::lock_guard<std::mutex> lk(ctx->updater->mu);
    size_t n = ctx->updater->check_body.size();
    if (n > buf_len) n = buf_len;
    if (n > 0) std::memcpy(buf, ctx->updater->check_body.data(), n);
    ctx->updater->check_body.clear();
    return static_cast<int32_t>(n);
}

int32_t win_update_download_async(
    uint64_t ctx_handle,
    const uint8_t* url_ptr,
    size_t url_len,
    const uint8_t* name_ptr,
    size_t name_len,
    const uint8_t* sha_ptr,
    size_t sha_len
) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->updater || ctx->benchmark) return 0;
    bool expected = false;
    if (!ctx->updater->busy.compare_exchange_strong(expected, true)) return 0;

    auto* args = new (std::nothrow) DownloadJobArgs{
        ctx->updater,
        utf8_to_wstring(url_ptr, url_len),
        utf8_to_wstring(name_ptr, name_len),
        utf8_to_wstring(sha_ptr, sha_len)
    };
    if (!args) {
        ctx->updater->busy.store(false);
        return 0;
    }
    HANDLE th = CreateThread(nullptr, 0, update_download_thread, args, 0, nullptr);
    if (!th) {
        delete args;
        ctx->updater->busy.store(false);
        return 0;
    }
    CloseHandle(th);
    return 1;
}

int32_t win_update_download_path_len(uint64_t ctx_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->updater) return 0;
    std::lock_guard<std::mutex> lk(ctx->updater->mu);
    return static_cast<int32_t>(ctx->updater->download_path.size());
}

int32_t win_update_take_download_path(uint64_t ctx_handle, uint8_t* buf, size_t buf_len) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    if (!ctx || !ctx->updater || !buf || buf_len == 0) return 0;
    std::lock_guard<std::mutex> lk(ctx->updater->mu);
    size_t n = ctx->updater->download_path.size();
    if (n > buf_len) n = buf_len;
    if (n > 0) std::memcpy(buf, ctx->updater->download_path.data(), n);
    ctx->updater->download_path.clear();
    return static_cast<int32_t>(n);
}

int32_t win_http_get_sync(
    const uint8_t* url_ptr,
    size_t url_len,
    uint8_t* buf,
    size_t buf_len
) {
    if (!url_ptr || url_len == 0 || !buf || buf_len == 0) return -1;
    std::wstring url = utf8_to_wstring(url_ptr, url_len);
    std::string body;
    int32_t status = 0;
    if (!winhttp_fetch_bytes(url, buf_len, body, status)) {
        return status > 0 ? -status : -1;
    }
    size_t n = body.size() < buf_len ? body.size() : buf_len;
    if (n > 0) std::memcpy(buf, body.data(), n);
    return static_cast<int32_t>(n);
}

int32_t win_launch_installer(const uint8_t* path_ptr, size_t path_len) {
    std::wstring exe_path = utf8_to_wstring(path_ptr, path_len);
    if (exe_path.empty()) return 0;
    HINSTANCE res = ShellExecuteW(nullptr, L"open", exe_path.c_str(), L"/SILENT /AUTOUPDATE", nullptr, SW_SHOWNORMAL);
    return reinterpret_cast<intptr_t>(res) > 32 ? 1 : 0;
}

uint64_t win_timer_create(void) {
    HANDLE t = CreateWaitableTimerExW(nullptr, nullptr, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    if (!t) t = CreateWaitableTimerW(nullptr, FALSE, nullptr);
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(t));
}

int32_t win_timer_set_relative_100ns(uint64_t timer_handle, int64_t due_100ns) {
    HANDLE t = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(timer_handle));
    if (!t) return 0;
    LARGE_INTEGER due{};
    due.QuadPart = due_100ns;
    return SetWaitableTimer(t, &due, 0, nullptr, nullptr, FALSE) ? 1 : 0;
}

void win_timer_cancel(uint64_t timer_handle) {
    HANDLE t = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(timer_handle));
    if (t) CancelWaitableTimer(t);
}

int32_t win_wait_timer_or_input(uint64_t ctx_handle, uint64_t timer_handle, uint64_t guard_handle) {
    auto* ctx = reinterpret_cast<WindowCtx*>(static_cast<uintptr_t>(ctx_handle));
    HANDLE waits[3];
    DWORD count = 0;
    waits[count++] = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(timer_handle));
    DWORD guard_at = MAXIMUM_WAIT_OBJECTS;
    if (guard_handle != 0) {
        guard_at = count;
        waits[count++] = reinterpret_cast<HANDLE>(static_cast<uintptr_t>(guard_handle));
    }
    DWORD mask = QS_ALLINPUT;
    if (ctx && ctx->pointer_burst) {
        ctx->pointer_burst = 0;
        LARGE_INTEGER due{};
        due.QuadPart = -kPointerPoll100ns;
        if (ctx->poll_timer && SetWaitableTimer(ctx->poll_timer, &due, 0, nullptr, nullptr, FALSE)) {
            waits[count++] = ctx->poll_timer;
            mask &= ~static_cast<DWORD>(QS_RAWINPUT);
        }
    }
    DWORD res = MsgWaitForMultipleObjectsEx(count, waits, INFINITE, mask, MWMO_INPUTAVAILABLE);
    if (res == WAIT_FAILED) return -1;
    if (res == WAIT_OBJECT_0) return 0;
    if (guard_at < count && res == WAIT_OBJECT_0 + guard_at) return 1;
    return 2;
}

void win_show_error_box(const uint8_t* title_ptr, size_t title_len, const uint8_t* msg_ptr, size_t msg_len) {
    wchar_t title[128];
    wchar_t msg[512];
    utf8_to_wide(title_ptr, title_len, title, 128);
    utf8_to_wide(msg_ptr, msg_len, msg, 512);
    MessageBoxW(nullptr, msg, title, MB_ICONERROR);
}

void win_show_info_box(const uint8_t* title_ptr, size_t title_len, const uint8_t* msg_ptr, size_t msg_len) {
    wchar_t title[128];
    wchar_t msg[1024];
    utf8_to_wide(title_ptr, title_len, title, 128);
    utf8_to_wide(msg_ptr, msg_len, msg, 1024);
    MessageBoxW(nullptr, msg, title, MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
}

int32_t win_ask_yes_no(const uint8_t* title_ptr, size_t title_len, const uint8_t* msg_ptr, size_t msg_len) {
    wchar_t title[128];
    wchar_t msg[1024];
    utf8_to_wide(title_ptr, title_len, title, 128);
    utf8_to_wide(msg_ptr, msg_len, msg, 1024);
    return MessageBoxW(nullptr, msg, title, MB_YESNO | MB_ICONQUESTION | MB_SETFOREGROUND) == IDYES ? 1 : 0;
}

int32_t win_open_url(const uint8_t* url_ptr, size_t url_len) {
    std::wstring url = utf8_to_wstring(url_ptr, url_len);
    if (url.rfind(L"https://", 0) != 0) return 0;
    HINSTANCE res = ShellExecuteW(nullptr, L"open", url.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
    return reinterpret_cast<intptr_t>(res) > 32 ? 1 : 0;
}

// ============================================================================
// Direct2D offscreen vector canvas bridge
// ============================================================================

uint64_t d2d_create(void) {
    auto* c = new (std::nothrow) D2DCanvas();
    if (!c) return 0;
    c->mem_dc = CreateCompatibleDC(nullptr);
    if (!c->mem_dc) {
        delete c;
        return 0;
    }
    if (FAILED(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, &c->factory)) || !c->factory) {
        DeleteDC(c->mem_dc);
        delete c;
        return 0;
    }
    if (!c->create_target()) {
        c->factory->Release();
        DeleteDC(c->mem_dc);
        delete c;
        return 0;
    }
    D2D1_STROKE_STYLE_PROPERTIES sp = D2D1::StrokeStyleProperties(
        D2D1_CAP_STYLE_ROUND,
        D2D1_CAP_STYLE_ROUND,
        D2D1_CAP_STYLE_ROUND,
        D2D1_LINE_JOIN_ROUND,
        10.0f,
        D2D1_DASH_STYLE_SOLID,
        0.0f
    );
    c->factory->CreateStrokeStyle(&sp, nullptr, 0, &c->round_stroke);
    c->cmds.reserve(512);
    c->stack.reserve(16);
    return static_cast<uint64_t>(reinterpret_cast<uintptr_t>(c));
}

void d2d_destroy(uint64_t handle) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->drop_geometry();
    c->release_target();
    if (c->round_stroke) c->round_stroke->Release();
    if (c->factory) c->factory->Release();
    if (c->dib) {
        SelectObject(c->mem_dc, c->old_bmp);
        DeleteObject(c->dib);
    }
    if (c->mem_dc) DeleteDC(c->mem_dc);
    delete c;
}

int32_t d2d_begin(uint64_t handle, int32_t width, int32_t height) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return 0;
    if (!c->ensure_size(width, height)) return 0;
    if (!c->rt && !c->create_target()) return 0;
    if (!c->bound) {
        RECT rc{0, 0, c->width, c->height};
        if (FAILED(c->rt->BindDC(c->mem_dc, &rc))) return 0;
        c->bound = true;
    }
    c->rt->BeginDraw();
    c->cur_transform = D2D1::Matrix3x2F::Identity();
    c->cur_alpha = 1.0;
    c->rt->SetTransform(c->cur_transform);
    c->rt->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f));
    c->reset_path();
    c->stack.clear();
    c->layer_depth = 0;
    return 1;
}

int32_t d2d_end_present(uint64_t handle, uint64_t hwnd_val, int32_t x, int32_t y, int32_t alpha, int32_t show_window) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    HWND hwnd = reinterpret_cast<HWND>(static_cast<uintptr_t>(hwnd_val));
    if (!c || !hwnd) return 0;
    c->pop_layers_to(0);
    HRESULT hr = c->rt->EndDraw();
    if (hr == D2DERR_RECREATE_TARGET) {
        // Device loss (fallback GPU target only): drop this frame, the next begin rebuilds the target.
        c->release_target();
        return 1;
    }
    if (FAILED(hr)) return 0;

    if (alpha < 0) alpha = 0;
    if (alpha > 255) alpha = 255;
    POINT pt{static_cast<LONG>(x), static_cast<LONG>(y)};
    SIZE sz{static_cast<LONG>(c->width), static_cast<LONG>(c->height)};
    POINT src{0, 0};
    BLENDFUNCTION blend{AC_SRC_OVER, 0, static_cast<BYTE>(alpha), AC_SRC_ALPHA};
    BOOL ok = UpdateLayeredWindow(hwnd, nullptr, &pt, &sz, c->mem_dc, &src, 0, &blend, ULW_ALPHA);
    if (!ok) return 0;
    if (show_window) {
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    }
    return 1;
}

void d2d_save(uint64_t handle) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->stack.push_back({c->cur_transform, c->cur_alpha, c->layer_depth});
}

void d2d_restore(uint64_t handle) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || c->stack.empty()) return;
    SaveState st = c->stack.back();
    c->stack.pop_back();
    c->pop_layers_to(st.clip_depth);
    c->cur_transform = st.transform;
    c->cur_alpha = st.alpha;
    c->rt->SetTransform(c->cur_transform);
}

void d2d_translate(uint64_t handle, double tx, double ty) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->cur_transform = D2D1::Matrix3x2F::Translation(static_cast<float>(tx), static_cast<float>(ty)) * c->cur_transform;
    c->rt->SetTransform(c->cur_transform);
}

void d2d_scale(uint64_t handle, double sx, double sy) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->cur_transform = D2D1::Matrix3x2F::Scale(static_cast<float>(sx), static_cast<float>(sy)) * c->cur_transform;
    c->rt->SetTransform(c->cur_transform);
}

void d2d_rotate(uint64_t handle, double rad) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    float deg = static_cast<float>(rad * (180.0 / kPi));
    c->cur_transform = D2D1::Matrix3x2F::Rotation(deg) * c->cur_transform;
    c->rt->SetTransform(c->cur_transform);
}

void d2d_transform(uint64_t handle, double a, double b, double c_m, double d, double e, double f) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    D2D1_MATRIX_3X2_F m = D2D1::Matrix3x2F(
        static_cast<float>(a), static_cast<float>(b),
        static_cast<float>(c_m), static_cast<float>(d),
        static_cast<float>(e), static_cast<float>(f)
    );
    c->cur_transform = m * c->cur_transform;
    c->rt->SetTransform(c->cur_transform);
}

void d2d_set_alpha(uint64_t handle, double alpha) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    if (alpha < 0.0) alpha = 0.0;
    if (alpha > 1.0) alpha = 1.0;
    c->cur_alpha = alpha;
}

double d2d_get_alpha(uint64_t handle) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    return c ? c->cur_alpha : 1.0;
}

void d2d_path_begin(uint64_t handle) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->reset_path();
}

void d2d_move_to(uint64_t handle, double x, double y) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->add_cmd({CmdOp::MoveTo, (float)x, (float)y, 0, 0, 0, 0});
    c->cur_x = (float)x;
    c->cur_y = (float)y;
    c->has_subpath = true;
}

void d2d_line_to(uint64_t handle, double x, double y) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->add_cmd({CmdOp::LineTo, (float)x, (float)y, 0, 0, 0, 0});
    c->cur_x = (float)x;
    c->cur_y = (float)y;
    c->has_subpath = true;
}

void d2d_quad_to(uint64_t handle, double cpx, double cpy, double x, double y) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->add_cmd({CmdOp::QuadTo, (float)cpx, (float)cpy, (float)x, (float)y, 0, 0});
    c->cur_x = (float)x;
    c->cur_y = (float)y;
    c->has_subpath = true;
}

void d2d_bezier_to(uint64_t handle, double c1x, double c1y, double c2x, double c2y, double x, double y) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->add_cmd({CmdOp::BezierTo, (float)c1x, (float)c1y, (float)c2x, (float)c2y, (float)x, (float)y});
    c->cur_x = (float)x;
    c->cur_y = (float)y;
    c->has_subpath = true;
}

void d2d_arc(uint64_t handle, double cx, double cy, double r, double a0, double a1) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || r <= 0.0) return;
    c->add_arc_cubic(cx, cy, r, r, a0, a1);
}

void d2d_ellipse(uint64_t handle, double cx, double cy, double rx, double ry) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || rx <= 0.0 || ry <= 0.0) return;
    c->has_subpath = false;
    c->add_arc_cubic(cx, cy, rx, ry, 0.0, kTau);
    c->add_cmd({CmdOp::Close, 0, 0, 0, 0, 0, 0});
    c->has_subpath = false;
}

void d2d_close_path(uint64_t handle) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c) return;
    c->add_cmd({CmdOp::Close, 0, 0, 0, 0, 0, 0});
    c->has_subpath = false;
}

// Append one closed polygon given as `x0 y0 x1 y1 ..`.
void d2d_polygon(uint64_t handle, const double* xy, size_t len) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || !xy || len < 6) return;
    c->add_cmd({CmdOp::MoveTo, (float)xy[0], (float)xy[1], 0, 0, 0, 0});
    for (size_t i = 2; i + 1 < len; i += 2) {
        c->cmds.push_back({CmdOp::LineTo, (float)xy[i], (float)xy[i + 1], 0, 0, 0, 0});
    }
    c->cmds.push_back({CmdOp::Close, 0, 0, 0, 0, 0, 0});
    c->has_subpath = false;
}

// Append one closed loop smoothed with quadratics through the edge midpoints of `x0 y0 x1 y1 ..`.
void d2d_smooth_loop(uint64_t handle, const double* xy, size_t len) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    size_t n = len & ~static_cast<size_t>(1);
    if (!c || !xy || n < 4) return;
    c->add_cmd({CmdOp::MoveTo, (float)((xy[n - 2] + xy[0]) * 0.5), (float)((xy[n - 1] + xy[1]) * 0.5), 0, 0, 0, 0});
    for (size_t i = 0; i < n; i += 2) {
        size_t k = i + 2 < n ? i + 2 : 0;
        c->cmds.push_back({
            CmdOp::QuadTo, (float)xy[i], (float)xy[i + 1],
            (float)((xy[i] + xy[k]) * 0.5), (float)((xy[i + 1] + xy[k + 1]) * 0.5), 0, 0
        });
    }
    c->cmds.push_back({CmdOp::Close, 0, 0, 0, 0, 0, 0});
    c->has_subpath = false;
}

void d2d_fill(uint64_t handle, uint32_t rgb, double alpha, int32_t evenodd) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || c->cmds.empty()) return;
    ID2D1PathGeometry* geo = c->geometry(evenodd);
    if (!geo) return;
    c->brush->SetColor(c->make_color(rgb, alpha));
    c->rt->FillGeometry(geo, c->brush);
}

void d2d_stroke(uint64_t handle, uint32_t rgb, double alpha, double width) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || c->cmds.empty() || width <= 0.0) return;
    ID2D1PathGeometry* geo = c->geometry(0);
    if (!geo) return;
    c->brush->SetColor(c->make_color(rgb, alpha));
    c->rt->DrawGeometry(geo, c->brush, static_cast<float>(width), c->round_stroke);
}

void d2d_clip(uint64_t handle, int32_t evenodd) {
    auto* c = reinterpret_cast<D2DCanvas*>(static_cast<uintptr_t>(handle));
    if (!c || c->cmds.empty()) return;
    ID2D1PathGeometry* geo = c->geometry(evenodd);
    if (!geo) return;
    D2D1_LAYER_PARAMETERS lp = D2D1::LayerParameters(
        D2D1::InfiniteRect(),
        geo,
        D2D1_ANTIALIAS_MODE_PER_PRIMITIVE,
        D2D1::IdentityMatrix(),
        1.0f,
        nullptr,
        D2D1_LAYER_OPTIONS_NONE
    );
    // A null layer lets Direct2D (Windows 8+) recycle its own layer resources.
    c->rt->PushLayer(&lp, nullptr);
    c->layer_depth++;
}

} // extern "C"
