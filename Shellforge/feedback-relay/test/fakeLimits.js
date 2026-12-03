// A DailyLimits Durable Object on Node's own SQLite, behind a fake namespace binding, so tests
// run the real SQL. `broken` makes the object answer 500, as a failing store would.
import { DatabaseSync } from "node:sqlite";
import { DailyLimits } from "../src/limiter.js";

export function fakeStorage() {
  const db = new DatabaseSync(":memory:");
  const storage = {
    db,
    alarms: [],
    setAlarm: async (ms) => storage.alarms.push(ms),
    sql: {
      exec: (query, ...bindings) => {
        const statement = db.prepare(query);
        const rows = /^\s*SELECT/i.test(query) ? statement.all(...bindings) : (statement.run(...bindings), []);
        return { toArray: () => rows };
      },
    },
  };
  return storage;
}

export function fakeLimitsNamespace({ broken = false } = {}) {
  const storage = fakeStorage();
  const object = new DailyLimits({ storage });
  const namespace = {
    storage,
    object,
    calls: 0,
    idFromName: (name) => name,
    get: () => ({
      fetch: async (url, init) => {
        namespace.calls += 1;
        if (broken) return new Response("boom", { status: 500 });
        return object.fetch(new Request(url, init));
      },
    }),
  };
  return namespace;
}

// Every value stored, as one string, to look for what must not be there.
export function everythingStored(storage) {
  const tables = storage.db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all();
  return JSON.stringify(tables.map(({ name }) => storage.db.prepare(`SELECT * FROM ${name}`).all()));
}
