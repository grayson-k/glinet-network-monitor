#!/bin/sh
# netmon checks: works out what is actually wrong. Read-only: it never changes
# network, VPN, firewall or clock settings.
# Writes status.txt (key=value) for the page and ctx for the sampler.
D=${D:-/tmp/netmon}
W=${W:-$D/www}
P=${P:-/root/netmon}
UPF=${UPF:-/proc/uptime}
LEASES=${LEASES:-/tmp/dhcp.leases}
RESOLVD=${RESOLVD:-/tmp/resolv.conf.d}
NETDIR=${NETDIR:-/sys/class/net}
LANIF=${LANIF:-br-lan}

load_conf() {
  T1=1.1.1.1; T2=8.8.8.8; T3=""; BAD_MS=150; VPN_T=1.0.0.1; HTTP_EVERY=15; WG_PROBE=0
  [ -f "$P/netmon.conf" ] && . "$P/netmon.conf"
}

uptime_s() { read -r UP _ < "$UPF"; UPX=$UP; UP=${UP%%.*}; }
clean() { tr -d '|\r\n' | tr ',' '_'; }

event() { # type text
  e="$(date +%s)|$1|$2"
  echo "$e" >> "$W/events.log"; echo "$e" >> "$D/pending.ev"
}

changed() { # name value: true when the value differs from last time (not on the first call)
  eval "o=\$OLD_$1 i=\$INIT_$1; OLD_$1=\$2 INIT_$1=1"
  [ -n "$i" ] && [ "$o" != "$2" ]
}

due() { # name seconds: true when it is time to run this check again
  eval "l=\$LAST_$1"
  if [ -z "$l" ] || [ $((UP - l)) -ge "$2" ]; then eval "LAST_$1=\$UP"; return 0; fi
  return 1
}

# ---------- uplink ----------
detect_path() {
  R=$(ip route show default 2>/dev/null | awk '$1=="default"{m=0;d="";g="-";for(i=1;i<=NF;i++){if($i=="metric")m=$(i+1);if($i=="dev")d=$(i+1);if($i=="via")g=$(i+1)} if(d!="" && d!~/^(wg|tun|ovpn|tailscale)/) print m, d, g}' | sort -n | head -1)
  DEV=$(echo "$R" | awk '{print $2}'); GW=$(echo "$R" | awk '{print $3}'); [ "$GW" = "-" ] && GW=""
  if [ "$DEV" != "$PDEV" ] || [ -z "$BASEIF" ]; then
    BASEIF=""
    if [ -n "$DEV" ]; then
      for u in $(ubus list 'network.interface.*' 2>/dev/null); do
        d=$(ubus call "$u" status 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)
        [ "$d" = "$DEV" ] && { BASEIF=${u#network.interface.}; break; }
      done
    fi
    [ -z "$BASEIF" ] && BASEIF=${DEV:-none}
    PDEV=$DEV
  fi
}

detect_upstream() {
  UP_TYPE=""; UP_NAME=""; UP_BSSID=""; UP_CHAN=""; UP_RATE=""; UP_SPEED=""; UP_GWMAC=""; UP_MAC=""; SIG=""
  IFACE=$BASEIF
  [ -n "$DEV" ] || return 0
  case "$BASEIF" in
    wwan*) UP_TYPE=wifi ;; tethering*) UP_TYPE=usb ;; modem*) UP_TYPE=cellular ;; wan*|secondwan*) UP_TYPE=ethernet ;;
    *) UP_TYPE=ethernet; [ -d "$NETDIR/$DEV/phy80211" ] && UP_TYPE=wifi ;;
  esac
  read -r UP_MAC < "$NETDIR/$DEV/address"
  if [ "$UP_TYPE" = wifi ]; then
    info=$(iwinfo "$DEV" info 2>/dev/null)
    UP_NAME=$(echo "$info" | sed -n 's/.*ESSID: "\(.*\)".*/\1/p' | head -1 | clean)
    UP_BSSID=$(echo "$info" | awk '/Access Point:/ {print $3; exit}')
    UP_CHAN=$(echo "$info" | sed -n 's/.*Channel: \([0-9]*\).*/\1/p' | head -1)
    UP_RATE=$(echo "$info" | sed -n 's/.*Bit Rate: \([0-9.]*\) MBit.*/\1/p' | head -1)
    SIG=$(echo "$info" | awk '/Signal:/ && $2 ~ /^-[0-9]+$/ {print $2; exit}')
    if [ -n "$UP_NAME" ]; then
      b=" 2.4G"; [ "${UP_CHAN:-0}" -gt 14 ] && b=" 5G"
      IFACE="$BASEIF:$UP_NAME$b"
    fi
  elif [ "$UP_TYPE" = ethernet ]; then
    UP_SPEED=$(cat "$NETDIR/$DEV/speed" 2>/dev/null)
  fi
  [ -n "$GW" ] && UP_GWMAC=$(ip neigh show to "$GW" dev "$DEV" 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lladdr"){print $(i+1); exit}}')
  return 0
}

