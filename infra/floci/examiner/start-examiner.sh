#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - EXAMINER one-command start of the AWS layer (Floci + 3 ECS
# workers + dedicated tunnel) behind https://supporthub-group12.pages.dev.
#
#   bash infra/floci/examiner/start-examiner.sh --bundle /path/to/shb-....shxb
#     (asks for the passphrase; or set SUPPORTHUB_BUNDLE_PASSPHRASE)
#   Re-run the same command at any time (after a reboot, a crash, Docker restart):
#   it is idempotent and never creates a second set of workers. --bundle is only
#   needed the first time.
#
# Options: --project NAME (default supporthub-exam)  --port N (default 4566, loopback only)
#          --site-url URL (default https://supporthub-group12.pages.dev)
#          --no-tunnel --skip-e2e (local checks only)
# Steps: prerequisites -> lock -> restore (first run) -> orphan sweep -> Floci on 127.0.0.1
#   -> host marker -> real AWS checks with each component key -> gateway origin probe
#   (refuses while another Floci is connected) -> 3 ECS workers (exactly one each)
#   -> tunnel -> probe shows THIS host -> end-to-end search via the public site lands in
#   this Floci's DynamoDB.
# Exit: 0 ready | 1 step failed | 2 prerequisite/usage | 3 refused (safety)
#       5 running locally but the production gateway does not route here yet (handover pending)
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
P=supporthub-exam; PORT=4566; BUNDLE=""; SITE="$SITE_URL_DEFAULT"; TUNNEL=true; E2E=true
while [ $# -gt 0 ]; do
  case "$1" in
    --bundle) BUNDLE="$2"; shift 2 ;;
    --project) P="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --site-url) SITE="$2"; shift 2 ;;
    --no-tunnel) TUNNEL=false; shift ;;
    --skip-e2e) E2E=false; shift ;;
    -h|--help) sed -n 2,24p "$0"; exit 0 ;;
    *) die "unknown option $1 (see --help)" 2 ;;
  esac
done
case "$PORT" in ''|*[!0-9]*) die "--port must be a number" 2 ;; esac
project_vars "$P"
TEST_MODE="${SUPPORTHUB_EXAMINER_TEST:-0}"   # isolated rehearsal on the owner's machine only
COMPOSE() { EXAM_PROJECT="$PROJECT" EXAM_PORT="$PORT" EXAM_FLOCI_IMAGE="$FLOCI_IMAGE" docker compose -f "$(np "$EX_DIR/docker-compose.examiner.yml")" "$@"; }
T0=$(date +%s)

step "1. Prerequisites"
[ "${BASH_VERSINFO[0]}" -ge 3 ] || die "bash 3.2 or newer required" 2
for c in docker aws node curl tar; do command -v "$c" >/dev/null 2>&1 || die "'$c' is required - see infra/floci/examiner/EXAMINER.md" 2; done
docker info >/dev/null 2>&1 || die "Docker is not running - start Docker Desktop (or the docker service) and re-run" 2
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 ('docker compose') is required" 2
aws --version 2>&1 | grep -q '^aws-cli/2' || die "AWS CLI v2 is required" 2
nv="$(node -p 'process.versions.node.split(".")[0]')"; [ "$nv" -ge 18 ] 2>/dev/null || die "Node.js 18+ required (found $nv)" 2
mem="$(docker info --format '{{.MemTotal}}' 2>/dev/null)"; [ "${mem:-0}" -ge 3000000000 ] 2>/dev/null || warn "Docker has less than 3 GB memory ($((${mem:-0}/1048576)) MB)"
ok "bash $BASH_VERSION, $(docker --version | cut -d, -f1), compose $(docker compose version --short), $(aws --version 2>&1 | cut -d' ' -f1), node $(node -v)"
if running "$FLOCI_C"; then ok "port $PORT already served by $FLOCI_C"
else port_free "$PORT" || die "port 127.0.0.1:$PORT is in use by another program - free it or pass --port <free port>" 2; ok "port 127.0.0.1:$PORT free"; fi
ensure_state
acquire_lock; trap release_lock EXIT
ok "lock $STATE/lock held (one start/stop at a time)"

