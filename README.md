# Daytona Championship USA — native port (work in progress)

A port of Sega's *Daytona Championship USA* (2017) and *New Season Edition*
(2019) to macOS on Apple silicon, iOS / iPadOS and visionOS. See
[PHASE0.md](PHASE0.md) for the inventory, the go / no-go and the phased plan.

The repository holds **code only**. Players supply their own game files; the
port reads them, never changes them, and keeps its prepared data in its own
folder.

## Status

Phase 1 (skeleton): the player's installation is found, its executable and
Model 2 ROMs are verified against SHA-256 manifests, and a prepared image is
cached.

Phase 2 (translator): the executable's functions are discovered and translated
to C++ that builds for arm64. Guest threads run cooperatively on host threads,
one at a time.

Phases 3 and 4 (in progress): `dcrun --content <folder>` boots the 2019
executable (or the 2017 one, which reaches attract) in a window and plays: attract mode, then a race from Start, drawn
with Metal from the game's HLSL translated to MSL. Boot takes about two minutes.
An Xbox or PlayStation controller drives it (layout in [PHASE4.md](PHASE4.md)).
The attract loop's colours match a Windows capture. There is no sound or movie
playback yet. See [PHASE3.md](PHASE3.md) and [PHASE4.md](PHASE4.md).

## Playing

```bash
build/mac-host/dcrun --content "<folder>" build/mac-host/prepared
```

Given the cache folder, dcrun offers every edition it was built with
(`DCUSA_PREPARED_CACHE`, below) whose cache (`DCUSA2019.cache`,
`DCUSA2017.cache`) and game folder are there. The window opens on the
launcher (`src/platform/launcher`, the same as daytona-shim's on Windows and
the Steam Deck):

- the title: the logo, the edition (left / right when both are there),
  START, OPTIONS and CONTROLS;
- OPTIONS: one list of free play, the volumes and the game's rules (the
  edition's `ShellData.ini` and `GameSettings.ini`, in its container);
- CONTROLS: the controller layout, by button position (the edition's
  `controls.ini`, in its container); A on an action waits for the button,
  stick or trigger to use.

The pad drives it (d-pad or left stick, A / Cross to select, B / Circle to go
back), or the keys (arrows, Return, Esc / Backspace). Its sounds and music
are the game's own (`rom/sound/csb/SE.csb`, `rom/sound/adx/d1a_bgm01_sel.adx`,
looped at the file's own loop points). B on the title closes it. The edition
started last is shown first (`launcher.ini` beside the caches).
`--edition 2017|2019`, `DCUSA_EDITION` or `DCUSA_LAUNCHER=0` skip it; a
headless run takes 2019.
A cache file instead of the folder runs that edition. Each edition keeps what
the game writes in its own container folder beside the caches (`container`
for 2019, `container-2017`).

This opens a 1280×720 window (resizable; Ctrl-Cmd-F for full screen, Cmd-Q to
quit). Metal, the shader folder (`build/mac-host/prepared/shaders`) and
translation of new shaders are on by default. Pad controls: Back coin, Start
start, right/left trigger gas/brake, left stick steering (shaped as in the
Xbox 360 edition: gentle near centre, eased in), right/left shoulder
shift up/down, Y/X/B/A views 1-4. Menus are confirmed with the gas.
`--headless` (or `DCUSA_WINDOW=0`) runs without a window, for scripted runs.

Pressing the controller's right stick (R3) in game shows the pictures drawn
per second and the build (the commit, `+` when built with uncommitted
changes, and the build time) in the lower-left corner, and pressing it again
hides them; the boot screen always shows the build under its bar. It starts
off, and on iPhone / iPad it goes off when the controller disconnects (touch
play has no switch for it). `DCUSA_SHOW_FPS=1` starts it on, for developer
runs (dcrun, devicectl). It also shows two
clocks, to find a moment of a recording again: `A m:ss.s`, the time since
attract began in game ticks (60 a second; the same moment in any run, since
attract plays the same course order after every boot), and `R m:ss.cc`, the
race timer the HUD shows while a race or demo runs.

**Boot screen (optional).** In place of the black "Data Loading" and network
check screens, the boot can show the attract title with a progress bar in its
colours, filled from the game's own loading percentage, then "Checking
network...". The title is rendered from your game files (it is never in
the repository):

```bash
tools/bootscreen/capture_title.py --dcrun build/mac-host/dcrun --cache build/mac-host/prepared/DCUSA2019.cache --content "<folder>" --out build/mac-host/prepared/boot/title.png
tools/bootscreen/capture_title.py --dcrun build/mac-host/dcrun --cache build/mac-host/prepared/DCUSA2017.cache --content "<folder>" --out build/mac-host/prepared/boot/title2017.png
DCUSA_BOOT_SCREEN=1 build/mac-host/dcrun --content "<folder>" build/mac-host/prepared
```

The two titles (`title.png` for 2019, `title2017.png` for 2017) are also the
edition picker's images; each edition's boot screen shows its own.

The capture runs attract headless for a few minutes with the "PRESS START
BUTTON" / "FREE PLAY" image left out (the copyright stays) and keeps the first
settled title frame. `DCUSA_BOOT_SCREEN_IMAGE=<png>` picks another image
for the boot screen; `DCUSA_TITLE_DIR=<folder>` is where both titles are
looked for first. The
label uses `build/mac-host/prepared/boot/font.ttf` when there is one
(`DCUSA_BOOT_SCREEN_FONT=<ttf>` otherwise; Eurostile matches the game's text,
and it is not in the repository either), else Helvetica Neue Bold. On
iOS the build puts the titles in the app (`DCUSA_BOOT_TITLE`, default that
path, with title2017.png and font.ttf beside it) for the launch screen, the
edition picker and the boot screen, which the Settings app switches off
("Title boot screen").

## iPhone and iPad

The same game code builds as an iOS / iPadOS app (`src/platform/ios`). It is
verified in the Simulator (iPad Pro 13-inch, iOS 27.2): it boots to attract and
draws the 3D demo. On an iPhone 15 Pro Max it boots, plays attract and races
(slowly, so far). An iPad mini 6 (4 GB) still runs out of memory early in boot:
its GPU has no BC textures, and decoded they do not fit (CLAUDE.md, item 8).

```bash
cmake --preset ios-sim
cmake --build --preset ios-sim
```

