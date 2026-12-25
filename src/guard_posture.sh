# shellcheck shell=bash disable=SC2016  # jq programs in single quotes
# -------- 5dive guard look posture|web — what only root can see, read-only (DIVE-11132) --------
#
# Root (the security seat) runs as an ordinary account. Half of a real posture
# sweep is invisible from there: the live firewall, sshd's EFFECTIVE settings
# (cloud-init's 0600 drop-in), sudoers, which services run as root and what
# they execute, and the web server's access log. These two views read them as
# root and print ONLY metadata: a path, a line number, a mode, an owner, who
# can reach it, and the one command that fixes it. Never a file's content,
# never a secret, never a query value.
#
#   posture  findings {sev, check, where, who, why, fix, rebreak}, plus what was
#            checked (with its positive control) and what was NOT checked.
#   web      the access-log digest: outside sources with >= 15 refused requests,
#            and leak-shaped paths that answered 2xx (a dotfile, a backup, a
#            WordPress user list through ?rest_route=, ?author=N, debug.log).
#
# Every reach of the box is a seam (_gp_*) the unit test replaces.

GP_REFUSED_MIN=15            # refused requests from one source before it is listed
GP_FIND_CAP=5000             # secret-file candidates examined at most
GP_LOG_LINES=400000          # access-log lines read at most per file
GP_ROOT_USER=root            # the one account allowed to own what root runs (a test seam)
GP_ROOT_GROUP=root           # the one group allowed to write what root runs (a test seam, separate from the account)

# ---------------------------------------------------------------------------
# seams
# ---------------------------------------------------------------------------