step "2. Single active host on this machine"
for c in $(docker ps --filter label=supporthub.role=examiner-floci --format '{{.Names}}'); do
  [ "$c" = "$FLOCI_C" ] && continue
  [ "$TEST_MODE" = 1 ] && { warn "test mode: another examiner Floci $c is running"; continue; }
  die "another examiner Floci ($c) is running on this machine - stop it first (stop-examiner.sh --project ${c%-floci})" 3
done
if running supporthub-floci; then
  [ "$TEST_MODE" = 1 ] && warn "test mode: the owner's production supporthub-floci is running on this machine (left untouched)" \
    || die "the owner's production Floci (supporthub-floci) is running on this machine - only one host may serve production" 3
fi
ok "no other active host on this machine"

step "3. Bundle and data volume"
if docker volume inspect "$VOL" >/dev/null 2>&1; then
  vb="$(docker volume inspect -f '{{index .Labels "supporthub.bundle"}}' "$VOL")"
  [ -f "$STATE/manifest.json" ] || die "volume $VOL exists but $STATE/manifest.json is missing - use a new --project for a new restore (existing volumes are never overwritten)" 3
  sb="$(json_get "$STATE/manifest.json" bundle_id)"
  [ "$vb" = "$sb" ] || die "volume $VOL holds bundle '$vb' but the saved manifest is '$sb' - refusing" 3
  if [ -n "$BUNDLE" ]; then
    if [ -f "$BUNDLE.sha256" ] && [ "$(basename "$BUNDLE" .shxb)" != "$vb" ]; then die "volume $VOL already holds bundle $vb; a different bundle needs a different --project" 3; fi
  fi
  ok "existing volume $VOL (bundle $vb) reused - data since the first start is kept"
else
  [ -n "$BUNDLE" ] || die "first start: --bundle <file.shxb> is required" 2
  [ -f "$BUNDLE" ] || die "bundle $BUNDLE not found" 2
  [ -f "$BUNDLE.sha256" ] || die "checksum file $BUNDLE.sha256 not found (deliver it with the bundle)" 2
  node "$EX_DIR/bundle-crypt.mjs" sum-verify "$(np "$BUNDLE")" "$(np "$BUNDLE.sha256")" || die "bundle checksum mismatch - ask for a fresh copy" 3
  ok "bundle SHA-256 matches $(basename "$BUNDLE").sha256"
  if [ -z "${SUPPORTHUB_BUNDLE_PASSPHRASE:-}" ]; then
    [ -t 0 ] || die "set SUPPORTHUB_BUNDLE_PASSPHRASE (no terminal to ask)" 2
    printf '  Bundle passphrase (input hidden): '; read -rs SUPPORTHUB_BUNDLE_PASSPHRASE; echo
  fi
  export SUPPORTHUB_BUNDLE_PASSPHRASE
  R="$STATE/restore-tmp"; mkdir -p -- "$R" && chmod 700 -- "$R"
  RFILES="inner.tar manifest.json floci-data.tgz tunnel.env probe.env keys/article.aws.env keys/editorial.aws.env keys/vercel-article.aws.env keys/vercel-search.aws.env keys/vercel-identity.aws.env"
  clean_restore() { local f; for f in $RFILES; do [ -f "$R/$f" ] && rm -f -- "$R/$f"; done; rmdir -- "$R/keys" "$R" 2>/dev/null || true; }
  trap 'clean_restore; release_lock' EXIT
  node "$EX_DIR/bundle-crypt.mjs" decrypt "$(np "$BUNDLE")" "$(np "$R/inner.tar")" || die "cannot decrypt the bundle (wrong passphrase?)" 3
  unset SUPPORTHUB_BUNDLE_PASSPHRASE
  (cd "$R" && tar -xf inner.tar) || die "bundle archive unreadable" 3
  rm -f -- "$R/inner.tar"
  for f in manifest.json floci-data.tgz keys/article.aws.env keys/editorial.aws.env keys/vercel-article.aws.env keys/vercel-search.aws.env keys/vercel-identity.aws.env; do
    [ -f "$R/$f" ] && [ ! -L "$R/$f" ] || die "bundle is missing $f" 3
  done
  [ "$(sha256_of "$R/floci-data.tgz")" = "$(json_get "$R/manifest.json" data_sha256)" ] || die "data archive does not match the manifest" 3
  mi="$(json_get "$R/manifest.json" floci_image)"
  [ "$mi" = "$FLOCI_IMAGE" ] || die "bundle was made with Floci $mi but this checkout pins $FLOCI_IMAGE" 3
  BID="$(json_get "$R/manifest.json" bundle_id)"
  ok "bundle $BID decrypted and verified (data SHA-256 matches the manifest; Floci image matches)"
  docker volume create --label "supporthub.bundle=$BID" --label "supporthub.project=$PROJECT" "$VOL" >/dev/null || die "cannot create volume $VOL" 1
  docker run --rm -i -v "$VOL:/data" "$HELPER_IMAGE" tar -C /data -xzf - < "$R/floci-data.tgz" || die "volume restore failed" 1
  for k in article editorial vercel-article vercel-search vercel-identity; do mv -f -- "$R/keys/$k.aws.env" "$GEN/$k.aws.env"; chmod 600 -- "$GEN/$k.aws.env"; done
  for f in tunnel.env probe.env; do [ -f "$R/$f" ] && { mv -f -- "$R/$f" "$STATE/$f"; chmod 600 -- "$STATE/$f"; }; done
  mv -f -- "$R/manifest.json" "$STATE/manifest.json"; chmod 600 -- "$STATE/manifest.json"
  clean_restore; trap release_lock EXIT
  ok "volume $VOL restored; keys and tunnel token stored owner-only in $STATE"
