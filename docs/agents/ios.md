# iOS notes

## iOS scene lifecycle and iPhone Duo

The iOS runner uses the UIScene lifecycle (`UIApplicationSceneManifest` with `SceneDelegate`), which the iOS 27 SDK requires for an app to launch. UIKit no longer calls `application(_:didFinishLaunchingWithOptions:)` with a URL, `application(_:open:options:)`, or `applicationDidEnterBackground`/`WillEnterForeground`. Register plugins and method channels in `AppDelegate.didInitializeImplicitFlutterEngine`, and handle URL opens and background/foreground in the `FlutterSceneLifeCycleDelegate` extension on `AppDelegate`.

iPhone Duo layout facts (iOS 27.1 simulator, hinge moved through Device Hub): the outer display is 466×678 pt and turns to 678×466; the inner display is 951×669 pt open wide and 669×951 turned upright. iOS 27.1 draws a **vertical bar** down one edge: a strip 84 pt wide that holds the camera, the status cluster (174 pt tall, 264 pt while a Live Activity shows in it), and, in native apps, the navigation and tab bar items. It runs down the right of the outer display in portrait (safe area right 84, bottom 34, top 0), down whichever side has the camera in landscape, and down the right of the inner display held wide; the inner display held upright has none (top 82, bottom 34). The fold is a 40 pt band (455.5–495.5 on either axis), reported flat when open and half-opened at Partially Open. The inner display's corners are rounded 55 pt; the outer display's 59 pt on the side away from the hinge and 8 pt beside it. Held wide, the inner display's safe area leaves its top-left corner bare on both sides (top 0, left 0), as does the outer display's far top corner when turned on its side. Propped up, the keyboard covers the whole bottom page: its inset reaches the top of the fold. Opening or closing the device moves the app to the other display and dismisses the keyboard. Native code reports the bar's item column (`UIView.edgeInsets(for: .bar(onEdge:extent: 44))`), the fold (`reservedRegions(kind: .division)`), and the window's corner radii (a hidden view with `containerConcentric` corners) over `xyz.depollsoft.monkeyssh/display_features` (`MainFlutterViewController`, `PlatformDisplayFeaturesController`); the reader is compiled only with the iOS 27.1 SDK (`#if canImport(UIKit, _version: 9127.0.85)`). Screens read the bar from `SystemVerticalBarScope` and fold layouts from `resolveDisplayFold(MediaQuery.of(context))`:
- Wrap a screen's `AppBar` in `VerticalBarAppBar`; with a vertical bar its Back button and actions move into the bar and only the title stays across the top. When the bar runs short (keyboard up, Live Activity showing), the actions farthest from the thumb fold into a menu key, and with one key left Back folds in too; icon buttons, button-style actions, Back/Close and popup menus convert, other widgets stay as keys. Home and the connection screen lay out their own rails (`VerticalBarRail`, `VerticalBarTabs`).
- A native chat's prompt rail (`AcpPromptRail`: one dot per sent message, dragged to pick one, over a line that jumps to the latest) stands in the bar between Back and the trailing keys. While a chat shows, `resolveTerminalVerticalBarCapacity` folds Files, then the extra keys key, into the menu until `AcpPromptRail.minHeight` (70 pt) is free, which happens only with the outer display on its side under a Live Activity. Back, the menu and the keyboard key never fold for it. Without that room (the keyboard covers the bar) it stands in the transcript's 12 pt right margin, where only a drag moves it so taps reach the text; the line takes taps in both places. In the bar, or in a wide window's gutter, it fades while the chat is not scrolling, no further than 3:1 contrast, and still takes touches; in the margin it goes away once the chat is back at the latest.
- Open every modal bottom sheet with `useSafeArea: true` (a test enforces it). A sheet is at most 640 pt wide, so on the inner display it stops short of the bar; without the flag its content still pads by the bar's inset, and it does not line up with sheets that set it.
- Give a Scaffold body side insets (`SafeArea(top: false, bottom: false)`) unless its scroll view already applies them; explicit list or form padding replaces the inset and puts content under the status cluster.
- `PlatformDisplayFeaturesMediaQuery` widens `MediaQuery` padding around a corner the safe area leaves bare to `radius × (1 − 1/√2)` on both edges (16 pt for the inner display; `resolveDisplayCornerPadding`), so content that keeps to the padding clears the curve. Content placed at fixed window coordinates does not.
- The system keyboard spans the whole outer display and covers the bottom of the bar; rails that hold keys end above it (`resolveVerticalBarColumn`).
- Android foldables report folds through the engine; widget tests simulate one with `tester.view.displayFeatures` and a bar with `SystemVerticalBarScope`.

To test a fold layout without moving the simulator's hinge, inject the fold with `PlatformDisplayFeaturesController.debugSetState` from a scratch entry point.

## iOS provisioning profiles after capability changes

After enabling a new App ID capability in the Apple Developer portal (e.g. Access WiFi Information, Push Notifications, App Groups), the existing provisioning profiles in the match git repo are stale — they don't include the new entitlement, so signing with the new entitlements file in `ios/Runner/Runner.entitlements` will fail.

The same applies after adding an app extension target: its bundle ID needs a profile before any signed build. `regenerate_profiles` registers missing extension bundle IDs (via the App Store Connect API) before running match.

Refresh once via the **Regenerate iOS Provisioning Profiles** GitHub Actions workflow (`workflow_dispatch`), or run locally:

```bash
cd ios
bundle exec fastlane regenerate_profiles            # both Private + Production
bundle exec fastlane regenerate_profiles scheme:Private
```

For Firebase App Distribution, select `profile-type: adhoc` in that workflow,
or run `bundle exec fastlane regenerate_profiles scheme:Private type:adhoc`.
The default `appstore` profile type is for TestFlight and App Store builds.
Preview distribution intentionally uses readonly match profiles; refresh them
through this maintenance workflow when required.

Local Xcode builds with automatic signing pick up the new entitlement on next build without any extra step (Xcode regenerates dev profiles via the developer portal automatically).
