# Flow-drop reproduction with real sockets

This harness checks with real UDP sockets on Linux whether fresh Sigma1 messages from a new local UDP port
(`network.timing.maxFreshSigma1Sockets`) recover a node when a device on the path drops one UDP flow, that is one
5-tuple, from the controller to the node.

It is a test aid, not part of the library.  It needs root (network namespaces and nftables), Linux, Node.js and a
built matter.js checkout (`npm ci` runs the build).

## Topology

```
 netns ctl-<tag>                                 netns dev-<tag>
 controller.mjs  [fd00:<n>::1] ==== veth ==== [fd00:<n>::2]  examples/device-onoff
 tcpdump (udp port 5540)                         nftables prerouting:
                                                 drop ip6 saddr ctl udp sport <port> dport 5540
```

IPv6 addresses only, so that no IPv4 address gives the controller a second path.  The veth link has no link-local
addresses, so the controller uses the ULA address, as it would for a Thread node behind a border router.  mDNS works on
the veth link, so commissioning uses normal discovery (passcode 20202021, discriminator 3001).

### Multipath variant (`TOPO=multipath`)

```
                  +-- veth -- netns r1-<tag> -- veth --+
 ctl-<tag> [::1 on lo]                                  [::2 on lo] dev-<tag>
                  +-- veth -- netns r2-<tag> -- veth --+
```

After commissioning on the direct link, `run.sh` moves both node addresses to `lo`, deletes the direct link, and adds
an ECMP route over r1 and r2 on both ends, with `net.ipv6.fib_multipath_hash_policy=$MP_POLICY` (0: layer 3 hash,
1: layer 4 hash).  A counter in each router shows which router carries the controller's flow.  That router then drops
all UDP to the device port, as a broken path does.  A fresh port helps only if the hash moves it to the other router.
The router links keep link-local addresses, because neighbor discovery for the gateway needs one when the source
address is on `lo`.

## Files

- `controller.mjs`: commissions the device, keeps the default subscription, toggles endpoint 1 every 10 seconds with
  a connection timeout of 60 seconds, and prints `REPRO <time> OK|FAIL toggle ...` lines.
- `run.sh`: one run.  It sets up the namespaces, starts the device and the controller, waits for 3 successful toggles,
  reads the port of the controller socket with `ss -uanp`, and adds the drop rule in the device namespace (before
  routing, so that the capture in the controller namespace still shows every packet sent).  Then it waits for the
  first successful toggle after the drop or for the end of the window, samples the controller sockets every
  2 seconds, and writes a summary of the flows in the capture.

## Usage

```bash
sudo ./run.sh <tag> <checkout> <maxFreshSigma1Sockets or -> <window seconds> <subnet index>

# baseline: upstream main, setting unset
sudo ./run.sh A /srv/repro/main - 1500 1
# fix present, but off
sudo ./run.sh B /srv/repro/v2 0 1500 2
# fix on
sudo ./run.sh C1 /srv/repro/v2 2 900 3
# multipath, layer 3 and layer 4 hash
sudo TOPO=multipath MP_POLICY=0 ./run.sh M0 /srv/repro/v2 2 900 7
sudo TOPO=multipath MP_POLICY=1 ./run.sh M1 /srv/repro/v2 2 900 8
```

Runs with different tags and subnet indexes can run at the same time.  Output goes to `/srv/repro/results/<tag>`
(`RESULTS` changes the base directory): `run.log` with the `RESULT` line, `controller.log`, `device.log`,
`sockets.log` (time, number of IPv6 controller sockets without mDNS, their ports), `ctl.pcap` (and `path1.pcap`,
`path2.pcap` in the multipath variant), `flows.txt` (packets per capture, controller port and direction, first and
last time relative to the drop), and `ss` and `nft` snapshots.

`TAIL_S` (default 180) sets how long a run continues after the recovery, to show the socket count after the
recovery.
