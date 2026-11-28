#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - EXAMINER status (read-only; changes nothing).
#   bash infra/floci/examiner/status-examiner.sh [--project supporthub-exam] [--port 4566] [--verify]
# --verify also runs the full AWS readiness checks (verify-aws.sh).
# Exit 0 when Floci, 3 workers (1 each) and the tunnel are up.
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
P=supporthub-exam; PORT=4566; VERIFY=false
while [ $# -gt 0 ]; do case "$1" in --project) P="$2"; shift 2 ;; --port) PORT="$2"; shift 2 ;; --verify) VERIFY=true; shift ;; -h|--help) sed -n 2,7p "$0"; exit 0 ;; *) die "unknown option $1" 2 ;; esac; done
project_vars "$P"

step "Examiner host $PROJECT"
[ -f "$STATE/status.env" ] && info "last start: $(sed -n 's/^STARTED_AT=//p' "$STATE/status.env") host $(sed -n 's/^HOST_ID=//p' "$STATE/status.env") bundle $(sed -n 's/^BUNDLE_ID=//p' "$STATE/status.env")"
docker volume inspect "$VOL" >/dev/null 2>&1 && ok "volume $VOL (bundle $(docker volume inspect -f '{{index .Labels "supporthub.bundle"}}' "$VOL"))" || bad "volume $VOL missing"
if running "$FLOCI_C"; then ok "Floci $FLOCI_C $(health "$FLOCI_C") on $(docker port "$FLOCI_C" 4566 | tr '\n' ' ')"
else bad "Floci $FLOCI_C not running"; fi
if running "$FLOCI_C"; then
  # shellcheck disable=SC2086
  A ecs describe-services --cluster "$CLUSTER" --services $ECS_SERVICES --query 'services[].[serviceName,desiredCount,runningCount]' --output text 2>/dev/null | tr -d '\r' | sed 's/^/  ecs: /'
  info "queue $PROD_QUEUE visible/in-flight/delayed: $(queue_depth "$PROD_QUEUE") ; DLQ: $(queue_depth "$PROD_QUEUE-dlq")"
fi
for s in $ECS_SERVICES; do
  n="$(count_service_containers "$s")"
  [ "$n" = 1 ] && ok "worker $s: 1 container" || bad "worker $s: $n containers"
done
if running "$TUNNEL_C"; then ok "tunnel $TUNNEL_C running ($(docker logs "$TUNNEL_C" 2>&1 | grep -c 'Registered tunnel connection') connection registrations logged)"
else bad "tunnel $TUNNEL_C not running"; fi
if $VERIFY && running "$FLOCI_C"; then bash "$EX_DIR/verify-aws.sh" --project "$PROJECT" --port "$PORT" | tail -1 | sed 's/^/  /'; fi
echo "status: $PASS ok, $FAIL problems"
[ "$FAIL" -eq 0 ]