_gp_roots() { printf '%s\n' /etc /srv /opt /var/www /var/backups /home /root /tmp /usr/local/etc; }
_gp_as_nobody() { runuser -u nobody -- "$@" 2>/dev/null; }      # test -r / test -w as an account with no rights
_gp_as_account() { runuser -u "$1" -- "${@:2}" 2>/dev/null; }   # the same, as one named account with its own groups
# Paths on stdin -> the ones that account can read, asked in ONE process. This shell holds the whole
# CLI, so every process it starts is slow: about ten per file took 4 minutes on a busy server
# (DIVE-11637). bash -p: no BASH_ENV of the caller's.
_GP_READS='while IFS= read -r p; do [[ ! -r "$p" ]] || printf "%s\n" "$p"; done'
_gp_nobody_reads() { _gp_as_nobody bash -pc "$_GP_READS"; }
_gp_account_reads() { _gp_as_account "$1" bash -pc "$_GP_READS"; }
_gp_secret_candidates() {  # <folder>... -> "<mode>\t<owner>\t<group>\t<file>" per file whose name says it may hold a secret
  find "$@" -xdev -maxdepth 7 \
             \( -name node_modules -o -name .git -o -name .cache -o -path /etc/ssl/certs -o -path '/proc' \) -prune -o \
             -type f \( -name '.env' -o -name '.env.*' -o -name '*.env' -o -name '.htpasswd' -o -name '*.htpasswd' \
               -o -name '*.pem' -o -name '*.key' -o -name 'id_rsa' -o -name 'id_dsa' -o -name 'id_ecdsa' -o -name 'id_ed25519' \
               -o -name '*.sql' -o -name '*.sql.gz' -o -name '*.dump' -o -name '*.p12' -o -name '*.pfx' -o -name '*.kdbx' \
               -o -name 'credentials.json' -o -name '*.tfstate' -o -name 'wp-config.php' -o -name '.pgpass' -o -name '.my.cnf' \
               -o -name '.netrc' -o -name '.git-credentials' -o -name 'Caddyfile' -o -name '*.caddy' -o -name '*.caddyfile' \
               -o -name '*.bak' -o -name '*backup*.tar.gz' -o -name '*backup*.tgz' -o -name '*backup*.zip' -o -name '*dump*.gz' \
               -o -path '/etc/nginx/*.conf' \) -printf '%m\t%u\t%g\t%p\n' 2>/dev/null | head -n "$GP_FIND_CAP" || true
}
_gp_sshd_T() { sshd -T 2>/dev/null; }
_gp_sshd_files() { printf '%s\n' /etc/ssh/sshd_config; ls -1 /etc/ssh/sshd_config.d/*.conf 2>/dev/null; return 0; }
_gp_listen_addrs() {  # "<proto>\t<addr>\t<port>\t<pid>"
  ss -Hlntup 2>/dev/null | awk '
    { proto=$1; la=$5; n=split(la, p, ":"); port=p[n]; addr=substr(la, 1, length(la)-length(port)-1)
      sub(/%.*/, "", addr); gsub(/^\[|\]$/, "", addr)
      pid=""; if (match($0, /pid=[0-9]+/)) pid=substr($0, RSTART+4, RLENGTH-4)
      if (port ~ /^[0-9]+$/) printf "%s\t%s\t%s\t%s\n", proto, addr, port, pid }'
  return 0
}
_gp_proc_name() { cat "/proc/$1/comm" 2>/dev/null || true; }
_gp_ufw() { command -v ufw >/dev/null 2>&1 && ufw status verbose 2>/dev/null; return 0; }
_gp_nft() { command -v nft >/dev/null 2>&1 && nft list ruleset 2>/dev/null; return 0; }
_gp_ipt() { command -v iptables >/dev/null 2>&1 && iptables -S INPUT 2>/dev/null; return 0; }
_gp_sudoers_files() { printf '%s\n' /etc/sudoers; ls -1 /etc/sudoers.d/* 2>/dev/null; return 0; }
_gp_secure_path() { grep -hoE '^[[:space:]]*Defaults[[:space:]]+secure_path[[:space:]]*=[[:space:]]*"?[^"]+' /etc/sudoers /etc/sudoers.d/* 2>/dev/null | sed -E 's/.*=[[:space:]]*"?//' | tail -n1; }
_gp_root_services() {  # "<unit>\t<exec path and argv, space separated>" for running services with no User= (root)
  local -a units=()
  mapfile -t units < <(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '$1 ~ /\.service$/ {print $1}')
  (( ${#units[@]} )) || return 0
  systemctl show -p Id -p User -p ExecStart -- "${units[@]}" 2>/dev/null | awk '
    function flush() { if (id != "" && (u == "" || u == "root")) { a=""; s=x
             while (match(s, /(path|argv\[\])=[^;]*/)) { a=a " " substr(s, RSTART, RLENGTH); s=substr(s, RSTART+RLENGTH) }
             gsub(/(path|argv\[\])=/, "", a); printf "%s\t%s\n", id, a }
           id=""; u=""; x="" }
    /^Id=/ { id=substr($0, 4) } /^User=/ { u=substr($0, 6) } /^ExecStart=/ { x=$0 }
    /^$/ { flush() } END { flush() }'
  return 0
}
_gp_cron_files() {  # "system|own\t<file>": the system files carry an account column, root's own crontab does not
  local f d
  for f in /etc/crontab /etc/cron.d/*; do [[ -f "$f" ]] && printf 'system\t%s\n' "$f"; done
  for d in /var/spool/cron/crontabs /var/spool/cron; do   # Debian, then the RHEL layout
    [[ -d "$d" ]] || continue
    # a folder that will not open hides whether root has a crontab: name the file, the read then says it
    if [[ -f "$d/root" || ! -r "$d" || ! -x "$d" ]]; then printf 'own\t%s\n' "$d/root"; return 0; fi
  done
  return 0
}
_gp_read_file() { cat -- "$1" 2>/dev/null; }
_gp_root_cron() {  # "<system|own>\t<file>:<line>\t<command>" per cron line run as root, "unread-<system|own>\t<file>\t" for a file that could not be read (the command never leaves this box's view)
  local kind f text files; files=$(_gp_cron_files) || files=""
  while IFS=$'\t' read -r kind f; do
    [[ -n "$f" ]] || continue
    text=$(_gp_read_file "$f") || { printf 'unread-%s\t%s\t\n' "$kind" "$f"; continue; }
    awk -v f="$f" -v k="$kind" '
      /^[[:space:]]*(#|$)/ || /^[[:space:]]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?[[:space:]]*=/ { next }   # a comment, a NAME=value line
      { n = ($1 ~ /^@/) ? 2 : 6                                                                        # @reboot and friends are one field
        if (k == "system") { if ($n != "root") next; n++ }
        if (NF < n) next
        c=""; for (i=n;i<=NF;i++) c=c " " $i; printf "%s\t%s:%d\t%s\n", k, f, NR, c }' <<<"$text"
  done <<<"$files"
  return 0
}
_gp_full_sudo() {  # <account> — it may already run anything as root with no password (the box's own account does)
  local l; l=$(sudo -n -l -U "$1" 2>/dev/null) || return 1
  grep -qE '^[[:space:]]*\((ALL|root)([[:space:]]*:[[:space:]]*ALL)?\) NOPASSWD: ALL$' <<<"$l"
}
_gp_etc_world_writable() { find /etc -xdev -type f -perm -0002 2>/dev/null | head -n 50; return 0; }
_gp_access_logs() {  # the live logs and the rotated ones: at midnight logrotate leaves the live file empty
  local c=/var/log/caddy n=/var/log/nginx/access.log
  ls -1 "$c"/*.log "$c"/*.json "$c"/*.{log,json}.gz "$c"/*.{log,json}[.-][0-9]* "$n" "$n"[.-][0-9]* 2>/dev/null || true   # a pattern with no match is not an error (set -e)
  return 0
}
_gp_access_journal() { command -v journalctl >/dev/null 2>&1 && journalctl -q --no-pager -o cat -u caddy --since "@$1" 2>/dev/null | grep -F '"request"' | tail -n "$GP_LOG_LINES"; return 0; }
_gp_route_urls() {  # the address of every route 5dive published, one per line (an agent may not be able to read the Caddyfile)
  lazy_need _route_list_lines _route_url
  local n rows; rows=$(_route_list_lines) || return 0
  while read -r n _; do [[ -z "$n" ]] || { _route_url "$n"; echo; }; done <<<"$rows"
}
_gp_journal_start() {  # unix time of the oldest line the system journal still holds
  local t=""
  IFS=' ' read -r t _ < <(journalctl -q --no-pager -o short-unix 2>/dev/null) || true
  printf '%s' "${t%%.*}"
}
_gp_cli_has_route_mode_fix() { grep -q 'chmod --reference="$cf"' /usr/local/bin/5dive 2>/dev/null; }

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

_GP_ITEMS=""; _GP_CHECKED=""; _GP_NOT=""
_gp_find() {  # <sev> <check> <where> <who> <why> <fix> <rebreak>
  _GP_ITEMS+=$(jq -cn --arg s "$1" --arg c "$2" --arg w "$3" --arg o "$4" --arg y "$5" --arg f "$6" --arg r "$7" \
    '{sev:$s, check:$c, where:$w, who:$o, why:$y, fix:$f, rebreak:$r}')$'\n'
}
_gp_checked() { _GP_CHECKED+="$1"$'\n'; }
_gp_not() { _GP_NOT+="$1"$'\n'; }
_gp_q() { printf "'%s'" "${1//\'/\'\\\'\'}"; }   # a path, quoted for a shell command

_gp_accounts() {  # how many login accounts besides root a world-readable file reaches
  _guard_passwd_lines | awk -F: '$3 >= 1000 && $3 != 65534 && $7 !~ /(nologin|false)$/' | grep -c .
}
_gp_group_members() {  # <group> — the accounts in it (supplementary and primary), comma separated
  local g="$1" gid
  gid=$(_guard_group_lines | awk -F: -v g="$g" '$1 == g {print $3}')
  { _guard_group_lines | awk -F: -v g="$g" '$1 == g { n=split($4, m, ","); for (i=1;i<=n;i++) if (m[i] != "") print m[i] }'
    [[ -n "$gid" ]] && _guard_passwd_lines | awk -F: -v gid="$gid" '$4 == gid {print $1}'
  } | sort -u | paste -sd, -
}

# Which accounts in a file's group really read it, besides its owner and root:
# the read is tried as each of them, so a closed parent folder counts. Takes
# "<owner>\t<group>\t<file>" lines, fills _GP_READERS[<file>] (comma separated).
# Each account is asked once, for all its files, with /etc/passwd as the last
# path: an account that does not answer that one was not probed to the end, so it
# lands in _GP_UNPROBED, never in "cannot read".
declare -gA _GP_READERS=()   # -g: the CLI sources this module inside a function
_gp_group_readers() {  # <lines>
  local own grp f a got; local -a all=(); local -A members=() asks=() asked=()
  _GP_READERS=(); _GP_UNPROBED=""
  while IFS=$'\t' read -r own grp f; do
    [[ -n "$f" ]] || continue
    [[ -n "${members[$grp]+x}" ]] || members[$grp]=$(_gp_group_members "$grp")
    IFS=, read -ra all <<<"${members[$grp]}"
    for a in "${all[@]}"; do
      [[ -n "$a" && "$a" != "$own" && "$a" != root ]] || continue
      asks[$a]+="$f"$'\n'; asked[$a:$f]=1
    done
  done <<<"$1"
  (( ${#asks[@]} )) || return 0
  mapfile -t all < <(printf '%s\n' "${!asks[@]}" | sort)
  for a in "${all[@]}"; do
    got=$(printf '%s/etc/passwd\n' "${asks[$a]}" | _gp_account_reads "$a") || got=""
    if [[ "${got##*$'\n'}" != /etc/passwd ]]; then _GP_UNPROBED+="${_GP_UNPROBED:+,}$a"; continue; fi
    while IFS= read -r f; do
      [[ -z "${asked[$a:$f]:-}" ]] || _GP_READERS[$f]+="${_GP_READERS[$f]:+,}$a"
    done <<<"$got"
  done
}

# A tool known to rewrite a path, or a job that names it: what undoes a fix.
_gp_rebreak_of() {  # <path>
  local p="$1" r="" d
  case "$p" in
    */caddy/*|*/Caddyfile)
      if _gp_cli_has_route_mode_fix; then r="5dive route add/rm keeps the mode now; a hand edit with a tool that writes a new file (sed -i, an editor's save-as) can still reset it."
      else r="5dive route add/rm rewrites this file as 0644 on this 5dive version (fixed in the next release): re-check after every route change."; fi ;;
  esac
  local hits
  hits=$(grep -lsF -- "$p" /etc/crontab /etc/cron.d/* /var/spool/cron/crontabs/* /etc/systemd/system/*.service /etc/systemd/system/*.timer 2>/dev/null | head -n 3 | paste -sd, -) || hits=""
  [[ -n "$hits" ]] && r+="${r:+ }Also named by ${hits}: that job may re-create it with its own mode."
  d=$(dirname -- "$p")
  while [[ "$d" != "/" && "$d" != "." ]]; do
    if [[ -d "$d/.git" ]]; then r+="${r:+ }It sits in a deploy checkout ($d): a deploy that re-creates it uses the umask, so set the mode in the deploy step."; break; fi
    d=$(dirname -- "$d")
  done
  printf '%s' "${r:-Re-check after the next deploy or config change.}"
}

# ---------------------------------------------------------------------------
# posture
# ---------------------------------------------------------------------------

# Line numbers of secret-shaped lines, never the lines. <file> strong|env
#   strong: a shape that is a secret wherever it appears (a bcrypt hash, a
#           private key, a provider key prefix). Code and config copies use it.
#   env:    NAME=value where NAME says key/token/secret/password and the value
#           is a literal (not a URL without a password, not a ${reference}).
GP_STRONG_RE='\$2[aby]?\$[0-9]{2}\$[./A-Za-z0-9]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY|sk-[A-Za-z0-9_-]{16,}|sk_(live|test)_[A-Za-z0-9]{10,}|gh[pousr]_[A-Za-z0-9]{30,}|AKIA[0-9A-Z]{16}|xox[abpr]-[A-Za-z0-9-]{10,}|[a-z]+://[^/:@[:space:]]+:[^/@[:space:]]+@'
_gp_secret_lines() {
  local re="$GP_STRONG_RE"
  [[ "${2:-strong}" == env ]] && re+='|^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_]*(key|token|secret|passw|pwd|cred|dsn)[A-Za-z0-9_]*[[:space:]]*=[[:space:]]*["'"'"']?[^[:space:]"'"'"'$]{8,}'
  head -c 4194304 -- "$1" 2>/dev/null | grep -nIiE -- "$re" \
    | grep -viE '^[0-9]+:[^=]*=[[:space:]]*["'"'"']?https?://[^@]*$' \
    | cut -d: -f1 | head -n 12 | paste -sd, - || true   # no secret line is an answer, not an error (set -e)
}
_gp_is_dump() {  # <file> — a database dump, not a migration or a query file
  local d; d=$(dirname -- "$1")
  if (( $(stat -c %s -- "$1" 2>/dev/null || echo 0) < 1048576 )); then   # small and in a code checkout: a migration or a seed
    while [[ "$d" != / && "$d" != . ]]; do [[ -e "$d/.git" ]] && return 1; d=$(dirname -- "$d"); done
  fi
  # capture first, then match a here-string: no writer is left for an early-exit grep to SIGPIPE
  local sample=""
  { sample=$(case "$1" in *.gz) zcat -- "$1" 2>/dev/null | head -c 4194304 ;; *) head -c 4194304 -- "$1" 2>/dev/null ;; esac) || true; } 2>/dev/null
  grep -qaE '^(INSERT INTO |COPY [^ ]+ .*FROM stdin;|-- (MySQL|PostgreSQL) (database )?dump)' <<<"$sample"
}

_gp_posture_secrets() {
  local f n=0 hit=0 own5=0 lines kind mode own grp who sev fix accounts list paths got group=""
  local -A open=()
  accounts=$(_gp_accounts)
  local -a roots=(); mapfile -t roots < <(_gp_roots)
  local -a ex=()
  for f in "${roots[@]}"; do [[ -d "$f" ]] && ex+=("$f"); done
  (( ${#ex[@]} )) || { _gp_not "secret files: none of the searched folders exist"; return 0; }
  # Who can reach a file is asked first, for all of them at once; only a file somebody
  # else reaches is then opened and searched, which starts several processes per file.
  list=$(_gp_secret_candidates "${ex[@]}")
  paths=$(cut -f4- <<<"$list")
  got=$(printf '%s\n/etc/passwd\n' "$paths" | _gp_nobody_reads) || got=""
  # the control again, as the last path: without it the answer above is cut short
  if [[ "${got##*$'\n'}" != /etc/passwd ]]; then
    _gp_not "secret files: asking what an ordinary account can read stopped part way, so file reach was not checked"; return 0
  fi
  while IFS= read -r f; do [[ -z "$f" ]] || open[$f]=1; done <<<"$got"
  while IFS=$'\t' read -r mode own grp f; do
    [[ -n "$f" && -z "${open[$f]:-}" && "$f" != */etc/5dive/* ]] || continue
    (( (8#$mode & 8#040) )) && [[ "$grp" != "$own" && "$grp" != root ]] || continue
    group+="${own}"$'\t'"${grp}"$'\t'"${f}"$'\n'
  done <<<"$list"
  _gp_group_readers "$group"
  while IFS=$'\t' read -r mode own grp f; do
    [[ -n "$f" && -f "$f" && ! -L "$f" ]] || continue
    n=$((n + 1))
    [[ -n "${open[$f]:-}" || -n "${_GP_READERS[$f]:-}" || "$f" == */etc/5dive/* ]] || continue
    lines=""; kind=""
    case "${f##*/}" in
      *.example|*.sample|*.template|*.dist|*.pub) continue ;;
      Caddyfile|*.caddy|*.caddyfile|nginx.conf|*.conf|*.bak)
        lines=$(_gp_secret_lines "$f" strong); [[ -n "$lines" ]] || continue; kind="file with secrets" ;;
      ssl-cert-snakeoil.key) continue ;;   # the distribution's throwaway self-signed key
      *.pem|*.key|*.crt)
        grep -qs -- 'PRIVATE KEY' "$f" || continue; kind="private key" ;;
      id_rsa|id_dsa|id_ecdsa|id_ed25519) kind="SSH private key" ;;
      wp-config.php) kind="WordPress config with the database password" ;;
      .htpasswd|*.htpasswd) kind="password hashes" ;;
      *.sql|*.sql.gz|*.dump|*dump*.gz) _gp_is_dump "$f" || continue; kind="database dump" ;;
      *backup*) kind="backup" ;;
      *) lines=$(_gp_secret_lines "$f" env); [[ -n "$lines" ]] || continue; kind="secrets file" ;;
    esac
    if [[ -n "${open[$f]:-}" ]]; then
      who="every account on this server (${accounts} accounts, every agent included)"; sev=high
    elif [[ "$f" == */etc/5dive/* ]]; then
      own5=$((own5 + 1)); continue   # 5dive shares its own key files with its agents' group by design
    else
      who="group ${grp}: ${_GP_READERS[$f]}"; sev=medium
    fi
    hit=$((hit + 1))
    case "$f" in
      */caddy/*|*/Caddyfile) fix="chgrp caddy $(_gp_q "$f") && chmod 640 $(_gp_q "$f") && caddy validate --config /etc/caddy/Caddyfile" ;;
      *)
        fix=""; local r; local -a froots=(); IFS=: read -ra froots <<<"$(_guard_file_roots)"
        for r in "${froots[@]}"; do
          [[ "$f" == "$r"/* ]] && fix="5dive guard fix file $(_gp_q "$f") --why=\"every account on this server can read it\"   (one Apply tap for the owner; an app that reads it as another account needs its group set first)"
        done
        [[ -n "$fix" ]] || fix="chmod o-rwx $(_gp_q "$f")   (if a service reads it as another account, first: chgrp <that service's group> $(_gp_q "$f") && chmod g+r $(_gp_q "$f"))" ;;
    esac
    [[ "$sev" == medium ]] && fix="chmod g-rwx $(_gp_q "$f")  (only if no service reads it through group ${grp})"
    _gp_find "$sev" "secret-file" "${f}${lines:+ lines $lines} (mode $mode $own:$grp)" "$who" \
      "${kind}: anyone in that list can copy it; a hash cracks offline, a key or password is used as is" \
      "$fix" "$(_gp_rebreak_of "$f")"
  done <<<"$list"
  local by5=""; (( own5 )) && by5="; ${own5} of 5dive's own key files are shared with its agents' group by design, not findings"
  _gp_checked "secret files: ${n} candidates in $(printf '%s ' "${ex[@]}")(name and mode, contents never printed), ${hit} reachable${by5}"
  [[ -z "$_GP_UNPROBED" ]] || _gp_not "secret files shared through a group: the read could not be tried as ${_GP_UNPROBED}"
}

_gp_posture_ssh() {
  local t pa kbd prl pep port setat
  t=$(_gp_sshd_T) || t=""   # it fails where /run/sshd is missing (no SSH login since the start): said below, never the end of the whole view
  if [[ -z "$t" ]]; then _gp_not "SSH: sshd -T printed nothing (sshd missing or its config does not parse)"; return 0; fi
  pa=$(awk '$1=="passwordauthentication"{print $2}' <<<"$t"); kbd=$(awk '$1=="kbdinteractiveauthentication"{print $2}' <<<"$t")
  prl=$(awk '$1=="permitrootlogin"{print $2}' <<<"$t"); pep=$(awk '$1=="permitemptypasswords"{print $2}' <<<"$t")
  port=$(awk '$1=="port"{print $2}' <<<"$t" | paste -sd, -)
  _gp_checked "SSH: effective settings from sshd -T (port ${port:-22}: passwords ${pa:-?}, keyboard-interactive ${kbd:-?}, root login ${prl:-?})"
  local fix='5dive guard fix ssh passwords --why="SSH accepts passwords, so anyone can keep guessing"   (one Apply tap for the owner; it checks first that a login key works, and undoes itself if the new settings are not valid)'
  local rb='sshd keeps the FIRST value it reads: a drop-in that sorts earlier, cloud-init on a rebuild, or an edit to sshd_config can turn it back on. Re-check: sshd -T | grep -i passwordauth'
  if [[ "$pa" == yes ]]; then
    setat=$(_gp_sshd_files | while IFS= read -r f; do grep -nisE '^[[:space:]]*PasswordAuthentication[[:space:]]+yes' -- "$f" 2>/dev/null | head -n1 | cut -d: -f1 | sed "s#^#$f:#"; done | head -n1) || setat=""
    _gp_find high "ssh-passwords" "sshd PasswordAuthentication yes${setat:+ (set at $setat)}, port ${port:-22}" \
      "anyone on the internet who reaches port ${port:-22}" \
      "every account with a password can be guessed; bots try this all day" "$fix" "$rb"
  elif [[ "$kbd" == yes ]] && grep -qiE '^usepam yes' <<<"$t"; then
    _gp_find medium "ssh-passwords" "sshd KbdInteractiveAuthentication yes with PAM, port ${port:-22}" \
      "anyone on the internet who reaches port ${port:-22}" "PAM can still ask for a password this way" "$fix" "$rb"
  fi
  [[ "$pep" == yes ]] && _gp_find high "ssh-empty-passwords" "sshd PermitEmptyPasswords yes" \
    "anyone on the internet" "an account with no password logs in with none" \
    'printf "PermitEmptyPasswords no\n" > /etc/ssh/sshd_config.d/00-00-no-empty.conf && sshd -t && systemctl reload ssh' "$rb"
  [[ "$prl" == yes ]] && _gp_find "$([[ "$pa" == yes ]] && echo high || echo medium)" "ssh-root-login" "sshd PermitRootLogin yes" \
    "anyone on the internet who reaches port ${port:-22}" "the root account itself is a login target" \
    'printf "PermitRootLogin prohibit-password\n" > /etc/ssh/sshd_config.d/00-00-root-keys-only.conf && sshd -t && systemctl reload ssh' "$rb"
  return 0
}

# Firewall verdict for one port: open (no rule) | allowed | filtered | docker
_gp_fw_verdict() {  # <port> <proto> <ufw text> <nft text> <ipt text> <proc>
  local p="$1" pr="$2" ufw="$3" nft="$4" ipt="$5" proc="$6"
  [[ "$proc" == docker-proxy ]] && { printf 'docker'; return; }
  if grep -q '^Status: active' <<<"$ufw"; then
    if awk -v p="$p" -v pr="$pr" '
         $0 ~ /ALLOW/ && $0 ~ /Anywhere/ { split($1, a, "/"); if (a[2] != "" && a[2] != pr) next
           n=split(a[1], l, ","); for (i=1;i<=n;i++) { if (l[i] == p) f=1; if (split(l[i], r, ":") == 2 && p+0 >= r[1]+0 && p+0 <= r[2]+0) f=1 } }
         END { exit !f }' <<<"$ufw"; then printf 'allowed'; return; fi
    grep -qE 'Default: (deny|reject) \(incoming\)' <<<"$ufw" && { printf 'filtered'; return; }
    printf 'open'; return
  fi
  if [[ -n "$nft" ]] && grep -q 'hook input' <<<"$nft"; then
    if grep -E "dport[[:space:]]+(\{[^}]*\b$p\b[^}]*\}|$p)\b.*(drop|reject)" <<<"$nft" >/dev/null; then printf 'filtered'; return; fi
    if grep -E "dport[[:space:]]+(\{[^}]*\b$p\b[^}]*\}|$p)\b.*accept" <<<"$nft" >/dev/null; then printf 'allowed'; return; fi
    grep -qE 'hook input.*policy drop' <<<"$nft" && { printf 'filtered'; return; }
  fi
  if [[ -n "$ipt" ]]; then
    grep -qE -- "--dport $p( |$).*-j (DROP|REJECT)" <<<"$ipt" && { printf 'filtered'; return; }
    grep -qE -- "--dport $p( |$).*-j ACCEPT" <<<"$ipt" && { printf 'allowed'; return; }
    grep -qE -- '^-P INPUT (DROP|REJECT)' <<<"$ipt" && { printf 'filtered'; return; }
  fi
  printf 'open'
}

_gp_port_risk() {  # <port> -> "high|<what it usually is>" or "medium|a service"
  case "$1" in
    3306|33060) echo "high|MySQL" ;; 5432) echo "high|PostgreSQL" ;; 6379) echo "high|Redis" ;; 27017) echo "high|MongoDB" ;;
    9200|9300) echo "high|Elasticsearch" ;; 11211) echo "high|Memcached" ;; 2375|2376) echo "high|the Docker API" ;;
    5984) echo "high|CouchDB" ;; 8086) echo "high|InfluxDB" ;; 9000|9090|9100) echo "high|an admin or metrics page" ;;
    5000|5173|8000|8080|8081|8888|3000|3001|4200) echo "medium|a dev or app server" ;;
    *) echo "medium|a service" ;;
  esac
}

_gp_posture_ports() {
  local ufw nft ipt backend proto addr port pid proc user v risk sev what sshp n=0 pub=0
  ufw=$(_gp_ufw); nft=$(_gp_nft); ipt=$(_gp_ipt)
  # a rule for one source address says nothing about everyone else
  nft=$(awk '!/ saddr /' <<<"$nft"); ipt=$(awk '!/ -s [^ ]/' <<<"$ipt")
  backend="none found"
  grep -q '^Status: active' <<<"$ufw" && backend="ufw (active)"
  [[ "$backend" == "none found" && -n "$nft" ]] && grep -q 'hook input' <<<"$nft" && backend="nftables"
  [[ "$backend" == "none found" && -n "$ipt" ]] && grep -qE -- '^-P INPUT (DROP|REJECT)|-j (DROP|REJECT)' <<<"$ipt" && backend="iptables"
  sshp=$(_guard_sshd_ports | sort -u | paste -sd'|' -)
  local seen="" closed="" ours="" unit
  while IFS=$'\t' read -r proto addr port pid; do
    [[ -n "$port" ]] || continue
    n=$((n + 1))
    case "$addr" in 127.*|::1|localhost|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|fe80*|fd*) continue ;; esac
    [[ "$port" =~ ^($sshp|80|443)$ ]] && continue
    [[ "$proto" == udp && "$port" =~ ^(68|546|5353|123)$ ]] && continue   # DHCP, mDNS, NTP clients
    [[ ",$seen," == *",$port/${proto},"* ]] && continue; seen+=",$port/$proto"
    pub=$((pub + 1))
    proc=$(_gp_proc_name "$pid"); user=$(_guard_pid_owner "$pid")
    v=$(_gp_fw_verdict "$port" "$proto" "$ufw" "$nft" "$ipt" "$proc")
    risk=$(_gp_port_risk "$port"); sev=${risk%%|*}; what=${risk#*|}
    case "$v" in
      filtered) closed+="${closed:+, }${port}/${proto} (${proc:-unknown process})"; continue ;;
    esac
    # 5dive's own service, open because it has to be (agent mail comes in on 25)
    unit=$(_guard_own_unit "$pid")
    [[ -z "$unit" ]] || { ours+="${ours:+, }${port}/${proto} (${unit})"; continue; }
    local why="${proc:-a process} answers on ${addr}:${port}/${proto}, usually ${what}"
    [[ "$v" == allowed ]] && why+="; a firewall rule lets everyone in"
    [[ "$user" == root ]] && why+="; it runs as root, so a hole in it is the whole server"
    local fix rb
    case "$v" in
      docker) fix="publish it as 127.0.0.1:${port}:<container port> in its docker run or compose file, then recreate the container"
              rb="Docker writes its own rules ahead of ufw and nftables input rules: a host firewall rule does not close a published port." ;;
      *) fix="bind ${proc:-the service} to 127.0.0.1 in its own config, or close it: 5dive guard fix port ${port}/${proto} --why=\"${proc:-a service} on port ${port} is open to the internet\" (one Apply tap for the owner)"
         rb="A restart re-reads the service's own config: if that still says 0.0.0.0 it listens again; a firewall reset or flush also drops the block." ;;
    esac
    _gp_find "$sev" "open-port" "${addr}:${port}/${proto} (${proc:-unknown process}, firewall: $([[ "$v" == open ]] && echo "no rule" || echo "$v"))" \
      "anyone on the internet" "$why" "$fix" "$rb"
  done < <(_gp_listen_addrs)
  _gp_checked "ports: ${n} listening, ${pub} on a public address besides SSH and web; firewall: ${backend}"
  [[ -z "$closed" ]] || _gp_checked "ports that listen on every address and that the firewall closes, so nobody outside reaches them: ${closed}"
  [[ -z "$ours" ]] || _gp_checked "ports 5dive's own services need open, not findings and never to be closed: ${ours}"
  _gp_not "ports from OUTSIDE: a cloud firewall or the provider's network may close what this box leaves open (only an outside scan shows that)"
}

_gp_writable_by_others() {  # <path> -> who, empty if only root can write it
  local p="$1" o m
  o=$(stat -L -c %U -- "$p" 2>/dev/null) || return 0   # -L: a symlink's own 777 means nothing, its target does
  m=$(stat -L -c %a -- "$p" 2>/dev/null)
  if _gp_as_nobody test -w "$p"; then printf 'every account'; return; fi
  # an owner that already has full sudo gains nothing by changing what root runs
  [[ "$o" != root && "$o" != "$GP_ROOT_USER" ]] && ! _gp_full_sudo "$o" && { printf 'account %s (its owner)' "$o"; return; }
  if (( (8#$m & 8#020) )); then local g; g=$(stat -L -c %G -- "$p"); [[ "$g" != root && "$g" != "$GP_ROOT_GROUP" ]] && printf 'group %s' "$g"; fi
  return 0
}

# The same for a file AND every folder above it: whoever can write a folder can
# swap what is in it. A symlink is followed too. Sets _GP_WHO (empty if only
# root can) and _GP_AT, the path that lets them in. Folders are asked once each.
declare -gA _GP_DIR_WHO=()
_gp_path_writable_by_others() {  # <file>
  local p d m real; _GP_AT="$1"
  _GP_WHO=$(_gp_writable_by_others "$1"); [[ -z "$_GP_WHO" ]] || return 0
  real=$(readlink -f -- "$1" 2>/dev/null) || real="$1"
  for p in "$1" "$real"; do
    d=$(dirname -- "$p")
    while :; do
      if [[ -z "${_GP_DIR_WHO[$d]+x}" ]]; then
        _GP_DIR_WHO[$d]=$(_gp_writable_by_others "$d"); m=$(stat -L -c %a -- "$d" 2>/dev/null) || m=0
        # sticky (/tmp): others may add files there, not replace this one; its owner still can
        (( 8#$m & 8#1000 )) && [[ "${_GP_DIR_WHO[$d]}" != account* ]] && _GP_DIR_WHO[$d]=""
      fi
      [[ -z "${_GP_DIR_WHO[$d]}" ]] || { _GP_WHO="${_GP_DIR_WHO[$d]}"; _GP_AT="$d"; return 0; }
      [[ "$d" != / && "$d" != . ]] || break
      d=$(dirname -- "$d")
    done
  done
  return 0
}

_gp_runnable() {  # <token> — an absolute path root would execute: an executable or a script, not a log or data file
  local a="${1%%[;|&]*}"
  [[ "$a" == /* && -f "$a" && "$a" != /proc/* && "$a" != /dev/* ]] || return 1
  [[ -x "$a" ]] && return 0
  case "$a" in *.sh|*.bash|*.py|*.js|*.mjs|*.cjs|*.pl|*.rb|*.php) return 0 ;; esac
  return 1
}

_gp_posture_root_runs() {
  local f who n=0 d unit argv a where cmd
  # sudoers files: writable by anyone but root = anyone becomes root
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue; n=$((n + 1))
    who=$(_gp_writable_by_others "$f")
    [[ -n "$who" ]] && _gp_find high "sudoers" "$f (mode $(stat -c %a -- "$f") $(stat -c %U:%G -- "$f"))" "$who" \
      "whoever can write a sudoers file can give itself root" "chown root:root $(_gp_q "$f") && chmod 440 $(_gp_q "$f")" \
      "A config tool or a hand copy (cp keeps the copier's owner) can put it back; re-check after any sudoers change."
  done < <(_gp_sudoers_files)
  _gp_checked "sudoers: ${n} files, owner and mode"
  # root's PATH: a writable folder lets anyone plant a command root runs
  local path; path=$(_gp_secure_path); path=${path:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}
  n=0
  local -a pdirs=(); IFS=: read -r -a pdirs <<<"$path"
  for d in "${pdirs[@]}"; do
    [[ -d "$d" ]] || continue; n=$((n + 1))
    who=$(_gp_writable_by_others "$d")
    [[ -n "$who" ]] && _gp_find high "root-path" "$d (in root's PATH, mode $(stat -c %a -- "$d") $(stat -c %U:%G -- "$d"))" "$who" \
      "a command dropped here runs as root the next time root or sudo calls it by name" "chown root:root $(_gp_q "$d") && chmod 755 $(_gp_q "$d")" \
      "An installer that unpacks into it as another user can loosen it again; re-check after installs."
  done
  _gp_checked "root's PATH: ${n} folders, owner and mode"
  # what root executes: running services and system cron jobs
  n=0
  local eq="" own; local svcs=""; svcs=$(_gp_root_services) || svcs=""   # capture first: no procsub writer to SIGPIPE
  while IFS=$'\t' read -r unit argv; do
    [[ -n "$unit" ]] || continue; n=$((n + 1))
    for a in $argv; do
      _gp_runnable "$a" || continue
      [[ "$a" == /proc/* || "$a" == /dev/* ]] && continue
      who=$(_gp_writable_by_others "$a"); [[ -z "$who" ]] && who=$(_gp_writable_by_others "$(dirname -- "$a")")
      if [[ -z "$who" ]]; then
        own=$(stat -L -c %U -- "$a" 2>/dev/null) || own=root
        [[ "$own" == root || "$own" == "$GP_ROOT_USER" || ",$eq," == *",$a (${own}),"* ]] || eq+="${eq:+,}$a (${own})"
        continue
      fi
      _gp_find high "root-runs-writable" "$a (run by $unit as root)" "$who" \
        "whoever can change it runs code as root at the next restart" "chown root:root $(_gp_q "$a") && chmod go-w $(_gp_q "$a") $(_gp_q "$(dirname -- "$a")")" \
        "A deploy that writes this file as its own user puts the owner back; move the deploy to write elsewhere."
      break
    done
  done <<<"$svcs"
  local nc=0 no=0 kind rel fix unread="" ownread=1 crons=""; crons=$(_gp_root_cron) || crons=""
  _GP_DIR_WHO=()
  while IFS=$'\t' read -r kind where cmd; do
    [[ -n "$where" ]] || continue
    case "$kind" in unread-*) unread+="${unread:+, }$where"; [[ "$kind" == unread-system ]] || ownread=0; continue ;; own) no=$((no + 1)) ;; *) nc=$((nc + 1)) ;; esac
    rel=0
    for a in $cmd; do
      a="${a#[\"\'(]}"; a="${a%%[;|&<>\"\')]*}"   # the shell's own punctuation around a path
      case "$a" in /*) ;; ./*|../*|*.sh|*.bash|*.py|*.js|*.mjs|*.cjs|*.pl|*.rb|*.php) rel=1 ;; esac
      _gp_runnable "$a" || continue
      _gp_path_writable_by_others "$a"; [[ -n "$_GP_WHO" ]] || continue
      if [[ "$_GP_AT" == "$a" ]]; then fix="chown root:root $(_gp_q "$a") && chmod go-w $(_gp_q "$a")"
      else fix="install -o root -g root -m 755 $(_gp_q "$a") /usr/local/sbin/   (then point the cron line at that copy; the folder $(_gp_q "$_GP_AT") may belong to that account, so leave its owner alone)"; fi
      _gp_find high "root-runs-writable" "$a (root cron job at $where$([[ "$_GP_AT" == "$a" ]] || printf ', through the folder %s' "$_GP_AT"))" "$_GP_WHO" \
        "whoever can change it runs code as root at the next cron run" "$fix" \
        "A deploy that writes this file as its own user puts the owner back."
      break
    done
    (( ! rel )) || _gp_not "a script that the root cron job at ${where} names without its full path: which file runs is not known from here"
  done <<<"$crons"
  _gp_checked "what root runs: ${n} running services, ${nc} system cron lines (each file they execute, and its folder)"
  (( ! ownread )) || _gp_checked "root's own crontab: ${no} lines (each file they name by its full path, and the folders above it)"
  [[ -z "$unread" ]] || _gp_not "root's scheduled jobs in ${unread}: the file could not be read"
  [[ -z "$eq" ]] || _gp_checked "run by root and owned by an account that already has full control of this server, so no new way in: ${eq//,/, }"
  # world-writable files where the system reads its own config
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    _gp_find high "world-writable-config" "$f (mode $(stat -c %a -- "$f"))" "every account" \
      "any account can change what the system reads here" "chmod o-w $(_gp_q "$f")" "Re-check after package upgrades."
  done < <(_gp_etc_world_writable)
  _gp_checked "world-writable files under /etc"
}

_guard_look_posture() {
  _GP_ITEMS=""; _GP_CHECKED=""; _GP_NOT=""
  # positive controls: the "can an ordinary account read it" probe must see
  # /etc/passwd and must not see /etc/shadow, or every reach below is unknown.
  local ctl="ok"
  if ! _gp_as_nobody test -r /etc/passwd || _gp_as_nobody test -r /etc/shadow; then
    ctl="FAILED"
    _gp_not "who can read each file: the control failed (an ordinary account reading /etc/passwd but not /etc/shadow), so file reach was not checked"
  fi
  _gp_checked "control: an ordinary account reads /etc/passwd and not /etc/shadow: ${ctl}"
  [[ "$ctl" == ok ]] && _gp_posture_secrets
  _gp_posture_ssh
  _gp_posture_ports
  _gp_posture_root_runs
  _gp_not "file contents beyond their secret shape, app code and its dependencies, database users and grants, backups kept off this server, the web traffic (5dive guard look web) and web leaks (an outside HTTP probe)"
  local items checked notc
  items=$(printf '%s' "$_GP_ITEMS" | jq -cs 'sort_by(if .sev=="high" then 0 elif .sev=="medium" then 1 else 2 end)')
  checked=$(printf '%s' "$_GP_CHECKED" | jq -Rcs 'split("\n") | map(select(length>0))')
  notc=$(printf '%s' "$_GP_NOT" | jq -Rcs 'split("\n") | map(select(length>0))')
  if (( JSON_MODE )); then
    printf '%s' "$items" | jq -c --argjson c "$checked" --argjson n "$notc" \
      '{ok:true, data:{view:"posture", items:., checked:$c, not_checked:$n}}'
  else
    jq -r '.[] | "[\(.sev)] \(.check): \(.where)\n  who: \(.who)\n  why: \(.why)\n  fix: \(.fix)\n  re-breaks: \(.rebreak)"' <<<"$items"
    jq -r '.[] | "CHECKED: \(.)"' <<<"$checked"
    jq -r '.[] | "NOT CHECKED: \(.)"' <<<"$notc"
  fi
}

# ---------------------------------------------------------------------------
# web — the access-log digest
# ---------------------------------------------------------------------------

# Paths that should never answer 2xx to a stranger. Matched (Python re) on path + query.
GP_LEAK_RE='/\.(env|git|ht[a-z]*|user\.ini|svn|hg|DS_Store|aws|ssh|npmrc|docker|vscode|idea)([/.?]|$)|wp-config\.php|\.(sql|sql\.gz|bak|old|orig|swp)([?]|$)|/[^/?]*(backup|dump|database|db)[^/?]*\.(tar\.gz|tgz|zip|7z|rar|gz)([?]|$)|/(wp-content/)?debug\.log|[?&]rest[._]route=/?wp/v2/users|/wp-json/wp/v2/users|[?&]author=[0-9]+|/phpinfo\.php|/server-status|/actuator(/|$)'

_gp_caddy_tsv() {  # <since> — Caddy JSON access lines on stdin -> "<ts>\t<ip>\t<host>\t<status>\t<uri>"
  jq -rR --argjson s "$1" 'fromjson? | select(type == "object" and has("request"))
    | select(((.ts // 0) | tonumber? // 0) >= $s)
    | [((.ts | tonumber? // 0) | floor | tostring), (.request.client_ip // .request.remote_ip // "-"),
       (.request.host // "-"), (.status | tostring), (.request.uri // "-")] | @tsv' 2>/dev/null
  return 0
}

_gp_nginx_tsv() {  # <since> — nginx combined lines on stdin -> the same five fields
  python3 -I -c '
import sys, re, datetime
since = float(sys.argv[1])
rx = re.compile(r"^(\S+) \S+ \S+ \[([^\]]+)\] \"\S+ (\S+)[^\"]*\" (\d{3}) ")
for line in sys.stdin:
    m = rx.match(line)
    if not m: continue
    try: t = datetime.datetime.strptime(m.group(2), "%d/%b/%Y:%H:%M:%S %z").timestamp()
    except Exception: continue
    if t >= since: print("%d\t%s\t-\t%s\t%s" % (t, m.group(1), m.group(4), m.group(3)))
' "$1" 2>/dev/null
  return 0
}

_gp_log_series() {  # <file> -> the live log a rotated file came from (itself for a live one)
  local f="${1%.gz}"
  if [[ "$f" =~ ^(.*\.(log|json))[.-][0-9]+$ ]]; then f="${BASH_REMATCH[1]}"          # logrotate: access.log.1, access.log-20261222
  elif [[ "$f" =~ ^(.*)-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9.-]+(-[a-z]+)?(\.(log|json))$ ]]; then f="${BASH_REMATCH[1]}${BASH_REMATCH[3]}"; fi   # Caddy's own roll
  printf '%s' "$f"
}

# Every event since <since>, as TSV, plus one "#start <ts> <log>" line per file
# read: where that file begins (0: an older rotated file exists, so the log
# reaches back past the window; "-": no request line in it).
_gp_web_events() {  # <since>
  local since="$1" f live conv jr
  # shellcheck disable=SC2016
  local cut='$1 ~ /^[0-9]+$/ { if (min == "" || $1 + 0 < min) min = $1 + 0; if ($1 + 0 >= s) print } END { printf "#start\t%s\t%s\n", (min == "" ? "-" : min), log_ }'
  while IFS= read -r f; do
    [[ -r "$f" ]] || continue
    live=$(_gp_log_series "$f")
    if [[ "$f" != "$live" ]] && (( $(stat -c %Y -- "$f" 2>/dev/null || echo 0) < since )); then
      printf '#start\t0\t%s\n' "$live"; continue   # last written before the window: nothing in it to read
    fi
    case "$f" in */nginx/*) conv=_gp_nginx_tsv ;; *) conv=_gp_caddy_tsv ;; esac
    { case "$f" in *.gz) zcat -- "$f" 2>/dev/null ;; *) cat -- "$f" ;; esac || true; } \
      | tail -n "$GP_LOG_LINES" | "$conv" 0 | awk -F'\t' -v s="$since" -v log_="$live" "$cut"
  done < <(_gp_access_logs)
  jr=$(_gp_access_journal "$since" | _gp_caddy_tsv "$since") || jr=""
  if [[ -n "$jr" ]]; then
    printf '%s\n' "$jr"
    f=$(_gp_journal_start); printf '#start\t%s\tthe system journal (Caddy)\n' "${f:--}"
  fi
  return 0
}

_gp_web_gaps() {  # <since>, the #start lines on stdin -> one line per log that begins inside the window
  local since="$1" t log
  awk -F'\t' '{ if (!($3 in m)) { m[$3] = $2; o[++n] = $3 } else if ($2 != "-" && (m[$3] == "-" || $2 + 0 < m[$3] + 0)) m[$3] = $2 }
      END { for (i = 1; i <= n; i++) printf "%s\t%s\n", m[o[i]], o[i] }' \
    | while IFS=$'\t' read -r t log; do
        if [[ "$t" == - ]]; then printf 'web traffic in %s: no request line could be read from it\n' "$log"
        elif (( t > since )); then printf 'web traffic before %s in %s: the log starts there, later than the window asked for (%s)\n' "$(_guard_when "$t")" "$log" "$(_guard_when "$since")"; fi
      done
  return 0
}

_guard_look_web() {
  local since="$1" now ev sources leaks nfiles
  now=$(_guard_now); [[ -n "$since" ]] || since=$((now - 86400))
  nfiles=$(_gp_access_logs | grep -c .) || nfiles=0
  ev=$(_gp_web_events "$since")
  local starts; starts=$(awk '/^#start/' <<<"$ev"); ev=$(awk '!/^#start/' <<<"$ev")
  local nev; nev=$(printf '%s' "$ev" | grep -c .) || nev=0
  # a query value can carry a token: keep the names, mask the values, except the ones a leak is made of
  local own; own=$(_guard_own_addrs | paste -sd' ' -)   # the box's own probes (the leak probe) are not an outside source
  sources=$(printf '%s\n' "$ev" | awk -F'\t' -v min="$GP_REFUSED_MIN" -v own=" $own " '
      NF >= 5 && index(own, " " $2 " ") == 0 { t[$2]++; if ($4 ~ /^4/) { r[$2]++; if (!($2 in f) || $1 < f[$2]) f[$2]=$1; if ($1 > l[$2]) l[$2]=$1 } }
      END { for (ip in r) if (r[ip] >= min) printf "%s\t%d\t%d\t%d\t%d\n", ip, r[ip], t[ip], f[ip], l[ip] }' \
    | sort -t$'\t' -k2,2nr | head -n 50 \
    | jq -Rcs 'split("\n") | map(select(length>0) | split("\t") | {ip:.[0], refused:(.[1]|tonumber), requests:(.[2]|tonumber), first:(.[3]|tonumber), last:(.[4]|tonumber)})')
  leaks=$(printf '%s\n' "$ev" | awk -F'\t' -v own=" $own " 'NF >= 5 && $4 ~ /^2/ && index(own, " " $2 " ") == 0' | python3 -I -c '
import sys, re, json
rx = re.compile(sys.argv[1], re.I)
keep = re.compile(r"^(rest[._]route|author)$", re.I)
out = {}
for line in sys.stdin:
    p = line.rstrip("\n").split("\t")
    if len(p) < 5: continue
    ts, ip, host, st, uri = p[0], p[1], p[2], p[3], p[4]
    if not rx.search(uri): continue
    path, _, q = uri.partition("?")
    if q:
        q = "&".join(kv if keep.match(kv.split("=", 1)[0]) else kv.split("=", 1)[0] + "=…" for kv in q.split("&"))
        path = path + "?" + q
    k = (host, path, st)
    o = out.setdefault(k, {"host": host, "path": path, "status": int(st), "count": 0, "sources": set(), "last": 0})
    o["count"] += 1; o["sources"].add(ip); o["last"] = max(o["last"], int(ts))
print(json.dumps([dict(v, sources=len(v["sources"])) for v in sorted(out.values(), key=lambda v: -v["count"])][:50]))
' "$GP_LEAK_RE" 2>/dev/null) || leaks="[]"
  [[ -n "$leaks" ]] || leaks="[]"
  # the names this server answered for: what an HTTP leak probe should cover
  local hosts
  hosts=$(printf '%s\n' "$ev" | awk -F'\t' 'NF >= 5 && $3 != "-" && $4 ~ /^[23]/ { h=tolower($3); sub(/:[0-9]+$/, "", h); if (h ~ /^[a-z0-9.-]+\.[a-z]{2,}$/) n[h]++ }
      END { for (h in n) printf "%s\t%d\n", h, n[h] }' | sort -t$'\t' -k2,2nr | head -n 30 \
    | jq -Rcs 'split("\n") | map(select(length>0) | split("\t") | {host:.[0], answered:(.[1]|tonumber)})')
  local routes; routes=$(_gp_route_urls 2>/dev/null | jq -Rcs 'split("\n") | map(select(startswith("https://")))') || routes='[]'
  local notc='[]'
  if (( nfiles == 0 && nev == 0 )); then
    notc=$(jq -cn '["web traffic: no access log on this server. Caddy writes none until a site block has a log line: add  log { output file /var/log/caddy/access.log }  to each site, then systemctl reload caddy"]')
  elif [[ -n "$starts" ]]; then
    notc=$(_gp_web_gaps "$since" <<<"$starts" | jq -Rcs 'split("\n") | map(select(length>0))')
  fi
  if (( JSON_MODE )); then
    printf '%s' "$leaks" | jq -c --argjson s "$since" --argjson src "$sources" --argjson n "$nev" --argjson nc "$notc" --argjson min "$GP_REFUSED_MIN" --argjson h "$hosts" --argjson rt "$routes" \
      '{ok:true, data:{view:"web", since:$s, requests:$n, refused_min:$min, sources:$src, leaks:., hosts:$h, routes:$rt, not_checked:$nc}}'
  else
    printf 'requests read: %s since %s\n' "$nev" "$(_guard_when "$since")"
    jq -r '.[] | "source \(.ip): \(.refused) refused of \(.requests)"' <<<"$sources"
    jq -r '.[] | "LEAK \(.status) \(.host)\(.path) x\(.count) from \(.sources) sources"' <<<"$leaks"
    jq -r '.[] | "NOT CHECKED: \(.)"' <<<"$notc"
  fi
}
