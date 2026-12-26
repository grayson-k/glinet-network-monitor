#!/bin/sh
# "Test now" button on the page. It can only start the fixed VPN port check: it takes no input.
P=${P:-/root/netmon}
D=${D:-/tmp/netmon}
reply() { printf 'Status: %s\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n\r\n%s\n' "$1" "$2"; exit 0; }
[ "$REQUEST_METHOD" = POST ] || reply "405 Method Not Allowed" "Use the button on the page"
# other websites open in your browser must not be able to press the button
case "$HTTP_ORIGIN" in "http://$HTTP_HOST") ;; *) reply "403 Forbidden" "Not from this page" ;; esac
[ -d "$D/probe.lock" ] && reply "200 OK" running
sh "$P/netmon-wgprobe.sh" </dev/null >/dev/null 2>&1 &
reply "200 OK" started
