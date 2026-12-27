#!/bin/bash
# Reading a Terraform stack's state, for the up and down scripts. Sourced, not run, after the script defines tf().
#
# On 2026-12-27 the nightly destroy skipped a running EKS cluster: "Nothing in the EKS state: nothing to destroy",
# though the state held 71 entries. The check was `tf state list 2>/dev/null | grep -q .` under pipefail, which reads
# any failure of terraform as an empty state, with the error thrown away. grep -q also stops reading at the first
# line, so a terraform still writing can die of SIGPIPE, which pipefail reports as a failure (the likely cause; Linux
# only). These read the state without a pipe, and stop the script when it can't be read.

# state_list: every entry in the state, one per line. Nothing when the stack has no state yet. Call it in an
# assignment of its own (all=$(state_list)), so that under set -e an unreadable state stops the script.
state_list() {
  local out err
  err=$(mktemp)
  if out=$(tf state list 2>"$err"); then
    rm -f "$err"
    printf '%s\n' "$out"
    return
  fi
  # A stack that was never applied has no state at all, and terraform says so with exit code 1.
  if grep -q 'No state file was found' "$err"; then
    rm -f "$err"
    return
  fi
  echo "Can't read the Terraform state, so not treating it as empty:" >&2
  cat "$err" >&2
  rm -f "$err"
  return 1
}

# in_state <address>: whether the state holds it. Reads the state again each time, since the scripts destroy parts of
# it in between. Exits the script when the state can't be read, even inside an if.
in_state() {
  local all
  all=$(state_list) || exit 1
  grep -qx -- "$1" <<<"$all"
}
