#!/bin/sh
# netmon sampler: one latency sample per second, plus a per-minute summary.
#
# live.csv (RAM, about 1 hour), one row per second:
#   epoch,gw_ms,t1_ms,t2_ms,t3_ms,wifi_dbm,uplink,vpn,router_ip,vpn_exit_ip,vpn_ms,state,mode
#   blank ms = lost, x = not measured
#   state: O online, P sign-in page, D DNS failing, W web blocked, N no internet, U no uplink
#   mode:  p = t1 is a ping, t = t1 is a TCP connect because this network blocks ping
#
# log.csv (RAM + flash, 7 days), one row per minute:
#   epoch,gw_loss,gw_ms,t1_loss,t1_ms,t2_loss,t2_ms,wifi_dbm,uplink,vpn,router_ip,t3_loss,t3_ms,vpn_exit_ip,
#   gw_max,t1_max,t2_max,t1_p95,t1_jitter,bad_seconds,vpn_loss,vpn_avg,vpn_max,
#   http_ms,dns_ms,state,mode,wg_handshake_age,wg_rx_bytes
D=${D:-/tmp/netmon}
W=${W:-$D/www}
P=${P:-/root/netmon}
UPF=${UPF:-/proc/uptime}
LIVE=$W/live.csv
LOG=$W/log.csv

load_conf() {
  T1=1.1.1.1; T2=8.8.8.8; T3=""; BAD_MS=150; VPN_T=1.0.0.1
  [ -f "$P/netmon.conf" ] && . "$P/netmon.conf"
}

uptime_s() { read -r UP _ < "$UPF"; UP=${UP%%.*}; }

event() { # type text
  e="$(date +%s)|$1|$2"
  echo "$e" >> "$W/events.log"; echo "$e" >> "$D/pending.ev"
}

ping1() { # outfile host [iface]
  out=$(ping -c 1 -W 2 ${3:+-I "$3"} "$2" 2>/dev/null)
  case "$out" in *time=*) ms=${out#*time=}; echo "${ms%% *}" > "$1" ;; esac
}

tcp1() { # outfile host: time to open a TCP connection, for networks that block ping
  curl -4 -s -m 2 -o /dev/null -w '%{time_connect}\n' "http://$2/" 2>/dev/null | awk '$1>0 {printf "%.1f\n", $1*1000}' > "$1"
}

flush_one() { # pending-file flash-file
  [ -s "$1" ] || return 0
  mv "$1" "$1.$$" && cat "$1.$$" >> "$2" && rm -f "$1.$$"
}

flush_pending() {
  flush_one "$D/pending.csv" "$P/log.csv"
  flush_one "$D/pending.ev" "$P/events.log"
}

trim() { # file max-lines
  [ -f "$1" ] || return 0
  if [ "$(wc -l < "$1")" -gt "$2" ]; then tail -n "$2" "$1" > "$1.tmp" && mv "$1.tmp" "$1"; fi
}

aggregate() { # $1 = minute start epoch; prints one log.csv line
  t3on=0; [ -n "$T3" ] && t3on=1
  tail -n 200 "$LIVE" | awk -F, -v s="$1" -v t3="$t3on" -v bad="$BAD_MS" -v tail6="$HTTPMS,$DNSMS" -v wg="$HSAGE,$RX" '
    function p95(n,   i,j,t){ for(i=2;i<=n;i++){t=a[i];j=i-1;while(j>0&&a[j]>t){a[j+1]=a[j];j--};a[j+1]=t}
      i=int(0.95*n+0.9999); if(i<1)i=1; return a[i] }
    $1>=s && $1<s+60 { N++; row[N]=$0; if($13=="t")T++ }
    END { if(!N) exit
      for(q=1;q<=N;q++){ $0=row[q]
        # samples lost while working out that ping is blocked are not real losses
        if(T && $13!="t" && $3=="" && $4=="") continue
        n++; tm=($13=="t")
        for(k=2;k<=5;k++){ if(k==4&&tm)continue; tot[k]++; if($k!=""){c[k]++;sum[k]+=$k; if(c[k]==1||$k+0>mx[k])mx[k]=$k+0} }
        if($3!=""){ a[++na]=$3+0; if(pv!=""){d=$3-pv; if(d<0)d=-d; js+=d; jn++} pv=$3+0 } else pv=""
        if($3==""||$3+0>=bad||(!tm&&($4==""||$4+0>=bad))) b++
        v=$11; if(v!="x"){ vn++; if(v=="") vl++; else {vc++; vs+=v; if(vc==1||v+0>vm)vm=v+0} }
        if($6!="")sig=$6; ifc=$7; vpn=$8; ip=$9; vip=$10; if($12!="")st[$12]++ }
      if(!n) exit
      for(k=2;k<=5;k++){ L[k]=tot[k]?int(100*(tot[k]-c[k])/tot[k]+0.5):""; A[k]=c[k]?sprintf("%.1f",sum[k]/c[k]):""; M[k]=c[k]?sprintf("%.1f",mx[k]):"" }
      if(!t3){L[5]="";A[5]=""}
      best=""; for(k in st) if(best==""||st[k]>st[best]) best=k
      PP=na?sprintf("%.1f",p95(na)):""; J=jn?sprintf("%.1f",js/jn):""
      VL=vn?int(100*vl/vn+0.5):""; VA=vc?sprintf("%.1f",vs/vc):""; VM=vc?sprintf("%.1f",vm):""
      printf "%d,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%d,%s,%s,%s,%s,%s,%s,%s\n", s,L[2],A[2],L[3],A[3],L[4],A[4],sig,ifc,vpn,ip,L[5],A[5],vip,M[2],M[3],M[4],PP,J,b,VL,VA,VM,tail6,best,(T?"t":"p"),wg }'
}

