---
name: MonkeySSH
description: The mobile SSH workspace for agentic coding — a quiet, dark terminal-native control surface.
colors:
  accent-teal: "#14756C"
  accent-teal-soft: "#58A38C"
  bg: "#0D0D12"
  surface: "#16161D"
  card: "#1C1C26"
  border: "#2A2A3A"
  ink: "#F0F0F5"
  ink-muted: "#A3A3B3"
  on-accent: "#FFFFFF"
  error: "#FF4757"
  warning: "#FFBE00"
  on-accent-soft: "#000000"
  accent-text: "#439189"
  nav-indicator: "#162429"
  primary-container: "#1B282F"
  on-primary-container: "#529893"
  error-container: "#3A222D"
  on-error-container: "#FB707D"
  tertiary-container: "#3A3221"
  on-tertiary-container: "#FBCA3B"
  bg-light: "#F8F9FC"
  surface-light: "#FFFFFF"
  border-light: "#E8E8EF"
  recessed-light: "#EEF0F6"
  ink-muted-light: "#5D6170"
typography:
  display:
    fontFamily: "JetBrains Mono, ui-monospace, monospace"
    fontSize: "23px"
    fontWeight: 600
    lineHeight: 1.15
    letterSpacing: "-0.5px"
  headline:
    fontFamily: "Inter, system-ui, sans-serif"
    fontSize: "32px"
    fontWeight: 700
    lineHeight: 1.1
    letterSpacing: "-0.5px"
  title:
    fontFamily: "Inter, system-ui, sans-serif"
    fontSize: "18px"
    fontWeight: 600
    lineHeight: 1.2
    letterSpacing: "normal"
  body:
    fontFamily: "Inter, system-ui, sans-serif"
    fontSize: "16px"
    fontWeight: 400
    lineHeight: 1.5
    letterSpacing: "normal"
  label:
    fontFamily: "Inter, system-ui, sans-serif"
    fontSize: "14px"
    fontWeight: 600
    lineHeight: 1.2
    letterSpacing: "normal"
  button:
    fontFamily: "Inter, system-ui, sans-serif"
    fontSize: "15px"
    fontWeight: 600
  button-outline:
    fontFamily: "Inter, system-ui, sans-serif"
    fontSize: "15px"
    fontWeight: 500
  mono:
    fontFamily: "JetBrains Mono, ui-monospace, monospace"
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.4
    letterSpacing: "normal"
rounded:
  sm: "8px"
  md: "12px"
  lg: "16px"
  xl: "20px"
spacing:
  xs: "4px"
  sm: "8px"
  md: "16px"
  lg: "24px"
  xl: "32px"
components:
  button-primary:
    backgroundColor: "{colors.accent-teal}"
    textColor: "{colors.on-accent}"
    rounded: "{rounded.md}"
    padding: "16px 24px"
    typography: "{typography.button}"
  button-outline:
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
    padding: "16px 24px"
    typography: "{typography.button-outline}"
  button-text:
    textColor: "{colors.accent-text}"
    padding: "12px 16px"
    typography: "{typography.label}"
  card:
    backgroundColor: "{colors.card}"
    textColor: "{colors.ink}"
    rounded: "{rounded.lg}"
    padding: "16px"
  input:
    backgroundColor: "{colors.card}"
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
    padding: "16px"
  chip:
    backgroundColor: "{colors.card}"
    textColor: "{colors.ink}"
    rounded: "{rounded.sm}"
    padding: "6px 12px"
  chip-selected:
    backgroundColor: "{colors.accent-teal-soft}"
    textColor: "{colors.on-accent-soft}"
    rounded: "{rounded.sm}"
    padding: "6px 12px"
  field-group:
    backgroundColor: "{colors.card}"
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
  nav-indicator:
    backgroundColor: "{colors.nav-indicator}"
    textColor: "{colors.on-primary-container}"
    rounded: "{rounded.md}"
  sidebar-selected:
    backgroundColor: "{colors.primary-container}"
    textColor: "{colors.on-primary-container}"
    rounded: "{rounded.sm}"
    padding: "10px 12px"
  request-reason:
    backgroundColor: "{colors.error-container}"
    textColor: "{colors.on-error-container}"
    padding: "2px 6px"
  list-tile:
    backgroundColor: "{colors.bg}"
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
    padding: "8px 16px"
  fab:
    backgroundColor: "{colors.accent-teal}"
    textColor: "{colors.on-accent}"
    rounded: "{rounded.lg}"
  bottom-sheet:
    backgroundColor: "{colors.surface}"
    rounded: "{rounded.xl}"
  dialog:
    backgroundColor: "{colors.surface}"
    rounded: "{rounded.xl}"
