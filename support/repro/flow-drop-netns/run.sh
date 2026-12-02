#!/bin/bash
# One run: a device and a controller in two network namespaces, then drop the controller's UDP flow to the device.
#
# Usage: sudo ./run.sh <tag> <built checkout> <maxFreshSigma1Sockets or -> <window seconds> <subnet index>
#
# "-" leaves maxFreshSigma1Sockets unset (needed for upstream main, which does not know the setting).
# The run ends when a toggle succeeds after the drop plus TAIL_S seconds (default 180), or after the window.
# Output goes to $RESULTS/<tag> (default /srv/repro/results).
#
# TOPO=multipath: after commissioning on the direct link, route the traffic over two router namespaces with ECMP
# (net.ipv6.fib_multipath_hash_policy=$MP_POLICY, default 0) and drop all UDP to the device port on the router that
# carries the controller's flow.
set -euo pipefail

TAG=$1 REPO=$(realpath "$2") FRESH=$3 WINDOW=$4 NET=$5
TAIL_S=${TAIL_S:-180}
TOPO=${TOPO:-direct} MP_POLICY=${MP_POLICY:-0}
HERE=$(dirname "$(realpath "$0")")
OUT=${RESULTS:-/srv/repro/results}/$TAG
CTL=ctl-$TAG DEV=dev-$TAG CIF=c-$TAG DIF=d-$TAG
CTL_IP=fd00:$NET::1 DEV_IP=fd00:$NET::2
NAMESPACES=("$CTL" "$DEV" "r1-$TAG" "r2-$TAG")

rm -rf "$OUT" && mkdir -p "$OUT"
now() { date -u +%FT%T.%3NZ; }
log() { echo "RUN $(now) $*" | tee -a "$OUT/run.log"; }
in_ctl() { ip netns exec "$CTL" "$@"; }
in_dev() { ip netns exec "$DEV" "$@"; }

