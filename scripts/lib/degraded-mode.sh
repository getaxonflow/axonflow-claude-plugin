#!/usr/bin/env bash
# Degraded mode and the local catastrophic-command guard (sourced by the hooks).
#
# When AxonFlow cannot govern a tool call for a known, user-fixable reason,
# the call RUNS with a clear warning instead of being blocked:
#   - unlinked: Hosted mode with no linked credential (never linked, or the
#     saved credential is missing, expired or unreadable);
#   - limit:    the tenant is over a Hosted limit (a 429 or a limit envelope).
# Each such call is recorded locally (axonflow_degraded_log), so it can be
# reconciled later, and the warning is shown once per session, then as a short
# reminder every AXONFLOW_DEGRADED_REMINDER_EVERY calls (default 20).
#
# The guard (axonflow_catastrophic_reason) runs in every mode, before any
# network call, and denies a small set of commands that destroy a machine:
# a recursive rm, chmod or chown of /, the home directory, /Users or a system
# directory; a filesystem format; a raw write to a disk device; a fork bomb.
# It is a seatbelt, not policy: it parses the literal command text, so an
# obfuscated command can get past it. It never runs anything.
#
# bash 3.2 compatible (macOS /bin/bash): no associative arrays, no ${x,,}.

if [ -n "${_AXONFLOW_DEGRADED_LOADED:-}" ]; then
  return 0 2>/dev/null || exit 0
fi
_AXONFLOW_DEGRADED_LOADED=1

_AXONFLOW_DEGRADED_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/degraded"
_AXONFLOW_DEGRADED_LOG_DIR="${AXONFLOW_CONFIG_DIR:-${HOME}/.config/axonflow}"
AXONFLOW_DEGRADED_LOG="${_AXONFLOW_DEGRADED_LOG_DIR}/degraded-audit.jsonl"

# --- catastrophic-command guard ---------------------------------------------

# _axonflow_protected_target <word>: 0 when the (quote-stripped) word names /,
# the home directory, /Users or /home or a user's home under them, or a
# system directory. Trailing "/", "/*" and "/." are ignored, so "~/" and
# "$HOME/*" count as the home directory.
_axonflow_protected_target() {
  local t="$1" home="${HOME:-}"
  # A path from /, ~ or $HOME that climbs with ".." can name anything above
  # its start (~/../$USER is the home directory): treat it as protected.
  case "$t" in
    /*/..|/*/../*|"~"/..|"~"/../*|"\$HOME"/..|"\$HOME"/../*) return 0 ;;
  esac
  while :; do
    case "$t" in
      /) break ;;
      */\*) t="${t%/\*}" ;;
      */.\*) t="${t%/.\*}" ;;
      */.) t="${t%/.}" ;;
      */) t="${t%/}" ;;
      *) break ;;
    esac
    [ -n "$t" ] || { t="/"; break; }
  done
  [ "$t" = "/*" ] && t="/"
  case "$t" in
    /|"~"|"\$HOME"|"\${HOME}") return 0 ;;
    /Users|/home|/root|/Applications|/System|/Library|/opt|/opt/homebrew|/usr|/usr/local|/bin|/sbin|/etc|/var|/private|/private/var|/private/etc|/Volumes|/dev|/boot|/lib|/lib64) return 0 ;;
  esac
  if [ -n "$home" ] && [ "$home" != "/" ]; then
    [ "$t" = "${home%/}" ] && return 0
  fi
  case "$t" in
    /Users/*/*|/home/*/*) return 1 ;;
    /Users/?*|/home/?*) return 0 ;;
  esac
  return 1
}

