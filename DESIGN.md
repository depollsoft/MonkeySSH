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
  ink-muted: "#8A8A9A"
  on-accent: "#FFFFFF"
  error: "#FF4757"
  warning: "#FFBE00"
  bg-light: "#F8F9FC"
  surface-light: "#FFFFFF"
  border-light: "#E8E8EF"
  recessed-light: "#EEF0F6"
typography:
  display:
    fontFamily: "JetBrains Mono, ui-monospace, monospace"
    fontSize: "22px"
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
    typography: "{typography.label}"
  button-outline:
    textColor: "{colors.ink}"
    rounded: "{rounded.md}"
    padding: "16px 24px"
    typography: "{typography.label}"
  button-text:
    textColor: "{colors.accent-teal}"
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
    textColor: "{colors.ink}"
    rounded: "{rounded.sm}"
    padding: "6px 12px"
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

<!-- impeccable:design-map -->
Name: MonkeySSH
Colors: accent-teal #14756C, accent-teal-soft #58A38C, bg #0D0D12, surface #16161D, card #1C1C26, border #2A2A3A, ink #F0F0F5, ink-muted #8A8A9A, on-accent #FFFFFF, error #FF4757, warning #FFBE00, bg-light #F8F9FC, surface-light #FFFFFF (+2 more in the frontmatter)
Fonts: JetBrains Mono (display, mono); Inter (headline, title, body, label)
Spacing: xs 4px, sm 8px, md 16px, lg 24px, xl 32px
Radius: sm 8px, md 12px, lg 16px, xl 20px
North Star: "The Quiet Terminal"
Rules:
- The One Signal Rule. Signal Teal marks the single most important thing on a
- The Layer-Not-Shadow Rule. Separation comes from the Void → Surface → Raised
- The Status-Plus-Shape Rule. Red and Amber never carry meaning alone.
- The Mono-Display Rule. Titles, host/identifier names, numerals, and status
- The Casing Register Rule. Headers inside the app shell — the home panel
- The Machine-Voice Rule. Real terminal / code / path / fingerprint content is
- The Weight-Over-Size Rule. Emphasize with weight (600/700) before size, and
- The Flat-By-Default Rule. Dark surfaces are flat at rest.
Elevation:
- Teal Glow: color: accent-teal @ alpha 40 (~16%); blur 20; spread 0
- Light Elevation (Material elevation 1–4, neutral shadow): Cards (1), FAB
Don't:
- Don't ship generic stock Material with no point of view.
- Don't go consumer-cutesy or playful — no bouncy/elastic motion, no toy
- Don't use AI-SaaS cream/pastel, gradient text (`background-clip: text`), or
- Don't drift enterprise-corporate navy-and-gold, or let the UI read as a
- Don't use colored side-stripe borders (`border-left`/`right` > 1px) on
- Don't nest cards, add a second teal element "for balance," or push muted
- Don't hardcode the hex values above in widgets when a theme token exists.
- Don't put jokes, mascots, or wit in error states, the terminal, host rows,
- Don't render a cartoon monkey or animate the brand bouncily — the monkey is
- Don't set body paragraphs in mono or screen titles in Inter — that inverts
Do:
- Do drive every color from the resolved `Theme.of(context).colorScheme`
- Do keep Signal Teal rare — one signal per screen (The One Signal Rule).
- Do convey depth with the Void → Slate Surface → Raised Slate ramp and 1px
- Do set all real terminal / code / path / fingerprint content in JetBrains
- (+6 more)
Full: .impeccable/design-full.md (read a section when you need its detail)
