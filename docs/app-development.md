# MonkeySSH app development

## Screens and input

Follow [the design system](../DESIGN.md). The app's Material and Cupertino
packages have their own widget types. A dependency using Flutter's SDK Material
library won't see the app's theme, which is why we vendor `flutter_markdown_plus`.

- Give `MenuAnchor` a `childFocusNode: TerminalMenuStyles.anchorFocusNode` so
  opening the menu keeps the mobile keyboard up.
- Set `useSafeArea: true` on every modal bottom sheet. For a Scaffold body, use
  `SafeArea(top: false, bottom: false)` unless the scroll view already applies
  the side insets. Explicit list padding replaces those insets.
- Wrap a screen's `AppBar` in `VerticalBarAppBar`. It moves Back and actions to
  the system bar and handles overflow. Home and the connection screen use
  `VerticalBarRail` and `VerticalBarTabs` directly.
- Read the bar from [SystemVerticalBarScope](../lib/presentation/widgets/system_vertical_bar.dart)
  and the fold from [resolveDisplayFold](../lib/presentation/widgets/display_fold.dart)
  with `MediaQuery.of(context)`. Follow MediaQuery padding around rounded
  corners. Use `resolveVerticalBarColumn` to keep keys above the keyboard.
- Reserve space for `AcpPromptRail` with `resolveTerminalVerticalBarCapacity`.
  Files and extra keys can move into the menu. Keep Back, menu and keyboard
  available. If space runs out, use the transcript margin and let taps through
  to the text except on the jump-to-latest control.

### Testing foldable layouts

Use `tester.view.displayFeatures` for the fold and `SystemVerticalBarScope` for
the bar in widget tests. See the [fold](../test/presentation/widgets/display_fold_cases.dart)
and [bar](../test/presentation/widgets/system_vertical_bar_cases.dart) cases.
A scratch entry point can inject a fold with
`PlatformDisplayFeaturesController.debugSetState`.

These iPhone Duo measurements from the iOS 27.1 simulator are useful for test
fixtures. Use the device's values at runtime.

| Display | Size in points | Edge cases |
| --- | --- | --- |
| Outer | 466 × 678 or 678 × 466 | 84 pt bar on the camera side. The keyboard covers the bottom of the bar. |
| Inner wide | 951 × 669 | Bar on the right. The top-left corner needs extra padding. |
| Inner upright | 669 × 951 | No bar. The top inset is 82 pt. |

The 40 pt fold spans 455.5–495.5 pt on the long axis of the inner display.
When propped up, the keyboard takes the whole bottom page. Opening or closing
the phone dismisses it. Check the short bar in outer landscape with a Live
Activity, which expands the status cluster from 174 to 264 pt.

## Battery and streaming

[UserEngagementMonitor](../lib/domain/services/user_engagement.dart) distinguishes
`interacting`, `watching` and `away`. Watching must look as smooth as interacting.
Tests start at `interacting` until they start the monitor or set its `level`.

- Poll with `EngagementTimer`. It shares wakeups and stops off screen unless
  given an `away` interval. Use `untouched` only when results are invisible
  until the next touch, such as clipboard checks. Text fields should call
  `recordInteraction()` for system keyboard input.
- Wrap previews in `ConnectionPreviewViewer` and MonkeyMux window lists in
  `WindowTitleViewer`. Count viewers in widgets. Riverpod drops dependencies
  on rebuild, which would repeatedly toggle host subscriptions.
  Without a `WindowTitleViewer`, MonkeyMux sends the active window's title only
  every five seconds while the collapsed bar does not depend on it
  (`TmuxWindow.handleIgnoresPaneTitle`). Anything else that shows that title
  needs a viewer too.
- Put long-running animations inside `RepaintBoundary`, pause them when
  covered or folded away, and use `CursorBlock` for blinking cursors.
  Limit rebuilds to the changing title or message. `WidgetMemo` reuses unchanged
  widgets and `AcpMarkdownBody` keeps completed paragraphs while text streams.
  Title changes alone must leave `SshSession.metadataRevision` unchanged.
- MonkeyMux can batch hidden [terminal](../remote/monkeymux/attach_pace.go) and
  [chat](../remote/monkeymux/acp_stream_pace.go) output. Deliver visible streams,
  terminal queries, bells, notifications, replies and permission requests immediately.
- Limit Android background wake locks to active transfers and periodic connection
  checks. Release them between checks.

## Diagnostics and telemetry

- Use `DiagnosticsLogService.instance` or `diagnosticsLogServiceProvider` for
  the in-memory diagnostics log. Users can copy it from Settings. Use short
  event names and primitive fields. For tmux control mode record only the
  marker category, counts and timing. Even a single raw line can expose a path
  or command.
- Keep Analytics and Crashlytics opt-in behind `FLUTTY_FIREBASE_ENABLED`.
  Use `telemetryServiceProvider` with allowlisted events and coarse primitive
  parameters. Failures must never block the app, opt-out or deletion of unsent
  reports. CI supplies [Firebase configs](deployment.md#firebase-analytics-and-crash-reporting).
  Keep those files out of Git.
- Leave install attribution to Firebase. Keep `AdServices.framework` linked to
  the iOS Runner for Apple Ads attribution.
- Keep [rating requests](../lib/domain/services/app_review_prompt_service.dart)
  conservative. Use the system sheet without a sentiment prompt.
  `review_prompt_requested` counts requests. The OS decides whether to show it.

## iOS lifecycle and signing

Register plugins and channels in `AppDelegate.didInitializeImplicitFlutterEngine`.
Handle URL opens and foreground/background transitions in the
`FlutterSceneLifeCycleDelegate` extension in [AppDelegate.swift](../ios/Runner/AppDelegate.swift).

After changing App ID capabilities or adding an extension, refresh the shared
profiles with [Regenerate iOS Provisioning Profiles](../.github/workflows/regenerate-ios-profiles.yml).
Choose `adhoc` for Firebase App Distribution and `appstore` for TestFlight
and the App Store. Preview builds use read-only profiles. The
[Fastlane lane](deployment.md#fastlane-match-ios-certificates) registers
missing extension IDs before running match. Local automatic signing handles
development profiles separately.
