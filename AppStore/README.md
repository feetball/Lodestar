# App Store assets

`metadata-en-US.json` holds the App Store listing text (name, subtitle, description, keywords, URLs,
categories); `Screenshots/` holds the App Store screenshots, already sized and flattened (no alpha channel) for
App Store Connect:

- **iPhone 6.9-inch** (1320 × 2868, iPhone 17 Pro Max Simulator)
- **iPhone 6.3-inch** (1206 × 2622, iPhone 17 Pro Simulator)
- **Apple Watch** (422 × 514, Apple Watch Ultra 3 Simulator), which App Store Connect asks for because the app has a
  watch app

Upload each folder in file-name order.

They are taken by the **Store screenshots** workflow (`.github/workflows/screenshots.yml`; it runs on a push to the
`store-screenshots` branch or by hand), which builds a Debug app and photographs the shots of
`Tools/store/shots-iphone.txt` and `Tools/store/shots-watch.txt` with the review's capture scripts. The iPhone app runs in
screenshot mode (`Lodestar/App/ScreenshotMode.swift`): the Grand Canyon on a moonless July night, with a fixed camera
pointing so the Aim screen shows real guidance. The watch's Aim page is fed a made-up aim message by its review mode
(`view=aim` in `LodestarWatch/WatchReviewMode.swift`), since no iPhone aims in the Simulator. The workflow takes more
shots than the store needs; the set is chosen by eye, flattened (the Simulator's pictures have an alpha channel) and
copied here. `Tools/capture_screenshots.sh` does the 1.0 set on a Mac.

The app icon is not uploaded separately; App Store Connect takes it from the build.

`whats_new` is the What's New text of the version being submitted (1.0.1: the Aim screen's panels can be hidden).
Version 1.0 had none. Replace it for every update; App Store Connect asks for it on each new version.