# ---------- VPN ----------
check_vpn() {
  # VST: off (profile switched off), down (on, but no interface), connecting, nohs (no handshake), up, stale
  VDEV=""; VST=off; VEP=""; HS=0; HSAGE=""; RX=""; TX=""; VPN=0
  now=$(date +%s)
  for s in $(uci -q show network | sed -n 's/^network\.\(wgclient[0-9]*\)=interface$/\1/p'); do
    [ "$(uci -q get "network.$s.disabled")" = 1 ] && continue
    [ -n "$VDEV" ] && [ "$HS" != 0 ] && break
    VDEV=$s; VST=down
    [ -d "$NETDIR/$s" ] || continue
    d=$(wg show "$s" dump 2>/dev/null | awk -F'\t' 'NR==2 {print $5, $6, $7, $3}')
    set -- $d; HS=${1:-0}; RX=${2:-0}; TX=${3:-0}; VEP=${4%:*}; [ "$VEP" = "(none)" ] && VEP=""
    VST=nohs
  done
  if [ -n "$RX" ] && [ "$RX" != "$PRX" ]; then [ "$RX" != 0 ] && RXUP=$UP; PRX=$RX; fi
  if [ "$HS" != 0 ]; then
    HSAGE=$((now - HS)); [ "$HSAGE" -lt 0 ] && HSAGE=0
    # a healthy tunnel handshakes about every 2 minutes; recent data also counts, in case the clock moved
    if [ "$HSAGE" -le 180 ] || { [ -n "$RXUP" ] && [ $((UP - RXUP)) -le 60 ]; }; then VST=up; else VST=stale; fi
  fi
  case "$VST" in
    up|stale) VPN=1; VBAD="" ;;
    off) VBAD="" ;;
    *) [ -z "$VBAD" ] && VBAD=$UP; [ $((UP - VBAD)) -lt 20 ] && VST=connecting ;;
  esac
  if changed vpn "$VST"; then
    case "$VST" in
      up) event vpn "VPN connected" ;;
      off) event vpn "VPN profile switched off" ;;
      nohs) event vpn "VPN server is not answering: no handshake (sent ${TX:-0} B, received ${RX:-0} B)" ;;
      stale) event vpn "VPN stopped responding: last handshake $HSAGE s ago" ;;
      down) event vpn "VPN is switched on but its interface is missing" ;;
    esac
  fi
}

# ---------- internet: web, DNS, sign-in page ----------
dns_ok() { # name server: true when the server answers, even with "no such name"
  o=$(timeout 4 nslookup "$1" "$2" 2>&1) || return 1
  case "$o" in *Name:*|*"No answer"*|*NXDOMAIN*) return 0 ;; esac
  return 1
}

