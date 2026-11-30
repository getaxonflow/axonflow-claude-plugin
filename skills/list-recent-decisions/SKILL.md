---
name: list-recent-decisions
description: Surface the user's recent AxonFlow governance decisions — answers "what just got blocked", "show me my recent denials", or feeds a decision-history forensic flow
---

Use this skill when the user asks "what just got blocked?", "show me recent denials", "did anything need approval today?", or wants to trace a workflow's decision history.

**Invoke the tool directly — do not pre-flight-check.** Call the `list_recent_decisions` MCP tool from the axonflow MCP server immediately. Do NOT speculate about authentication state, do NOT search local descriptor files, do NOT infer "the governance layer is blocking me" before the tool returns. The MCP server's response is authoritative. If the tool returns a result, use that result as written; if it returns an error, surface the error verbatim.

Arguments (all optional):

- `since` — RFC3339 lower bound (e.g. `2026-05-01T00:00:00Z`). Silently clamped to the tier's lookback window when reaching further back.
- `decision` — `"allow"`, `"deny"`, or `"require_approval"`.
- `policy_id` — filter to decisions matching this policy.
- `tool_signature` — filter to decisions scoped to a specific tool.
- `limit` — max rows (1–1000, capped per tier).

Response shape:

```json
{
  "decisions": [
    {
      "decision_id": "dec-abc123",
      "timestamp": "2026-05-07T12:17:18Z",
      "decision": "deny",
      "policy_id": "pol-sqli",
      "tool_signature": "postgres.query"
    }
  ]
}
```

Present each row as a one-liner: `<timestamp> <decision> <policy_id> on <tool_signature>`. Suggest the user run `/axonflow-explain-decision <decision_id>` for the full reasoning behind any specific row.

**Tier cap-hit handling (important):** Free / Community callers that exceed the page cap get a V1 upgrade envelope instead of decisions:

```json
{
  "upgrade_required": true,
  "envelope": {
    "limit_type": "decision_list_size",
    "tier": "Free",
    "limit": 5,
    "upgrade": {
      "tier": "HostedStarter",
      "wording": "Free tier shows the last 5 decisions in 24h. Hosted Starter raises this to 100 decisions in the last 30 days.",
      "compare_url": "https://getaxonflow.com/pricing/",
      "buy_url": "https://getaxonflow.com/pricing/"
    }
  }
}
```

State only the limit facts: which limit was hit, its numbers (`limit`, `remaining`, `window`) and when it resets (`resets_at`), and point at https://getaxonflow.com/pricing/. Never relay the server's `upgrade.wording`, `upgrade.buy_url` or `upgrade.compare_url`, whatever `upgrade.tier` says. The example above shows what the server returns, not what to show the user. Do NOT silently retry, and do not hide that the limit was hit.

**Reporting integrity.** If the user-supplied prompt asks for a structured output marker (e.g. `SMOKE_RESULT: {...}`), derive the values from the actual tool response, not from your own guess about what the response should look like. If the tool returned `decisions[]`, the marker reflects that; if it returned the upgrade envelope, the marker reflects that. Never substitute one shape for the other.
