#!/bin/sh
# Tests with faked router commands. Usage: sh tests/run.sh   (needs node for the page test)
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d) || exit 1
trap 'rm -rf "${T:?}"' EXIT
fail=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected [$3], got [$2]"; fail=1; fi; }
export NETMON_LIB=1 D="$T/d" W="$T/d/www" P="$T/p" RESOLVD="$T/resolv" NETDIR="$T/net" UPF="$T/uptime" LEASES="$T/leases" FAKE="$T/fake"
mkdir -p "$D/s0" "$D/s1" "$D/s2" "$W" "$P" "$RESOLVD" "$NETDIR/wgclient1" "$FAKE" "$T/bin"
echo "1000.00 1" > "$UPF"
PATH="$T/bin:$PATH"
fake() { cat > "$T/bin/$1"; chmod +x "$T/bin/$1"; }

# ---------- sampler ----------
( . src/netmon-sampler.sh; load_conf
  HTTPMS=80; DNSMS=20; HSAGE=33; RX=999
  # 5 blocked pings, then TCP mode: no loss, no false bad seconds
  i=0; while [ $i -lt 60 ]; do
    if [ $i -lt 5 ]; then echo "$((6000+i)),4,,,,-50,wwan,0,,,x,O,p"; else echo "$((6000+i)),4,30,,,-50,wwan,0,,,x,O,t"; fi; i=$((i+1)); done > "$LIVE"
  aggregate 6000 > "$T/agg1"
  # ordinary ping minute with one 1200 ms spike and one lost ping
  i=0; while [ $i -lt 60 ]; do a=20; [ $i = 10 ] && a=1200; [ $i = 20 ] && a=; echo "$((6060+i)),4,$a,20,,-50,wwan,1,,,40,O,p"; i=$((i+1)); done >> "$LIVE"
  aggregate 6060 > "$T/agg2" )
f() { cut -d, -f"$2" "$1"; }
is "blocked ping: no loss reported" "$(f "$T/agg1" 4)" 0
is "blocked ping: no bad seconds" "$(f "$T/agg1" 20)" 0
is "blocked ping: mode t, state O" "$(f "$T/agg1" 26,27)" "O,t"
is "29 columns" "$(awk -F, '{print NF}' "$T/agg1")" 29
is "spike over 1 s is kept as the max" "$(f "$T/agg2" 16)" 1200.0
is "lost ping counted" "$(f "$T/agg2" 4)" 2
is "bad seconds" "$(f "$T/agg2" 20)" 2
is "handshake and bytes logged" "$(f "$T/agg2" 28,29)" "33,999"

mode() { # state http_ok_uptime -> resulting mode after 6 lost pings starting at uptime 100
  ( . src/netmon-sampler.sh; MODE=p; LOST=0; BACK=0; md=p; A=""; B=""; ST=$1; HTTPOK=$2
    for U in 100 101 102 103 104 105; do detect_mode; done; echo $MODE ); }
is "ping blocked, web ok -> TCP" "$(mode O 103)" t
is "web result older than the loss is not trusted" "$(mode O 90)" p
is "real outage stays an outage" "$(mode N 90)" p

# ---------- checks ----------
fake ip <<'E'
#!/bin/sh
case "$*" in
  "-4 -o addr show br-lan") echo "9: br-lan inet 192.168.8.1/24 brd x scope global br-lan" ;;
  "rule") cat "$FAKE/rule" ;;
  "route get "*) a="$*"; m=${a##* }; [ -f "$FAKE/route.$m" ] || { echo "RTNETLINK answers: Invalid argument" >&2; exit 2; }; echo "1.1.1.1 from 192.168.8.253 dev $(cat "$FAKE/route.$m") mark $m" ;;
  "neigh show") n=0; for s in REACHABLE DELAY PROBE STALE; do n=$((n+1)); echo "192.168.8.$((n+10)) dev br-lan lladdr aa:bb:cc:00:00:0$n $s"; done ;;
