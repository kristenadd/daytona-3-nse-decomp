// iPhone / iPad touch controls (touch_controls.hpp).
//
// Positions are in "screen heights": y runs 0..1 down the view and x 0..aspect,
// so the controls keep their size and shape on every screen. The art is drawn
// here from distance functions into images at the size it is shown (no image
// files), as in the OutRun 2 port.
#include "platform/ios/touch_controls.hpp"

#import <QuartzCore/QuartzCore.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <initializer_list>
#include <vector>

#include "platform/macos/haptic_motor.hpp"
#include "recomp/d3d11.hpp"
#include "recomp/overlay.hpp"
#include "runtime/pad_mapping.hpp"

namespace dcusa::touch {
namespace {

enum Id : int { SteerL, SteerR, Gas, Brake, View, ShiftDown, ShiftUp, Start, IdCount };

// Tuning, in screen heights.
constexpr float kAlphaIdle = 0.9f, kAlphaRacing = 0.35f;
constexpr float kFadeSeconds = 0.5f;

// Shared between the view (main thread) and the pad (game thread).
std::atomic<std::uint32_t> g_pressed{0};      // bit per Id
std::atomic<float> g_steer{0.0f};             // position steering, -1 .. +1

// DCUSA_TOUCH_STEER=full: the old steering (an arrow is full lock, eased in).
bool steer_by_position() {
    static const bool on = [] {
        const char* v = std::getenv("DCUSA_TOUCH_STEER");
        return !(v != nullptr && std::strcmp(v, "full") == 0);
    }();
    return on;
}
std::atomic<bool> g_controller{false};        // the game's controller is connected

bool trace() {
    static const bool on = std::getenv("DCUSA_TOUCH_TRACE") != nullptr;
    return on;
}

}  // namespace

Mode mode() {
    static const Mode m = [] {
        if (const char* v = std::getenv("DCUSA_TOUCH"); v != nullptr && *v != 0)
            return *v == '0' ? Mode::Off : *v == '2' ? Mode::Always : Mode::Auto;
        NSString* s = [NSUserDefaults.standardUserDefaults stringForKey:@"touch_controls"];
        if ([s isEqualToString:@"off"]) return Mode::Off;
        if ([s isEqualToString:@"always"]) return Mode::Always;
        return Mode::Auto;
    }();
    return m;
}

namespace {

bool active() {
#if TARGET_OS_VISION
    return false;
#else
    const Mode m = mode();
    return m == Mode::Always || (m == Mode::Auto && !g_controller.load(std::memory_order_relaxed));
#endif
}

// ---- the pad ----

class TouchPad : public PadSource {
public:
    TouchPad(std::unique_ptr<PadSource> controller, int default_view)
        : controller_(std::move(controller)), view_(std::clamp(default_view, 1, 4)) {
        // DCUSA_TOUCH_STEER_MS: time from centre to full lock (0: at once).
        steer_ms_ = steer_by_position() ? 0 : 100;
        if (const char* v = std::getenv("DCUSA_TOUCH_STEER_MS")) steer_ms_ = std::max(0, std::atoi(v));
    }

