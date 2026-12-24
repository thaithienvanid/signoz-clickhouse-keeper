# Operations

Monitoring, backup, scaling, tuning and troubleshooting for both stacks.

Every command takes `STACK=ha` where relevant.

---

## Health at a glance

```bash
make ps                    # container state
make keeper-status         # Raft leader / followers / synced followers
make cluster-status        # ClickHouse cluster membership and error counts
make replication-status    # replica lag and read-only state
make smoke                 # end-to-end: send telemetry, query it back
```

`make smoke` is the one that matters. Containers can be healthy while telemetry
silently fails to land — a wrong DSN, a schema mismatch, a collector that
started before migrations finished. It sends a trace, a log and a metric, then
queries ClickHouse for the trace.

---

## What to alert on

Use SigNoz to watch SigNoz where you can, but keep at least the first two of
these on something external — a monitoring system that dies with the thing it
monitors tells you nothing.

| Signal | Query / source | Why |
|---|---|---|
| Keeper quorum | `mntr` → `zk_followers` < 1 | Below quorum ClickHouse is read-only |
| Replica read-only | `system.replicas.is_readonly > 0` | Keeper unreachable from that node |
| Replica lag | `system.replicas.absolute_delay > 60` | Falling behind; queries return stale data |
| Refused spans | `otelcol_receiver_refused_spans` rising | Collector shedding load — memory limiter or backpressure |
| Failed exports | `otelcol_exporter_send_failed_*` rising | ClickHouse rejecting writes |
| Queue near full | `otelcol_exporter_queue_size` vs `queue_capacity` | Next stop is dropped data |
| ClickHouse memory | `system.metrics` `MemoryTracking` vs limit | OOM kill risk |
| Disk headroom | `system.disks.free_space` | ClickHouse goes read-only when full |
| DDL queue depth | `system.distributed_ddl_queue` pending | Migrations stuck |

Collector metrics come from its internal telemetry endpoint (`:8888/metrics` by
default). It is not published to the host; scrape it from inside the network or
publish it deliberately.

---

## Useful queries

```sql
-- Storage by database
SELECT database,
       formatReadableSize(sum(bytes_on_disk)) AS size,
       sum(rows) AS rows
FROM system.parts WHERE active
GROUP BY database ORDER BY sum(bytes_on_disk) DESC;

-- Ingestion rate over the last hour, by signal
SELECT toStartOfMinute(timestamp) AS minute, count() AS spans
FROM signoz_traces.distributed_signoz_index_v3
WHERE timestamp > now() - INTERVAL 1 HOUR
GROUP BY minute ORDER BY minute DESC LIMIT 20;

-- Replica health (HA)
SELECT database, table, replica_name, is_readonly,
       absolute_delay, active_replicas, total_replicas,
       queue_size, inserts_in_queue, merges_in_queue
FROM system.replicas
WHERE database LIKE 'signoz%' ORDER BY absolute_delay DESC;

-- Slowest queries in the last day
SELECT query_duration_ms, read_rows,
       formatReadableSize(memory_usage) AS mem, substring(query, 1, 120) AS q
FROM system.query_log
WHERE type = 'QueryFinish' AND event_time > now() - INTERVAL 1 DAY
ORDER BY query_duration_ms DESC LIMIT 10;

-- Anything erroring
SELECT event_time, query_duration_ms, exception, substring(query, 1, 120) AS q
FROM system.query_log
WHERE type = 'ExceptionWhileProcessing' AND event_time > now() - INTERVAL 1 HOUR
ORDER BY event_time DESC LIMIT 20;

-- Stuck distributed DDL
SELECT entry, host, status, exception_code
FROM system.distributed_ddl_queue
WHERE status != 'Finished' ORDER BY entry_version DESC LIMIT 20;
```

Run them with:

```bash
docker exec -it signoz-clickhouse clickhouse-client \
  --user signoz --password "$CLICKHOUSE_PASSWORD"
```

---

## Backup and restore

```bash
make backup                                   # or STACK=ha
make restore FROM=backups/standalone-20260812T101500Z
```

### What gets backed up

