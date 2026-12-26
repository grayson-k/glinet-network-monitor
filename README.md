# netmon

A network monitor that runs on a GL.iNet travel router and answers one question: **what is actually broken?** The Wi-Fi hop, the internet, DNS, a sign-in page, the VPN, the kill switch, or the clock.

Built for a GL.iNet Beryl 7 (GL-MT3600BE) on OpenWrt 21.02 with firmware 4.9, used as a Wi-Fi repeater with a WireGuard client. Everything runs on the router. The page is at `http://192.168.8.1:8081`.

netmon only watches. It never changes network, VPN, firewall, or clock settings. The one thing that touches the network setup is the optional [VPN port check](#vpn-port-check), which is off by default.

## Install, upgrade, uninstall

Run these from this folder. `192.168.8.1` is the GL.iNet default address; use your own if you changed it.

| | Command |
|---|---|
| **Install or upgrade** | `ssh root@192.168.8.1 "sh -s" < install.sh` |
| **Uninstall**, keep history and settings | `ssh root@192.168.8.1 "sh -s uninstall" < install.sh` |
| **Uninstall**, delete everything | `ssh root@192.168.8.1 "sh -s purge" < install.sh` |

The installer checks for the tools it needs, installs, then waits until the page is live before it reports success. Upgrades keep your history and `netmon.conf`.

- **Reboots:** netmon starts on its own and restores its history. A power cut can lose up to 10 minutes of history and the last hour of per-second detail.
- **Firmware upgrades:** its files are on the router's keep list, so it survives upgrades done with **Keep Settings** on. After an upgrade without that, or a factory reset, run the installer again.

## Reading the page

The top tile gives the verdict, and the dots under it show each check. Click any tile for details.

| Verdict | Meaning | What to do |
|---|---|---|
| **Sign-in needed** | The network has a sign-in page | Open the link under *Checks* from a device on your Wi-Fi. If devices are blocked too, turn the VPN off first |
| **Devices are blocked** | The router is online, but nothing behind it can get out | Read the reason. If it is the kill switch, fix the VPN or turn it off |
| **Online, VPN down** | The VPN is on but not connected | See *VPN*. The tile warns you if traffic is leaving without the VPN |
| **DNS is failing** | The internet works, but names do not | Try another DNS server in the router's admin page |
| **No DNS for devices** | Only devices behind the router lack DNS | Usually the VPN's own DNS, when the VPN is down |
| **Websites blocked** | Ping works but the web does not | The network is filtering; try another one |
| **Degraded** | Slow or losing packets | The tile says which part: Wi-Fi hop, internet, or VPN |
| **Online, clock is wrong** | The router's time is off by more than 30 seconds | Set it in the admin page. A wrong clock can break the VPN and secure sites |
| **Offline** / **No uplink** | No internet, or not joined to a network | Check the repeater |

**The path diagram** follows your traffic from your devices, through this router and the network it joined, to the internet. The tunnel to your VPN server is shown below it. The first link that is red is usually where the problem is. Click any part for details.

**Ping blocked** is not an outage. netmon notices within seconds and measures latency by opening TCP connections instead. In that mode, a spike of about 1,000 ms usually means one packet was lost and had to be resent.

**This device** is tested by the browser you are using, not by the router. It is the best proof that devices really have internet. It tests that browser's own connection, so it will mislead you if the device is on cellular or its own VPN.

**Copy debug info** collects everything as text. It includes public IPs, MAC addresses, network names, and device names, so check it before sharing. It never includes VPN keys.

## How the checks work

| Check | Method | Every |
|---|---|---|
| Latency and loss | Ping to the upstream router, `1.1.1.1`, `8.8.8.8`, and through the VPN; waits up to 2 seconds, so slow replies count as slow, not lost | 1 s |
| Web and sign-in page | Loads two known test pages; a redirect or a different page means a sign-in page | 15 s, or right after pings stop |
| DNS | Looks up a new random name, so a cached answer cannot hide a failure | 15 s |
| Devices behind the router | Asks the router how it would route a packet from a LAN device, using the VPN policy's own marks, then checks the firewall and the DNS server those devices use | 15 s |
| VPN | Last handshake, bytes received and sent | 5 s |
| Clock | Time server status, and comparison with the time a web server reports | 60 s |
| Public IP and VPN exit IP | Cloudflare's trace page, directly and through the tunnel | 5 min, or on change |

The *Event log* records changes in all of these, including the MAC address the router used to join. A new address can bring a sign-in page back.

### Why devices can be blocked while the router is online

This is how GL.iNet firmware 4.9 behaves with the VPN on, the kill switch on, and no VPN connection:

1. Device traffic is marked for the VPN. The VPN's routing table has only a dead end, and a second rule (`from all iif br-lan blackhole`) drops anything else from the LAN.
2. Device DNS goes to a separate DNS server for the tunnel, which has no upstream servers until the VPN connects.
3. The router's own traffic is not marked, so the router looks perfectly healthy.

It also blocks the sign-in page, which can be exactly what the VPN is waiting for. Turn the VPN off, sign in, then turn it back on.

## VPN port check

Answers: **would my VPN work on this network?** Open the *VPN* section and press **Test now** while the VPN is off. It takes up to 20 seconds, and the result only counts for the network it was run on. While the VPN is on, the section shows whether it is really working instead.

You can also run it by hand:

```sh
ssh root@192.168.8.1 sh /root/netmon/netmon-wgprobe.sh          # the port in your profile
ssh root@192.168.8.1 sh /root/netmon/netmon-wgprobe.sh 51821    # or another UDP port
```

WireGuard stays silent to strangers, so a normal port scan cannot tell "open" from "blocked". This check does one real handshake with your saved profile on a temporary interface called `nmprobe`. That interface has no address, routes, or allowed traffic, and it is removed within about 16 seconds. The check refuses to run while the VPN is on.

| Result | Meaning |
|---|---|
| **reachable** | The port is open and your keys work. If the VPN still fails, look at the router's VPN settings |
| **no answer** | This network blocks it, or the server or its port forward is down. Run it from a phone hotspot: if it works there, this network is the cause |

### Turning the kill switch back on

GL.iNet's kill switch does nothing while the VPN is off. The moment you turn the VPN on, it blocks every device until the VPN connects. On a new network:

1. Sign in to the network first, with the VPN off.
2. Press **Test now**. Go on only if it says **The VPN should work here**.
3. Turn the VPN on, and check that the VPN tile says **Connected**.

If devices get blocked, turn the VPN off in the router's admin page. That page still works when the internet does not.

The check only tests WireGuard over UDP, not other kinds of service. To run it automatically every 30 minutes and on each new network while the VPN is off, set `WG_PROBE=1`.

## Settings

Edit `/root/netmon/netmon.conf` on the router. Changes apply within about 30 seconds. All options are explained in [`src/netmon.conf.example`](src/netmon.conf.example).

## Where things are

| On the router | |
|---|---|
| `/root/netmon/` | Scripts, settings, and saved history (flash) |
| `/tmp/netmon/www/` | The page and live data (RAM) |
| `/etc/init.d/netmon` | The service: `start`, `stop`, `restart` |

| In this repo | |
|---|---|
| `src/` | The source. Edit here |
| `build.sh` | Bundles `src/` into `install.sh` |
| `tests/run.sh` | Tests, using faked router commands. Needs Node.js |

After editing, run `sh build.sh && sh tests/run.sh`. History is kept for 7 days and written to flash every 10 minutes. The columns are described at the top of `src/netmon-sampler.sh`.

If the page does not load:

```sh
/etc/init.d/netmon restart
logread | grep -i netmon
sh /root/netmon/netmon-checks.sh      # run by hand to see errors; Ctrl+C to stop
```

## Limits

- **No password.** Anyone on your LAN can open the page and press *Test now*, which can only run the fixed VPN check. It listens only on the router's LAN address, not on the network the router has joined. Do not forward port 8081.
- **No alerts.** You have to open the page.
- **Device blocking is worked out from the router's rules**, not from real device traffic. *This device* covers the gap for the device you are holding.
- **WireGuard client and IPv4 only.** OpenVPN, Tailscale, the router's WireGuard server, and IPv6 are not checked. The LAN must be a /24, which is the default.
- **A dead tunnel can look connected for up to 3 minutes.** The VPN chart shows the loss straight away.
- **Wrong clock:** samples taken while the clock is wrong keep the wrong time. The event log records when it was corrected.
