// The default gamepad layout and the pad script.
#include <cmath>
#include <string>

#include "check.hpp"
#include "runtime/pad_mapping.hpp"
#include "runtime/pad_script.hpp"

using namespace dcusa;

namespace {

bool near(float a, float b) { return std::fabs(a - b) < 1e-5f; }

void layout() {
    GamepadState g;
    CHECK(!map_gamepad(g).connected);
    g.connected = true;
    // Each control alone, so a swapped pair shows up.
    const struct {
        bool GamepadState::*field;
        std::uint32_t expect;
    } buttons[] = {
        {&GamepadState::back, PadSnapshot::Coin},
        {&GamepadState::start, PadSnapshot::Start},
        {&GamepadState::right_shoulder, PadSnapshot::ShiftUp},
        {&GamepadState::left_shoulder, PadSnapshot::ShiftDown},
        {&GamepadState::y, PadSnapshot::View1},
        {&GamepadState::x, PadSnapshot::View2},
        {&GamepadState::b, PadSnapshot::View3},
        {&GamepadState::a, PadSnapshot::View4},
    };
    for (const auto& b : buttons) {
        GamepadState one = g;
        one.*(b.field) = true;
        const PadSnapshot s = map_gamepad(one);
        CHECK(s.connected);
        CHECK(s.buttons == b.expect);
    }
    // Gears 1-4 stay unassigned: nothing on the pad sets them.
    GamepadState all = g;
    all.a = all.b = all.x = all.y = all.left_shoulder = all.right_shoulder = all.back = all.start = true;
    CHECK((map_gamepad(all).buttons &
           (PadSnapshot::Gear1 | PadSnapshot::Gear2 | PadSnapshot::Gear3 | PadSnapshot::Gear4)) == 0);

    // Triggers are analog, gas on the right, brake on the left.
    GamepadState t = g;
    t.right_trigger = 0.37f;
    t.left_trigger = 0.81f;
    CHECK(near(map_gamepad(t).accelerator, 0.37f));
    CHECK(near(map_gamepad(t).brake, 0.81f));
    CHECK(map_gamepad(t).buttons == 0);

    // Steering: centre in the dead zone, proportional outside it, full lock at full travel.
    GamepadState st = g;
    st.left_x = 0.05f;
    CHECK(near(map_gamepad(st).steering, 0.0f));
    st.left_x = -kStickDeadZone;
    CHECK(near(map_gamepad(st).steering, 0.0f));
    st.left_x = 1.0f;
    CHECK(near(map_gamepad(st).steering, 1.0f));
    st.left_x = -1.0f;
    CHECK(near(map_gamepad(st).steering, -1.0f));
    st.left_x = 0.545f;
    CHECK(near(map_gamepad(st).steering, 0.5f));
    st.left_x = -0.545f;
    CHECK(near(map_gamepad(st).steering, -0.5f));
    CHECK(near(apply_dead_zone(NAN, kStickDeadZone), 0.0f));
    CHECK(near(apply_dead_zone(3.0f, kStickDeadZone), 1.0f));
}

// The Xbox 360 edition's stick steering: squared, eased in, faster back.
void steering_filter() {
    const auto settle = [](SteeringFilter& f, float stick, float gas, int ticks) {
        float v = 0.0f;
        for (int i = 0; i < ticks; ++i) v = f.update(stick, gas, 0.0f);
        return v;
    };
    // Settles on the curve: half stick is a quarter turn at full throttle.
    SteeringFilter f;
    CHECK(std::fabs(settle(f, 0.5f, 1.0f, 120) - 0.25f) < 1e-4f);
    CHECK(std::fabs(settle(f, -1.0f, 1.0f, 120) + 1.0f) < 1e-4f);
    // Off throttle the power is 1.9.
    SteeringFilter g;
    CHECK(std::fabs(settle(g, 0.5f, 0.0f, 120) - std::pow(0.5f, 1.9f)) < 1e-4f);
    // Full lock from centre at full throttle: outward at most 15/255 a tick.
    SteeringFilter h;
    float prev = 0.0f;
    for (int i = 0; i < 10; ++i) {
        const float v = h.update(1.0f, 1.0f, 0.0f);
        CHECK(v - prev <= 15.0f / 255.0f + 1e-6f);
        prev = v;
    }
    CHECK(prev < 0.6f);
    // Off throttle it turns in faster: (15 + 49) / 255 a tick.
    SteeringFilter q;
    CHECK(std::fabs(q.update(1.0f, 0.0f, 0.0f) - 64.0f / 255.0f) < 1e-5f);
    // Letting go returns at most 28/255 a tick and ends exactly centred.
    settle(h, 1.0f, 1.0f, 120);
    CHECK(std::fabs(h.update(0.0f, 1.0f, 0.0f) - (1.0f - 28.0f / 255.0f)) < 1e-5f);
    CHECK(settle(h, 0.0f, 1.0f, 120) == 0.0f);
    // A small move eases in by halves (under 0.125 no rate cap).
    SteeringFilter s;
    CHECK(std::fabs(s.update(0.3f, 1.0f, 0.0f) - 0.045f) < 1e-5f);
    // NaN reads as centre.
    SteeringFilter n;
    CHECK(n.update(NAN, 0.0f, 0.0f) == 0.0f);
}

void script() {
    ScriptPad pad;
    std::string why;
    CHECK(pad.parse("# attract, then a race\n"
                    "10 coin\n"
                    "20-22 start   # three frames\n"
                    "30-40 accel=0.75\n"
                    "35 steer=-0.5\n"
                    "50 shiftup\n",
                    &why));
    CHECK(pad.at(9).buttons == 0);
    CHECK(pad.at(10).buttons == PadSnapshot::Coin);
    CHECK(pad.at(21).buttons == PadSnapshot::Start);
    CHECK(pad.at(23).buttons == 0);
    CHECK(near(pad.at(30).accelerator, 0.75f));
    CHECK(near(pad.at(41).accelerator, 0.0f));
    CHECK(near(pad.at(35).steering, -0.5f));
    CHECK(pad.at(50).buttons == PadSnapshot::ShiftUp);
    CHECK(pad.at(1).connected);
    // sample() advances one frame per call, starting at 1.
    for (int i = 1; i < 10; ++i) CHECK(pad.sample().buttons == 0);
    CHECK(pad.sample().buttons == PadSnapshot::Coin);

    ScriptPad bad;
    CHECK(!bad.parse("5 jump\n", &why));
    CHECK(why.find("line 1") != std::string::npos);
    CHECK(!bad.parse("5 accel\n", &why));
    CHECK(!bad.parse("5 accel=1.5\n", &why));
    CHECK(!bad.parse("9-3 start\n", &why));
    CHECK(!bad.parse("0 start\n", &why));
    CHECK(!bad.parse("5 start=1\n", &why));
}

// The rumble mix, on force patterns recorded from a Daytona race (in 15ths).
void rumble() {
    const auto run = [](const int* pattern, int n, int ticks, float* peak_low, float* last_high, float* max_jump) {
        RumbleMix m;
        float prev = 0, low = 0, high = 0;
        *peak_low = 0;
        *max_jump = 0;
        for (int t = 0; t < ticks; ++t) {
            m.update(static_cast<float>(pattern[t % n]) / 15.0f, low, high);
            *peak_low = std::fmax(*peak_low, low);
            *max_jump = std::fmax(*max_jump, std::fabs(low - prev));
            prev = low;
        }
        *last_high = high;
    };
    float peak = 0, high = 0, jump = 0;
    // Cornering: small forces with a flicker and the odd flip: no rumble.
    const int corner[] = {2, 4, 4, 2, 4, 4, -3, -3, -3, 3, 3, 3, 3, 3, 3};
    run(corner, 15, 300, &peak, &high, &jump);
    CHECK(peak < 0.15f);
    CHECK(high < 0.05f);
    // Grass: swings of about 11 both ways: strong, and it builds up, not at once.
    const int grass[] = {9, 11, 11, 9, 11, 11, -11, -11, -9, -11, -11, -9};
    run(grass, 12, 300, &peak, &high, &jump);
    CHECK(peak > 0.8f);
    CHECK(jump < 0.35f);
    // Scraping: swings of 7: medium.
    const int scrape[] = {7, 7, 5, 7, 7, -5, -7, -7, -5, -7, -7, 5};
    run(scrape, 12, 300, &peak, &high, &jump);
    CHECK(peak > 0.3f && peak < 0.7f);
    // Leaning on a wall: a hold near 14: no shake, a soft hum on the small motor.
    const int wall[] = {-14, -14, -12};
    run(wall, 3, 300, &peak, &high, &jump);
    CHECK(peak < 0.05f);
    CHECK(high > 0.2f && high < 0.4f);
    // Grass, then nothing: it fades out over a few hundred ms, not at once.
    RumbleMix m;
    float low = 0, h = 0;
    for (int t = 0; t < 120; ++t) m.update(static_cast<float>(grass[t % 12]) / 15.0f, low, h);
    const float on = low;
    for (int t = 0; t < 6; ++t) m.update(0, low, h);
    CHECK(low > on * 0.5f);  // still there 100 ms later
    for (int t = 0; t < 60; ++t) m.update(0, low, h);
    CHECK(low < 0.05f);  // gone after a second
}

}  // namespace

int main() {
    layout();
    steering_filter();
    script();
    rumble();
    return check_result();
}
