// The daily caps, held in one Durable Object so they are exact: requests reach it one at a
// time, and each one reads and raises its counts in a single synchronous stretch of SQL that
// no other request can interleave with. KV could not do that: concurrent requests read the same
// count, all passed, and overwrote each other's increments.
//
// No IP address is stored. A sender is kept as SHA-256 of a random salt for the day and its
// sender key; the salt and every count go when the UTC day ends (an alarm clears them, and any
// request on a later day does too).
import { DAILY_CAP, SENDER_DAILY_CAP } from "./limits.js";

const DAY_MS = 86_400_000;
const GLOBAL = "*";

export const utcDay = (nowMs) => new Date(nowMs).toISOString().slice(0, 10);

export class DailyLimits {
  constructor(ctx) {
    this.storage = ctx.storage;
    this.sql = ctx.storage.sql;
    this.sql.exec("CREATE TABLE IF NOT EXISTS salt (day TEXT PRIMARY KEY, value TEXT NOT NULL)");
    this.sql.exec(
      "CREATE TABLE IF NOT EXISTS counts (day TEXT NOT NULL, who TEXT NOT NULL, n INTEGER NOT NULL, PRIMARY KEY (day, who))",
    );
  }

  // POST {"sender": "<sender key>", "nowMs": <ms>} answers {"ok": true} when the post may go
  // ahead (both counts are then raised), else {"ok": false}.
  async fetch(request) {
    const { sender, nowMs } = await request.json();
    if (typeof sender !== "string" || !Number.isFinite(nowMs)) return Response.json({ error: "input" }, { status: 400 });
    return Response.json({ ok: await this.take(sender, nowMs) });
  }

  async take(sender, nowMs) {
    const day = utcDay(nowMs);
    const who = await this.pseudonym(day, sender);
    // From here to the return, nothing awaits: no other request runs in between.
    this.forgetOtherDays(day);
    const count = (key) => this.sql.exec("SELECT n FROM counts WHERE day = ? AND who = ?", day, key).toArray()[0]?.n ?? 0;
    if (count(who) >= SENDER_DAILY_CAP || count(GLOBAL) >= DAILY_CAP) return false;
    for (const key of [who, GLOBAL]) {
      this.sql.exec(
        "INSERT INTO counts (day, who, n) VALUES (?, ?, 1) ON CONFLICT (day, who) DO UPDATE SET n = n + 1",
        day,
        key,
      );
    }
    await this.storage.setAlarm(Date.parse(`${day}T00:00:00Z`) + DAY_MS);
    return true;
  }

  // The end of the UTC day: everything goes.
  async alarm() {
    this.sql.exec("DELETE FROM counts");
    this.sql.exec("DELETE FROM salt");
  }

  forgetOtherDays(day) {
    this.sql.exec("DELETE FROM counts WHERE day <> ?", day);
    this.sql.exec("DELETE FROM salt WHERE day <> ?", day);
  }

  async pseudonym(day, sender) {
    const fresh = Array.from(crypto.getRandomValues(new Uint8Array(32)), (b) => b.toString(16).padStart(2, "0")).join("");
    this.sql.exec("INSERT OR IGNORE INTO salt (day, value) VALUES (?, ?)", day, fresh);
    const salt = this.sql.exec("SELECT value FROM salt WHERE day = ?", day).toArray()[0].value;
    const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${salt}\n${sender}`));
    return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
  }
}
