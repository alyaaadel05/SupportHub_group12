#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - OWNER side: quiesce the active Floci host and export an
# encrypted examiner bundle. The source is left STOPPED (single active host).
#
#   # production laptop host (supporthub-floci / floci_floci-data / supporthub-cloudflared):
#   SUPPORTHUB_EXPORT_APPROVED=true bash infra/floci/examiner/export-bundle.sh --source production \
#       --keys-dir <dir with the 5 *.aws.env files> --tunnel-env <examiner tunnel cloudflared.env> \
#       --probe-env <probe.env: GATEWAY_URL + ORIGIN_PROBE_TOKEN>
#   # a host started by start-examiner.sh (hand back / isolated test):
#   bash infra/floci/examiner/export-bundle.sh --source-project supporthub-exam --port 4566 ...
#   add --dry-run to run only the read-only preflight.
#
# Order (no event lost, no double processing):
#   1. scale the Article outbox worker to 0  -> new events stay 'pending' in Neon (durable outbox)
#   2. wait until the production queue is 0 visible / 0 in-flight / 0 delayed (consumer finishes)
#   3. scale the two Editorial workers to 0, wait until Floci reports no RUNNING task
#   4. stop cloudflared, set restart=no on Floci + cloudflared, record the handover marker
#   5. stop Floci, snapshot the volume read-only (the source volume is never modified)
#   6. sanitize a TEMPORARY copy (no Docker socket, loopback only): delete the excluded
#      secrets and any old host marker; verify they are gone from the data files
#   7. inner archive = manifest + floci-data.tgz + 5 component key files + tunnel.env + probe.env
#      -> AES-256-GCM bundle (bundle-crypt.mjs) + .sha256 + separate passphrase file
# All plaintext work files are deleted by exact name. Nothing existing is deleted.
# Exit: 0 ok, 1 step failed, 2 usage/prerequisite, 3 refused by a safety check.
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
SRC=""; SRC_PROJECT=""; PORT=""; KEYS=""; TUNNEL_ENV=""; PROBE_ENV=""; OUT=""; DRY=false; NO_TUNNEL=false
EXCLUDE="${SUPPORTHUB_EXCLUDED_SECRETS:-$EXCLUDED_SECRETS_DEFAULT}"
# Tunnels whose token must never travel in a bundle (the production laptop tunnel).
FORBIDDEN_TUNNELS="${SUPPORTHUB_FORBIDDEN_TUNNEL_IDS:-695b37ba-6ed6-439c-bd6d-2ec9e1b8db12}"
DRAIN_TIMEOUT="${SUPPORTHUB_DRAIN_TIMEOUT:-600}"
while [ $# -gt 0 ]; do
  case "$1" in
    --source) SRC="$2"; shift 2 ;;
    --source-project) SRC_PROJECT="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --keys-dir) KEYS="$2"; shift 2 ;;
    --tunnel-env) TUNNEL_ENV="$2"; shift 2 ;;
    --no-tunnel) NO_TUNNEL=true; shift ;;
    --probe-env) PROBE_ENV="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --dry-run) DRY=true; shift ;;
    -h|--help) sed -n 2,28p "$0"; exit 0 ;;
    *) die "unknown option $1" 2 ;;
  esac
done
if [ "$SRC" = production ]; then
  project_vars owner-production   # private work folder only; the resource names are the laptop's:
  FLOCI_C=supporthub-floci; NET=floci_default; VOL=floci_floci-data; TUNNEL_C=supporthub-cloudflared; PORT="${PORT:-4566}"
  $DRY || [ "${SUPPORTHUB_EXPORT_APPROVED:-false}" = true ] || die "exporting production stops the production workers: set SUPPORTHUB_EXPORT_APPROVED=true after approval (or --dry-run)" 3
elif [ -n "$SRC_PROJECT" ]; then
  project_vars "$SRC_PROJECT"; PORT="${PORT:-4566}"; KEYS="${KEYS:-$GEN}"
else die "--source production or --source-project NAME required" 2; fi
OWNER_STATE="$(np "${SUPPORTHUB_EXAMINER_HOME:-$HOME/.supporthub-examiner}/owner")"
OUT="$(np "${OUT:-${SUPPORTHUB_EXAMINER_HOME:-$HOME/.supporthub-examiner}/bundles}")"
ensure_state