fi
BID="$(json_get "$STATE/manifest.json" bundle_id)"
[ -f "$STATE/host.env" ] || printf 'HOST_ID=exam-%s\n' "$(node -e 'process.stdout.write(require("crypto").randomBytes(6).toString("hex"))')" > "$STATE/host.env"
HOST_ID="$(sed -n 's/^HOST_ID=//p' "$STATE/host.env")"
info "host id $HOST_ID"

step "4. Floci (127.0.0.1:$PORT only)"
if running "$FLOCI_C"; then
  ok "$FLOCI_C already running"
else
  sweep_orphans floci-down   # Floci was down: any running task container is a leftover
  COMPOSE up -d --no-recreate >/dev/null 2>&1 || COMPOSE up -d --no-recreate || die "Floci start failed" 1
fi
wait_healthy "$FLOCI_C" 90 || die "Floci not healthy after 3 min (docker logs $FLOCI_C)" 1
pub="$(docker port "$FLOCI_C" 4566 2>/dev/null | tr -d '\r')"
echo "$pub" | grep -vE '^(127\.0\.0\.1|\[::1\]):' | grep -q . && die "$FLOCI_C is published beyond loopback ($pub) - refusing" 3
echo "$pub" | grep -q ":$PORT\$" || die "$FLOCI_C is not on port $PORT ($pub)" 3
docker inspect -f '{{range .Mounts}}{{.Destination}} {{end}}' "$FLOCI_C" | grep -q /var/run/docker.sock || die "$FLOCI_C has no Docker socket" 3
[ "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{.Name}}{{end}}{{end}}' "$FLOCI_C")" = "$VOL" ] || die "$FLOCI_C does not use $VOL" 3
ok "$FLOCI_C healthy on $pub with Docker socket and volume $VOL"
A s3api head-bucket --bucket "$MARKER_BUCKET" >/dev/null 2>&1 || A s3api create-bucket --bucket "$MARKER_BUCKET" >/dev/null 2>&1
printf '{"host_id":"%s","role":"examiner","bundle_id":"%s"}' "$HOST_ID" "$BID" | A s3 cp - "s3://$MARKER_BUCKET/$MARKER_KEY" --content-type application/json >/dev/null 2>&1 \
  && ok "host marker written (non-secret; read by the gateway origin probe)" || bad "host marker write failed"

