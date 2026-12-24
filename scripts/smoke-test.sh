#!/usr/bin/env bash
#
# End-to-end check against a running stack: send a trace, a metric and a log,
# then confirm they landed in ClickHouse. Also sends an LLM span and confirms
# SigNoz's span mapper and LLM pricer processed it.
#
#   scripts/smoke-test.sh [stack]
#
#   stack   standalone (default) | ha
#
# Environment
#   OTLP_ENDPOINT     default http://localhost:4318
#   SIGNOZ_ENDPOINT   default http://localhost:8080
#   OTLP_AUTH_HEADER  e.g. "Authorization: Bearer abc123" when auth is enabled
#   CURL_OPTS         e.g. "--cacert deploy/standalone/certs/ca.crt" for TLS
#
# Exits non-zero on the first failed check, so it is usable as a deploy gate.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

STACK="${1:-standalone}"
OTLP_ENDPOINT="${OTLP_ENDPOINT:-http://localhost:4318}"
SIGNOZ_ENDPOINT="${SIGNOZ_ENDPOINT:-http://localhost:8080}"
OTLP_AUTH_HEADER="${OTLP_AUTH_HEADER:-}"
read -r -a CURL_EXTRA <<< "${CURL_OPTS:-}"

case "$STACK" in
    standalone) COMPOSE="deploy/standalone/docker-compose.yaml"; CH_CONTAINER="signoz-clickhouse";   COLLECTORS="otel-collector" ;;
    ha)         COMPOSE="deploy/ha/docker-compose.yaml";         CH_CONTAINER="signoz-clickhouse-1"; COLLECTORS="otel-collector-1 otel-collector-2" ;;
    *) echo "error: unknown stack '${STACK}' (expected standalone or ha)" >&2; exit 1 ;;
esac

# ClickHouse credentials come from the stack's .env unless already exported, so
# this works without the caller having to source anything first.
if [ -f "deploy/${STACK}/.env" ]; then
    set -a
    # shellcheck source=/dev/null
    . "deploy/${STACK}/.env"
    set +a
fi

FAILURES=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
head_() { printf '\n\033[1m%s\033[0m\n' "$1"; }

RUN_ID="smoke-$(date +%s)"
NOW_NS="$(date +%s)000000000"