step "1. Preflight (read-only)"
for c in docker aws node tar; do command -v "$c" >/dev/null 2>&1 || die "$c is required" 2; done
docker info >/dev/null 2>&1 || die "Docker is not running" 2
docker inspect "$FLOCI_C" >/dev/null 2>&1 || die "source Floci $FLOCI_C not found" 2
docker volume inspect "$VOL" >/dev/null 2>&1 || die "source volume $VOL not found" 2
[ "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{.Name}}{{end}}{{end}}' "$FLOCI_C")" = "$VOL" ] || die "$FLOCI_C does not mount $VOL at /app/data" 3
running "$FLOCI_C" || die "source Floci $FLOCI_C is not running - start it (workers may be idle) so the queues can be checked" 2
docker port "$FLOCI_C" 4566 2>/dev/null | grep -q ":$PORT\$" || die "port $PORT does not belong to $FLOCI_C" 3
ok "source $FLOCI_C (volume $VOL, network $NET, port $PORT)"
[ -n "$KEYS" ] && [ -d "$KEYS" ] || die "--keys-dir required" 2
for k in article editorial vercel-article vercel-search vercel-identity; do
  grep -q '^AWS_ACCESS_KEY_ID=.' "$KEYS/$k.aws.env" 2>/dev/null && grep -q '^AWS_SECRET_ACCESS_KEY=.' "$KEYS/$k.aws.env" || die "key file $k.aws.env missing or incomplete in $KEYS" 2
  AK "$KEYS/$k.aws.env" sts get-caller-identity >/dev/null 2>&1 || die "$k.aws.env is not a valid key on $FLOCI_C" 3
done
ok "5 component key files valid on the source"
if $NO_TUNNEL; then warn "--no-tunnel: bundle without examiner tunnel token (isolated tests only)"
else
  [ -f "$TUNNEL_ENV" ] || die "--tunnel-env <examiner cloudflared.env> required (or --no-tunnel)" 2
  TID="$(node "$EX_DIR/bundle-crypt.mjs" tunnel-id "$(np "$TUNNEL_ENV")")" || die "tunnel env invalid" 3
  for f in $FORBIDDEN_TUNNELS; do [ "$TID" != "$f" ] || die "refusing: $TUNNEL_ENV is the PRODUCTION tunnel token - create a dedicated examiner tunnel" 3; done
  ok "examiner tunnel token is a dedicated tunnel ($TID), not a forbidden one"
fi
if [ -n "$PROBE_ENV" ]; then
  grep -q '^GATEWAY_URL=https://' "$PROBE_ENV" && grep -qE '^ORIGIN_PROBE_TOKEN=.{32,}' "$PROBE_ENV" || die "probe env needs GATEWAY_URL=https://... and ORIGIN_PROBE_TOKEN (>= 32 chars)" 2
  ok "probe env present (gateway URL + dedicated probe token)"
else warn "no --probe-env: the examiner start will require a manual handover confirmation"; fi
info "ECS: $(A ecs describe-services --cluster "$CLUSTER" --services $ECS_SERVICES --query 'services[].[serviceName,desiredCount,runningCount]' --output text 2>/dev/null | tr -d '\r' | tr '\t\n' ': ')"
info "queue $PROD_QUEUE: $(queue_depth "$PROD_QUEUE") ; DLQ: $(queue_depth "$PROD_QUEUE-dlq")"
info "cloudflared $TUNNEL_C: $(docker inspect -f '{{.State.Status}}' "$TUNNEL_C" 2>/dev/null || echo absent)"
if $DRY; then echo; echo "dry-run: nothing changed"; exit 0; fi

acquire_lock; trap release_lock EXIT
BUNDLE_ID="shb-$(date -u +%Y%m%dT%H%M%SZ)-$(node -e 'process.stdout.write(require("crypto").randomBytes(3).toString("hex"))')"

step "2. Quiesce workers (outbox first, then drain, then consumers)"
A ecs update-service --cluster "$CLUSTER" --service article-outbox-worker --desired-count 0 >/dev/null 2>&1 && ok "article-outbox-worker desiredCount=0" || die "cannot scale article-outbox-worker" 1
drained=no; t=0
while [ "$t" -lt "$DRAIN_TIMEOUT" ]; do d="$(queue_depth "$PROD_QUEUE")"; [ "$d" = "0/0/0" ] && { drained=yes; break; }; sleep 5; t=$((t+5)); done
if [ "$drained" != yes ]; then
  A ecs update-service --cluster "$CLUSTER" --service article-outbox-worker --desired-count 1 >/dev/null 2>&1
  die "queue $PROD_QUEUE not drained in ${DRAIN_TIMEOUT}s (now $d); outbox worker scaled back to 1, nothing else changed" 1
