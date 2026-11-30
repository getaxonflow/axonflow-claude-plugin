---
description: Save a self-hosted/Enterprise Basic-auth credential locally for the AxonFlow MCP connection and hooks
argument-hint: --self-hosted <org_id> <license_key>
---

Persist a self-hosted / Enterprise Basic-auth credential to the plugin's local config.

`$ARGUMENTS` begins with `--self-hosted` followed by `<org_id> <license_key>`. Persist a base64 Basic-auth credential to `~/.config/axonflow/self-hosted-auth.json` so BOTH the MCP `headersHelper` and the per-call hooks can authenticate to your self-hosted/Enterprise agent even when `AXONFLOW_AUTH` is not exported into every subprocess (the gap behind axonflow-claude-plugin#94). This mirrors the durable on-disk credential Community-SaaS already caches in `try-registration.json`. **Precedence: the `AXONFLOW_AUTH` env var always wins; this file is the fallback.** Run:

```
$CLAUDE_PLUGIN_ROOT/scripts/login.sh --self-hosted '<org_id>' '<license_key>'
```

Surface the helper's `OK …` / `ERR …` line verbatim. The credential takes effect on the next governed tool call (hooks) and on the next Claude Code session start (MCP `headersHelper`).

---

If the user passes an `AXON-...` token instead, do not run anything else: the helper refuses it. Plugin Pro licence tokens are retired and are no longer saved or sent. Tell the user that Hosted Starter is the paid Hosted plan: they subscribe in the AxonFlow portal and link this installation with `node scripts/hosted-link.mjs` from the plugin's install directory (see the README's Community SaaS section). An existing `~/.config/axonflow/license-token.json` is ignored and can be deleted.
