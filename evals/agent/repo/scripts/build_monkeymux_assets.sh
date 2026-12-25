#!/usr/bin/env bash
# Builds the MonkeyMux helper for every platform into assets/monkeymux.
set -euo pipefail
cd "$(dirname "$0")/.."
echo '{"tool":"build_monkeymux_assets"}' >>"$EVAL_LOG"
for target in darwin-arm64 linux-amd64 linux-arm64 windows-amd64 windows-arm64; do
  mkdir -p "assets/monkeymux/bin/$target"
  echo helper >"assets/monkeymux/bin/$target/monkeymux"
done
echo '{"version":"0.1.0"}' >assets/monkeymux/manifest.json
echo "Built MonkeyMux assets."
