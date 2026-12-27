# Store assets

For a full release walkthrough use the agent skill `/prepare-release` (`.agents/skills/prepare-release/SKILL.md`). This page covers the screenshots, videos and listing copy.

## The pitch

The listing is for people who run coding agents and are not always at their desk. It should be fun and just a little edgy: the headline makes the joke, and the plain line under it says what you get. The mascot looks over every device, with a pair of characters for eyes. Do not use em dashes, rankings, prices, invented numbers or testimonials, or jokes at the expense of other tools.

[`store/scenes.json`](../store/scenes.json) is the source of the headline and detail on every screenshot page and in the videos. It has eight scenes, and the first three matter most because App Store search shows only those.

| Scene | Shows |
| --- | --- |
| `chat` | A finished native chat: the request, the tool calls and the answer |
| `approval` | An agent that waits for permission to deploy |
| `handoff` | A Claude Code chat that gave Codex a review, and what came back |
| `windows` | The window list with the state of each agent |
| `home` | The home screen with a waiting request and the way back into the last chat |
| `preview` | The project's dev server in the in-app browser, over SSH |
| `terminal` | Vim with the extra keys, which a Mac does not need |
| `trust` | SSH keys, with what the app does not do |

`headline` and `detail` are the copy; `{device}` becomes phone, iPad, tablet or Mac. A `mac` object in a scene replaces fields on the Mac page, for jokes about beds and missing keys that only work on a phone. `eyes` and `ground` set the mascot's eyes and the background. `duoPose` is how the iPhone Duo is held. `shows` is text the app has to display, which `scripts/validate_store_screenshots.py` looks for. Set `"pro": true` only for a scene that is entirely Pro-only; it adds a badge.

## How the media is made

Everything inside a device frame is the real app. `scripts/store_demo_workspace.py` starts a private `sshd` and a MonkeyMux workspace, copies the small shop in `tool/store_demo_project`, and gives real agents real work on it: Claude Code finds and fixes a planted bug, a second Claude Code chat asks to deploy, a third runs a load test, a fourth has Codex review the fix as its subagent, and Codex, Copilot CLI and OpenCode answer questions. `tool/store_screenshot_app.dart` runs the normal app with seeded hosts and keys and taps its way to each scene. The workspace has its own `XDG_RUNTIME_DIR`, so a capture never touches the MonkeyMux workspaces or settings of the person running it. If the workspace cannot start, the capture fails. Do not replace it with mockups.

Confine app-side capture code to [`lib/app/store_capture.dart`](../lib/app/store_capture.dart).
Don't add fixtures, redaction or capture flags elsewhere in the app.

The app sends the position of every label and keyed widget with each capture. `scripts/render_store_screenshots.swift` then draws the page: the device frame, the headline, the mascot, and the notes that point at parts of the app. Notes look up their target by text, so they follow layout changes, and rendering fails when a target is gone. The iPad runs with larger system text (`ios_text_size`), because the app would look tiny on a store page otherwise.

```bash
python3 -m pip install Pillow
python3 scripts/generate_store_screenshots.py --check-environment
python3 scripts/generate_store_screenshots.py both
python3 scripts/generate_store_demo_videos.py both
```

- One device: `generate_store_screenshots.py ios_ipad`. One scene: add `--scene approval`.
- After a change to `store/scenes.json` or the renderer, `--render-only` redraws the pages from the last captures (`build/store-screenshots/raw/`) in seconds. For videos, use `--compose-only`.
- `--feature-graphic` draws the Google Play banner from the last Android phone capture. Unlike the rest, it is in git, so commit it.
- The capture host needs `claude`, `codex`, `copilot` and `opencode`, signed in. The scripts never install or update them, and they delete the chats they started afterwards. OpenCode keeps its chats in a database, so those stay.
- Set `ANDROID_SERIAL` to a dedicated emulator when other projects are running. The capture fails rather than saving another app's screen.
- `STORE_SCREENSHOT_IOS_PHONE_SIMULATOR`, `STORE_SCREENSHOT_IOS_IPAD_SIMULATOR` and `STORE_SCREENSHOT_IOS_DUO_SIMULATOR` pick simulators by name.
- The Mac captures run on the capture host itself, in a window that draws its own picture at three pixels per point. So they work with the screen locked and on any display, and need no permission to record the screen. A debug-only plugin (`macos/Runner/StoreCapturePlugin.swift`) sizes the window and adds the web page, which Flutter cannot draw. The app runs under its own bundle ID, away from the data and keychain of an installed MonkeySSH.

### iPhone Duo capture

