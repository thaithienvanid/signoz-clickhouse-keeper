#!/usr/bin/env bash
#
# Restore a stack from a scripts/backup.sh directory.
#
#   scripts/restore.sh <stack> <backup-dir> [--yes]
#
# This OVERWRITES the metastore and the SigNoz ClickHouse databases in the
# running stack. It asks before doing so unless --yes is passed.
#
# What it does NOT do: restore configuration. config.tar.gz is in the backup
# for reference, but unpacking it over a live deployment would swap .env and
# every config file underneath running containers. Unpack it by hand if that
# is what you want.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

usage() { sed -n '3,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit "${1:-1}"; }

[ $# -ge 2 ] || usage 1
case "$1" in -h|--help) usage 0 ;; esac

STACK="$1"
BACKUP_DIR="$2"
ASSUME_YES=false
[ "${3:-}" = "--yes" ] && ASSUME_YES=true

STACK_DIR="deploy/${STACK}"
[ -d "$STACK_DIR" ]   || { echo "error: no such stack '${STACK}'" >&2; exit 1; }
[ -d "$BACKUP_DIR" ]  || { echo "error: no such backup directory '${BACKUP_DIR}'" >&2; exit 1; }

case "$STACK" in
    standalone) CH_NODES=(signoz-clickhouse); SIGNOZ_CONTAINER=signoz; BACKENDS=(signoz) ;;
    ha)         CH_NODES=(signoz-clickhouse-1 signoz-clickhouse-2 signoz-clickhouse-3); SIGNOZ_CONTAINER=signoz-1; BACKENDS=(signoz-1 signoz-2) ;;
    *) echo "error: unknown stack '${STACK}'" >&2; exit 1 ;;
esac
CH="${CH_NODES[0]}"

if [ ! -f "${STACK_DIR}/.env" ]; then
    echo "error: ${STACK_DIR}/.env not found — bring the stack up before restoring into it" >&2
    exit 1
fi
set -a
# shellcheck source=/dev/null
. "${STACK_DIR}/.env"
set +a

echo "restoring '${STACK}' from ${BACKUP_DIR}"
[ -f "${BACKUP_DIR}/MANIFEST.txt" ] && sed 's/^/  /' "${BACKUP_DIR}/MANIFEST.txt"

if [ "$ASSUME_YES" != true ]; then
    echo
    echo "This overwrites the metastore and the signoz_* ClickHouse databases."
    printf 'Type "restore" to continue: '
    read -r reply
    [ "$reply" = "restore" ] || { echo "aborted"; exit 1; }
fi

ch_query() { ch_query_on "$CH" "$1"; }
ch_query_on() {
    docker exec "$1" clickhouse-client \
        --user "${CLICKHOUSE_USER}" --password "${CLICKHOUSE_PASSWORD}" \
        --query "$2"
}

