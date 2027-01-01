# MotionSentry Cam

An iPhone and iPad app that turns the camera into a smart security and analysis camera. Earlier versions were called Parking Sentry; the bundle id `com.connor.parkingsentry` keeps that old name because Apple doesn't allow an app's bundle id to change.

## What it does

- About 60 switchable layers, all off until turned on: people, vehicles, animals and objects; faces and face detail; depth from a single camera and LiDAR distance; scene segmentation; text-to-image search; speech transcription, all on the device; sensors; and privacy zones that are never recorded.
- **Remember faces and names**: each face gets a lasting number, the app learns names it hears said nearby, alerts when someone comes back, and has a People screen (More → People).
- **Shared face list** across the owner's own cameras, so a person recognized at one location is recognized at the other.
- Keeps tracking people when they're briefly hidden, for example behind a car.
- Works with outside video feeds: USB cameras on USB-C iPads, MJPEG and HLS network cameras, or another phone running the app.
- **Sport mode** for tennis and pickleball, with nothing to set up: finds the court, tells the sport, follows the players, names strokes, and tracks the ball. Ball speed, path, landing, in or out, replies, a heat map of every ball with its spread, and each rally rebuilt in 3D on a court you can turn. How it's checked: `scripts/ball-test` (made-up rallies with known answers, or real clips) and the `Ball check` workflow (push to the `ball-check` branch), which also runs the ball model and photographs the map.
- **Tennis mode** (the racket button): pick Practice or Match and everything sets itself. It opens its own camera (`TennisCamera`): 1080p at 60 or the best the device has, the fastest shutter the light allows, the lens that fits, sound, recording and the sport layers. The security side is parked, not changed (`DetectionEngine.park`/`unpark`, `LayerRegistry.lend`/`giveBack`). The first Practice runs a spoken, guided setup that films two exact 2-minute clips, behind and facing. Clips live in `Documents/Tennis` with a JSON file each (angle, date, height, tape, camera settings, when the phone was talking). The wall analysis plugs in by setting `ClipAnalysis.analyser` at launch; clips it hasn't seen, old ones included, then run by themselves. Checks: `scripts/tennis-test` (the whole setup played through in code; real files filmed, interrupted and joined on a Mac).

## How it's built

No Mac is involved. Every push to `main` runs `.github/workflows/ios.yml` on a GitHub macOS runner, which generates the Xcode project with XcodeGen (`project.yml`), signs it with profiles fetched from App Store Connect by name, uploads to TestFlight, and waits until App Store Connect confirms the build is in beta testing.

Source is in `Sources/MotionSentry/`. Main screen: `ContentView.swift`, `CameraScreen.swift`. Pipeline: `DetectionEngine.swift`. All layers: `LayerCatalog.swift`. Downloaded models: `ModelStore.swift` (files in `Models/`).

Requires iOS/iPadOS 17 or later.