fi
ok "queue $PROD_QUEUE drained (0/0/0); DLQ $(queue_depth "$PROD_QUEUE-dlq") travels in the bundle for review"
for s in editorial-article-consumer editorial-publication-worker; do
  A ecs update-service --cluster "$CLUSTER" --service "$s" --desired-count 0 >/dev/null 2>&1 && ok "$s desiredCount=0" || die "cannot scale $s" 1
done
wait_ecs_zero 36 && ok "Floci reports 0 desired / 0 running / no RUNNING task" || die "ECS tasks still running after 3 min - export stopped, source left running" 1
for i in $(seq 1 12); do [ -z "$(ecs_containers)" ] && break; sleep 5; done
[ -z "$(ecs_containers)" ] && ok "no ECS worker container left on $NET" || { sweep_orphans floci-down; [ -z "$(ecs_containers)" ] || die "worker containers still running on $NET" 1; }
for i in $(seq 1 12); do [ -z "$(docker ps -q --filter "network=$NET" --filter label=io.floci.service=lambda)" ] && break; sleep 5; done
[ -z "$(docker ps -q --filter "network=$NET" --filter label=io.floci.service=lambda)" ] && ok "no Lambda invocation container running" || warn "a Lambda container is still running (its invocation finishes on its own)"

step "3. Stop the tunnel, pin restart=no, record the handover"
if docker inspect "$TUNNEL_C" >/dev/null 2>&1; then
  pol="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$TUNNEL_C")"
  docker update --restart=no "$TUNNEL_C" >/dev/null && docker stop -t 20 "$TUNNEL_C" >/dev/null && ok "$TUNNEL_C stopped (restart policy was $pol, now no)" || die "cannot stop $TUNNEL_C" 1
else pol=absent; info "no $TUNNEL_C container"; fi
fpol="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$FLOCI_C")"
mkdir -p -- "$OWNER_STATE" && chmod 700 -- "$OWNER_STATE"
printf 'BUNDLE_ID=%s\nSOURCE_CONTAINER=%s\nSOURCE_VOLUME=%s\nFLOCI_RESTART=%s\nTUNNEL_CONTAINER=%s\nTUNNEL_RESTART=%s\nAT=%s\n' \
  "$BUNDLE_ID" "$FLOCI_C" "$VOL" "$fpol" "$TUNNEL_C" "$pol" "$(date -u +%FT%TZ)" > "$OWNER_STATE/handed-over-$FLOCI_C.env"
ok "handover marker $OWNER_STATE/handed-over-$FLOCI_C.env (start-supporthub.sh refuses production while it exists)"
docker update --restart=no "$FLOCI_C" >/dev/null && docker stop -t 30 "$FLOCI_C" >/dev/null && ok "$FLOCI_C stopped (restart policy was $fpol, now no)" || die "cannot stop $FLOCI_C" 1

