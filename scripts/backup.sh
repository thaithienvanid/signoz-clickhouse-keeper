#!/usr/bin/env bash
#
# Back up a running stack: configuration, the SigNoz metastore, and ClickHouse.
#
#   scripts/backup.sh [stack] [--output DIR]
#
#   stack   standalone (default) | ha
#
# Produces backups/<stack>-<timestamp>/ containing:
#   config.tar.gz    compose files, XML/YAML configs, .env  (SECRETS INSIDE)
#   metastore.*      signoz.db (standalone) or a pg_dump (ha)
#   clickhouse/      one native ClickHouse BACKUP per SigNoz database
#   MANIFEST.txt     image digests and the ClickHouse backup names
#
# ClickHouse is backed up online with BACKUP ... TO Disk(), so the stack keeps
# running. That needs the `backups` disk from clickhouse/config.d/, which is
# checked first, before anything is stopped or written.
#
# The config archive contains .env and therefore your ClickHouse and Postgres
# passwords. Encrypt it before it leaves the host:
#   gpg --symmetric --cipher-algo AES256 config.tar.gz
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

STACK="standalone"
OUTPUT_ROOT="${REPO_ROOT}/backups"

while [ $# -gt 0 ]; do
    case "$1" in
        standalone|ha) STACK="$1"; shift ;;
        --output)      OUTPUT_ROOT="$2"; shift 2 ;;
        -h|--help)     sed -n '3,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "error: unexpected argument '$1'" >&2; exit 1 ;;
    esac
done

STACK_DIR="deploy/${STACK}"
[ -d "$STACK_DIR" ] || { echo "error: no such stack '${STACK}'" >&2; exit 1; }

case "$STACK" in
    standalone) CH_CONTAINERS=(signoz-clickhouse); SIGNOZ_CONTAINER=signoz ;;
    ha)         CH_CONTAINERS=(signoz-clickhouse-1); SIGNOZ_CONTAINER=signoz-1 ;;
esac

if [ ! -f "${STACK_DIR}/.env" ]; then
    echo "error: ${STACK_DIR}/.env not found — nothing is deployed from this stack yet" >&2
    exit 1
fi
set -a
# shellcheck source=/dev/null
. "${STACK_DIR}/.env"
set +a

CH="${CH_CONTAINERS[0]}"
ch_query() {
    docker exec "$CH" clickhouse-client \
        --user "${CLICKHOUSE_USER}" --password "${CLICKHOUSE_PASSWORD}" \
        --query "$1"
}

# Checked before anything is stopped or written. BACKUP needs
# backups.allowed_disk, which ships in clickhouse/config.d/ but is read only
# when ClickHouse starts, so a server started before that file had it refuses.
# The table does not exist: the error says whether the disk was accepted.
probe="$(ch_query "BACKUP TABLE system.backup_probe TO Disk('backups', 'probe.zip')" 2>&1 || true)"
case "$probe" in
    *UNKNOWN_TABLE*) ;;
    *INVALID_CONFIG_PARAMETER*)
        cat >&2 <<MSG
error: ClickHouse is running without the 'backups' disk.
It is in ${STACK_DIR}/clickhouse/config.d/, and ClickHouse reads it only at
startup. Restart ClickHouse once, wait for it to be healthy, and try again:

  docker restart ${CH}
MSG
        exit 1 ;;
    *) echo "error: cannot run a backup in ${CH}:" >&2; echo "$probe" >&2; exit 1 ;;
esac

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
DEST="${OUTPUT_ROOT}/${STACK}-${STAMP}"
mkdir -p "${DEST}/clickhouse"

echo "backing up '${STACK}' to ${DEST}"

# ── Configuration ────────────────────────────────────────────────────────────
echo "==> configuration"
tar -czf "${DEST}/config.tar.gz" -C "$REPO_ROOT" "$STACK_DIR"
echo "    config.tar.gz ($(du -h "${DEST}/config.tar.gz" | cut -f1)) — contains .env, encrypt before moving off-host"

