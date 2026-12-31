// OpenCode model failover plugin.
//
// On a model request that fails for a retryable reason, switch the session to
// the next model in the agent's chain and ask the retry machinery to run the
// request again. The chain stops at its last link: once a session is on that
// model the plugin leaves the failure alone, so the error surfaces as usual.
//
// The chains hold the models the OpenCode agents in
// hosts/nxc/hermes/configuration.nix use (worker-free, worker, scout-primary,
// research-primary). Keep them in step with that file: if an agent's model is
// changed there and not here, no chain step matches and failover is off for
// that agent.
//
//   worker-free       opencode/deepseek-v4.1-flash-free
//                     -> minimax-coding-plan/DeepSeek-Flash
//                     -> opencode-go/deepseek-v4.1-flash
//   worker            minimax-coding-plan/DeepSeek-Flash
//                     -> opencode-go/deepseek-v4.1-flash
//   scout-primary     minimax-coding-plan/MiniMax-M3.1-Flash
//                     -> claude-agent/haiku (variant medium)
//   research-primary  minimax-coding-plan/MiniMax-M3.1-Flash
//                     -> claude-agent/haiku (variant high)
//
// A switch sets the session's model only; this plugin does not touch the
// session's agent, prompt or permission block.

const CHAINS = {
  "worker-free": [
    { providerID: "opencode", id: "deepseek-v4.1-flash-free" },
    { providerID: "minimax-coding-plan", id: "DeepSeek-Flash" },
    { providerID: "opencode-go", id: "deepseek-v4.1-flash" },
  ],
  worker: [
    { providerID: "minimax-coding-plan", id: "DeepSeek-Flash" },
    { providerID: "opencode-go", id: "deepseek-v4.1-flash" },
  ],
  "scout-primary": [
    { providerID: "minimax-coding-plan", id: "MiniMax-M3.1-Flash" },
    { providerID: "claude-agent", id: "haiku", variant: "medium" },
  ],
  "research-primary": [
    { providerID: "minimax-coding-plan", id: "MiniMax-M3.1-Flash" },
    { providerID: "claude-agent", id: "haiku", variant: "high" },
  ],
};

const chainFor = (agent) =>
  typeof agent === "string" && Object.prototype.hasOwnProperty.call(CHAINS, agent)
    ? CHAINS[agent]
    : null;

const sameModel = (a, b) => a?.providerID === b?.providerID && a?.id === b?.id;

// Only errors another provider can plausibly fix: rate limit, quota, 5xx,
// timeout and transport failures. A numeric 4xx status other than 429 is left
// alone.
const retryable = (error) => {
  if (error == null) return false;
  const pattern =
    /rate.?limit|quota|overload|timeout|timed out|fetch failed|network|socket|ECONNRESET|ETIMEDOUT/i;
  if (typeof error === "string") return pattern.test(error);
  const status = typeof error.status === "number" ? error.status : null;
  if (status === 429 || (status !== null && status >= 500)) return true;
  if (status !== null && status >= 400 && status < 500) return false;
  return pattern.test(`${error.type ?? ""} ${error.message ?? ""}`);
};

// sessionID -> the last model this plugin switched that session to. If the
// same target would be chosen again (the switch did not take on the session's
// model), skip it so the hook cannot spin, and leave the decision alone so the
// native retry policy and the error surface.
const lastSwitch = new Map();

export default {
  // The host validates a plugin's default export as { id, effect | setup }:
  // without `id` the module is refused with "Plugin must export a default
  // definition with an id and an effect or setup function".
  id: "failover",
  async setup(ctx) {
    if (typeof ctx?.session?.hook !== "function" || typeof ctx?.session?.switchModel !== "function") {
      console.log("[failover] session hook API unavailable; failover inactive");
      return;
    }
    try {
      await ctx.session.hook("retry", async (input) => {
        try {
          const chain = chainFor(input?.agent);
          if (chain == null || !retryable(input.error)) return;
          const index = chain.findIndex((ref) => sameModel(ref, input.model));
          if (index === -1) return;
          const next = chain[index + 1];
          if (next === undefined) return; // last link: let the failure surface
          const target = `${next.providerID}/${next.id}${next.variant ? `#${next.variant}` : ""}`;
          if (lastSwitch.get(input.sessionID) === target) return; // already tried
          await ctx.session.switchModel({ sessionID: input.sessionID, model: next });
          lastSwitch.set(input.sessionID, target);
          if (lastSwitch.size > 512) lastSwitch.delete(lastSwitch.keys().next().value);
          input.decision = { retry: true, delay: 0 };
          console.log(
            `[failover] ${input.agent} ${input.model.providerID}/${input.model.id} -> ${target}` +
              ` (${input.error?.status ?? input.error?.type ?? "error"})`,
          );
        } catch (err) {
          console.log(`[failover] error: ${err?.message ?? err}`);
        }
      });
    } catch (err) {
      console.log(`[failover] hook registration failed: ${err?.message ?? err}`);
    }
  },
};
