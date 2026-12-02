/**
 * @license
 * Copyright 2022-2026 Matter.js Authors
 * SPDX-License-Identifier: Apache-2.0
 */

// Commission the example device once, keep its subscription, toggle it every TOGGLE_INTERVAL_S seconds and print one
// line per result.  run.sh reads the "OK"/"FAIL" lines.  Run it from a built checkout with MATTER_PATH_ROOT set.

import { NetworkClient, Seconds, ServerNode } from "@matter/main";
import { OnOffClient } from "@matter/main/behaviors/on-off";

const env = process.env;
const interval = Number(env.TOGGLE_INTERVAL_S ?? 10) * 1000;
const fresh = env.MAX_FRESH_SIGMA1_SOCKETS;

const log = (...args) => console.log(`REPRO ${new Date().toISOString()}`, ...args);

// Upstream main has no maxFreshSigma1Sockets, so the run for main leaves the variable unset
const controller = await ServerNode.create({
    id: "controller",
    network: fresh === undefined ? {} : { timing: { maxFreshSigma1Sockets: Number(fresh) } },
});
await controller.start();
log(`controller started, maxFreshSigma1Sockets=${fresh ?? "(unset)"}`);

let peer = controller.peers.get("device");
if (peer === undefined) {
    peer = await controller.peers.commission({
        id: "device",
        passcode: Number(env.DEVICE_PASSCODE ?? 20202021),
        discriminator: Number(env.DEVICE_DISCRIMINATOR ?? 3001),
    });
    log("commissioned");
}
await peer.start();

const light = peer.parts.get(1);
light.eventsOf(OnOffClient).onOff$Changed.on(value => log(`REPORT onOff=${value}`));
peer.eventsOf(NetworkClient).subscriptionStatusChanged.on(active => log(`SUBSCRIPTION active=${active}`));

for (let n = 1; ; n++) {
    const start = Date.now();
    try {
        await light.commandsOf(OnOffClient).toggle(undefined, { connectionTimeout: Seconds(60) });
        log(`OK toggle #${n} ${Date.now() - start}ms`);
    } catch (e) {
        log(`FAIL toggle #${n} ${Date.now() - start}ms ${e?.constructor?.name}: ${e?.message}`);
    }
    await new Promise(resolve => setTimeout(resolve, Math.max(0, start + interval - Date.now())));
}