# ── Metastore ────────────────────────────────────────────────────────────────
# Dashboards, alert rules, users and saved views live here, not in ClickHouse.
# A ClickHouse-only backup silently loses all of it.
echo "==> metastore"
if [ "$STACK" = "standalone" ]; then
    # SQLite cannot be copied safely from under a running writer: in WAL mode
    # the committed state is split between signoz.db and its -wal sidecar, so
    # copying the .db alone yields an old snapshot. Stop SigNoz first, but do
    # not rely on that alone: a stop with a request in flight can leave the
    # -wal behind. So take both files and merge them here. Ingestion is
    # unaffected — the collector writes to ClickHouse, not here — so the only
    # cost is a few seconds without the UI.
    echo "    stopping SigNoz briefly for a consistent SQLite snapshot"
    docker compose -f "${STACK_DIR}/docker-compose.yaml" stop "$SIGNOZ_CONTAINER" >/dev/null
    copied=true
    docker cp "${SIGNOZ_CONTAINER}:/var/lib/signoz/." "${DEST}/metastore.tmp" >/dev/null || copied=false
    docker compose -f "${STACK_DIR}/docker-compose.yaml" start "$SIGNOZ_CONTAINER" >/dev/null
    [ "$copied" = true ] || { echo "error: could not copy the SQLite metastore" >&2; exit 1; }
    python3 - "${DEST}/metastore.tmp/signoz.db" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
    sys.exit("error: the copied SQLite metastore is damaged")
if db.execute("SELECT count(*) FROM migration_lock").fetchone()[0]:
    sys.exit("error: SigNoz was stopped in the middle of a migration; wait until it is healthy and try again")
db.close()
PY
    mv "${DEST}/metastore.tmp/signoz.db" "${DEST}/metastore-signoz.db"
    rm -rf "${DEST}/metastore.tmp"
    echo "    metastore-signoz.db ($(du -h "${DEST}/metastore-signoz.db" | cut -f1))"
else
    docker exec -e PGPASSWORD="${POSTGRES_PASSWORD}" signoz-postgres \
        pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --clean --if-exists \
        | gzip > "${DEST}/metastore-postgres.sql.gz"
    echo "    metastore-postgres.sql.gz ($(du -h "${DEST}/metastore-postgres.sql.gz" | cut -f1))"
fi

# ── ClickHouse ───────────────────────────────────────────────────────────────
echo "==> clickhouse"

: > "${DEST}/MANIFEST.txt"
{
    echo "stack:     ${STACK}"
    echo "taken:     ${STAMP}"
    echo "host:      $(hostname)"
    echo
    echo "images:"
    docker compose -f "${STACK_DIR}/docker-compose.yaml" images --format json 2>/dev/null \
        | python3 -c 'import sys,json
for line in sys.stdin:
    line=line.strip()
    if not line: continue
    try: d=json.loads(line)
    except ValueError: continue
    rows = d if isinstance(d, list) else [d]
    for r in rows:
        print(f"  {r.get(\"Service\",\"?\"):<24} {r.get(\"Repository\",\"?\")}:{r.get(\"Tag\",\"?\")} {r.get(\"ID\",\"\")}")' 2>/dev/null || echo "  (unavailable)"
    echo
    echo "clickhouse backups:"
} >> "${DEST}/MANIFEST.txt"

for db in signoz_traces signoz_metrics signoz_logs signoz_metadata signoz_meter signoz_analytics signoz_audit; do
    # Assigned first, so that a failed query stops the backup rather than
    # passing for a database that does not exist.
    exists="$(ch_query "EXISTS DATABASE ${db}")"
    if [ "$exists" != 1 ]; then
        echo "    ${db}: absent, skipping"
        continue
    fi
    name="${db}-${STAMP}.zip"
    echo "    ${db} -> ${name}"
    ch_query "BACKUP DATABASE ${db} TO Disk('backups', '${name}')" >/dev/null
    docker cp "${CH}:/var/lib/clickhouse/backups/${name}" "${DEST}/clickhouse/${name}"
    # Reclaim the in-container copy; the host copy is the backup now.
    docker exec "$CH" rm -f "/var/lib/clickhouse/backups/${name}"
    echo "  ${name}" >> "${DEST}/MANIFEST.txt"
done

echo
echo "done: ${DEST}"
du -sh "${DEST}"
echo
echo "restore with:  scripts/restore.sh ${STACK} ${DEST}"