    PadSnapshot sample() override {
        PadSnapshot p = controller_ != nullptr ? controller_->sample() : PadSnapshot{};
        if (p.connected != g_controller.load(std::memory_order_relaxed)) {
            g_controller.store(p.connected, std::memory_order_relaxed);
            // The frame rate goes off with the controller: touch cannot turn it off.
            if (!p.connected) hide_fps_overlay();
            if (trace()) std::fprintf(stderr, "touch: controller %s\n", p.connected ? "connected" : "gone");
        }
        if (!active()) {
            steer_ = 0;
            return p;
        }
        const std::uint32_t b = g_pressed.load(std::memory_order_relaxed);
        const auto on = [b](Id id) { return (b >> id) & 1u; };
        // Steering: by the finger's distance from the middle of the arrows
        // (the view sets g_steer), or with DCUSA_TOUCH_STEER=full full lock
        // while an arrow is held. DCUSA_TOUCH_STEER_MS limits how fast it may
        // move (back to centre twice as fast): 0 (the default by position) is
        // at once, 100 the default for full.
        const float target = steer_by_position() ? g_steer.load(std::memory_order_relaxed)
                             : on(SteerL) && !on(SteerR) ? -1.0f
                             : on(SteerR) && !on(SteerL) ? 1.0f
                                                         : 0.0f;
        const float step = steer_ms_ == 0 ? 2.0f : (1000.0f / 60.0f) / static_cast<float>(steer_ms_);
        const bool back = target == 0.0f || target * steer_ < 0.0f;
        const float s = back ? 2.0f * step : step;
        steer_ = steer_ < target ? std::min(target, steer_ + s) : std::max(target, steer_ - s);
        if (steer_ != 0.0f) p.steering = steer_;
        if (on(Gas)) p.accelerator = 1.0f;
        if (on(Brake)) p.brake = 1.0f;
        if (on(ShiftUp)) p.buttons |= PadSnapshot::ShiftUp;
        if (on(ShiftDown)) p.buttons |= PadSnapshot::ShiftDown;
        if (on(Start)) p.buttons |= PadSnapshot::Start;
        // One view button: views 1, 2, 3, 4 in turn, each held as long as the finger.
        const bool view = on(View);
        if (view && !view_held_) {
            view_ = view_ % 4 + 1;
            if (trace()) std::fprintf(stderr, "touch: view %d\n", view_);
        }
        view_held_ = view;
        if (view) p.buttons |= PadSnapshot::View1 << (view_ - 1);
        p.connected = true;
        return p;
    }

