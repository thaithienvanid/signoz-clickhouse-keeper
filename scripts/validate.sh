#!/usr/bin/env bash
#
# Static validation of everything in this repo that can be checked without a
# running Docker daemon. This is what CI runs.
#
#   scripts/validate.sh
#
# Checks:
#   - every compose file resolves (`docker compose config`)
#   - every XML config is well-formed
#   - every YAML config parses
#   - security fragments merge cleanly onto both stacks
#   - sizing profiles are complete and the default matches .env.example
#   - image tags in .env.example actually exist on Docker Hub (needs network;
#     skipped with --offline)
#   - shell scripts pass shellcheck, if it is installed
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

OFFLINE=false
[ "${1:-}" = "--offline" ] && OFFLINE=true

FAILURES=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
skip() { printf '  \033[33mskip\033[0m  %s\n' "$1"; }
head_() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# ── Compose files ────────────────────────────────────────────────────────────
head_ "docker compose"
if ! command -v docker >/dev/null 2>&1; then
    skip "docker not installed"
else
    for stack in standalone ha; do
        dir="deploy/${stack}"
        # `docker compose config` needs a .env for the required variables, and
        # .env is git-ignored, so validate against .env.example.
        tmp_env="${dir}/.env"
        created_env=false
        if [ ! -f "$tmp_env" ]; then
            cp "${dir}/.env.example" "$tmp_env"
            created_env=true
        fi

        if out=$(docker compose -f "${dir}/docker-compose.yaml" config 2>&1 >/dev/null); then
            pass "${dir}/docker-compose.yaml"
        else
            fail "${dir}/docker-compose.yaml"
            echo "$out" | sed 's/^/        /'
        fi

        # Each sizing profile swaps the files mounted into ClickHouse.
        for p in "${dir}"/sizing/*/; do
            [ -d "$p" ] || continue
            p=$(basename "$p")
            if out=$(SIZING_PROFILE="$p" docker compose -f "${dir}/docker-compose.yaml" config 2>&1 >/dev/null); then
                pass "${dir}/docker-compose.yaml with SIZING_PROFILE=${p}"
            else
                fail "${dir}/docker-compose.yaml with SIZING_PROFILE=${p}"
                echo "$out" | sed 's/^/        /'
            fi
        done

        # The security overlay references a generated file, so generate one
        # first or the overlay validates against a path that does not exist.
        ./scripts/apply-security.sh "$stack" tls basic-auth >/dev/null 2>&1
        if out=$(docker compose -f "${dir}/docker-compose.yaml" -f "${dir}/compose.security.yaml" config 2>&1 >/dev/null); then
            pass "${dir}/compose.security.yaml overlay"
        else
            fail "${dir}/compose.security.yaml overlay"
            echo "$out" | sed 's/^/        /'
        fi
        ./scripts/apply-security.sh "$stack" --reset >/dev/null 2>&1

        [ "$created_env" = true ] && rm -f "$tmp_env"
    done
fi

# ── XML ──────────────────────────────────────────────────────────────────────
head_ "XML config"
if ! command -v xmllint >/dev/null 2>&1; then
    skip "xmllint not installed (apt-get install libxml2-utils)"
else
    while IFS= read -r f; do
        if out=$(xmllint --noout "$f" 2>&1); then
            pass "$f"
        else
            fail "$f"
            echo "$out" | sed 's/^/        /'
        fi
    done < <(find deploy -name '*.xml' | sort)
fi

# ── YAML ─────────────────────────────────────────────────────────────────────
head_ "YAML config"
while IFS= read -r f; do
    if out=$(python3 -c "import sys,yaml; yaml.safe_load(open(sys.argv[1]))" "$f" 2>&1); then
        pass "$f"
    else
        fail "$f"
        echo "$out" | sed 's/^/        /'
    fi
done < <(find deploy -name '*.yaml' -not -name 'docker-compose.yaml' -not -name 'compose.*.yaml' -not -name '*.generated.yaml' | sort)

# ── Per-node macros must be unique ───────────────────────────────────────────
# The classic HA misconfiguration: one macros file mounted on every node, so
# all replicas claim the same identity and replication silently does nothing.
head_ "HA replica identity"
replicas=$(grep -h -o '<replica>[^<]*</replica>' deploy/ha/clickhouse/config.d/macros-*.xml | sort)
unique=$(printf '%s\n' "$replicas" | sort -u | wc -l)
total=$(printf '%s\n' "$replicas" | wc -l)
if [ "$unique" -eq "$total" ] && [ "$total" -eq 3 ]; then
    pass "3 ClickHouse nodes, 3 distinct <replica> macros"
else
    fail "expected 3 distinct <replica> macros, found ${unique} distinct of ${total}"
fi

# Every stack must name its cluster `cluster` — the schema migrator and the
# SigNoz backend both default to that exact name.
head_ "ClickHouse cluster name"
for f in deploy/standalone/clickhouse/config.d/signoz.xml deploy/ha/clickhouse/config.d/cluster.xml; do
    if [ "$(xmllint --xpath 'boolean(/clickhouse/remote_servers/cluster)' "$f" 2>/dev/null)" = true ]; then
        pass "$f declares <remote_servers><cluster>"
    else
        fail "$f must declare a cluster literally named 'cluster'"
    fi
done

# The collector pipelines SigNoz depends on. v0.143.0+ pushes LLM-observability
# config over OpAMP into signozspanmapper and signozllmpricing but never edits
# service.pipelines, so the base config must already run them. The logs
# normalizer goes right after memory_limiter because SigNoz inserts the
# UI-built log pipelines just before it.
head_ "collector pipelines"
for stack in standalone ha; do
    f="deploy/${stack}/collector/config.yaml"
    if out=$(python3 - "$f" <<'PY' 2>&1
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
pipes = d["service"]["pipelines"]
want = {
    "traces":  ["signozspanmapper", "signozllmpricing"],
    "metrics": [],
    "logs":    ["signozlogsnormalizer"],
}
for pipe, required in want.items():
    procs = pipes[pipe]["processors"]
    for name in required + ["filter/drop_stale"]:
        if name not in d["processors"]:
            sys.exit(f"processors.{name} is not defined")
        if name not in procs:
            sys.exit(f"{name} is missing from the {pipe} pipeline")
    # memory_limiter can only shed load it sees before anything has buffered it.
    if procs[0] != "memory_limiter" or procs[-1] != "batch":
        sys.exit(f"{pipe} processors must start with memory_limiter and end with batch: {procs}")
    if procs[-2] != "filter/drop_stale":
        sys.exit(f"filter/drop_stale must run just before batch in {pipe}: {procs}")
traces = pipes["traces"]["processors"]
# The pricer reads the gen_ai.* attributes the mapper writes.
if traces.index("signozspanmapper") > traces.index("signozllmpricing"):
    sys.exit(f"signozspanmapper must run before signozllmpricing: {traces}")
if pipes["logs"]["processors"][1] != "signozlogsnormalizer":
    sys.exit(f"signozlogsnormalizer must come right after memory_limiter: {pipes['logs']['processors']}")
PY
    ); then
        pass "$f"
    else
        fail "$f"
        echo "$out" | sed 's/^/        /'
    fi
done

# ── Sizing profiles ──────────────────────────────────────────────────────────
# scripts/apply-sizing.sh copies limits.env into .env and compose mounts the
# two XML files, so every profile needs all three, and its keys must be ones
# .env.example (and so the compose file) actually uses.
head_ "sizing profiles"
if out=$(python3 - <<'PY' 2>&1
import os, re, sys, yaml
base = "deploy/standalone"
def env(path):
    return dict(re.findall(r"^([A-Z_]+)=(\S*)$", open(path).read(), re.M))
example = env(f"{base}/.env.example")
problems = []
profiles = sorted(os.listdir(f"{base}/sizing"))
for p in profiles:
    d = f"{base}/sizing/{p}"
    for f in ("clickhouse.xml", "clickhouse-users.xml", "limits.env"):
        if not os.path.isfile(f"{d}/{f}"):
            problems.append(f"{d}/{f} is missing")
    if not os.path.isfile(f"{d}/limits.env"):
        continue
    limits = env(f"{d}/limits.env")
    if limits.get("SIZING_PROFILE") != p:
        problems.append(f"{d}/limits.env must set SIZING_PROFILE={p}")
    for k in limits:
        if k not in example:
            problems.append(f"{d}/limits.env sets {k}, which .env.example does not have")
    # Docker refuses a container whose CPU limit exceeds the host's cores; the
    # dev profile promises to start on a single core.
    if p == "dev":
        for k, v in limits.items():
            if k.endswith("_CPU_LIMIT") and float(v) > 1:
                problems.append(f"{d}/limits.env: {k}={v}, but dev must start on one core")
if "default" not in profiles:
    problems.append(f"{base}/sizing/default is missing")
else:
    for k, v in env(f"{base}/sizing/default/limits.env").items():
        if example.get(k) != v:
            problems.append(f"sizing/default/limits.env {k}={v} but .env.example has {example.get(k)}")
# The profile must merge after signoz.xml (whose log-table TTLs it removes)
# and after the users.d file the image's entrypoint writes.
mounts = yaml.safe_load(open(f"{base}/docker-compose.yaml"))["services"]["clickhouse"]["volumes"]
for subdir, other in (("config.d", "signoz.xml"), ("users.d", "default-user.xml")):
    # src:target:ro, where src itself contains ${SIZING_PROFILE:-default}
    targets = [m.rsplit(":", 2)[1] for m in mounts if "/sizing/" in m and f"/{subdir}/" in m]
    if len(targets) != 1 or os.path.basename(targets[0]) <= other:
        problems.append(f"the sizing mount into {subdir} must sort after {other}: {targets}")
sys.exit("\n".join(problems) if problems else 0)
PY
); then
    pass "deploy/standalone/sizing: every profile complete, default matches .env.example"
else
    fail "deploy/standalone/sizing"
    echo "$out" | sed 's/^/        /'
fi

# ── Foundry migration casting ────────────────────────────────────────────────
# docs/foundry.md restores a standalone backup into the stack this casting
# generates. That only works when both run identical versions, so the pins
# must track deploy/standalone/.env.example.
head_ "Foundry casting"
if out=$(python3 - <<'PY' 2>&1
import re, sys, yaml
env = dict(re.findall(r"^([A-Z_]+_VERSION)=(\S+)$",
                      open("deploy/standalone/.env.example").read(), re.M))
spec = yaml.safe_load(open("deploy/foundry/casting.yaml"))["spec"]
want = {
    "signoz":          "signoz/signoz:" + env["SIGNOZ_VERSION"],
    "ingester":        "signoz/signoz-otel-collector:" + env["SIGNOZ_OTEL_COLLECTOR_VERSION"],
    "telemetrystore":  "clickhouse/clickhouse-server:" + env["CLICKHOUSE_VERSION"],
    "telemetrykeeper": "clickhouse/clickhouse-keeper:" + env["CLICKHOUSE_KEEPER_VERSION"],
}
bad = [f"{k}: {spec[k]['spec'].get('image')} != {v}" for k, v in want.items()
       if spec[k]["spec"].get("image") != v]
sys.exit("\n".join(bad) if bad else 0)
PY
); then
    pass "deploy/foundry/casting.yaml pins match deploy/standalone/.env.example"
else
    fail "deploy/foundry/casting.yaml pins drifted from deploy/standalone/.env.example"
    echo "$out" | sed 's/^/        /'
fi

if ! command -v foundryctl >/dev/null 2>&1; then
    skip "foundryctl not installed — casting not forged"
elif ! command -v docker >/dev/null 2>&1; then
    skip "docker not installed — forged casting not checked"
else
    pours=$(mktemp -d)
    if out=$(foundryctl forge --no-ledger --no-updater --format text \
                -f deploy/foundry/casting.yaml -p "$pours" 2>&1) \
       && out=$(docker compose -f "$pours/deployment/compose.yaml" config -q 2>&1); then
        pass "deploy/foundry/casting.yaml forges to a valid compose file"
    else
        fail "deploy/foundry/casting.yaml does not forge cleanly"
        echo "$out" | sed 's/^/        /'
    fi
    rm -rf "$pours" deploy/foundry/casting.yaml.lock
fi

# ── Security fragments ───────────────────────────────────────────────────────
head_ "security fragments"
for stack in standalone ha; do
    for frag in basic-auth bearer-auth tls mtls persistent-queue; do
        if out=$(./scripts/apply-security.sh "$stack" "$frag" 2>&1); then
            # The health-check extension must survive every merge, or the
            # container health check breaks the moment security is enabled.
            if python3 -c "
import sys, yaml
d = yaml.safe_load(open('deploy/${stack}/collector/config.generated.yaml'))
sys.exit(0 if 'signoz_health_check' in d['service']['extensions'] else 1)
"; then
                pass "${stack} + ${frag}"
            else
                fail "${stack} + ${frag}: dropped signoz_health_check from service.extensions"
            fi
        else
            fail "${stack} + ${frag}"
            echo "$out" | sed 's/^/        /'
        fi
    done
    ./scripts/apply-security.sh "$stack" --reset >/dev/null 2>&1
done

# ── Image tags ───────────────────────────────────────────────────────────────
head_ "image tags on Docker Hub"
if [ "$OFFLINE" = true ]; then
    skip "--offline"
else
    check_tag() {
        code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 \
            "https://hub.docker.com/v2/repositories/$1/tags/$2" 2>/dev/null)
        [ "$code" = "200" ]
    }
    while IFS= read -r line; do
        case "$line" in
            CLICKHOUSE_VERSION=*)             repo=clickhouse/clickhouse-server ;;
            CLICKHOUSE_KEEPER_VERSION=*)      repo=clickhouse/clickhouse-keeper ;;
            SIGNOZ_VERSION=*)                 repo=signoz/signoz ;;
            SIGNOZ_OTEL_COLLECTOR_VERSION=*)  repo=signoz/signoz-otel-collector ;;
            POSTGRES_VERSION=*)               repo=library/postgres ;;
            NGINX_VERSION=*)                  repo=library/nginx ;;
            *) continue ;;
        esac
        tag="${line#*=}"
        if check_tag "$repo" "$tag"; then
            pass "${repo}:${tag}"
        else
            fail "${repo}:${tag} not found on Docker Hub"
        fi
    done < <(cat deploy/standalone/.env.example deploy/ha/.env.example | grep -E '^[A-Z_]+_VERSION=' | sort -u)
fi

# ── Shell ────────────────────────────────────────────────────────────────────
head_ "shell scripts"
if ! command -v shellcheck >/dev/null 2>&1; then
    skip "shellcheck not installed"
else
    for f in scripts/*.sh; do
        if out=$(shellcheck -S warning "$f" 2>&1); then
            pass "$f"
        else
            fail "$f"
            echo "$out" | sed 's/^/        /'
        fi
    done
fi

# ── Result ───────────────────────────────────────────────────────────────────
echo
if [ "$FAILURES" -eq 0 ]; then
    printf '\033[32mall checks passed\033[0m\n'
    exit 0
fi
printf '\033[31m%d check(s) failed\033[0m\n' "$FAILURES"
exit 1
