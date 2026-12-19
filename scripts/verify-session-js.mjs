#!/usr/bin/env node
/**
 * Deterministic verification of the built api-daemon shared/session.js
 * extracted from an installed Capyloon .deb (no mocked patch diffs—runs
 * against the actual packaged http_root/api/v1/shared/*.js files).
 *
 * Tests:
 *   1. Exponential backoff delays passed to setTimeout across 4 token failures
 *      (baseline passes a Function => ToNumber(fn)=NaN => 0ms; patched passes 1000, 2000, 4000, 8000, 8000).
 *   2. FinalizationRegistry unregister behavior on disconnect (43fe4642).
 *   3. session.connected transition to false even when onsessiondisconnected is omitted (bc28ea51).
 */
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const sharedDir = process.argv[2];
if (!sharedDir) {
  console.error("Usage: verify-session-js.mjs <uncompressed-shared-dir>");
  process.exit(2);
}

const sessionPath = path.join(sharedDir, "session.js");
const sessionSource = fs.readFileSync(sessionPath, "utf8");
const sessionSha256 = crypto.createHash("sha256").update(sessionSource).digest("hex");

// Instrument FinalizationRegistry and setTimeout before importing session.js
let registerCalls = [];
let unregisterCalls = [];
class TrackedFinalizationRegistry {
  constructor(cb) {
    this.cb = cb;
  }
  register(target, heldValue, unregisterToken) {
    registerCalls.push({
      heldValue,
      hasUnregisterToken: unregisterToken !== undefined,
    });
  }
  unregister(token) {
    unregisterCalls.push({ hasToken: token !== undefined });
    return true;
  }
}

const scheduled = [];
globalThis.FinalizationRegistry = TrackedFinalizationRegistry;
globalThis.location = { host: "contacts.localhost:8081" };
globalThis.setTimeout = (fn, delay) => {
  scheduled.push({
    fn,
    delayType: typeof delay,
    delayValue: typeof delay === "number" ? delay : Number(delay),
    rawDelay: typeof delay === "function" ? "<Function>" : delay,
  });
  return scheduled.length;
};

let tokenAttempts = 0;
let reconnectCalls = 0;
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  writable: true,
  value: {
    b2g: {
      externalapi: {
        getToken() {
          tokenAttempts += 1;
          if (tokenAttempts <= 4) {
            return Promise.reject(new Error(`simulated daemon down #${tokenAttempts}`));
          }
          return Promise.resolve(`token-${tokenAttempts}`);
        },
      },
    },
  },
});

const { Session } = await import(pathToFileURL(sessionPath).href);

// Scenario 1: disconnect with tracked object + 4 token failures + 5th succeeds
const s1 = new Session();
s1.services = { 1: "ContactsManager" };
s1.connected = true;
s1.lazy_reconnect = true;
s1.session_state = { onsessiondisconnected() {}, onsessionconnected() {} };
s1.reconnect = () => {
  reconnectCalls += 1;
};
s1.registerObject({ id: 42, service_id: 1 });
s1.set_transport_state("closed");

// Drive up to 6 timer steps cleanly
for (let i = 0; i < 6 && scheduled.length > i; i += 1) {
  scheduled[i].fn();
  await new Promise((r) => setImmediate(r));
  await new Promise((r) => setImmediate(r));
}

// Scenario 2: disconnect when session_state omits onsessiondisconnected callback
const s2 = new Session();
s2.services = {};
s2.connected = true;
s2.lazy_reconnect = false;
s2.session_state = {};
s2.set_transport_state("closed");

const result = {
  session_js_sha256: sessionSha256,
  has_unregister_method: typeof s1.unRegisterObjects === "function",
  register_with_unregister_token: registerCalls.some((c) => c.hasUnregisterToken),
  unregister_called_on_disconnect: unregisterCalls.length > 0,
  unregister_call_count: unregisterCalls.length,
  connected_cleared_without_callback: s2.connected === false,
  token_attempts: tokenAttempts,
  reconnect_calls: reconnectCalls,
  scheduled_delays: scheduled.map((s) => ({
    delay_type: s.delayType,
    raw_delay: s.rawDelay,
    coerced_ms: Number.isNaN(s.delayValue) ? 0 : s.delayValue,
  })),
};

console.log(JSON.stringify(result, null, 2));