fetch() { # url -> CODE CONN REDIR HDATE BODYOK
  o=$(curl -4 -s -m 5 -D "$D/hdr" -o "$D/body" -w '%{http_code}|%{time_total}|%{redirect_url}' "$1" 2>/dev/null)
  CODE=${o%%|*}; o=${o#*|}; CONN=${o%%|*}; REDIR=${o#*|}
}

check_net() {
  uptime_s; started=$UP
  HTTP=fail; HTTPMS=""; PORTAL=""; DNS=fail; DNSMS=""; IPOK=0; HDATE=""
  if [ -z "$DEV" ]; then ST=U; finish_net; return; fi

  # a new random name each time, so a cached answer cannot hide a failure
  a=$UPX; if dns_ok "nm$UP$$.example.com" 127.0.0.1; then DNS=ok; uptime_s; DNSMS=$(awk "BEGIN{printf \"%d\", ($UPX-$a)*1000}"); fi

  fetch http://connectivitycheck.gstatic.com/generate_204; c1=$CODE; r1=$REDIR
  if [ "$CODE" = 204 ]; then
    HTTP=ok; HTTPMS=$(awk "BEGIN{printf \"%d\", $CONN*1000}")
    HDATE=$(sed -n 's/^[Dd]ate: *//p' "$D/hdr" 2>/dev/null | tr -d '\r' | head -1); HNOW=$(date +%s)
  else
    fetch http://captive.apple.com/hotspot-detect.html
    if [ "$CODE" = 200 ] && grep -q '>Success<' "$D/body" 2>/dev/null; then
      HTTP=ok; HTTPMS=$(awk "BEGIN{printf \"%d\", $CONN*1000}")
    elif [ "$c1" != 000 ] || [ "$CODE" != 000 ]; then
      # something answered in place of the real site
      case "$c1$CODE" in
        *30*|*200*|*511*) HTTP=portal; PORTAL=$(echo "${r1:-$REDIR}" | tr -cd 'A-Za-z0-9:/?&=._%~-' | cut -c1-300) ;;
      esac
    fi
  fi
  if [ "$HTTP" = ok ]; then ST=O
  elif [ "$HTTP" = portal ]; then ST=P
  else
    # by address, so it works without DNS; -k because a wrong clock breaks certificates
    for h in 1.1.1.1 8.8.8.8; do
      c=$(curl -4 -k -s -m 4 -o /dev/null -w '%{http_code}' "https://$h/" 2>/dev/null)
      [ -n "$c" ] && [ "$c" != 000 ] && { IPOK=1; break; }
    done
    seen=0; [ -f "$D/seen" ] && read -r seen < "$D/seen"
    if [ "$IPOK" = 1 ] && [ "$DNS" = fail ]; then ST=D
    elif [ "$IPOK" = 1 ]; then ST=O
    elif [ $((started - seen)) -le 6 ] && [ "$seen" != 0 ]; then [ "$DNS" = fail ] && ST=D || ST=W
    else ST=N; fi
  fi
  finish_net
}

finish_net() {
  [ "$ST" = O ] && HTTPOK=$started
  rm -f "$D/hdr" "$D/body"
  if changed net "$ST"; then
    case "$ST" in
      O) event net "Internet is working" ;;
      P) event net "Sign-in page detected; the network wants you to log in" ;;
      D) event net "DNS is failing; the internet itself is reachable" ;;
      W) event net "Ping works but websites do not" ;;
      N) event net "No internet through this uplink" ;;
      U) event net "No uplink" ;;
    esac
  fi
}

# ---------- LAN clients ----------
# The router can be online while every device behind it is blocked. This asks the kernel how it
# would route a packet from a LAN device, using the same marks GL.iNet's VPN policy applies.
lan_route() { # mark -> RT_DEV, or RT_DEV=blocked
  r=$(ip route get 1.1.1.1 from "$LANSRC" iif "$LANIF" mark "$1" 2>/dev/null)
  case "$r" in
    *blackhole*|*unreachable*|*prohibit*|'') RT_DEV=blocked ;;
    *) RT_DEV=$(echo "$r" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}'); [ -n "$RT_DEV" ] || RT_DEV=blocked ;;
  esac
  # routed into a tunnel that is not passing traffic is blocked too
  [ "$RT_DEV" != blocked ] && [ "$RT_DEV" = "$VDEV" ] && [ "$VST" != up ] && RT_DEV=dead
  return 0
}