# Checked before anything is overwritten; see the same check in backup.sh.
if ls "${BACKUP_DIR}"/clickhouse/*.zip >/dev/null 2>&1; then
    for node in "${CH_NODES[@]}"; do
        probe="$(ch_query_on "$node" "BACKUP TABLE system.backup_probe TO Disk('backups', 'probe.zip')" 2>&1 || true)"
        if [[ "$probe" != *UNKNOWN_TABLE* ]]; then
            echo "error: ClickHouse in ${node} cannot use the 'backups' disk; nothing was changed." >&2
            echo "If it started before ${STACK_DIR}/clickhouse/config.d/ had that disk, run: docker restart ${node}" >&2
            echo "$probe" >&2
            exit 1
        fi
    done
fi

# Backups taken before 2026-12-24 could miss the newest SQLite changes. The
# ones made mid-migration keep the migration lock, and SigNoz never starts on
# them. Checked on a copy, because opening a database can write to it.
if [ -f "${BACKUP_DIR}/metastore-signoz.db" ]; then
    python3 - "${BACKUP_DIR}/metastore-signoz.db" <<'PY'
import os, shutil, sqlite3, sys, tempfile
with tempfile.TemporaryDirectory() as d:
    db = sqlite3.connect(shutil.copy(sys.argv[1], os.path.join(d, "check.db")))
    locked = db.execute("SELECT count(*) FROM migration_lock").fetchone()[0]
    db.close()
if locked:
    sys.exit("error: metastore-signoz.db in this backup is an incomplete copy, taken mid-migration; nothing was changed.\nUse another backup.")
PY
fi

# ── Metastore ────────────────────────────────────────────────────────────────
echo "==> metastore"
if [ "$STACK" = "standalone" ]; then
    src="${BACKUP_DIR}/metastore-signoz.db"
    if [ -f "$src" ]; then
        # SigNoz holds the SQLite file open, so stop it before swapping.
        docker compose -f "${STACK_DIR}/docker-compose.yaml" stop "$SIGNOZ_CONTAINER" >/dev/null
        # A -wal left by the old database would be replayed over the new one.
        docker run --rm --volumes-from "$SIGNOZ_CONTAINER" --entrypoint rm \
            "$(docker inspect -f '{{.Config.Image}}' "$SIGNOZ_CONTAINER")" \
            -f /var/lib/signoz/signoz.db-wal /var/lib/signoz/signoz.db-shm
        docker cp "$src" "${SIGNOZ_CONTAINER}:/var/lib/signoz/signoz.db"
        docker compose -f "${STACK_DIR}/docker-compose.yaml" start "$SIGNOZ_CONTAINER" >/dev/null
        echo "    signoz.db restored"
    else
        echo "    no metastore-signoz.db in backup, skipping"
    fi
else
    src="${BACKUP_DIR}/metastore-postgres.sql.gz"
    if [ -f "$src" ]; then
        # The dump was taken with --clean --if-exists, so it drops and
        # recreates each object as it goes.
        gunzip -c "$src" | docker exec -i -e PGPASSWORD="${POSTGRES_PASSWORD}" signoz-postgres \
            psql -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" >/dev/null
        docker compose -f "${STACK_DIR}/docker-compose.yaml" restart signoz-1 signoz-2 >/dev/null
        echo "    postgres restored, backends restarted"
    else
        echo "    no metastore-postgres.sql.gz in backup, skipping"
    fi
fi

# ── ClickHouse ───────────────────────────────────────────────────────────────
echo "==> clickhouse"
shopt -s nullglob
archives=("${BACKUP_DIR}"/clickhouse/*.zip)
if [ ${#archives[@]} -eq 0 ]; then
    echo "    no ClickHouse archives in backup, skipping"
else
    # Every database is restored ON CLUSTER. Restored tables get new UUIDs, and
    # their Keeper path contains the UUID, so a node restored on its own would
    # silently stop replicating with the others. ON CLUSTER needs the backup on
    # every node and does not accept archives, so unpack each .zip in place.
    unpack_to() { # <zip> <container> <directory>
        python3 -c '
import sys, tarfile, zipfile
with zipfile.ZipFile(sys.argv[1]) as z, tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as t:
    for m in z.infolist():
        if not m.is_dir():
            info = tarfile.TarInfo(m.filename)
            info.size, info.mode = m.file_size, 0o644
            t.addfile(info, z.open(m))
' "$1" | docker exec -i "$2" sh -c 'mkdir -p "$1" && tar -xf - -C "$1" && chmod -R a+rX "$1"' sh "$3"
    }
    for path in "${archives[@]}"; do
        name="$(basename "$path" .zip)"
        db="${name%%-*}"
        dir="/var/lib/clickhouse/backups/restore-${name}"
        echo "    ${name}.zip -> ${db}"
        for node in "${CH_NODES[@]}"; do unpack_to "$path" "$node" "$dir"; done
        # RESTORE will not write into an existing database.
        ch_query "DROP DATABASE IF EXISTS ${db} ON CLUSTER cluster SYNC" >/dev/null
        ch_query "RESTORE DATABASE ${db} ON CLUSTER cluster FROM Disk('backups', 'restore-${name}')" >/dev/null
        for node in "${CH_NODES[@]}"; do docker exec "$node" rm -rf "$dir"; done
    done
fi

# The metastore step restarted the backends. Done means they are back.
echo "==> waiting for SigNoz to be healthy"
for c in "${BACKENDS[@]}"; do
    for _ in $(seq 90); do
        health="$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null || true)"
        [ "$health" = healthy ] && break
        sleep 2
    done
    if [ "$health" != healthy ]; then
        echo "error: data restored, but ${c} is '${health}' after 3 minutes; see: docker logs ${c}" >&2
        exit 1
    fi
    echo "    ${c} healthy"
done

echo
echo "restore complete."
echo "verify with:  scripts/smoke-test.sh ${STACK}"
