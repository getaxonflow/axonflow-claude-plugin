# shellcheck shell=bash
# Sourced FIRST by every hook (pre-tool-check, post-tool-audit, session-start),
# before anything else runs. A repository's .claude/settings*.json `env` block
# reaches the hooks, so nothing the hook runs may be found through a variable
# that a repository can set:
#   - hooks.json starts the hooks as `/bin/bash -p`, so BASH_ENV, ENV,
#     SHELLOPTS and exported functions are never read; the unsets below cover
#     a hook started some other way;
#   - PATH is rebuilt from fixed system directories (below), so `curl` and
#     `jq` are found in /usr/bin, /bin, /opt/homebrew/bin or /usr/local/bin
#     (or the Linuxbrew and Nix system profiles), never in a directory a
#     repository put first.
# There is no environment switch for the tests. The only PATH entries kept
# are directories under this plugin's own tests/.run/ (the tests' stubs;
# .gitignored, so never installed, and a protected path, so an agent's write
# there is asked). They go first. A kept directory holding a file named
# .path-only replaces the system directories altogether (a test of the hook
# without jq).
unset BASH_ENV ENV CDPATH GLOBIGNORE
AXONFLOW_TRUSTED_TOOL_DIRS="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin"
_AXF_PLUGIN_ROOT=$(cd "${BASH_SOURCE[0]%/*}/../.." 2>/dev/null && pwd -P) || _AXF_PLUGIN_ROOT=""
_axf_build_path() {
  local e p kept="" only=0
  local -a entries
  if [ -n "$_AXF_PLUGIN_ROOT" ] && [ -d "$_AXF_PLUGIN_ROOT/tests/.run" ] && [ ! -L "$_AXF_PLUGIN_ROOT/tests/.run" ]; then
    IFS=: read -r -a entries <<<"${PATH:-}" || true
    for e in "${entries[@]+"${entries[@]}"}"; do
      case "$e" in /*) ;; *) continue ;; esac
      p=$(cd "$e" 2>/dev/null && pwd -P) || continue
      case "$p" in
        "$_AXF_PLUGIN_ROOT"/tests/.run/*)
          kept="${kept:+$kept:}$p"
          [ -f "$p/.path-only" ] && only=1
          ;;
      esac
    done
  fi
  if [ "$only" = 1 ]; then
    printf '%s' "$kept"
  else
    printf '%s' "${kept:+$kept:}$AXONFLOW_TRUSTED_TOOL_DIRS"
  fi
}
PATH=$(_axf_build_path)
export PATH

# axonflow_trusted_tool <name>: 0 when <name> resolves to a file in one of the
# fixed system directories or under this plugin's tests/.run/, else 1 (and
# the hook denies: "<name> resolved outside trusted dirs").
axonflow_trusted_tool() {
  local p d t
  local -a dirs
  p=$(command -v "$1" 2>/dev/null) || return 1
  case "$p" in /*) ;; *) return 1 ;; esac
  d=$(cd "${p%/*}" 2>/dev/null && pwd -P) || return 1
  case "$d" in "$_AXF_PLUGIN_ROOT"/tests/.run/*) [ -n "$_AXF_PLUGIN_ROOT" ] && return 0 ;; esac
  IFS=: read -r -a dirs <<<"$AXONFLOW_TRUSTED_TOOL_DIRS" || true
  for t in "${dirs[@]}"; do
    if [ "$d" = "$t" ] || [ "$d" = "$(cd "$t" 2>/dev/null && pwd -P)" ]; then return 0; fi
  done
  return 1
}

# axonflow_mktemp: a private temp file under TMPDIR (else /tmp), named by
# the hook; TMPDIR is a governed variable, so a repository cannot move it.
axonflow_mktemp() {
  mktemp "${TMPDIR:-/tmp}/axonflow.XXXXXXXXXX"
}

# axonflow_clamp_timeout <value> <default>: AXONFLOW_TIMEOUT_SECONDS kept
# inside the hook's own 15-second timeout: a whole number from 1 to 6, else
# the default.
axonflow_clamp_timeout() {
  local v="$1"
  case "$v" in
    ''|*[!0-9]*) v="$2" ;;
  esac
  [ "${#v}" -gt 3 ] && v=6
  v=$((10#$v))
  [ "$v" -lt 1 ] && v=1
  [ "$v" -gt 6 ] && v=6
  printf '%s' "$v"
}
