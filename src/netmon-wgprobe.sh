#!/bin/sh
# Can the WireGuard server be reached over the public network while the VPN profile is off?
#
# Usage: netmon-wgprobe.sh [port]     (default: the port in your VPN profile)
#
# WireGuard never answers strangers, so an ordinary port scan cannot tell "open" from "blocked".
# This does one real handshake using your saved profile, on a temporary interface that has no
# address, routes, DNS or firewall rules, so no traffic can use it. It is removed afterwards.
# It refuses to run while the VPN profile is on, because both would use the same identity.
D=${D:-/tmp/netmon}
W=${W:-$D/www}
IF=nmprobe
WAIT=${WAIT:-16}
mkdir -p "$W"

result() { # result detail
  { echo "probe=$1"; echo "probe_port=$PORT"; echo "probe_time=$(date +%s)"; echo "probe_net=$NET"; } > "$D/probe.tmp" && mv "$D/probe.tmp" "$D/probe"
  old=$(cat "$D/probe.last" 2>/dev/null)
  if [ "$old" != "$1 $PORT" ]; then
    echo "$1 $PORT" > "$D/probe.last"
    e="$(date +%s)|vpn|VPN port check, UDP $PORT with the profile off: $2"
    echo "$e" >> "$W/events.log"; echo "$e" >> "$D/pending.ev"
  fi
  echo "UDP $PORT: $2"
}

PORT=$1
NET=""; [ -f "$D/ctx" ] && IFS='|' read -r NET _ < "$D/ctx"
case "$PORT" in *[!0-9]*) echo "The port must be a number"; exit 2 ;; esac
sec=$(uci -q show network | sed -n 's/^network\.\(wgclient[0-9]*\)=interface$/\1/p' | head -1)
peer=$(uci -q get "network.$sec.config")
ep=$(uci -q get "wireguard.$peer.end_point")
[ -n "$ep" ] || { echo "No WireGuard client profile found"; exit 2; }
host=${ep%:*}; [ -n "$PORT" ] || PORT=${ep##*:}
for s in $(uci -q show network | sed -n 's/^network\.\(wgclient[0-9]*\)=interface$/\1/p'); do
  if [ "$(uci -q get "network.$s.disabled")" != 1 ] || [ -d "/sys/class/net/$s" ]; then
    echo "The VPN profile is on. Turn it off first; this checks the port without it."; exit 3
  fi
done

K=$D/probe.lock
mkdir "$K" 2>/dev/null || { echo "Another check is running (or remove $K)"; exit 4; }
umask 077
cleanup() { ip link del "$IF" 2>/dev/null; rm -f "${K:?}/key" "${K:?}/psk"; rmdir "${K:?}"; }
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

addr=$(nslookup "$host" 127.0.0.1 2>/dev/null | awk '/^Name:/{n=1} n&&/^Address/{for(i=2;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/){print $i; exit}}')
case "$host" in *[!0-9.]*) ;; *) addr=$host ;; esac
[ -n "$addr" ] || { umask 022; result dns "could not look up the VPN server name"; exit 1; }

uci -q get "wireguard.$peer.private_key" > "$K/key" ||
  uci -q get "wireguard.group_$(uci -q get "wireguard.$peer.group_id").private_key" > "$K/key"
pub=$(uci -q get "wireguard.$peer.public_key")
psk=""
if [ "$(uci -q get "wireguard.$peer.presharedkey_enable")" != 0 ]; then
  uci -q get "wireguard.$peer.preshared_key" > "$K/psk"
  [ -s "$K/psk" ] && psk="preshared-key $K/psk"
fi
ip link del "$IF" 2>/dev/null
ip link add dev "$IF" type wireguard || { echo "Could not create a test interface"; exit 1; }
# no allowed-ips: the peer can handshake but can never carry traffic
# 0x8000 is the mark GL.iNet gives its own tunnel packets: "send this outside the VPN"
wg set "$IF" fwmark 0x8000 private-key "$K/key" peer "$pub" $psk endpoint "$addr:$PORT" persistent-keepalive 5 || exit 1
rm -f "${K:?}/key" "${K:?}/psk"
ip link set "$IF" up || exit 1

ok=0; i=0
while [ "$i" -lt "$WAIT" ]; do
  sleep 1; i=$((i + 1))
  hs=$(wg show "$IF" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
  [ "${hs:-0}" -gt 0 ] && { ok=1; break; }
done
umask 022
if [ "$ok" = 1 ]; then result open "reachable, the VPN server answered"; exit 0; fi
result noreply "no answer. Either this network blocks it, or the server or its port forward is down"
exit 1