post_otlp() {
    local path="$1" body="$2"
    local args=(-sS -o /dev/null -w '%{http_code}' --max-time 15
                -X POST "${OTLP_ENDPOINT}${path}"
                -H 'Content-Type: application/json'
                --data-binary "$body")
    [ -n "$OTLP_AUTH_HEADER" ] && args+=(-H "$OTLP_AUTH_HEADER")
    [ ${#CURL_EXTRA[@]} -gt 0 ] && args+=("${CURL_EXTRA[@]}")
    curl "${args[@]}"
}

# Runs a query and keeps the server's error message rather than discarding it.
# Swallowing stderr here turns "column does not exist" into an empty result,
# which is indistinguishable from "no rows yet" — a poll loop then spins to its
# timeout and reports the wrong cause.
#
# The message goes to a file, read back with ch_err. A variable would not
# survive: callers run this inside $( ), a subshell, so anything it assigns
# is gone by the time they look.
CH_ERR_FILE="$(mktemp)"
trap 'rm -f "$CH_ERR_FILE"' EXIT
ch_query() {
    docker exec "$CH_CONTAINER" clickhouse-client \
        --user "${CLICKHOUSE_USER:-signoz}" \
        --password "${CLICKHOUSE_PASSWORD:-}" \
        "${@:2}" --query "$1" 2>"$CH_ERR_FILE"
}
ch_err() { tr '\n' ' ' < "$CH_ERR_FILE" | cut -c1-400; }

# ── Containers ───────────────────────────────────────────────────────────────
head_ "containers"
unhealthy=$(docker compose -f "$COMPOSE" ps --format '{{.Name}} {{.State}} {{.Health}}' 2>/dev/null \
            | awk '$2=="running" && $3!="" && $3!="healthy" {print $1" ("$3")"}')
if [ -z "$unhealthy" ]; then
    pass "all running containers report healthy"
else
    fail "not healthy: ${unhealthy//$'\n'/, }"
fi

# ── SigNoz API ───────────────────────────────────────────────────────────────
head_ "SigNoz API"
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "${SIGNOZ_ENDPOINT}/api/v1/health" 2>/dev/null)
if [ "$code" = "200" ]; then pass "GET /api/v1/health -> 200"; else fail "GET /api/v1/health -> ${code:-no response}"; fi

# ── Ingest ───────────────────────────────────────────────────────────────────
head_ "ingestion"

# A collector started with --manager-config begins in no-op mode: every
# receiver is swapped for a nop receiver until the OpAMP server pushes it a
# config, which it only does once an organization exists. It then picks that up
# on its next poll, up to 30s later.
#
# Probe with a real OTLP request, not a TCP connect. Docker publishes the port
# the moment the container starts and docker-proxy accepts connections on it
# whether or not anything is listening inside, so a successful TCP handshake
# proves nothing at all here.
echo "  waiting for the OTLP receiver to accept requests..."
otlp_ready=false
for _ in $(seq 1 24); do
    if [ "$(post_otlp /v1/traces '{"resourceSpans":[]}')" = "200" ]; then
        otlp_ready=true
        break
    fi
    sleep 5
done

if [ "$otlp_ready" != true ]; then
    fail "OTLP receiver never accepted a request (120s)"
    echo "        The collector is almost certainly still in no-op mode, which it"
    echo "        stays in until SigNoz has an organization:"
    echo "            scripts/bootstrap.sh ${STACK}"
    echo "        Note the container reports healthy in this state by design."
    echo
    printf '\033[31m%d check(s) failed\033[0m\n' "$FAILURES"
    exit 1
fi
pass "OTLP receiver is accepting requests"

# Re-stamp now that the wait is over, so the span carries a current timestamp
# rather than one from up to two minutes ago.
NOW_NS="$(date +%s)000000000"

trace_body=$(cat <<JSON
{"resourceSpans":[{"resource":{"attributes":[
  {"key":"service.name","value":{"stringValue":"${RUN_ID}"}}]},
  "scopeSpans":[{"spans":[{
    "traceId":"$(openssl rand -hex 16)","spanId":"$(openssl rand -hex 8)",
    "name":"smoke-span","kind":1,
    "startTimeUnixNano":"${NOW_NS}","endTimeUnixNano":"${NOW_NS}"}]}]}]}
JSON
)
code=$(post_otlp /v1/traces "$trace_body")
if [ "$code" = "200" ]; then pass "POST /v1/traces -> 200"; else fail "POST /v1/traces -> ${code:-no response}"; fi

log_body=$(cat <<JSON
{"resourceLogs":[{"resource":{"attributes":[
  {"key":"service.name","value":{"stringValue":"${RUN_ID}"}}]},
  "scopeLogs":[{"logRecords":[{
    "timeUnixNano":"${NOW_NS}","severityText":"INFO",
    "body":{"stringValue":"smoke test ${RUN_ID}"}}]}]}]}
JSON
)
code=$(post_otlp /v1/logs "$log_body")
if [ "$code" = "200" ]; then pass "POST /v1/logs -> 200"; else fail "POST /v1/logs -> ${code:-no response}"; fi

metric_body=$(cat <<JSON
{"resourceMetrics":[{"resource":{"attributes":[
  {"key":"service.name","value":{"stringValue":"${RUN_ID}"}}]},
  "scopeMetrics":[{"metrics":[{
    "name":"smoke_counter","unit":"1",
    "sum":{"aggregationTemporality":1,"isMonotonic":true,"dataPoints":[
      {"asInt":"1","timeUnixNano":"${NOW_NS}","startTimeUnixNano":"${NOW_NS}"}]}}]}]}]}
JSON
)
code=$(post_otlp /v1/metrics "$metric_body")
if [ "$code" = "200" ]; then pass "POST /v1/metrics -> 200"; else fail "POST /v1/metrics -> ${code:-no response}"; fi

# ── Storage ──────────────────────────────────────────────────────────────────
# Exporters batch on a timer, so give them a moment before looking.
head_ "storage"
echo "  waiting up to 60s for the batch to flush..."

# Match on the resource map rather than on the materialized
# resource_string_service$$name column or its serviceName alias: the map is
# unambiguously present on the distributed table, and it keeps '$$' — which
# bash would expand to the PID — out of the query entirely. The service name
# is bound as a query parameter, not interpolated.
TRACE_QUERY="SELECT count() FROM signoz_traces.distributed_signoz_index_v3
             WHERE resources_string['service.name'] = {svc:String}"

found_traces=false
for _ in $(seq 1 12); do
    sleep 5
    if n=$(ch_query "$TRACE_QUERY" --param_svc="$RUN_ID"); then
        if [ -n "${n:-}" ] && [ "$n" -gt 0 ] 2>/dev/null; then found_traces=true; break; fi
    fi
done

if [ "$found_traces" = true ]; then
    pass "trace for service '${RUN_ID}' is queryable in ClickHouse"
else
    fail "no trace for service '${RUN_ID}' after 60s"
    # Say why. A query error and an empty table look identical otherwise.
    err="$(ch_err)"
    if [ -n "$err" ]; then
        echo "        clickhouse error: ${err}"
    fi
    total=$(ch_query "SELECT count() FROM signoz_traces.distributed_signoz_index_v3") || true
    echo "        rows in distributed_signoz_index_v3: ${total:-<query failed>}"
    err="$(ch_err)"; [ -n "$err" ] && echo "        (${err})"
    echo "        collector logs: docker compose -f ${COMPOSE} logs ${COLLECTORS}"
fi

# ── GenAI ────────────────────────────────────────────────────────────────────
# SigNoz's LLM views read gen_ai.* span attributes. Most LLM instrumentations
# emit their own keys instead, and SigNoz bridges that with span-mapper groups:
# it seeds them when the organization is created and pushes them over OpAMP to
# signozspanmapper. This sends an LLM span in OpenInference's keys and checks
# each field the LLM views and the pricer read is stored under its gen_ai.*
# name: model, provider, input and output tokens, cache-read and cache-write
# tokens, and reasoning tokens. That happens only if the groups reached the
# collector and the mapper is in the traces pipeline.
#
# The span also carries a fake signoz.gen_ai cost. signozllmpricing always
# strips that prefix, rules or not, so its absence proves the pricer runs too.
#
# The span is re-sent every round: the OpAMP push that carries the groups can
# trail the one that ended no-op mode, and a span processed before it arrived
# is stored unmapped for good.
head_ "GenAI"
GENAI_SVC="${RUN_ID}-genai"

genai_span() {
    local now
    now="$(date +%s)000000000"
    cat <<JSON
{"resourceSpans":[{"resource":{"attributes":[
  {"key":"service.name","value":{"stringValue":"${GENAI_SVC}"}}]},
  "scopeSpans":[{"spans":[{
    "traceId":"$(openssl rand -hex 16)","spanId":"$(openssl rand -hex 8)",
    "name":"ChatCompletion","kind":3,
    "startTimeUnixNano":"${now}","endTimeUnixNano":"${now}",
    "attributes":[
      {"key":"openinference.span.kind","value":{"stringValue":"LLM"}},
      {"key":"llm.provider","value":{"stringValue":"openai"}},
      {"key":"llm.model_name","value":{"stringValue":"smoke-model"}},
      {"key":"llm.token_count.prompt","value":{"intValue":"12"}},
      {"key":"llm.token_count.completion","value":{"intValue":"34"}},
      {"key":"llm.token_count.prompt_details.cache_read","value":{"intValue":"5"}},
      {"key":"llm.token_count.prompt_details.cache_write","value":{"intValue":"3"}},
      {"key":"llm.token_count.completion_details.reasoning","value":{"intValue":"7"}},
      {"key":"signoz.gen_ai.usage.tokens.cost","value":{"doubleValue":999}}]}]}]}]}
JSON
}

GENAI_MAPPED="SELECT count() FROM signoz_traces.distributed_signoz_index_v3
              WHERE resources_string['service.name'] = {svc:String}
                AND attributes_string['gen_ai.request.model'] = 'smoke-model'"

# Each field of the newest mapped span, '<absent>' when the key is missing
# (a bare map lookup would return 0 or '' and hide that). Joined with '|'
# rather than left as TSV: tab is whitespace to read, so an empty field
# between two tabs would vanish and shift every later value.
GENAI_FIELDS="SELECT arrayStringConcat([
    if(mapContains(attributes_string, 'gen_ai.provider.name'),
       attributes_string['gen_ai.provider.name'], '<absent>'),
    if(mapContains(attributes_number, 'gen_ai.usage.input_tokens'),
       toString(attributes_number['gen_ai.usage.input_tokens']), '<absent>'),
    if(mapContains(attributes_number, 'gen_ai.usage.output_tokens'),
       toString(attributes_number['gen_ai.usage.output_tokens']), '<absent>'),
    if(mapContains(attributes_number, 'gen_ai.usage.cache_read.input_tokens'),
       toString(attributes_number['gen_ai.usage.cache_read.input_tokens']), '<absent>'),
    if(mapContains(attributes_number, 'gen_ai.usage.cache_creation.input_tokens'),
       toString(attributes_number['gen_ai.usage.cache_creation.input_tokens']), '<absent>'),
    if(mapContains(attributes_number, 'gen_ai.usage.reasoning.output_tokens'),
       toString(attributes_number['gen_ai.usage.reasoning.output_tokens']), '<absent>'),
    if(mapContains(attributes_number, 'signoz.gen_ai.usage.tokens.cost'), 'present', 'stripped')
  ], '|')
  FROM signoz_traces.distributed_signoz_index_v3
  WHERE resources_string['service.name'] = {svc:String}
    AND attributes_string['gen_ai.request.model'] = 'smoke-model'
  ORDER BY timestamp DESC LIMIT 1"