That gives `build/ios-sim/DaytonaUSA.app`, signed ad hoc for the Simulator.
The app reads its files from its Documents folder (reachable from the Files
app, or Finder with the device connected): `DCUSA2019.cache` and / or
`DCUSA2017.cache` and the `shaders` folder (all from the Mac's
`build/mac-host/prepared`) and the game folders. With both editions there
the app opens on the launcher (as on the Mac, above: the edition, START,
OPTIONS, CONTROLS; a controller, a hardware keyboard or touch drives it:
tap an item, the edition's arrows, a row's value arrows or slider, SELECT /
BACK; drag to scroll a list; swipe sideways on the title for the edition);
`DEVICECTL_CHILD_DCUSA_EDITION=2017` skips it.

Without a controller, on-screen controls are laid over the game
(`src/platform/ios/touch_controls.mm`, the OutRun 2 port's look and layout):
on the left the steering arrows (a finger anywhere in the lower left steers,
by how far it is from the middle between the arrows: a little near the
middle, more further out, full lock halfway across an arrow's outer half;
pressing far out is a hard turn at once) and the view change (views 1 to 4
in turn, starting after the game's DEFAULT CAMERA); on the right the gas
(tall) and brake (wide) pedals, gear down / up above the brake, and START
top right. Opaque in menus, they fade to translucent while the race clock
runs. They hide when a controller connects. Not on visionOS. On an iPhone each
press is felt as a tap, and in touch play the game's rumble plays on the phone.

Controllers rumble with the game's wheel force feedback (Mac, iOS, Linux and
the Deck): the host stands in for the cabinet's force-feedback helper
(`InpWrapper.exe`) and turns the wheel-motor commands into rumble. The game
has no rumble of its own (it never vibrates a pad), so the mix is the port's:
only the force's swings both ways (grass, scraping, hits) shake the large
motor, by their size; cornering forces and steps do not; a long hold (the car
leaning on a wall) is a soft hum on the small one; it all fades in over about
50 ms and out over about 250 ms (`RumbleMix`, `src/runtime/pad_mapping.cpp`).
`DCUSA_FFB_LOG=2` logs each tick's steering, gas and force to tune it. The game writes to
`Documents/container` (2019) or `Documents/container-2017`. Shaders cannot be translated on the device, so the shaders folder must
already hold every shader the game uses. The build puts the Mac's translated
shaders in the app (`DCUSA_BUNDLE_SHADERS`), so Documents needs a `shaders`
folder only to override them.

Before the game starts, every shader is compiled for the device's GPU and the
pipelines the game is known to use are built, all cores at once, while the
boot screen shows "Compiling shaders" with its bar (`DCUSA_WARMUP`). Without
it a scene's first frames waited for the Metal compiler (the hitches the first
time a course or effect appears). The pipelines come from `pipelines-<edition>.txt`
in the shader folder and the container's `pipelines.txt`, to which every run
appends the pipelines it had to build during play. Metal keeps what it compiled,
so later starts pass this screen in a moment until iOS or the app changes. In the Simulator, put them in place
with `xcrun simctl get_app_container booted local.dcusa.DaytonaUSA data` and
copy into its `Documents`; `cp -cR` clones the 5 GB game folder without using
space. (A symlink does not work: the install scan does not follow links.)

GPUs without BC texture support (the Simulator, older iPhones) get every BC
format the game uses (BC1-BC7) decoded on upload (`src/gpu/bc_decode`), matching the Mac GPU's own decode
(`test_bc_decode`). `DCUSA_BC_DECODE=1` forces the
decoder on a Mac.

On a device (an Xcode project, signed automatically for your team):

```bash
cmake --preset ios-device -DDCUSA_IOS_TEAM=<team id> "-DDCUSA_GENERATED_DIR=$PWD/build/x86tr/2019/gen;$PWD/build/x86tr/2017/gen"
xcodebuild -project build/ios-device/DaytonaUSA.xcodeproj -target DaytonaUSA -configuration RelWithDebInfo -allowProvisioningUpdates
xcrun devicectl device install app --device <udid> build/ios-device/RelWithDebInfo-iphoneos/DaytonaUSA.app
```

