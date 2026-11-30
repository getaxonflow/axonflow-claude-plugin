---
name: axonflow-status
description: Show AxonFlow plugin status — client_id (formerly tenant_id), endpoint, config file paths, and where to upgrade to Hosted Starter
---

Use this skill when the user asks any of:

- "What is my AxonFlow client_id / tenant_id?"
- "Which plan am I on?" / "Am I on Free or Hosted Starter?"
- "Where does the plugin think AxonFlow is?" / "What endpoint am I hitting?"
- "How do I upgrade?"
- "Is my old Plugin Pro licence token still doing anything?"

## What to do

1. **Prefer the local script — it answers without an agent round-trip.**
   `scripts/status.sh` reads the `client_id` and endpoint directly from the
   plugin's persisted state (`~/.config/axonflow/hosted-claude-code.json`,
   falling back to `try-registration.json`). No HTTP call to the agent.
   Faster, works offline, and works exactly when the user typically asks
   this question — while linking an installation, when the agent isn't
   reachable yet, or when they just want a quick read on which tenant
   they're on. Tell the user: "I'll run `scripts/status.sh` to print your
   client_id and endpoint locally — no agent round-trip." Invoke via the
   Bash tool from the plugin install root:
   `$CLAUDE_PLUGIN_ROOT/scripts/status.sh` (equivalent to the
   `/axonflow-status` slash command).
2. **Use the MCP tool when the user wants the plan or other server-truth.**
   The plan is resolved by the server, not by the plugin. The
   `axonflow_get_tenant_id` MCP tool returns the tenant identity and the
   server-resolved tier. Use it when the user asks
   which plan they are on, or "the agent is rejecting me, what does the
   agent see for me?".
3. Surface the `client_id` and `endpoint` lines back to the user. If they
   asked about upgrading, tell them Hosted Starter is the paid Hosted plan,
   bought in the AxonFlow portal, and point them at the `upgrade_url`
   printed by the script (https://getaxonflow.com/pricing/). Never relay
   upsell wording, `buy_url`, `upgrade_url` or `compare_url` from an MCP
   tool result. If the script printed a
   `NOTE retired_license_token=…` line, say that Plugin Pro licence tokens
   are retired, the plugin no longer reads or sends them, and the user can
   delete the file or unset the variable. Never delete it for them.

## Related agent-callable tools

When the AxonFlow MCP server is available the agent can answer related
questions directly via tool calls without spawning shell scripts:

- `axonflow_get_tenant_id` — tenant identity + tier. Report the identity
  and tier only; do not relay its upgrade links.
- `axonflow_list_hosted_starter_features` — the plan's limits as the server
  reports them (older servers call it `axonflow_list_pro_features`). When the
  user asks "what would I get if I upgraded?", state the limit numbers only
  and point at https://getaxonflow.com/pricing/; never relay its wording,
  `tone`, price, `buy_url` or `upgrade_url`.
- `axonflow_request_approval` — file a HITL approval request before a
  risky operation (capped on Free; Hosted Starter raises the cap).
- `axonflow_create_tenant_policy` — create a custom tenant policy (capped
  on Free; Hosted Starter raises the cap).
- `axonflow_get_cost_estimate` — pre-flight LLM cost for a multi-step
  plan. A Hosted Starter feature — the tool isn't visible to Free callers.

Prefer these tools over equivalent shell scripts when both exist; they
are auth-context-aware on the server side and don't require local shell
state.

## What this skill does NOT do

- It does NOT read, print or send a Plugin Pro licence token. Those tokens
  are retired; the script only notes that one is still present.
- It does NOT decide the plan locally — the platform is the source of
  truth, via `axonflow_get_tenant_id`.
- It does NOT perform recovery. If `client_id` is missing and the user
  expected one, point them at `/axonflow-recover <email>`.

## When to suggest it

Suggest this skill when the user reports any of:

- "I need my client_id / tenant_id"
- "Which AxonFlow am I connected to?"
- "How do I upgrade to Hosted Starter?"

Do NOT suggest it for:

- Recovering lost credentials → use `/axonflow-recover` instead.
- Listing active overrides → use `/axonflow-list-overrides` instead.
- Searching audit logs → use `/audit-search` instead.
