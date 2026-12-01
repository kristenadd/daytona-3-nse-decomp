#pragma once
// iPhone / iPad touch controls (not on visionOS), the same look and layout as
// the OutRun 2 port's: shown while no game controller is connected, drawn by a
// view laid over the game's Metal layer (so the game's frames are untouched),
// inside the safe area.
//
//   left:   steering arrows (by the finger's distance from their middle:
//           small near it, full lock halfway across an arrow's outer half) and
//           the view change (bottom left: views 1, 2, 3, 4 in turn)
//   right:  gas (tall pedal) and brake (wide pedal), gear down / up above the
//           brake, START (top right)
//
// Opaque while no race clock runs (attract, menus, the countdown), fading to
// translucent while the race timer runs. The steering and pedals are zones:
// a finger anywhere in the lower left steers, in the lower right works the
// pedals, and sliding between them changes which it presses.
//
// The touches are added to the controller's snapshot each tick (TouchPad), so
// the game sees the cabinet's controls whatever the controller layout is.
// Each press is felt as a tap, and in touch play the game's wheel force (its
// rumble) plays on the phone (iPhone only; Settings "Vibration" / DCUSA_RUMBLE).
// Settings app "Touch controls" (touch_controls: auto / off / always) or
// DCUSA_TOUCH=0 / 1 / 2 (off, without a controller, always).
#include <memory>

#include "runtime/host_platform.hpp"

#ifdef __OBJC__
#import <UIKit/UIKit.h>
// The controls' view: added over the game view, as large as it. Touches
// outside the controls pass through (none land anywhere else in the game).
@interface DCTouchControlsView : UIView
@end
#endif

namespace dcusa::touch {

enum class Mode { Off, Auto, Always };
Mode mode();  // Settings app / DCUSA_TOUCH, read once

// Wraps the controller: its snapshot plus the touch controls.
std::unique_ptr<PadSource> make_touch_pad(std::unique_ptr<PadSource> controller, int default_view);

}  // namespace dcusa::touch
