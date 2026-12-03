export const DAILY_CAP = 50;
export const SENDER_DAILY_CAP = 3;

// The per-sender key: the address itself for IPv4, the /64 prefix for IPv6.
export function senderKey(ip) {
  if (typeof ip !== "string" || ip === "") return "unknown";
  const value = ip.trim().toLowerCase();
  if (!value.includes(":")) return value;
  if (value.includes(".")) return value.slice(value.lastIndexOf(":") + 1); // ::ffff:1.2.3.4
  const [head, tail] = value.split("::");
  const front = head === "" ? [] : head.split(":");
  const back = tail === undefined || tail === "" ? [] : tail.split(":");
  const groups = tail === undefined ? front : [...front, ...Array(Math.max(0, 8 - front.length - back.length)).fill("0"), ...back];
  return groups
    .slice(0, 4)
    .map((g) => (/^[0-9a-f]{1,4}$/.test(g) ? parseInt(g, 16).toString(16) : g))
    .join(":");
}

// A missing binding skips that limit (README: wrangler may refuse [[ratelimits]]). One that
// throws turns the request away: a broken limiter never lets a post through.
export async function underMinuteLimits(env, key) {
  for (const [binding, bindingKey] of [[env.PER_SENDER, key], [env.GLOBAL, "global"]]) {
    if (!binding) continue;
    try {
      if (!(await binding.limit({ key: bindingKey })).success) return false;
    } catch {
      return false;
    }
  }
  return true;
}

// The sender's and the whole relay's daily caps, taken together and exactly by the DailyLimits
// Durable Object (limiter.js). Anything but its clear yes throws, and the handler answers 500:
// a broken store never lets a post through.
export async function takeDailySlots(namespace, sender, nowMs) {
  const stub = namespace.get(namespace.idFromName("daily"));
  const res = await stub.fetch("https://limits.internal/take", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ sender, nowMs }),
  });
  if (!res.ok) throw new Error(`limits answered ${res.status}`);
  const { ok } = await res.json();
  if (typeof ok !== "boolean") throw new Error("limits answered without a verdict");
  return ok;
}
