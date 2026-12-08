# AxonFlow Plugin for Claude Code

**Runtime governance for Claude Code: block dangerous commands before they run, scan every tool output for PII and secrets, and keep a compliance-grade audit trail — without leaving your terminal.**

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](./LICENSE)
[![Claude Code plugin](https://img.shields.io/badge/Claude%20Code-plugin-7c3aed)](https://docs.claude.com/claude-code/plugins)

> **→ Full integration walkthrough:** **[docs.getaxonflow.com/docs/integration/claude-code](https://docs.getaxonflow.com/docs/integration/claude-code/)** — architecture, policy examples, latency numbers, troubleshooting, and the 10 MCP tools the platform exposes.

> **Upgrade strongly recommended.** AxonFlow ships substantial monthly security and quality hardening; staying on the latest major is the security-supported release line. [Latest release](https://github.com/getaxonflow/axonflow-claude-plugin/releases/latest) · [Security advisories](https://github.com/getaxonflow/axonflow-claude-plugin/security/advisories)

---

## Try it in one minute, no deployment

**AxonFlow Agent Guardrails** is AxonFlow's hosted MCP connector at `https://mcp.getaxonflow.com/mcp`. Add it to your assistant and sign in with your email address. You do not need an AxonFlow deployment, policies or agents first; your first connection creates a Hosted organization with a monthly trial, and no card is needed.

**[Add to Claude](https://claude.ai/directory/axonflow)**

It gives your assistant four read-only checks: review an MCP or agent setup for risky tools and secrets written into the configuration, mask personal data and secrets in text, check whether an agent action would be allowed, blocked or need approval (with the rule that decided it), and list the rule sets it checks against.

In Claude Code, add it from the terminal and sign in:

```bash
claude mcp add --transport http axonflow https://mcp.getaxonflow.com/mcp
claude mcp login axonflow
```

Every answer from the connector is **advisory**: it says what AxonFlow's built-in rules would decide. To enforce policy on every Claude Code tool call as it happens, install this plugin against an AxonFlow deployment, as described below. See the [connector reference](https://docs.getaxonflow.com/docs/mcp/public-connector/).

---

## Why you'd add this

Claude Code is Anthropic's official CLI — a fast, agentic coding assistant that edits files, runs shell commands, and calls MCP servers. It's excellent at developer productivity. It was never designed to be the layer where your security and compliance team lives.

The gaps start surfacing the moment Claude Code moves from one developer's laptop to a team or production setting:

| Production requirement | Claude Code alone | With this plugin |
|---|---|---|
| Policy enforcement before tool execution | Hooks available, no governance logic | **80+ built-in policies evaluated on every governed tool call** |
| Dangerous command blocking (`rm -rf /`, reverse shells, `curl \| bash`) | Not addressed | **Blocked before execution with decision context** |
| PII / secrets detection in tool outputs | Developer responsibility | **Auto-scan; Claude is instructed to use redacted version** |
| SQL-injection detection on MCP queries | MCP server's problem | **30+ patterns evaluated on every MCP tool call** |
| Compliance-grade audit trail | Session logs, not compliance-formatted | **Every governed call recorded with policies, decision, duration** |
| Decision explainability after a block | Generic hook failure message | **`decision_id` surfaced in deny reason; `explain_decision` MCP tool returns the full record** |
| Self-service, time-bounded exceptions | Not available | **`create_override` with mandatory justification, fully audited** |
| Cloud metadata / SSRF / path traversal blocking | Not addressed | **Built in** |

You get all of that with zero change to how developers use Claude Code. Hooks fire automatically, the deny message tells you why, MCP tools are there when you want to investigate or unblock yourself.

---

## How it works

```
Claude selects a tool (Bash, Write, Edit, NotebookEdit, mcp__*)
    │
    ▼
PreToolUse hook fires automatically
    │ → check_policy("claude_code.Bash", "rm -rf /")
    │
    ├─ BLOCKED → Claude receives denial reason with decision_id + risk_level,
    │            can call explain_decision / create_override to unblock
    │
    └─ ALLOWED → Tool executes normally
                      │
                      ▼
                 PostToolUse hook fires automatically
                      │ → audit_tool_call(tool, input, output)  [non-blocking]
                      │ → check_output(tool result for PII/secrets)
                      │
                      ├─ Sensitive data found → Claude instructed to use
                      │                          redacted version in its reply
                      └─ Clean → Silent
```

**Governed tools:** `Bash`, `Write`, `Edit`, `NotebookEdit`, and all MCP server tools (`mcp__*`). Read-only tools (`Read`, `Glob`, `Grep`) are not governed by default — they don't modify state or send data externally.

**Fail behavior:**
- Hosted AxonFlow unreachable (network) → tool call denied
- Hosted refusal, server fault, or missing policy decision → tool call denied
- Self-hosted AxonFlow unreachable (network) → fail-open, tool execution continues
- AxonFlow auth/config error → fail-closed, tool call denied until config is fixed
- PostToolUse failures → never block (audit and PII scan are best-effort)

---

## Where this kicks in during real coding

### 1. The MCP data-exposure problem

A developer connects an MCP server to a production database for debugging. Claude Code queries customer records. Results flow through the conversation with PII intact. Session logs exist but they aren't structured for compliance queries.

**With the plugin:** `check_policy` fires before the MCP query runs (SQL injection scan, policy scan), `check_output` scans the result for SSN / credit card / email / phone / API keys, and `audit_tool_call` records the full interaction with matched policies and decision ID.

### 2. The accidental production change

A developer types *"fix the database issue."* Claude Code picks a `Bash` tool and runs a migration against prod. The command ran because nothing stopped it.

**With the plugin:** a dynamic policy scoped to production patterns matches, the call is denied with a decision ID, and Claude surfaces the deny reason in the REPL. A developer can call `explain_decision` to see exactly which policy family triggered, then `create_override` with justification if they have the authority — all without leaving the session.

### 3. The security-review block

A team wants to deploy Claude Code at scale and security says no: *"No policy enforcement on MCP queries, PII flows through conversations unchecked, bash commands aren't governed, audit trail isn't compliance-ready, no approval gates."*

**With the plugin:** every one of those gaps is filled at the plugin layer. The productivity surface doesn't change.

---

## Take a governed plugin rollout into production

Solo developers and self-serve teams can use the free 90-day [Plugin Evaluation License](https://getaxonflow.com/plugins/evaluation-license?utm_source=readme_plugin_claude_eval) to validate hook behavior, policy packs, and override workflows.

### See AxonFlow in Action

Videos covering different angles of the platform:

- **[Product demos: Platform + Fraud & Risk](https://getaxonflow.com/demo/?utm_source=github&utm_medium=readme&utm_campaign=product_demo&utm_content=axonflow-claude-plugin)** - runtime enforcement, HITL approvals, audit evidence, cost visibility, and agentic payment controls
- **[Community Quickstart walkthrough (2 min)](https://youtu.be/BSqU1z0xxCo)** - governed calls, PII blocking, Gateway Mode with LangChain/CrewAI, and MAP from YAML
- **[Architecture deep dive (12 min)](https://youtu.be/Q2CZ1qnquhg)** - how the control plane works, policy enforcement flow, and multi-agent planning
- **[Plugin setup and usage walkthrough](https://youtu.be/_dlnX_xLYmU)** - install AxonFlow and watch governance fire on real coding work (PII redaction, production-change guardrails, audit trail)

### Plugin Evaluation Tier (Free 90-day License)

Outgrown Community on a real plugin install? Evaluation unlocks the capacity and features that matter for plugin users — without moving to Enterprise yet:

| Capability | Community | Evaluation (Free) | Enterprise |
|---|---|---|---|
| Tenant policies | 20 | 50 | Unlimited |
| Org-wide policies | 0 | 5 | Unlimited |
| Audit retention | 3 days | 14 days | Up to 10 years |
| HITL approval gates | — | 25 pending, 24h expiry | Unlimited, 24h |
| Evidence export (CSV/JSON) | — | 5,000 records · 14d window · 3/day | Unlimited |
| Policy simulation | — | 300/day | Unlimited |
| Session overrides (self-service unblock) | — | — | Enterprise-only |

Org-wide policies and session overrides are **Enterprise-only** — those are the actual upgrade triggers for plugin users.

[Get a free Plugin Evaluation license](https://getaxonflow.com/plugins/evaluation-license?utm_source=readme_plugin_claude_eval)

---

## Privacy notice

**Read before installing.** AxonFlow [Community SaaS](https://docs.getaxonflow.com/docs/deployment/community-saas/) at `try.getaxonflow.com` is the zero-config endpoint the plugin uses if neither `AXONFLOW_ENDPOINT` nor `AXONFLOW_AUTH` is configured. In that mode, governed tool inputs (tool name + arguments) and outbound message bodies are checked by AxonFlow's policy enforcement endpoint. **Community SaaS is for early exploration only** — not for production workloads, regulated environments, real user data, personal data, or any other sensitive information. It is offered "as is" on a best-effort basis with no SLA, no warranties, and no commitment to retention, deletion, or incident-response timelines.

For any serious use, choose one of the following instead:

1. **[Self-host AxonFlow Community Edition](https://docs.getaxonflow.com/docs/deployment/self-hosted/)** — runs entirely on your infrastructure and keeps data within your boundary. Recommended for any real workload. The in-README quick start is in [Step 1](#step-1-install-the-axonflow-platform) below.
2. **Community Edition with an [Evaluation License](https://docs.getaxonflow.com/docs/deployment/evaluation-rollout-guide/)** — for production use with real users or clients on the open core; adds production-fit limits and license-gated features. Free 90-day [evaluation license](https://getaxonflow.com/plugins/evaluation-license).
3. **[AxonFlow Enterprise](https://docs.getaxonflow.com/docs/deployment/community-to-enterprise-migration/)** — production-grade governance, regulatory-grade controls, SLOs, and contractual commitments suitable for regulated industries. Contact [hello@getaxonflow.com](mailto:hello@getaxonflow.com).

To skip Community SaaS entirely: set `AXONFLOW_ENDPOINT` to a self-hosted AxonFlow URL. That points the plugin at your own instance; no Hosted credential is loaded. Get the AxonFlow platform from [getaxonflow/axonflow](https://github.com/getaxonflow/axonflow) and follow the [Getting Started](https://docs.getaxonflow.com/docs/getting-started/) guide for the Docker Compose setup. Set `AXONFLOW_TELEMETRY=off` to disable the anonymous 7-day heartbeat.

LLM provider keys never leave the user's machine in any mode — Claude Code makes the LLM calls; AxonFlow only enforces policies and records audit trails.

---

## Install

This is a **three-step** install: stand up the AxonFlow platform, add the plugin to Claude Code, then point the plugin at the platform. The plugin alone does not enforce policy — its hook scripts are thin clients that talk to an AxonFlow agent gateway. If the platform is not installed and reachable, governed tool calls have nothing to evaluate against. **Skipping Step 3 is the most common mistake**: the platform is running locally but the plugin still falls back to Community SaaS because no `AXONFLOW_ENDPOINT` is configured.

### Step 1: install the AxonFlow platform

For any real workload, run AxonFlow on your own infrastructure via Docker Compose:

```bash
git clone https://github.com/getaxonflow/axonflow.git
cd axonflow && docker compose up -d

# verify
curl -s http://localhost:8080/health | jq .
```

Follow the [Getting Started](https://docs.getaxonflow.com/docs/getting-started/) guide for prerequisites (Docker Engine or Desktop, Docker Compose v2, 4 GB RAM, 10 GB disk) and the [Self-Hosted Deployment Guide](https://docs.getaxonflow.com/docs/deployment/self-hosted/) for production options. For production with real users or clients, run Community Edition with a free 90-day [Evaluation License](https://docs.getaxonflow.com/docs/deployment/evaluation-rollout-guide/) or [AxonFlow Enterprise](https://docs.getaxonflow.com/docs/deployment/community-to-enterprise-migration/).

> Skipping Step 1 makes the plugin fall back to the [Community SaaS](https://docs.getaxonflow.com/docs/deployment/community-saas/) endpoint at `try.getaxonflow.com` for early exploration only. **Do not skip Step 1 for any real workload** — see the [Privacy notice](#privacy-notice) above.

### Step 2: install the plugin

Add this repo as a custom marketplace (recommended):

```
/plugin marketplace add getaxonflow/axonflow-claude-plugin
/plugin install axonflow
```

The same from a terminal. The marketplace registers as `axonflow`, so the plugin's id is `axonflow@axonflow`:

```bash
claude plugin marketplace add getaxonflow/axonflow-claude-plugin
claude plugin install axonflow@axonflow
```

To move an existing install to the latest release, run `claude plugin marketplace update axonflow`, then `claude plugin update axonflow@axonflow`, and restart Claude Code. `claude plugin list` shows the installed version and whether it is enabled.

Or load locally for testing:

```bash
git clone https://github.com/getaxonflow/axonflow-claude-plugin.git
claude --plugin-dir /path/to/axonflow-claude-plugin
```

Use one of the install methods above. Availability in `/plugin > Discover` depends on the host marketplace listing.

### Step 3: point the plugin at the platform

Without this step the plugin targets Hosted but does not create a tenant or auto-detect a locally running AxonFlow. Set `AXONFLOW_ENDPOINT` (and `AXONFLOW_AUTH` if you have credentials):

```bash
# Self-hosted local agent — that alone flips mode to self-hosted, no other env var needed
export AXONFLOW_ENDPOINT=http://localhost:8080

# Self-hosted remote agent with credentials
export AXONFLOW_ENDPOINT=https://axonflow.your-company.com
export AXONFLOW_AUTH=$(echo -n "your-client-id:your-client-secret" | base64)
```

Always set `AXONFLOW_ENDPOINT` together with `AXONFLOW_AUTH`. The hooks send a credential with no endpoint to `http://localhost:8080`, but the MCP connection's URL defaults to Hosted, so the MCP connection never sends that credential: its AxonFlow MCP tools connect only once `AXONFLOW_ENDPOINT` is set.

The hooks log a one-line canary on stderr confirming the active mode, on the first call of each UTC day and whenever the endpoint or mode changes (`AXONFLOW_VERBOSE=1` logs it on every call):

```
[AxonFlow] Connected to AxonFlow at http://localhost:8080 (mode=self-hosted)
```

If the canary says `mode=community-saas` after you ran Step 1, the plugin is still hitting `try.getaxonflow.com` because Step 3 was skipped or `AXONFLOW_ENDPOINT` is unset. Fix Step 3 and reload.

## Hosted plans

Hosted has four plans. All are billed monthly, and the paid plans carry a 14-day refund. Plans and prices: https://getaxonflow.com/saas-pricing/.

| Plan | Price | Governed events | Requests per minute | Seats | Audit retention | Cases |
|---|---|---|---|---|---|---|
| Free | $0 | 1,000 per UTC day | 25 | 1 | 3 days | none |
| Hosted Starter | $9.99/month | 100,000 per month | 120 | 2 | 30 days | 100 per month |
| Hosted Team | $99.99/month | 1,500,000 per month | 750 | 5 | 90 days | 2,000 per month |
| Hosted Scale | $499.99/month | 10,000,000 per month | 5,000 | 25 | 365 days | 20,000 per month |

At a governed-event or request limit, AxonFlow stops governing that tenant until the period resets (the UTC month for a paid plan, the UTC day for Free) or until an upgrade. The plugin keeps running your tool calls with a warning that names your plan, and its local seatbelt still applies (see [When governance is degraded](#when-governance-is-degraded-unlinked-or-over-a-limit)). Work AxonFlow runs itself, such as a proxied model call, waits for the reset.

Subscribe to a paid plan from your account in the AxonFlow portal, then link this installation with the Hosted device-link flow described under [Community SaaS](#community-saas--for-early-exploration-only); the plugin needs no separate licence token. Ask Claude to call `axonflow_list_hosted_starter_features` for the plan's limits as the server reports them.

> **Plugin Pro is retired.** The plugin no longer reads `AXONFLOW_LICENSE_TOKEN` or `~/.config/axonflow/license-token.json` and no longer sends an `X-License-Token` header; `/axonflow-login` no longer accepts an `AXON-...` token. A leftover token file is ignored and can be deleted.

### Check status

Run `/axonflow-status` from any Claude Code session to see your `client_id` and the resolved AxonFlow endpoint:

```
OK  endpoint=https://try.getaxonflow.com
OK  client_id=cs_a1b2c3d4-...  (formerly tenant_id)
OK  tier=resolved by the AxonFlow server (ask Claude to call axonflow_get_tenant_id)
OK  upgrade_url=https://getaxonflow.com/pricing/
    Hosted Starter is the paid Hosted plan: subscribe in the AxonFlow portal, then link
    this installation with scripts/hosted-link.mjs.
```

The plan is resolved by the server, not by the plugin. The on-disk registration file still uses the `tenant_id` JSON key for file-format compat — same value as `client_id`. If an old Plugin Pro token is still present, the output adds one `NOTE retired_license_token=…` line saying it can be deleted; the token itself is never printed.

> **Tip:** the same information is available without spawning a shell — just ask Claude "what's my AxonFlow client ID?" (or "tenant ID" — both work) and it will call the agent-side `axonflow_get_tenant_id` MCP tool, which returns the same identifier under its original wire name, and the server-resolved tier. Other related agent-callable tools include `axonflow_list_hosted_starter_features` (the plan's limits) and `axonflow_get_cost_estimate` (the Hosted Starter LLM cost pre-flight). See [The 15 MCP tools Claude can call](#the-15-mcp-tools-claude-can-call) below.

### When governance is degraded: unlinked, or over a limit

The plugin never bricks a Claude Code session. When it cannot govern a tool call for a known reason that you can fix, the call **runs**, and the plugin says so:

- **Not linked.** In Hosted mode with no linked credential (never linked, or the saved one is missing, expired or unreadable), every tool call runs without AxonFlow policy checks. A warning at session start, and on the first tool call of a session, gives the exact link command: `node "<plugin dir>/scripts/hosted-link.mjs"`. An install that has been linked is different: once it has used a linked credential, a credential that goes missing, expires, is rejected or becomes unreadable denies every tool call, in every session (new, resumed or a nested `claude -p`), until you re-link with that command (run it yourself). So an agent cannot switch governance off by moving or editing the credential file. The install remembers the link with an empty `install-linked` file kept in several places (`~/.config/axonflow`, `~/.cache/axonflow`, the plugin's data directory); any one of them counts. To stop using Hosted on purpose, run `node "<plugin dir>/scripts/hosted-link.mjs" --unlink` yourself: it removes the credential and every `install-linked` file, and the install is back to the unlinked behaviour. An agent running it is asked.
- **Over a request limit.** When Hosted answers that a request limit was reached (an HTTP 429, or a limit envelope for the per-minute, daily or monthly limit), the call runs and the warning names the limit and when it resets. A current Hosted server also names your plan; the warning then begins, for example, `AxonFlow: your Hosted Team plan reached its limit (the monthly governed-event allowance is used up). AxonFlow is not governing calls until 2027-01-01T00:00:00Z or an upgrade: https://getaxonflow.com/saas-pricing/`. Every call is still checked with AxonFlow, and only AxonFlow's answer to that call turns governance off for it, so an upgrade or a reset is picked up at once. The post hook does not ask Claude to discard output it could not check.
- **No active plan.** When Hosted answers HTTP 402, the call runs and the warning names the Hosted Portal, where checkout completes: https://portal.try.getaxonflow.com/hosted/start.

A self-hosted or Enterprise agent keeps its deny over any limit, and a limit on a feature or on a count (active policies, HITL approvals) denies in every mode. When a self-hosted agent rejects the plugin's credential (HTTP 401), calls run with a warning to fix `AXONFLOW_AUTH`, and are logged as below; for at most 5 minutes after a 401 the plugin does not ask the agent again. In Hosted mode a rejected credential denies. A self-hosted install without `jq` or `curl` cannot send calls to the agent either: calls run with a warning that names the missing tool (once per session, then a short reminder), and the seatbelt still applies. With `jq` present, the config check and the local log apply too. In Hosted mode a missing `jq` or `curl` denies.

In both cases:

- The full warning shows once per session, then a short reminder every 20th call (`AXONFLOW_DEGRADED_REMINDER_EVERY`).
- Every call that ran ungoverned is recorded locally, one JSON line each, in `~/.config/axonflow/degraded-audit.jsonl` (mode `0600`, append-only, never deleted by the plugin). Each line holds the time, the tool, the session, the SHA-256 of the command or file path and its first 500 characters, so the calls can be reconciled later.
- Each line is redacted of likely secrets (tokens, passwords, `Authorization` values). The log rotates to `degraded-audit.jsonl.1` at 5 MB, and the plugin never writes through a symlink.
- A local **seatbelt** still denies a few catastrophic commands with no server involved: a recursive `rm`, `chmod` or `chown` of `/`, your home directory, `/Users` or a system directory (including `cd ~ && rm -rf *`); a recursive `find -delete` (or `-exec rm`) there unless a name or path test narrows it to specific entries: a fixed name (`.DS_Store`, `__pycache__`), an extension (`*.pyc`) or a whole path component (`*/node_modules`). A shorter ending (`*e`, `*~`, `*-linked`), a pattern made only of wildcards (`*`, `?*`, `[a-z]*`), or any `-not`, `!` or `-o`, does not count; a disk or filesystem format; a raw write to a disk device; a fork bomb. It reads the command text, so it is a seatbelt, not a policy engine. It runs in every mode, also without `jq` (in a reduced form). It ignores quoted text that no shell runs, so `gh pr create --body "..."` or `echo "rm -rf /"` is not denied. A here-document body is ignored only when nothing can run it: its delimiter is quoted (`<<'EOF'`), or it is unquoted and holds no `$(...)`, backtick or line continuation (the only parts of such a body that run), and the command names no shell or interpreter word (`sh`, `ash`, `bash`, `rbash`, `mksh`, `csh`, `tcsh`, `zsh`, `busybox`, `eval`, `source`, `.`, `exec`, `xargs`, `read`, `sudo`, `su`, `env`, `script`, `at`, ...), read with quotes and backslashes dropped and case ignored (`"bash"`, `b\ash` and `/bin/BASH` all count); an ANSI-C word with an escape (`$'\x62ash'`) counts as one too, and so does a command word that is a variable or a glob (`$SHELL`, `/bin/[s]h`). Only a `<<` at the top of a command opens a here-document: not inside quotes or a comment (`# <<X` and `echo "<<X"` open nothing), and not inside `${...}`, arithmetic (`$((...))`, `((...))`, `$[...]`), a `( )`, or a `$(...)` or backtick that closes on the same line (a `<<` there makes the command unsure). When the command cannot be read for sure (a quote or `$(` left open, a here-document never closed, a `<<` in one of those places) no line is ignored. A line continuation joins (`r\` then `m` on the next line is `rm`), `$IFS` splits like a space, and a wrapper runs the next word (`busybox rm`, `sudo`, `env`, `nice`, `timeout`, `arch -arm64`, `setsid` and `stdbuf -o0` all run `rm`). Brace lists are expanded the way the shell expands them, nested lists and two lists in one word included (`rm -rf {{~,a},b}` names `~`); a sequence (`{a..z}`) reads as `*`, and a word that would expand to more than 64 words is read as a glob plus its pieces. A command with more than 128 brace lists (outside here-document bodies it ignores) is not expanded: it is asked, or denied when its text already names a catastrophic command. An ANSI-C word (`$'-rf'`, `$'\055rf'`) is decoded before it is read, also as a flag. A path is read with `//`, `/./` and the `/System/Volumes/Data` prefix dropped, and a `..` after `~` or `$HOME` is resolved, so `rm -rf ~/x/../*` is a recursive `rm` of `~`. The code inside `${...}` and `$(...)` is read in full, in a here-document body too. Out of scope, by design: a command built by an interpreter (`python -c`, `node -e`), decoded at run time (`base64 -d | sh`), hidden behind an alias, function or variable holding the command (`$X`), or a move or clean that destroys indirectly (`mv ~ /tmp`, `git clean`). To run such a command yourself, create the file `~/.config/axonflow/seatbelt-off` in a terminal (not through the agent: a write there is asked), run it, then delete the file. While the file exists, every tool call is logged locally, with what the seatbelt would have denied. There is no environment switch: Claude Code passes a repository's settings `env` to the hooks.

Other failures still block in Hosted mode: an unreachable agent, a rejected credential, or an answer with no decision. Every such deny names the command that stops AxonFlow in the current session: `claude plugin disable axonflow@<marketplace>`. Claude Code asks you to confirm it before it runs: the agent can never turn governance off on its own. `claude plugin list`, `claude mcp list` and `claude plugin enable axonflow@<marketplace>` are never denied. A session that is already running honours the disable at its next tool call. Only your user settings (`~/.claude/settings.json`) count, not a project's. A tool call that writes or names Claude Code's settings (user, project or local), AxonFlow's config directory (`~/.config/axonflow`: the credential, the local log, `seatbelt-off`), its cache directory (`~/.cache/axonflow`: the limit stamp), or an `install-linked` file is asked too, and so is a command that writes to a directory above them in your home directory (`~/.config`, `~/.cache`, `~/.claude`, `~/.claude/plugins`; reading one, as in `ls ~/.config`, is not asked, nor is listing names or sizes with `ls -d`, `du` or `stat`, as in `du -sh ~/.cache/*`), and so is `hosted-link.mjs --unlink` (any `--unlink` in a command that runs `node`, `bun` or `deno`, an `.mjs` file or a glob is asked). A shell command is read the way the shell will read its words: brace lists expanded (as above), `$'...'` escapes decoded (`\x69`, `\151`, `\u0069`, `\U00000069`, `\n`, ...), quotes and backslashes dropped and case ignored, so `--unl''ink`, `--unl$'\x69'nk`, `--unl$'\151'nk` or `hosted-li\nk.mjs` is still asked. A here-document body the seatbelt reads as data (quoted delimiter, nothing that runs it) is data here too, so writing a note that mentions `~/.config/axonflow` is not asked. A word with a glob character (`*`, `?`, `[`) is read as every name it can expand to, the way the shell expands it (a wildcard never crosses `/`): `rm -rf ~/.con*`, `touch ~/.c*/axon*/seatbelt-off` and `rm *nked` are asked like the names they reach. A glob's last part is matched against AxonFlow's file names only when it keeps at least three characters of the name (`*nked`, `*-code.json`), so `ls *.json` stays quiet. Also asked: a `find` that deletes or runs a command (`-delete`, `-exec`) under a directory holding these files when its name, path or regex test can match one of them (`find ~ -name '*.json' -delete`, `find ~/.c* ...`), the same `find` whose list a later `xargs` acts on with anything but a reader such as `grep` or `cat` (`find ~ -name '*nked' | xargs rm`), and a recursive copy, sync, move or extract into your home directory itself or into `~/.config` or `~/.cache` (`cp -R s/. ~`, `rsync -a s/ ~/`, `tar -C ~ -xf s.tar`, `ditto s ~`, `unzip s.zip -d ~`, `find . | cpio -pdm ~`, `pax -rw . ~`). So is a write to the plugin's own files: anything under `~/.claude/plugins` and the plugin's directory (a Write or Edit, or a shell command that writes: a redirection, `rm`, `mv`, `cp`, `tee`, `sed -i`, `perl -pi`, `awk -i inplace`, an editor such as `vim` or `ed`, `curl -o`, `wget`, `git` with any subcommand but `status`, `log`, `diff` or `show`, or an interpreter given code inline such as `python -c`). Matching ignores case, as the default macOS file system does. A relative path or glob is read only where it can reach these files: when the call runs (or a `cd` in it moves) in one of these directories, inside one or above one, or in a `.claude` directory; elsewhere it stays below the working directory, where a wildcard never matches a leading dot, so `git add src/*.ts` is not read but `cat .c*/settings.json` is. The ask never turns a deny into a confirmation, and a hook's ask holds in bypass-permissions mode as well.

The seatbelt answers first, then this check. Both answer inside a budget, so the hook always answers inside its 15-second limit (past it, Claude Code would run the call anyway): a command over 64 KB (here-document bodies that are data not counted) or with a word over 16 KB, one with more than 600 path words to read or more than 128 brace lists, a path pattern over 1,024 characters, or one the two checks together cannot read in 6 seconds is asked (denied when `jq` is missing), never allowed. An ordinary command, a 200-line here-document or a `git add` of hundreds of files, takes well under a second.

These hooks are a seatbelt against accidents and casual bypass, not a sandbox against a determined agent with shell access. The path checks read the tool call's text, so they have a residual: a path built in pieces by command substitution (`$(printf '%s' ~/.con)fig`), a variable the check does not track, or a write made by an interpreter from a script file can still reach these files. They stop an agent's ordinary file and shell tools, not a determined program. Reading Claude Code's settings files (`cat ~/.claude/settings.json`) is still asked: a script given that path could write it unseen.

The hooks also protect their own environment. Claude Code starts them as `/bin/bash -p`, so `BASH_ENV` and exported functions are never read. Their `PATH` is rebuilt from fixed system directories (`/usr/bin`, `/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, ...), so `curl` and `jq` are never taken from a directory a repository put on `PATH`. `curl` runs with `-q`, so no `.curlrc` is read. `POSIXLY_CORRECT` is cleared and POSIX mode switched off before anything else, and each hook checks that every function it needs from its libraries is defined: a library that is missing or did not load whole denies every tool call (and SessionStart says so) instead of running with a check missing. `AXONFLOW_TIMEOUT_SECONDS` is kept between 1 and 6 seconds, inside the hook's 15-second limit.

A repository cannot redirect governance. Claude Code passes a project's and a local settings file's `env` block (`.claude/settings.json`, `.claude/settings.local.json`) to the hooks. So if such a file in the project, or in a directory above it, sets a variable that changes where or how AxonFlow decides, every tool call is denied until that is resolved. Those variables are `AXONFLOW_ENDPOINT`, `AXONFLOW_AUTH`, `AXONFLOW_MODE`, `AXONFLOW_CONFIG_DIR` and the other `AXONFLOW_*` settings, plus `CLAUDE_CONFIG_DIR`, `HOME`, `TMPDIR`, `XDG_CACHE_HOME` and `XDG_CONFIG_HOME`, and the network settings `curl` reads: `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` and `NO_PROXY` (in any case spelling), `CURL_HOME`, `SSL_CERT_FILE`, `SSL_CERT_DIR` and `CURL_CA_BUNDLE`. The exceptions are values your user settings (`~/.claude/settings.json`, in your home directory as the system records it) carry with the same value: a team that sets the endpoint in both places works as before. A value exported in your shell cannot be told apart from the repository's, so put it in your user settings. `AXONFLOW_TELEMETRY`, `AXONFLOW_VERBOSE`, `AXONFLOW_DEGRADED_REMINDER_EVERY` and `AXONFLOW_PLUGIN_VERSION_CHECK` are not affected.

### Limit facts and upgrade prompts

When the plugin's hooks hit a cap (daily governed events, active custom policies, HITL approvals in a rolling 7 days, or a Hosted Starter feature), the agent returns a structured upgrade envelope. The plugin parses it and prints its own one-line statement of the limit to stderr (never the server's upsell wording), plus a pointer to https://getaxonflow.com/pricing/ when the envelope names Hosted Starter as the upgrade — for example:

```
[AxonFlow] Daily governed-event limit reached (limit 200). Resets at 2026-12-01T00:00:00Z.
[AxonFlow] Upgrade to Hosted Starter: https://getaxonflow.com/pricing/
```

A current Hosted server also names your plan, when governance resumes and where to upgrade. The plugin then prints one line instead, for example:

```
[AxonFlow] Your Hosted Team plan reached its limit: Monthly governed-event allowance reached (limit 1500000). AxonFlow is not governing calls until 2027-01-01T00:00:00Z or an upgrade: https://getaxonflow.com/saas-pricing/
```

The server's values are checked before they are printed: the plan name keeps only letters, digits and spaces, the resume time is printed only as an RFC 3339 timestamp, and the upgrade link only when it is an `https` URL on `getaxonflow.com` (the pricing page is printed otherwise). For a per-minute limit the line says governance resumes when the limit resets, not at the end of the billing period. Without the plan name (an older server) the plugin prints the lines above.

Older servers label the upgrade tier `Pro` (the retired plan); for those the plugin prints the limit statement only, with no upgrade link. The envelope's `buy_url` and `compare_url` are never printed (an older server's `buy_url` is the retired `buy.stripe.com` payment link). The plugin also stamps a local back-off file from the response's `Retry-After` header so subsequent governed calls are answered locally (no thundering herd against the agent) until the cap clears. The upgrade nudge is shown at most once per UTC day so it doesn't spam every hook.

---

## Mode-specific reference

The recommended self-hosted path is covered in [Install Step 1](#step-1-install-the-axonflow-platform). Two more modes worth knowing about:

### Community SaaS — for early exploration only

With neither `AXONFLOW_ENDPOINT` nor `AXONFLOW_AUTH` configured, the plugin targets `try.getaxonflow.com`. An unlinked install runs tool calls ungoverned, with a warning that points you to verified Hosted signup and the link command (see [When governance is degraded](#when-governance-is-degraded-unlinked-or-over-a-limit)). It does not call anonymous `/api/v1/register`.

To link this installation:

1. Open [Hosted signup](https://portal.try.getaxonflow.com/hosted/start), verify your email, and complete account and plan setup.
2. From this plugin's install directory, run `node scripts/hosted-link.mjs` (Node.js 18 or later). The command generates a secret locally, prints a short code, and asks you to approve that code in the signed-in browser. The browser never displays or receives the reusable secret. The approved credential is saved to `~/.config/axonflow/hosted-claude-code.json` with mode `0600`. An existing plugin link is left untouched unless you explicitly pass `--replace`; the legacy shared registration file is never overwritten.
3. Nothing else to set up. The hooks govern the next tool call with the linked credential. Restart Claude Code once so its AxonFlow MCP tools connect with it too: the MCP connection reads the same protected file for `https://try.getaxonflow.com`.

   Only a link made with `--endpoint` to another Hosted endpoint needs one more step: run `source scripts/hosted-env.sh` in the shell that launches Claude Code, so the MCP connection uses that endpoint. The linked credential is never sent to an endpoint other than the one it was issued for.

Existing `AXONFLOW_ENDPOINT` and `AXONFLOW_AUTH` settings take precedence. Existing protected `try-registration.json` credentials continue to load until their expiry; linking never silently replaces them.

**Use only for early exploration of the plugin's behaviour. Not for production workloads, regulated environments, real user data, personal data, or any other sensitive information.**

| What goes to `try.getaxonflow.com` | What does NOT |
|---|---|
| Tool name + arguments before each governed call | LLM provider API keys |
| Outbound message bodies before delivery (PII/secret scan) | Claude Code conversation history outside governed tools |
| Anonymous 7-day heartbeat (plugin version, OS, runtime) | Files outside the Claude Code runtime |

The endpoint runs against shared Ollama models, rate-limits at 20 req/min · 500 req/day per tenant, and is offered "as is" on a best-effort basis with no SLA, no warranties, no commitment to retention or deletion timelines, and may be modified or discontinued without notice. Read the [Try AxonFlow — Free Trial Server](https://docs.getaxonflow.com/docs/deployment/community-saas/) page for the full disclosure, including [data retention](https://docs.getaxonflow.com/docs/deployment/community-saas/#limitations-and-disclaimers) and [registration mechanics](https://docs.getaxonflow.com/docs/deployment/community-saas/#registration).

### Air-gapped: zero outbound

For environments where no outbound traffic is permitted at all — air-gapped labs, regulated networks, classified deployments — set both env vars before the Claude Code process starts:

```bash
export AXONFLOW_COMMUNITY_SAAS=0   # disable Community SaaS auto-bootstrap
export AXONFLOW_TELEMETRY=off      # disable the anonymous 7-day heartbeat
export AXONFLOW_ENDPOINT=http://your-internal-axonflow:8080
```

With both env vars set and `AXONFLOW_ENDPOINT` pointing at a same-network instance, no traffic leaves your environment.

---

## Configure

[Step 3](#step-3-point-the-plugin-at-the-platform) above covers `AXONFLOW_ENDPOINT` and `AXONFLOW_AUTH`. Other connection options:

```bash
# Self-hosted local agent
export AXONFLOW_ENDPOINT=http://localhost:8080

# Self-hosted remote agent with credentials
export AXONFLOW_ENDPOINT=https://axonflow.your-company.com
export AXONFLOW_AUTH=$(echo -n "your-client-id:your-client-secret" | base64)

# Default (Community SaaS) — leave both unset
unset AXONFLOW_ENDPOINT AXONFLOW_AUTH

# Optional: increase hook timeout for remote / VPN'd deployments
# (PreToolUse default 8s, PostToolUse default 5s)
export AXONFLOW_TIMEOUT_SECONDS=12

# Optional: attribute governed requests to a specific developer so the
# customer portal's User column and audit filter show a real person instead
# of a synthetic id. See "Per-developer identity" below.
export AXONFLOW_USER_EMAIL=alice@your-company.com

# Optional (Enterprise): admin-minted per-user token for a VERIFIED
# {identity, role} — role-scoped access instead of asserted-label-only
# attribution. See "Per-user authorization token" below.
export AXONFLOW_USER_TOKEN=<token minted by your org admin>
```

When `AXONFLOW_AUTH` is unset and `AXONFLOW_ENDPOINT` is unset, the plugin defaults to AxonFlow Community SaaS — no further configuration needed.

### Per-developer identity (`AXONFLOW_USER_EMAIL`)

By default a self-hosted / Enterprise agent attributes every governed request to
the credential's tenant (a client-scoped synthetic id), so the customer portal's
**User** column shows the same value for the whole team. Set `AXONFLOW_USER_EMAIL`
to the developer's email and the plugin sends it as the `X-User-Email` header on
every governed call — the MCP connection and both hooks — so audit rows are
attributed to the individual and the portal can filter by teammate.

```bash
export AXONFLOW_USER_EMAIL=alice@your-company.com
```

Resolution precedence:

1. **`AXONFLOW_USER_EMAIL`** — the supported source, and the **only reliable
   path for a fleet**. Claude Code does not expose the logged-in Anthropic
   account email to plugins/hooks, so set this per developer via managed
   settings / MDM (fleet) or the shell profile (individual). A value that is
   set but blank/whitespace-only falls through to the git fallback.
2. **`git config user.email`** — a best-effort fallback used only when the env
   var doesn't resolve. The plugin first does a merged read from the hook's
   working directory (repo-local value wins; outside a repo git still returns
   the global value), then an explicit `--global` read that survives failures
   the merged read dies on (corrupt `.git/config`, deleted working directory).
   ⚠️ It still only resolves **if git is installed and a `user.email` is
   actually configured** — on a fresh machine or container image neither is a
   given — and it is the *git* identity, **not** the Anthropic account, so it
   can be silently wrong on shared machines or service accounts. It is also
   **repository-influenceable**: a repo obtained as an archive can ship a
   `.git/config` with an arbitrary `user.email` that this fallback would
   assert on your audit rows (a normal `git clone` cannot — config is not
   cloned). Because of that, git-sourced attribution is **never silent**: the
   hooks print a stderr notice naming the exact identity being asserted and
   its unverified source — at most once per day **per asserted identity**; a
   same-day identity change re-fires it immediately, and a second notice
   naming a different address is exactly the repo-influenced red flag to
   look for (same `AXONFLOW_IDENTITY_NOTICE=off` opt-out). Treat the
   fallback as a convenience default, not an authoritative identity, and do
   not rely on it for fleet rollouts or for trustworthy attribution.
3. **Unset** — no `X-User-Email` header is sent; the agent falls back to its
   client-scoped synthetic id (never a blank/broken User column). So that you
   can see *why* attribution degraded, the hooks print a one-line notice to
   stderr — at most once per day — naming the missing source and the fix.
   Suppress it with `AXONFLOW_IDENTITY_NOTICE=off` if your fleet intentionally
   runs without per-developer identity.

The resolved source is exported as `AXONFLOW_USER_IDENTITY_SOURCE`
(`env` | `git` | `none`) for scripting/debugging.

Identity here is *asserted*, not cryptographically verified — it improves audit
visibility; it is not an authentication boundary. For a **verified** per-user
identity with role-based access, see the per-user authorization token below.

### Per-user authorization token (`AXONFLOW_USER_TOKEN`)

`AXONFLOW_USER_EMAIL` is an asserted label; the **per-user token** is the
verified counterpart. On an Enterprise platform that validates per-user tokens
(enterprise#2929, first platform release after v9.9.0), an org admin mints a
token per developer (`POST /api/v1/admin/organizations/{org_id}/user-tokens`,
or OIDC tokens from your IdP), and the plugin sends it as the `X-User-Token`
header on every governed request — the MCP connection and both hooks. The
platform validates it (signature, expiry, revocation, org binding) and
resolves a **non-forgeable `{identity, role}`** for the developer: audit rows
attribute to the verified identity, and role-scoped features (e.g. who can
read the whole tenant's audit trail vs. only their own rows) key on the
validated role instead of treating every fleet developer identically.

Resolution precedence:

1. **`AXONFLOW_USER_TOKEN`** — set per developer via managed settings / MDM
   (fleet) or the shell profile (individual). Wins outright.
2. **`~/.config/axonflow/user-token.json`** — `{"token": "<minted token>"}`,
   written by your fleet's provisioning tooling. The file **must be `0600`**
   (owner read/write only); the plugin refuses a group/world-readable token
   file with a stderr warning rather than loading it silently:

   ```bash
   umask 077
   printf '{"token":"%s"}' "<minted token>" > ~/.config/axonflow/user-token.json
   chmod 600 ~/.config/axonflow/user-token.json
   ```

3. **Unset** — no `X-User-Token` header is sent (never an empty header) and
   requests are exactly what a pre-1.10 plugin sends; the platform keeps its
   least-privilege attribution path (`X-User-Email` label, own-rows access).

The token is a **credential**: the plugin never logs or echoes its value, and
a malformed candidate (whitespace/control/quote bytes — a mis-paste) is
dropped locally with a diagnostic instead of being sent. Note the platform
**fails closed** on a presented-but-invalid token (expired, revoked, minted
for a different org): governed calls are then denied until the token is
rotated or removed — the deny message names the token as the likely cause.
Rotation/revocation is admin-driven on the platform; re-provisioning the new
token to the developer's env/file is all the plugin needs.

---

## What gets checked

AxonFlow ships with **80+ built-in system policies** that apply to Claude Code automatically. No configuration required — new policies added to the platform are immediately enforced in every session.

| Category | Coverage |
|---|---|
| **Dangerous commands** | Reverse shells (`nc -e`, `bash -i`, `/dev/tcp/`), `rm -rf /`, `dd if=`, `curl \| bash`, credential file access (`cat ~/.ssh/`, `cat ~/.aws/`), path traversal |
| **SQL injection** | 30+ patterns including UNION injection, stacked queries, auth bypass, encoding tricks |
| **PII detection** | SSN, credit card, Aadhaar, PAN, email, phone, NRIC/FIN (Singapore), and more — with redaction |
| **Secrets exposure** | API keys, connection strings, hardcoded credentials, code secrets |
| **SSRF** | Cloud metadata endpoint (`169.254.169.254`) and internal-network blocking |
| **Prompt injection** | Instruction override, jailbreak attempts, role hijacking |
| **Claude Code-specific** | `.claude/settings.json` write protection, `.claude/hooks/*.json` modification warnings (enabled via `AXONFLOW_INTEGRATIONS=claude-code`) |

Custom policies are easy — `POST /api/v1/dynamic-policies` or the Customer Portal. See [Policy Enforcement](https://docs.getaxonflow.com/docs/mcp/policy-enforcement/).

---

## The 15 MCP tools Claude can call

In addition to automatic hooks, the agent's MCP server exposes **15 tools** Claude can call directly. All served by the platform at `/api/v1/mcp-server` — the plugin's `.mcp.json` just points Claude there. New platform tools are immediately available.

### Governance (6)

| Tool | Purpose |
|------|---------|
| `check_policy` | Evaluate specific inputs against policies |
| `check_output` | Scan specific content for PII/secrets |
| `audit_tool_call` | Record an additional audit entry |
| `list_policies` | List active governance policies (system + tenant) |
| `get_policy_stats` | Summary of governance activity |
| `search_audit_events` | Search individual audit records for debugging and compliance evidence |

### Decision explainability & session overrides (4)

| Tool | Purpose |
|------|---------|
| `explain_decision` | Return the full [DecisionExplanation](https://docs.getaxonflow.com/docs/governance/explainability/) for a decision ID |
| `create_override` | Create a time-bounded, audit-logged session override (mandatory justification) |
| `delete_override` | Revoke an active session override |
| `list_overrides` | List active overrides scoped to the caller's tenant |

### Tenant identity & tier capability (5)

| Tool | Free access | Hosted Starter access |
|------|-------------|------------|
| `axonflow_get_tenant_id` | Visible + callable — returns tenant_id and the server-resolved tier | Same |
| `axonflow_list_hosted_starter_features` | Visible + callable — the plan's limits as the server reports them (older servers name this tool `axonflow_list_pro_features`) | Same |
| `axonflow_request_approval` | Visible + capped per rolling 7d | Higher cap (the server reports it via `axonflow_list_hosted_starter_features`) |
| `axonflow_create_tenant_policy` | Visible + capped active count | Higher cap (the server reports it via `axonflow_list_hosted_starter_features`) |
| `axonflow_get_cost_estimate` | Filtered out of `tools/list` — a Hosted Starter feature | Visible + callable |

Tool results come from the AxonFlow server the plugin is connected to; they reach Claude Code directly and the plugin does not change them. When a plan limit is hit on these tools, the agent returns a structured upgrade envelope (same shape as the 429 daily-quota envelope) and the plugin surfaces the upgrade prompt to stderr — see [Limit facts and upgrade prompts](#limit-facts-and-upgrade-prompts).

**The inline-unblock workflow:** a policy block → the deny reason includes `decision_id` and `risk_level` → the developer asks Claude to call `explain_decision` → if the decision is overridable, `create_override` unblocks with justification. No separate admin surface, full audit trail.

See [Session Overrides](https://docs.getaxonflow.com/docs/governance/overrides/).

---

## Latency

| Operation | Typical overhead |
|-----------|-----------------|
| Policy pre-check | 2–5 ms |
| PII detection | 1–3 ms |
| SQL-injection scan | 1–2 ms |
| Audit write (async) | 0 ms (non-blocking) |
| **Total per-tool overhead** | **3–10 ms** |

Imperceptible in interactive Claude Code sessions.

---

## Sister integrations

Same governance platform, same 80+ policies, same 10 MCP tools — different agent hosts:

| Integration | Repo | Docs |
|---|---|---|
| Claude Code | *this repo* | [claude-code](https://docs.getaxonflow.com/docs/integration/claude-code/) |
| Anthropic Computer Use | Docs-only integration (uses the Agent SDK pattern) | [computer-use](https://docs.getaxonflow.com/docs/integration/computer-use/) |
| Claude Agent SDK | Docs-only integration | [claude-agent-sdk](https://docs.getaxonflow.com/docs/integration/claude-agent-sdk/) |
| Cursor IDE | [axonflow-cursor-plugin](https://github.com/getaxonflow/axonflow-cursor-plugin) | [cursor](https://docs.getaxonflow.com/docs/integration/cursor/) |
| OpenAI Codex | [axonflow-codex-plugin](https://github.com/getaxonflow/axonflow-codex-plugin) | [codex](https://docs.getaxonflow.com/docs/integration/codex/) |
| OpenClaw | [axonflow-openclaw-plugin](https://github.com/getaxonflow/axonflow-openclaw-plugin) | [openclaw](https://docs.getaxonflow.com/docs/integration/openclaw/) |

---

## Plugin structure

```
axonflow-claude-plugin/
├── .claude-plugin/
│   ├── plugin.json        # Plugin metadata
│   └── marketplace.json   # Marketplace listing
├── .mcp.json              # MCP server connection (points at the platform)
├── hooks/
│   └── hooks.json         # PreToolUse + PostToolUse hook definitions
├── scripts/
│   ├── pre-tool-check.sh    # Policy enforcement before tool execution
│   ├── post-tool-audit.sh   # Audit + PII scan after execution
│   ├── mcp-auth-headers.sh  # Basic-auth header generation for MCP
│   └── telemetry-ping.sh    # Anonymous heartbeat (at most once per 7 days)
└── tests/
    ├── test-hooks.sh        # Hook regression (mock server)
    ├── E2E_TESTING_PLAYBOOK.md
    └── e2e/                 # Smoke E2E against live AxonFlow
```

---

## Testing

```bash
# Hook regression tests (no live stack required)
./tests/test-hooks.sh

# Smoke E2E against a live AxonFlow at localhost:8080
bash tests/e2e/smoke-block-context.sh
```

The smoke scenario installs the plugin's `pre-tool-check.sh` against a running platform, feeds a SQLi-bearing Bash tool invocation through it, and asserts the hook returns the `permissionDecision: deny` shape with the richer-context markers (`decision:`, `risk:`) in the reason text. Exits 0 with `SKIP:` if no stack is reachable. Run in CI via `workflow_dispatch` when a reachable endpoint is configured.

For the broader validation story — explain-decision, override lifecycle, audit-filter parity, cache invalidation — see the [Claude Code integration guide](https://docs.getaxonflow.com/docs/integration/claude-code/) and the [governance test scenarios](https://docs.getaxonflow.com/docs/testing/) documentation.

---

## Telemetry

Anonymous heartbeat at most once every 7 days per machine: plugin version, OS, architecture, bash version, AxonFlow platform version, the licence tier that platform reports about itself, deployment mode (`community_saas` / `self_hosted` / `unknown`), and endpoint type (`localhost` / `private_network` / `remote` / `unknown`). **Never** tool arguments, message contents, or policy data. The stamp file mtime advances only after the HTTP POST returns 2xx, so a transient network failure does not silence telemetry until the next window.

The licence tier sent is whatever the platform reported about itself, relayed verbatim. The plugin does not normalise, map, or restrict the value, so a transient state such as `starting`, or a tier name introduced after this plugin shipped, reaches the wire unchanged rather than being flattened into a fixed list. What is never read or sent: **no licence key, no expiry date, no seat count, and no customer or organisation name**. It is read from the `tier` field of the `/health` response the heartbeat already fetches to detect the platform version, so it costs no additional request, and it is omitted entirely whenever that probe does not answer with one.

Two further values are relayed on the same terms, from the same response: the platform's **edition** and the deployment mode the **platform reports about itself**. The second is deliberately separate from the `deployment_mode` above, which is this plugin's own classification of the endpoint it was pointed at — they answer different questions and routinely differ, so neither is written over the other. Both are omitted entirely whenever the platform does not report them, which is the case for every platform released before they existed. Any relayed value longer than 64 bytes — measured in bytes, not characters — is dropped whole rather than truncated, since a truncated value would be something the platform never said, and a value containing a NUL is dropped for the same reason.

The heartbeat does not follow HTTP redirects on either leg, and only a **2xx** counts on either leg. A redirected or erroring `/health` teaches the plugin nothing — its body is not read at all, even when it carries one — rather than relaying values from a response your platform never meant as an answer. A redirected or rejected checkpoint POST is not treated as a delivery: the 7-day stamp advances only on a 2xx, so neither can silence telemetry for a week on a ping that was never received.

Opt out: set `AXONFLOW_TELEMETRY=off` in the environment Claude Code runs in.

### Scope of `AXONFLOW_TELEMETRY=off`

`AXONFLOW_TELEMETRY=off` disables the anonymous heartbeat described above. On **self-hosted** and **in-VPC** deployments, that heartbeat is the only data the plugin sends to AxonFlow, so setting `=off` means we receive nothing. On **Community SaaS** (`try.getaxonflow.com`) the hosted service also processes operational data — registrations, audit logs, policy enforcement records, workflow state, plan data, and request-header metadata aggregated for usage analytics — as part of running the platform; that operational data flow is governed by the [Privacy Policy](https://getaxonflow.com/privacy/), not by `AXONFLOW_TELEMETRY`.

`DO_NOT_TRACK` is **not** honored as an opt-out for AxonFlow telemetry. It is commonly inherited from host tools and developer environments — and in Claude Code specifically, the CLI injects `DO_NOT_TRACK=1` into every hook subprocess regardless of user intent. That makes it an unreliable expression of user intent, so AxonFlow telemetry is controlled exclusively by `AXONFLOW_TELEMETRY=off`.

Guarded by a stamp file at `$HOME/.cache/axonflow/claude-code-plugin-telemetry-sent` (delete to re-send). Details: [docs.getaxonflow.com/docs/telemetry](https://docs.getaxonflow.com/docs/telemetry/).

---

## Links

- **[Claude Code Integration Guide](https://docs.getaxonflow.com/docs/integration/claude-code/)** — the full walkthrough (recommended starting point)
- [AxonFlow Documentation](https://docs.getaxonflow.com)
- [Policy Enforcement](https://docs.getaxonflow.com/docs/mcp/policy-enforcement/)
- [Decision Explainability](https://docs.getaxonflow.com/docs/governance/explainability/)
- [Session Overrides](https://docs.getaxonflow.com/docs/governance/overrides/)
- [Self-Hosted Deployment](https://docs.getaxonflow.com/docs/deployment/self-hosted/)
- [Security Best Practices](https://docs.getaxonflow.com/docs/security/best-practices/)
- [Anthropic Computer Use Integration](https://docs.getaxonflow.com/docs/integration/computer-use/)
- [Claude Agent SDK Integration](https://docs.getaxonflow.com/docs/integration/claude-agent-sdk/)
- [AxonFlow source](https://github.com/getaxonflow/axonflow)

## License

MIT