step "4. Snapshot (read-only) + sanitize a temporary copy"
WORK="$STATE/export-$BUNDLE_ID"; mkdir -p -- "$WORK/inner/keys" && chmod -R 700 -- "$WORK"
WFILES="inner/floci-data.tgz inner/manifest.json inner/tunnel.env inner/probe.env inner/keys/article.aws.env inner/keys/editorial.aws.env inner/keys/vercel-article.aws.env inner/keys/vercel-search.aws.env inner/keys/vercel-identity.aws.env raw.tgz inner.tar"
cleanup_work() {
  local f; for f in $WFILES; do [ -f "$WORK/$f" ] && rm -f -- "$WORK/$f"; done
  rmdir -- "$WORK/inner/keys" "$WORK/inner" "$WORK" 2>/dev/null || true
  [ -n "${TMPC:-}" ] && docker inspect "$TMPC" >/dev/null 2>&1 && [ "$(docker inspect -f '{{index .Config.Labels "supporthub.temp"}}' "$TMPC")" = "$BUNDLE_ID" ] && docker rm -f "$TMPC" >/dev/null 2>&1
  [ -n "${TMPV:-}" ] && [ "$(docker volume inspect -f '{{index .Labels "supporthub.temp"}}' "$TMPV" 2>/dev/null)" = "$BUNDLE_ID" ] && docker volume rm "$TMPV" >/dev/null 2>&1
  release_lock
}
trap cleanup_work EXIT
docker run --rm -v "$VOL:/data:ro" "$HELPER_IMAGE" tar -C /data -czf - . > "$WORK/raw.tgz" || die "snapshot failed" 1
ok "snapshot of $VOL ($(du -k "$WORK/raw.tgz" | cut -f1) KB compressed; source volume mounted read-only)"
TMPV="supporthub-sanitize-$BUNDLE_ID"; TMPC="supporthub-sanitize-$BUNDLE_ID"
docker volume create --label "supporthub.temp=$BUNDLE_ID" "$TMPV" >/dev/null || die "temp volume failed" 1
docker run --rm -i -v "$TMPV:/data" "$HELPER_IMAGE" tar -C /data -xzf - < "$WORK/raw.tgz" || die "temp restore failed" 1
rm -f -- "$WORK/raw.tgz"
SPORT="$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
# No Docker socket: this copy can never start ECS tasks or Lambda containers.
docker run -d --name "$TMPC" --label "supporthub.temp=$BUNDLE_ID" -p "127.0.0.1:$SPORT:4566" -v "$TMPV:/app/data" \
  -e FLOCI_STORAGE_MODE=persistent -e FLOCI_STORAGE_PERSISTENT_PATH=/app/data -e FLOCI_SERVICES_IAM_ENFORCEMENT_ENABLED=true \
  "$FLOCI_IMAGE" >/dev/null || die "temporary sanitizer Floci failed" 1
wait_healthy "$TMPC" 90 || die "temporary sanitizer Floci not healthy" 1
SAVEPORT="$PORT"; PORT="$SPORT"
for s in $EXCLUDE; do
  if A secretsmanager describe-secret --secret-id "$s" >/dev/null 2>&1; then
    A secretsmanager delete-secret --secret-id "$s" --force-delete-without-recovery >/dev/null 2>&1 && ok "excluded secret $s removed from the copy" || die "cannot remove $s" 1
  else ok "excluded secret $s not present"; fi
done
if A s3api head-bucket --bucket "$MARKER_BUCKET" >/dev/null 2>&1; then
  A s3api delete-object --bucket "$MARKER_BUCKET" --key "$MARKER_KEY" >/dev/null 2>&1; ok "old host marker removed from the copy"
fi
# Inventory (names and counts only) for the manifest.
INV="$(
  printf '{"secrets":%s,' "$(A secretsmanager list-secrets --query 'SecretList[].Name' --output json)"
  printf '"iam_users":%s,' "$(A iam list-users --query 'Users[].UserName' --output json)"
  printf '"queues":%s,' "$(A sqs list-queues --query 'QueueUrls' --output json)"
  printf '"tables":%s,' "$(A dynamodb list-tables --query TableNames --output json)"
  printf '"buckets":%s,' "$(A s3api list-buckets --query 'Buckets[].Name' --output json)"
  printf '"topics":%s,' "$(A sns list-topics --query 'Topics[].TopicArn' --output json)"
  printf '"functions":%s,' "$(A lambda list-functions --query 'Functions[].FunctionName' --output json)"
  printf '"ecs_services":%s,' "$(A ecs describe-services --cluster "$CLUSTER" --services $ECS_SERVICES --query 'services[].{name:serviceName,desired:desiredCount}' --output json)"
  printf '"dlq_depth":"%s","queue_depth":"%s"}' "$(queue_depth "$PROD_QUEUE-dlq")" "$(queue_depth "$PROD_QUEUE")"
)"
PORT="$SAVEPORT"
docker stop -t 30 "$TMPC" >/dev/null || die "cannot stop sanitizer" 1
left="$(docker run --rm -v "$TMPV:/data:ro" "$HELPER_IMAGE" sh -c 'for s in "$@"; do grep -rlF "\"$s\"" /data --include=*.json >/dev/null 2>&1 && echo "$s"; done; true' sh $EXCLUDE)"
[ -z "$left" ] && ok "excluded secrets absent from every data file" || die "excluded secret still present in data files: $left" 1
docker run --rm -v "$TMPV:/data:ro" "$HELPER_IMAGE" tar -C /data -czf - . > "$WORK/inner/floci-data.tgz" || die "sanitized snapshot failed" 1
docker rm -f "$TMPC" >/dev/null; docker volume rm "$TMPV" >/dev/null; TMPC=""; TMPV=""
ok "sanitized data archive ($(du -k "$WORK/inner/floci-data.tgz" | cut -f1) KB); temporary copy deleted"