SAMPLER=""
cleanup() {
    [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null || true
    for signal in TERM KILL; do
        for ns in "${NAMESPACES[@]}"; do
            ip netns pids "$ns" 2>/dev/null | xargs -r kill -s "$signal" 2>/dev/null || true
        done
        sleep 2
    done
    for ns in "${NAMESPACES[@]}"; do ip netns del "$ns" 2>/dev/null || true; done
}
trap cleanup EXIT

# IPv6 Matter UDP sockets of the controller (mDNS excluded), as "<count> <port,port,...>"
ctl_sockets() {
    in_ctl ss -6 -uanpH | awk '/users:/ && $4 !~ /:5353$/ { n = split($4, a, ":"); p[a[n]] = 1; c++ }
        END { s = ""; for (k in p) s = s (s == "" ? "" : ",") k; print c + 0, (s == "" ? "-" : s) }'
}

# veth pair <ns1> <if1> <addr1> <ns2> <if2> <addr2> <addr_gen_mode> with /64 addresses.  addr_gen_mode 1 creates no
# link-local addresses.
link() {
    ip link add "$2" netns "$1" type veth peer name "$5" netns "$4"
    ip netns exec "$1" sysctl -qw "net.ipv6.conf.$2.addr_gen_mode=$7"
    ip netns exec "$4" sysctl -qw "net.ipv6.conf.$5.addr_gen_mode=$7"
    ip -n "$1" addr add "$3/64" dev "$2" nodad
    ip -n "$4" addr add "$6/64" dev "$5" nodad
    ip -n "$1" link set "$2" up
    ip -n "$4" link set "$5" up
}

# Replace the direct link by the paths ctl - r1 - dev and ctl - r2 - dev.  The node addresses move to lo and keep
# their value, so the controller keeps the operational address it found with mDNS on the direct link.
route_via_routers() {
    local i r
    for i in 1 2; do
        r=r$i-$TAG
        ip netns add "$r"
        ip -n "$r" link set lo up
        ip netns exec "$r" sysctl -qw net.ipv6.conf.all.forwarding=1
        # Neighbor discovery to a gateway needs a link-local address when the source address is on another interface
        link "$CTL" "c$i-$TAG" "fd00:$NET:$i::1" "$r" "r${i}c-$TAG" "fd00:$NET:$i::2" 0
        link "$DEV" "d$i-$TAG" "fd00:$NET:1$i::1" "$r" "r${i}d-$TAG" "fd00:$NET:1$i::2" 0
        ip -n "$r" route add "$CTL_IP/128" via "fd00:$NET:$i::1"
        ip -n "$r" route add "$DEV_IP/128" via "fd00:$NET:1$i::1"
        ip netns exec "$r" nft -f - <<NFT
table inet repro {
    chain to_device {
        type filter hook forward priority filter; policy accept;
        ip6 daddr $DEV_IP udp dport 5540 counter
    }
}
NFT
        in_ctl tcpdump -i "c$i-$TAG" -n -U -w "$OUT/path$i.pcap" udp port 5540 2>>"$OUT/tcpdump.log" &
    done
    in_ctl ip addr add "$CTL_IP/128" dev lo
    in_dev ip addr add "$DEV_IP/128" dev lo
    in_ctl ip link del "$CIF"
    for ns in "$CTL" "$DEV"; do ip netns exec "$ns" sysctl -qw "net.ipv6.fib_multipath_hash_policy=$MP_POLICY"; done
    in_ctl ip route add "$DEV_IP/128" src "$CTL_IP" nexthop via "fd00:$NET:1::2" nexthop via "fd00:$NET:2::2"
    in_dev ip route add "$CTL_IP/128" src "$DEV_IP" nexthop via "fd00:$NET:11::2" nexthop via "fd00:$NET:12::2"
    in_ctl ip -6 route show >"$OUT/routes-ctl.txt"
}

forwarded_to_device() { ip netns exec "$1" nft list chain inet repro to_device | grep -o 'packets [0-9]*' | head -1 | cut -d' ' -f2; }

log "tag=$TAG repo=$REPO commit=$(git -C "$REPO" rev-parse --short HEAD) maxFreshSigma1Sockets=$FRESH window=${WINDOW}s" \
    "topo=$TOPO$([ "$TOPO" = multipath ] && echo " fib_multipath_hash_policy=$MP_POLICY")"

ip netns add "$CTL"
ip netns add "$DEV"
for ns in "$CTL" "$DEV"; do ip -n "$ns" link set lo up; done
# No link-local addresses on the direct link: the controller would otherwise use the link-local address that mDNS also
# announces, which a Thread node behind a border router does not have
link "$CTL" "$CIF" "$CTL_IP" "$DEV" "$DIF" "$DEV_IP" 1

in_ctl tcpdump -i "$CIF" -n -U -w "$OUT/ctl.pcap" udp port 5540 2>"$OUT/tcpdump.log" &

in_dev env MATTER_PATH_ROOT="$OUT/dev-storage" MATTER_PASSCODE=20202021 MATTER_DISCRIMINATOR=3001 \
    MATTER_UNIQUEID="repro-$TAG" MATTER_LOG_LEVEL=info \
    node "$REPO/examples/device-onoff/dist/esm/DeviceNode.js" >"$OUT/device.log" 2>&1 &

# Copy the controller into the checkout, so that it imports that checkout's matter.js
cp "$HERE/controller.mjs" "$REPO/.repro-controller.mjs"
ctl_env=(MATTER_PATH_ROOT="$OUT/ctl-storage" MATTER_LOG_LEVEL=info TOGGLE_INTERVAL_S=10)
[ "$FRESH" != - ] && ctl_env+=(MAX_FRESH_SIGMA1_SOCKETS="$FRESH")
in_ctl env "${ctl_env[@]}" node "$REPO/.repro-controller.mjs" >"$OUT/controller.log" 2>&1 &

ok_count() { grep -c '^REPRO .* OK toggle' "$OUT/controller.log" || true; }
first_ok_after() { awk -v t="$1" '$1 == "REPRO" && $2 > t && $3 == "OK" { print $2; exit }' "$OUT/controller.log"; }

for _ in $(seq 180); do [ "$(ok_count)" -ge 3 ] && break; sleep 1; done
[ "$(ok_count)" -ge 3 ] || { log "controller not ready"; tail -30 "$OUT/controller.log"; exit 1; }

if [ "$TOPO" = multipath ]; then
    SWITCHED=$(now)
    route_via_routers
    log "routed via r1-$TAG and r2-$TAG"
    for _ in $(seq 60); do [ -n "$(first_ok_after "$SWITCHED")" ] && break; sleep 1; done
    [ -n "$(first_ok_after "$SWITCHED")" ] || { log "no successful toggle over the routers"; exit 1; }
fi

in_ctl ss -uanp >"$OUT/ss-before-drop.txt"
read -r count ports < <(ctl_sockets)
[ "$count" = 1 ] || { log "expected 1 controller socket, found $count ($ports)"; exit 1; }
PORT=$ports

(while sleep 2; do echo "$(now) $(ctl_sockets)"; done) >"$OUT/sockets.log" &
SAMPLER=$!

if [ "$TOPO" = multipath ]; then
    BROKEN=""
    for r in "r1-$TAG" "r2-$TAG"; do [ "$(forwarded_to_device "$r")" -gt 0 ] && BROKEN=$BROKEN$r; done
    case $BROKEN in r1-"$TAG" | r2-"$TAG") ;; *) log "flow not on exactly one router: '$BROKEN'"; exit 1 ;; esac
    ip netns exec "$BROKEN" nft add rule inet repro to_device ip6 daddr "$DEV_IP" udp dport 5540 counter drop
    T0=$(now)
    log "DROP all UDP to [$DEV_IP]:5540 on $BROKEN, which carries the flow from port $PORT, at $T0"
    NFT_NS=$BROKEN
