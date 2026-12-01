#pragma once

namespace dcusa {

// The frame-rate overlay (lower left: pictures a second and the build) on or
// off. It starts off (DCUSA_SHOW_FPS=1 starts it on, for developer runs);
// the controller's R3 (right stick press) is the player's switch.
void toggle_fps_overlay();
// Off, as when the controller that could turn it off is gone (touch play has
// no switch for it).
void hide_fps_overlay();

}  // namespace dcusa
