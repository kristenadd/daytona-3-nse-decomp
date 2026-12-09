# Working on this repository

A static recompilation of Daytona Championship USA (2017 and 2019 PC builds)
to native arm64 macOS. Start with [README.md](README.md), then the phase
documents ([PHASE0.md](PHASE0.md) for the plan, PHASE2–4 for the translator,
graphics and services).

## Rules

- Never hand-edit generated code (`build/x86tr/*/gen`). Fixes go in the
  translator (`tools/x86tr`, `SITE_OVERRIDES` / `OVERRIDES`) or in
  `src/recomp`. A temporary probe must reproduce the flags the next
  instruction reads.
- Nothing from the game folder is committed (shader source, frames, audio).
- Unattended runs: `dcrun --headless` (or `DCUSA_WINDOW=0`) and `DCUSA_PAD=0`,
  so no window opens and a connected controller does not drive the game.
  `DCUSA_AUDIO_WAV=<file>` records the sound instead of playing it.
- Settings are documented in README "Settings". When you add, remove or
  change an environment variable, a `dcrun` option, a CMake option, an
  iOS Settings entry or a built-in .ini override (`kPhoneIni`), update that
  section in the same commit: its name, values, default and what it does.

## Work queue

Work through these in order without waiting for input. When an item is
verified fixed (checked in a run, not only built), mark it **verified** here
with the evidence. Commit and push to `main` after each stage (the user
agreed to this).

1. **Audio output.** DirectSound buffers emulated and mixed to Core Audio
   (`src/audio/ds_mixer`, `src/platform/macos/core_audio_output.mm`).
   **Verified** (see below).
2. **ADX music and voices.** Played by the translated CRI ADX library into its
   stereo buffer; native decoding was not needed. **Verified** for music (see
   below). Voice lines in a race come through CRI Atom (item 3).
3. **CSB sound effects.** `SE.csb` cues play through the translated CRI Atom
   mixer into the game's 5.1 stream. **Verified** (see below).
4. **Movies.** **Verified** (see below). Sofdec plays through the translated
   CRI code. Attract opens `screen demo.avi` through OpenCV after its first
   loop; the open fails cleanly and the video is not shown (PHASE4, "Video").
   Decoding it is not done.
5. **Frame rate.** Mostly done; the target is now iOS and Vision Pro, so
   lower is still better. Metal encodes on a render thread, the translator
   inlines small functions and the cookie check, clears fold into the next
   pass, and waiting guest threads are parked instead of woken at every
   preemption (PHASE3, "Frame-rate profile"). Unthrottled, race frames are
   about 10.1 ms mean and the heaviest scenes (2,300+ draws) about 15 ms,
   within 60 Hz. Those are CPU-bound: the engine's translated per-draw code
   (82% of the main thread, about 6 us a draw, no single hot spot). PGO was
   tried and gained nothing measurable. A heavy frame is about 7 ms of GPU
   time on this Mac (`DCUSA_GPU_PASSES`). Code layout and size (order file,
   `-Os`) and inlining the whole draw path were also neutral: the remaining
   cost is the engine's memory work. The scene-change stalls (100 to 380 ms
   frames, `DCUSA_HITCH`) all fall on static loading screens (white fade,
   CRIWARE logo, "Data Loading"), so they do not show as stutter.
6. **Cabinet settings.** **Verified** for credits (see below). Operator
   settings go through `dcrun --shell-setting Section.Key=Value`, since the
   operator menu is the shell's, and in this release the game has no input path
   for Test / Service (PHASE4 "Operator settings").
7. **Phase 5.** **Verified** (see below). CTest `phase5_attract` and
   `phase5_controls` (label `phase5`; [PHASE5.md](PHASE5.md)).

