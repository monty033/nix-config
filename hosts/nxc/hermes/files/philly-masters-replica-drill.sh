# Restore the Philly Masters replica from the bucket onto this machine, check it, and
# compare it with the copy the nightly backup pulled from the live host earlier.
#
# This is the recovery path for the day the application's host is gone: a machine
# that is not production, holding only a read-only key, gets the pool back from
# Backblaze. It runs daily, so a replica that has stopped advancing shows up within
# a day rather than on the day it is needed.
#
# "Behind" is measured by the newest audit event: every change a person makes to the
# pool is one transaction with one audit row, so a replica holding fewer audit rows
# than an earlier copy of the live database has lost writes. Off-season, when nothing
# changes, both agree and the check passes honestly; there is no clock threshold to
# trip on a quiet database.
#
# Writes only into its own state directory: the restored copy, kept for the weekly
# drill that starts the application on it, and status.json, which the scheduled
# check on this machine reads. Never writes to the bucket.
set -euo pipefail

# Overridable so the script can be exercised without the bucket; the unit sets none.
LITESTREAM=${LITESTREAM:-litestream}
LITESTREAM_CONFIG=${LITESTREAM_CONFIG:?LITESTREAM_CONFIG is required}
STATE=${STATE_DIRECTORY:?STATE_DIRECTORY is required}
NIGHTLY_DIR=${NIGHTLY_DIR:-/var/lib/hermes/backups/philly-masters}
# The path the replica was written under on the live host. Here it only names which
# database in the config to restore; nothing is read from or written to it.
SOURCE_DB=${SOURCE_DB:-/var/lib/philly-masters/pool.sqlite}

at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
new="$STATE/replica.sqlite.new"

status() {
  printf '%s\n' "$1" > "$STATE/status.json.new"
  mv "$STATE/status.json.new" "$STATE/status.json"
}

fail() {
  # The reason goes into JSON, so it is kept to characters that need no escaping.
  local reason
  reason=$(printf '%s' "$1" | tr -c 'A-Za-z0-9 .,:()<>=_/-' ' ')
  status "{\"ok\":false,\"at\":\"$at\",\"reason\":\"$reason\"}"
  echo "replica drill: $1" >&2
  exit 1
}

audit_max() {
  sqlite3 -readonly "$1" 'SELECT COALESCE(MAX(id), 0) FROM audit_event' 2>/dev/null
}

# Leftovers from an earlier run that stopped part-way, as well as the copy itself.
rm -f "$new" "$new-wal" "$new-shm"
if ! "$LITESTREAM" restore -config "$LITESTREAM_CONFIG" -o "$new" -integrity-check full "$SOURCE_DB"; then
  fail "restore from the bucket failed"
fi
[ -s "$new" ] || fail "the restore produced no database"

# Litestream restores a database in WAL mode. Left that way, every later reader needs to create a
# -shm file beside it, which a reader without write access to this directory cannot do, and the
# checks below would leave -wal and -shm files behind under the temporary name. As a plain
# rollback-journal file it is one file that anyone allowed to read it can open in place.
journal=$(sqlite3 "$new" 'PRAGMA journal_mode=DELETE' 2>&1) || fail "could not take the restored copy out of WAL mode"
[ "$journal" = "delete" ] || fail "the restored copy is still in $journal mode"
rm -f "$new-wal" "$new-shm"

integrity=$(sqlite3 -readonly "$new" 'PRAGMA integrity_check' 2>&1 | head -1) || true
[ "$integrity" = "ok" ] || fail "integrity check on the restored copy: $integrity"

replica_audit=$(audit_max "$new") || fail "the restored copy has no audit history table"
[ "$replica_audit" -gt 0 ] || fail "the restored copy has no audit history, so it is not the pool database"

nightly=$(find "$NIGHTLY_DIR" -maxdepth 1 -name 'pool-*.sqlite' -printf '%f\n' 2>/dev/null | sort | tail -1)
[ -n "$nightly" ] || fail "no nightly copy in $NIGHTLY_DIR to compare against"
nightly_audit=$(audit_max "$NIGHTLY_DIR/$nightly") || fail "could not read the nightly copy $nightly"

if [ "$replica_audit" -lt "$nightly_audit" ]; then
  fail "the replica is behind the live database: audit $replica_audit in the bucket, $nightly_audit in $nightly"
fi

mv "$new" "$STATE/replica.sqlite"
status "{\"ok\":true,\"at\":\"$at\",\"replicaAudit\":$replica_audit,\"nightly\":\"$nightly\",\"nightlyAudit\":$nightly_audit}"
echo "replica drill: ok, audit $replica_audit in the bucket, $nightly_audit in $nightly"