---

# Design System: MonkeySSH

## Overview

**Creative North Star: "The Quiet Terminal"**

MonkeySSH keeps the user's work in view. A developer returning to a phone can
see which host is connected, which window needs an answer and where to resume.
JetBrains Mono identifies the workspace and quotes the machine. Inter carries
the conversation, controls and explanations.

The dark shell steps from Void to Slate Surface to Raised Slate. Hairlines
separate rows and panes. A solid accent marks the primary action while a tint
keeps the current destination visible beside it. The same hierarchy works on
light surfaces and in a palette drawn from the user's terminal.

A cursor block ▮ punctuates the panel title. The brand's dry humor belongs in
the margins, such as first run, empty states and About. Host rows, permission
requests and errors stay direct.

**Key Characteristics:**
- A dark-first canvas with light and terminal-derived alternatives.
- One accent family for actions, focus and selection.
- Tonal surfaces and hairline dividers.
- JetBrains Mono for identity and machine text, Inter for reading.
- A cursor block as the recurring brand mark.
- Explicit status labels and contrast-checked foregrounds.
- Thumb-reachable controls on phones and persistent context on wider screens.

## Colors

Signal Teal gives the default palette its accent. Red and amber carry status.
The frontmatter records the default dark values unless a token ends in
`-light`. Always take the active colors from the resolved Flutter theme.

### Primary
- **Signal Teal** fills primary actions. Use `onPrimary` for the label or icon.
  Text buttons and selected tabs use the contrast-adjusted accent text.
- **Soft Teal** fills selected chips. The check and label take the more
  legible of black and white, black in the default palette.

### Neutral
- **Void** (`#0D0D12`): App background / scaffold. The deepest layer.
- **Slate Surface** (`#16161D`): Sheets, dialogs, bottom nav, app surfaces one
  step above the canvas.
- **Raised Slate** (`#1C1C26`): Cards, inputs, chips, popup menus — the raised
  content layer.
- **Hairline** (`#2A2A3A`): All 1px borders and dividers. The primary tool for
  separating layers.
- **Terminal White** (`#F0F0F5`): Primary text and active icons.
- **Muted Steel** carries secondary text, labels and resting icons. Use
  `onSurfaceVariant`. The theme checks it against the card in dark mode and
  the recessed fill in light mode, targeting 4.5:1.
- **Light surfaces** pair a cool page with white cards, pale dividers and
  recessed fills. Primary text starts at `Colors.black87` and secondary text
  starts at the opaque light variant of Muted Steel.

For recessed surfaces use `surfaceContainerLow`, `surfaceContainer` or
`surfaceContainerHigh`. They resolve to Slate Surface in dark mode and the
recessed light fill in light mode. Terminal themes blend the background toward
the foreground by 3.5% in dark mode and 6% in light mode. The floating chat
dock uses the card tone.

### Tertiary (status)
- **Alert Red** marks errors, destructive actions and requests needing an
  answer. The theme checks the red against its surface before resolving
  `onError` for solid badges.
- **Caution Amber** marks warnings and finished turns.