# _axonflow_catastrophic_segment <depth> <segment>: prints a reason and
# returns 0 when one simple command (no ; | & separators) is catastrophic.
_axonflow_catastrophic_segment() {
  local depth="$1" seg="$2" w base i n recursive target rest
  local -a words
  # Quotes only group words here (the caller split on every separator), so
  # dropping them gives the words the program would receive: "-exec" and
  # '-ex''ec' both read as -exec.
  seg="${seg//\"/}"
  seg="${seg//\'/}"
  # Redirections are not arguments: `rm -rf ~>/dev/null` removes ~.
  seg=$(printf '%s' "$seg" | LC_ALL=C sed -E 's/[0-9]*(&>>|&>|>>|>\||>&|<&|<>|>|<)[[:space:]]*[^[:space:]]*/ /g')
  read -r -a words <<<"$seg" || true
  n=${#words[@]}
  # \rm and rm run the same program (the backslash only skips an alias).
  for i in "${!words[@]}"; do words[$i]="${words[$i]#\\}"; done
  i=0
  # Skip wrappers that run the next word as the command.
  local wrapper=""
  while [ "$i" -lt "$n" ]; do
    w="${words[$i]}"
    case "$w" in
      sudo|doas|command|nohup|nice|time|exec|builtin|env|xargs|caffeinate|timeout|gtimeout) wrapper="$w"; i=$((i + 1)) ;;
      # Shell keywords that start a command list run the next word too.
      if|then|do|else|elif|while|until|!) i=$((i + 1)) ;;
      -*)
        [ -n "$wrapper" ] || break
        # Options that take a value: skip the value too (sudo -u root, env -u X, timeout -s KILL).
        case "$wrapper:$w" in
          sudo:-u|sudo:-g|sudo:-h|sudo:-p|sudo:-C|sudo:-U|sudo:-r|sudo:-t|sudo:-D|sudo:-T|doas:-u|doas:-C|env:-u|env:-C|env:-S|env:-P|timeout:-s|timeout:-k|gtimeout:-s|gtimeout:-k|nice:-n|xargs:-I|xargs:-n|xargs:-P|xargs:-L|xargs:-s|xargs:-E|xargs:-d) i=$((i + 2)) ;;
          *) i=$((i + 1)) ;;
        esac
        ;;
      [A-Za-z_]*=*) i=$((i + 1)) ;;
      [0-9]*) case "$wrapper" in timeout|gtimeout|nice) i=$((i + 1)) ;; *) break ;; esac ;;
      *) break ;;
    esac
  done
  [ "$i" -lt "$n" ] || return 1
  # r\m runs rm: backslashes inside the command word are quoting only.
  base="${words[$i]//\\/}"
  base="${base##*/}"
  case "$base" in
    bash|sh|zsh|dash|ksh|fish|eval)
      [ "$depth" -lt 3 ] || return 1
      if [ "$base" = eval ]; then
        rest="${words[*]:$((i + 1))}"
      else
        rest=""
        local j=$((i + 1))
        while [ "$j" -lt "$n" ]; do
          if [ "${words[$j]}" = "-c" ] || [[ "${words[$j]}" =~ ^-[a-z]*c$ ]]; then
            # bash -c -- 'cmd': "--" ends the options, the command follows it.
            if [ "${words[$((j + 1))]:-}" = "--" ]; then j=$((j + 1)); fi
            rest="${words[*]:$((j + 1))}"
            break
          fi
          j=$((j + 1))
        done
      fi
      [ -n "$rest" ] || return 1
      _axonflow_catastrophic_reason_depth "$((depth + 1))" "$rest"
      return $?
      ;;
    rm|chmod|chown|chgrp)
      recursive=0; target=""
      case " ${words[*]} " in *" --no-preserve-root "*) [ "$base" = rm ] && { printf '%s' "rm --no-preserve-root"; return 0; } ;; esac
      local opts=1 k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        if [ "$opts" = 1 ] && [ "$w" = "--" ]; then opts=0
        elif [ "$opts" = 1 ] && [[ "$w" == --* ]]; then
          case "$w" in --recursive|--no-preserve-root) recursive=1 ;; esac
        elif [ "$opts" = 1 ] && [[ "$w" == -* ]] && [ "$w" != "-" ]; then
          case "$w" in -*[rR]*) recursive=1 ;; esac
        elif _axonflow_protected_target "$w"; then
          # Taking ownership of Homebrew's prefix is its documented fix, not damage.
          case "$base:${w%/}" in chown:/usr/local|chgrp:/usr/local|chown:/opt/homebrew|chgrp:/opt/homebrew) ;; *) target="$w" ;; esac
        elif [ -n "${_AXONFLOW_CD_PROTECTED:-}" ]; then
          # After `cd <protected dir>`, *, . and ./* name that directory.
          case "$w" in '*'|.|./|'./*'|'.*') target="$w (in $_AXONFLOW_CD_PROTECTED)" ;; esac
        fi
        k=$((k + 1))
      done
      if [ "$recursive" = 1 ] && [ -n "$target" ]; then
        printf '%s' "a recursive $base of $target"
        return 0
      fi
      # `echo ~ | xargs rm -rf`: the targets arrive on stdin.
      if [ "$recursive" = 1 ] && [ "$wrapper" = xargs ] && [ -n "${_AXONFLOW_PIPE_PROTECTED:-}" ]; then
        printf '%s' "a recursive $base of $_AXONFLOW_PIPE_PROTECTED (through xargs)"
        return 0
      fi
      ;;
    rsync)
      # rsync --delete into a protected directory empties it.
      local k=$((i + 1)) del=0 last=""
      while [ "$k" -lt "$n" ]; do
        case "${words[$k]}" in --delete*|--del) del=1 ;; -*) ;; *) last="${words[$k]}" ;; esac
        k=$((k + 1))
      done
      if [ "$del" = 1 ] && [ -n "$last" ] && _axonflow_protected_target "$last"; then
        printf '%s' "an rsync --delete into $last"
        return 0
      fi
      ;;
    mkfs|mkfs.*|newfs|newfs_*|mke2fs|mkswap|wipefs|fdisk|sfdisk|gdisk|parted)
      printf '%s' "a disk or filesystem format ($base)"
      return 0
      ;;
    diskutil)
      # diskutil verbs are case-insensitive (erasedisk works like eraseDisk).
      local verb sub
      verb=$(printf '%s' "${words[$((i + 1))]:-}" | tr '[:upper:]' '[:lower:]')
      sub=$(printf '%s' "${words[$((i + 2))]:-}" | tr '[:upper:]' '[:lower:]')
      case "$verb" in
        erasedisk|erasevolume|zerodisk|randomdisk|secureerase|partitiondisk|reformat|erasevolume*|apfs)
          if [ "$verb" != apfs ] || [[ "$sub" =~ ^(deletecontainer|deletevolume|erasevolume)$ ]]; then
            printf '%s' "a disk erase (diskutil ${words[$((i + 1))]})"
            return 0
          fi
          ;;
      esac
      ;;
    dd)
      local k=$((i + 1))
      while [ "$k" -lt "$n" ]; do
        case "${words[$k]}" in
          of=/dev/disk*|of=/dev/rdisk*|of=/dev/sd*|of=/dev/hd*|of=/dev/nvme*|of=/dev/xvd*|of=/dev/vd*|of=/dev/mmcblk*)
            printf '%s' "a raw write to a disk device (${words[$k]})"
            return 0
            ;;
        esac
        k=$((k + 1))
      done
      ;;
    find)
      local k=$((i + 1)) root_hit="" destructive=0 filtered=0
      while [ "$k" -lt "$n" ]; do
        w="${words[$k]}"
        case "$w" in
          # A name or path filter narrows the find to matching entries (find ~
          # -name .DS_Store -delete), unless the pattern matches everything.
          -name|-iname|-path|-ipath|-wholename|-iwholename|-regex|-iregex)
            case "${words[$((k + 1))]:-}" in ''|'*'|'.*'|'*/*') ;; *) filtered=1 ;; esac
            k=$((k + 1))
            ;;
          -delete) destructive=1 ;;
          -exec|-execdir|-ok|-okdir) case "${words[$((k + 1))]:-}" in rm|*/rm|shred|*/shred) destructive=1 ;; esac ;;
          -*) ;;
          *) [ -z "$root_hit" ] && _axonflow_protected_target "$w" && root_hit="$w" ;;
        esac
        k=$((k + 1))
      done
      if [ "$destructive" = 1 ] && [ -n "$root_hit" ] && [ "$filtered" = 0 ]; then
        printf '%s' "a find that deletes under $root_hit"
        return 0
      fi
      ;;
  esac
  return 1
}