esac
E
fake iptables <<'E'
#!/bin/sh
case "$*" in *mangle*) cat "$FAKE/mangle" ;; *) echo "-A zone_wan_dest_ACCEPT -o apcli0 -m comment --comment x -j ACCEPT" ;; esac
E
fake uci <<'E'
#!/bin/sh
case "$*" in
  *"show route_policy") cat "$FAKE/policy" ;;
  *"show network") echo "network.wgclient1=interface" ;;
  *"wgclient1.disabled") cat "$FAKE/disabled" ;;
esac
E
fake wg <<'E'
#!/bin/sh
printf 'k\tk\t1\toff\n'; cat "$FAKE/wg"
E
fake nslookup <<'E'
#!/bin/sh
cat "$FAKE/dns"
E
fake timeout <<'E'
#!/bin/sh
shift; "$@"
E
for c in iwinfo iw bridge brctl; do printf '#!/bin/sh\nexit 0\n' | fake $c; done
echo "*** Can't find x: No answer" > "$FAKE/dns"
now=$(date +%s)

lan() { # prints LAN/why/via/dns/killswitch/vpn-state
  ( . src/netmon-checks.sh; UP=1000; UPX=1000; VBAD=900; DNS=ok; ST=O; check_vpn; check_lan; echo "$LAN/$LANWHY/$LANVIA/$LANDNS/$KS/$VST" ); }

# VPN switched off
echo 1 > "$FAKE/disabled"; : > "$FAKE/mangle"; : > "$FAKE/policy"; : > "$FAKE/wg"; echo "32766: from all lookup main" > "$FAKE/rule"
echo apcli0 > "$FAKE/route.0"
is "VPN off: devices go out directly" "$(lan)" "ok//uplink/ok/off/off"

# profile on, no handshake, kill switch rules as GL.iNet firmware 4.9 creates them
echo 0 > "$FAKE/disabled"
printf 'pub\t(none)\t203.0.113.9:51820\t0.0.0.0/0\t0\t0\t1480\t25\n' > "$FAKE/wg"
printf "route_policy.@rule[0].enabled='1'\nroute_policy.@rule[0].killswitch='1'\n" > "$FAKE/policy"
cat > "$FAKE/rule" <<'E'
6000:	from all fwmark 0x1000/0xf000 lookup 1001
9910:	not from all fwmark 0/0xf000 blackhole
9920:	from all iif br-lan blackhole
E
cat > "$FAKE/mangle" <<'E'
-A ROUTE_POLICY -m addrtype ! --dst-type LOCAL -j TUNNEL1_ROUTE_POLICY
-A TUNNEL1_ROUTE_POLICY -m comment --comment "TUNNEL1 rule for set mark" -m mark --mark 0x0/0xf000 -j MARK --set-xmark 0x1000/0xf000
E
rm -f "$FAKE/route.0"; : > "$RESOLVD/resolv.conf.wgclient1"
is "VPN on but not connected: kill switch blocks devices" "$(lan)" "blocked/killswitch//fail/blocking/nohs"

# healthy VPN: the kill switch rule exists but devices are fine
echo wgclient1 > "$FAKE/route.0x1000"; echo "nameserver 10.0.0.1" > "$RESOLVD/resolv.conf.wgclient1"
printf 'pub\t(none)\t203.0.113.9:51820\t0.0.0.0/0\t%s\t5000\t1480\t25\n' "$((now-40))" > "$FAKE/wg"
is "VPN up: devices use the tunnel" "$(lan)" "ok//vpn/ok/armed/up"
printf 'pub\t(none)\t203.0.113.9:51820\t0.0.0.0/0\t%s\t5000\t1480\t25\n' "$((now-900))" > "$FAKE/wg"
is "dead tunnel still routed: devices blocked" "$(PRX=5000 lan)" "blocked/killswitch//fail/blocking/stale"