### Container colors
Keep the fill and its foreground together. The theme blends the accent over
the card (alpha 34/255 in dark mode and 24/255 in light mode), then adjusts
the label against that fill for 4.5:1 contrast. The three pairs apply to
terminal-derived themes as well.

| Use | Fill | Text and icons |
| --- | --- | --- |
| Selected row or active work | `primaryContainer` | `onPrimaryContainer` |
| Warning or finished turn | `tertiaryContainer` | `onTertiaryContainer` |
| Request for action or failure | `errorContainer` | `onErrorContainer` |

### Named Rules
**The One Signal Rule.** Give the primary action the solid accent.
Use tints for selected rows and active destinations so they can stay visible
alongside the action.

**The Layer-Not-Shadow Rule.** Separate surfaces with tone and a 1px hairline.
The default dark layers progress from Void to Slate Surface to Raised Slate.

**The Status-Plus-Shape Rule.** Red and Amber never carry meaning alone. Pair
every status color with an icon, label, or shape so color-blind users and
glance-readers both get the message.

## Typography

**Display Font:** JetBrains Mono (with `ui-monospace, monospace` fallback) — mono is the display voice.
**UI / Body Font:** Inter (with `system-ui, sans-serif` fallback)
**Content / Mono Font:** JetBrains Mono — terminal, code, paths, fingerprints, snippet bodies.

JetBrains Mono sets screen and panel titles, paths and endpoints.
Inter carries host names, window names and explanatory text. Keep row
names at 14–15px and weight 400, with 500 for the owner and current window.
In a request row, the title leads in Inter and the host, age and directory
follow in compact mono.

### Hierarchy
- **Display** (JetBrains Mono 600, tracking −0.5px) identifies the current
  location. Home panel titles use 23px, app bars 20px and form group titles 15px.
- **Headline** (Inter 700 at 32px or 600 at 24px) carries large headings.
- **Title** (Inter 600 at 18–20px) carries section and dialog titles.
- **Body** (Inter 400, 16px, line-height ~1.5): Primary reading text in
  Terminal White. Secondary body is 14px in Muted Steel. Cap measure at 65–75ch
  on wide screens. Agent chat transcripts cap at about 100ch instead: they mix
  prose with code, diffs and tool output, and a tablet's chat should fill most
  of its width.
- **Label** (Inter 600, 14px) suits tabs and text buttons. Filled actions use
  15px at weight 600 and outlined actions use 15px at weight 500.
- **Mono** (JetBrains Mono 400, 13px, line-height ~1.4): Terminal output, code,
  file paths, fingerprints, snippet bodies, any literal machine text.

### Named Rules
**The Mono-Display Rule.** Set route titles and panel headings in mono.
Use regular Inter for host and window names.

**The Casing Register Rule.** Use lowercase mono for panel and group headings.
Full-screen route titles keep Title Case and proper nouns keep their brand case.

**The Machine-Voice Rule.** Keep literal commands, paths and fingerprints in mono.
Use the 13px regular style as a starting point and honor the user's terminal
type settings.

**The Weight-Over-Size Rule.** Emphasize with weight (600/700) before size.
Keep headings close to the work they describe.

## Layout

Measure in Flutter logical pixels. Each surface uses the space its task needs.
Respect safe areas and reserve the hinge before sizing the two pages of a fold.

| Surface | When space allows |
| --- | --- |
| Home | At 600px wide, a 230px sidebar sits beside a centered panel up to 760px wide. A vertical system bar or book fold has its own layout. |
| Settings | At 720px wide or across a fold, keep the category list and detail visible together. Limit the reading column to 680px. |
| Files | With 820px of safe width and 440px of height, show the directory beside the open document. A vertical fold gives each its own page. |
| Terminal | At 840px of safe width, the bottom window bar becomes a collapsible sidebar (56px closed, 320px open), leaving at least 520px for the terminal. |
| Native chat | At 840px wide or across a vertical fold, show the session rail beside a standalone conversation. Embedded chat keeps its host layout. |

