# grepq-lint.sh — find every pipe into a quiet grep. Sourced by scripts/check.sh
# and by its self-test scripts/tests/grepq-lint-test.sh; not shipped (repo-root
# dogfood).
#
# Why: every script here runs under `set -o pipefail`, and a quiet grep exits at
# its first match. A producer still writing is then killed by SIGPIPE, and
# pipefail turns that into a failed pipeline although the text matched: an
# intermittent failure (tick-plan-test.sh failed 7 runs in 30 this way, #123).
# The fix is to capture first and match the capture:
#     out=$(producer); grep -q PATTERN <<<"$out"
# Sending grep's output to /dev/null instead is no fix: GNU grep notices and
# still exits at the first match.
#
# Sourced: sets no shell options and no traps (the caller owns both). bash 3.2;
# awk is POSIX with no character classes (mawk has none).

# grepq_lint PATH… — print `file:line:text` for every line under the PATHs
# (files, or directories searched recursively) that pipes into grep, egrep or
# fgrep with a quiet flag: a short flag cluster containing `q`, `--quiet` or
# `--silent`. Returns 1 if any line was printed, 0 if none, 2 if a PATH could
# not be read.
#
# A line is matched wherever the pipe is: in code, inside an `eval` string, or
# split from the grep by a line break (a line ending in `|`). `||` is not a
# pipe. Comment-only lines are ignored, so prose may name the construct. The
# match is textual: a pattern argument that itself contains ` -q` after a pipe
# into grep is reported too; reword it.
grepq_lint() {
  for _gq_path in "$@"; do
    [ -r "$_gq_path" ] || { echo "grepq_lint: cannot read $_gq_path" >&2; return 2; }
  done
  _gq_files="$(find "$@" -type f | LC_ALL=C sort)" || return 2
  [ -n "$_gq_files" ] || return 0
  # shellcheck disable=SC2086  # one file per line; none of ours has whitespace
  (IFS='
'; awk '
    FNR == 1 { cont = 0 }
    /^[ \t]*#/ { next }
    {
      hit = 0
      if ($0 ~ /(^|[^|])[|][ \t]*(command[ \t]+)?[ef]?grep([ \t]+[^|;&]*)?[ \t]+(-[A-Za-z0-9]*q|--quiet|--silent)/) hit = 1
      else if (cont && $0 ~ /^[ \t]*(command[ \t]+)?[ef]?grep([ \t]+[^|;&]*)?[ \t]+(-[A-Za-z0-9]*q|--quiet|--silent)/) hit = 1
      if (hit) { print FILENAME ":" FNR ":" $0; bad = 1 }
      cont = ($0 ~ /(^|[^|])[|][ \t]*[\\]?[ \t]*$/)
    }
    END { exit bad ? 1 : 0 }
  ' $_gq_files)
}