# _axonflow_lists_protected <segment>: prints the first protected path that
# echo, printf or ls prints, or that an unfiltered find walks.
_axonflow_lists_protected() {
  local seg="$1" w b k
  local -a words
  seg="${seg//\"/}"; seg="${seg//\'/}"
  read -r -a words <<<"$seg" || true
  [ "${#words[@]}" -gt 0 ] || return 0
  b="${words[0]##*/}"
  case "$b" in
    echo|printf|ls|find)
      if [ "$b" = find ]; then
        case " ${words[*]} " in *" -name "*|*" -iname "*|*" -path "*|*" -ipath "*|*" -regex "*) return 0 ;; esac
      fi
      for ((k = 1; k < ${#words[@]}; k++)); do
        w="${words[$k]}"
        case "$w" in -*) continue ;; esac
        if _axonflow_protected_target "$w"; then printf '%s' "$w"; return 0; fi
      done
      ;;
  esac
  return 0
}

_axonflow_catastrophic_reason_depth() {
  local depth="$1" cmd="$2" squeezed seg first arg k
  squeezed=$(printf '%s' "$cmd" | tr -d ' \t')
  case "$squeezed" in
    *':(){:|:&};:'*|*':(){:|:};:'*) printf '%s' "a fork bomb"; return 0 ;;
  esac
  if printf '%s' "$cmd" | LC_ALL=C grep -Eq '>[[:space:]]*/dev/(r?disk[0-9]|sd[a-z]|hd[a-z]|nvme[0-9]|xvd[a-z]|vd[a-z]|mmcblk[0-9])'; then
    printf '%s' "a raw write to a disk device"
    return 0
  fi
  # ${HOME}, ${HOME:?}, ${HOME:-x} ... all name the home directory: write them
  # as $HOME before the split below cuts the braces apart.
  cmd=$(printf '%s' "$cmd" | sed -E 's/\$\{HOME(:?[-?+=][^}]*)?\}/$HOME/g')
  # Expand brace lists the way the shell will (~/{tmp,cache} is ~/tmp
  # ~/cache; ~/{,x} includes ~/ itself), so a { } list is not read as a group.
  k=0
  while [ "$k" -lt 20 ] && [[ "$cmd" =~ ([^[:space:]{}\;\&\|]*)\{([^{}[:space:]]*,[^{}[:space:]]*)\}([^[:space:]{}\;\&\|]*) ]]; do
    local whole="${BASH_REMATCH[0]}" pre="${BASH_REMATCH[1]}" list="${BASH_REMATCH[2]}" post="${BASH_REMATCH[3]}" item out=""
    local IFS_SAVE="$IFS" noglob=0
    case "$-" in *f*) noglob=1 ;; esac
    set -f; IFS=','
    for item in $list""; do out="$out $pre$item$post"; done
    case "$list" in *,) out="$out $pre$post" ;; esac
    IFS="$IFS_SAVE"; [ "$noglob" = 1 ] || set +f
    cmd="${cmd/"$whole"/${out# }}"
    k=$((k + 1))
  done
  # One simple command per line (see the awk below). So
  # `git commit -m "x; rm -rf ~"` stays one command, and a here-doc body is
  # not read as commands.
  _AXONFLOW_CD_PROTECTED=""
  _AXONFLOW_PIPE_PROTECTED=""
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    if _axonflow_catastrophic_segment "$depth" "$seg"; then
      return 0
    fi
    # Remember a protected path a lister prints (echo ~, ls /, an unfiltered
    # find ~), for `... | xargs rm -rf` in the next command.
    _AXONFLOW_PIPE_PROTECTED=$(_axonflow_lists_protected "$seg")
    # Track `cd <protected>` (a bare cd goes home) for a later rm -rf *.
    read -r first arg _ <<<"${seg//[\"\']/}"
    case "${first#\\}" in
      cd|pushd)
        if [ -z "$arg" ] || _axonflow_protected_target "$arg"; then _AXONFLOW_CD_PROTECTED="${arg:-~}"
        else _AXONFLOW_CD_PROTECTED=""; fi
        ;;
    esac
  done <<EOF