`-allowProvisioningUpdates` registers the app ID (`DCUSA_IOS_BUNDLE_ID`) with
the two entitlements in `src/platform/ios/DaytonaUSA.entitlements`: extended
virtual addressing (the guest's 4 GB address space) and the increased memory
limit. Xcode must be signed in to an account of that team. Copy the files in
with `xcrun devicectl device copy to --domain-type appDataContainer
--domain-identifier local.dcusa.DaytonaUSA --source <file or folder>
--destination Documents/<name>` (folders copy whole), or the Files app. The
app writes its messages to `Documents/log.txt`; read it back with
`devicectl device copy from ... --source Documents/log.txt`. A memory kill
leaves a `JetsamEvent-*.ips` in `--domain-type systemCrashLogs`. The log also
gets the footprint every 10 s. Variables for a run go through devicectl with
a `DEVICECTL_CHILD_` prefix; relative paths are in Documents, so
`DEVICECTL_CHILD_DCUSA_FRAME=f DEVICECTL_CHILD_DCUSA_EVERY=500` saves frames there
and `DEVICECTL_CHILD_DCUSA_PAD_SCRIPT=race.txt` plays a pad script.

## Apple Vision Pro

The same app builds for visionOS: a floating window that opens at 1280x720
points and stays 16:9 as you resize it (drag its corner), with the game drawn
flat in it (no stereo, no immersive space). A game controller drives it, as on
iPhone and iPad (the launcher, then the game); a Bluetooth keyboard works in
the launcher. Its files go in its Documents folder as on iOS.

```bash
cmake --preset visionos-sim "-DDCUSA_GENERATED_DIR=$PWD/build/x86tr/2019/gen;$PWD/build/x86tr/2017/gen"
cmake --build --preset visionos-sim
```

On a headset (an Xcode project, signed for your team, as `ios-device`):

```bash
cmake --preset visionos-device -DDCUSA_IOS_TEAM=<team id> "-DDCUSA_GENERATED_DIR=$PWD/build/x86tr/2019/gen;$PWD/build/x86tr/2017/gen"
xcodebuild -project build/visionos-device/DaytonaUSA.xcodeproj -target DaytonaUSA -configuration RelWithDebInfo -allowProvisioningUpdates
xcrun devicectl device install app --device <udid> build/visionos-device/RelWithDebInfo-xros/DaytonaUSA.app
```

It has no app icon yet (visionOS icons are layered image stacks).

## App Store and TestFlight

[.github/workflows/app-store.yml](.github/workflows/app-store.yml) builds the
iPhone / iPad and Vision Pro apps on GitHub's macOS runners, signs them for
the App Store and uploads them to App Store Connect. Run it from Actions ▸
App Store ▸ Run workflow:

- **mode**: `testflight` uploads (internal testers get the build once it is
  processed; `testflight_groups` also gives it to those groups); `review`
  uploads and submits that version for App Review, with the metadata already in
  App Store Connect, not released automatically; `build` archives and exports
  only, to check the build.
- **platforms**: `both`, `ios` or `visionos`.
- **version**: `X.Y.Z` (empty: the newest `vX.Y.Z` tag, or 1.0.0). The build
  number is the run number.

A pushed tag `vX.Y.Z` uploads that version of both apps to TestFlight.

What the build needs and this public repository does not hold comes from
elsewhere: the prepared caches and boot screen titles from the private
repository `kristenadd/daytona-ci-assets` (a read-only deploy key), and the
logo and icons (your `branding.ini` pictures) from secrets, so only these
builds carry them. The `.ipa` never becomes a run artifact. The secrets are
listed at the top of the workflow and set by the owner's signing tool
(`~/Projects/SigningSecrets`, `push kristenadd/daytona-3-nse-decomp`). After
remaking a cache or the pictures, commit the cache to the assets repository,
or run that push again for the pictures.

Once, by hand: create the app in App Store Connect (Apps ▸ +, bundle ID
`IOS_BUNDLE_ID`, `local.dcusa.DaytonaUSA`), then Add Platform ▸ visionOS on
its page. Until then uploads fail (a tag push only warns).

To check an archive locally: `cmake --preset ios-device -DDCUSA_IOS_TEAM=<team id> ...`,
then `xcodebuild -project build/ios-device/DaytonaUSA.xcodeproj -scheme DaytonaUSA
-configuration RelWithDebInfo -destination generic/platform=iOS -archivePath <path>
-allowProvisioningUpdates archive`.

## Linux and the Steam Deck

A native x86_64 Linux build: the same game code and host layer, with a Vulkan
renderer (`src/gpu/vulkan.cpp`, in place of Metal) and SDL3 for the window,
the controller, the sound and the launcher (`src/platform/sdl`). It is
cross-compiled on the Mac against Valve's Steam Runtime 3 ("sniper") SDK, so
it runs on SteamOS as it is:

```bash
brew install llvm lld glslang
tools/linux/fetch_sysroot.sh            # the Steam Runtime sysroot (1.2 GB download)
cmake --preset linux-deck -DDCUSA_GENERATED_DIR="$PWD/build/x86tr/2019/gen;$PWD/build/x86tr/2017/gen"
cmake --build --preset linux-deck --target dcrun
python3 tools/shaderprep/translate_shaders.py build/mac-host/prepared/shaders   # writes the .spv beside the .metal
tools/linux/package.sh                  # build/deck/daytona-usa-deck.tar.gz
```

The package holds `dcrun`, SDL3 (from the sysroot), the prepared caches, the
Vulkan shaders, the title images and `run.sh`; its `README.txt` says how to
add it to Steam. The game folders stay on the Deck (put or link them in its
`games` folder). Shaders cannot be translated there, so the package must
hold every shader the game uses.

The same code runs on a Mac through MoltenVK, to test it there:

```bash
brew install sdl3 molten-vk vulkan-loader vulkan-headers
cmake --preset mac-sdl -DDCUSA_GENERATED_DIR="$PWD/build/x86tr/2019/gen;$PWD/build/x86tr/2017/gen"
cmake --build --preset mac-sdl --target dcrun
```

## Logo and icons

The launcher logo and the app icons in this repository are generic (a
chequered flag, plain lettering); the game's own logo is Sega's and is not
committed. To build with your own, make them with
`tools/branding/make_branding.py` and copy
[branding.example.ini](branding.example.ini) to `branding.ini` (not committed)
pointing at them: [tools/branding/README.md](tools/branding/README.md).

## Settings

The port has no settings file of its own. The game reads three .ini
files, and the port's own options are environment variables. On iOS the
variables go through devicectl with a `DEVICECTL_CHILD_` prefix (see above).

### GameData/config.ini (the game's settings)

Location: `<game folder>/GameData/config.ini` (the 2019 edition keeps it under
`Sega/`). The game reads it from the game folder. To override keys without
editing the file, use `DCUSA_INI="Section.Key=Value;..."` (section and key in
any case; the last value given wins). On iOS, `Render.DYNAMIC_RESOLUTION_MAX=960`
is built in (`kPhoneIni`, `src/recomp/host_files.cpp`), and `DCUSA_INI`
overrides that too.

| Section | Keys (2019 defaults) |
| --- | --- |
| `Render` | `ENABLE_DYNAMIC_RESOLUTION=1`, `DYNAMIC_RESOLUTION_MAX=1920`, `DYNAMIC_RESOLUTION_MIN=960` (the scene width steps between them, driven by GPU time), `ENABLE_DYNAMIC_MSAA=0`, `ENABLE_DYNAMIC_BAKE_FREQUENCY=1` |
| `ShadowMap` | `{CLASSIC,NEW}_{BIGINNER,ADVANCED,EXPERT}_SHADOW_MAP_SIZE` (1024, 1500 for classic expert), and the same with `_STATIC_` (4096, 6144 for expert) |
| `Reflection` | `ENABLE_SKY_REFLECTION_ONLY_IN_NEW_BEGINNER=0`, `ENABLE_WATER_REFLECTION_IN_NEW_EXPERT=1` |
| `CarTexture` | `ENABLE_CAR_TEXTURE_QUATER_SIZE=1` |
| `Camera` | `FOVY_RATE=0.5` |
| `FullHD` | `ENABLE_FULLHD=1`, `ENABLE_FULL_SCREEN=1` |
| `SpeedScale` | `<course>_<difficulty>_<race length>` speed factors (0.7 to 1.0) |
| `Wheel` | force feedback: `DEAD_ZONE`, `PERIOD1-3`, `FORCE1/2_S/N/W`, `GRASS_*`, `GARIGARI_FORCE_*`, `ANGLE_PARAM`, `VIB_*` |
| `Network` | `FORCE_NET_VALID=0`, `NETWORK_TYPE=0` (0 slave, 1 master, 2 single play) |
| `OpenCV` | camera capture (`ENABLE_CAPTURE`, `CAPTURE_FPS`, `DEFAULT_CROP_X/Y`) |
| `Log`, `CarBox`, `HDR Texture` | debug switches, off |

### ShellData/ShellData.ini (operator settings)

The cabinet's operator menu belongs to `Shell.exe`, which does not run here.
The game reads a copy of the file kept in a `container` folder next to the
cache file: `build/mac-host/prepared/container/ShellData/ShellData.ini` with
the usual cache path, `Documents/container/ShellData/ShellData.ini` on iOS
(`container-2017` for the 2017 edition).
The copy is made from the game folder's file the first time you change a
setting. Edit the copy directly, or use:

```bash
build/mac-host/dcrun --shell-setting Credit.Freeplay=0 --content "<folder>" build/mac-host/prepared/DCUSA2019.cache
```

| Section | Keys (defaults) |
| --- | --- |
| `Credit` | `Freeplay=1` (0: coins), `EntryType=0` |
| `Audio` | `MusicVolume=80`, `SFXVolume=100`, `VoiceVolume=90`, `AttractMusic=3` |
| `CalibrationData` | `AccelUp=30`, `AccelDown=200`, `BrakeUp=30`, `BrakeDown=200`, `SteeringLeft=15`, `SteeringRight=247`, `FeedbackStrength=2` |
| `Network` | `Enabled=0`, `CabinetID=1`, `NumCabinets=1` |

### ShellData/GameSettings.ini (game rules: difficulty, race length, selection)

The game itself reads `../ShellData/GameSettings.ini` (2019 edition), one
section `[GameSettings]` whose values are option names. Like ShellData.ini,
the game reads a copy in `container/ShellData/`. Edit it with `--shell-setting`
and section `GameSettings` (quote keys that contain spaces):

```bash
build/mac-host/dcrun --shell-setting "GameSettings.DIFFICULTY=VERY HARD" --shell-setting "GameSettings.GAME LENGTH=LONG" --content "<folder>" build/mac-host/prepared/DCUSA2019.cache
```

The table is the game's own list (`0x118A510` in the 2019 exe). The reader
`0x5189B0` stores each choice's index as a byte at `[0x15C2298]+4+row`, so
`DCUSA_WATCH="[15C2298]+4"` shows DIFFICULTY in the low byte. A key missing
from the file should take the game's default (not checked). The installed file sets 21 of the
24 keys, and some of its values differ from the game's defaults.

| Row | Key | Options (game default first, then the installed file's value) |
| --- | --- | --- |
| 0 | `DIFFICULTY` | VERY EASY, EASY, MEDIUM, HARD, VERY HARD (MEDIUM; installed EASY) |
| 1 | `GAME LENGTH` | VERY SHORT, SHORT, MEDIUM, LONG, VERY LONG, CLASSIC MODE (MEDIUM) |
| 2 | `CAMERA ENABLED` | YES, NO (YES) |
| 3 | `INSTANT REMATCH` | YES, NO (YES) |
| 4 | `START ON COIN ENTRY` | YES, NO (NO) |
| 5 | `MENU TIMINGS` | SHORT, MEDIUM, LONG (MEDIUM) |
| 6 | `CAR SELECT` | CHOOSE, RANDOM, 1-5 (CHOOSE) |
| 7 | `TRACK SELECT` | CHOOSE, RANDOM, EASY ONLY, 37_SPEED, DINOSAUR, SEASIDE, DAYTONA, LAKESIDE, METRO (CHOOSE) |
| 8 | `TRANSMISSION SELECT` | ON, OFF (ON) |
| 9 | `CHAMPIONSHIP MODE` | YES, NO (YES) |
| 10 | `CHAMPIONSHIP CONTINUE` | YES, NO (YES) |
| 11 | `AUTO DRIVE` | YES, NO (YES; installed NO). See below. |
| 12 | `KIDS ONLY MODE` | YES, NO (NO; not in the installed file) |
| 13 | `TOURNAMENT MODE` | ON, OFF, EXCLUSIVE (OFF) |
| 14 | `TOURNAMENT DURATION` | 1-30 days (14) |
| 15 | `TOURNAMENT TYPE` | CHAMPIONSHIP, CUSTOM (CUSTOM) |
| 16 | `CUSTOM TOURNAMENT CAR` | as CAR SELECT (1) |
| 17 | `CUSTOM TOURNAMENT TRACK` | as TRACK SELECT (37_SPEED) |
| 18 | `CUSTOM TOURNAMENT TRANSMISSION` | MANUAL, AUTOMATIC, CHOOSE (CHOOSE) |
| 19 | `TOURNAMENT CONTINUE` | YES, NO (NO) |
| 20 | `TOURNAMENT DATE FORMAT` | MM/DD/YY, YY/MM/DD, DD/MM/YY (MM/DD/YY) |
| 21 | `DRESS CODE` | ON, OFF (OFF) |
| 22 | `DEFAULT CAMERA` | 1-4 (3; not in the installed file) |
| 23 | `LANGUAGE` | ENGLISH, FRENCH, ITALIAN, SPANISH, RUSSIAN, TURKISH, PORTUGUESE (ENGLISH; not in the installed file) |

`AUTO DRIVE` (`0x62E9E0`): with YES, when a 16-bit value of the Model 2
code (`0x501054` in its memory) has been 0 for 192 ticks (about 3.2 s),
the game sends 0xFF to Model 2 input 3 instead, until the value is nonzero
again. Which control that input is has not been checked.

The shell's menu (`shell/GameTest.ini`, `GameAdvancedTest.ini`) also lists
`PARTY MODE`, which the game does not read. The 2017 edition has no
GameSettings.ini; `--shell-setting GameSettings...` then writes a file with
only the keys given, and whether that edition reads one is not checked.

### controls.ini (the controller layout, per edition)

The launcher's CONTROLS writes `controls.ini` in the edition's container
(`container/controls.ini`, `container-2017/controls.ini`); the game reads it
when it starts (`runtime/pad_mapping`). One key per action in `[Pad]`:
`Steering`, `Gas`, `Brake`, `Start`, `Coin`, `ShiftUp`, `ShiftDown`,
`View1`-`View4`, `Gear1`-`Gear4`. Values are positions: `a` (bottom), `b`
(right), `x` (left), `y` (top), `back`, `start`, `leftshoulder`,
`rightshoulder`, `leftstick`, `rightstick`, `dpup`, `dpdown`, `dpleft`,
`dpright`, `misc1`, `paddle1`-`paddle4`, `touchpad`; axes `leftx`, `lefty`,
`rightx`, `righty`, `lefttrigger`, `righttrigger`; `none`. Without the file
(or a key), the default layout: Steering `leftx`, Gas `righttrigger`, Brake
`lefttrigger`, Start `start`, Coin `back`, ShiftUp `rightshoulder`,
ShiftDown `leftshoulder`, View1-4 `y` / `x` / `b` / `a`, gears none.

`launcher.ini` beside the caches (`[Launcher] Edition=2017|2019`) is the
edition started last, shown first.

### iOS Settings app

"Title boot screen" (on by default) shows the boot screen (`DCUSA_BOOT_SCREEN`).

"Touch controls" (`touch_controls`): Automatic (default: shown while no
controller is connected), Off, or Always (shown with a controller too).
`DCUSA_TOUCH` overrides it.

"Vibration" (`vibration`, on by default): controller rumble, and on an iPhone
the touch controls' taps and the rumble in touch play. Off sets
`DCUSA_RUMBLE=0`.

The app declares itself a racing game with Game Mode support
(`LSApplicationCategoryType`, `LSSupportsGameMode` in Info.plist), so iOS
gives it Game Mode's CPU and GPU priority while it is in front.

### Environment variables: playing

| Variable | Effect |
| --- | --- |
| `DCUSA_WINDOW=0` | No window (the same as `--headless`). |
| `DCUSA_FULLSCREEN=0\|1` | SDL builds (Linux, Steam Deck): start full screen. Default on a Steam Deck (and set by its `run.sh`), off elsewhere; F11 or Alt+Return toggles it. |
| `DCUSA_VSYNC=0` | Vulkan: present without waiting for the display (mailbox or immediate). Default: vsync. |
| `DCUSA_GAMES=<folder>` | The Steam Deck package's `run.sh`: the folder holding the game folders (default its `games` folder). |
| `DCUSA_EDITION=2017\|2019` | Run that edition without the launcher (dcrun's `--edition`; on iOS through devicectl). Unset: the launcher. |
| `DCUSA_LAUNCHER=0` | dcrun: skip the launcher and run the first edition offered (2019 when it is there). Default: the launcher in a window. |
| `DCUSA_TITLE_DIR=<folder>` | Where the editions' title images (`title.png`, `title2017.png`) are looked for first, for the boot screen (default `<cache folder>/boot`; the Mac app sets its own). |
| `DCUSA_PAD=0` | Ignore game controllers. |
| `DCUSA_STEER=curve\|linear` | Controller steering: `curve` (default) shapes the stick as the Xbox 360 edition does (9% dead zone, squared, eased toward the target each tick and back to centre at a capped rate); `linear` is the plain dead-zoned stick, straight to the wheel. |
| `DCUSA_TOUCH=0\|1\|2` | iPhone / iPad touch controls: 0 off, 1 while no controller is connected, 2 always (the Simulator always reports a virtual controller, so test there with 2). Default: the Settings app's "Touch controls" (Automatic, as 1). |
| `DCUSA_RUMBLE=<percent>` | Strength of the rumble from the game's force feedback (controllers; on an iPhone also the touch controls' taps and the phone's rumble in touch play). Default 100; 0 turns it off. |
| `DCUSA_FFB=0` | Do not stand in for the force-feedback helper: the game gets no helper and sends no forces (no rumble). |
| `DCUSA_TOUCH_STEER=position\|full` | Touch steering: by the finger's distance from the middle of the arrows (default), or full lock while an arrow is held (the first version). |
| `DCUSA_TOUCH_STEER_MS=<ms>` | Touch steering: the fastest it may go from centre to full lock (back to centre twice as fast). Default 0 (at once) by position, 100 with `full`. |
| `DCUSA_PAD_SCRIPT=<file>` | Play a pad script instead of a controller (`src/runtime/pad_script.hpp`; on iOS a file in Documents). Its frames count presents. |
| `DCUSA_PAD_SCRIPT_FROM=attract` | Frame 1 of the script is the first present of attract, so one script fits both a paced and an unpaced boot. |
| `DCUSA_AUDIO=0` | No speakers (silent output, paced in real time). |
| `DCUSA_AUDIO_WAV=<file>` | Record the mix to a WAV file instead of playing it. |
| `DCUSA_INI=Section.Key=Value;...` | Override GameData/config.ini keys (above). |
| `DCUSA_RESOLUTION=<w>x<h>` | Display size the game is told about (default 1920x1080). |
| `DCUSA_MSAA=4\|2\|0` | Multisampling (default 4). With 0, FXAA is on instead. |
| `DCUSA_MS_STORE=1\|never` | Multisampled samples: by default a pass only resolves them, and keeps them when the pass is ended by a blit, clear or mip generation in its middle (it resumes) or once a later pass has loaded them. `1`: always kept (as before); `never`: never kept (a test). `DCUSA_MS_LOG=1` logs surfaces that start keeping them (2: every load, 3: with who ended the pass). |
| `DCUSA_TRIM_VS=1` | Each vertex shader compiled per pixel shader with only the outputs it reads (position only for depth-only passes). Off by default: no gain on an iPhone. |
| `DCUSA_SHADOW_CASCADES=<n>` | Dynamic shadow cascades the game renders (default 3, all; fewer leaves objects past the last one unshadowed, such as bright trees). |
| `DCUSA_PCF=4\|16` | Taps of the nearest shadow cascade's filter in the lit world shaders (rewritten when a shader loads). 4 (iOS default): the even offsets of the game's 4x4, which cover the same texels with bilinear compares; 16 (elsewhere): as translated. `DCUSA_PCF_LOG=1` logs each rewrite and each alpha-discard variant. |
| `DCUSA_ALPHA_DISCARD=1` | Alpha-discard variants: a pixel shader whose output alpha is an opacity map read, drawn with source-alpha blending, reads the opacity first and discards fully transparent pixels. Off by default (no gain on an iPhone). |
| `DCUSA_LITE_PS=<keys>\|0` | Lighter versions of those pixel shaders, rewritten when they load. Default on iOS: the catch fence (41cb0c4d61f2dfe5), which alone drove the grandstand frames' GPU time, and the stadium's three (ec84dad4c1c9bee8, e3853f2da9440e08, e4869609cfda9c01); none elsewhere. `0`: none. `DCUSA_LITE_LEVEL`: 1 the dynamic shadow cascades read as lit; 2 also no reflection and a flat normal map; 3 (default) colour = albedo x (lightmap + sun on the surface normal), with emissive, fog and opacity kept. |
| `DCUSA_LOD=0\|1` | Lower-detail meshes: draws with the pixel shaders in `DCUSA_LOD_PS` (hex keys; default the stadium's three) use index buffers simplified with meshoptimizer, made in the background the first time each mesh is drawn. On by default on iOS, off elsewhere. `DCUSA_LOD_RATIO` (target share of indices, default 0.5), `DCUSA_LOD_ERROR` (meshoptimizer's relative error bound, default 0.01), `DCUSA_LOD_LOG=1` (each mesh's result). |
| `DCUSA_FAR_CULL=<distance>,<max indices>` | Leave out draws with the pixel shaders in `DCUSA_FAR_CULL_PS` (hex keys; default the small objects around the oval tracks' start/finish and pit lane) farther from the camera than distance (game units) with fewer indices than max (for example `200,2000`). Off by default: it saves our host and GPU work, not the game's per-object CPU, and gained nothing measurable on an iPhone. `DCUSA_FAR_CULL_ODD=1`: odd frames only (to compare); `DCUSA_FAR_CULL_LOG=<s>`: each candidate's distance and size at race time s. The skip log reports the draws culled. |
| `DCUSA_DRAW_STACK_RACE=<s>` | With `DCUSA_DRAW_STACK=all`: the frame the race timer first passes s seconds in (each line gives the pixel shader). |
| `DCUSA_SKIP_PS=<keys>`, `DCUSA_FLAT_PS=<keys>`, `DCUSA_HALF_PS=<keys>` | Tests of what draws cost: leave out the draws with those pixel shaders, draw them in one flat colour, or draw half their triangles. `DCUSA_SKIP_ODD=1`: the skips apply to odd frames only. |
| `DCUSA_ENCODER_LABELS=1` | Names each Metal render encoder after its targets, for Instruments' Metal System Trace. |
| `DCUSA_AA=1\|0\|split` | FXAA on, off, or on the right half only (default: on only without MSAA). |
| `DCUSA_FRAME_SKIP=0\|1\|2` | Leave the scene render out of late ticks: 0 off (Mac default), 1 when late (iOS default), 2 every other tick (a test). |
| `DCUSA_NOPACE=1` | No 60 Hz pacing (runs as fast as it can). |
| `DCUSA_PACE_IDLE=0` | While waiting for the next frame, sleep instead of giving guest threads their turn. |
| `DCUSA_BOOT_PACE=1\|0` | Pace the boot's loading screen too (default: only with a pad script). |
| `DCUSA_BOOT_UNPACE_UNTIL=<percent>` | Leave the boot unpaced only below this loading percentage. |
| `DCUSA_BOOT_GIVE=0` | During an unpaced boot, do not give the loader threads their turns first (the old behaviour). |
| `DCUSA_BOOT_SCREEN=1` | The attract title with a progress bar during boot (Playing, above). Off by default; on in the Mac app, the iOS app and the Steam Deck `run.sh`. |
| `DCUSA_BOOT_SCREEN_IMAGE=<png>` | Boot screen image (default the chosen edition's title: `<prepared>/boot/title.png`, or `title2017.png` for 2017). |
| `DCUSA_BOOT_SCREEN_FONT=<ttf>` | Label font (default `font.ttf` beside the image, else Helvetica Neue Bold). |
| `DCUSA_TEXTURE_LIMIT=<px>` | Largest texture size kept (default 1024 on iOS, none on the Mac). |
| `DCUSA_BC_DECODE=1` | Decode BC textures on upload even where the GPU samples them (as on iOS). |
| `DCUSA_METAL=0` | The 2D software reference instead of Metal (or Vulkan, on Linux; on by default in dcrun and on iOS). |
| `DCUSA_VK_VALIDATION=1` | Vulkan: load the Khronos validation layer (when installed). |
| `DCUSA_VK_FULL_BARRIERS=1` | Vulkan: a full barrier before every pass, copy and clear (the renderer before hazard tracking; to compare). |
| `DCUSA_VK_EAGER_RESOLVE=1` | Vulkan: resolve multisampled targets at the end of every pass instead of when read (to compare). |
| `DCUSA_VK_IMMEDIATE_CLEAR=1` | Vulkan: record clears at once instead of as the next pass's load operation (to compare). |
| `DCUSA_VK_CHECK=1` | Vulkan: report a texture read while it still owes a resolve or a clear (a renderer bug). |
| `DCUSA_SHADERS=<dir>` | Shader folder (default `<cache folder>/shaders`; on iOS `Documents/shaders`, else the app's own). |
| `DCUSA_WARMUP=0` | No shader warm-up before the game starts (default on with Metal: every translated shader compiled and the listed pipelines built, "Compiling shaders" on the boot screen; the log line `metal: warm-up` gives the counts and times). Pipelines built during play are still appended to the container's `pipelines.txt`. Vulkan has no warm-up yet. |
| `DCUSA_TRANSLATE=1` | Translate shaders that have no translation yet, during the run. dcrun always sets it (any value counts as on); iOS never translates. |

### Environment variables: diagnostics and tests

| Variable | Effect |
| --- | --- |
| `DCUSA_LAUNCHER_SHOT=<file>` | The launcher keeps writing its latest frame there (every 20 frames): a PNG on Mac and iOS, a BMP with SDL. |
| `DCUSA_LAUNCHER_SCREEN=options\|controls` | The launcher opens on that list. |
| `DCUSA_LAUNCHER_PROMPTS=ps\|xbox\|nintendo\|keys\|touch` | The launcher's button prompts for that pad, whatever is connected (`touch`: tappable SELECT / BACK and taller rows; iOS shows them by itself until a controller or key is used). |
| `DCUSA_FFB_LOG=1\|2` | 1: log each force the game sends (-15 .. 15) and unknown commands; 2: also each tick's steering, gas and force (`ffb <tick> <steer> <gas> <force>`). |
| `DCUSA_TOUCH_TRACE=1` | iOS: log the touch controls (shown / hidden, the buttons pressed, the view chosen). |
| `DCUSA_LAUNCHER_START=1` | The launcher presses START by itself after a second (the hand-over to the game, unattended). |
| `DCUSA_STATS=1` | Draw, texture and frame-time reports at presents 1, 30 and every `DCUSA_EVERY`; also host API logging (Vulkan: passes, barriers and resolves per frame, every 1000 frames). |
| `DCUSA_EVERY=<n>` | Report (and with `DCUSA_FRAME`, write) every nth present. |
| `DCUSA_FRAME=<prefix>` | Write frames as `<prefix>.<n>.ppm` (presents 1, 30, every `DCUSA_EVERY`). |
| `DCUSA_FRAME_RANGE=<a>-<b>` | Write every present from a to b. |
| `DCUSA_RACE_RANGE=<a>-<b>` | Write every present while the HUD's race timer reads a to b seconds (finds a phone run's slow moment in a Mac run). |
| `DCUSA_METAL_TRACE_RACE=<s>[,...]` | The Metal draw list (as `DCUSA_METAL_TRACE`) of the frame after the race timer first passes each of those times. |
| `DCUSA_READBACK=1` | Read every frame back from the GPU. |
| `DCUSA_EXIT_AT=<n>` | Exit cleanly after n presents (an instrumented build writes its profile). |
| `DCUSA_HITCH=<ms>` | One line for each frame slower than this, with where the time went. |
| `DCUSA_SKIP_LOG=<n>` | Every n presents, ticks per second and how many skipped the render, tick wall and CPU times, draws, GPU time per frame (mean and max), time given to other guest threads, and the slowest frame with its breakdown: the race timer then (the HUD's, guest 0x19C98EC in 1/64 s), and the guest thread that took the most of its time (by procedure). The handover / wait / pipeline / resource columns need `DCUSA_HITCH`. |
| `DCUSA_MEM=<n>` | Every n presents, host memory by kind (with `DCUSA_GPU_THREAD=0`). |
| `DCUSA_MEM_LIST=1` | List the Metal allocations in the memory report. |
| `DCUSA_MAP_STATS=<n>` | Every n presents, D3D Map calls by type and bytes, and what the buffer ring did (slots, bytes copied in for maps other than discard, buffers moved back out, waits for the GPU, presents that filled it). |
| `DCUSA_GPU_PASSES=1` | GPU time per render pass; `DCUSA_GPU_PASSES_LOG=1` also prints draws per frame. |
| `DCUSA_GPU_QUERIES=0` | Zeros for GPU timestamp queries (turns off dynamic resolution). |
| `DCUSA_GPU_QUERY_LAG=<k>` | Hold GPU times back k presents, as on a slower GPU. |
| `DCUSA_GPU_TIME_SCALE=<k>` | Report GPU times k times longer (a phone's dynamic resolution on a Mac). |
| `DCUSA_GPU_THREAD=0` | Encode Metal on the main thread instead of the render thread. |
| `DCUSA_FRAMES_IN_FLIGHT=<1-4>` | Frames queued to the GPU (default 2). |
| `DCUSA_ARENA=0` | New Metal storage for every buffer upload instead of the arenas. |
| `DCUSA_BUFFER_RING=0` | Copy mapped buffers to the GPU again instead of the buffer ring (default on with Metal; Vulkan always copies): a write Map or an UpdateSubresource of a buffer up to 4 MB gets a fresh slot in 128 MB of guest memory that Metal reads in place, so Unmap copies nothing. |
| `DCUSA_METAL_TRACE=<n>` | One line per draw of frame n; `DCUSA_METAL_TRACE_FRAMES=<k>` for k frames; `DCUSA_METAL_TRACE_CB=1` command buffers. |
| `DCUSA_METAL_SCAN=<n>` | Scan the render targets at present n. |
| `DCUSA_SHADER_TRACE=1`, `DCUSA_QUERY_TRACE=1`, `DCUSA_SHOW_TRACE=1` | Trace shader binds, queries, presents and the boot screen. |
| `DCUSA_SKIP_PS`, `DCUSA_SKIP_SRV`, `DCUSA_SKIP_PS_RT`, `DCUSA_SKIP_WIDTH`, `DCUSA_SKIP_SIZES`, `DCUSA_SKIP_TRACE` | Leave out matching overlay draws (used to capture the boot title without its text). |
| `DCUSA_BOOT_SCREEN_DUMP=<prefix>` | Write the boot screen at 0, 50 and 100% and at the network check. |
| `DCUSA_PAD_TRACE=1` | The pad snapshot and what the game made of it. |
| `DCUSA_WATCH=<addr>[,...]` | Print guest memory at presents 1 and every `DCUSA_EVERY` (default 100). |
| `DCUSA_MEMDUMP=<prefix>:<n>,...` | At those presents after attract starts, write the guest's readable memory to `<prefix>.<n>` (runs of address, length, bytes), to find a value by how it changes. |
| `DCUSA_FIXED_CLOCK=1` | The wall clock (date and time of day) stands still at 2020-01-01 12:00 UTC, so anything seeded from it repeats; the steady clocks pacing uses stay real. |
| `DCUSA_MEMDUMP_IMAGE=1` | `DCUSA_MEMDUMP` writes only the program image (its globals, 32 MB a dump). |
| `DCUSA_WRITE_WATCH=<hex address>` | (dcrun) Logs each host pc that writes that guest dword ("write watch: ... host pc ... slide ...", for atos), from `DCUSA_WRITE_WATCH_AFTER` seconds (default 30): its host page is kept read-only and every write to the page faults. Slow; for finding who writes a value. |
| `DCUSA_IO=1` | Log guest file access; `DCUSA_IO_STACK=<text>` adds the call stack for paths containing it. |
| `DCUSA_DEBUG_OUTPUT=1` | All of the game's OutputDebugString lines (with `DCUSA_STATS`; otherwise only the first 8). |
| `DCUSA_DSOUND_TRACE=1` | DirectSound calls per buffer. |
| `DCUSA_AUDIO_STATS=1`, `DCUSA_AUDIO_DUMP=<dir>` | Mixer statistics; dump each voice's buffer. |
| `DCUSA_PARALLEL_THREADS=<hex entry>[,...]\|0` | Run these guest threads in parallel (procedure or thread entry addresses). Default on iOS: the CRI sound server (`59E660` in 2019, `599870` in 2017), on an efficiency core (`DCUSA_PARALLEL_QOS=utility` is the iOS default; `default` or unset elsewhere keeps user-interactive); none elsewhere. `0`: none. |
| `DCUSA_SLICE=<ms>` | Time slice at a frame yield (default 0). |
| `DCUSA_RELEASE_PAGES=0\|zero` | Keep freed heap pages, or clear them at once (a use-after-free test). |
| `DCUSA_SELFTEST_MATH=1`, `DCUSA_SELFTEST_BC=1` | Compare the translated CRT maths, and the BC decoder, with the host. |

### Build options (CMake)

| Option | Effect |
| --- | --- |
| `DCUSA_GAME_LIBRARY` | Game folder for the tests (default `../Daytona Championship USA`). |
| `DCUSA_PREPARED_CACHE` | Prepared image, or a `;`-separated list (one per edition); the build translates each and builds them all in, for the edition picker. |
| `DCUSA_GENERATED_DIR` | Folder(s) translated by hand, instead (`;`-separated; the edition is read from each one's `coverage.json`). |
| `DCUSA_PYTHONPATH` | Python packages for the translator (default `build/pylib`). |
| `DCUSA_GENERATED_OPT` | Optimisation level of the translated code (default `-O2`). |
| `DCUSA_GENERATED_LINES` | Translated files built with line tables, or `all` (for profiling). |
| `DCUSA_PGO` | `generate`, or a merged `.profdata` to optimise with. |
| `DCUSA_ORDER_FILE` | Linker order file for dcrun. |
| `DCUSA_IOS_TEAM` | Development team for a device build. |
| `DCUSA_IOS_BUNDLE_ID` | iOS bundle identifier (default `local.dcusa.DaytonaUSA`). |
| `DCUSA_APP_VERSION` | The app's version, `CFBundleShortVersionString` (default `0.1`; the App Store workflow sets it). |
| `DCUSA_BUILD_NUMBER` | The app's build number, `CFBundleVersion` (default `1`; the App Store workflow uses the run number). |
| `DCUSA_PLATFORM` | `apple` (Metal, AppKit / UIKit) or `sdl` (Vulkan and SDL3: Linux, and the Mac test build). Default: `apple` on Apple systems, `sdl` elsewhere. Presets `mac-sdl` and `linux-deck`. |
| `DCUSA_LINUX_SYSROOT`, `DCUSA_LLVM` | The Linux cross build (`cmake/linux-x86_64.cmake`): the sysroot (default `build/toolchains/sniper`) and the LLVM folder (default `/opt/homebrew/opt/llvm`). |
| `DCUSA_BUNDLE_SHADERS` | Translated shader folder put in the iOS app as `shaders` (`msl/*.metal`, `.refl`, `.json`, `src/*.json`, `pipelines-*.txt`; default `<prepared>/shaders`; empty or missing: none, and the app reads `Documents/shaders`). A `Documents/shaders` folder wins over it. |
| `DCUSA_BOOT_TITLE` | Title image put in the iOS app (default `<prepared>/boot/title.png`; a `title2017.png` beside it goes in too). |
| `DCUSA_BRANDING_FILE` | Remap file for the launcher logo and app icons (default `branding.ini` beside CMakeLists.txt, not committed; without it the generic ones). Keys `logo`, `icon`, `vision_back`, `vision_front`; [tools/branding/README.md](tools/branding/README.md). |

## Building and testing (macOS, Apple silicon)

```bash
cmake --preset mac-host
cmake --build --preset mac-host
ctest --preset mac-host
```

`test_game_files` uses the installation in `../Daytona Championship USA`
(override with `-DDCUSA_GAME_LIBRARY=<folder>`) and skips when it is absent.

## Preparing the game files

```bash
build/mac-host/dcprepare "<folder>" [--edition 2017|2019|all] [--cache-dir <dir>]
```

`<folder>` can be the game folder (the one holding `Daytona.exe`), an
edition's top folder, or a folder holding both editions. The 2017 release
must be the unpatched executable: a TeknoParrot-patched `Daytona.exe` is
refused, and `Daytona.exe.original` beside it is used instead.
Caches default to `~/Library/Application Support/DaytonaUSA/Cache`.

## Translating the game code

Needs Python 3 with Capstone 5 (`pip install --target build/pylib capstone==5.0.3`).
The output is derived from the player's executable, so it stays in the build
tree and is never committed.

```bash
cmake --preset mac-host "-DDCUSA_PREPARED_CACHE=$PWD/build/mac-host/prepared/DCUSA2019.cache;$PWD/build/mac-host/prepared/DCUSA2017.cache"
cmake --build --preset mac-host --target dcrun
```

The build runs `discover.py` and `translate.py` when the cache or a translator script is newer
than the last translation. Output goes to `build/x86tr/<edition>/` (2017 or 2019, read from the
cache header). Each edition's code is in its own namespace (`dcusa_e2019`, `dcusa_e2017`) with its own
entry table, so both link into one binary. The first configure translates immediately when that folder has no `sources.txt`.
`DCUSA_GENERATED_DIR` still selects a folder that was translated by hand.

`discover.py` finds function entries (call graph, RTTI vtables, SafeSEH
handlers, C++ EH funclets, code pointers in data) and marks what is reachable
from real roots. `translate.py` writes one C++ function per reachable guest
function; unreachable ones become stubs that fail closed, as does any
instruction the translator does not handle (`coverage.json` lists them).
`test_x86_semantics` checks the translation of ~860 instruction cases against
the same code run as x86_64 under Rosetta 2.

## Translating the shaders

Needs `brew install glslang spirv-cross`. The game builds its HLSL at run time,
so the requests are captured from a run, then translated:

```bash
DCUSA_SHADERS=$PWD/build/mac-host/prepared/shaders build/mac-host/dcrun --content "<folder>" build/mac-host/prepared/DCUSA2019.cache
python3 tools/shaderprep/translate_shaders.py build/mac-host/prepared/shaders
build/mac-host/mslcheck build/mac-host/prepared/shaders/msl
```

Later runs with the same `DCUSA_SHADERS` use the translations' bindings, and
capture any request they have not seen (a windowed run does this by itself).
The translation also writes `<key>.spv`, the Vulkan module the Linux build
uses.

The shader warm-up's pipeline lists (`pipelines-2019.txt`,
`pipelines-2017.txt` in the shader folder) are recorded from headless runs:
attract with no input, whose demos drive every course, and a Quick Race on
each of the six courses. Run `tools/shaderprep/record_pipelines.sh 2019 "<game
library folder>"` (then `2017`); it adds what it finds to the edition's list.
About 25 minutes each on an M3 Max. Any pipeline a player's run builds during
play also goes into that container's `pipelines.txt` and is built at the next
start. Headless, add `DCUSA_METAL=1` to draw with Metal instead of the 2D software
reference; `DCUSA_FRAME=<path>` writes presented frames as PPM. The shader folder holds the player's
shader source and stays out of the repository.

## Layout

| Path | What |
| --- | --- |
| `src/system` | SHA-256, PE32 mapping, editions, EXE / ROM manifests (`*.inc`, generated), prepared image cache, installation discovery |
| `src/runtime` | fail-closed reporting, the platform contract (`host_platform.hpp`) |
| `src/recomp` | guest machine state, the 4 GB guest address space, indirect-call dispatch, helpers the translated code calls, Win32 / D3D11 / DirectSound handlers, cooperative guest threads (`threads.cpp`) |
| `tools/x86tr` | function discovery, the x86 → C++ translator, the Rosetta ground-truth instruction tests |
| `src/gpu` | the offscreen Metal device behind the D3D11 calls; BC texture decoding for GPUs without it |
| `src/platform/ios` | the iOS / iPadOS app: UIKit scene, Metal layer, game thread |
| `tools/shaderprep` | HLSL → SPIR-V → MSL for the captured compile requests, with per-class binding slots and reflection |
| `tools/mslcheck` | compiles prepared MSL with the system Metal device (CTest `test_msl`) |
| `tools/dcprepare` | verifies installations and writes the prepared images |
| `tools/make_manifests.py` | regenerates the manifests from pristine executables (digests only, no game bytes) |
| `tests` | CTest suite |

## License

The code in this repository is under the [MIT License](LICENSE). Third-party
code keeps its own licence: meshoptimizer (MIT) and stb (MIT or public domain)
in `third_party/`, and the launcher's fonts, Russo One and Titillium Web, under
the SIL Open Font License (`third_party/fonts`). The licence does not cover
Daytona Championship USA itself: the game, its code, art, sound and names
belong to Sega, and you need your own copy to run it.