expect() {
    local label="$1" got="$2" want="$3"
    if [ "$got" = "$want" ]; then
        pass "${label} = ${want}"
    else
        fail "${label}: expected ${want}, got '${got}'"
    fi
}

echo "  sending an OpenInference LLM span every 5s, for up to 90s..."
mapped=0 post_code=""
for _ in $(seq 1 18); do
    post_code=$(post_otlp /v1/traces "$(genai_span)")
    sleep 5
    if n=$(ch_query "$GENAI_MAPPED" --param_svc="$GENAI_SVC"); then
        mapped="${n:-0}"
        [ "$mapped" -gt 0 ] 2>/dev/null && break
    fi
done

if [ "${mapped:-0}" -gt 0 ] 2>/dev/null; then
    pass "llm.model_name mapped to gen_ai.request.model"
    IFS='|' read -r provider t_in t_out t_cache_read t_cache_write t_reasoning cost \
        <<< "$(ch_query "$GENAI_FIELDS" --param_svc="$GENAI_SVC")"
    err="$(ch_err)"; [ -n "$err" ] && echo "        clickhouse error: ${err}"
    expect "gen_ai.provider.name"                    "$provider"      "openai"
    expect "gen_ai.usage.input_tokens"               "$t_in"          "12"
    expect "gen_ai.usage.output_tokens"              "$t_out"         "34"
    expect "gen_ai.usage.cache_read.input_tokens"    "$t_cache_read"  "5"
    expect "gen_ai.usage.cache_creation.input_tokens" "$t_cache_write" "3"
    expect "gen_ai.usage.reasoning.output_tokens"    "$t_reasoning"   "7"
    if [ "$cost" = "stripped" ]; then
        pass "client-sent signoz.gen_ai cost stripped (signozllmpricing is running)"
    else
        fail "client-sent signoz.gen_ai cost was ${cost:-unreadable} — signozllmpricing is not in the traces pipeline"
    fi