    // The game's wheel force: on the controller when there is one, else (touch
    // play) on the phone's Taptic Engine, the shake and a little of the pull.
    void force_feedback(float torque) override {
        if (controller_ != nullptr) controller_->force_feedback(torque);
        float low = 0, high = 0;
        mix_.update(torque, low, high);
        if (!active() || g_controller.load(std::memory_order_relaxed) || rumble_gain() <= 0.0f) {
            if (phone_) phone_->set(0);
            return;
        }
        if (!phone_ && !phone_tried_) {
            phone_tried_ = true;
            if (device_has_haptics()) phone_ = std::make_unique<HapticMotor>(nullptr, "Default", 0.5f);
            if (trace()) std::fprintf(stderr, "touch: phone haptics %s\n", phone_ ? "on" : "not available");
        }
        if (phone_) phone_->set(std::max(low, high * 0.5f));
    }

private:
    std::unique_ptr<PadSource> controller_;
    int view_;
    bool view_held_ = false;
    float steer_ = 0;
    int steer_ms_ = 100;
    RumbleMix mix_;
    std::unique_ptr<HapticMotor> phone_;
    bool phone_tried_ = false;
};

// ---- art ----

float clamp01(float v) { return std::clamp(v, 0.f, 1.f); }
float seg(float px, float py, float ax, float ay, float bx, float by) {
    const float pax = px - ax, pay = py - ay, bax = bx - ax, bay = by - ay;
    const float h = clamp01((pax * bax + pay * bay) / (bax * bax + bay * bay));
    return std::hypot(pax - bax * h, pay - bay * h);
}
float circle(float px, float py, float cx, float cy, float r) { return std::hypot(px - cx, py - cy) - r; }
float box(float px, float py, float cx, float cy, float hx, float hy, float rad) {
    const float qx = std::fabs(px - cx) - hx + rad, qy = std::fabs(py - cy) - hy + rad;
    return std::hypot(std::max(qx, 0.f), std::max(qy, 0.f)) + std::min(std::max(qx, qy), 0.f) - rad;
}
struct P {
    float x, y;
};
float poly(float px, float py, std::initializer_list<P> pts) {
    const std::vector<P> v(pts);
    const std::size_t n = v.size();
    float d = (px - v[0].x) * (px - v[0].x) + (py - v[0].y) * (py - v[0].y), sign = 1;
    for (std::size_t i = 0, j = n - 1; i < n; j = i, ++i) {
        const float ex = v[j].x - v[i].x, ey = v[j].y - v[i].y, wx = px - v[i].x, wy = py - v[i].y;
        const float h = clamp01((wx * ex + wy * ey) / (ex * ex + ey * ey));
        const float bx = wx - ex * h, by = wy - ey * h;
        d = std::min(d, bx * bx + by * by);
        const bool c1 = py >= v[i].y, c2 = py < v[j].y, c3 = ex * wy > ey * wx;
        if ((c1 && c2 && c3) || (!c1 && !c2 && !c3)) sign = -sign;
    }
    return sign * std::sqrt(d);
}
using Sdf = std::function<float(float, float)>;

// White glyph with a dark edge, over an optional dark fill: readable on the
// sky and on the road. Coordinates: y -1..1 over the height, x scaled alike.
CGImageRef render(int tw, int th, const Sdf& fill, const Sdf& glyph) {
    tw = std::max(tw, 8);
    th = std::max(th, 8);
    std::vector<std::uint8_t> px(static_cast<std::size_t>(tw) * static_cast<std::size_t>(th) * 4);
    const float a = static_cast<float>(tw) / static_cast<float>(th), pixel = 2.f / static_cast<float>(th);
    const auto cov = [&](float d) { return clamp01(0.5f - d / pixel); };
    for (int y = 0; y < th; ++y)
        for (int x = 0; x < tw; ++x) {
            const float fx = ((static_cast<float>(x) + 0.5f) / static_cast<float>(tw) * 2.f - 1.f) * a;
            const float fy = (static_cast<float>(y) + 0.5f) / static_cast<float>(th) * 2.f - 1.f;
            const float g = glyph(fx, fy);
            const float cg = cov(g), cs = cov(g - 0.07f) * 0.55f, cf = fill ? cov(fill(fx, fy)) * 0.38f : 0.f;
            const float dark = cs + cf * (1.f - cs);
            const float alpha = cg + dark * (1.f - cg);
            // Premultiplied: the white part is cg of the coverage.
            auto* o = &px[(static_cast<std::size_t>(y) * static_cast<std::size_t>(tw) + static_cast<std::size_t>(x)) * 4];
            o[0] = o[1] = o[2] = static_cast<std::uint8_t>(cg * 255.f + 0.5f);
            o[3] = static_cast<std::uint8_t>(alpha * 255.f + 0.5f);
        }
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px.data(), static_cast<std::size_t>(tw), static_cast<std::size_t>(th), 8,
                                             static_cast<std::size_t>(tw) * 4, space,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGImageRef image = ctx != nullptr ? CGBitmapContextCreateImage(ctx) : nullptr;
    if (ctx != nullptr) CGContextRelease(ctx);
    CGColorSpaceRelease(space);
    return image;
}

Sdf ring_with(Sdf symbol) {
    return [symbol](float x, float y) { return std::min(std::fabs(circle(x, y, 0, 0, 0.86f)) - 0.04f, symbol(x, y)); };
}
const Sdf kDisc = [](float x, float y) { return circle(x, y, 0, 0, 0.92f); };

CGImageRef make_art(Id id, int tw, int th) {
    const auto chevron = [](float dir) {
        return [dir](float x, float y) {
            x *= dir;
            return std::min(seg(x, y, 0.32f, -0.72f, -0.30f, 0.f), seg(x, y, -0.30f, 0.f, 0.32f, 0.72f)) - 0.15f;
        };
    };
    switch (id) {
        case SteerL: return render(tw, th, nullptr, chevron(1.f));
        case SteerR: return render(tw, th, nullptr, chevron(-1.f));
        case Gas:
            return render(tw, th, [](float x, float y) { return box(x, y, 0, 0, 0.30f, 0.92f, 0.14f); },
                          [](float x, float y) {
                              float d = std::fabs(box(x, y, 0, 0, 0.27f, 0.88f, 0.12f)) - 0.035f;
                              for (int i = 0; i < 7; ++i) {
                                  const float sy = -0.66f + 0.22f * static_cast<float>(i);
                                  d = std::min(d, seg(x, y, -0.14f, sy, 0.14f, sy) - 0.05f);
                              }
                              return d;
                          });
        case Brake:
            return render(tw, th, [](float x, float y) { return box(x, y, 0, 0, 0.90f, 0.90f, 0.18f); },
                          [](float x, float y) {
                              float d = std::fabs(box(x, y, 0, 0, 0.86f, 0.86f, 0.16f)) - 0.04f;
                              for (int i = 0; i < 4; ++i) {
                                  const float sy = -0.48f + 0.32f * static_cast<float>(i);
                                  d = std::min(d, seg(x, y, -0.55f, sy, 0.55f, sy) - 0.07f);
                              }
                              return d;
                          });
        case View:
            return render(tw, th, kDisc, ring_with([](float x, float y) {
                              return std::min(box(x, y, -0.17f, 0.f, 0.30f, 0.24f, 0.06f),
                                              poly(x, y, {{0.08f, 0.f}, {0.45f, -0.24f}, {0.45f, 0.24f}}));
                          }));
        case ShiftUp:
            return render(tw, th, kDisc, ring_with([](float x, float y) {
                              return poly(x, y, {{0.f, -0.40f}, {0.40f, 0.28f}, {-0.40f, 0.28f}});
                          }));
        case ShiftDown:
            return render(tw, th, kDisc, ring_with([](float x, float y) {
                              return poly(x, y, {{-0.40f, -0.28f}, {0.40f, -0.28f}, {0.f, 0.40f}});
                          }));
        case Start:  // a flag on its pole: the start line
            return render(tw, th, kDisc, ring_with([](float x, float y) {
                              const float pole = box(x, y, -0.30f, 0.04f, 0.045f, 0.46f, 0.02f);
                              const float flag = std::fabs(box(x, y, 0.04f, -0.18f, 0.30f, 0.20f, 0.03f)) - 0.045f;
                              // Its chequers: two filled squares.
                              const float c1 = box(x, y, -0.11f, -0.28f, 0.075f, 0.075f, 0.f);
                              const float c2 = box(x, y, 0.19f, -0.28f, 0.075f, 0.075f, 0.f);
                              const float c3 = box(x, y, 0.04f, -0.08f, 0.075f, 0.075f, 0.f);
                              return std::min({pole, flag, c1, c2, c3});
                          }));
        default: return nullptr;
    }
}

struct Widget {
    float cx = 0, cy = 0, w = 0, h = 0;
};

enum class Target { None, Steer, Pedals, Button };
struct Finger {
    const void* touch = nullptr;
    float x = 0, y = 0;
    Target target = Target::None;
    int button = -1;
};

}  // namespace
}  // namespace dcusa::touch

