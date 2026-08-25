#!/usr/bin/env bash
# Quality gate for local development and GitLab CI.
#
# Modes:
#   check  Static gate: backend gofmt/test/vet/build, frontend deterministic
#          install/typecheck/build, docker compose config validation.
#   smoke  Concurrent-safe end-to-end gate: boots the full stack under an
#          isolated compose project with dynamic host ports and fresh
#          volumes, then asserts RBAC, status machine, optimistic locking
#          and audit behaviour against the real API.
#   all    check followed by smoke (default).
#
# Env knobs (smoke only):
#   KEEP_RUNNING=1  Leave containers running after a successful smoke run
#                   (failure or Ctrl-C still cleans up this run's resources).
#   SMOKE_HOST      Host used for API probes (default 127.0.0.1; use "docker"
#                   when the engine is a docker:dind service in CI).
set -euo pipefail

mode="${1:-all}"
case "$mode" in
  check|smoke|all) ;;
  *) echo "usage: $0 [check|smoke|all]" >&2; exit 2 ;;
esac

project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project_root"

log() { printf '\n== %s ==\n' "$*"; }

run_check() {
  log "check: backend gofmt / test / vet / build"
  (
    cd backend
    unformatted=$(gofmt -l cmd internal)
    if [ -n "$unformatted" ]; then
      printf 'gofmt required for:\n%s\n' "$unformatted" >&2
      exit 1
    fi
    go test ./...
    go vet ./...
    go build ./...
  )

  log "check: frontend npm ci / typecheck / build"
  (
    cd frontend
    npm ci --no-audit --no-fund
    npm run typecheck
    npm run build
  )

  log "check: docker compose config"
  (
    set -a
    if [ -f .env ]; then . ./.env; else . ./.env.example; fi
    set +a
    docker compose config --quiet
  )
  log "check: passed"
}

