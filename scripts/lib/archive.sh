#!/bin/bash
# The database archives in the backup bucket, which outlive every cluster: what k3s-up.sh and eks-up.sh need to
# restore a new database from one (docs/k3s.md, "Keeping the data"), and which cluster's database is the primary.
# Sourced, not run. Needs the AWS CLI, logged in.
#
# An archive folder is s3://<bucket>/<path>/<serverName>: base/ for base backups, wals/ for WAL segments.
#   k3s's:  s3://storefront-k3s-backups-<account>/storefront-db/storefront-db
#   EKS's:  s3://storefront-k3s-backups-<account>/eks/storefront-db

# wal_segments <first> <last>: every segment name from one to the other, on one timeline. 16 MiB segments: 256 to
# each 4 GiB "log" number.
wal_segments() {
  local tli=${1:0:8} n
  for ((n = 16#${1:8:8} * 256 + 16#${1:16:8}; n <= 16#${2:8:8} * 256 + 16#${2:16:8}; n++)); do
    printf '%s%08X%08X\n' "$tli" $((n / 256)) $((n % 256))
  done
}

# has_base_backup <archive folder>: whether it holds a completed base backup with all its WAL archived.
#
# A backup restores only if every WAL segment from its start to its end reached the archive. On 2026-11-12 the newest
# one's last segment hadn't: it was still open on the primary when the nightly destroy came (k8s/overlays/k3s/
# backups.yaml, target). CloudNativePG restores the newest backup, so every restore failed with "WAL ends before end
# of online backup". So the backup.info of a backup missing WAL moves to unrestorable/, which hides the backup from
# the restore, and the newest complete one is used instead; the WAL replayed after it is the same. With none
# complete, it stops the script: falling back to an older archive would delete this one.
has_base_backup() {
  local dir=$1 bucket f id info seg wals found=1 hidden=0
  bucket=${dir#s3://}
  bucket=${bucket%%/*}
  wals=$(aws s3 ls "$dir/wals/" --recursive | awk '{print $4}' | sed 's#.*/##' || true)
  for f in $(aws s3 ls "$dir/base/" --recursive | awk '/backup\.info$/ {print $4}'); do
    info=$(aws s3 cp "s3://$bucket/$f" -)
    grep -q '^status=DONE' <<<"$info" || continue
    id=$(basename "$(dirname "$f")")
    for seg in $(wal_segments "$(sed -n 's/^begin_wal=//p' <<<"$info")" "$(sed -n 's/^end_wal=//p' <<<"$info")"); do
      # A segment, compressed or not. Not a .partial, nor a backup's history file (<segment>.<offset>.backup).
      grep -qxE "$seg(\.(gz|bz2|xz|lz4|zst|snappy))?" <<<"$wals" && continue
      echo "Backup $id needs WAL $seg, which never reached $dir: moving its backup.info to unrestorable/"
      aws s3 mv "s3://$bucket/$f" "$dir/unrestorable/$id.backup.info" --only-show-errors
      hidden=1
      continue 2
    done
    found=0
  done
  if [ "$found" = 1 ] && [ "$hidden" = 1 ]; then
    echo "No backup in $dir has all its WAL. Stopping rather than restore an older archive and delete this" >&2
    echo "one. Choose by hand: docs/k3s.md, \"Keeping the data\"." >&2
    exit 1
  fi
  return "$found"
}

# move_archive <from> <to>: replaces <to> with <from>, and empties <from>, because a new database only archives into
# an empty folder ("Expected empty archive"). It copies everything before deleting anything, and deletes the
# backup.info files first, so a rerun after an interruption never mistakes a half-moved archive for a complete one.
move_archive() {
  aws s3 rm "$2/" --recursive --only-show-errors
  aws s3 cp "$1/" "$2/" --recursive --only-show-errors
  aws s3 rm "$1/" --recursive --exclude '*' --include '*backup.info' --only-show-errors
  aws s3 rm "$1/" --recursive --only-show-errors
}

# Which cluster's database is the primary: "k3s" or "eks", in s3://<bucket>/primary. The clusters come and go (the
# nightly destroy takes both), and the switchover's own record of it, on the Argo CD Applications, goes with them. So
# scripts/db-switchover.sh writes it here, and the up scripts read it to decide what a new database restores from.
# Nothing recorded means k3s, as git has it.
#   recorded_primary <bucket>
# Call it in an assignment of its own (p=$(recorded_primary ...)), so that under set -e an error stops the script.
# Inside a test or an if, a failure would read as an empty answer and carry on.
recorded_primary() {
  local n v
  # Missing and unreadable are told apart: taking an error for "k3s" would start a second primary.
  n=$(aws s3api list-objects-v2 --bucket "$1" --prefix primary --query 'length(Contents || `[]`)' --output text |
    tr -d '\r') ||
    { echo "Can't read s3://$1 to find which database is the primary" >&2; return 1; }
  [ "$n" != 0 ] || { echo k3s; return; }
  v=$(aws s3 cp "s3://$1/primary" - | tr -d '\r\n ') || return 1
  case "$v" in
    k3s|eks) echo "$v" ;;
    *) echo "s3://$1/primary says \"$v\", not k3s or eks" >&2; return 1 ;;
  esac
}
#   record_primary <bucket> <k3s|eks>
record_primary() { printf '%s\n' "$2" | aws s3 cp - "s3://$1/primary" --only-show-errors; }
