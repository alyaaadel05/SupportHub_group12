# shellcheck shell=bash
# =====================================================================
# SupportHub Group 12 - shared helpers for the examiner portability scripts.
# Sourced by start-examiner.sh, stop-examiner.sh, status-examiner.sh,
# verify-aws.sh and export-bundle.sh. Portable: bash 3.2+ (macOS), Linux,
# Git Bash on Windows. No machine-specific paths: everything private lives in
#   $SUPPORTHUB_EXAMINER_HOME (default: $HOME/.supporthub-examiner)/<project>/
# which is created owner-only (700) and is never inside the repository.
# Secrets are never printed; only names, counts and PASS/FAIL lines.
# =====================================================================
export MSYS_NO_PATHCONV=1 AWS_PAGER="" AWS_DEFAULT_REGION=us-east-1
EX_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EX_DIR/../../.." && pwd)"

# Pinned images (multi-arch manifest digests verified 2026-11-28). Floci's data
# format is tied to its version, so the examiner must run the same Floci build.
FLOCI_IMAGE="${SUPPORTHUB_FLOCI_IMAGE:-floci/floci@sha256:a0fbf944d7f338cc0856f1ef83831ea749ff2be71956eb7a7fce08fc21458e19}"
CLOUDFLARED_IMAGE="${SUPPORTHUB_CLOUDFLARED_IMAGE:-cloudflare/cloudflared@sha256:55c7e3e8d89d5e8d20b75a82f3602cbf98e06db406e73e282073cfdc5a9a3af6}"
HELPER_IMAGE="${SUPPORTHUB_HELPER_IMAGE:-alpine:3.20}"
SITE_URL_DEFAULT="https://supporthub-group12.pages.dev"
CLUSTER=supporthub-workers
ECS_SERVICES="article-outbox-worker editorial-article-consumer editorial-publication-worker"
PROD_QUEUE=supporthub-article-events-production
ACC=000000000000
MARKER_BUCKET=supporthub-host-marker
MARKER_KEY=host-id.json
# Secrets removed from every bundle (not used by the ECS workers, the Lambda or the
# gateway-reachable Vercel calls; the gateway only lets the Article key reach Secrets Manager).
EXCLUDED_SECRETS_DEFAULT="supporthub/shared/session supporthub/identity/runtime"

PASS=0; FAIL=0; WARN=0
ok()   { PASS=$((PASS+1)); echo "  [PASS] $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  [FAIL] $1"; }
warn() { WARN=$((WARN+1)); echo "  [WARN] $1"; }
info() { echo "  $1"; }
step() { echo; echo "==> $1"; }
die()  { echo "ERROR: $1" >&2; exit "${2:-1}"; }

# Native path for node / docker on Windows (C:/...), unchanged elsewhere.
np() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
# Native paths are also valid for bash itself on Git Bash, so use them everywhere.
EX_DIR="$(np "$EX_DIR")"; ROOT="$(np "$ROOT")"

project_vars() { # $1 = project name -> derived resource names
  PROJECT="$1"
  case "$PROJECT" in ''|*[!a-z0-9-]*) die "project name must be lowercase letters, digits and '-' (got '$PROJECT')" 2 ;; esac
  FLOCI_C="$PROJECT-floci"; TUNNEL_C="$PROJECT-cloudflared"; NET="$PROJECT-net"; VOL="$PROJECT-floci-data"
  EX_HOME="${SUPPORTHUB_EXAMINER_HOME:-$HOME/.supporthub-examiner}"
  STATE="$(np "$EX_HOME/$PROJECT")"; GEN="$STATE/gen"
}

