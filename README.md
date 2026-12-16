# Climber Tracker

![Climber Tracker](docs/cover.png)

A native macOS app that turns a vertical 4K climbing video into a smooth horizontal shot of one climber. Open a clip, click the climber, and the app follows them up the wall.

## What it does

- **Follows one person.** Everyone in the clip is told apart, so the shot stays on your climber and not on the belayer or the climber next to them.
- **Corrections.** If the track goes wrong, click the right person at that moment. The clip isn't analysed again.
- **Track timeline.** Shows where the climber was seen, guessed or lost. Press N to go to the next lost part.
- **Climbs.** Lists every climb in the clip and exports each one as its own file.
- **Framing.** 16:9, 9:16, 1:1 and 4:5, with zoom, automatic zoom, headroom and smoothing.
- **Picture.** 3D LUTs (`.cube`), manual lens correction, and an optional skeleton overlay.
- **Export.** Trim, slow motion, HEVC or H.264, source frame rate, 30 or 24 fps, in a background queue.
- **Saved work.** Reopening a clip brings back its track and settings.

## Requirements

- macOS 15 or later and Xcode with Swift 6. Developed on an M4 Pro.
- Python 3.12, only to convert the model.

## Build

```bash
Scripts/get-model.sh
./build-app.sh
cp -R build/ClimberTracker.app "/Applications/Climber Tracker.app"
open "/Applications/Climber Tracker.app"
```

The first command downloads the YOLO26 pose model and converts it for Core ML. The model isn't stored in this repository.

## Use

1. Open or drop a video. Set the range with I and O.
2. Pause where the climber is visible and click them, or drag a box around them.
3. Press **Track from here**, then switch to **Cropped** to preview.
4. Choose the framing and press **Export…**

**Fast** analysis looks at keyframes only, about one per second in typical camera files. **Precise** looks at 20 frames per second and is needed for the skeleton overlay.

## How the tracking works

1. A YOLO pose model finds every person in the analysed frames.
2. Detections are linked into short tracks using limits on how far and how fast a climber can move.
3. The short tracks are joined into people, for everyone at once, by position, size and clothing colour. Two people seen in the same frame can never be the same person.
4. Where the chosen climber is missing, the app looks again at full resolution, zoomed in on where they should be, also with the picture tilted, because climbers leaning into an overhang are often missed upright.
5. The path is smoothed over time, so the camera doesn't lag behind the climber.

## Speed

Measured on an M4 Pro with a 2880×3840, 59.94 fps HEVC clip:

| Step | Time |
|---|---|
| Fast analysis | about 50–60× real time |
| Export, 1080p | 16 s per minute of video |
| Export, native crop (2880×1620) | 34 s per minute of video |
| Export, 4K | 58 s per minute of video |

## Code

- `Sources/ClimberCore`: detection, tracking, framing and rendering
- `Sources/ClimberTracker`: the SwiftUI app
- `Sources/climbertrack-cli`: command-line tools for testing and timing
- `Tests`: automated tests. They use made-up people and small generated videos, so they need neither the model nor any footage

Run the tests with `swift test`.

## Licence

The code is under the [MIT licence](LICENSE).

The YOLO26 pose model by Ultralytics is not part of this repository and is AGPL-3.0. If you distribute the app with the model inside, those terms apply; see <https://ultralytics.com/license>.