launch() { # slot: start this second's probes in the background
  s=$D/s$1; for f in g a b c v; do : > "$s/$f"; done
  pids=""; probe=0
  [ -n "$GW" ] && { ping1 "$s/g" "$GW" & pids="$pids $!"; }
  if [ "$MODE" = t ]; then tcp1 "$s/a" "$T1" & else ping1 "$s/a" "$T1" & fi
  pids="$pids $!"
  ping1 "$s/b" "$T2" & pids="$pids $!"
  [ -n "$T3" ] && { ping1 "$s/c" "$T3" & pids="$pids $!"; }
  # bound to the tunnel interface, so no routing change is needed
  if [ "$VPN" = 1 ] && [ -n "$VDEV" ]; then probe=1; ping1 "$s/v" "$VPN_T" "$VDEV" & pids="$pids $!"; fi
  eval "PIDS_$1=\$pids TS_$1=\$NOW UP_$1=\$UP MD_$1=\$MODE PB_$1=\$probe"
}

emit() { # slot: write the row that was started three seconds ago
  eval "pids=\$PIDS_$1 T=\$TS_$1 U=\$UP_$1 md=\$MD_$1 probe=\$PB_$1"
  [ -n "$T" ] || return 0
  wait $pids 2>/dev/null
  s=$D/s$1; G=""; A=""; B=""; C=""; V=""
  read -r G < "$s/g"; read -r A < "$s/a"; read -r B < "$s/b"; read -r C < "$s/c"; read -r V < "$s/v"
  [ "$probe" = 1 ] || V=x
  echo "$T,$G,$A,$B,$C,$SIG,$IFACE,$VPN,$RIP,$VIP,$V,$ST,$md" >> "$LIVE"
  detect_mode
  minute
}

detect_mode() { # blocked ping alone must not look like an outage
  if [ -n "$A$B" ]; then echo "$U" > "$D/seen"; fi
  if [ "$md" = p ]; then
    if [ -z "$A$B" ]; then
      LOST=$((LOST + 1)); [ "$LOST" = 1 ] && LOSTUP=$U
      [ "$LOST" = 3 ] && : > "$D/kick"
      if [ "$MODE" = p ] && [ "$LOST" -ge 5 ] && [ "$ST" = O ] && [ "${HTTPOK:-0}" -gt "$LOSTUP" ]; then
        MODE=t; LOST=0; BACK=0; event ping "Ping is blocked here but the web works; measuring latency over TCP instead"
      fi
    else LOST=0; fi
  else
    if [ -z "$A" ]; then LOST=$((LOST + 1)); [ "$LOST" = 3 ] && : > "$D/kick"; else LOST=0; fi
    if [ -n "$B" ]; then BACK=$((BACK + 1)); else BACK=0; fi
    if [ "$MODE" = t ] && [ "$BACK" -ge 3 ]; then MODE=p; LOST=0; event ping "Ping works again"; fi
  fi
}

minute() {
  MIN=$((T / 60)); [ "$MIN" = "$LASTMIN" ] && return 0
  if [ -n "$LASTMIN" ]; then
    line=$(aggregate $((LASTMIN * 60)))
    [ -n "$line" ] && { echo "$line" >> "$LOG"; echo "$line" >> "$D/pending.csv"; }
  fi
  LASTMIN=$MIN; mins=$((mins + 1))
  tail -n 120 "$LOG" > "$D/recent.tmp" 2>/dev/null && mv "$D/recent.tmp" "$W/recent.csv"
  tail -n 1440 "$LOG" > "$D/day.tmp" 2>/dev/null && mv "$D/day.tmp" "$W/day.csv"
  [ "$(wc -l < "$LIVE")" -gt 4200 ] && trim "$LIVE" 3600
  # counted in minutes run, not clock time, so a wrong clock cannot skip a save
  [ $((mins % 10)) = 0 ] && flush_pending
  if [ $((mins % 60)) = 0 ]; then trim "$LOG" 10080; trim "$W/events.log" 500; fi
  if [ $((mins % 1440)) = 0 ]; then trim "$P/log.csv" 10080; trim "$P/events.log" 500; fi
  return 0
}

main() {
  mkdir -p "$W" "$P" "$D/s0" "$D/s1" "$D/s2"
  load_conf; flush_pending
  trim "$P/log.csv" 10080; trim "$P/events.log" 500
  trap 'flush_pending; exit 0' TERM INT
  MODE=p; LOST=0; LOSTUP=0; BACK=0; LASTMIN=""; mins=0; n=0; PNOW=""
  IFACE=""; VPN=""; SIG=""; GW=""; ST=""; VDEV=""; RIP=""; VIP=""; HSAGE=""; RX=""; HTTPMS=""; DNSMS=""; HTTPOK=""
  while :; do
    NOW=$(date +%s); uptime_s
    if [ -n "$PNOW" ]; then
      j=$(( (NOW - PNOW) - (UP - PUP) ))
      if [ "$j" -gt 30 ] || [ "$j" -lt -30 ]; then event clock "Router clock was changed by $j seconds"; fi
    fi
    PNOW=$NOW; PUP=$UP
    [ $((n % 30)) = 0 ] && load_conf
    [ -f "$D/ctx" ] && IFS='|' read -r IFACE VPN SIG GW ST VDEV RIP VIP HSAGE RX HTTPMS DNSMS HTTPOK < "$D/ctx"
    slot=$((n % 3))
    emit "$slot"
    launch "$slot"
    n=$((n + 1))
    sleep 1
  done
}

[ -n "$NETMON_LIB" ] || main