Use 16px side insets for form fields and 8px gaps between actions. Allow
secondary tools to move into overflow and action labels to stack at larger
text sizes. Keep labels readable as the available space changes.

## Elevation & Depth

### Shadow Vocabulary
- **Dark surfaces** use elevation 0 at rest for cards, navigation, the FAB and
  primary buttons. The floating chat dock has a stronger hairline.
- **Light surfaces** use elevation 1 for cards and bottom navigation, 2 for
  the FAB and elevated buttons. The chat dock uses two soft neutral shadows.
- **App bars and filled buttons** stay flat in both themes.

### Named Rules
**The Flat-By-Default Rule.** Dark surfaces are flat at rest.
Use the primary fill to draw attention to an action. Keep its edges crisp.

## Shapes

Use 8px corners for chips and sidebar selections, 12px for field groups,
buttons and the bottom navigation indicator, and 16px for cards and the FAB.
Sheets round their top corners at 20px. Dialogs round all four. A compact
status pill pairs its label with an icon.

## Components

### Buttons
- Filled and outlined buttons share 12px corners and 24×16px padding.
  Pair the primary fill with its on-color. Outlined actions use the main ink
  and a 1.5px hairline. Text actions use the adjusted accent and 16×12px padding.
- `AdaptiveButtonRow` gives each button equal width while all labels fit.
  Otherwise the actions stack at full width. Keep keyboard focus visible.

### Chips
Use Raised Slate, a hairline border, 8px corners and a 13px Inter label at
weight 500. Selected chips switch to Soft Teal with a contrasting check and
label.

### Cards / Containers
A card groups related work on Raised Slate or white with a 1px outline,
16px corners and a typical 16px inset. Use inset dividers between related rows.

### Inputs / Fields
- Standalone fields use 12px corners, 16px padding and an outline that
  thickens from 1px to 2px on focus. Pair an error border with a message.
  Use muted hints and a semibold floating label.
- `WorkspaceFieldGroup` places related fields on a single outlined surface
  with 12px corners. Persistent labels sit above values. Hairlines inset
  16px separate rows. A 2px underline marks focus or an error on that row.
- `WorkspaceForm` centers host, key and snippet forms in a column up to
  680px wide. The primary action comes last. When height permits, the
  action row stays above the keyboard. It scrolls with the form in short
  windows so the focused field has room.
- The snippet editor labels Command once, inside the field. Let the field
  grow from three lines to six, then scroll longer commands in place.

### Navigation
- **Home** keeps Hosts, Connections, Keys and Snippets in order. On phones
  the 65px bottom bar keeps all four labels visible above the safe area.
  The active 23px icon sits on a 12px-radius tinted rectangle. Inter labels
  use 12px at weight 600 when selected and 500 otherwise. Check the icon
  against the composited indicator at 3:1 and the label against the bar at 4.5:1.
- **Wide Home** uses a tinted sidebar row for the selected destination, with
  Settings at the foot. A book fold can put Connections on the other page.
  On iPhone Duo the vertical system bar can host the destinations and actions
  beside the status cluster.
- **Panel headers** pair a lowercase mono title and cursor with search and
  creation tools. Reduce secondary actions to icons or overflow as space
  narrows. Keep search and manual ordering in separate modes.
- **Panel views** sit side by side in the header as 20px titles. The current one
  carries the cursor. Hosts offers `hosts` and `projects` once a host has a
  project besides its default one, which the project view leaves out. The view
  nests project, host and window on one spine, with pinned projects first, then
  open ones. A project header is a 48px row that collapses the project. While
  collapsed it names the only host and counts the windows that wait. A search
  shows every match and hides the chevron. Collapsing never moves the header.
- **Connections** keeps the host and endpoint visible while its windows scroll.
  A hairline joins the preview and window list to that connection. Show each
  MonkeyMux workspace under its newest confirmed attachment on that host.
  Keep separate lists until the workspace is known. Each SSH connection
  retains its own preview and one-tap Disconnect button. Tap the
  header or preview to open it. Closing a child window is a separate action.
