import assert from "node:assert/strict";
import { test } from "node:test";

import { encodeBase64Url } from "../base64url";
import { maxBodyBytes, maxPayloadLength } from "../notify";
import { handleRegisterPushDevice, RegisterError, type RegisterDeps } from "../register";
import { openTicket, parseTicketKeys, TicketKeyConfigError } from "../ticket";

const keys = parseTicketKeys(
  JSON.stringify({
    current: "k2",
    keys: {
      k1: encodeBase64Url(Buffer.alloc(32, 1)),
      k2: encodeBase64Url(Buffer.alloc(32, 2)),
    },
  }),
);
const fid = "cR1oNotARealFid_123456";
const token = "fcm-test-token:APA91bNotARealTokenButLongEnough";

function deps(overrides: Partial<RegisterDeps> = {}): {
  deps: RegisterDeps;
  logs: unknown[];
} {
  const logs: unknown[] = [];
  return {
    logs,
    deps: {
      keys: () => keys,
      nowSeconds: () => 1760000123,
      randomBytes: (size) => Buffer.alloc(size, 0xab),
      log: (entry) => logs.push(entry),
      ...overrides,
    },
  };
}

test("registration seals the FID and a new device id under the current key", () => {
  const { deps: d, logs } = deps();
  const result = handleRegisterPushDevice({ fid, platform: "ios" }, d);
  assert.equal(result.deviceId, encodeBase64Url(Buffer.alloc(16, 0xab)));
  assert.ok(result.ticket.startsWith("v1.k2."));
  assert.ok(!result.ticket.includes(fid));
  assert.deepEqual(openTicket(keys, result.ticket), {
    target: { fid },
    deviceId: result.deviceId,
    issuedAt: 1760000123,
    platform: "ios",
  });
  assert.deepEqual(logs, [{ outcome: "registered", platform: "ios", target: "fid" }]);
});

test("an app build from before FID registration still registers its token", () => {
  const { deps: d, logs } = deps();
  const result = handleRegisterPushDevice({ token, platform: "android" }, d);
  assert.deepEqual(openTicket(keys, result.ticket)?.target, { token });
  assert.ok(!result.ticket.includes(token));
  assert.ok(!JSON.stringify(logs).includes(token));
  assert.equal((logs[0] as { target?: string }).target, "token");
});

test("a ticket says when the app posts its own notifications", () => {
  const { deps: d } = deps();
  const flagged = handleRegisterPushDevice(
    { fid, platform: "android", appNotifications: true },
    d,
  );
  assert.equal(openTicket(keys, flagged.ticket)?.appNotifications, true);
  for (const appNotifications of [undefined, false, "true", 1]) {
    const result = handleRegisterPushDevice(
      { fid, platform: "android", appNotifications },
      d,
    );
    assert.equal(openTicket(keys, result.ticket)?.appNotifications, undefined);
  }
});

test("only iOS FID registrations seal a bounded ActivityKit update token", () => {
  const { deps: d, logs } = deps();
  const liveActivityToken = "ab".repeat(64);
  const data = { fid, platform: "ios", liveActivityToken };
  const result = handleRegisterPushDevice(data, d);
  assert.equal(openTicket(keys, result.ticket)?.liveActivityToken, liveActivityToken);
  assert.ok(!JSON.stringify({ result, logs }).includes(liveActivityToken));
  for (const other of [
    { ...data, platform: "android" },
    { ...data, fid: undefined, token },
    ...[123, null, "", "xx".repeat(20), "a".repeat(33), "ff".repeat(193)].map(
      (value) => ({ ...data, liveActivityToken: value }),
    ),
  ]) {
    const ordinary = handleRegisterPushDevice(other, d);
    assert.equal(openTicket(keys, ordinary.ticket)?.liveActivityToken, undefined);
  }
});

test("the largest activity registration leaves room for a full host event", () => {
  const keyId = "k".repeat(32);
  const longest = { current: keyId, keys: new Map([[keyId, Buffer.alloc(32, 1)]]) };
  const { deps: d } = deps({ keys: () => longest });
  const liveActivityToken = "ac".repeat(192);
  const { ticket } = handleRegisterPushDevice(
    { fid: "f".repeat(64), deviceId: "d".repeat(64), platform: "ios", liveActivityToken },
    d,
  );
  assert.equal(openTicket(longest, ticket)?.liveActivityToken, liveActivityToken);
  const event = {
    ticket,
    kind: "permission",
    collapse: "c".repeat(64),
    payload: "p".repeat(maxPayloadLength),
  };
  assert.ok(Buffer.byteLength(JSON.stringify(event)) <= maxBodyBytes);
});

test("an existing device id is kept across re-registration", () => {
  const { deps: d } = deps();
  const result = handleRegisterPushDevice(
    { fid, platform: "android", deviceId: "keepThisDeviceId_123" },
    d,
  );
  assert.equal(result.deviceId, "keepThisDeviceId_123");
});

test("tickets under a dropped key id stop opening", () => {
  const { deps: d } = deps();
  const result = handleRegisterPushDevice({ fid, platform: "ios" }, d);
  const rotated = parseTicketKeys(
    JSON.stringify({ current: "k1", keys: { k1: encodeBase64Url(Buffer.alloc(32, 1)) } }),
  );
  assert.equal(openTicket(rotated, result.ticket), null);
});

test("bad requests are invalid-argument", () => {
  const cases: unknown[] = [
    null,
    "token",
    { platform: "ios" },
    { token: "short", platform: "ios" },
    { token: `${token} space`, platform: "ios" },
    { fid: "short", platform: "ios" },
    { fid: token, platform: "ios" },
    { fid: 42, platform: "ios" },
    { fid, token, platform: "ios" },
    { fid, platform: "web" },
    { fid, platform: "ios", deviceId: "bad id" },
  ];
  for (const data of cases) {
    const { deps: d } = deps();
    assert.throws(
      () => handleRegisterPushDevice(data, d),
      (error: unknown) =>
        error instanceof RegisterError && error.code === "invalid-argument",
    );
  }
});

test("missing keys are an internal error", () => {
  const { deps: d } = deps({
    keys: () => {
      throw new TicketKeyConfigError("missing");
    },
  });
  assert.throws(
    () => handleRegisterPushDevice({ fid, platform: "ios" }, d),
    (error: unknown) => error instanceof RegisterError && error.code === "internal",
  );
});

test("the keys secret is validated", () => {
  for (const raw of [
    undefined,
    "",
    "{",
    "[]",
    JSON.stringify({ current: "k1", keys: {} }),
    JSON.stringify({ current: "k1", keys: { k1: "c2hvcnQ" } }),
    JSON.stringify({ current: "bad id", keys: {} }),
  ]) {
    assert.throws(() => parseTicketKeys(raw), TicketKeyConfigError);
  }
});
