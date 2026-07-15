# Mac Boxing Body Control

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

## Build

```sh
./build.sh
```

The app bundle is created at:

```txt
build/Mac Boxing Body Control.app
```

## Use

1. Open the app from `build/Mac Boxing Body Control.app`.
2. Approve Camera permission.
3. Click `Enable AX` and allow the app in System Settings > Privacy & Security > Accessibility.
4. Stand fully in frame in a neutral boxing stance until calibration finishes.
5. Put the boxing game in front and move from that neutral pose.

The debug window shows the camera feed, body skeleton, neutral center, held movement keys, punch labels, and live status. If movement feels offset, use `Reset Pose` from the app or menu bar and stand neutral again.

## Package

```sh
./package.sh
```

This creates:

```txt
dist/Mac-Boxing-Body-Control.dmg
```

## Notes

- Full-body tracking needs enough light and room for the camera to see your head, torso, arms, hips, and legs.
- Forward/back movement uses a combination of torso size, shoulder drop/rise, and baseline comparison, because a normal webcam does not provide real depth.
- Punch detection is based on fully extended arm skeletons. Start from guard, extend one arm, then bring it back before punching again.
- Guard detection looks for both wrists near your face with the arm skeletons tucked close together.
- If a key seems stuck, use `Release` or pause/quit the app.
