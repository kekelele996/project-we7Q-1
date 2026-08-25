#!/usr/bin/env sh
set -eu

project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project_root"

MODE="${1:-all}"
case "$MODE" in
  check|smoke|all) ;;
  *)
    echo "Usage: $0 [check|smoke|all]" >&2
    echo "  check  - backend fmt/test/vet/build, frontend ci/typecheck/build, compose config" >&2
    echo "  smoke  - fresh compose stack with dynamic ports, RBAC/state/audit assertions" >&2
    echo "  all    - run check then smoke (default)" >&2
    exit 2
    ;;
esac

log() { printf '\n\033[1;34m[validate:%s]\033[0m %s\n' "$MODE" "$*"; }
fail() { printf '\033[1;31m[validate:%s] FAIL: %s\033[0m\n' "$MODE" "$*" >&2; exit 1; }

run_check() {
  log "Starting static quality gate"

  command -v go >/dev/null 2>&1 || fail "go is required for check mode"
  command -v npm >/dev/null 2>&1 || fail "npm is required for check mode"
  command -v docker >/dev/null 2>&1 || fail "docker is required for compose config check"

  log "Backend: gofmt check"
  unformatted=$(gofmt -l backend/cmd backend/internal 2>&1)
  if [ -n "$unformatted" ]; then
    printf '%s\n' "$unformatted" >&2
    fail "gofmt: files not formatted"
  fi

  log "Backend: go vet"
  (cd backend && go vet ./...)

  log "Backend: go test"
  (cd backend && go test -race ./...)

  log "Backend: go build"
  (cd backend && CGO_ENABLED=0 go build -trimpath -o /tmp/hwtc-backend-check ./cmd/server)
  rm -f /tmp/hwtc-backend-check

  log "Frontend: npm ci (deterministic install)"
  (cd frontend && npm ci --no-audit --no-fund)

  log "Frontend: typecheck"
  (cd frontend && npm run typecheck)

  log "Frontend: build"
  (cd frontend && npm run build)

  log "Compose: config validation"
  docker compose config --quiet

  log "Static quality gate PASSED"
}