else
    fail "no LLM span stored with gen_ai.request.model after 90s"
    err="$(ch_err)"; [ -n "$err" ] && echo "        clickhouse error: ${err}"
    raw=$(ch_query "SELECT count() FROM signoz_traces.distributed_signoz_index_v3
                    WHERE resources_string['service.name'] = {svc:String}" --param_svc="$GENAI_SVC") || true
    if [ "${raw:-0}" -gt 0 ] 2>/dev/null; then
        echo "        ${raw} LLM span(s) stored, none with gen_ai.request.model."
        # Show what was actually stored and what the collector actually runs,
        # so the cause is in this output rather than guessed at.
        echo "        newest LLM span, LLM-related attributes as stored:"
        ch_query "SELECT arrayStringConcat(arrayMap(k -> concat(k, '=', attributes_string[k]),
                      arrayFilter(k -> k LIKE 'gen_ai.%' OR k LIKE 'llm.%' OR k LIKE 'signoz.%', mapKeys(attributes_string))), ', '),
                         arrayStringConcat(arrayMap(k -> concat(k, '=', toString(attributes_number[k])),
                      arrayFilter(k -> k LIKE 'gen_ai.%' OR k LIKE 'llm.%' OR k LIKE 'signoz.%', mapKeys(attributes_number))), ', ')
                  FROM signoz_traces.distributed_signoz_index_v3
                  WHERE resources_string['service.name'] = {svc:String}
                  ORDER BY timestamp DESC LIMIT 1" --param_svc="$GENAI_SVC" \
            | tr '\t' '\n' | sed 's/^/          /'
        err="$(ch_err)"; [ -n "$err" ] && echo "          (${err})"
        collector="${COLLECTORS%% *}"
        echo "        mapper config the collector runs (${collector}, effective config):"
        docker compose -f "$COMPOSE" exec -T "$collector" cat /var/tmp/collector-config.yaml 2>&1 \
            | grep -n -E 'signozspanmapper|signozllmpricing|groups:|- id:|exists_any|target: gen_ai\.(request\.model|provider\.name)|error|No such' \
            | head -30 | sed 's/^/          /'
    else
        echo "        no LLM spans stored at all; the last POST /v1/traces returned ${post_code:-no response}"
    fi
    echo "        collector logs: docker compose -f ${COMPOSE} logs ${COLLECTORS}"