step "5. Real AWS checks with each component's own key"
bash "$EX_DIR/verify-aws.sh" --project "$PROJECT" --port "$PORT" > "$STATE/verify-aws.log" 2>&1; vr=$?
grep -E '^\s+\[(FAIL|WARN)\]' "$STATE/verify-aws.log" | sed 's/^ */  /'
tail -1 "$STATE/verify-aws.log" | sed 's/^/  /'
[ "$vr" -eq 0 ] && ok "AWS layer verified (S3, DynamoDB, SQS, SNS, Lambda, IAM, Secrets Manager, CloudWatch)" || die "AWS checks failed - full log: $STATE/verify-aws.log (no worker started)" 1

probe() { # -> sets PROBE_ORIGIN PROBE_HOST ; returns 0 when the route answered
  PROBE_ORIGIN=""; PROBE_HOST=""
  [ -f "$STATE/probe.env" ] || return 1
  local url tok body
  url="$(sed -n 's/^GATEWAY_URL=//p' "$STATE/probe.env" | tr -d '\r')"; tok="$(sed -n 's/^ORIGIN_PROBE_TOKEN=//p' "$STATE/probe.env" | tr -d '\r')"
  body="$(printf 'header = "x-origin-probe-token: %s"\n' "$tok" | curl -s -m 20 -K - "${url%/}/__gateway/origin" 2>/dev/null)"
  PROBE_ORIGIN="$(printf '%s' "$body" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);if(j.origin)process.stdout.write(j.origin)}catch{}})')"
  PROBE_HOST="$(printf '%s' "$body" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{process.stdout.write(String(JSON.parse(s).host_id||""))}catch{}})')"
  [ -n "$PROBE_ORIGIN" ]
}

step "6. Gateway origin probe (no other Floci may serve production)"
if probe; then
  case "$PROBE_ORIGIN:$PROBE_HOST" in
    unreachable:*) ok "gateway reports no connected origin - safe to start the workers" ;;
    reachable:"$HOST_ID") ok "gateway already routes to THIS host ($HOST_ID) - restart" ;;
    *) die "the gateway still reaches another Floci (host '${PROBE_HOST:-unidentified}'). The owner must finish export-bundle.sh / the handover first. No worker was started." 3 ;;
  esac
elif [ "${SUPPORTHUB_HANDOVER_CONFIRMED:-}" = "$BID" ]; then
  warn "origin probe unavailable; continuing because SUPPORTHUB_HANDOVER_CONFIRMED=$BID (owner confirmed the source is stopped)"
else
  die "cannot run the gateway origin probe (probe route not deployed or unreachable). Ask the owner to confirm the source host is stopped, then re-run with SUPPORTHUB_HANDOVER_CONFIRMED=$BID" 3
fi

step "7. ECS workers (exactly one task per service)"
TAG="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo local)"
AIMG="supporthub-examiner-article:$TAG"; EIMG="supporthub-examiner-editorial:$TAG"
for spec in "$AIMG:services/article-service" "$EIMG:services/editorial-service"; do
  img="${spec%:services/*}"; ctx="services/${spec#*:services/}"
  if docker image inspect "$img" >/dev/null 2>&1; then ok "image $img present"
  else docker build -q -t "$img" "$(np "$ROOT/$ctx")" >/dev/null || die "image build $img failed" 1; ok "image $img built from $ctx"; fi
done
# Rehearsal databases use a private CA stored in the bundle; production Neon uses a public CA.
if A secretsmanager describe-secret --secret-id supporthub/ecs/local-ca >/dev/null 2>&1; then
  mkdir -p -- "$GEN/certs"; A secretsmanager get-secret-value --secret-id supporthub/ecs/local-ca --query SecretString --output text \
    | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>process.stdout.write(JSON.parse(s).LOCAL_CA_PEM))' > "$GEN/certs/ca.crt"