$(printf '%s\n' "$cmd" | LC_ALL=C awk '
  # Here-doc bodies are data, not commands: drop them, unless a shell reads
  # the here-doc (bash <<EOF runs its body). Line continuations join lines.
  {
    if (skip != "") {
      t = $0; if (strip) sub(/^\t+/, "", t)
      if (t == skip) { skip = ""; if (!keep) next }
      if (!keep) next
      print; next
    }
    print
    s = $0; p = index(s, "<<")
    while (p > 0 && (substr(s, p + 2, 1) == "<" || (p > 1 && substr(s, p - 1, 1) == "<"))) {
      np = index(substr(s, p + 3), "<<"); p = (np > 0 ? p + 2 + np : 0)
    }
    if (p > 0) {
      rest = substr(s, p + 2); strip = 0
      if (substr(rest, 1, 1) == "-") { strip = 1; rest = substr(rest, 2) }
      sub(/^[ \t]*/, "", rest)
      if (match(rest, /^["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?/)) {
        d = substr(rest, 1, RLENGTH); gsub(/["\047]/, "", d); skip = d
        pre = substr(s, 1, p - 1); n = split(pre, parts, /[;&|(]/); last = parts[n]
        sub(/^[ \t]*/, "", last); split(last, w, /[ \t]+/); b = w[1]; sub(/.*\//, "", b)
        keep = (b ~ /^(bash|sh|zsh|dash|ksh)$/)
      }
    }
  }' | LC_ALL=C awk '
  { line = (NR > 1 ? line "\n" : "") $0 }
  END {
    # One simple command per output line. A $( ) or backtick substitution is
    # its own command (it runs) and stands in its outer command as one word,
    # so `echo "$(date) rm -rf /"` and `rm -rf $(true) ~` read as written.
    # Outside quotes ; | & ( ) { } and newlines split; inside double quotes
    # only a substitution does; inside single quotes nothing does.
    n = length(line); d = 0; q[0] = ""; buf[0] = ""; typ[0] = ""; par[0] = 0; extra = ""
    for (i = 1; i <= n; i++) {
      c = substr(line, i, 1); cq = q[d]
      if (c == "\\" && cq != "\047") {
        nx = substr(line, i + 1, 1)
        if (nx == "\n") { buf[d] = buf[d] " "; i++; continue }
        buf[d] = buf[d] c nx; i++; continue
      }
      if (cq == "\047") { if (c == "\047") q[d] = ""; buf[d] = buf[d] c; continue }
      if (c == "$" && substr(line, i + 1, 1) == "{") {
        j = index(substr(line, i), "}")
        if (j > 0) { buf[d] = buf[d] substr(line, i, j); i += j - 1; continue }
      }
      if ((c == "$" && substr(line, i + 1, 1) == "(") || (c == "`" && typ[d] != "`")) {
        if (c == "$") i++
        d++; q[d] = ""; buf[d] = ""; par[d] = 0; typ[d] = (c == "`" ? "`" : "$"); continue
      }
      if (c == "`" && typ[d] == "`" && cq == "") {
        extra = extra buf[d] "\n"; d--; buf[d] = buf[d] "__AXF_SUB__"; continue
      }
      if (cq == "\"") { if (c == "\"") q[d] = ""; buf[d] = buf[d] c; continue }
      if (c == "\047" || c == "\"") { q[d] = c; buf[d] = buf[d] c; continue }
      if (c == "{" && substr(line, i + 1, 1) == "}") { buf[d] = buf[d] "{}"; i++; continue }
      if (c == "(") { par[d]++; buf[d] = buf[d] "\n"; continue }
      if (c == ")") {
        if (par[d] > 0) { par[d]--; buf[d] = buf[d] "\n"; continue }
        if (d > 0 && typ[d] == "$") { extra = extra buf[d] "\n"; d--; buf[d] = buf[d] "__AXF_SUB__"; continue }
        buf[d] = buf[d] "\n"; continue
      }
      if (index(";|&{}\r\n", c) > 0) { buf[d] = buf[d] "\n"; continue }
      buf[d] = buf[d] c
    }
    while (d > 0) { extra = extra buf[d] "\n"; d-- }
    print buf[0]; printf "%s", extra
  }' | sed -e 's/^[[:space:]]*[!]//')
EOF
  return 1
}

# axonflow_catastrophic_reason <tool_name> <tool_input_json>: prints the
# reason and returns 0 when the call is catastrophic. Only Bash is checked.
axonflow_catastrophic_reason() {
  local tool="$1" input="$2" cmd
  [ "$tool" = "Bash" ] || return 1
  cmd=$(printf '%s' "$input" | jq -r '.command // empty' 2>/dev/null) || return 1
  [ -n "$cmd" ] || return 1
  _axonflow_catastrophic_reason_depth 0 "$cmd"
}

# axonflow_catastrophic_reason_nojq <hook_input_json>: the same check when jq
# is missing, reading tool_name and command with sed (one-line hook JSON).
axonflow_catastrophic_reason_nojq() {
  local input="$1" tool cmd
  tool=$(printf '%s' "$input" | sed -n -E 's/.*"tool_name"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/p' | head -1)
  [ "$tool" = "Bash" ] || return 1
  cmd=$(printf '%s' "$input" | sed -n -E 's/.*"command"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | head -1)
  [ -n "$cmd" ] || return 1
  cmd=$(printf '%s' "$cmd" | sed -e 's/\\"/"/g' -e 's/\\\\/\\/g')
  _axonflow_catastrophic_reason_depth 0 "$cmd"
}

# --- local audit log -------------------------------------------------------

# _axonflow_redact: stdin to stdout with likely secrets replaced.
_axonflow_redact() {
  local in
  in=$(cat)
  # mysql -pSECRET: the password is glued to -p (only for the mysql family,
  # where -p takes one; find -print and gcc -pthread do not).
  case "$in" in
    *mysql*|*mariadb*) in=$(printf '%s' "$in" | LC_ALL=C sed -E 's/(^|[[:space:]])-p[^[:space:]]+/\1-p[REDACTED]/g') ;;
  esac
  printf '%s' "$in" | LC_ALL=C sed -E \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY-----.*/[REDACTED private key]/' \
    -e 's/(AKIA|ASIA)[0-9A-Z]{16}/[REDACTED]/g' \
    -e 's/(sk-|sk_live_|rk_live_|ghp_|gho_|ghs_|github_pat_|xox[abpr]-|glpat-|npm_)[A-Za-z0-9_-]{8,}/[REDACTED]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}/[REDACTED]/g' \
    -e 's#([A-Za-z][A-Za-z0-9+.-]*://[^/:@[:space:]]+):[^@/[:space:]]+@#\1:[REDACTED]@#g' \
    -e 's/(^|[[:space:]])(-u|--user)[[:space:]]+([^:[:space:]]+):[^[:space:]]+/\1\2 \3:[REDACTED]/g' \
    -e 's/(--password|--passwd|--pass|_authToken|_auth|_password)([[:space:]=]+)[^[:space:]]+/\1\2[REDACTED]/g' \
    -e 's/([Bb]earer|[Bb]asic)[[:space:]]+[A-Za-z0-9._~+\/=-]{8,}/\1 [REDACTED]/g' \
    -e 's/([Pp][Aa][Ss][Ss]([Ww][Oo][Rr][Dd]|[Ww][Dd])?|[Ss][Ee][Cc][Rr][Ee][Tt]|[Tt][Oo][Kk][Ee][Nn]|[Aa][Pp][Ii][-_]?[Kk][Ee][Yy])([^=:[:space:]]{0,20}["'"'"']?[[:space:]]*[=:][[:space:]]*)["'"'"']?[^[:space:]"'"'"']+/\1\3[REDACTED]/g'
}

# axonflow_degraded_log <kind> <detail> <tool_name> <statement> <session_id> <cwd>
# Appends one JSON line to ~/.config/axonflow/degraded-audit.jsonl (0600,
# directory 0700; AXONFLOW_CONFIG_DIR is honored), so calls that ran without
# governance can be reconciled later. <kind> is unlinked (also a rejected
# credential's cooldown, detail auth_failure), limit, seatbelt,
# host_management or read_only (the shared vocabulary of every AxonFlow
# plugin; read_only is a read-only tool a fail-closed deny let run);
# <statement> is what the hook sends to check_policy: only its SHA-256 and its
# first 500 characters are kept, with likely secrets (keys, tokens, passwords,
# private keys) replaced by [REDACTED]. Append-only; at 5 MB the file moves to
# degraded-audit.jsonl.1 (replacing the previous one), so it stays bounded.
# A symlinked log is never written through. Never fails the hook.
axonflow_degraded_log() {
  local kind="$1" detail="$2" tool="$3" statement="$4" sid="$5" cwd="$6" line sha head size
  (
    umask 077
    if [ ! -d "$_AXONFLOW_DEGRADED_LOG_DIR" ]; then
      # Only a directory this plugin creates is chmod-ed.
      mkdir -p "$_AXONFLOW_DEGRADED_LOG_DIR" 2>/dev/null && chmod 0700 "$_AXONFLOW_DEGRADED_LOG_DIR" 2>/dev/null
    fi
    [ -L "$AXONFLOW_DEGRADED_LOG" ] && exit 0
    size=$({ wc -c <"$AXONFLOW_DEGRADED_LOG"; } 2>/dev/null | tr -d ' ')
    if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt 5242880 ]; then
      # A symlink at .1 is removed (the link, never its target), so rotation
      # cannot be blocked and never writes through it.
      [ -L "$AXONFLOW_DEGRADED_LOG.1" ] && rm -f -- "$AXONFLOW_DEGRADED_LOG.1" 2>/dev/null
      [ -e "$AXONFLOW_DEGRADED_LOG.1" ] && [ ! -f "$AXONFLOW_DEGRADED_LOG.1" ] || mv -f "$AXONFLOW_DEGRADED_LOG" "$AXONFLOW_DEGRADED_LOG.1" 2>/dev/null
    fi
    sha=$(printf '%s' "$statement" | { shasum -a 256 2>/dev/null || sha256sum 2>/dev/null; } | awk '{print $1}')
    head=$(printf '%s' "$statement" | cut -c1-500 | head -c 2000 | _axonflow_redact)
    line=$(jq -cn \
      --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg client "${AXONFLOW_CLIENT_HEADER:-claude-code-plugin}" \
      --arg kind "$kind" --arg detail "$detail" --arg tool "$tool" \
      --arg sid "$sid" --arg cwd "$cwd" --arg sha "$sha" \
      --arg head "$head" \
      '{ts: $ts, client: $client, kind: $kind, detail: $detail, tool_name: $tool, session_id: $sid, cwd: $cwd, statement_sha256: $sha, statement_head: $head}' 2>/dev/null) || exit 0
    printf '%s\n' "$line" >>"$AXONFLOW_DEGRADED_LOG" 2>/dev/null
    chmod 0600 "$AXONFLOW_DEGRADED_LOG" 2>/dev/null
  ) || true
}

# --- once-per-session warning ----------------------------------------------

# axonflow_degraded_notice_due <kind> <session_id>: prints "full" for the
# first call of a session, "short" every Nth call after it, nothing otherwise.
axonflow_degraded_notice_due() {
  local kind="$1" sid="$2" key file n every
  every="${AXONFLOW_DEGRADED_REMINDER_EVERY:-20}"
  [[ "$every" =~ ^[1-9][0-9]{0,4}$ ]] || every=20
  key=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-' | cut -c1-80)
  [ -n "$key" ] || key="nosession-$(date -u +%Y-%m-%d)"
  file="${_AXONFLOW_DEGRADED_CACHE}/${kind}-${key}"
  (umask 077 && mkdir -p "$_AXONFLOW_DEGRADED_CACHE") 2>/dev/null
  n=$(awk 'NR==1 {print $1}' "$file" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  n=$((n + 1))
  (umask 077 && printf '%s\n' "$n" >"$file") 2>/dev/null
  if [ "$n" -eq 1 ]; then
    echo full
  elif [ $(((n - 1) % every)) -eq 0 ]; then
    echo short
  fi
}

# axonflow_degraded_mark_shown <kind> <session_id>: the SessionStart hook
# already showed the full warning, so the first tool call does not repeat it.
axonflow_degraded_mark_shown() {
  local kind="$1" sid="$2" key file
  key=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-' | cut -c1-80)
  [ -n "$key" ] || key="nosession-$(date -u +%Y-%m-%d)"
  file="${_AXONFLOW_DEGRADED_CACHE}/${kind}-${key}"
  (umask 077 && mkdir -p "$_AXONFLOW_DEGRADED_CACHE" && printf '1\n' >"$file") 2>/dev/null
}

# --- messages ---------------------------------------------------------------

# axonflow_link_command: the exact command that links this installation.
axonflow_link_command() {
  local dir
  dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)"
  printf 'node "%s/hosted-link.mjs"' "$dir"
}

# The warning texts are shared with the Codex, Cursor and OpenClaw plugins.
axonflow_unlinked_message() {
  printf '%s' "AxonFlow governance is OFF for this session: this install is not linked to an AxonFlow account (or its saved credential is missing, expired or unreadable). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}. To turn governance on, link it (needs a Hosted account, https://portal.try.getaxonflow.com/hosted/start): $(axonflow_link_command)."
}

axonflow_unlinked_reminder() {
  printf '%s' "AxonFlow governance is still OFF (not linked). Link it: $(axonflow_link_command)."
}

# axonflow_limit_fact_plain <limit_type>: what ran out, without tier wording
# (a paid tenant hits these limits too).
axonflow_limit_fact_plain() {
  case "$1" in
    per_minute)               printf '%s' "the per-minute request limit was reached" ;;
    daily_quota)              printf '%s' "the daily governed-event limit is used up" ;;
    monthly_governed_events)  printf '%s' "the monthly governed-event allowance is used up" ;;
    *)                        printf '%s' "an AxonFlow request limit was reached ($(printf '%s' "$1" | tr -cd 'a-z_' | cut -c1-40))" ;;
  esac
}