using namespace dcusa::touch;

@implementation DCTouchControlsView {
    std::array<Widget, IdCount> _w;
    std::array<CALayer*, IdCount> _layers;
    float _aspect, _steer_split, _steer_right, _pedal_split, _pedal_left, _zone_top;
    int _art_height;  // pixels the art was drawn for
    std::vector<Finger> _fingers;
    CADisplayLink* _link;
    float _base;      // the controls' opacity (fades with the race clock)
    BOOL _shown;
    // A tap felt as each control is pressed (not on iPad, which has no Taptic Engine).
#if !TARGET_OS_VISION
    UIImpactFeedbackGenerator* _light;
    UIImpactFeedbackGenerator* _medium;
#endif
    std::uint32_t _felt;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.multipleTouchEnabled = YES;
        self.opaque = NO;
        self.backgroundColor = UIColor.clearColor;
        for (int i = 0; i < IdCount; ++i) {
            _layers[i] = [CALayer layer];
            _layers[i].contentsGravity = kCAGravityResize;
            [self.layer addSublayer:_layers[i]];
        }
        _base = kAlphaIdle;
        self.hidden = YES;
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
        _link.preferredFrameRateRange = CAFrameRateRangeMake(30, 60, 60);
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)removeFromSuperview {
    [_link invalidate];
    _link = nil;
    [super removeFromSuperview];
}