fi
[ -n "${SUPPORTHUB_TEST_ARTICLE_SERVICE_URL:-}" ] && { [ "$TEST_MODE" = 1 ] || die "SUPPORTHUB_TEST_ARTICLE_SERVICE_URL is for isolated tests only" 3; }
SUPPORTHUB_PRODUCTION_APPROVED=true SUPPORTHUB_FLOCI_ENDPOINT="http://127.0.0.1:$PORT" SUPPORTHUB_FLOCI_CONTAINER="$FLOCI_C" \
SUPPORTHUB_GEN="$GEN" ARTICLE_IMAGE="$AIMG" EDITORIAL_IMAGE="$EIMG" \
ARTICLE_SERVICE_URL="${SUPPORTHUB_TEST_ARTICLE_SERVICE_URL:-https://supporthub-article-service.vercel.app}" \
  bash "$ROOT/infra/floci/ecs/deploy-ecs-workers.sh" --env production --desired 1 > "$STATE/ecs-deploy.log" 2>&1
er=$?; grep -E '\[FAIL\]|Summary' "$STATE/ecs-deploy.log" | sed 's/^ */  /'
[ "$er" -eq 0 ] || die "ECS deploy failed - log: $STATE/ecs-deploy.log" 1
ok "3 ECS services deployed with images $AIMG / $EIMG"
sweep_orphans floci-up
exact=no
for i in $(seq 1 24); do
  a="$(count_service_containers article-outbox-worker)"; c="$(count_service_containers editorial-article-consumer)"; p="$(count_service_containers editorial-publication-worker)"
  [ "$a$c$p" = 111 ] && { exact=yes; break; }
  [ "$a" -gt 1 ] || [ "$c" -gt 1 ] || [ "$p" -gt 1 ] && sweep_orphans floci-up >/dev/null
  sleep 5
done
[ "$exact" = yes ] && ok "exactly 1 running container per worker service (orphans swept)" || die "worker containers not exactly 1/1/1 (article $a, consumer $c, publication $p)" 1
started=0
for i in $(seq 1 18); do
  started=0
  for n in $(ecs_containers | awk '{print $1}'); do
    docker logs "$n" 2>&1 | grep -qE 'outbox scheduler started|Event Consumer started|publication event publisher started' && started=$((started+1))
  done
  [ "$started" -eq 3 ] && break; sleep 5
done
[ "$started" -eq 3 ] && ok "all 3 workers logged their start-up line" || die "only $started/3 workers started (docker logs <container>)" 1
# Database reachability (Neon over TLS from this network): the outbox worker logs a completed
# poll; the publication worker logs "worker error" when it cannot query. Some networks block 5432.
dbok=no
for i in $(seq 1 12); do
  aw="$(ecs_containers | awk '{print $1}' | grep -- '-article-outbox-worker$')"; pw="$(ecs_containers | awk '{print $1}' | grep -- '-editorial-publication-worker$')"
  if docker logs --since 2m "$aw" 2>&1 | grep -qE 'No pending events|Event published'; then
    docker logs --since 30s "$pw" 2>&1 | grep -q 'worker error' || { dbok=yes; break; }
  fi
  sleep 5
done
[ "$dbok" = yes ] && ok "workers query the database (outbox poll completed, no publication worker errors)" \
  || bad "workers cannot reach the database - is outbound TCP 5432 blocked on this network? (docker logs $aw)"

