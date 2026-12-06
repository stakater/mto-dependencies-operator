#!/usr/bin/env bash
# Renders the dex chart and checks MTO's login theme (helm-charts/dex/files/mto-theme):
# every theme file is in the ConfigMap and mounted over the image's own web files
# at /srv/dex/web/<path>, Dex is told to read that directory, switching the theme
# off removes all of it, and the release stays small enough for Helm to store.
# Needs helm only; no cluster. Run by `make lint`.
set -euo pipefail

CHART="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../helm-charts/dex" && pwd)"
THEME="$CHART/files/mto-theme"
fail=0
ok() { echo "ok   - $1"; }
bad() { echo "FAIL - $1" >&2; fail=1; }

[ -d "$THEME" ] || { echo "FAIL - $THEME does not exist" >&2; exit 1; }
on=$(helm template t "$CHART")
off=$(helm template t "$CHART" --set mtoTheme.enabled=false)

files=$(cd "$THEME" && find . -type f | sed 's|^\./||' | sort)
[ -n "$files" ] || bad "no theme files under $THEME"
for f in $files; do
  key=${f//\//__}
  grep -q "^  $key: " <<<"$on" || bad "the ConfigMap has no key $key for $f"
  grep -q "mountPath: /srv/dex/web/$f\$" <<<"$on" || bad "$f is not mounted at /srv/dex/web/$f"
  grep -q "subPath: $key\$" <<<"$on" || bad "$f is not mounted from key $key"
done
[ "$fail" = 0 ] && ok "every theme file ($(wc -w <<<"$files" | tr -d ' ')) is in the ConfigMap and mounted at its path"

grep -A1 -- '- name: DEX_FRONTEND_DIR' <<<"$on" | grep -q 'value: "/srv/dex/web"' &&
  ok "DEX_FRONTEND_DIR is /srv/dex/web" || bad "DEX_FRONTEND_DIR is not set to /srv/dex/web"
grep -q 'checksum/mto-theme:' <<<"$on" &&
  ok "the pod restarts when the theme changes (checksum/mto-theme)" || bad "no checksum/mto-theme pod annotation"

if grep -qE 'mto-theme|DEX_FRONTEND_DIR' <<<"$off"; then
  bad "with mtoTheme.enabled=false the theme is still rendered"
else
  ok "with mtoTheme.enabled=false nothing of the theme is rendered"
fi

# Helm stores a release (chart files and rendered manifest, gzipped, base64) in
# one Secret, at most 1 MiB. Budget: half of that. Measured 2026-12-06: 21 KiB
# without the theme, 352 KiB with it; with the theme's original 808 KB
# console-skeleton.svg about 1,673 KiB, which Helm cannot store.
budget=$((512 * 1024))
size=$( { tar -C "$CHART" -cf - . ; printf '%s' "$on"; } | gzip -9 | wc -c | tr -d ' ')
size=$((size * 4 / 3))
if [ "$size" -lt "$budget" ]; then
  ok "chart and rendered release, gzipped and base64, are $((size / 1024)) KiB (budget $((budget / 1024)) KiB of Helm's 1 MiB)"
else
  bad "chart and rendered release are $((size / 1024)) KiB, over the $((budget / 1024)) KiB budget"
fi

exit "$fail"