- **Remote windows** keep the switcher’s order and pinned section. Activity
  changes update status in place. Urgent requests also appear in the waiting
  section. Connections and the switcher share a 52px standard row. Pair each
  status word with its colored icon in a trailing column. Let a long title
  wrap and move the status below it when the column gets too narrow.
  Show the shortest distinct folder names when agent titles collide. Keep
  the provider and path on the agent icon for hover, long press and screen
  readers. Put each window’s progress bar beneath its name. Show the
  reported percentage when available and animate indeterminate progress.
  Keep the same row height when the bar clears. In Arrange,
  swap the agent icon for a pin and Close for a drag handle. Preserve the
  title width, status, scroll offset and row height. Give hints the space
  normally occupied by the footer actions.
- **App bars and tabs** use a flat scaffold-colored bar and left-aligned mono
  title. Selected tabs use the adjusted accent for both text and the
  label-width indicator. Other tabs use Muted Steel.

### Chat alignment
Fit sent messages to their text and attachments at the trailing margin.
Start a caption and its image at the same inset. Keep the timestamp inside
the bubble and keep split messages a consistent width. Let messages scroll
behind the floating composer, visible through its gaps and around the edges.
While reading history, show a down arrow over the trailing side of the
transcript above the controls. Leave the composer in place. At the end,
keep the last message clear of the controls.

### Requests and approvals
Hosts can show the first waiting request and a link to the rest. Connections
holds the full queue and its destination shows the pending count. A row pairs
a session title with an icon and reason, then wraps the host, age, agent and
directory as space requires. The whole row opens the owning session. Make the
decision there, with the tool details in view.

Keep one-time choices visible above the chat composer. Preserve the provider's
labels, fill the one-time allow action and outline the rejection. Keep **More**
beside the adaptive action row for persistent rules, other options and
cancellation. If the provider supplies neither one-time choice, show up to two
of its options directly. Keep relevant security warnings beside the choices.

### SFTP documents
Keep a filterable list of the current directory beside a wide preview or
editor when the listing is already available. The pane uses 35% of the screen,
clamped to 300–420px before the safe inset. Keep the host and path visible.
A selected file uses the primary container pair across its mono name, icon
and metadata. Switching files honors the editor's save or discard prompt.
Keep folder navigation, refresh and file menus available beside the document.
Browsing leaves its save path intact. Back returns to the current directory
in the browser. Direct links and picker flows can open the document alone.

### Surfaces (sheets, dialogs, menus)
- **Sheets and dialogs** use Slate Surface. Bottom sheets keep quick actions
  in thumb reach. The terminal window bar expands over the session on phones.
- **Popup Menu / Tooltip:** Raised Slate, Hairline border, 12px / 8px radius.
- **Snackbar:** Floating, 12px radius, auto-contrasting text.
- **Floating chat dock:** The native chat's composer and the cards stacked on
  it (activity, search, approvals, notices, suggestion chips)
  float over the transcript, which scrolls behind them. On dark the dock is
  Raised Slate, like the transcript cards. Muted text and accent text are
  tuned to reach 4.5:1 on that tone. A hairline lifted 8% toward the text
  color sets the dock apart. On light the dock and the cards behind
  it are both white, so it takes a soft neutral shadow. A tint on the dock
  (shell mode, attached MCP context) is weakened until primary and muted text
  keep 4.5:1, or what the theme's own cards give them. Build these with
  `AcpFloatingSurface`.

### Signature System: Terminal-Driven Theming
MonkeySSH's defining trait is that the **entire app theme can be re-derived from
the active terminal theme**. Background, surfaces, text, and borders are computed
by blending the terminal's own colors, and the accent is chosen by a
contrast-aware scorer (preferring a saturated cursor color, otherwise the most
vivid, sufficiently contrasty ANSI color). A built-in readable-text helper picks
black or white per surface so labels never fall below contrast. When building new
surfaces, **consume the resolved `ColorScheme`/`ThemeData` — never hardcode the
hex values above** — so every screen automatically follows both the app default
and any terminal-driven theme.