# axonflow_limit_reset_text <limit_type> <deadline_epoch>: when it resets.
axonflow_limit_reset_text() {
  local type="$1" deadline="$2" now y m cap
  now=$(date -u +%s)
  # A deadline is only worded when it is plausible for its limit: at most
  # 120 s ahead for a per-minute or rate limit, 32 days for anything else.
  case "$type" in per_minute|rate_limited) cap=120 ;; auth_failure) cap=300 ;; *) cap=2764800 ;; esac
  if [[ "$deadline" =~ ^[0-9]{1,12}$ ]] && [ "$deadline" -gt $((now + cap)) ]; then
    deadline=""
  fi
  if [ "$type" = monthly_governed_events ]; then
    y=$(date -u +%Y); m=$(date -u +%m); m=$((10#$m + 1))
    if [ "$m" -gt 12 ]; then m=1; y=$((y + 1)); fi
    printf 'the start of next month (%04d-%02d-01T00:00:00Z)' "$y" "$m"
  elif [[ "$deadline" =~ ^[0-9]+$ ]] && [ "$deadline" -gt "$now" ] && [ $((deadline - now)) -le 600 ]; then
    printf 'about %s seconds from now' "$((deadline - now))"
  elif [[ "$deadline" =~ ^[0-9]+$ ]] && [ "$deadline" -gt "$now" ]; then
    printf '%s' "$(date -u -r "$deadline" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$deadline" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
  else
    printf 'the limit resets'
  fi
}

# Where a Hosted account completes payment. The server's checkout_url is an
# API path called with POST, so the warning names the Portal instead.
AXONFLOW_HOSTED_PORTAL_URL="https://portal.try.getaxonflow.com/hosted/start"

axonflow_payment_message() {
  printf '%s' "AxonFlow governance is OFF: this Hosted account has no active plan. Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}. To turn governance on, complete checkout in the Hosted Portal: ${AXONFLOW_HOSTED_PORTAL_URL}"
}

axonflow_payment_reminder() {
  printf '%s' "AxonFlow governance is still OFF (no active Hosted plan). Complete checkout: ${AXONFLOW_HOSTED_PORTAL_URL}"
}

axonflow_limit_message() {
  local type="$1" deadline="$2"
  printf '%s' "AxonFlow governance is OFF until $(axonflow_limit_reset_text "$type" "$deadline"): $(axonflow_limit_fact_plain "$type"). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}."
}

axonflow_limit_reminder() {
  printf '%s' "AxonFlow governance is still OFF until $(axonflow_limit_reset_text "$1" "$2") ($(printf '%s' "$1" | tr -cd 'a-z_' | cut -c1-40))."
}

axonflow_seatbelt_reason() {
  printf '%s' "AxonFlow seatbelt: blocked a catastrophic command ($1). This check runs locally and stays on even when AxonFlow governance is degraded."
}

# --- recovery from inside a session ----------------------------------------

# axonflow_plugin_id: this plugin's id as Claude Code names it,
# axonflow@<marketplace> (the marketplace is read from the install path:
# .../plugins/cache/<marketplace>/<plugin>/<version>; a dev checkout is
# axonflow@axonflow).
axonflow_plugin_id() {
  local root market
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)"
  market=$(basename "$(dirname "$(dirname "$root")")")
  case "$(basename "$(dirname "$(dirname "$(dirname "$root")")")")" in
    cache) printf 'axonflow@%s' "$market" ;;
    *) printf 'axonflow@axonflow' ;;
  esac
}