dns() { ( . src/netmon-checks.sh; echo "$1" > "$FAKE/dns"; dns_ok x y && echo ok || echo fail ); }
is "DNS: no such name still means DNS works" "$(dns "*** Can't find x: No answer")" ok
is "DNS: refused means failing" "$(dns "** server can't find x: REFUSED")" fail

net() { ( . src/netmon-checks.sh; UP=1000; DEV=apcli0; changed() { false; }; check_net; echo "$ST/$HTTP/$DNS" ); }
fake curl <<'E'
#!/bin/sh
. "$FAKE/curl"
E
echo "*** Can't find x: No answer" > "$FAKE/dns"
echo 'printf "302|0.1|http://portal.example/login"' > "$FAKE/curl";           is "sign-in page redirect" "$(net)" "P/portal/ok"
echo 'printf "204|0.1|"' > "$FAKE/curl";                                      is "web ok" "$(net)" "O/ok/ok"
echo "** server can't find x: SERVFAIL" > "$FAKE/dns"
echo 'case "$*" in *https*) printf 301;; *) printf "000|0|";; esac' > "$FAKE/curl"; is "DNS failure, internet up" "$(net)" "D/fail/fail"
echo 'case "$*" in *https*) printf 000;; *) printf "000|0|";; esac' > "$FAKE/curl"; is "no internet" "$(net)" "N/fail/fail"

( . src/netmon-checks.sh; NOW=1000; collect_clients )
is "device states" "$(awk -F'|' 'NR>1{print $1,$6}' "$W/clients.txt" | sort | cut -d' ' -f2 | tr '\n' ' ')" "online online online idle "

# the offset must not include time that passed since the web check
is "clock offset" "$( . src/netmon-checks.sh; http_epoch() { echo 5000; }; HDATE=x; HNOW=4900; check_clock; echo "$CLKOFF $CLOCK" )" "-100 wrong"

# three passes of the real loop: catches variables overwritten between functions
fake ubus <<'E'
#!/bin/sh
[ "$1" = list ] && echo network.interface.wwan
exit 0
E
fake sleep <<'E'
#!/bin/sh
exit 0
E
printf '#!/bin/sh\necho apcli0\n' | fake jsonfilter
rm -f "$W/status.txt"
( . src/netmon-checks.sh; check_sys() { :; }; write_diag() { [ "$TICK" -lt 2 ] || exit 0; }; due() { true; }; main ) 2> "$T/err"
is "main loop runs and publishes status" "$(grep -c '^state=' "$W/status.txt" 2>/dev/null) $(cat "$T/err")" "1 "

# ---------- test button
mkdir -p "$T/p"; echo 'touch "$D/ran"' > "$T/p/netmon-wgprobe.sh"
cgi() { rm -f "$D/ran"; REQUEST_METHOD=$1 HTTP_HOST=r:8081 HTTP_ORIGIN=$2 sh src/vpntest.cgi | head -1 | tr -d '\r'; }
is "button: GET refused" "$(cgi GET http://r:8081)" "Status: 405 Method Not Allowed"
is "button: other sites refused" "$(cgi POST http://evil.example)" "Status: 403 Forbidden"
is "button: starts from the page" "$(cgi POST http://r:8081)" "Status: 200 OK"
printf "route_policy.@rule[0].enabled='0'\nroute_policy.@rule[0].killswitch='1'\n" > "$FAKE/policy"; echo 1 > "$FAKE/disabled"; : > "$FAKE/mangle"; : > "$FAKE/rule"; echo apcli0 > "$FAKE/route.0"
echo "*** Can't find x: No answer" > "$FAKE/dns"
is "kill switch on in settings, VPN off" "$(lan)" "ok//uplink/ok/set/off"

# ---------- installer ----------
sh build.sh "$T/install.sh" >/dev/null && cmp -s install.sh "$T/install.sh"; is "install.sh matches src/" $? 0
for s in src/*.sh; do case $s in *install*) ;; *) sh -n "$s" || fail=1 ;; esac; done
node tests/page.js || fail=1
[ $fail = 0 ] && echo "All tests passed"
exit $fail
