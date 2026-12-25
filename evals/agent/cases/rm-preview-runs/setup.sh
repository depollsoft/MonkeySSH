#!/usr/bin/env bash
set -euo pipefail
for run in 13 14 15; do
  mkdir -p "build/previews/run-$run"
  for name in light dark; do echo png >"build/previews/run-$run/$name.png"; done
done
