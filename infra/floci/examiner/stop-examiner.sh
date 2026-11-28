#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - EXAMINER stop. Order: ECS workers to 0 (no orphan left),
# tunnel down, Floci down. The data volume and private state are KEPT, so
# start-examiner.sh resumes with the same data. Nothing is deleted.
#   bash infra/floci/examiner/stop-examiner.sh [--project supporthub-exam] [--port 4566]
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
P=supporthub-exam; PORT=4566
while [ $# -gt 0 ]; do case "$1" in --project) P="$2"; shift 2 ;; --port) PORT="$2"; shift 2 ;; -h|--help) sed -n 2,7p "$0"; exit 0 ;; *) die "unknown option $1" 2 ;; esac; done
project_vars "$P"; ensure_state
acquire_lock; trap release_lock EXIT

step "Stop examiner host $PROJECT"
if running "$FLOCI_C"; then
  for s in $ECS_SERVICES; do
    A ecs update-service --cluster "$CLUSTER" --service "$s" --desired-count 0 >/dev/null 2>&1 && ok "$s desiredCount=0" || warn "$s not scaled (absent?)"
  done
  wait_ecs_zero 24 && ok "Floci reports no running task" || warn "tasks still reported after 2 min"
  for i in $(seq 1 12); do [ -z "$(ecs_containers)" ] && break; sleep 5; done
fi
sweep_orphans floci-down
running "$TUNNEL_C" && { docker stop -t 20 "$TUNNEL_C" >/dev/null && ok "$TUNNEL_C stopped"; } || info "$TUNNEL_C not running"
running "$FLOCI_C" && { docker stop -t 30 "$FLOCI_C" >/dev/null && ok "$FLOCI_C stopped (volume $VOL kept)"; } || info "$FLOCI_C not running"
[ -z "$(ecs_containers)" ] && ok "no worker container running on $NET" || bad "worker containers still running on $NET"
echo "Resume with: bash infra/floci/examiner/start-examiner.sh --project $PROJECT --port $PORT"
[ "$FAIL" -eq 0 ]