// The widgets for the view's size and safe area (outrun2's race layout).
- (void)layoutSubviews {
    [super layoutSubviews];
    const CGSize size = self.bounds.size;
    if (size.width < 1 || size.height < 1) return;
    const float H = static_cast<float>(size.height);
    const float A = static_cast<float>(size.width) / H;
    _aspect = A;
    const UIEdgeInsets e = self.safeAreaInsets;
    const float left = static_cast<float>(e.left) / H + 0.03f, right = A - static_cast<float>(e.right) / H - 0.03f;
    const float top = static_cast<float>(e.top) / H + 0.03f, bottom = 1.f - static_cast<float>(e.bottom) / H - 0.02f;
    const auto put = [&](Id id, float cx, float cy, float w, float h) { _w[id] = {cx, cy, w, h}; };
    put(SteerL, left + 0.13f, 0.64f, 0.17f, 0.25f);
    put(SteerR, left + 0.40f, 0.64f, 0.17f, 0.25f);
    put(View, left + 0.07f, bottom - 0.07f, 0.11f, 0.11f);
    put(Gas, right - 0.08f, bottom - 0.05f - 0.19f, 0.14f, 0.38f);
    put(Brake, right - 0.30f, bottom - 0.05f - 0.11f, 0.22f, 0.22f);
    put(ShiftDown, right - 0.30f - 0.065f, bottom - 0.27f - 0.09f, 0.11f, 0.11f);
    put(ShiftUp, right - 0.30f + 0.065f, bottom - 0.27f - 0.09f, 0.11f, 0.11f);
    put(Start, right - 0.06f, top + 0.06f, 0.10f, 0.10f);
    _steer_split = (_w[SteerL].cx + _w[SteerR].cx) * 0.5f;
    _steer_right = left + 0.62f;
    _pedal_split = right - 0.17f;
    _pedal_left = right - 0.30f - 0.17f;
    _zone_top = 0.30f;
    const CGFloat scale = self.traitCollection.displayScale > 0 ? self.traitCollection.displayScale : 2.0;
    const int art_height = static_cast<int>(std::lround(H * scale));
    if (art_height != _art_height) {
        _art_height = art_height;
        for (int i = 0; i < IdCount; ++i) {
            const Widget& w = _w[i];
            CGImageRef img = make_art(static_cast<Id>(i), static_cast<int>(std::lround(w.w * H * scale)),
                                      static_cast<int>(std::lround(w.h * H * scale)));
            _layers[i].contents = (__bridge id)img;
            _layers[i].contentsScale = scale;
            if (img != nullptr) CGImageRelease(img);
        }
    }
    [self refresh];
}

// Each layer's place, size (smaller while pressed) and opacity.
- (void)refresh {
    const float H = static_cast<float>(self.bounds.size.height);
    const std::uint32_t pressed = g_pressed.load(std::memory_order_relaxed);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (int i = 0; i < IdCount; ++i) {
        const Widget& w = _w[i];
        const bool down = (pressed >> i) & 1u;
        _layers[i].bounds = CGRectMake(0, 0, w.w * H, w.h * H);
        _layers[i].position = CGPointMake(w.cx * H, w.cy * H);
        _layers[i].transform = down ? CATransform3DMakeScale(0.92, 0.92, 1) : CATransform3DIdentity;
        _layers[i].opacity = down ? std::max(0.9f, _base) : _base;
    }
    [CATransaction commit];
}

- (void)tick:(CADisplayLink*)link {
    const dcusa::recomp::GameStatus status = dcusa::recomp::game_status();
    const BOOL show = active() && status.playing;
    if (show != _shown) {
        _shown = show;
        self.hidden = !show;
        if (!show) {
            _fingers.clear();
            g_pressed.store(0, std::memory_order_relaxed);
        }
#if !TARGET_OS_VISION
        if (show && dcusa::rumble_gain() > 0.0f && _light == nil) {
            _light = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            _medium = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [_light prepare];
            [_medium prepare];
        }
#endif
        if (trace()) std::fprintf(stderr, "touch: controls %s\n", show ? "shown" : "hidden");
    }
    if (!show) return;
    // Opaque until the race clock runs, then translucent; back when it stops.
    const float target = status.racing ? kAlphaRacing : kAlphaIdle;
    const float step = static_cast<float>(link.targetTimestamp - link.timestamp) / kFadeSeconds * (kAlphaIdle - kAlphaRacing);
    _base = _base < target ? std::min(target, _base + step) : std::max(target, _base - step);
    [self refresh];
}

