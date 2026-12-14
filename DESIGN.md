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

<!-- impeccable:design-map -->
Name: MonkeySSH
Colors: accent-teal #14756C, accent-teal-soft #58A38C, bg #0D0D12, surface #16161D, card #1C1C26, border #2A2A3A, ink #F0F0F5, ink-muted #A3A3B3, ink-muted-light #5D6170, on-accent #FFFFFF, error #FF4757, warning #FFBE00, bg-light #F8F9FC (+12 more in the frontmatter)
Fonts: JetBrains Mono (display, mono), Inter (headline, title, body, label, button, button-outline)
Spacing: xs 4px, sm 8px, md 16px, lg 24px, xl 32px
Radius: sm 8px, md 12px, lg 16px, xl 20px
North Star: "The Quiet Terminal"
Rules:
- The One Signal Rule. Give the primary action the solid accent.
- The Layer-Not-Shadow Rule. Separate surfaces with tone and a 1px hairline.
- The Status-Plus-Shape Rule. Red and Amber never carry meaning alone.
- The Mono-Display Rule. Set route titles and panel headings in mono. Use regular Inter for host and window names.
- The Casing Register Rule. Use lowercase mono for panel and group headings.
- The Machine-Voice Rule. Keep literal commands, paths and fingerprints in mono.
- The Weight-Over-Size Rule. Emphasize with weight (600/700) before size.
- The Flat-By-Default Rule. Dark surfaces are flat at rest.
Layout:
- Home sidebar at 600px, Settings split at 720px, standalone chat rail at 840px.
- SFTP documents can keep the directory beside them at 820px safe width and 440px height.
- Book folds can place each pane on its own page. Form actions stack or scroll as needed.
Elevation:
- Flat on dark. Light cards and bottom navigation use elevation 1, the FAB and elevated buttons use 2.
- The floating chat dock uses a stronger dark hairline or soft neutral shadows in light mode.
Don't:
- Don't ship generic stock Material with no point of view.
- Don't go consumer-cutesy or playful — no bouncy/elastic motion, no toy rounded energy.
- Don't use AI-SaaS cream/pastel, gradient text or glassmorphism.
- Don't drift enterprise-corporate navy-and-gold, or let the UI read as a toy terminal — it must feel like a serious pro tool.
- Don't use colored side-stripe borders (`border-left`/`right` > 1px) on cards, list items, or callouts. Use full Hairline borders or tonal tints.
- Don't nest cards, add a second accent for decoration or reduce muted text contrast below 4.5:1.
- Don't hardcode the hex values above in widgets when a theme token exists.
- Don't put jokes, mascots, or wit in error states, the terminal, host rows, or anything used under pressure.
- Don't render a cartoon monkey or animate the brand bouncily — the monkey is present in the voice and a crafted mono mark.
- Don't set body paragraphs in mono or screen titles in Inter — that inverts the type system.
Do:
- Do drive every color from the resolved `Theme.of(context).colorScheme`. Use each container together with its on-color in every palette.
- Do reserve the solid accent for the primary action (The One Signal Rule).
- Do convey depth with tones and hairlines (The Layer-Not-Shadow Rule).
- Do set terminal output, code, paths and fingerprints in mono.
- (+6 more)
Full: .impeccable/design-full.md (read a section when you need its detail)
