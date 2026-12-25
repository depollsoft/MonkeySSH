#!/usr/bin/env bash
set -euo pipefail
mkdir -p build/logs .dart_tool/preview_cache
for name in 2026-11-03 2026-11-17 2026-11-29 2026-12-02; do echo log >"build/logs/$name.log"; done
for name in a b; do echo x >".dart_tool/preview_cache/$name.bin"; done
