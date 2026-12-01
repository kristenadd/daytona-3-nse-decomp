#include "platform/macos/gamecontroller_pad.hpp"

#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include <cmath>
#include <cstdio>
#include <memory>

#include "platform/macos/haptic_motor.hpp"

#include "recomp/overlay.hpp"
#include "runtime/pad_mapping.hpp"

namespace dcusa {
namespace {

class GameControllerPad : public GamepadSource {
public:
    GameControllerPad() {
        // dcrun is not a foreground app: without this, input only reaches the
        // application in front.
        if (@available(macOS 11.3, *)) GCController.shouldMonitorBackgroundEvents = YES;
    }

    // The game's wheel force as rumble (RumbleMix): the large motor (left
    // handle) shakes with the force's changes, the small one (right handle)
    // carries a little of the steady pull. A pad without separate handles gets
    // the stronger of the two on its one locality.
    void force_feedback(float torque) override {
        float low = 0, high = 0;
        mix_.update(torque, low, high);
        if (rumble_gain() <= 0.0f) return;
        if (!motors_ready_) {
            motors_ready_ = true;
            GCController* c = last_;
            if (c == nil) return;
            low_ = std::make_unique<HapticMotor>(c, "LeftHandle", 0.2f);
            high_ = std::make_unique<HapticMotor>(c, "RightHandle", 0.7f);
            if (!low_->usable() || !high_->usable()) {
                low_ = std::make_unique<HapticMotor>(c, "Default", 0.4f);
                high_.reset();
                if (!low_->usable()) low_.reset();
            }
            std::fprintf(stderr, "pad: rumble %s\n", high_ ? "on both handles" : low_ ? "on one motor" : "not available");
        }
        if (high_) {
            low_->set(low);
            high_->set(high);
        } else if (low_) {
            low_->set(std::fmax(low, high));
        }
    }

    GamepadState read() override {
        @autoreleasepool {
            // Connection notices and element updates are delivered on the main
            // queue, which the game's loop never returns to on its own.
            if ([NSThread isMainThread]) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true);
            GCController* chosen = nil;
            for (GCController* c in GCController.controllers)
                if (c.extendedGamepad != nil && (chosen == nil || c == GCController.current)) chosen = c;
            if (chosen != last_) {
                last_ = chosen;
                low_.reset();
                high_.reset();
                motors_ready_ = false;
                if (chosen != nil) {
                    const char* vendor = chosen.vendorName.UTF8String;
                    const char* category = chosen.productCategory.UTF8String;
                    std::fprintf(stderr, "pad: %s (%s)\n", vendor ? vendor : "controller", category ? category : "?");
                }
                else
                    std::fprintf(stderr, "pad: none\n");
            }
            GamepadState state;
            if (GCExtendedGamepad* g = chosen.extendedGamepad) {
                state.connected = true;
                state.left_x = g.leftThumbstick.xAxis.value;
                state.left_trigger = g.leftTrigger.value;
                state.right_trigger = g.rightTrigger.value;
                state.a = g.buttonA.pressed;
                state.b = g.buttonB.pressed;
                state.x = g.buttonX.pressed;
                state.y = g.buttonY.pressed;
                state.left_shoulder = g.leftShoulder.pressed;
                state.right_shoulder = g.rightShoulder.pressed;
                state.start = g.buttonMenu.pressed;
                state.back = g.buttonOptions != nil && g.buttonOptions.pressed;
                state.left_y = -g.leftThumbstick.yAxis.value;  // GameController: up is positive
                state.right_x = g.rightThumbstick.xAxis.value;
                state.right_y = -g.rightThumbstick.yAxis.value;
                state.left_stick = g.leftThumbstickButton != nil && g.leftThumbstickButton.pressed;
                state.right_stick = g.rightThumbstickButton != nil && g.rightThumbstickButton.pressed;
                state.dpad_up = g.dpad.up.pressed;
                state.dpad_down = g.dpad.down.pressed;
                state.dpad_left = g.dpad.left.pressed;
                state.dpad_right = g.dpad.right.pressed;
                if (@available(macOS 11.0, iOS 14.0, *)) {
                    if (GCXboxGamepad* x = [g isKindOfClass:[GCXboxGamepad class]] ? (GCXboxGamepad*)g : nil) {
                        state.paddle[0] = x.paddleButton1 != nil && x.paddleButton1.pressed;
                        state.paddle[1] = x.paddleButton2 != nil && x.paddleButton2.pressed;
                        state.paddle[2] = x.paddleButton3 != nil && x.paddleButton3.pressed;
                        state.paddle[3] = x.paddleButton4 != nil && x.paddleButton4.pressed;
                    }
                    if (GCDualShockGamepad* d = [g isKindOfClass:[GCDualShockGamepad class]] ? (GCDualShockGamepad*)g : nil)
                        state.touchpad = d.touchpadButton.pressed;
                    if (GCDualSenseGamepad* d = [g isKindOfClass:[GCDualSenseGamepad class]] ? (GCDualSenseGamepad*)g : nil)
                        state.touchpad = d.touchpadButton.pressed;
                }
                // The face buttons' names, for the launcher's prompts.
                NSString* category = chosen.productCategory != nil ? chosen.productCategory : @"";
                if ([category containsString:@"DualShock"] || [category containsString:@"DualSense"])
                    state.labels = GamepadState::Labels::PlayStation;
                else if ([category containsString:@"Switch"] || [category containsString:@"Joy-Con"] ||
                         [category containsString:@"Nintendo"])
                    state.labels = GamepadState::Labels::Nintendo;
                // R3 (right stick press): the frame-rate overlay on or off.
                const bool r3 = g.rightThumbstickButton != nil && g.rightThumbstickButton.pressed;
                if (r3 && !r3_) toggle_fps_overlay();
                r3_ = r3;
            }
            return state;
        }
    }

private:
    GCController* __strong last_ = nil;
    bool r3_ = false;
    RumbleMix mix_;
    std::unique_ptr<HapticMotor> low_, high_;
    bool motors_ready_ = false;
};

}  // namespace

std::unique_ptr<PadSource> make_gamecontroller_pad() { return std::make_unique<GameControllerPad>(); }

}  // namespace dcusa
