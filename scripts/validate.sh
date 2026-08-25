#!/usr/bin/env sh
# Quality gate for the hazardous waste transfer compliance stack.
#
#   check  static gate: backend gofmt/test/vet/build, frontend deterministic
#          install/typecheck/build, docker compose config validation.
#   smoke  runtime gate: brings the full Compose stack up on an isolated
#          project name with ephemeral host ports and fresh named volumes,
#          then runs the real RBAC / state-machine / audit assertions.
#          Cleanup only touches this run's resources. Set KEEP_RUNNING=1
#          to leave the stack up after a successful run.
#   all    runs check followed by smoke (default).
set -eu

mode="${1:-all}"

project_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$project_root"

log() { printf '\n==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || fail "'$1' is required but was not found in PATH"; }

run_check() {
  require docker
  docker compose version >/dev/null 2>&1 || fail "the 'docker compose' v2 plugin is required"

  log "backend: gofmt (format check)"
  unformatted=$(cd backend && gofmt -l cmd internal)
  if [ -n "$unformatted" ]; then
    printf '%s\n' "$unformatted" >&2
    fail "gofmt: the files above are not formatted; run 'gofmt -w cmd internal' in backend/"
  fi

  log "backend: go test ./..."
  ( cd backend && go test ./... )

  log "backend: go vet ./..."
  ( cd backend && go vet ./... )

  log "backend: go build ./..."
  ( cd backend && go build ./... )

  log "frontend: npm ci (deterministic install from package-lock.json)"
  ( cd frontend && npm ci --no-audit --no-fund )

  log "frontend: typecheck"
  ( cd frontend && npm run typecheck )

  log "frontend: production build"
  ( cd frontend && npm run build )

  log "docker compose config"
  if [ -f .env ]; then
    docker compose config --quiet
  else
    docker compose --env-file .env.example config --quiet
  fi

  log "check gate passed"
}

run_smoke() {
  require docker
  require curl
  require jq
  docker compose version >/dev/null 2>&1 || fail "the 'docker compose' v2 plugin is required"

  log "waiting for docker daemon (DOCKER_HOST=${DOCKER_HOST:-<local socket>})"
  i=0
  until docker info >/dev/null 2>&1; do
    i=$((i+1))
    [ "$i" -lt 30 ] || fail "docker daemon is not reachable; set DOCKER_HOST/SMOKE_HOST correctly"
    sleep 2
  done

  # Published ports are bound on the host that runs the daemon. Locally that
  # is 127.0.0.1; under GitLab CI Docker-in-Docker the daemon (and therefore
  # every published port) lives on the 'docker' service host referenced by
  # DOCKER_HOST=tcp://docker:2375, so the job container must reach services
  # through that hostname instead of localhost. SMOKE_HOST forces an override.
  if [ -n "${SMOKE_HOST:-}" ]; then
    smoke_host="$SMOKE_HOST"
  elif [ -n "${DOCKER_HOST:-}" ]; then
    case "$DOCKER_HOST" in
      tcp://*|ssh://*)
        smoke_host=$(printf '%s' "$DOCKER_HOST" | sed -e 's#^[a-z]*://##' -e 's#/.*$##' -e 's#:.*$##')
        ;;
      *)
        smoke_host=127.0.0.1
        ;;
    esac
  else
    smoke_host=127.0.0.1
  fi
  [ -n "$smoke_host" ] || smoke_host=127.0.0.1

  # Unique project name per run: Compose derives container names, network and
  # named-volume names from it, so concurrent runs never share resources and
  # every run starts from completely fresh volumes.
  rand=$(awk 'BEGIN{srand(); printf "%05d", int(rand()*100000)}')
  if [ -n "${CI_JOB_ID:-}" ]; then
    smoke_project="hwtc-smoke-ci-${CI_JOB_ID}"
  else
    smoke_project="hwtc-smoke-$(date +%s)-$$-$rand"
  fi
  smoke_project=$(printf '%s' "$smoke_project" | tr -cd 'a-z0-9_-')

  smoke_env=$(mktemp "${TMPDIR:-/tmp}/hwtc-smoke.XXXXXX")

  # Publishing a bare container port (e.g. "8080") makes Docker allocate an
  # ephemeral host port, so concurrent smoke runs on the same host cannot
  # collide. Actual host ports are discovered via 'docker compose port'.
  cat > "$smoke_env" <<EOF
COMPOSE_PROJECT_NAME=$smoke_project
DB_NAME=domain_control
DB_USER=domain_user
DB_PASSWORD=smoke_domain_password
JWT_SECRET=smoke-secret-$smoke_project
MINIO_ROOT_USER=minioadmin
MINIO_ROOT_PASSWORD=smoke-minio-secret
DB_PUBLISH=5432
REDIS_PUBLISH=6379
MINIO_PUBLISH=9000
MINIO_CONSOLE_PUBLISH=9001
BACKEND_PUBLISH=8080
FRONTEND_PUBLISH=8080
EOF
  # Exported shell variables take precedence over any repository .env file.
  set -a
  . "$smoke_env"
  set +a

  compose() { docker compose -p "$smoke_project" "$@"; }

  # Host where the published Compose ports are reachable from this shell:
  # - local daemon (unix socket / localhost): ports publish on 127.0.0.1
  # - GitLab CI dind: sibling containers run inside the dind service, and its
  #   tcp/ssh endpoint (alias "docker") is where published ports are exposed.
  # SMOKE_HOST always wins when explicitly set.
  smoke_host=127.0.0.1
  if [ -n "${SMOKE_HOST:-}" ]; then
    smoke_host="$SMOKE_HOST"
  elif [ -n "${DOCKER_HOST:-}" ]; then
    case "$DOCKER_HOST" in
      tcp://*|ssh://*)
        smoke_host=$(printf '%s' "$DOCKER_HOST" | sed -E 's#^[a-z]+://##; s#[:/].*$##')
        [ -z "$smoke_host" ] && smoke_host=127.0.0.1
        ;;
    esac
  fi

  cleanup() {
    rc=$?
    trap - EXIT INT TERM
    # KEEP_RUNNING only preserves the stack after a fully successful run;
    # a failed health probe, a failed assertion or an interruption always
    # tears down this run's resources.
    if [ "$rc" -eq 0 ] && [ "${KEEP_RUNNING:-0}" = "1" ]; then
      rm -f "$smoke_env"
      log "KEEP_RUNNING=1: smoke passed; stack left running for further validation"
      log "  backend:  $backend_url"
      log "  frontend: $frontend_url"
      log "  tear down this run only with:"
      log "    docker compose -p $smoke_project down -v --remove-orphans"
      return 0
    fi
    if [ "$rc" -ne 0 ]; then
      log "smoke failed (exit $rc); last 200 container log lines:"
      compose logs --tail=200 --no-color 2>/dev/null || true
    else
      log "smoke gate passed"
    fi
    log "cleaning up smoke project '$smoke_project' (this run's resources only)"
    compose down -v --remove-orphans >/dev/null 2>&1 || true
    rm -f "$smoke_env"
  }
  on_interrupt() { exit 130; }
  trap cleanup EXIT
  trap on_interrupt INT TERM

  log "smoke project: $smoke_project (fresh volumes, ephemeral host ports)"
  log "reachability host: $smoke_host (override with SMOKE_HOST)"
  compose down -v --remove-orphans >/dev/null 2>&1 || true
  compose up -d --build

  host_port() { compose port "$1" "$2" | sed 's/^.*://'; }
  backend_url="http://$smoke_host:$(host_port backend 8080)"
  frontend_url="http://$smoke_host:$(host_port frontend 8080)"
  log "backend endpoint:  $backend_url"
  log "frontend endpoint: $frontend_url"

  i=0
  until curl -fsS "$backend_url/healthz" | jq -e '.data.status == "ok" and .data.database == "ready" and .data.redis == "ready"' >/dev/null; do
    i=$((i+1))
    [ "$i" -lt 60 ] || { log "backend healthz did not become ready in time"; exit 1; }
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

  compose ps
  # Outcome messaging and teardown/keep decision happen in the EXIT trap.
}

case "$mode" in
  check) run_check ;;
  smoke) run_smoke ;;
  all)
    run_check
    run_smoke
    ;;
  *)
    printf 'usage: %s [check|smoke|all]\n' "$0" >&2
    exit 2
    ;;
esac