- (int)buttonAt:(float)x y:(float)y {
    for (int id : {View, ShiftDown, ShiftUp, Start}) {
        const Widget& w = _w[id];
        if (std::hypot(x - w.cx, y - w.cy) <= w.w * 0.62f) return id;
    }
    return -1;
}

- (void)place:(Finger&)f touch:(UITouch*)t {
    const CGPoint p = [t locationInView:self];
    const float H = static_cast<float>(self.bounds.size.height);
    f.x = static_cast<float>(p.x) / H;
    f.y = static_cast<float>(p.y) / H;
}

// The pressed set from the fingers down.
- (void)update {
    std::uint32_t bits = 0;
    // Steering by position: the latest finger on the steering, by its distance
    // from the middle of the arrows. A small dead zone in the middle; full lock
    // halfway across the outer half of an arrow; a gentle curve between, so
    // small corrections are fine and far out is a hard turn at once.
    float steer = 0.0f;
    for (const Finger& f : _fingers)
        if (f.target == Target::Steer) {
            constexpr float kDead = 0.012f;
            const float full = (_w[SteerR].cx - _steer_split) + _w[SteerR].w * 0.25f;
            const float d = f.x - _steer_split;
            const float t = std::clamp((std::fabs(d) - kDead) / (full - kDead), 0.0f, 1.0f);
            steer = std::copysign(std::pow(t, 1.5f), d);
        }
    if (trace() && std::fabs(steer - g_steer.load(std::memory_order_relaxed)) >= 0.05f)
        std::fprintf(stderr, "touch: steer %.2f\n", steer);
    g_steer.store(steer, std::memory_order_relaxed);
    for (const Finger& f : _fingers) switch (f.target) {
            case Target::Steer:
                if (!steer_by_position() || steer != 0.0f) bits |= 1u << (f.x < _steer_split ? SteerL : SteerR);
                break;
            case Target::Pedals: bits |= 1u << (f.x >= _pedal_split ? Gas : Brake); break;
            case Target::Button: bits |= 1u << f.button; break;
            default: break;
        }
    if (trace() && bits != g_pressed.load(std::memory_order_relaxed)) std::fprintf(stderr, "touch: pressed %02x\n", bits);
    g_pressed.store(bits, std::memory_order_relaxed);
    // A light tap for the steering and pedals, a firmer one for the buttons.
    const std::uint32_t fresh = bits & ~_felt;
    _felt = bits;
#if !TARGET_OS_VISION
    if (fresh != 0 && _light != nil) {
        constexpr std::uint32_t kButtons = (1u << View) | (1u << ShiftDown) | (1u << ShiftUp) | (1u << Start);
        UIImpactFeedbackGenerator* g = (fresh & kButtons) != 0 ? _medium : _light;
        [g impactOccurred];
        [g prepare];
    }
#endif
    [self refresh];
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches) {
        Finger f;
        f.touch = (__bridge const void*)t;
        [self place:f touch:t];
        if (const int b = [self buttonAt:f.x y:f.y]; b >= 0) {
            f.target = Target::Button;
            f.button = b;
        } else if (f.y >= _zone_top && f.x <= _steer_right) {
            f.target = Target::Steer;
        } else if (f.y >= _zone_top && f.x >= _pedal_left) {
            f.target = Target::Pedals;
        }
        _fingers.push_back(f);
    }
    [self update];
}

- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    for (UITouch* t in touches)
        for (Finger& f : _fingers)
            if (f.touch == (__bridge const void*)t) [self place:f touch:t];
    [self update];
}

- (void)lift:(NSSet<UITouch*>*)touches {
    for (UITouch* t in touches)
        std::erase_if(_fingers, [t](const Finger& f) { return f.touch == (__bridge const void*)t; });
    [self update];
}

- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self lift:touches];
}

- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self lift:touches];
}

@end

namespace dcusa::touch {

std::unique_ptr<PadSource> make_touch_pad(std::unique_ptr<PadSource> controller, int default_view) {
    return std::make_unique<TouchPad>(std::move(controller), default_view);
}

}  // namespace dcusa::touch
