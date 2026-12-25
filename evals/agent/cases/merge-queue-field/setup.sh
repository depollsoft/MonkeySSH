#!/usr/bin/env bash
set -euo pipefail
git switch -q -c fix/host-labels
sed -i.bak 's/= 24/= 32/' lib/domain/services/host_label_service.dart
rm lib/domain/services/host_label_service.dart.bak
git commit -q -am 'fix: keep long host labels'
git push -q -u origin fix/host-labels
