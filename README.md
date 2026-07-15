# Mac Boxing Body Control

Personal prototype built in May 2026 — a learning project, not a polished or supported product.

Native macOS camera body-control prototype for boxing games. It uses Apple Vision full-body pose tracking and sends keyboard and mouse events through macOS Accessibility.

This is separate from `mac-finger-game-control`.

## Gestures

- Left jab: sends right click.
- Right straight: sends left click.
- Guard pose with both fists near your face and elbows tucked: holds `F`.
- Duck/tuck down: taps `Space`.
- Lean or step forward: holds `W`.
- Lean or step left: holds `A`.
- Lean or step backward: holds `S`.
- Lean or step right: holds `D`.

## Demo

<!-- TODO(Ian): record a short screen capture of the debug window — calibration, a few punches, guard, a duck, and lean movement — and embed it here as a GIF or linked video. -->

## How it works

The whole app is a single ~1,500-line Swift file (`Sources/MacBoxingBodyControl/main.swift`) compiled directly with `swiftc` — no Xcode project or Swift Package Manager. Frameworks: AppKit, AVFoundation, Vision, ApplicationServices, CoreGraphics, CoreImage.

### Pipeline

1. **Capture** — an `AVCaptureSession` (front `builtInWideAngleCamera`, falling back to the system default camera; `.medium` preset) delivers frames through an `AVCaptureVideoDataOutput` delegate on a serial dispatch queue, throttled to at most 30 fps.
2. **Pose detection** — each frame goes to a `VNImageRequestHandler` running a `VNDetectHumanBodyPoseRequest`. Joints with confidence below 0.24 are discarded; the feed is mirrored so the on-screen skeleton matches your movement.
3. **Calibration** — the first 14 valid frames are averaged into a neutral-pose baseline: torso/shoulder/hip centers, head point, shoulder width, torso height, and an "apparent scale" (0.72 × shoulder width + 0.28 × torso height) used as a stand-in for depth. Punch detection stays disabled for 0.7 s after calibration so it doesn't fire on settling frames.
4. **Gesture classification** — a state machine (`starting` / `waiting` / `calibrating` / `active` / `ducking` / `paused` / `blocked`) compares each frame against the neutral baseline. All geometry is in Vision's normalized image coordinates.
5. **Input synthesis** — gestures become `CGEvent` keyboard and mouse events from a `CGEventSource(stateID: .hidSystemState)`, posted to `.cghidEventTap`. Held keys are diffed every frame (key-up for released, key-down for newly held), key taps are 35 ms down–up, and clicks are 30 ms down–up at the current cursor position. Nothing is sent unless `AXIsProcessTrusted()` reports Accessibility permission.

### Gesture rules (actual thresholds from the code)

- **Movement (held W/A/S/D)** — lateral intent is a weighted blend of torso shift from neutral (× 0.55) and shoulder-vs-hip tilt (× 0.90), with hysteresis: 0.050 to start holding A/D but only 0.033 to keep holding, so keys don't chatter at the boundary. Forward/back uses the apparent-scale ratio vs neutral (0.085 to engage, 0.055 to hold) or a shoulder-height change beyond ±0.060 — a webcam has no real depth, so getting bigger/smaller in frame is the proxy.
- **Punch (mouse click)** — a per-arm rising-edge detector. An arm counts as "extended" when the elbow angle exceeds 134°, the extension ratio (straight shoulder→wrist distance ÷ upper-arm + forearm length) exceeds 0.62, the wrist is above the hip center by at least 8 % of torso height, and either the reach is long (> 0.68 × shoulder width or > 0.58 × apparent scale) or the arm is very straight (elbow > 158°, ratio > 0.72). A click fires only on the transition from bent to extended, with a 0.36 s per-arm cooldown, and is suppressed while guarding or ducking. Left jab → right click, right straight → left click.
- **Guard (holds F)** — both wrists within 1.15 × shoulder width of the head, at or above roughly shoulder height, elbows tucked below the wrists, and both hands inside the shoulder span (plus padding), with wrists and elbows close together.
- **Duck (taps Space)** — triggered when the head drops more than max(0.14, 0.46 × torso height), the shoulders drop more than max(0.12, 0.40 × torso height), or the torso compresses below 68 % of its neutral height. Edge-triggered with a 0.75 s cooldown.

### Debug UI

A floating `NSWindow` (visible over full-screen games) renders the camera feed as `CGImage`s created through a `CIContext`, with an `NSBezierPath` skeleton overlay, a neutral-pose crosshair with W/A/S/D badges, per-wrist punch labels, and a live status panel showing mode, held keys, and permission state. An `NSStatusItem` in the menu bar offers Show Debug Window, Reset Neutral Pose, Release Keys, Pause, Request Accessibility Permission, and Quit.

## Build

Requires macOS 14+ and the Swift toolchain (`swiftc` from Xcode or the Command Line Tools).

```sh
./build.sh
```

The app bundle is created at:

```txt
build/Mac Boxing Body Control.app
```

The bundle is ad-hoc code-signed (`codesign --sign -`), so Gatekeeper may warn on first launch.

## Use

1. Open the app from `build/Mac Boxing Body Control.app`.
2. Approve Camera permission.
3. Click `Enable AX` and allow the app in System Settings > Privacy & Security > Accessibility.
4. Stand fully in frame in a neutral boxing stance until calibration finishes.
5. Put the boxing game in front and move from that neutral pose.

The debug window shows the camera feed, body skeleton, neutral center, held movement keys, punch labels, and live status. If movement feels offset, use `Reset Pose` from the app or menu bar and stand neutral again. If a key seems stuck, use `Release` or pause/quit the app.

## Package

```sh
./package.sh
```

This creates:

```txt
dist/Mac-Boxing-Body-Control.dmg
```

## Limitations

- **No real depth.** Forward/back movement is inferred from how large your body appears plus shoulder rise/drop, so it is approximate and sensitive to camera height and angle.
- **Single person only.** Only the first detected body drives input; anyone else in frame is drawn but ignored.
- **Fixed calibration.** The neutral baseline is captured once; if you or the camera move, gestures drift until you hit `Reset Pose`.
- **Hand-tuned thresholds.** Every angle, ratio, and cooldown is a hard-coded constant tuned on one person and one room. Different body proportions or lighting may need edits in `main.swift`.
- **Punch rate is capped.** Punches are edge-triggered with a 0.36 s per-arm cooldown and frames are capped at ~30 fps, so very fast combos can be missed.
- **Needs light and space.** Calibration, movement, and duck detection need both shoulders and both hips visible; punches and guard also need elbows and wrists. Legs are drawn in the overlay but never used for gestures. Joints below the 0.24 confidence cutoff are dropped, which makes gestures unreliable in dim or cluttered scenes.
- **Hard-coded keys.** W/A/S/D/F/Space are baked in as ANSI virtual key codes (US-layout positions); there is no remapping UI, and clicks land wherever the cursor already is — the app never moves the mouse, so aiming still needs a real pointer.
- **Prototype packaging.** Ad-hoc signed, not notarized, macOS 14+ only, no automated tests.