step "8. Dedicated examiner tunnel"
if ! $TUNNEL; then warn "--no-tunnel: production cannot reach this host"
elif [ ! -f "$STATE/tunnel.env" ]; then warn "bundle has no tunnel token: production cannot reach this host"; TUNNEL=false
else
  if running "$TUNNEL_C"; then ok "$TUNNEL_C already running"
  elif docker inspect "$TUNNEL_C" >/dev/null 2>&1; then docker start "$TUNNEL_C" >/dev/null && ok "$TUNNEL_C started" || die "cloudflared start failed" 1
  else
    docker run -d --name "$TUNNEL_C" --network "$NET" --restart no --label supporthub.role=examiner-tunnel --label "supporthub.project=$PROJECT" \
      --env-file "$(np "$STATE/tunnel.env")" "$CLOUDFLARED_IMAGE" tunnel --no-autoupdate run >/dev/null || die "cloudflared start failed" 1
    ok "$TUNNEL_C created (outbound only, no published port)"
  fi
  conn=0; for i in $(seq 1 30); do conn="$(docker logs "$TUNNEL_C" 2>&1 | grep -c 'Registered tunnel connection')"; [ "$conn" -ge 1 ] && break; sleep 2; done
  [ "$conn" -ge 1 ] && ok "tunnel connected to Cloudflare ($conn connection(s) registered)" || die "tunnel did not connect (docker logs $TUNNEL_C)" 1
fi

ROUTED=false
step "9. Production routing"
if $TUNNEL && probe; then
  for i in $(seq 1 12); do probe; [ "$PROBE_ORIGIN:$PROBE_HOST" = "reachable:$HOST_ID" ] && break; sleep 5; done
  if [ "$PROBE_ORIGIN:$PROBE_HOST" = "reachable:$HOST_ID" ]; then ROUTED=true; ok "gateway -> Workers VPC -> examiner tunnel -> THIS Floci ($HOST_ID)"
  else warn "gateway does not route here yet (origin: ${PROBE_ORIGIN:-?}, host: ${PROBE_HOST:-none}). HANDOVER PENDING: the owner points the VPC service at tunnel $(json_get "$STATE/manifest.json" examiner_tunnel_id)"; fi
elif $TUNNEL; then warn "origin probe unavailable - routing is checked by the end-to-end test only"
fi

if $E2E && $TUNNEL; then
  step "10. End-to-end: public site -> Vercel Search API -> gateway -> this Floci (DynamoDB)"
  term="examprobe-$(node -e 'process.stdout.write(require("crypto").randomBytes(4).toString("hex"))')"
  code="$(curl -s -o /dev/null -w '%{http_code}' -m 30 "${SITE%/}/api/public/articles?q=$term")"
  [ "$code" = 200 ] && ok "search via ${SITE%/} returned 200" || bad "search via ${SITE%/} returned $code"
  found=no
  for i in $(seq 1 12); do
    sleep 5
    # The Search API flushes its counters on the next request (serverless); nudge it.
    curl -s -o /dev/null -m 20 "${SITE%/}/api/public/articles?q=examprobe-flush" || true
    n="$(A dynamodb get-item --table-name supporthub-search-counters --key "{\"pk\":{\"S\":\"TERM#$term\"}}" --query 'Item.searches.N' --output text 2>/dev/null | tr -d '\r')"
    case "$n" in [1-9]*) found=yes; break ;; esac
  done
  if [ "$found" = yes ]; then ROUTED=true; ok "counter TERM#$term arrived in THIS Floci's DynamoDB - full production path verified"
  else bad "counter for $term did not arrive within 60 s (the gateway routes elsewhere or Floci is unreachable)"; fi
fi

step "Summary ($(( $(date +%s) - T0 )) s)"
printf 'STARTED_AT=%s\nHOST_ID=%s\nBUNDLE_ID=%s\nPORT=%s\n' "$(date -u +%FT%TZ)" "$HOST_ID" "$BID" "$PORT" > "$STATE/status.env"
echo "  Floci $FLOCI_C (127.0.0.1:$PORT) | workers 3/3 | tunnel $($TUNNEL && echo on || echo off) | routed: $ROUTED"
echo "  status: bash infra/floci/examiner/status-examiner.sh --project $PROJECT --port $PORT"
echo "  stop:   bash infra/floci/examiner/stop-examiner.sh --project $PROJECT --port $PORT"
[ "$FAIL" -eq 0 ] || exit 1
if $TUNNEL && ! $ROUTED; then exit 5; fi
exit 0