| Artifact | Contains |
|---|---|
| `config.tar.gz` | Compose files, all configs, **and `.env` — so, your passwords** |
| `metastore-signoz.db` / `metastore-postgres.sql.gz` | Dashboards, alert rules, users, saved views, API keys |
| `clickhouse/*.zip` | One online `BACKUP DATABASE` per SigNoz database |
| `MANIFEST.txt` | Image tags and digests at backup time |

**Back up the metastore.** Every dashboard you have built, every alert rule,
every user lives there and not in ClickHouse. A ClickHouse-only backup restores
your data into an empty product.

The config archive holds `.env`. Encrypt it before it leaves the host:

```bash
gpg --symmetric --cipher-algo AES256 backups/standalone-*/config.tar.gz
```

### The metastore snapshot is not fully online

ClickHouse is backed up live, but the **SQLite metastore is not**. SQLite in WAL
mode splits committed state between `signoz.db` and its `-wal` sidecar, so
copying the file from under a running writer produces a torn snapshot that may
not even open. `backup.sh` therefore stops SigNoz for the few seconds it takes
to copy, then starts it again.

Ingestion is unaffected — collectors write to ClickHouse and never touch the
metastore — so the cost is a brief gap in the UI, not lost telemetry. The HA
stack has no such pause: `pg_dump` gives a consistent snapshot of a running
Postgres.

### ClickHouse backups are online

`BACKUP ... TO Disk()` runs against a live server; no downtime. It writes
through the `backups` disk in `deploy/<stack>/clickhouse/config.d/`. ClickHouse
reads that setting only at startup, so a server that has been running since
before the file had it needs one `docker restart` first. `backup.sh` checks
before it stops or writes anything, and prints the command.

