# GNotch

The Gears notch app for macOS: a deep-work timer with intensity log and heatmap, clipboard history with Ubuntu-style screenshots, and a vision board. Formerly "DeepWork Tracker".

## Status
<!-- gears:status: read by the GearsOS dashboard. Update it at the end of any session that changes where this project stands. -->
- **Stage:** v0.6.0 (macOS) with unreleased work: timer with drift tracker, place tags, heatmap, clipboard with Ubuntu-style screenshots, vision board, today's timeline, Text to .md; plus the question queue in the notch (yes/no cards from `questions.json`, ⌃⌥Q), default answers (a countdown on each question, applied on its `autoOn` day, an Apple Reminder the evening before), Recordatorios (a few silent reminders a night, a quiet stretch, the next calendar event), the keep-awake card (a real `caffeinate` on and off from the cup, 2/6/10 h, and a Fri–Sun schedule) and the automatic deep-work log (blocks inferred from chat and commit activity). Ubuntu: GNOME Shell extension 0.6.3 in `linux/gnome-extension` (timer, clipboard, vision board; not the questions, reminders or keep-awake).
- **Gate:** in-use
- **Next:** Check by hand that the evening Apple Reminder for default answers reaches the iPhone. Try GNOME 0.6.3 on Ubuntu (.deb install too). Per-app sound mute is in progress on a separate branch.
- **Updated:** 2026-12-08
<!-- /gears:status -->

## Part of GearsOS
GearsOS is the author's personal project hub (registry id `gnotch`).
- Connects to: `gears-hud-wearos`: planned companion (start/stop from the watch, share `sessions.json`; see the README roadmap). `gearsos`: deep-work blocks are a stats source for Gears.

## Working here
- Read [README.md](README.md) first: features, data format, source layout, roadmap. Add each release to [CHANGELOG.md](CHANGELOG.md).
- Swift package, macOS 14+. Build `./scripts/build-app.sh`; install and relaunch with `./scripts/build-app.sh --install`.
- Ubuntu version: [linux/gnome-extension/README.md](linux/gnome-extension/README.md). Logic tests: `node --test linux/gnome-extension/test/core.test.mjs`. It must keep writing dates without milliseconds (the Mac decoder rejects them). Read the GNOME-version pitfalls in its README before touching the UI (scroll views, images, re-rendering).
- Check UI changes without touching real data: `swift build -c release && GNOTCH_SNAPSHOT=/tmp/gnotch-shots .build/release/GNotch`. README screenshots in `docs/` are crops of those snapshots. (`scripts/screenshots.sh` is unrelated: it changes the user's macOS screenshot settings, so don't run it.)
- User data lives outside the repo in `~/Library/Application Support/GNotch/`. Never commit it, never break the `sessions.json` format (other clients will read it), and keep the migration from DeepWork Tracker working.
- The clipboard skips password managers and concealed items. Keep it that way.
- Public repository: nothing private goes in it (no personal data, real names, keys or private notes). Personal notes and journals live in the private DIY_apps repo, not here.
