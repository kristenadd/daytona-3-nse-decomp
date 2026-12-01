#include "platform/macos/haptic_motor.hpp"

#import <CoreHaptics/CoreHaptics.h>
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace dcusa {

namespace {

GCHapticsLocality locality_named(const char* name) API_AVAILABLE(macos(11.0), ios(14.0)) {
    if (std::strcmp(name, "LeftHandle") == 0) return GCHapticsLocalityLeftHandle;
    if (std::strcmp(name, "RightHandle") == 0) return GCHapticsLocalityRightHandle;
    if (std::strcmp(name, "Handles") == 0) return GCHapticsLocalityHandles;
    if (std::strcmp(name, "All") == 0) return GCHapticsLocalityAll;
    return GCHapticsLocalityDefault;
}

}  // namespace

struct HapticMotor::Impl {
    GCController* __weak controller = nil;
    bool on_controller = false;
    const char* locality = "Default";
    float sharpness = 0.5f;
    CHHapticEngine* engine = nil;
    id<CHHapticAdvancedPatternPlayer> player = nil;
    bool playing = false;
    float sent = -1.0f;
    std::chrono::steady_clock::time_point next_try{};

    void drop() {
        player = nil;
        if (engine != nil) [engine stopWithCompletionHandler:nil];
        engine = nil;
        playing = false;
        sent = -1.0f;
    }

    bool make() API_AVAILABLE(macos(11.0), ios(14.0)) {
        const auto now = std::chrono::steady_clock::now();
        if (now < next_try) return false;
        next_try = now + std::chrono::seconds(1);
        NSError* error = nil;
        if (on_controller) {
            GCController* c = controller;
            if (c == nil || c.haptics == nil) return false;
            GCHapticsLocality where = locality_named(locality);
            if (![c.haptics.supportedLocalities containsObject:where]) return false;
            engine = [c.haptics createEngineWithLocality:where];
        } else {
            if (!CHHapticEngine.capabilitiesForHardware.supportsHaptics) return false;
            engine = [[CHHapticEngine alloc] initAndReturnError:&error];
        }
        if (engine == nil) return false;
        engine.playsHapticsOnly = YES;
        engine.autoShutdownEnabled = NO;
        if (![engine startAndReturnError:&error]) {
            engine = nil;
            return false;
        }
        // A continuous event as long as the loop; its intensity is scaled by the
        // dynamic intensity control each tick.
        CHHapticEvent* event = [[CHHapticEvent alloc]
            initWithEventType:CHHapticEventTypeHapticContinuous
                   parameters:@[
                       [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:1.0f],
                       [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                                     value:sharpness],
                   ]
                 relativeTime:0
                     duration:1.0];
        CHHapticPattern* pattern = [[CHHapticPattern alloc] initWithEvents:@[event] parameters:@[] error:&error];
        if (pattern == nil) {
            drop();
            return false;
        }
        player = [engine createAdvancedPlayerWithPattern:pattern error:&error];
        if (player == nil) {
            drop();
            return false;
        }
        player.loopEnabled = YES;
        player.loopEnd = 1.0;
        return true;
    }

    void set(float level) API_AVAILABLE(macos(11.0), ios(14.0)) {
        level = std::fmin(std::fmax(level, 0.0f), 1.0f);
        if (level < 0.02f) {
            if (playing && player != nil) [player stopAtTime:CHHapticTimeImmediate error:nil];
            playing = false;
            sent = -1.0f;
            return;
        }
        if (player == nil && !make()) return;
        NSError* error = nil;
        if (std::fabs(level - sent) >= 0.02f) {
            CHHapticDynamicParameter* p =
                [[CHHapticDynamicParameter alloc] initWithParameterID:CHHapticDynamicParameterIDHapticIntensityControl
                                                                value:level
                                                         relativeTime:0];
            if (![player sendParameters:@[p] atTime:CHHapticTimeImmediate error:&error]) {
                drop();
                return;
            }
            sent = level;
        }
        if (!playing) {
            if (![player startAtTime:CHHapticTimeImmediate error:&error]) {
                drop();  // the engine stopped (background, controller gone): made again later
                return;
            }
            playing = true;
        }
    }
};

HapticMotor::HapticMotor(GCController* controller, const char* locality, float sharpness)
    : impl_(std::make_unique<Impl>()) {
    impl_->controller = controller;
    impl_->on_controller = controller != nil;
    impl_->locality = locality;
    impl_->sharpness = sharpness;
}

HapticMotor::~HapticMotor() {
    if (impl_) impl_->drop();
}

void HapticMotor::set(float level) {
    if (@available(macOS 11.0, iOS 14.0, *)) impl_->set(level);
}

bool HapticMotor::usable() const {
    if (@available(macOS 11.0, iOS 14.0, *)) {
        if (!impl_->on_controller) return CHHapticEngine.capabilitiesForHardware.supportsHaptics;
        GCController* c = impl_->controller;
        return c != nil && c.haptics != nil &&
               [c.haptics.supportedLocalities containsObject:locality_named(impl_->locality)];
    }
    return false;
}

bool device_has_haptics() {
    if (@available(macOS 11.0, iOS 13.0, *)) return CHHapticEngine.capabilitiesForHardware.supportsHaptics;
    return false;
}

}  // namespace dcusa
