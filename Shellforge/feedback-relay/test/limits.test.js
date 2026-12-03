import { test } from "node:test";
import assert from "node:assert/strict";
import { senderKey, takeDailySlots, underMinuteLimits, DAILY_CAP, SENDER_DAILY_CAP } from "../src/limits.js";
import { DailyLimits, utcDay } from "../src/limiter.js";
import { fakeStorage, fakeLimitsNamespace, everythingStored } from "./fakeLimits.js";

const DAY = Date.UTC(2026, 10, 6, 12);
const NEXT_DAY = DAY + 86_400_000;

test("senderKey", () => {
  assert.equal(senderKey("203.0.113.9"), "203.0.113.9");
  assert.equal(senderKey("2001:db8:1:2:3:4:5:6"), "2001:db8:1:2");
  assert.equal(senderKey("2001:DB8::1"), "2001:db8:0:0");
  assert.equal(senderKey(null), "unknown");
});

test("utcDayIsUTC", () => {
  assert.equal(utcDay(Date.UTC(2026, 10, 6, 23, 59)), "2026-11-06");
});

test("underMinuteLimitsSkipsMissingBindings", async () => {
  assert.equal(await underMinuteLimits({}, "k"), true);
});

test("aLimiterThatThrowsTurnsTheRequestAway", async () => {
  const broken = { limit: async () => { throw new Error("limiter down"); } };
  assert.equal(await underMinuteLimits({ PER_SENDER: broken }, "k"), false);
  assert.equal(await underMinuteLimits({ GLOBAL: broken }, "k"), false);
});

test("aSenderGetsThreeADay", async () => {
  const limits = new DailyLimits({ storage: fakeStorage() });
  assert.equal(SENDER_DAILY_CAP, 3);
  for (let i = 0; i < SENDER_DAILY_CAP; i++) assert.equal(await limits.take("198.51.100.1", DAY), true);
  assert.equal(await limits.take("198.51.100.1", DAY), false);
  assert.equal(await limits.take("198.51.100.2", DAY), true);
  assert.equal(await limits.take("198.51.100.1", NEXT_DAY), true);
});

test("theRelayGetsFiftyADay", async () => {
  const limits = new DailyLimits({ storage: fakeStorage() });
  assert.equal(DAILY_CAP, 50);
  for (let i = 0; i < DAILY_CAP; i++) assert.equal(await limits.take(`198.51.100.${i}`, DAY), true);
  assert.equal(await limits.take("203.0.113.1", DAY), false);
  assert.equal(await limits.take("203.0.113.1", NEXT_DAY), true);
});

// A sender at its cap does not use up a slot of the relay's day.
test("aSenderOverItsCapCostsTheDayNothing", async () => {
  const storage = fakeStorage();
  const limits = new DailyLimits({ storage });
  for (let i = 0; i < SENDER_DAILY_CAP + 5; i++) await limits.take("198.51.100.1", DAY);
  const global = storage.db.prepare("SELECT n FROM counts WHERE who = '*'").get();
  assert.equal(global.n, SENDER_DAILY_CAP);
});

// What KV could not do: requests that arrive together each see the others' counts.
test("concurrentRequestsCannotPassTheCaps", async () => {
  let limits = new DailyLimits({ storage: fakeStorage() });
  let results = await Promise.all(Array.from({ length: 20 }, () => limits.take("198.51.100.1", DAY)));
  assert.equal(results.filter(Boolean).length, SENDER_DAILY_CAP);

  limits = new DailyLimits({ storage: fakeStorage() });
  results = await Promise.all(Array.from({ length: 80 }, (_, i) => limits.take(`2001:db8:${i.toString(16)}:0`, DAY)));
  assert.equal(results.filter(Boolean).length, DAILY_CAP);
});

test("noAddressIsStored", async () => {
  const storage = fakeStorage();
  const limits = new DailyLimits({ storage });
  await limits.take("198.51.100.77", DAY);
  await limits.take("2001:db8:1:2", DAY);
  const stored = everythingStored(storage);
  assert.ok(!stored.includes("198.51.100.77"), stored);
  assert.ok(!stored.includes("2001:db8:1:2"), stored);
});

test("everythingGoesWhenTheDayEnds", async () => {
  const storage = fakeStorage();
  const limits = new DailyLimits({ storage });
  await limits.take("198.51.100.1", DAY);
  assert.deepEqual(storage.alarms, [Date.UTC(2026, 10, 7)]);
  await limits.alarm();
  assert.equal(everythingStored(storage), "[[],[]]");

  // Without the alarm, the next day's first request clears the day before, salt and all.
  await limits.take("198.51.100.1", DAY);
  await limits.take("198.51.100.2", NEXT_DAY);
  const days = storage.db.prepare("SELECT DISTINCT day FROM counts UNION SELECT day FROM salt").all().map((r) => r.day);
  assert.deepEqual(days, ["2026-11-07"]);
});

test("takeDailySlotsAsksTheObject", async () => {
  const namespace = fakeLimitsNamespace();
  for (let i = 0; i < SENDER_DAILY_CAP; i++) assert.equal(await takeDailySlots(namespace, "198.51.100.1", DAY), true);
  assert.equal(await takeDailySlots(namespace, "198.51.100.1", DAY), false);
});

test("aBrokenStoreNeverLetsAPostThrough", async () => {
  await assert.rejects(takeDailySlots(fakeLimitsNamespace({ broken: true }), "198.51.100.1", DAY));
  const noVerdict = {
    idFromName: (n) => n,
    get: () => ({ fetch: async () => Response.json({}) }),
  };
  await assert.rejects(takeDailySlots(noVerdict, "198.51.100.1", DAY));
});
