#!/bin/sh
# Bundles src/ into the single-file install.sh. Usage: sh build.sh [output]
set -e
cd "$(dirname "$0")"
out=${1:-install.sh}
embed() { # source destination mode
  mark="EOF_$(basename "$1" | tr -c 'A-Za-z0-9\n' '_')"
  ! grep -qx "$mark" "$1" || { echo "$1 contains the marker $mark"; exit 1; }
  printf "  put %s %s <<'%s'\n" "$2" "$3" "$mark"; cat "$1"; printf '%s\n' "$mark"
}
{
  cat src/install.head
  for f in netmon-sampler.sh netmon-checks.sh netmon-wgprobe.sh; do embed "src/$f" "\"\$P/$f\"" 755; done
  embed src/vpntest.cgi '"$P/vpntest.cgi"' 755
  embed src/index.html '"$P/index.html"' 644
  embed src/netmon.conf.example '"$P/netmon.conf.example"' 644
  embed src/netmon.init /etc/init.d/netmon 755
  cat src/install.tail
} > "$out"
sh -n "$out"
echo "Built $out"