### Signature Motif: The Cursor Block ▮
A cursor block punctuates mono panel titles and can mark the active session
or work in progress. Use `onPrimaryContainer` for the panel cursor. The
blinking block toggles every 530ms and stays visible under reduced motion.
Keep one block per context.

### Empty & First-Run States (where the wit lives)
Empty states are the one place the brand gets to talk. Pattern:
- A **crafted monospace mark** — a prompt, a tiny ASCII monkey, or a block
  cursor — in Muted Steel or Soft Teal.
- A **mono title** stating the fact plainly (`no hosts yet`).
- One line of **dry, terminal-native wit** as the subtitle — the voice of a good
  CLI, not a punchline (e.g. `Nothing to connect to — let's fix that.`).
- A **single, unmistakable primary action** (Signal Teal), plus at most one
  secondary.

The wit never appears in blocking error states, in the terminal, or in host
rows. Serious where it counts; a wink where it doesn't.

### Status & Badges
- Pair each status with an icon or shape. Waiting reasons use 12px mono and
  window pills use 11px Inter, both at weight 600.
- A filled dot marks a connected host. Use an amber ring while connecting
  and a muted ring when disconnected. Include the state in the tooltip.
- Fill a window pill when the state is reported. Use an outline and a
  screen-reader label when activity is inferred from output timing.
- Connections, the window navigator and the session switcher share a palette.
  Alert Red marks a request, bell, notification or failure. Caution Amber
  marks a warning or finished turn. Signal Teal shows work in progress.
  `legiblePillColors` adjusts the fill for 4.5:1 label contrast if needed.

## Do's and Don'ts

### Do:
- **Do** drive every color from the resolved `Theme.of(context).colorScheme`.
  Use each container together with its on-color in every palette.
- **Do** reserve the solid accent for the primary action (The One Signal Rule).
- **Do** convey depth with tones and hairlines (The Layer-Not-Shadow Rule).
- **Do** set terminal output, code, paths and fingerprints in mono.
- **Do** pair every status color with an icon, label, or shape (The
  Status-Plus-Shape Rule), and verify body and label text clears WCAG AA (4.5:1).
- **Do** keep primary actions within one-handed thumb reach (bottom sheets, FAB,
  bottom nav) with ≥44px touch targets.
- **Do** give every animation a `prefers-reduced-motion` fallback and keep
  transitions quick and quiet (≤150ms, ease-out).
- **Do** set panel titles in mono and host and window names in Inter
  (The Mono-Display Rule).
- **Do** use one cursor block ▮ per context.
- **Do** let empty states, first-run, the about screen, and an optional MOTD
  carry dry, terminal-native wit. Keep operational messages direct.

### Don't:
- **Don't** ship generic stock Material with no point of view.
- **Don't** go consumer-cutesy or playful — no bouncy/elastic motion, no toy
  rounded energy.
- **Don't** use AI-SaaS cream/pastel, gradient text or glassmorphism.
- **Don't** drift enterprise-corporate navy-and-gold, or let the UI read as a
  toy terminal — it must feel like a serious pro tool.
- **Don't** use colored side-stripe borders (`border-left`/`right` > 1px) on
  cards, list items, or callouts. Use full Hairline borders or tonal tints.
- **Don't** nest cards, add a second accent for decoration or reduce muted
  text contrast below 4.5:1.
- **Don't** hardcode the hex values above in widgets when a theme token exists.
- **Don't** put jokes, mascots, or wit in error states, the terminal, host rows,
  or anything used under pressure.
- **Don't** render a cartoon monkey or animate the brand bouncily — the monkey is
  present in the voice and a crafted mono mark.
- **Don't** set body paragraphs in mono or screen titles in Inter — that inverts
  the type system.
