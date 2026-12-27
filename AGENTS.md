# flowstate

- Check every new feature, control and option against the five questions in the [north star](docs/north-star.md). Remove what fails them.
- Treat the [seven required RAW cameras](README.md#required-raw-cameras) as the camera support scope. Pause model-specific work on other bodies. Preserve general format support and historical measurements. A passing file from a related model or a different compression mode does not verify a target.
- Start every RAW parity iteration with the [rendering loop references](docs/reference-rendering.md#references-for-every-rendering-loop). Keep untouched import, controlled neutral and Develop results separate. [Reuse the dedicated SilvergrainReference catalogue](docs/reference-rendering.md#reuse-the-silvergrain-catalogue) and leave it open between batches.
- Use Zig for new application logic. Keep platform services at the native boundary. Run `Scripts/zig.sh test` and package with `Scripts/package.sh`.
- Check a new setting or tool with Copy, Paste, Sync, Auto Sync, presets, snapshots, virtual copies, Undo, Escape, another photo, a lost drive, switching apps and quitting. Auto Sync sends only what changed. A dialogue uses the edits shown when it is confirmed.
- Test clicks, keys and menus through real events, not by calling the function behind them.
- When a mistake gets past you, fix it and make it fail earlier next time: rule it out in the code, or add a quick test. Write a rule here only when neither works.
- Record a decision and its reason in the docs or the GitHub issue it belongs to.
- When changing features, shortcuts, setup or availability, update the affected README, website copy, roadmap and GitHub issues in the same change. Distinguish shipped behaviour from planned work.
- Add every change that people will notice to **Unreleased** in [CHANGELOG.md](CHANGELOG.md), grouped as in [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). To release, move it under a version and date, set the same version in `Scripts/host.sh`, push the tag once CI passes and run `Scripts/release.sh vX.Y.Z`. It attaches the packaged app.
- After visible app changes, run `Scripts/screenshots.sh`, inspect both captures and refresh the shared assets when the pictured UI changes. Follow [the capture guide](docs/screenshots.md). Keep personal photographs, catalogue data, paths and presets out of public assets.
- Check website changes on laptop, short, tablet and phone viewports. Verify both workspace choices, full-size links and build steps. Publish site changes when authorised and verify the live assets.
- On Paul's development Mac, update the installed app with `Scripts/install.sh` after local tests pass for an app change. Leave running sessions and user data intact.
- Never take the front window while someone is using the Mac. Start the app for tests and captures with `FLOWSTATE_BACKGROUND=1`, which keeps its window at the back and leaves the Dock alone. Always set `FLOWSTATE_HOME` to a disposable folder with it, or the app opens the real catalogue and settings. Work that needs the front window waits until the Mac has been idle for five minutes.
- Track the flowstate processes you start during testing. Close them as soon as their checks finish, remove disposable catalogues and verify cleanup. Preserve any instances the user started.
