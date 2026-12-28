
# -------- DIVE-11954: the reader closed the pipe (`5dive task show X | head`) --------
#
# When `head` has its lines it exits, and the next print here fails. That is not
# a bug in the CLI, but the silent-exit report (_report_silent_exit, output.sh)
# called it one. The exit code cannot tell the two apart: a killed printer leaves
# 141, a bash builtin with SIGPIPE ignored leaves 1, and bash killed by SIGPIPE
# hands its EXIT trap the status of whatever ran before. So ask the pipe itself.

# _stdout_reader_gone: 0 = stdout is a pipe and nobody reads it any more.
# On the write end of a pipe, select() says "readable" only once every reader has
# closed (POLLERR). `read -t 0` is that select() and it reads nothing. A file, a
# terminal and a pipe with a live reader all answer 1.
_stdout_reader_gone() { [[ -p /dev/stdout ]] && read -r -t 0 -u 1 2>/dev/null; }

# _five_only_reads <argv…>: 0 = this command only prints, so stopping early changes
# nothing. A positive list on purpose: a verb missing here still gets one plain
# line when its reader leaves, while a writing verb added here would go silent.
_five_only_reads() {
  local a; local -a w=()
  for a in "$@"; do
    [[ "$a" == --json ]] && continue
    w+=("$a"); (( ${#w[@]} < 2 )) || break
  done
  case "${w[0]:-} ${w[1]:-}" in
    "task ls"|"task list"|"task show"|"task view"|"task inbox"|"task gates"|"task queue"|"task gate-history") return 0 ;;
    "agent list"|"agent ls"|"agent info"|"agent stats"|"agent logs") return 0 ;;
    "account list"|"account ls"|"org tree"|"memory search"|"whoami "*|"help "*|"--help "*|"-h "*) return 0 ;;
  esac
  return 1
}

# A parent can start us with SIGPIPE ignored, and bash can never undo that for
# itself. Each print then fails with "write error: Broken pipe" on stderr instead
# of ending the run. For a command that only prints, start again with the default
# signal. Top level of the built bundle only, and before the board hop.
if [[ "${BASH_SOURCE[0]-}" == "$0" && -p /dev/stdout && -x "$0" ]] && _five_only_reads "$@" \
   && [[ "$(trap -p PIPE)" == "trap -- '' SIGPIPE" ]] \
   && env --default-signal=PIPE true 2>/dev/null; then
  exec env --default-signal=PIPE "$0" "$@"
fi
