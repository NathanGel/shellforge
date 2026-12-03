import { handle } from "./handler.js";
export { DailyLimits } from "./limiter.js";

export default {
  fetch: (request, env) => handle(request, env, { fetch: (u, i) => fetch(u, i), now: Date.now }),
};
