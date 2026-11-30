---
description: Show your AxonFlow client_id, the endpoint the hooks reach, and where to upgrade to Hosted Starter
---

Print a one-screen status for the AxonFlow plugin so the user can find their `client_id` (formerly `tenant_id`), confirm which endpoint governed calls reach, and see where to upgrade.

This command takes no arguments.

Run the plugin's `status.sh` helper using the `Bash` tool:

```
$CLAUDE_PLUGIN_ROOT/scripts/status.sh
```

The helper resolves the same way the runtime hooks do — `AXONFLOW_ENDPOINT` if set, otherwise the Community SaaS at `https://try.getaxonflow.com` — and reads the protected `hosted-claude-code.json` link, falling back to the legacy `try-registration.json`, for the `client_id`. The plan itself is resolved by the server: the `tier=` line says so, and the `axonflow_get_tenant_id` MCP tool returns the server-resolved tier.

Output is line-oriented (`OK  field=value`-style), so render it back to the user verbatim, then add:

> "For Hosted, open the verified Portal and run `scripts/hosted-link.mjs` to link this installation. Hosted Starter is the paid Hosted plan and is bought in the AxonFlow portal. If a legacy registration was lost, run `/axonflow-recover <email>`; reloading alone no longer registers a tenant."

If the output has a `NOTE retired_license_token=…` line, tell the user that Plugin Pro licence tokens are retired, the plugin no longer reads or sends them, and they can delete the file or unset the variable. Do not delete it for them.

If the helper exits non-zero, surface the `ERR …` line verbatim.
