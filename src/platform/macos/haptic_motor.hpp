#pragma once
// A rumble motor through Core Haptics (Mac and iOS): one looping continuous
// haptic event whose intensity follows a level set each tick. It runs on a
// game controller's haptics (a locality: both handles, or each one) or, on an
// iPhone, the device's own Taptic Engine. The player stops while the level is
// 0, and a failed engine (the app in the background, a controller gone) is
// made again on a later level, at most once a second.
#include <memory>

#ifdef __OBJC__
@class GCController;
#else
class GCController;
#endif

namespace dcusa {

class HapticMotor {
public:
    // `locality` is a GCHapticsLocality name ("Default", "LeftHandle", ...);
    // a null controller means the device itself.
    HapticMotor(GCController* controller, const char* locality, float sharpness);
    ~HapticMotor();
    HapticMotor(const HapticMotor&) = delete;
    HapticMotor& operator=(const HapticMotor&) = delete;

    void set(float level);  // 0 .. 1
    bool usable() const;    // the hardware has haptics there

    struct Impl;

private:
    std::unique_ptr<Impl> impl_;
};

// The device has a Taptic Engine (iPhone; not iPad, Mac or the Simulator).
bool device_has_haptics();

}  // namespace dcusa