run_smoke() {
  log "Starting smoke gate"

  command -v docker >/dev/null 2>&1 || fail "docker is required for smoke mode"
  command -v jq >/dev/null 2>&1 || fail "jq is required for smoke mode"
  command -v curl >/dev/null 2>&1 || fail "curl is required for smoke mode"

  ci_job_id="${CI_JOB_ID:-}"
  if [ -n "$ci_job_id" ]; then
    run_suffix="ci${ci_job_id}"
  else
    run_suffix="local$(date +%s)$$"
  fi

  project_name="hwtc-smoke-${run_suffix}"
  project_name=$(printf '%s' "$project_name" | tr -cd 'a-z0-9-')

  service_host="127.0.0.1"
  if [ -n "${DOCKER_HOST:-}" ]; then
    case "$DOCKER_HOST" in
      tcp://*)
        dh="${DOCKER_HOST#tcp://}"
        dh="${dh%%:*}"
        if [ -n "$dh" ] && [ "$dh" != "127.0.0.1" ] && [ "$dh" != "localhost" ]; then
          service_host="$dh"
        fi
        ;;
    esac
  fi

  if [ -n "$ci_job_id" ]; then
    frontend_port=38518
    backend_port=39518
    db_port=40518
    redis_port=41518
    minio_port=42518
    minio_console_port=43518
  else
    find_free_port() {
      if command -v python3 >/dev/null 2>&1; then
        python3 -c "
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_STREAM)
s.bind(('127.0.0.1',0))
print(s.getsockname()[1])
s.close()
"
      else
        awk 'BEGIN{srand(); print int(rand()*20000)+20000}'
      fi
    }
    frontend_port=$(find_free_port)
    backend_port=$(find_free_port)
    db_port=$(find_free_port)
    redis_port=$(find_free_port)
    minio_port=$(find_free_port)
    minio_console_port=$(find_free_port)
  fi

  export COMPOSE_PROJECT_NAME="$project_name"
  export FRONTEND_PORT="$frontend_port"
  export BACKEND_PORT="$backend_port"
  export DB_PORT="$db_port"
  export REDIS_PORT="$redis_port"
  export MINIO_PORT="$minio_port"
  export MINIO_CONSOLE_PORT="$minio_console_port"
  export DB_NAME="domain_control"
  export DB_USER="domain_user"
  export DB_PASSWORD="domain_password"
  export JWT_SECRET="smoke-secret-${run_suffix}-not-for-production"
  export MINIO_ROOT_USER="minioadmin"
  export MINIO_ROOT_PASSWORD="minioadmin-smoke-change-me"

  log "Project: $project_name"
  log "Ports -> frontend:$frontend_port backend:$backend_port db:$db_port redis:$redis_port minio:$minio_port console:$minio_console_port"

  compose_opts="-p $project_name"
  cleanup_done=0

  cleanup() {
    if [ "$cleanup_done" = "1" ]; then return; fi
    cleanup_done=1
    log "Cleaning up project $project_name"
    set +e
    docker compose $compose_opts down -t 3 -v --remove-orphans 2>/dev/null
    docker volume ls -q -f "name=${project_name}_" | xargs -r docker volume rm -f 2>/dev/null
    log "Cleanup complete for $project_name"
  }

  on_int() {
    log "Interrupted (SIGINT), cleaning up this run only"
    cleanup
    trap - EXIT
    exit 130
  }

  on_term() {
    log "Interrupted (SIGTERM), cleaning up this run only"
    cleanup
    trap - EXIT
    exit 143
  }

  trap cleanup EXIT
  trap on_int INT
  trap on_term TERM HUP

  log "Ensuring no stale resources for $project_name"
  docker compose $compose_opts down -v --remove-orphans 2>/dev/null || true

  log "Building and starting fresh stack"
  if ! docker compose $compose_opts up -d --build; then
    docker compose $compose_opts logs 2>/dev/null || true
    fail "docker compose up failed"
  fi

  backend_url="http://${service_host}:${backend_port}"
  frontend_url="http://${service_host}:${frontend_port}"
  log "Accessing services via host: $service_host"

  log "Waiting for backend health"
  i=0
  until curl -fsS "$backend_url/healthz" 2>/dev/null | jq -e '.data.status == "ok" and .data.database == "ready" and .data.redis == "ready"' >/dev/null 2>&1; do
    i=$((i+1))
    if [ "$i" -ge 60 ]; then
      log "Backend logs:"
      docker compose $compose_opts logs backend 2>/dev/null || true
      fail "backend did not become healthy within 120s"
    fi
    sleep 2
  done
  log "Backend healthy"

  log "Waiting for frontend"
  i=0
  until curl -fsS "$frontend_url/" >/dev/null 2>&1; do
    i=$((i+1))
    [ "$i" -lt 30 ] || fail "frontend did not respond"
    sleep 1
  done
  log "Frontend responding"

  login() {
    curl -fsS -X POST "$backend_url/api/auth/login" \
      -H 'Content-Type: application/json' \
      -d "{\"username\":\"$1\",\"password\":\"Admin123!\"}" | jq -er '.data.token'
  }

  log "Authenticating users"
  admin_token=$(login admin)
  viewer_token=$(login viewer)
  operator_token=$(login operator)
  reviewer_token=$(login reviewer)
  log "All four roles authenticated"

  log "Asserting session and runtime endpoints"
  curl -fsS "$backend_url/api/session" -H "Authorization: Bearer $admin_token" \
    | jq -e '.data.role == "admin" and (.data.requestId | length > 0)' >/dev/null
  curl -fsS "$backend_url/api/runtime" -H "Authorization: Bearer $admin_token" \
    | jq -e '.data.appName and .data.databaseDriver == "postgres" and .data.redisEnabled' >/dev/null

  log "Asserting viewer read access to all resource types"
  for resource in generators carriers manifests checks; do
    curl -fsS "$backend_url/api/$resource?page=1&pageSize=20" \
      -H "Authorization: Bearer $viewer_token" \
      | jq -e '.data | type == "array"' >/dev/null
  done

  now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  stamp=$(date '+%s')
  manifest_code="TM-SMOKE-${run_suffix}-${stamp}"

  log "Creating manifest $manifest_code as operator"
  manifest_payload=$(jq -nc --arg code "$manifest_code" --arg now "$now" '{
    code:$code,name:"空卷验收联单",description:"Smoke validation",
    generatorCode:"WG-001",carrierCode:"CP-002",wasteCode:"HW08-900-249-08",quantityKg:680.5,destination:"合规处置中心 A",
    facility:"东区危废暂存区",owner:"operator",category:"危废转运",riskLevel:"medium",metricValue:68,metricUnit:"score",
    effectiveAt:$now,evidence:"minio://evidence/smoke/manifest.pdf",relatedCode:"SMOKE"
  }')

  log "Asserting viewer cannot create manifest (403)"
  viewer_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests" \
    -H "Authorization: Bearer $viewer_token" -H 'Content-Type: application/json' -d "$manifest_payload")
  [ "$viewer_status" = "403" ] || fail "viewer create expected 403, got $viewer_status"

  log "Operator creates manifest"
  created=$(curl -fsS -X POST "$backend_url/api/manifests" \
    -H "Authorization: Bearer $operator_token" \
    -H 'X-Request-ID: smoke-manifest-create' \
    -H 'Content-Type: application/json' -d "$manifest_payload")
  manifest_id=$(printf '%s' "$created" | jq -er '.data.id')
  manifest_version=$(printf '%s' "$created" | jq -er '.data.version')
  printf '%s' "$created" | jq -e '.data.status == "draft" and .data.generatorCode == "WG-001" and .data.carrierCode == "CP-002"' >/dev/null

  log "Asserting state skip draft->in_transit is rejected (422)"
  skip_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests/$manifest_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d "{\"status\":\"in_transit\",\"expectedVersion\":$manifest_version,\"reason\":\"skip must be rejected\"}")
  [ "$skip_status" = "422" ] || fail "skip transition expected 422, got $skip_status"

  log "Asserting valid draft->submitted transition"
  submitted=$(curl -fsS -X POST "$backend_url/api/manifests/$manifest_id/transition" \
    -H "Authorization: Bearer $operator_token" \
    -H 'X-Request-ID: smoke-manifest-submit' \
    -H 'Content-Type: application/json' \
    -d "{\"status\":\"submitted\",\"expectedVersion\":$manifest_version,\"reason\":\"generator and carrier evidence verified\"}")
  printf '%s' "$submitted" | jq -e '.data.status == "submitted" and .data.version == 2' >/dev/null

  log "Asserting optimistic lock conflict (409)"
  stale_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests/$manifest_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d '{"status":"in_transit","expectedVersion":1,"reason":"stale version must conflict"}')
  [ "$stale_status" = "409" ] || fail "stale version expected 409, got $stale_status"

  log "Asserting unverified carrier blocks submission (422)"
  blocked_code="TM-BLOCKED-${run_suffix}-${stamp}"
  blocked_payload=$(printf '%s' "$manifest_payload" | jq --arg code "$blocked_code" '.code=$code | .carrierCode="CP-001"')
  blocked=$(curl -fsS -X POST "$backend_url/api/manifests" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' -d "$blocked_payload")
  blocked_id=$(printf '%s' "$blocked" | jq -er '.data.id')
  blocked_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests/$blocked_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d '{"status":"submitted","expectedVersion":1,"reason":"unverified carrier must block"}')
  [ "$blocked_status" = "422" ] || fail "unverified carrier expected 422, got $blocked_status"

  check_code="CC-SMOKE-${run_suffix}-${stamp}"
  log "Creating compliance check $check_code"
  check_payload=$(jq -nc --arg code "$check_code" --arg manifest "$manifest_code" --arg now "$now" '{
    code:$code,name:"空卷验收核验",description:"Smoke compliance decision",manifestCode:$manifest,
    checklist:"产废许可、承运资质、联单数量、处置去向",decisionBasis:"",facility:"复核中心",owner:"reviewer",
    category:"联单复核",riskLevel:"medium",metricValue:92,metricUnit:"score",effectiveAt:$now,
    evidence:"minio://evidence/smoke/check.pdf",relatedCode:$manifest
  }')
  check=$(curl -fsS -X POST "$backend_url/api/checks" \
    -H "Authorization: Bearer $operator_token" \
    -H 'X-Request-ID: smoke-check-create' \
    -H 'Content-Type: application/json' -d "$check_payload")
  check_id=$(printf '%s' "$check" | jq -er '.data.id')
  check_version=$(printf '%s' "$check" | jq -er '.data.version')

  log "Asserting operator cannot make compliance decision (403)"
  operator_decision=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/checks/$check_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d "{\"status\":\"pass\",\"expectedVersion\":$check_version,\"reason\":\"operator cannot decide\"}")
  [ "$operator_decision" = "403" ] || fail "operator decision expected 403, got $operator_decision"

  log "Reviewer makes pass decision"
  decision=$(curl -fsS -X POST "$backend_url/api/checks/$check_id/transition" \
    -H "Authorization: Bearer $reviewer_token" \
    -H 'X-Request-ID: smoke-reviewer-decision' \
    -H 'Content-Type: application/json' \
    -d "{\"status\":\"pass\",\"expectedVersion\":$check_version,\"reason\":\"all evidence groups verified\"}")
  printf '%s' "$decision" | jq -e '.data.status == "pass" and .data.version == 2 and .data.decisionBasis == "all evidence groups verified"' >/dev/null

  log "Asserting audit RBAC: viewer forbidden (403)"
  viewer_audit_status=$(curl -sS -o /dev/null -w '%{http_code}' "$backend_url/api/audits" \
    -H "Authorization: Bearer $viewer_token")
  [ "$viewer_audit_status" = "403" ] || fail "viewer audit expected 403, got $viewer_audit_status"

  log "Asserting audit trail contains request IDs"
  audits=$(curl -fsS "$backend_url/api/audits?page=1&pageSize=100" \
    -H "Authorization: Bearer $reviewer_token")
  printf '%s' "$audits" | jq -e '([.data[].requestId]) as $ids | ($ids | index("smoke-manifest-submit")) != null and ($ids | index("smoke-reviewer-decision")) != null' >/dev/null

  log "Asserting audit summary counts"
  curl -fsS "$backend_url/api/audit-summary?windowHours=24" \
    -H "Authorization: Bearer $reviewer_token" \
    | jq -e '.data.total >= 5 and .data.transitions >= 2' >/dev/null

  docker compose $compose_opts ps

  if [ "${KEEP_RUNNING:-0}" = "1" ]; then
    log "KEEP_RUNNING=1: project $project_name left running"
    log "  backend:  $backend_url"
    log "  frontend: $frontend_url"
    log "  Cleanup:  docker compose -p $project_name down -v --remove-orphans"
    trap - EXIT INT TERM HUP
  else
    log "Smoke gate PASSED"
  fi
}

case "$MODE" in
  check)
    run_check
    ;;
  smoke)
    run_smoke
    ;;
  all)
    run_check
    run_smoke
    log "All quality gates PASSED"
    ;;
esac