step "5. Encrypted bundle"
for k in article editorial vercel-article vercel-search vercel-identity; do grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)=' "$KEYS/$k.aws.env" | tr -d '\r' > "$WORK/inner/keys/$k.aws.env"; done
$NO_TUNNEL || grep '^TUNNEL_TOKEN=' "$TUNNEL_ENV" | tr -d '\r' > "$WORK/inner/tunnel.env"
[ -n "$PROBE_ENV" ] && grep -E '^(GATEWAY_URL|ORIGIN_PROBE_TOKEN)=' "$PROBE_ENV" | tr -d '\r' > "$WORK/inner/probe.env"
DATA_SHA="$(sha256_of "$WORK/inner/floci-data.tgz")"
GIT_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
KEYIDS="$(for k in article editorial vercel-article vercel-search vercel-identity; do id="$(sed -n 's/^AWS_ACCESS_KEY_ID=//p' "$KEYS/$k.aws.env" | tr -d '\r')"; printf '"%s":"%s…%s",' "$k" "${id:0:4}" "${id: -4}"; done)"
INV="$INV" node -e '
const [out,id,sha,img,git,src,tid,keys,excl,tun,probe]=process.argv.slice(1);
const m={bundle_id:id,format:1,created_at:new Date().toISOString(),git_commit:git,floci_image:img,data_sha256:sha,
 source:{container:src,state:"stopped: ECS desired 0, no running task, queue drained, cloudflared stopped, restart=no"},
 examiner_tunnel_id:tid||null,includes:{floci_data:true,component_keys:Object.fromEntries(keys.replace(/,$/,"").split(",").map(s=>s.split(":").map(x=>x.replace(/"/g,"")))),tunnel_token:tun==="1",probe_token:probe==="1"},
 excluded_secrets:excl.split(" ").filter(Boolean),inventory:JSON.parse(process.env.INV)};
require("fs").writeFileSync(out,JSON.stringify(m,null,2),{mode:0o600});' \
  "$(np "$WORK/inner/manifest.json")" "$BUNDLE_ID" "$DATA_SHA" "$FLOCI_IMAGE" "$GIT_SHA" "$FLOCI_C" "${TID:-}" "$KEYIDS" "$EXCLUDE" \
  "$($NO_TUNNEL && echo 0 || echo 1)" "$([ -n "$PROBE_ENV" ] && echo 1 || echo 0)" || die "manifest failed" 1
(cd "$WORK/inner" && tar -cf ../inner.tar manifest.json floci-data.tgz keys $([ -f tunnel.env ] && echo tunnel.env) $([ -f probe.env ] && echo probe.env)) || die "inner archive failed" 1
mkdir -p -- "$OUT" && chmod 700 -- "$OUT"
B="$OUT/$BUNDLE_ID.shxb"; PF="$OUT/$BUNDLE_ID.passphrase"
umask 077
[ -n "${SUPPORTHUB_BUNDLE_PASSPHRASE:-}" ] || SUPPORTHUB_BUNDLE_PASSPHRASE="$(node "$EX_DIR/bundle-crypt.mjs" genpass)"
export SUPPORTHUB_BUNDLE_PASSPHRASE
printf '%s\n' "$SUPPORTHUB_BUNDLE_PASSPHRASE" > "$PF"
node "$EX_DIR/bundle-crypt.mjs" encrypt "$(np "$WORK/inner.tar")" "$(np "$B")" || die "encryption failed" 1
node "$EX_DIR/bundle-crypt.mjs" sum-write "$(np "$B")" || die "checksum failed" 1
unset SUPPORTHUB_BUNDLE_PASSPHRASE
ok "bundle $B ($(du -k "$B" | cut -f1) KB)"
ok "checksum $B.sha256"
ok "passphrase $PF (owner-only; deliver through a DIFFERENT channel than the bundle)"
echo
echo "Bundle id: $BUNDLE_ID   Source $FLOCI_C is STOPPED and will not auto-start."
echo "Next: deliver bundle + .sha256, then the passphrase separately; run handover.sh when the examiner is ready."
echo "Rollback before the handover: bash infra/floci/examiner/handover.sh --reclaim-source $FLOCI_C"