else
    in_dev nft -f - <<NFT
table inet repro {
    chain pre {
        type filter hook prerouting priority raw; policy accept;
        ip6 saddr $CTL_IP ip6 daddr $DEV_IP udp sport $PORT udp dport 5540 counter drop
    }
}
NFT
    T0=$(now)
    log "DROP flow [$CTL_IP]:$PORT -> [$DEV_IP]:5540 at $T0"
    NFT_NS=$DEV
fi

deadline=$(($(date +%s) + WINDOW))
RECOVERED=""
while [ "$(date +%s)" -lt "$deadline" ]; do
    RECOVERED=$(first_ok_after "$T0")
    [ -n "$RECOVERED" ] && break
    sleep 2
done

if [ -n "$RECOVERED" ]; then
    log "RECOVERED at $RECOVERED, observing sockets for ${TAIL_S}s"
    in_ctl ss -uanp >"$OUT/ss-after-recovery.txt"
    sleep "$TAIL_S"
else
    log "NOT RECOVERED within ${WINDOW}s"
fi

in_ctl ss -uanp >"$OUT/ss-end.txt"
ip netns exec "$NFT_NS" nft list ruleset >"$OUT/nft-end.txt"
kill "$SAMPLER"

secs() { date -d "$1" +%s.%N; }
t0=$(secs "$T0")
rec_s=-
[ -n "$RECOVERED" ] && rec_s=$(awk -v a="$t0" -v b="$(secs "$RECOVERED")" 'BEGIN { printf "%.1f", b - a }')
max_sockets=$(awk '{ if ($2 > m) m = $2 } END { print m + 0 }' "$OUT/sockets.log")
read -r end_count end_ports < <(ctl_sockets)
dropped=$(grep drop "$OUT/nft-end.txt" | grep -o 'packets [0-9]*' | cut -d' ' -f2)

# Per capture and flow (controller port, direction): packets, first and last seen, in seconds relative to the drop
for pcap in "$OUT"/*.pcap; do
    echo "== $(basename "$pcap")"
    tcpdump -nr "$pcap" -tt 2>/dev/null | awk -v t0="$t0" -v ctl="$CTL_IP" '
        { split($3, s, "."); split($5, d, "."); sub(":", "", d[2])
          key = (s[1] == ctl ? "ctl:" s[2] " -> dev:" d[2] : "dev:" s[2] " -> ctl:" d[2])
          if (!(key in n)) { first[key] = $1 - t0; order[++k] = key }
          n[key]++; last[key] = $1 - t0 }
        END { printf "%-28s %8s %10s %10s\n", "flow", "packets", "first_s", "last_s"
              for (i = 1; i <= k; i++) printf "%-28s %8d %10.1f %10.1f\n", order[i], n[order[i]], first[order[i]], last[order[i]] }'
done >"$OUT/flows.txt"

log "RESULT tag=$TAG fresh=$FRESH topo=$TOPO recovered=$([ -n "$RECOVERED" ] && echo yes || echo no) recovery_s=$rec_s" \
    "drop_port=$PORT dropped_packets=$dropped max_sockets=$max_sockets end_sockets=$end_count end_ports=$end_ports"
cat "$OUT/flows.txt"