For off-host backups at scale, look at
[`clickhouse-backup`](https://github.com/Altinity/clickhouse-backup), which does
incremental uploads to S3. The script here is deliberately dependency-free.

### Restore

`scripts/restore.sh` **drops and recreates** the SigNoz databases and overwrites
the metastore. It prompts before doing either. It deliberately does not restore
configuration over a running deployment — unpack `config.tar.gz` by hand if
that is what you want.

Test your restore path on a throwaway stack before you need it.

---

## Scaling

### Vertical, in order of effect

1. **RAM for ClickHouse.** Query performance is mostly page cache. Raise
   `CLICKHOUSE_MEMORY_LIMIT`.
2. **Faster disk.** NVMe over SATA SSD; SSD over anything spinning. Merges are
   I/O bound.
3. **Cores for ClickHouse.** Parallel query execution scales with them.
4. **Collector CPU.** Only once `otelcol_receiver_refused_spans` is nonzero.

### Horizontal

**More collectors** — stateless, add replicas and an upstream entry. This is
the first thing to scale; ingestion saturates before query does.

**More ClickHouse replicas** — add a node, give it its own `macros-N.xml` with
a new `replica` value, add it to `<remote_servers>`, restart the cluster to
reload config. It clones from an existing replica automatically.

**Sharding** — only when one node can no longer hold the working set. Each new
shard needs its own replicas, or you have traded availability for capacity. See
the reasoning in [ha.md](ha.md#why-one-shard-with-three-replicas).

**Keeper** — do not scale it. Three is right for almost everything; five only
for very large clusters. More members means more Raft round-trips per write.
Never run an even number: four tolerates the same single failure as three.

---

## Performance tuning

### Collector

`.env`:

```bash
MEMORY_LIMITER_MIB=1600        # ~80% of COLLECTOR_MEMORY_LIMIT
MEMORY_LIMITER_SPIKE_MIB=320
```

The compose files also pass `MEMORY_LIMITER_MIB` to the collector as
`GOMEMLIMIT`. Go does not read the container's memory limit, and
`memory_limiter` only checks once a second, so without it a burst can outgrow
the container between two checks. Under `dev` limits at 2,000 per second per
signal, the collector was OOM-killed and lost data in 2 of 3 runs without
`GOMEMLIMIT`, and in 0 of 3 with it.

`memory_limiter` must stay first in every pipeline — it can only shed load it
sees before anything else has buffered it.

For sustained high throughput, larger batches trade latency for efficiency:

```yaml
processors:
  batch:
    send_batch_size: 100000
    send_batch_max_size: 110000
    timeout: 10s
```

Raise the collector's memory limit alongside — bigger batches are held in
memory longer.

### ClickHouse

Query settings (`<profiles>`) go in a `users.d/` drop-in. ClickHouse silently
ignores them in `config.d/`, which is for server settings. Add a `volumes` line
that mounts the file as `/etc/clickhouse-server/users.d/tuning.xml`:

```xml
<clickhouse>
    <profiles><default>
        <!-- Cap a single query rather than letting it take the server down -->
        <max_memory_usage>10000000000</max_memory_usage>
        <max_bytes_before_external_group_by>5000000000</max_bytes_before_external_group_by>
    </default></profiles>
</clickhouse>
```

Before tuning anything, look at `system.query_log`. Most "ClickHouse is slow"
reports are one dashboard panel scanning a month of spans, not a configuration
problem.

### Keeper

`force_sync: true` (the shipped default) fsyncs every Raft write. It is the
setting that makes a quorum durable through a simultaneous power loss, and it
costs write latency. Turning it off is defensible on a dev box and hard to
justify in production.

If Keeper writes are genuinely your bottleneck, put its `log_storage_path` on a
dedicated fast disk before you weaken durability.

**What ClickHouse asks Keeper.** `system.aggregated_zookeeper_log`, on by
default, counts ClickHouse's requests to Keeper each second, by parent path
and operation, with their result codes and average latency in microseconds:

```sql
SELECT parent_path, operation,
       sum(count) AS requests,
       round(sum(average_latency * count) / sum(count)) AS avg_latency_us,
       sumMap(errors) AS results
FROM system.aggregated_zookeeper_log
WHERE event_time > now() - INTERVAL 1 HOUR
GROUP BY parent_path, operation
ORDER BY requests DESC LIMIT 20;
```

`results` counts every outcome, `ZOK` included. `ZNONODE` and `ZNODEEXISTS`
are routine, because replication checks for nodes that may or may not exist.
A growing `ZCONNECTIONLOSS`, `ZSESSIONEXPIRED` or `ZOPERATIONTIMEOUT` count is a
Keeper problem.

`system.zookeeper_log` is the unaggregated version: two rows for every request,
the request and its response, with the node data. The name predates Keeper; it
logs requests to whatever `<zookeeper>` points at, which here is Keeper. It is
off, in the ClickHouse image and in this repo, because of its size. A fresh
standalone stack writes about 700,000 rows (17 MiB) to it during the schema
migration alone, nearly all of them ClickHouse polling the distributed DDL
queue. To debug one problem, add this as a ClickHouse `config.d` file (in this
repo, a volume line next to `signoz.xml`'s in the compose file), recreate
ClickHouse, and take it out again afterwards:

```xml
<clickhouse>
    <zookeeper_log>
        <database>system</database>
        <table>zookeeper_log</table>
        <ttl>event_date + INTERVAL 1 DAY DELETE</ttl>
    </zookeeper_log>
</clickhouse>
```

---

## Troubleshooting

### Nothing starts

```bash
make logs SERVICE=clickhouse
```

- **Port already in use** — something else on 8080/4317/4318. Change the port
  variables in `.env`.
- **`bind source path does not exist`** — usually the security overlay without
  a generated config. Run `scripts/apply-security.sh <stack> <fragment>` first,
  or `make clean` to drop back to the base config.
- **ClickHouse exits immediately** — check for a directory where a config file
  should be: `docker exec signoz-clickhouse ls -la /etc/clickhouse-server/config.d/`.

### `schema-migrator` never finishes

Almost always the cluster name. `migrate ready` runs
`SELECT ... FROM system.clusters WHERE cluster = 'cluster'` and waits for every
host it finds. If `<remote_servers>` declares anything other than `cluster`, it
finds nothing and blocks until timeout.

```bash
make cluster-status    # must list a cluster named exactly 'cluster'
```

### Data does not appear in the UI

Work down the path:

```bash
# 1. Is the collector accepting it?
docker exec signoz-otel-collector wget -qO- http://localhost:8888/metrics \
  | grep -E 'receiver_accepted|receiver_refused'

# 2. Is it exporting successfully?
docker exec signoz-otel-collector wget -qO- http://localhost:8888/metrics \
  | grep -E 'exporter_sent|exporter_send_failed'

# 3. Is it in ClickHouse?
docker exec signoz-clickhouse clickhouse-client --user signoz --password "$CLICKHOUSE_PASSWORD" \
  --query "SELECT count() FROM signoz_traces.distributed_signoz_index_v3 WHERE timestamp > now() - INTERVAL 10 MINUTE"

# 4. Backend errors?
make logs SERVICE=signoz
```

`accepted` rising but `sent` flat means the exporter cannot write — check
credentials and the ClickHouse logs. Both flat means nothing is arriving; check
the client's endpoint and any auth you enabled.

### Nothing is ingested on a fresh install, and OTLP refuses connections

```
signoz    | ERROR failed to find or create agent ... "cannot create agent without orgId"
collector | ERROR Server returned an error response
$ curl -X POST http://localhost:4318/v1/traces ...
curl: (7) Failed to connect to localhost port 4318: Connection refused
```

**Create the organization first.** A fresh deployment ingests nothing until it
has one:

```bash
scripts/bootstrap.sh standalone      # or create the account in the UI
```

This is not a warning you can defer. The chain is:

1. A new deployment has no organization.
2. The collector connects over OpAMP; the backend refuses to register the agent
   without one.
3. So the backend never pushes the collector a config.
4. A collector started with `--manager-config` **begins in no-op mode**: it
   replaces every receiver in every pipeline with a `nop` receiver and drops the
   processors. It leaves that mode only when the server pushes a config.
5. So no OTLP listener is bound, and nothing is ingested.

The container reports **healthy** throughout — no-op mode exists precisely so
health checks pass while an agent waits for its first server config
(`opamp/server_client.go`, `initialNopConfig`). `docker compose ps` will show
the ports published and the collector `Up (healthy)` while port 4318 refuses
connections, because nothing is listening inside the container.

Once the organization exists, the collector picks up its config on the next
OpAMP poll (within ~30s) and the OTLP ports open.

If the `orgId` errors persist *after* bootstrapping, that is a real problem —
check the collector is reaching the backend it thinks it is.

### Log pipelines configured in the UI do nothing

The collector has no OpAMP session. Confirm `--manager-config` is on its command
line and that it can reach the backend:

```bash
docker inspect signoz-otel-collector --format '{{join .Config.Cmd " "}}' | grep manager-config
make logs SERVICE=otel-collector | grep -i opamp
```

### Keeper quorum lost

```bash
make STACK=ha keeper-status
```

With 2 of 3 down, start them — they rejoin and catch up on their own.

If a Keeper will not rejoin, its log is corrupt or too far behind. Stop it,
delete that node's `coordination/log` and `coordination/snapshots`, and start it
again; it re-syncs from the leader. **Only ever do this to a minority of nodes.**
Wiping a majority loses the cluster's state.

### High memory

```bash
docker exec signoz-clickhouse clickhouse-client --user signoz --password "$CLICKHOUSE_PASSWORD" --query "
SELECT metric, formatReadableSize(value) FROM system.asynchronous_metrics
WHERE metric LIKE '%Memory%' ORDER BY value DESC LIMIT 10"
```

Usually a query, not a leak. Find it in `system.query_log`, then cap it with
`max_memory_usage` in a profile override.

### Replica lagging

```bash
make STACK=ha replication-status
```

`absolute_delay` growing with a large `queue_size` means that node cannot keep
up — check its disk I/O first. If `is_readonly` is 1, it has lost its Keeper
connection; that is a Keeper problem, not a replication one.

---

## Routine maintenance

**Weekly** — `make smoke`; check disk headroom; skim `system.query_log` for new
slow queries.

**Monthly** — test a restore into a throwaway stack; review retention against
actual disk growth; check for SigNoz releases.

**Quarterly** — exercise failover ([ha.md](ha.md#testing-failover)); rotate
credentials (`scripts/gen-htpasswd.sh`, token files, ClickHouse password);
review who has UI access.
