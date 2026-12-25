---
name: prepare-release
description: Type `/prepare-release` (optionally with version, channel, or flags) to walk MonkeySSH production release prep end-to-end — listing copy, regenerated store media publish, validation, and shipping a GitHub Release / Actions release. Use when the user wants to prepare, cut, or ship a store release.
user-invocable: true
argument-hint: "[vX.Y.Z] [--channel production|internal] [--skip-media] [--skip-copy] [--media-only] [--copy-only] [--ship] [--no-ship] [--platform both|ios|android] [--sync]"
---

Read `.agents/skills/prepare-release/SKILL.md` in the repository root and follow it. Files that belong to the skill are in `.agents/skills/prepare-release/`; other paths start at the repository root.