lan_policy() { # prints "all|some mark" for each VPN policy rule that can apply to the LAN, in order
  iptables -t mangle -S 2>/dev/null | awk -v lan="$LANIF" '
    $1=="-A" && $2=="ROUTE_POLICY" { if($NF ~ /_ROUTE_POLICY$/) ord[++n]=$NF; next }
    $1=="-A" && $2 ~ /_ROUTE_POLICY$/ {
      m=""; ifc=""; for(i=3;i<NF;i++){ if($i=="--set-xmark")m=$(i+1); if($i=="-i")ifc=$(i+1) }
      if(m=="" || (ifc!="" && ifc!=lan)) next
      sub(/\/.*/,"",m); r[$2]=r[$2] (($0 ~ /match-set/)?"some ":"all ") m "\n" }
    END { for(i=1;i<=n;i++) printf "%s", r[ord[i]] }'
}

check_lan() {
  LAN=ok; LANWHY=""; LANVIA=""; LANDNS=ok; KS=off
  LANIP=$(ip -4 -o addr show "$LANIF" 2>/dev/null | awk '{sub(/\/.*/,"",$4); print $4; exit}')
  if [ -z "$LANIP" ]; then LAN=blocked; LANWHY=nolan; LANDNS=fail; finish_lan; return; fi
  LANSRC=${LANIP%.*}.253; [ "$LANSRC" = "$LANIP" ] && LANSRC=${LANIP%.*}.252
  # KS: off, set (on in settings, but the VPN is off so it does nothing), armed, blocking
  uci -q show route_policy | grep -q "\.killswitch='1'" && KS=set
  uci -q show route_policy | awk -F= '{gsub(/\047/,"",$2); s=$1; k=s; sub(/.*\./,"",k); sub(/\.[^.]*$/,"",s); if(k=="enabled")e[s]=$2; if(k=="killswitch")q[s]=$2}
    END {for(s in q) if(q[s]==1 && e[s]==1) f=1; exit !f}' && KS=armed
  ip rule 2>/dev/null | grep -q "iif $LANIF blackhole" && KS=armed

  lan_policy > "$D/policy"
  someblocked=0; rest=""; restmark=0
  while read -r scope mark; do
    lan_route "$mark"
    if [ "$scope" = all ]; then rest=$RT_DEV; restmark=$mark; break; fi
    case "$RT_DEV" in blocked|dead) someblocked=1 ;; esac
  done < "$D/policy"
  if [ -z "$rest" ]; then lan_route 0; rest=$RT_DEV; fi

  case "$rest" in
    blocked|dead)
      LAN=blocked; LANWHY=noroute
      [ "$rest" = dead ] && LANWHY=vpn
      [ "$KS" = armed ] && [ "$VST" != up ] && LANWHY=killswitch ;;
    "$VDEV") LANVIA=vpn ;;
    *) LANVIA=uplink
      iptables -S zone_wan_dest_ACCEPT 2>/dev/null | grep -- "-o $rest " | grep -q -- '-j ACCEPT' || { LAN=blocked; LANWHY=firewall; } ;;
  esac
  if [ "$LAN" = ok ] && [ "$someblocked" = 1 ]; then LAN=partial; LANWHY=vpn; [ "$KS" = armed ] && LANWHY=killswitch; fi
  [ "$LANWHY" = killswitch ] && KS=blocking

  # with a VPN policy active, GL.iNet sends LAN DNS to a separate resolver for that tunnel
  if [ "$restmark" != 0 ] && [ "$restmark" != 0x8000 ] && [ -n "$VDEV" ]; then
    grep -q '^nameserver' "$RESOLVD/resolv.conf.$VDEV" 2>/dev/null || LANDNS=fail
    [ "$LAN" = blocked ] && LANDNS=fail
  elif [ "$DNS" = fail ] || ! dns_ok "lan$UP$$.example.com" "$LANIP"; then LANDNS=fail; fi
  finish_lan
}