Use the real iPhone Duo simulator. Move its hinge with `hingectl` or Device Hub.
A resized window or an injected fold cannot stand in for the device.

The [screenshot generator](../scripts/generate_store_screenshots.py) uses
`~/.agents/skills/iphone-duo-simulator/scripts/hingectl` by default. Set
`STORE_SCREENSHOT_DUO_HINGECTL` to point to another copy. This works with
the screen locked and requires no Accessibility permission.

If the default tool is missing or you set `STORE_SCREENSHOT_DUO_HINGECTL` to
an empty string, keep Device Hub running and the Mac unlocked. This path uses
the Accessibility helper at `~/Library/Application Support/SimAXHelper/ax.py`
(override with `STORE_SCREENSHOT_AX_HELPER`).

## Videos

Each device is recorded once, through six of the scenes, and every video is cut from that recording. Videos look like the screenshots: the same grounds, headlines, mascot, and notes with a pointer. Their copy comes from `store/scenes.json`, and the notes are in `scripts/render_store_film.swift`.

- App Store app previews show the app full screen, at the exact size of their slot (iPhone 886x1920, iPad 1200x1600). The words are on a card in front of it. App Review rejects previews with a device or a margin around the recording, so do not frame them. App Store Connect also refuses other sizes and files without audio.
- The Google Play promo is a 1920x1080 page around the recording. Google Play hosts no videos, so upload it to YouTube and set the URL in Play Console.
- The portrait versions are for ads. They and the promo end on the app's name.

Nothing cross-fades. At the end of a scene the notes and the mascot leave, the next ground grows over the old headline, and only then does the new headline come in.

### Timing and music

`scripts/render_store_music.swift` writes the track from scratch, so there is nothing to license. It runs at 126 beats a minute, and `VIDEO_SCENES` in `scripts/store_media.py` gives each scene its length in beats and the beat its last tap lands on. The build-up runs until the deploy is approved, and the drop is the tap on Yes. The second drop is the Enter that leaves Vim.

`_runVideoDemoScenes` in `tool/store_screenshot_app.dart` drives the app and reports what it does. `_clip` marks the usable part of a scene, `_beat` asks for the notes of a moment and sends the widget positions they point at, and every tap is reported as it lands. The app also flashes magenta once, before the first scene, so the script can match the recording to those reports. Give each scene a second more than it needs on both sides: the script cuts it to length, and records again when it is too short.

The App Store shows the frame at second 5 until a preview plays, so the first scene lasts longer than that. Copy must not use rankings, calls to action, prices, or dates, which both stores refuse.

## Check and publish

```bash
python3 scripts/validate_app_store_metadata.py both
python3 scripts/validate_play_store_metadata.py both
python3 scripts/validate_store_screenshots.py both
python3 scripts/validate_store_demo_videos.py all
```

Look at every page as well. The validators read the text on the pages; they do not notice a note that covers something. Watch the videos with sound.

Do not commit screenshots, App Previews or demo videos. Publish them with `scripts/store_assets.sh publish` (add `--sync` to update the live listings), and CI restores them from the rolling `store-assets` release. Listing copy and feature graphics stay in git. Keep the production and beta listings aligned while preserving their names and the beta wording.

## Asset locations

| Store | Location |
| --- | --- |
| App Store metadata | `ios/fastlane/metadata-production` and `ios/fastlane/metadata-private` |
| App Store App Preview videos | `ios/fastlane/app-previews/en-US` (iphone_67_1.mov 886x1920, ipad_pro_3gen_129_1.mov 1200x1600) |
| App Store screenshots | `ios/fastlane/screenshots/en-US` for iPhone, iPhone Duo and iPad, `macos/fastlane/screenshots/en-US` for the Mac (2880x1800) |
| Google Play preview (YouTube source) | `store/demo-videos/google-play` (landscape 1920x1080) |
| Portrait ad/marketing videos | `store/demo-videos/ads` |
| Play Store metadata | `android/fastlane/metadata-production/android/en-US` and `android/fastlane/metadata-private/android/en-US` |
| Play Store screenshots | `android/fastlane/metadata-*/android/en-US/images/{phoneScreenshots,sevenInchScreenshots,tenInchScreenshots}` |
| Play Store feature graphic | `android/fastlane/metadata-*/android/en-US/images/featureGraphic.png` |
| Play Store icon source | `assets/icons/monkeyssh_icon*.png` |

Store metadata syncs automatically on pushes to `main` that touch these assets. You can also run the **Sync Store Metadata** workflow manually to sync either platform and either app listing without shipping a new build. The Mac listing has no sync of its own: a production release uploads its copy and screenshots with the app.