ensure_state() {
  umask 077
  mkdir -p -- "$STATE" "$GEN" || die "cannot create $STATE" 2
  chmod 700 -- "$STATE" "$GEN" 2>/dev/null || true
  local real_root real_state
  real_root="$(cd -- "$ROOT" && pwd -P)"; real_state="$(cd -- "$STATE" && pwd -P)"
  case "$real_state/" in "$real_root"/*) die "private state directory must not be inside the repository: $real_state" 3 ;; esac
}

# AWS CLI against the local Floci with the emulator admin identity (loopback only).
A() { AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_SESSION_TOKEN='' timeout 60 aws --cli-connect-timeout 5 --cli-read-timeout 40 --endpoint-url "http://127.0.0.1:$PORT" "$@"; }
# AWS CLI with a component key file (KEY=VALUE lines); the values stay inside the env.
AK() { # key-file aws-args...
  local f="$1"; shift
  local id secret
  id="$(sed -n 's/^AWS_ACCESS_KEY_ID=//p' "$f" | tr -d '\r')"; secret="$(sed -n 's/^AWS_SECRET_ACCESS_KEY=//p' "$f" | tr -d '\r')"
  AWS_ACCESS_KEY_ID="$id" AWS_SECRET_ACCESS_KEY="$secret" AWS_SESSION_TOKEN='' timeout 60 aws --cli-connect-timeout 5 --cli-read-timeout 40 --endpoint-url "http://127.0.0.1:$PORT" "$@"
}

health() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2>/dev/null; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
wait_healthy() { local i; for i in $(seq 1 "${2:-60}"); do [ "$(health "$1")" = healthy ] && return 0; sleep 2; done; return 1; }

# ---- lock: one start/stop/export operation per project at a time ----------------
# mkdir is atomic on every platform (flock is missing on macOS). A lock whose PID is
# no longer alive on this host is stale and is taken over.
LOCK_HELD=false
acquire_lock() {
  local lock="$STATE/lock" i
  for i in 1 2 3; do
    if mkdir -- "$lock" 2>/dev/null; then
      printf '%s %s %s\n' "$$" "$(hostname 2>/dev/null || echo host)" "$(date -u +%FT%TZ)" > "$lock/owner"
      LOCK_HELD=true; return 0
    fi
    local pid; pid="$(awk '{print $1}' "$lock/owner" 2>/dev/null)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      die "another SupportHub examiner operation (PID $pid) is running for project $PROJECT - wait for it to finish" 3
    fi
    echo "  stale lock from PID ${pid:-?} removed"
    rm -f -- "$lock/owner"; rmdir -- "$lock" 2>/dev/null || true
  done
  die "could not acquire lock $lock" 3
}
release_lock() {
  $LOCK_HELD || return 0
  rm -f -- "$STATE/lock/owner"; rmdir -- "$STATE/lock" 2>/dev/null || true; LOCK_HELD=false
}

# ---- ECS worker containers -------------------------------------------------------
# Floci runs each ECS task as a sibling container named floci-aws-ecs-<taskId>-<container>,
# labelled io.floci.service=ecs and io.floci.resource-id=<taskId>, on Floci's own network.
ecs_containers() { # running ECS task containers on this project's network: "<name> <taskId>"
  docker ps --filter "network=$NET" --filter label=io.floci.service=ecs \
    --format '{{.Names}} {{.Label "io.floci.resource-id"}}' 2>/dev/null
}
ecs_task_ids() { # task ids Floci reports as RUNNING
  A ecs list-tasks --cluster "$CLUSTER" --desired-status RUNNING --query 'taskArns' --output text 2>/dev/null \
    | tr '\t' '\n' | sed 's|.*/||' | grep -v '^None$' | grep .
}
# Stop (never remove) ECS task containers that Floci no longer tracks. With Floci down,
# every running task container is an orphan of the previous Floci process.
sweep_orphans() { # $1 = floci-up | floci-down
  local known="" n=0 name id
  [ "$1" = floci-up ] && known=" $(ecs_task_ids | tr '\n' ' ') "
  while read -r name id; do
    [ -n "$name" ] || continue
    case "$known" in *" $id "*) continue ;; esac
    docker stop -t 20 "$name" >/dev/null 2>&1 && n=$((n+1)) && echo "  orphan worker container stopped: $name"
  done <<EOF
$(ecs_containers)
EOF
  [ "$n" -eq 0 ] && echo "  no orphan worker containers"
  return 0
}
count_service_containers() { # $1 = container name suffix -> running count on our network
  ecs_containers | awk '{print $1}' | grep -c -- "-$1\$" || true
}

wait_ecs_zero() { # all services desired 0 / running 0 and no RUNNING tasks
  local i st
  for i in $(seq 1 "${1:-36}"); do
    # shellcheck disable=SC2086
    st="$(A ecs describe-services --cluster "$CLUSTER" --services $ECS_SERVICES --query 'services[].[desiredCount,runningCount]' --output text 2>/dev/null | tr -d '\r' | tr '\t\n' '::')"
    if [ -n "$st" ] && ! echo "$st" | grep -q '[1-9]' && [ -z "$(ecs_task_ids)" ]; then return 0; fi
    sleep 5
  done
  return 1
}

queue_depth() { # name -> visible/inflight/delayed
  A sqs get-queue-attributes --queue-url "http://127.0.0.1:$PORT/$ACC/$1" \
    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible ApproximateNumberOfMessagesDelayed \
    --query 'Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible,ApproximateNumberOfMessagesDelayed]' \
    --output text 2>/dev/null | tr -d '\r' | tr '\t' '/'
}

port_free() { # 127.0.0.1:$1 accepts a new listener
  node -e 'const s=require("net").createServer();s.once("error",()=>process.exit(1));s.listen(+process.argv[1],"127.0.0.1",()=>s.close(()=>process.exit(0)))' "$1"
}

sha256_of() { node -e 'const h=require("crypto").createHash("sha256");require("fs").createReadStream(process.argv[1]).on("data",d=>h.update(d)).on("end",()=>console.log(h.digest("hex")))' "$(np "$1")"; }
json_get() { # file dotted.path -> value (strings/numbers only)
  node -e 'let v=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));for(const k of process.argv[2].split("."))v=v==null?v:v[k];if(v!=null)process.stdout.write(typeof v==="object"?JSON.stringify(v):String(v))' "$(np "$1")" "$2"
}
