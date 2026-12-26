# Store assets

## Store assets, screenshots, and demo videos

Store listing **copy** lives under `ios/fastlane/metadata-*` and `android/fastlane/metadata-*` and stays in git. Keep production and private/beta copy aligned while preserving their distinct app names and beta wording. Validate text limits with:

```bash
python3 scripts/validate_app_store_metadata.py
python3 scripts/validate_play_store_metadata.py
```

Regenerated store **media** (screenshots, App Previews, demo videos) is not committed. Publish it with `scripts/store_assets.sh publish` to the rolling `store-assets` GitHub Release; CI re-hosts the archive as Actions artifacts and Sync Store Metadata / production releases download it before Fastlane upload. Restore locally with `scripts/store_assets.sh download`.

`store/scenes.json` holds the headline and detail of every screenshot page and video scene. `docs/store-assets-prompt.md` describes the pitch, the eight scenes, the voice (fun and a little edgy, plain benefit under the joke) and how the capture works. Read it before changing listing copy or media.

```bash
python3 scripts/generate_store_screenshots.py [ios|android|both|<target>] [--scene NAME] [--render-only]
python3 scripts/generate_store_demo_videos.py [ios|android|both|<target>] [--compose-only]
```

- Everything inside a device frame is the real app on a simulator, an emulator or, for the Mac pages, the capture host, over a private local SSH server and MonkeyMux workspace with live Claude Code, Codex, Copilot CLI and OpenCode chats (`scripts/store_demo_workspace.py`). A capture must fail rather than fall back to a mockup. Do not add fixtures, redaction or capture flags to `lib/` beyond `lib/app/store_capture.dart`.
- `scripts/render_store_screenshots.swift` draws the frame, headline, mascot and notes around the capture. Notes find their target by the text the app reported, so do not hard-code positions.
- The demo workspace has its own `XDG_RUNTIME_DIR`. Without it, a capture shares `~/.monkeyssh/run` with the developer's own MonkeyMux workspaces and can change their settings.
- iPhone Duo pages come from the iPhone Duo simulator. The generator moves the hinge with `hingectl` from the user-level iphone-duo-simulator skill (`STORE_SCREENSHOT_DUO_HINGECTL`, default `~/.agents/skills/iphone-duo-simulator/scripts/hingectl`), which needs no Accessibility permission and works while the Mac's screen is locked. Without it, the generator presses Device Hub's buttons through an Accessibility helper (`STORE_SCREENSHOT_AX_HELPER`, default `~/Library/Application Support/SimAXHelper/ax.py`), which needs Device Hub running and the screen unlocked; set `STORE_SCREENSHOT_DUO_HINGECTL` empty to use that path.
- The Mac app draws its own window into a picture (`_drawMacWindow`; the debug-only `macos/Runner/StoreCapturePlugin.swift` adds web pages), so the screen can be locked. It runs under its own bundle ID, which keeps it away from an installed MonkeySSH, with an in-memory keychain. `both` includes the Mac; `ios` does not. Only a production release uploads the Mac pages.
- Only a scene that is entirely Pro-only gets a Pro badge (`"pro": true`). One native chat at a time is free, so chat scenes stay unbadged.
- `scripts/render_store_film.swift` draws the same look over the video recordings, and `scripts/render_store_music.swift` synthesizes their music. Scenes are cut to its beat (`VIDEO_SCENES` in `scripts/store_media.py`), and nothing cross-fades.
- App Store Connect accepts App Previews only at the exact slot size (iPhone 886x1920, iPad 1200x1600), 15 to 30 seconds long, with an audio track. App Review rejects a device frame or a margin around the recording, so previews stay full screen with overlays. The Google Play promo is uploaded to YouTube by hand.

Publish with `./scripts/store_assets.sh publish --generate all --platform both --sync`. For a guided end-to-end release (copy, media and optional ship), use the repo skill `/prepare-release` (`.agents/skills/prepare-release/SKILL.md`).
