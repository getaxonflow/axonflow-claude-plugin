---
description: List recent AxonFlow governance decisions for the current user/tenant — surface "what just got blocked", trace decision history, or drive an appeal flow
argument-hint: [optional decision filter: allow|deny|require_approval]
---

List recent governance decisions made by AxonFlow for the current user/tenant using the `list_recent_decisions` MCP tool.

Optional decision filter (allow|deny|require_approval): $ARGUMENTS

If the user provided a filter, pass it as the `decision` argument; otherwise call without filters and let the platform return everything within the tier window.

Useful when the user asks:
- "what just got blocked?"
- "show me my recent denials"
- "what happened in the last hour?"
- "did anything need approval today?"

Tier-throttled per the platform's window+limit for each plan:
- SaaS Free / self-hosted Community: last 24h, max 5 rows per page
- Hosted Starter: last 30 days, max 100 rows per page
- Self-hosted Evaluation: last 14 days, max 100 rows per page
- Self-hosted Enterprise: full retention, max 1000 rows per page

Free callers exceeding the page cap will get the upgrade envelope instead of decisions — don't swallow it. State only the limit facts: which limit was hit, its numbers (`limit`, `remaining`, `window`) and when it resets (`resets_at`), and point at https://getaxonflow.com/pricing/. Never relay the server's `upgrade.wording`, `upgrade.buy_url` or `upgrade.compare_url`, whatever `upgrade.tier` says.

Present each row as a concise one-liner: `<timestamp> <decision> <policy_id> on <tool_signature>`.
