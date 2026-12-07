#!/usr/bin/env bash
#
# Генерирует локализацию корня и всех пакетов workspace.
#
# У plugin_* свои l10n.yaml и свои делегаты: корневой `flutter gen-l10n` их не
# обновляет. Без этого шага правка ARB в плагине оставляла бы в сборке старые
# строки, а проверить расхождение можно было бы только вручную.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

flutter gen-l10n

for pkg in packages/*; do
  if [[ ! -f "$pkg/l10n.yaml" ]]; then
    continue
  fi
  echo "::group::gen-l10n $pkg"
  (
    cd "$pkg"
    flutter gen-l10n
  )
  echo "::endgroup::"
done