fi

# ── Replication (HA only) ────────────────────────────────────────────────────
if [ "$STACK" = "ha" ]; then
    head_ "replication"
    out=$(ch_query "SELECT countIf(is_readonly) , countIf(absolute_delay > 60) FROM system.replicas")
    readonly_count="${out%%$'\t'*}"
    lagging="${out##*$'\t'}"
    if [ "${readonly_count:-1}" = "0" ]; then
        pass "no read-only replicas (Keeper quorum is healthy)"
    else
        fail "${readonly_count} read-only replica(s) — Keeper quorum is probably lost"
    fi
    if [ "${lagging:-1}" = "0" ]; then
        pass "no replica lagging more than 60s"
    else
        fail "${lagging} replica(s) lagging more than 60s"
    fi

    # system.replicas lists only the local node's replicas, so ask every node.
    distinct=$(ch_query "SELECT uniqExact(substitution) FROM clusterAllReplicas('cluster', system.macros) WHERE macro = 'replica'")
    if [ "${distinct:-0}" -ge 3 ] 2>/dev/null; then
        pass "3 distinct replica identities across the cluster"
    else
        fail "expected 3 distinct replica names, found ${distinct:-0} — check the macros-N.xml mounts"
    fi
fi

echo
if [ "$FAILURES" -eq 0 ]; then
    printf '\033[32msmoke test passed\033[0m\n'
    exit 0
fi
printf '\033[31m%d check(s) failed\033[0m\n' "$FAILURES"
exit 1