finish_lan() {
  if changed lan "$LAN$LANWHY"; then
    case "$LAN" in
      ok) event lan "Devices on the LAN can get out again" ;;
      partial) event lan "Some LAN devices are blocked ($LANWHY)" ;;
      blocked) event lan "All LAN devices are blocked ($LANWHY), router state is $ST" ;;
    esac
  fi
}

# ---------- clock ----------
http_epoch() { # "Sat, 26 Dec 2026 21:45:07 GMT" -> epoch
  d=$(echo "$1" | awk '{m=index("JanFebMarAprMayJunJulAugSepOctNovDec",$3); if(m) printf "%s-%02d-%s %s", $4, (m+2)/3, $2, $5}')
  [ -n "$d" ] && date -u -d "$d" +%s 2>/dev/null
}

check_clock() { # CLOCK: synced, unsynced (looks right, not kept in sync), wrong, unknown
  if [ -n "$HDATE" ]; then
    e=$(http_epoch "$HDATE"); HDATE=""
    [ -n "$e" ] && CLKOFF=$((HNOW - e))
  fi
  s=0; timeout 4 chronyc -n tracking 2>/dev/null | grep -q '^Leap status *: Normal' && s=1
  if [ -n "$CLKOFF" ] && { [ "$CLKOFF" -gt 30 ] || [ "$CLKOFF" -lt -30 ]; }; then CLOCK=wrong
  elif [ "$s" = 1 ]; then CLOCK=synced
  elif [ -n "$CLKOFF" ]; then CLOCK=unsynced
  else CLOCK=unknown; fi
  if changed clock "$CLOCK"; then
    case "$CLOCK" in
      wrong) event clock "Router clock is off by $CLKOFF seconds" ;;
      *) event clock "Router clock is now: $CLOCK" ;;
    esac
  fi
}

# ---------- public addresses ----------
trace() { # url [iface]: prints ip|country|datacenter
  curl -4 -s -m 5 ${2:+--interface "$2"} "$1" 2>/dev/null | awk -F= '$1=="ip"&&$2~/^[0-9.]+$/{i=$2} $1=="loc"{l=$2} $1=="colo"{c=$2} END{if(i!="")print i "|" l "|" c}'
}

check_ips() {
  if [ "$ST" = O ]; then
    r=$(trace https://1.1.1.1/cdn-cgi/trace); [ -n "$r" ] && { IFS='|' read -r RIP RLOC RCOLO <<X
$r
X
    }
  else RIP=""; RLOC=""; RCOLO=""; fi
  VIP=""; VLOC=""; VCOLO=""
  if [ "$VST" = up ]; then
    r=$(trace https://1.0.0.1/cdn-cgi/trace "$VDEV"); [ -n "$r" ] && { IFS='|' read -r VIP VLOC VCOLO <<X
$r
X
    }
  fi
  return 0
}