8. **iOS and iPadOS.** **Verified in the Simulator and on an iPhone 15 Pro
   Max** (see below). Still to do, in this order:
   Touch controls (the user's request, 2026-11-30, after the OutRun 2 port's):
   the launcher takes taps, drags and swipes; in the game, without a
   controller, an overlay view (`src/platform/ios/touch_controls.mm`) has the
   OutRun 2 port's art and layout: steering arrows, gas and brake pedals,
   gear down / up, view change (views 1-4 in turn) and START, opaque in menus
   and translucent while the race timer runs (`recomp::game_status`).
   Checked in the iPad Simulator (`DCUSA_TOUCH=2`, since the Simulator always
   reports a virtual controller): the launcher's OPTIONS by taps, value
   arrows, slider drag and list drag; in the game START, menus by gas, a
   Quick Race at Daytona driven by touch (gas, steering both ways), view 3 to
   4, brake and both shifts in the trace. Installed on the iPhone 18 Pro Max
   (b83f8b1).
   Haptics (the user's request): controllers rumble from the game's force
   feedback (the host is the `InpWrapper.exe` helper, `win32.cpp`; Core
   Haptics `platform/macos/haptic_motor`, SDL rumble); on an iPhone each touch
   control press is a tap and touch play gets the rumble on the phone.
   Settings "Vibration", `DCUSA_RUMBLE`. Checked: 2019 race forces in the log
   (helper registered, about 1,900 changes, no stop) and 2017 (4,735, no
   stop). The user found the first mix (daytona-shim's: shake from every
   change, a share of the steady force) sudden: a big rumble while steering,
   gone at once on letting go. Cornering forces are small flickering ones
   (+-3) that it doubled; now only swings both ways rumble, with a fade in /
   out (`RumbleMix`, test_pad). **Verified** by the user on the iPhone 18 Pro
   Max (0bc451d): "Feels good".
   Touch steering by position (the user's idea): the finger's distance from
   the middle of the arrows sets the amount (dead zone 0.012 screen heights,
   full lock halfway across an arrow's outer half, curve t^1.5), no ramp, so
   far out is a hard turn at once; `DCUSA_TOUCH_STEER=full` keeps the first
   version. Checked in the iPad Simulator (trace: 0.17, 0.42, 0.85 sliding
   out, a far press 0.85 at once, a near one under 0.05). **Verified** by the
   user on the iPhone 18 Pro Max (8f98b79): "Feels good".
   Controller steering as the Xbox 360 edition's (the user's request,
   2026-12-08: steering felt twitchy, a small push jammed it right): the stick
   was linear to the arcade's wide wheel (0.10 of stick = 10% of lock); now
   the 360's `sub_8214A598` shaping (9% dead zone, power 2.0 / 1.9 by
   throttle, eased each tick, capped return; PHASE4 "Controls",
   `DCUSA_STEER=linear` for the old one). test_pad checks it. **Verified** by
   the user on the iPhone 18 Pro Max (a2f3a3c): "Steering feels much better
   now". Not explained: the car turning right with the stick untouched
   (a centred stick gives the game exactly centre, 0x7F88).
   The frame-rate display starts off and only a controller's R3 turns it on
   (the user's request: touch play cannot turn it off); the Settings app's
   "Show frame rate" and the Mac app's ShowFPS default are gone, and it goes
   off when the controller disconnects. `DCUSA_SHOW_FPS=1` is for developer
   runs only.
   1. **More pictures a second (goal: a steady 60 on the iPhone).** Races
      run at 60 ticks with frame skip, drawing about 44 pictures a second
      (`DCUSA_SKIP_LOG` averages over ticks 16,500 to 21,500 of the scripted
      race, `race_attract.txt`, `DCUSA_PAD_SCRIPT_FROM=attract
      DCUSA_BOOT_PACE=0`; runs vary by about 1 picture and up to 3 ms of tick
      CPU, so compare same-build A/B runs). Done: the scene walk fast path
      and buffer homes took a rendered tick's main-thread CPU from about 17
      to 9.4 ms. Now the main thread mostly waits: a skipped tick is 1.5 ms
      of CPU in 15 ms, the render thread waits about 10 ms a batch on the
      GPU (`DCUSA_RT_LOG`). A heavy frame has 49 GPU passes; the bloom /
      glare chain's small passes (64x64, 128x128, 1x1, one draw each) take
      1.6 to 3.5 ms each in `DCUSA_GPU_PASSES` (inflated by the profiling).
      No gain from: more frames in flight, a third render-queue batch (the
      main thread slowed: two P cores), MSAA 2 or off, 1280x720 output,
      smaller shadow maps, the 120 Hz layer, GPU times scaled 1.4,
      prefetching the dirty flags. The user accepts small visual changes
      for 60 fps. Glow every other frame on iOS (`DCUSA_GLOW_EVERY`, the
      bloom / glare chain's shaders 4ae3dda9, be32070a, 49ba19fc): about 50
      pictures (46 same build without). Removing the glow chain entirely: 54,
      with dips to 17 in heavy stretches. Freeing the GPU raises the main
      thread's CPU per rendered tick (10 to 12-15 ms; it stays on P cores),
      so the CPU becomes the limit. A race alternates GPU-bound stretches
      (the main thread waits 4-7 ms a tick on the render thread) and
      CPU-bound ones (a rendered tick's own work 15-16 ms); the game's bake
      frequency and dynamic resolution are not the cause (no change with
      them off or the GPU reported slow). The CRI sound server in parallel on
      an efficiency core (`DCUSA_PARALLEL_THREADS=59E660
      DCUSA_PARALLEL_QOS=utility`) shortens a rendered tick by 1.2 ms but
      not the average. Shadow cascades every other frame on iOS
      (`DCUSA_SHADOW_EVERY`): 53.1 and 53.2 pictures (51.1 same build).
      Glow and dynamic shadows both off: 57.4, with slowest frames of 26 to
      42 ms (some 17-18 ms of main-thread CPU at 1,850-2,080 draws, some
      waits); the skip log's "slowest" line shows them. Glow and shadows
      every other frame flickered on the phone (stale images in between) and
      are off again. The native glow (`DCUSA_GLOW=native`, iOS default: the
      game's three downsamples as one 5x5 Gaussian pass each from a mipmapped
      copy of the bright-pass image, its six blur passes left out): 52.3
      pictures against 45.5 with the game's glow; the user saw no
      difference. Wall hits: the user recorded 8-24 FPS at a race start
      against the wall (late at night, after hours of runs); clean runs of
      the same script hold 47-60 pictures, with or without the hits, and the
      user later found it running much better. A hit adds debris drawn as
      small models through every pass (about 280 more draws a frame, 20%).
      Not explained: a coarse black checkerboard over the car in one of the
      user's pictures (smoke drawn dithered?). Shadows: dropping the far
      cascade (the heaviest, 1.28 M indices) or it and the 512 map changes
      nothing on the phone (53.4 / 54.0 / 53.9 pictures), so with the native
      glow the shadow maps no longer limit it (`DCUSA_SHADOW_DROP=<k,...>`
      stays as a test). The limit is now the main thread in busy scenes
      (grandstand straight, packs of cars: 1,700-1,900 draws). There 84% of
      the main thread is the translated game code; our host code is about
      16% (virtual call dispatch 4.7%, queue byte copies 2.8%). Reloading only
      the registers a callee may change and skipping dead flags after calls
      (`TRANSLATE_PRESERVE=1`, translate.py preserved_regs) passed every
      test but gained nothing on the phone, so register traffic around calls
      is not the cost. Since then: cube faces one a frame, no motion
      pre-pass, multisampled samples not stored, the nearest shadow
      cascade's filter at 4 taps (`DCUSA_PCF`), the stadium simplified with
      meshoptimizer (`DCUSA_LOD`), a lighter catch fence (`DCUSA_LITE_PS`,
      level 3: albedo x (lightmap + sun)), Game Mode, and the CRI sound
      server in parallel on an efficiency core. With the phone at thermal
      "nominal": 58 to 59 pictures a second, 2 to 3% of ticks skipped, the
      race's mean GPU time 13 to 14 ms a frame (18 to 19 before). How it was
      found: the skip log gives the HUD's race timer for the slowest frames
      (`DCUSA_RACE_RANGE` writes that moment's frames on the Mac); flat
      shading (`DCUSA_FLAT_PS`) and half the triangles (`DCUSA_HALF_PS`) per
      shader group showed what each costs; the fence's shader alone took the
      grandstand straight (race 0:55 to 1:00) from 17 to 28 ms of GPU.
      Without gain: alpha discard, anisotropy caps, the fence without its
      dynamic shadows only, vertex outputs trimmed. Left: the grandstand
      stretch is still about 18 ms of GPU (stadium shading 4.8 ms of it), and
      some frames take 20 to 26 ms of main-thread CPU; after hours of runs
      the phone reaches thermal "serious" and slows (56 pictures). A lighter
      stadium shader (as the fence) is the next GPU step. Done since: the
      stadium's lighter shader (59.3 and 58.7), all three shadow cascades
      again (two left distant trees unshadowed and bright; 58.0). The GPU now
      averages 12 to 14 ms; the skips (2 to 4%) are in busy stretches where
      the main thread needs 13 to 15 ms of CPU a rendered tick (race 0:39,
      0:53, 1:14, 1:23, 1:28; 1,100 to 1,200 draws). Main thread by Time
      Profiler: the game's render (0x4514D0) about 54%, the Model 2
      interpreter (0x5C1C10, the Daytona ROM) 22%, our host code about 15%;
      the hottest line is the scene walk's per-object call at 0x4423BA
      (memory misses; it already prefetches). Calling the interpreter's
      handlers straight from their table (0x11EC910) instead of through
      call_indirect gained nothing (57.9 and 57.4 against 59.5 and 57.8).
      Nor did a deeper scene-walk prefetch (every line the clean check reads,
      six objects ahead, sub-objects three ahead): 58.4 and 56.6 against 58.8
      and 58.9. The user noticed the drops come a few seconds before the
      finish line on Daytona and Three Seven (not Lakeside Castle) and stop at
      the line: there the main pass has about 390 more draws (1,480 at race
      0:45 against 1,058 at 0:58; `DCUSA_METAL_TRACE_RACE`), many small
      objects around the pit lane and start/finish (shaders e7fb5c9b,
      161ddc7e, 6849c2de): CPU per draw, not GPU. They come through the
      render-list loop 0x76D510 -> 0x733490 (one model) -> 0x735430 (its
      parts) -> 0x6D3E50 (engine draw). Culling them at our D3D draw when far
      and small (`DCUSA_FAR_CULL=200,2000`, 359 of 563 at race 0:45, no
      visible change) gained nothing on the phone (58.7 and 59.2 against
      59.2 and 58.1): the game's per-object work is already spent there. A
      real saving needs the cull before 0x733490 (the object's position and
      size in the game's own structures, not yet found).
      The buffer ring (`DCUSA_BUFFER_RING`, an idea from d9mt's dynamic
      buffer suballocation): every Map in a race is WRITE_DISCARD (about 600
      a frame, 2 to 11 MB, some over 1 MB that took a new Metal buffer each);
      each now gets a fresh slot in 128 MB of guest memory at 0xF4000000 that
      Metal reads in place (one no-copy MTLBuffer), so Unmap queues a pointer
      instead of two copies. Phone, same build, ring on / off, two pairs:
      8.85 / 10.28 and 8.47 / 9.92 ms of CPU per rendered tick, skipped
      1.9 / 3.4% and 0.9 / 2.1%, 58.8 / 58.0 and 59.5 / 58.7 pictures; no GPU
      waits, about 1,000 buffers per 500 presents moved back out of the ring.
      Race frames drawn right. Not run on the Mac (the user was benchmarking
      something else there).
   2. **iPad mini 6 (4 GB):** killed for memory 15 to 30 s into boot (limit
      about 2.8 GB). Its A15 has no BC textures, so they are decoded to plain
      pixels, 4 to 8 times larger: 1.7 GB after 400 of about 2,300 textures.
      A 512 cap, no MSAA and a 1280x720 display did not get it past 2.4 GB at
      10 s. Next: transcode BC to ASTC (same size as BC7/BC3, sampled by A15),
      best done on the Mac ahead of time and shipped beside the shaders,
      keyed by a hash of the uploaded data.
   3. **Shader warm-up: verified (2026-11-30).** The user played on the
      iPhone 18 Pro Max: no hitches, a steady 60 fps. The iOS app carries the
      translated shaders (`DCUSA_BUNDLE_SHADERS`); before the game starts
      every shader is compiled and the listed pipelines built on all cores,
      "Compiling shaders" on the boot screen (`DCUSA_WARMUP`,
      `gpu::warmup_start`). Lists from `tools/shaderprep/record_pipelines.sh`
      (attract and a race per course, both editions): 820 pipelines for 2019,
      791 for 2017. iPhone 18 Pro Max: 620 shaders in 2.3 s, 820 pipelines in
      0.8 s, none failed. Phase 5 passes with it. The App Store workflow
      takes the shaders and lists from the private assets repo's `shaders/`
      (edc875d); build-only run 46484049982: both apps
      exported with 620 translated shaders and both lists inside. Not yet: Vulkan has no warm-up.
   4. **Smaller items.** About 0.9 GB of Metal driver memory beyond its
      allocations (render passes hold transient memory while the game
      renders; PHASE3 "Memory"). The boot's 44 s loading screen on the phone
      (Future work, "Boot time, further").

8b. **Apple Vision Pro.** The iOS app built for visionOS (presets
   `visionos-sim`, `visionos-device`; `DCUSA_VISIONOS`, `Info.vision.plist.in`):
   a floating window, 1280x720 points to start, resizing kept to 16:9
   (`UIWindowSceneResizingRestrictionsUniform`), flat, controller-driven.
   Checked in the Vision Pro Simulator: the window in the room, the
   launcher, START into the game (CRIWARE, PRESS START, 43 FPS with BC
   decoded in software). On the headset (Apple M2, BCn in hardware; both
   memory entitlements accepted): boots, the launcher works with an Xbox
   pad. Steering and throttle needed a `GCEventInteraction` on the game
   view (visionOS otherwise turns the pad into gaze pinches; the sticks came
   through in rare bursts); **verified** by the user in a race. A full race:
   60 ticks a second, 1-3% skipped, GPU 7-8.5 ms a frame, thermal "fair".
   The user found the earlier run slow (no controls then) and this one
   good. Layered app icon
   (`Assets.vision.xcassets`). Not yet: resizing by hand.

9. **The 2017 edition** (one app with a game choice at start is the goal).
   Done: the translator's 2017 tables (`CRT_DISPATCH_TABLES`, `CRT_NATIVE`,
   `SITE_OVERRIDES[2017]`, every site checked by disassembly against 2019;
   the render code sits at the same addresses) and the host's per-edition
   addresses (`src/recomp/game_addresses.hpp`: CRT thread entry, atan2 tail,
   CRI sound server, boot state, credits, race timer, pad log). 2017
   translates fully (61,758 functions, none unsupported, trap list
   reviewed); 2019's generated code is byte-identical after the change.
   Two imports only 2017 reaches: `SystemTimeToFileTime` and `accept`.
   Build: `cmake -S . -B build/mac-2017-host -G Ninja
   -DDCUSA_PREPARED_CACHE=$PWD/build/mac-host/prepared/DCUSA2017.cache
   -DDCUSA_PYTHONPATH=$PWD/build/pylib`; run its `dcrun` as for 2019
   (`--headless --content "<folder>" <cache>`) with a copy of
   `DCUSA2017.cache` in `build/mac-2017-host/prepared/`, so its container
   folder is not 2019's.
   **Boots to attract on the Mac** (headless, unpaced: discovery, Data
   Loading, then the Lakeside Castle and Dinosaur Canyon demos with PRESS
   START BUTTON / FREE PLAY, drawn right; no fail-closed stop in 40,000
   presents). Discovery: 2017 has no `[Network] Enabled` switch at boot; as
   CabinetID 1 it is the master (ping.cpp, object `[[0x1664FE0]+4]`, states
   in `+0x2C`), whose threads (0x576AD0) connect to 192.168.1.2 .. .8:26000.
   `connect` used to succeed for every address, so each thread waited for a
   reply, flagged a network error, and discovery restarted every other
   frame. It now succeeds only for loopback (the shell link) and refuses the
   rest (WSAECONNREFUSED), as on a lone cabinet; 2019 makes no other
   connect. TeknoParrot's patch does not touch this (its four code edits are
   input mapping, the frame gate 0x4DD697 and its shell window message
   0x52958F). A scripted race (`race_attract.txt`, headless, unpaced boot) runs: the race
   timer (0x19B576C) counts 0'10 to 2'01, 600 to 1,500 draws a frame, no
   fault, and no shader beyond 2019's set plus attract's. Not yet checked:
   sound, movies, the window and pad.
   **One app with a game choice: done.** The translator puts each edition
   in its own namespace (`dcusa_e2019`, `dcusa_e2017`) with its table
   `translated_entries_<year>()`; `DCUSA_PREPARED_CACHE` (and
   `DCUSA_GENERATED_DIR`) take a `;` list and link every edition into one
   binary (`recomp/generated_select.cpp`). Launchers offer the editions
   with a cache and game folder present (`platform/edition_choice`): the
   picker shows the two titles (`boot/title.png`, `boot/title2017.png`, made
   by `capture_title.py`) side by side. Verified: a Mac window (picker drawn,
   Right + Return chose 2017, which booted) and the iPad Simulator (picker
   drawn, a tap on 2017 booted it with its own boot screen title); headless,
   `--edition 2017` and the 2019 default both reach attract from one dcrun;
   `ctest -LE phase5` passes. Not yet tried: choosing with a controller (Mac
   or iOS), a device build. Containers: `container` (2019), `container-2017`.
   The carousel picker has since been replaced by the launcher
   (`src/platform/launcher`, the same as daytona-shim's Windows / Deck
   launcher): the logo, the edition (left / right), START, OPTIONS (free play,
   volumes, the rules: the container's ShellData / GameSettings, through
   `system/shell_settings`) and CONTROLS (the controller layout:
   `controls.ini` in the container, read by `runtime/pad_mapping`), with the
   game's own sounds and looping select music. Platform-free core; drawn with
   Metal on Mac / iOS (`launcher_metal.mm`) and an SDL renderer on Linux.
   Checked: Mac (all three screens, START into the game), iPad Simulator
   (keyboard into OPTIONS, START into the game), SDL build on the Mac.
   **Verified** by the user on the iPhone and the Mac app (6d07350): "it
   works".
   A slim 2017 install (only the files that differ from 2019, the rest
   read from the 2019 folder) was tried and dropped: it saved 1.3 of 5.4 GB
   (the rest are re-exported textures), and the user did not want the cost
   of deltas decoded at load time.

10. **Linux and the Steam Deck.** A native x86_64 build (README "Linux and
   the Steam Deck"): `src/gpu/vulkan.cpp` (the Metal backend's behaviour in
   Vulkan 1.3: dynamic rendering, every image in GENERAL with full barriers
   between passes, per-draw descriptor sets, upload arenas, MSAA resolve,
   frame timestamps), `src/platform/sdl` (window, picker, pad, sound),
   `src/gpu/boot_screen_stb.cpp`, `src/runtime/platform_compat.hpp`.
   `translate_shaders.py` also writes `<key>.spv` (vertex set 0, pixel set
   1; b# at #, t# at 16 + #, s# at 32 + #; FMin / FMax / FClamp made NMin /
   NMax / NClamp for D3D's NaN rules). Cross-compiled with Homebrew LLVM
   against the Steam Runtime 3 sysroot (`tools/linux/fetch_sysroot.sh`,
   preset `linux-deck`); `tools/linux/package.sh` makes the Deck folder.
   Verified on the Mac through MoltenVK (preset `mac-sdl`): boots to attract
   headless and in a window (60 FPS, sound, overlay), the SDL picker draws,
   Phase 5 attract passes (colour p95 0.472, luma 101.5 / 101.6, saturation
   0.375 / 0.335: a little more saturated than Metal's 0.336). The Linux
   binary links (glibc 2.29 at most, needs only SDL3, packaged beside it)
   and **runs on the user's Steam Deck** (RADV, Vulkan 1.4; Steam
   controller, PipeWire sound; 2017 edition; the boot screen shows, from
   Konsole and from a Steam shortcut). Steam's file browser refuses .sh:
   `add-to-menu.sh` makes a desktop entry its Add a Non-Steam Game list
   shows. First race report: never above 30 fps, dips to 7. Since then,
   after DXVK's design: hazard-tracked barriers, clears as load ops, lazy
   multisample resolves (1 to 2 a frame; the game reads its MSAA targets
   through Texture2DMS). A first try read stale targets in the attract demos
   (a draw's reads were checked before the previous pass ended); fixed, and
   Phase 5 passes (p95 0.470, saturation 0.343 / 0.335). Switches to compare
   on the Deck: DCUSA_VK_FULL_BARRIERS, _EAGER_RESOLVE, _IMMEDIATE_CLEAR.
   Not yet: the Deck's numbers with these changes, the picker on the Deck.

## Future work

- **Attract playlist** (not wanted for now: the user is content with the fixed
  order after boot as the test) (`DCUSA_ATTRACT_PLAYLIST=1,2,3,4,5,6`, repeating; one
  number forces that course; blank keeps the game's choice; an iOS Settings
  field and a Mac app default). Courses by the user's numbering: 1 Daytona
  International Speedway, 2 Three Seven Speedway, 3 Lakeside Castle, 4
  Dinosaur Canyon, 5 Metro City, 6 Seaside Street Galaxy. Found so far:
  attract plays the same course order after every boot (Three Seven,
  Lakeside, Metro, Canyon, Daytona, Metro, then Seaside among others; five
  Mac runs), so it already works as a test, with the overlay's A (attract
  ticks) and R (race timer) clocks to find a moment; demo start times drift
  a second or two between runs. The choice is made by the emulated Model 2
  code: the game runs the Daytona USA ROM (`rom/daytona_rom`; `fv_rom` is
  Fighting Vipers) in an interpreter, whose stores go through 0x5E4B00 at
  [0x1DE8830] + offset. 0x19C9CC4 (emulated RAM) alternates 1 and 2 across
  demos; 0x15C1740 is 1 while a demo runs. No byte of the program image or
  heap matched the course across labelled demos (`DCUSA_MEMDUMP`, grpscan).
  Next: find the ROM's demo-course variable (the order is fixed, so a
  counter or table in emulated RAM) and write it as each demo starts.
  Tools: `DCUSA_WRITE_WATCH` (dcrun), `DCUSA_MEMDUMP[_IMAGE]`, `DCUSA_FIXED_CLOCK`.

- **Boot time, further.** Boot to attract is now 37 s on the Mac and 56 s on
  the iPhone (131 s and 103 s before; PHASE3 "Boot time"). On the phone, 44 s
  of that is the loading screen, which advances with presents. Next ideas:
  cheaper loading frames (they draw the full post chain over an empty
  scene), or a snapshot of guest memory after boot.
- **Service / test mode.** On the cabinet the Test and Service buttons open
  the operator menu of `Shell.exe` (driven by `shell/GameTest*.ini` and
  `GameAdvancedTest*.ini`), a separate program that does not run here. The
  game's own path is closed in this release: no input profile maps actions
  0 / 1 or SW1 / SW2, the keyboard source `0x47CB80` returns false, and no
  shell message sets them (PHASE4 "Operator settings"). Today settings go
  through `dcrun --shell-setting Section.Key=Value`, which edits
  `ShellData.ini`. Options: rebuild the shell's menu natively from those
  .ini files (a host-side menu that writes `ShellData.ini`), translate and
  run `Shell.exe` itself, or look for test-mode classes in the game that a
  host-side switch could still reach.

## Known issues

- **Black stands, fence and far grass (cause found, 6bf3344).** When the
  game uploads a texture's level 0 while the GPU may still read it, the
  upload makes a new Metal texture and copies the smaller levels across
  with a GPU blit; the game's following per-level uploads were written from
  the CPU at once and then overwritten by that blit, so distant surfaces
  (small mips) drew black. It happened when the GPU was busy at upload
  time: always on the phone after the unpaced fast boot, and around width
  changes. Those writes now go through the GPU while a carry-over may be
  pending. A Mac race after an unpaced boot (`DCUSA_BOOT_PACE=0
  DCUSA_PAD_SCRIPT_FROM=attract`) reproduced it and now draws right, and
  the user raced on the phone and the stands looked right, with the 960
  width pin and again without it (`kPhoneIni` empty, dynamic resolution
  free). Fixed.
- **iPhone races are below 60 fps** (about 20.6 ms a frame; item 8, "Speed").
- With `DCUSA_METAL=0` (the 2D software reference instead of Metal), a run
  stops at about present 120 on an `int3` at `0x6D14B8`, the end of
  `0x6D1460`. The Metal path, the default, is unaffected. Not investigated.

- GPU memory reached 4.3 GB (5,455 Metal allocations) in a windowed session
  after several races. Partly explained since: upload arenas pinned by a few
  long-lived buffers grew without bound (fixed, compact_parked), and the first
  bytes of every buffer took a Metal buffer of their own (35,000 of them;
  fixed). Not remeasured across several races.

## Verified fixed

- **Audio output** (item 1). A headless run records the mix (`DCUSA_AUDIO_WAV`).
  Attract has sound from the moment attract starts. A scripted race
  (`DCUSA_PAD_SCRIPT`) has the 5.1 effects stream at about -14 dBFS RMS, with
  0.005% of samples clipped. A windowed run starts Core Audio without error.
  The race fix was a translator bug: flags returned across `ret`
  (`find_flag_returning`). It made the CRT's sqrt return its argument, which
  wrecked CRI's ADX coefficients and drove the decoder to NaN. PHASE4 "Audio"
  and PHASE2 have the details.
- **ADX music** (item 2). The attract music buffer, set against the decoded
  `d1a_bgm08_adv.adx`: correlation 0.92, level within 0.3 dB.
- **CSB sound effects** (item 3). Race levels about -14 dBFS RMS, no NaN,
  0.005% clipped; the user listened to the recorded race clips and they
  sounded right.
- **Movies** (item 4). In a scripted run to track select, the game opens
  `d1a_new_bgn_1.sfd` and `_2.sfd`. The fly-over plays behind the course cards
  (the background changes between frames), and a full-size frame is clean.
  PHASE4 "Video" has the details.
- **Credits** (item 6). `--shell-setting Credit.Freeplay=0`: attract shows
  INSERT CREDIT(S) / CREDIT(S) 0, Start is ignored without credit, a coin
  gives CREDIT(S) 1, and Start opens Single Player.
- **Phase 5** (item 7). `ctest -L phase5`. `phase5_attract` passes on the
  current build (95th-percentile colour distance 0.451, medians within
  tolerance) and fails on the magenta-bloom build (0.808, 32 magenta frames).
  `phase5_controls` passes all 15 checks.
- **Cube maps** (car reflections). Cars flashed from frame to frame because
  cube maps were created as 2D textures. Consecutive headless frames now keep
  the cars' shading, Phase 5 passes (colour p95 0.432), and the user
  confirmed in the window that the flashing is gone. PHASE3 "Cube maps".
- **Image quality** (mips, trees, anti-aliasing). Textures keep every mip
  level the game uploads (road sheen and distant shimmer), foliage uses alpha
  to coverage, and 4x MSAA is native and on by default (`DCUSA_MSAA`, FXAA via
  `DCUSA_AA` as an option). Phase 5 passes (colour p95 0.413) and the user
  confirmed the road and fence look right in the window. PHASE3 "Cube maps",
  "Anti-aliasing".
- **Name entry and the next race.** The letter strip (an MS Video 1 AVI read
  through Video for Windows) now shows, and the race after name entry starts
  (the guest heap's free list had made the load crawl). The user confirmed
  both in the window. PHASE4 "Video" correction and "Guest heap".
- **iOS Simulator** (item 8). `cmake --preset ios-sim`; with the cache, shaders
  and game folder in the app's Documents, the iPad Pro 13-inch Simulator boots
  through Data Loading to attract and draws the 3D demo with the ranking board.
  The Simulator has no BC textures; they are decoded on upload, and
  `test_bc_decode` matches the Mac GPU (BC1-3, BC6H and BC7 exactly, BC4/5 to the
  nearest value). With the decoder forced on the Mac (`DCUSA_BC_DECODE=1`)
  Phase 5 attract passes (colour p95 0.429, median 0.212); before BC6H was
  decoded it failed (saturation 0.071 over).
- **iPhone 15 Pro Max** (item 8). The `ios-device` build boots to attract and
  races (`DCUSA_PAD_SCRIPT=race.txt` from Documents) at about 4.6 GB
  footprint, where it was killed at 5.4 GB before the memory work. A race frame
  matches the Mac's: shadows, the fence, the course map. PHASE3 "Memory" and
  "Shadow maps on iOS".
- **Dynamic resolution and timestamps.** The game's GPU timestamp queries
  report each frame's command buffer times, so its dynamic resolution works:
  a Mac renders races at 1920 wide (1280 before, with zeros), the iPhone
  settles at 960. Phase 5 attract passes (colour p95 0.428; median luma 102.0
  against the capture's 101.6, saturation 0.336 against 0.336).
- **Frame skip** (item 8). An iPhone race holds 59.5 to 60 ticks a second
  (48 before), lap 1 as on the Mac; the user played races and it feels good.
  PHASE3 "Frame skip".
- **Boot screen** (optional, `DCUSA_BOOT_SCREEN`). The attract title with a
  progress bar from the game's loading percentage, then a blinking
  "Checking network", handing over to the CRIWARE logo without a black
  flash. The user approved it in a Mac window; on the iPhone the launch
  image shows on a cold start and the boot screen goes straight to the
  CRIWARE logo. README "Playing".
- **Guest heap overwritten by buffer homes.** From 4a217e6 the D3D buffer
  homes sat at 0x37000000, the process heap's second region (`kHeap2`): the
  game's constants were written over heap objects and it faulted later, in
  attract or after a race (a float such as 0x3DCCCCCD, 0.1, read as a pointer
  in the pool walk at 0x6A3BD0). Unpaced 150 s attract runs faulted 4 of 6
  times with homes, 0 of 6 without; with the homes at 0xF0000000 (static
  asserts against the heaps, pool and COM thunks) 0 of 6, and a race with the
  velocity skip ran 321 intervals (it had faulted at about 156, 9 of 9).
- **App Store / TestFlight CI** (`.github/workflows/app-store.yml`, README "App Store and
  TestFlight"). Caches and boot titles from the private `kristenadd/daytona-ci-assets` (deploy
  key), logo and icons from `BRANDING_B64_*` secrets (SigningSecrets `files:` group), never an
  artifact or cache in this public repo. Run 46096300447 (`mode=build`): both apps translated,
  archived (ApplicationProperties present) and exported signed for the App Store, with the
  branding pictures (iOS 30 min, visionOS 57 min). Not yet: an upload, which needs the App Store
  Connect app record for `local.dcusa.DaytonaUSA` (with a visionOS platform), made by hand.
- **CRT maths.** `DCUSA_SELFTEST_MATH=1`: the translated cos, sin, tan, log,
  sqrt and pow match the host's exactly.