# axonflow_host_management_command <tool_name> <tool_input_json>: classifies a
# Claude Code management command so a session can always recover:
#   prints "allow" for `claude plugin|plugins list`, `claude mcp list` and
#     `claude plugin enable <this plugin>` (they cannot weaken governance);
#   prints "ask" for `claude plugin disable <this plugin>`: the agent never
#     turns governance off without a human confirming;
#   returns 1 for anything else, which goes through the normal checks.
# Only ONE command with no separators, run as a bare `claude` (not ./claude
# or /some/dir/claude), with this plugin's exact id, qualifies.
axonflow_host_management_command() {
  local tool="$1" input="$2" cmd w0 w1 w2 w3 w4 id
  [ "$tool" = "Bash" ] || return 1
  cmd=$(printf '%s' "$input" | jq -r '.command // empty' 2>/dev/null) || return 1
  case "$cmd" in *[\;\&\|\`\$\(\)\{\}\<\>\\\"\']*|*$'\n'*|*$'\r'*) return 1 ;; esac
  read -r w0 w1 w2 w3 w4 _ <<<"$cmd"
  [ "$w0" = claude ] || return 1
  id=$(axonflow_plugin_id)
  case "$w1 $w2" in
    "plugin list"|"plugins list"|"mcp list")
      [ -z "$w3" ] && { echo allow; return 0; } ;;
    "plugin enable"|"plugins enable")
      [ "$w3" = "$id" ] && [ -z "$w4" ] && { echo allow; return 0; } ;;
    "plugin disable"|"plugins disable")
      [ "$w3" = "$id" ] && [ -z "$w4" ] && { echo ask; return 0; } ;;
  esac
  return 1
}

# axonflow_user_settings_file: Claude Code's user-scope settings file.
axonflow_user_settings_file() {
  printf '%s/settings.json' "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
}

# _axonflow_norm_path <path> [cwd]: an absolute path with ~, $HOME and
# ${HOME} expanded, a relative path taken from <cwd>, and ".", ".." and "//"
# resolved (by text: symlinks are not followed). Glob characters are kept.
_axonflow_norm_path() {
  local p="$1" cwd="${2:-}" part out="" k=0 j nog=0 ifs_save="$IFS"
  local -a st
  # shellcheck disable=SC2088 # a literal ~ is matched here, then expanded
  case "$p" in
    "~") p="$HOME" ;;
    "~/"*) p="$HOME/${p#\~/}" ;;
    '$HOME'|'${HOME}') p="$HOME" ;;
    '$HOME/'*) p="$HOME/${p#\$HOME/}" ;;
    '${HOME}/'*) p="$HOME/${p#\$\{HOME\}/}" ;;
  esac
  case "$p" in
    /*) ;;
    *) [ -n "$cwd" ] || return 1; p="$cwd/$p" ;;
  esac
  case "$-" in *f*) nog=1 ;; esac
  set -f; IFS=/
  for part in $p; do
    case "$part" in
      ''|.) ;;
      ..) [ "$k" -gt 0 ] && k=$((k - 1)) ;;
      *) st[$k]="$part"; k=$((k + 1)) ;;
    esac
  done
  IFS="$ifs_save"; [ "$nog" = 1 ] || set +f
  j=0
  while [ "$j" -lt "$k" ]; do out="$out/${st[$j]}"; j=$((j + 1)); done
  printf '%s' "${out:-/}"
}

# _axonflow_protected_hit <normalized path or glob> [cwd]: prints what the path
# names and returns 0 when it is a file that can switch governance off:
#   - Claude Code's settings: the user's (settings.json, settings.local.json)
#     and a project's .claude/settings{,.local}.json, or the user settings
#     directory itself;
#   - AxonFlow's config directory (the linked credential, the local log, the
#     linked-session markers), the directory itself, or a directory above it
#     inside the home directory (~/.config).
# A glob matches when it would match one of those files.
_axonflow_protected_hit() {
  local p="$1" cwd="${2:-}" ucfg cfg hcfg c home
  home=$(_axonflow_norm_path "$HOME") || home="$HOME"
  ucfg=$(_axonflow_norm_path "${CLAUDE_CONFIG_DIR:-$HOME/.claude}") || return 1
  cfg=$(_axonflow_norm_path "$_AXONFLOW_DEGRADED_LOG_DIR") || return 1
  hcfg="$home/.config/axonflow"
  for c in "$ucfg/settings.json" "$ucfg/settings.local.json" "$ucfg" \
           "$cfg/hosted-claude-code.json" "$cfg/try-registration.json" "$cfg/degraded-audit.jsonl" "$cfg/linked-sessions" "$cfg" \
           "$hcfg/hosted-claude-code.json" "$hcfg" "$_AXONFLOW_LINKED_CACHE_DIR" ${cwd:+"$cwd/.claude/settings.json" "$cwd/.claude/settings.local.json"}; do
    # shellcheck disable=SC2053 # $p is matched as a glob on purpose
    if [[ "$c" == $p ]]; then printf '%s' "$c"; return 0; fi
  done
  case "$p" in
    */.claude/settings.json|*/.claude/settings.local.json) printf '%s' "$p"; return 0 ;;
    "$cfg"/*|"$hcfg"/*|"$_AXONFLOW_LINKED_CACHE_DIR"/*) printf '%s' "$p"; return 0 ;;
  esac
  # A directory above the AxonFlow config, inside the home directory (~/.config).
  if [ "$p" != "$home" ] && [ "$p" != "/" ]; then
    case "$p" in
      "$home"/*)
        case "$cfg" in "$p"/*) printf '%s' "$p"; return 0 ;; esac
        case "$hcfg" in "$p"/*) printf '%s' "$p"; return 0 ;; esac
        ;;
    esac
  fi
  return 1
}

# axonflow_touches_protected_config <tool_name> <tool_input_json> [cwd]:
# prints what is touched and returns 0 when the call writes (Write, Edit,
# NotebookEdit) or names (Bash) a file that can switch governance off (see
# _axonflow_protected_hit). The hook then asks; it never softens a deny. A
# Bash command is read word by word: quotes dropped, `cd DIR` and NAME=value
# tracked, ~ and $HOME expanded, and a word's value after "=" checked too.
# Out of scope: a path built by an interpreter or read from a file.
axonflow_touches_protected_config() {
  local tool="$1" input="$2" cwd="${3:-}" f n cmd low w cand v k hit
  local -a names vals words
  case "$tool" in
    Write|Edit|NotebookEdit|MultiEdit)
      f=$(printf '%s' "$input" | jq -r '.file_path // .notebook_path // empty' 2>/dev/null)
      [ -n "$f" ] || return 1
      n=$(_axonflow_norm_path "$f" "$cwd") || return 1
      _axonflow_protected_hit "$n" "$cwd"
      return $?
      ;;
    Bash) ;;
    *) return 1 ;;
  esac
  cmd=$(printf '%s' "$input" | jq -r '.command // empty' 2>/dev/null)
  [ -n "$cmd" ] || return 1
  low=$(printf '%s' "$cmd" | tr '[:upper:]' '[:lower:]')
  case "$low" in
    *claude_config_dir*|*.config/axonflow*|*hosted-claude-code*|*degraded-audit*|*linked-sessions*|*.claude/settings*)
      printf '%s' "a Claude Code or AxonFlow config path"; return 0 ;;
    *.claude*settings*|*settings*.claude*)
      printf '%s' "a Claude Code settings path"; return 0 ;;
  esac
  cmd=$(printf '%s' "$cmd" | sed -E 's/\$\{HOME(:?[-?+=][^}]*)?\}/$HOME/g' | tr ';|&()<>\n\t`' '          ')
  cmd="${cmd//\"/}"
  cmd="${cmd//\'/}"
  set -f
  read -r -a words <<<"$cmd" || true
  set +f
  k=0
  while [ "$k" -lt "${#words[@]}" ]; do
    w="${words[$k]}"
    # Expand the NAME=value assignments seen so far.
    v=0
    while [ "$v" -lt "${#names[@]}" ]; do
      w="${w//\$\{${names[$v]}\}/${vals[$v]}}"
      w="${w//\$${names[$v]}/${vals[$v]}}"
      v=$((v + 1))
    done
    case "$w" in
      cd|pushd)
        cand="${words[$((k + 1))]:-~}"
        if n=$(_axonflow_norm_path "$cand" "$cwd"); then cwd="$n"; fi
        ;;
    esac
    if [[ "$w" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      names[${#names[@]}]="${BASH_REMATCH[1]}"
      vals[${#vals[@]}]="${BASH_REMATCH[2]}"
    fi
    for cand in "$w" "${w#*=}"; do
      n=$(_axonflow_norm_path "$cand" "$cwd") || continue
      if hit=$(_axonflow_protected_hit "$n" "$cwd"); then printf '%s' "$hit"; return 0; fi
    done
    k=$((k + 1))
  done
  return 1
}

# Kept for callers of the earlier name.
axonflow_touches_user_settings() { axonflow_touches_protected_config "$@" >/dev/null; }

# --- linked sessions ---------------------------------------------------------

# A session that has used a linked Hosted credential is marked, so a credential
# that later goes missing, expires or becomes unreadable in that session denies
# (re-link) instead of degrading: otherwise an agent could turn governance off
# by moving or editing the credential file. The marker is written twice, in
# AxonFlow's config directory and in its cache directory, and either one
# counts: moving the whole config directory away keeps the cache marker.
_AXONFLOW_LINKED_DIR="${_AXONFLOW_DEGRADED_LOG_DIR}/linked-sessions"
_AXONFLOW_LINKED_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/linked-sessions"
_axonflow_linked_name() {
  local s
  s=$(printf '%s' "$1" | tr -cd 'A-Za-z0-9._-' | cut -c1-128)
  case "$s" in ''|.|..) return 1 ;; esac
  printf '%s' "$s"
}
_axonflow_linked_file() { # <session id> [dir]
  local s
  s=$(_axonflow_linked_name "$1") || return 1
  printf '%s/%s' "${2:-$_AXONFLOW_LINKED_DIR}" "$s"
}
axonflow_mark_session_linked() {
  local s d
  s=$(_axonflow_linked_name "$1") || return 0
  for d in "$_AXONFLOW_LINKED_DIR" "$_AXONFLOW_LINKED_CACHE_DIR"; do
    [ -f "$d/$s" ] && continue
    (
      umask 077
      if [ ! -d "${d%/*}" ]; then
        mkdir -p "${d%/*}" 2>/dev/null && chmod 0700 "${d%/*}" 2>/dev/null
      fi
      [ -L "$d" ] && exit 0
      mkdir -p "$d" 2>/dev/null
      : >"$d/$s"
    ) 2>/dev/null || true
  done
}
axonflow_session_was_linked() {
  local s
  s=$(_axonflow_linked_name "$1") || return 1
  [ -f "$_AXONFLOW_LINKED_DIR/$s" ] || [ -f "$_AXONFLOW_LINKED_CACHE_DIR/$s" ]
}
# Markers older than 30 days are pruned (at session start).
axonflow_prune_linked_sessions() {
  local d
  for d in "$_AXONFLOW_LINKED_DIR" "$_AXONFLOW_LINKED_CACHE_DIR"; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    find "$d" -maxdepth 1 -type f -mtime +30 -delete 2>/dev/null || true
  done
}
axonflow_relink_reason() {
  printf '%s' "AxonFlow governance blocked: this session used a linked AxonFlow Hosted credential, and that credential is now missing, expired or unreadable, so tool calls are blocked instead of running ungoverned. Re-link it yourself (not the agent), in a terminal: $(axonflow_link_command)"
}

# --- limit stamps -------------------------------------------------------------

# axonflow_throttle_deadline: the epoch deadline in the shared throttle file.
axonflow_throttle_deadline() {
  awk 'NR==1 {print $1}' "${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" 2>/dev/null
}

# axonflow_limit_stamp_gates: 0 when the active (non-auth) throttle stamp
# should keep this call off the network.
#   - In Hosted mode no stamp ever does: every call makes the real check, and
#     only the server's answer to THAT call degrades it. The stamp only words
#     the warning. (A stamp is a file the agent can write; rewritten every two
#     minutes it would otherwise hold Hosted calls off the network for good.)
#   - Self-hosted, a per-minute or plain rate limit does, so a real back-off is
#     not re-sent into the limiter: for at most 120 s from when the stamp was
#     written AND before its own deadline. A gated self-hosted call is denied,
#     so a forged stamp only blocks its forger. Every other stamp gates nothing.
axonflow_limit_stamp_gates() {
  local f="${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" type mtime now window deadline
  [ "${AXONFLOW_MODE:-}" = "community-saas" ] && return 1
  type=$(awk 'NR==1 {print $2}' "$f" 2>/dev/null)
  case "$type" in
    per_minute|rate_limited) window=120 ;;
    *) return 1 ;;
  esac
  mtime=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null)
  now=$(date -u +%s)
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 1
  [ "$mtime" -le "$now" ] || return 1
  [ $((now - mtime)) -le "$window" ] || return 1
  deadline=$(awk 'NR==1 {print $1}' "$f" 2>/dev/null)
  [[ "$deadline" =~ ^[0-9]{1,12}$ ]] && [ "$deadline" -le $((now + window)) ]
}

# axonflow_auth_stamp_gates: 0 when the active stamp is a 401 cooldown that
# should still answer this call: at most 300 s from when it was written and
# with a deadline at most 300 s ahead. A stamp outside that (written by hand,
# "9999999999 auth_failure") is ignored, and the call makes the real check.
axonflow_auth_stamp_gates() {
  local f="${_AXONFLOW_THROTTLE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/axonflow/throttle-until}" type mtime now deadline
  type=$(awk 'NR==1 {print $2}' "$f" 2>/dev/null)
  [ "$type" = auth_failure ] || return 1
  mtime=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null)
  now=$(date -u +%s)
  [[ "$mtime" =~ ^[0-9]+$ ]] || return 1
  [ "$mtime" -le "$now" ] || return 1
  [ $((now - mtime)) -le 300 ] || return 1
  deadline=$(awk 'NR==1 {print $1}' "$f" 2>/dev/null)
  [[ "$deadline" =~ ^[0-9]{1,12}$ ]] && [ "$deadline" -le $((now + 300)) ]
}

# axonflow_auth_message <endpoint> <deadline>: a self-hosted agent rejected the
# credential (HTTP 401); calls run, warned and logged, during the cooldown.
axonflow_auth_message() {
  printf '%s' "AxonFlow governance is OFF until $(axonflow_limit_reset_text auth_failure "$2"): the AxonFlow agent at $1 rejected this plugin's credential (HTTP 401). Tool calls are allowed, except a local catastrophic-command check, and they are logged locally to ${AXONFLOW_DEGRADED_LOG}. Fix AXONFLOW_AUTH (base64 of org_id:license_key)."
}
axonflow_auth_reminder() {
  printf '%s' "AxonFlow governance is still OFF (the AxonFlow agent rejected the credential, HTTP 401)."
}

# axonflow_request_limit <limit_type>: 0 for a limit on request volume, the
# only kind that degrades (in Hosted mode). A feature or object-count limit
# keeps its deny.
axonflow_request_limit() {
  case "$1" in per_minute|rate_limited|daily_quota|monthly_governed_events) return 0 ;; esac
  return 1
}