run_smoke() {
  command -v curl >/dev/null 2>&1 || { echo "curl is required for smoke mode" >&2; exit 1; }
  command -v jq >/dev/null 2>&1 || { echo "jq is required for smoke mode" >&2; exit 1; }
  command -v docker >/dev/null 2>&1 || { echo "docker is required for smoke mode" >&2; exit 1; }

  # Unique project name per run so concurrent CI jobs never share containers,
  # networks, volumes or image tags. CI_JOB_ID is globally unique per job.
  if [ -n "${CI_JOB_ID:-}" ]; then
    project="hwt-smoke-ci${CI_JOB_ID}"
  else
    project="hwt-smoke-$$-${RANDOM}"
  fi
  host="${SMOKE_HOST:-127.0.0.1}"

  port_in_use() { ( : 3<>"/dev/tcp/$host/$1" ) 2>/dev/null; }

  free_port() {
    local p
    while :; do
      p=$((20000 + RANDOM % 20000))
      port_in_use "$p" || { printf '%s' "$p"; return 0; }
    done
  }

  # Ephemeral credentials and ports; exported values win over .env so the
  # smoke stack never collides with the local development stack.
  token="${RANDOM}${RANDOM}$(date +%s)"
  export COMPOSE_PROJECT_NAME="$project"
  export DB_NAME=domain_control DB_USER=domain_user
  export DB_PASSWORD="smoke-${token}"
  export JWT_SECRET="smoke-jwt-${token}"
  export MINIO_ROOT_USER="smoke${RANDOM}"
  export MINIO_ROOT_PASSWORD="smoke-${token}"
  export DB_PORT="$(free_port)"
  export REDIS_PORT="$(free_port)"
  export MINIO_PORT="$(free_port)"
  export MINIO_CONSOLE_PORT="$(free_port)"
  export BACKEND_PORT="$(free_port)"
  export FRONTEND_PORT="$(free_port)"

  dc() { docker compose -p "$project" "$@"; }

  on_exit() {
    code=$?
    set +e
    if [ "$code" -ne 0 ]; then
      echo "smoke: failed (exit $code), last container logs:" >&2
      dc logs --no-color --tail=150 >&2
    fi
    if [ "${KEEP_RUNNING:-0}" = "1" ] && [ "$code" -eq 0 ]; then
      echo "KEEP_RUNNING=1: project '$project' left running (backend :$BACKEND_PORT, frontend :$FRONTEND_PORT)"
      echo "cleanup when done: docker compose -p '$project' down -v --remove-orphans"
    else
      dc down -v --remove-orphans --rmi local >/dev/null 2>&1
      echo "smoke: removed project '$project' containers, networks, volumes and built images"
    fi
    exit "$code"
  }
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  log "smoke: starting isolated project '$project' on host '$host'"
  # Belt and braces: guarantee fresh volumes even if a same-named run leaked.
  dc down -v --remove-orphans >/dev/null 2>&1 || true
  dc up -d --build

  backend_url="http://${host}:${BACKEND_PORT}"
  frontend_url="http://${host}:${FRONTEND_PORT}"

  i=0
  until curl -fsS "$backend_url/healthz" | jq -e '.data.status == "ok" and .data.database == "ready" and .data.redis == "ready"' >/dev/null; do
    i=$((i+1))
    [ "$i" -lt 60 ] || { echo "smoke: backend did not become healthy in time" >&2; exit 1; }
    sleep 2
  done
  curl -fsS "$frontend_url/" >/dev/null

  login() {
    curl -fsS -X POST "$backend_url/api/auth/login" -H 'Content-Type: application/json' \
      -d "{\"username\":\"$1\",\"password\":\"Admin123!\"}" | jq -er '.data.token'
  }

  admin_token=$(login admin)
  viewer_token=$(login viewer)
  operator_token=$(login operator)
  reviewer_token=$(login reviewer)

  curl -fsS "$backend_url/api/session" -H "Authorization: Bearer $admin_token" | jq -e '.data.role == "admin" and (.data.requestId | length > 0)' >/dev/null
  curl -fsS "$backend_url/api/runtime" -H "Authorization: Bearer $admin_token" | jq -e '.data.appName and .data.databaseDriver == "postgres" and .data.redisEnabled' >/dev/null

  for resource in generators carriers manifests checks; do
    curl -fsS "$backend_url/api/$resource?page=1&pageSize=20" -H "Authorization: Bearer $viewer_token" | jq -e '.data | type == "array"' >/dev/null
  done

  now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  stamp=$(date '+%s')
  manifest_code="TM-VALIDATE-$stamp"
  manifest_payload=$(jq -nc --arg code "$manifest_code" --arg now "$now" '{
    code:$code,name:"空卷验收联单",description:"Compose API validation",
    generatorCode:"WG-001",carrierCode:"CP-002",wasteCode:"HW08-900-249-08",quantityKg:680.5,destination:"合规处置中心 A",
    facility:"东区危废暂存区",owner:"operator",category:"危废转运",riskLevel:"medium",metricValue:68,metricUnit:"score",
    effectiveAt:$now,evidence:"minio://evidence/validation/manifest.pdf",relatedCode:"VALIDATION"
  }')

  viewer_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests" \
    -H "Authorization: Bearer $viewer_token" -H 'Content-Type: application/json' -d "$manifest_payload")
  [ "$viewer_status" = "403" ]

  created=$(curl -fsS -X POST "$backend_url/api/manifests" -H "Authorization: Bearer $operator_token" \
    -H 'X-Request-ID: validation-manifest-create' -H 'Content-Type: application/json' -d "$manifest_payload")
  manifest_id=$(printf '%s' "$created" | jq -er '.data.id')
  manifest_version=$(printf '%s' "$created" | jq -er '.data.version')
  printf '%s' "$created" | jq -e '.data.status == "draft" and .data.generatorCode == "WG-001" and .data.carrierCode == "CP-002"' >/dev/null

  skip_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests/$manifest_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d "{\"status\":\"in_transit\",\"expectedVersion\":$manifest_version,\"reason\":\"skip must be rejected\"}")
  [ "$skip_status" = "422" ]

  submitted=$(curl -fsS -X POST "$backend_url/api/manifests/$manifest_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'X-Request-ID: validation-manifest-submit' -H 'Content-Type: application/json' \
    -d "{\"status\":\"submitted\",\"expectedVersion\":$manifest_version,\"reason\":\"generator and carrier evidence verified\"}")
  printf '%s' "$submitted" | jq -e '.data.status == "submitted" and .data.version == 2' >/dev/null

  stale_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests/$manifest_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d '{"status":"in_transit","expectedVersion":1,"reason":"stale version must conflict"}')
  [ "$stale_status" = "409" ]

  blocked_code="TM-BLOCKED-$stamp"
  blocked_payload=$(printf '%s' "$manifest_payload" | jq --arg code "$blocked_code" '.code=$code | .carrierCode="CP-001"')
  blocked=$(curl -fsS -X POST "$backend_url/api/manifests" -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' -d "$blocked_payload")
  blocked_id=$(printf '%s' "$blocked" | jq -er '.data.id')
  blocked_status=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/manifests/$blocked_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d '{"status":"submitted","expectedVersion":1,"reason":"unverified carrier must block"}')
  [ "$blocked_status" = "422" ]

  check_code="CC-VALIDATE-$stamp"
  check_payload=$(jq -nc --arg code "$check_code" --arg manifest "$manifest_code" --arg now "$now" '{
    code:$code,name:"空卷验收核验",description:"Compose compliance decision validation",manifestCode:$manifest,
    checklist:"产废许可、承运资质、联单数量、处置去向",decisionBasis:"",facility:"复核中心",owner:"reviewer",
    category:"联单复核",riskLevel:"medium",metricValue:92,metricUnit:"score",effectiveAt:$now,
    evidence:"minio://evidence/validation/check.pdf",relatedCode:$manifest
  }')
  check=$(curl -fsS -X POST "$backend_url/api/checks" -H "Authorization: Bearer $operator_token" \
    -H 'X-Request-ID: validation-check-create' -H 'Content-Type: application/json' -d "$check_payload")
  check_id=$(printf '%s' "$check" | jq -er '.data.id')
  check_version=$(printf '%s' "$check" | jq -er '.data.version')

  operator_decision=$(curl -sS -o /dev/null -w '%{http_code}' -X POST "$backend_url/api/checks/$check_id/transition" \
    -H "Authorization: Bearer $operator_token" -H 'Content-Type: application/json' \
    -d "{\"status\":\"pass\",\"expectedVersion\":$check_version,\"reason\":\"operator cannot decide\"}")
  [ "$operator_decision" = "403" ]

  decision=$(curl -fsS -X POST "$backend_url/api/checks/$check_id/transition" \
    -H "Authorization: Bearer $reviewer_token" -H 'X-Request-ID: validation-reviewer-decision' -H 'Content-Type: application/json' \
    -d "{\"status\":\"pass\",\"expectedVersion\":$check_version,\"reason\":\"all evidence groups verified\"}")
  printf '%s' "$decision" | jq -e '.data.status == "pass" and .data.version == 2 and .data.decisionBasis == "all evidence groups verified"' >/dev/null

  viewer_audit_status=$(curl -sS -o /dev/null -w '%{http_code}' "$backend_url/api/audits" -H "Authorization: Bearer $viewer_token")
  [ "$viewer_audit_status" = "403" ]
  audits=$(curl -fsS "$backend_url/api/audits?page=1&pageSize=100" -H "Authorization: Bearer $reviewer_token")
  printf '%s' "$audits" | jq -e '([.data[].requestId]) as $ids | ($ids | index("validation-manifest-submit")) != null and ($ids | index("validation-reviewer-decision")) != null' >/dev/null
  curl -fsS "$backend_url/api/audit-summary?windowHours=24" -H "Authorization: Bearer $reviewer_token" | jq -e '.data.total >= 5 and .data.transitions >= 2' >/dev/null

  dc ps
  log "smoke: passed"
}

case "$mode" in
  check) run_check ;;
  smoke) run_smoke ;;
  all)   run_check; run_smoke ;;
esac