check_sys() {
  read -r LOAD _ < /proc/loadavg
  MEM=$(awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{if(t)printf "%d",100*(t-a)/t}' /proc/meminfo)
  TEMP=$(cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -1); TEMP=${TEMP:+$((TEMP / 1000))}
  DISK=$(df /overlay 2>/dev/null | awk 'NR==2{sub(/%/,"",$5); print $5}')
}

# ---------- connected devices ----------
collect_clients() {
  HASWIFI=0
  : > "$D/wifi.tmp"
  for i in $(iwinfo 2>/dev/null | awk '/ESSID/ {print $1}'); do
    info=$(iwinfo "$i" info 2>/dev/null)
    echo "$info" | grep -q 'Mode: Master' || continue
    HASWIFI=1
    ch=$(echo "$info" | sed -n 's/.*Channel: \([0-9]*\).*/\1/p' | head -1)
    band="Wi-Fi 2.4G"; [ -n "$ch" ] && [ "$ch" -gt 14 ] 2>/dev/null && band="Wi-Fi 5G"
    echo "B|$i|$band" >> "$D/wifi.tmp"
    iwinfo "$i" assoclist 2>/dev/null | awk -v b="$band" '$1 ~ /^[0-9A-Fa-f][0-9A-Fa-f]:/ {s=($2 ~ /^-[0-9]+$/)?$2:""; print "W|" tolower($1) "|" s "|" b}' >> "$D/wifi.tmp"
  done
  if command -v iw >/dev/null 2>&1; then
    for i in $(iw dev 2>/dev/null | awk '/Interface/ {i=$2} /type AP/ {print i}'); do
      HASWIFI=1
      ch=$(iw dev "$i" info 2>/dev/null | awk '/channel/ {print $2; exit}')
      band="Wi-Fi 2.4G"; [ -n "$ch" ] && [ "$ch" -gt 14 ] 2>/dev/null && band="Wi-Fi 5G"
      iw dev "$i" station dump 2>/dev/null | awk -v b="$band" '/^Station/ {mac=tolower($2)} /signal:/ {if(mac!=""){print "W|" mac "|" $2 "|" b; mac=""}}' >> "$D/wifi.tmp"
    done
  fi
  {
    [ -f "$LEASES" ] && awk '{print "L|" tolower($2) "|" $3 "|" $4}' "$LEASES"
    cat "$D/wifi.tmp"
    if command -v bridge >/dev/null 2>&1; then
      bridge fdb show 2>/dev/null | awk '/master br-lan/ && $2=="dev" && $1!="00:00:00:00:00:00" {print "F|" tolower($1) "|" $3}'
    elif command -v brctl >/dev/null 2>&1; then
      for p in /sys/class/net/br-lan/brif/*; do n=${p##*/}; echo "$(printf '%d' "$(cat "$p/port_no" 2>/dev/null)" 2>/dev/null) $n"; done > "$D/ports.tmp"
      brctl showmacs br-lan 2>/dev/null | awk 'NR==FNR{m[$1]=$2; next} $2 ~ /:/ && ($1 in m) {print "F|" tolower($2) "|" m[$1]}' "$D/ports.tmp" -
    fi
    ip neigh show 2>/dev/null | awk '$1 !~ /:/ && $3 ~ /^br-/ && $4=="lladdr" {print "N|" tolower($5) "|" $1 "|" $6}'
  } | awk -F'|' -v haswifi="$HASWIFI" '
    $1=="L"{ ln[$2]=$4; li[$2]=$3; next }
    $1=="B"{ bnd[$2]=$3; next }
    $1=="F"{ fdev[$2]=$3; next }
    $1=="W"{ ws[$2]=$3; wb[$2]=$4; all[$2]=1; next }
    $1=="N"{ ni[$2]=$3; nst[$2]=$4; all[$2]=1; next }
    END{ for(m in all){
      ip=(m in ni)?ni[m]:li[m]; name=ln[m]; if(name=="*")name=""
      gsub(/[|\r]/,"",name)
      if(m in ws){ type=wb[m]; sig=ws[m]; st="online" }
      else { d=fdev[m]
        if(d!="" && (d in bnd)) type=bnd[d] " (bridged)"; else if(d!="") type="LAN"; else type=(haswifi==1)?"LAN":"LAN/Wi-Fi"
        sig=""; s=nst[m]
        if(s=="REACHABLE"||s=="DELAY"||s=="PROBE") st="online"; else if(s=="STALE") st="idle"; else st="offline" }
      print m "|" ip "|" name "|" type "|" sig "|" st } }' > "$D/clients.snap"

  [ -f "$W/clients.txt" ] || echo "mac|ip|name|type|signal|state|since|last" > "$W/clients.txt"
  echo "mac|ip|name|type|signal|state|since|last" > "$D/clients.new"
  : > "$D/clients.ev.new"
  awk -F'|' -v now="$NOW" -v kf="$D/clients.new" -v ef="$D/clients.ev.new" '
    function ev(kind,k,nm,ip,ty){ print now "|" kind "|" k "|" nm "|" ip "|" ty >> ef }
    function out(k,ip,nm,ty,sg,st,sn,ls){ print k "|" ip "|" nm "|" ty "|" sg "|" st "|" sn "|" ls >> kf }
    NR==FNR { if($1!="" && $1!="mac"){ ip0[$1]=$2; nm0[$1]=$3; ty0[$1]=$4; st0[$1]=$6; sn0[$1]=$7; ls0[$1]=$8 } next }
    { c[$1]=1; ip1[$1]=$2; nm1[$1]=$3; ty1[$1]=$4; sg1[$1]=$5; st1[$1]=$6 }
    END{
      for(k in c){
        nm=nm1[k]; if(nm=="" && (k in nm0)) nm=nm0[k]
        on=(st1[k]!="offline"); was=((k in st0) && st0[k]!="offline")
        sn=(k in sn0)?sn0[k]:0; ls=(k in ls0)?ls0[k]:0
        if(on && !was){ sn=now; ev("connected",k,nm,ip1[k],ty1[k]) }
        else if(!on && was){ sn=now; ev("disconnected",k,nm,ip1[k],ty1[k]) }
        else if(on && was && ip0[k]!="" && ip1[k]!="" && ip0[k]!=ip1[k]) ev("ip",k,nm,ip0[k] ">" ip1[k],ty1[k])
        if(on) ls=now
        out(k,ip1[k],nm,ty1[k],sg1[k],st1[k],sn,ls)
      }
      for(k in st0) if(!(k in c)){
        if(st0[k]!="offline"){ ev("disconnected",k,nm0[k],ip0[k],ty0[k]); out(k,ip0[k],nm0[k],ty0[k],"","offline",now,ls0[k]) }
        else out(k,ip0[k],nm0[k],ty0[k],"","offline",sn0[k],ls0[k])
      }
    }' "$W/clients.txt" "$D/clients.snap"
  [ -s "$D/clients.ev.new" ] && cat "$D/clients.ev.new" >> "$W/devices.txt"
  rm -f "$D/clients.ev.new"
  if [ -f "$W/devices.txt" ] && [ "$(wc -l < "$W/devices.txt")" -gt 300 ]; then tail -n 200 "$W/devices.txt" > "$D/events.tmp" && mv "$D/events.tmp" "$W/devices.txt"; fi
  if [ "$(wc -l < "$D/clients.new")" -gt 150 ]; then { head -1 "$D/clients.new"; tail -n 149 "$D/clients.new"; } > "$D/clients.tmp" && mv "$D/clients.tmp" "$D/clients.new"; fi
  mv "$D/clients.new" "$W/clients.txt"
}