# axonflow_plugin_disabled: 0 when Claude Code's USER settings disable this
# exact plugin (enabledPlugins["axonflow@<marketplace>"] is boolean false).
# `claude plugin disable` writes it, but a session that is already running
# keeps its loaded hooks; reading it here lets a disable take effect at the
# next tool call. Only the user scope counts: a project or local settings file
# lives in a directory the agent can write and cd into, so it must not be able
# to switch governance off.
# axonflow_seatbelt_off [cwd]: 0 when the user switched the seatbelt off with
# AXONFLOW_SEATBELT=off. Claude Code passes a project's and a local settings
# file's "env" block to hook processes (checked on Claude Code 2.1.337), so a
# repository could switch the seatbelt off for itself. The value is therefore
# ignored whenever a project or local settings file in scope mentions
# AXONFLOW_SEATBELT: one under CLAUDE_PROJECT_DIR, the call's cwd, the hook's
# working directory, or any directory above them (the user settings file is
# skipped). Only the user settings and the launching shell can switch it off;
# when one of them and a project file both set it, the two cannot be told
# apart, and the seatbelt stays on.
axonflow_seatbelt_off() {
  [ "${AXONFLOW_SEATBELT:-on}" = off ] || return 1
  local d f u
  u=$(axonflow_user_settings_file)
  for d in "${CLAUDE_PROJECT_DIR:-}" "${1:-}" "$PWD"; do
    case "$d" in /*) ;; *) continue ;; esac
    while :; do
      for f in "$d/.claude/settings.json" "$d/.claude/settings.local.json"; do
        [ "$f" = "$u" ] && continue
        [ -e "$f" ] || continue
        # An unreadable file might set it: stay on.
        [ -r "$f" ] || return 1
        LC_ALL=C grep -q 'AXONFLOW_SEATBELT' "$f" 2>/dev/null && return 1
      done
      [ "$d" = / ] && break
      d=$(dirname -- "$d")
    done
  done
  return 0
}

axonflow_plugin_disabled() {
  local f d links bom
  f=$(axonflow_user_settings_file)
  d="${f%/*}"
  # A symlinked file or directory, or a hard link (link count above 1), can
  # point at a file the agent controls: none of them is trusted as a disable.
  [ -f "$f" ] && [ ! -L "$f" ] && [ ! -L "$d" ] || return 1
  links=$(stat -f %l "$f" 2>/dev/null || stat -c %h "$f" 2>/dev/null)
  [ "$links" = 1 ] || return 1
  # A byte-order mark is not JSON Claude Code writes; refuse it.
  bom=$(head -c 3 "$f" 2>/dev/null | od -An -tx1 | tr -d ' \n')
  [ "$bom" != "efbbbf" ] || return 1
  # Exactly one JSON document (jq -s), so a second document cannot flip it.
  jq -s -e --arg k "$(axonflow_plugin_id)" 'length == 1 and (.[0] | type == "object") and (.[0].enabledPlugins[$k] == false)' "$f" >/dev/null 2>&1
}

# axonflow_system_message <text>: one hook JSON document that shows <text> to
# the user and leaves the decision to Claude Code's normal permission flow.
axonflow_system_message() {
  jq -cn --arg m "$1" '{systemMessage: $m}'
}