write_diag() {
  {
    echo "## ip route"; ip route 2>&1 | head -30
    echo "## ip rule"; ip rule 2>&1 | head -30
    for t in $(ip rule show 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="lookup") print $(i+1)}' | sort -u); do
      case "$t" in local|main|default) continue ;; esac
      echo "## ip route table $t"; ip route show table "$t" 2>&1 | head -6
    done
    echo "## LAN policy marks"; cat "$D/policy" 2>/dev/null
    echo "## ip addr"; ip -o -4 addr 2>&1 | head -20
    echo "## DNS upstreams"; grep -H nameserver "$RESOLVD"/* 2>/dev/null
    echo "## iwinfo"; iwinfo 2>&1 | head -60
    echo "## ip neigh"; ip neigh 2>&1 | head -40
    echo "## clock"; date; timeout 4 chronyc -n tracking 2>&1 | head -5
    # keys are left out on purpose
    echo "## wireguard (interface, endpoint, handshake, rx, tx)"
    wg show all dump 2>/dev/null | awk -F'\t' 'NF>=8 {print $1, $4, $6, $7, $8}'
    echo "## recent VPN log"; logread 2>/dev/null | grep -iE 'wgclient|vpn-failover' | tail -12 | cut -c1-200
  } > "$D/diag.tmp" 2>&1 && mv "$D/diag.tmp" "$W/diag.txt"
}

write_out() {
  echo "$IFACE|$VPN|$SIG|$GW|$ST|$VDEV|$RIP|$VIP|$HSAGE|$RX|$HTTPMS|$DNSMS|$HTTPOK" > "$D/ctx.tmp" && mv "$D/ctx.tmp" "$D/ctx"
  {
    cat <<X
now=$(date +%s)
uptime=$UP
t1=$T1
t2=$T2
t3=$T3
bad_ms=$BAD_MS
state=$ST
http=$HTTP
http_ms=$HTTPMS
dns=$DNS
dns_ms=$DNSMS
portal=$PORTAL
lan=$LAN
lan_why=$LANWHY
lan_via=$LANVIA
lan_dns=$LANDNS
lan_ip=$LANIP
killswitch=$KS
clock=$CLOCK
clock_off=$CLKOFF
uplink=$IFACE
up_type=$UP_TYPE
up_iface=$BASEIF
up_dev=$DEV
up_name=$UP_NAME
up_bssid=$UP_BSSID
up_chan=$UP_CHAN
up_rate=$UP_RATE
up_speed=$UP_SPEED
up_gw=$GW
up_gwmac=$UP_GWMAC
up_mac=$UP_MAC
router_ip=$RIP
router_loc=$RLOC
router_colo=$RCOLO
vpn_state=$VST
vpn_dev=$VDEV
vpn_endpoint=$VEP
vpn_hs_age=$HSAGE
vpn_rx=$RX
vpn_tx=$TX
vpn_ip=$VIP
vpn_loc=$VLOC
vpn_colo=$VCOLO
load=$LOAD
mem=$MEM
temp=$TEMP
disk=$DISK
X
    [ ! -f "$D/probe" ] || cat "$D/probe"
    [ ! -d "$D/probe.lock" ] || echo "probe_running=1"
  } > "$D/status.tmp" && mv "$D/status.tmp" "$W/status.txt"
}

main() {
  mkdir -p "$W" "$P"
  ST=""; HTTPOK=0; TICK=0
  while :; do
    uptime_s; [ $((TICK % 6)) = 0 ] && load_conf
    detect_path; detect_upstream; check_vpn
    force=0
    if changed path "$IFACE"; then force=1; event uplink "Uplink is now: $IFACE"; fi
    if changed mac "$DEV $UP_MAC" && [ -n "$DEV" ]; then force=1; event uplink "Router joined with address $UP_MAC (a new address can bring the sign-in page back)"; fi
    if [ "$VST" != "$PVST" ]; then force=1; PVST=$VST; fi
    [ -f "$D/kick" ] && { rm -f "$D/kick"; [ -n "$ST" ] && LAST_net=""; }
    [ "$force" = 1 ] && { LAST_net=""; LAST_lan=""; LAST_ips=""; }
    if due net "$HTTP_EVERY"; then
      p=$ST; check_net
      [ "$p" != "$ST" ] && { LAST_ips=""; LAST_lan=""; }
      write_out
    fi
    due lan 15 && check_lan
    due clock 60 && check_clock
    due sys 30 && check_sys
    due ips 300 && check_ips
    write_out
    due clients 10 && { NOW=$(date +%s); collect_clients; }
    due diag 300 && write_diag
    if [ "$WG_PROBE" = 1 ] && [ "$VST" = off ] && [ "$ST" = O ]; then
      [ "$force" = 1 ] && LAST_probe=""
      due probe 1800 && sh "$P/netmon-wgprobe.sh" >/dev/null 2>&1
    fi
    TICK=$((TICK + 1)); sleep 5
  done
}

[ -n "$NETMON_LIB" ] || main
