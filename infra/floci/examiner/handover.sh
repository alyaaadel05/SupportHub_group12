#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - OWNER side: the ONE authorized production routing change,
# its rollback, and post-exam tunnel deletion. Uses wrangler (pinned) with the
# owner's own Cloudflare login. Default is --plan (read-only).
#
#   bash infra/floci/examiner/handover.sh --plan
#   SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --to-examiner <examiner-tunnel-id>
#   SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --rollback
#   SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --reclaim-source supporthub-floci
#   SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --delete-tunnel <examiner-tunnel-id>
#
# --to-examiner  requires the export marker (export-bundle.sh ran: the source is stopped),
#                records the current tunnel id, then points the Workers VPC service at the
#                examiner tunnel. The gateway Worker, its secrets and Vercel are NOT changed.
# --rollback     points the VPC service back at the recorded tunnel (the examiner should run
#                stop-examiner.sh first; their workers otherwise keep reading Neon).
# --reclaim-source  restarts the owner's stopped source host: restores the restart policies,
#                starts Floci + cloudflared, scales the 3 ECS services to 1, sweeps orphans,
#                removes the handover marker. Refuses while the gateway still reaches the examiner.
# --delete-tunnel  deletes the examiner tunnel (revokes its token). Never the production tunnel.
# Override names with VPC_SERVICE_ID / VPC_SERVICE_NAME / PRODUCTION_TUNNEL_ID.
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
VPC_SERVICE_ID="${VPC_SERVICE_ID:-01a218b2-3ec4-73c2-81e8-f04e33ad2538}"
VPC_SERVICE_NAME="${VPC_SERVICE_NAME:-supporthub-floci}"
PRODUCTION_TUNNEL_ID="${PRODUCTION_TUNNEL_ID:-695b37ba-6ed6-439c-bd6d-2ec9e1b8db12}"
WRANGLER="${WRANGLER:-npx --yes wrangler@4.169.0}"
OWNER_STATE="$(np "${SUPPORTHUB_EXAMINER_HOME:-$HOME/.supporthub-examiner}/owner")"
MODE=plan; ARG=""
case "${1:-}" in
  --plan|"") MODE=plan ;;
  --to-examiner) MODE=to; ARG="${2:-}" ;;
  --rollback) MODE=rollback ;;
  --reclaim-source) MODE=reclaim; ARG="${2:-supporthub-floci}" ;;
  --delete-tunnel) MODE=delete; ARG="${2:-}" ;;
  -h|--help) sed -n 2,24p "$0"; exit 0 ;;
  *) die "unknown option $1" 2 ;;
esac
uuid() { echo "$1" | grep -qE '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'; }
approved() { [ "${SUPPORTHUB_HANDOVER_APPROVED:-false}" = true ] || die "this changes production routing: set SUPPORTHUB_HANDOVER_APPROVED=true after explicit approval" 3; }
current_tunnel() { # full tunnel id currently bound to the VPC service
  $WRANGLER vpc service get "$VPC_SERVICE_ID" 2>/dev/null | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | grep -v "^$VPC_SERVICE_ID\$" | head -1
}
point_to() {
  $WRANGLER vpc service update "$VPC_SERVICE_ID" --name "$VPC_SERVICE_NAME" --type http --tunnel-id "$1" --hostname floci --http-port 4566 >/dev/null 2>&1
}
mkdir -p -- "$OWNER_STATE" && chmod 700 -- "$OWNER_STATE"

case "$MODE" in
plan)
  step "Read-only plan"
  cur="$(current_tunnel)"; info "VPC service $VPC_SERVICE_NAME ($VPC_SERVICE_ID) -> tunnel ${cur:-unknown}"
  $WRANGLER tunnel list 2>/dev/null | grep -E '^│ [0-9a-f]{8}-' | sed 's/^/  /'
  ls "$OWNER_STATE"/handed-over-*.env >/dev/null 2>&1 && info "handover markers: $(ls "$OWNER_STATE"/handed-over-*.env | xargs -n1 basename | tr '\n' ' ')" || info "no handover marker (export-bundle.sh not run)"
  [ -f "$OWNER_STATE/vpc-previous.env" ] && info "recorded previous tunnel: $(sed -n 's/^TUNNEL_ID=//p' "$OWNER_STATE/vpc-previous.env")"
  cat <<EOF

  Sequence (each production step needs your explicit approval):
   1. owner:    SUPPORTHUB_EXPORT_APPROVED=true bash infra/floci/examiner/export-bundle.sh --source production ...
   2. examiner: bash infra/floci/examiner/start-examiner.sh --bundle <file>  (local checks; exits 5 = handover pending)
   3. owner:    SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --to-examiner <examiner-tunnel-id>
   4. examiner: re-run start-examiner.sh -> probe shows the examiner host, end-to-end search passes
   rollback: examiner stop-examiner.sh -> owner --rollback -> owner --reclaim-source supporthub-floci
   after the exam: owner --delete-tunnel <examiner-tunnel-id>, then post-exam-rotate.sh
EOF
  ;;
to)
  approved; uuid "$ARG" || die "--to-examiner <examiner-tunnel-uuid>" 2
  [ "$ARG" != "$PRODUCTION_TUNNEL_ID" ] || die "that is the production tunnel" 3
  ls "$OWNER_STATE"/handed-over-*.env >/dev/null 2>&1 || die "no export marker: run export-bundle.sh first so the source host is stopped" 3
  cur="$(current_tunnel)"; uuid "$cur" || die "cannot read the current VPC service tunnel" 1
  [ "$cur" = "$ARG" ] && { ok "VPC service already points at $ARG"; exit 0; }
  printf 'TUNNEL_ID=%s\nAT=%s\n' "$cur" "$(date -u +%FT%TZ)" > "$OWNER_STATE/vpc-previous.env"
  point_to "$ARG" || die "wrangler vpc service update failed (nothing changed)" 1
  [ "$(current_tunnel)" = "$ARG" ] && ok "VPC service $VPC_SERVICE_NAME now -> examiner tunnel $ARG (previous $cur recorded)" || die "update not confirmed - check with --plan" 1
  ;;
rollback)
  approved
  prev="$(sed -n 's/^TUNNEL_ID=//p' "$OWNER_STATE/vpc-previous.env" 2>/dev/null)"; prev="${prev:-$PRODUCTION_TUNNEL_ID}"
  uuid "$prev" || die "no valid previous tunnel id" 1
  point_to "$prev" || die "wrangler vpc service update failed" 1
  [ "$(current_tunnel)" = "$prev" ] && ok "VPC service $VPC_SERVICE_NAME back -> $prev" || die "rollback not confirmed - check with --plan" 1
  echo "  next: SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --reclaim-source supporthub-floci"
  ;;
reclaim)
  approved
  M="$OWNER_STATE/handed-over-$ARG.env"; [ -f "$M" ] || die "no handover marker for $ARG" 2
  [ "$(current_tunnel)" != "$(sed -n 's/^TUNNEL_ID=//p' "$OWNER_STATE/vpc-previous.env" 2>/dev/null || true)" ] && [ -f "$OWNER_STATE/vpc-previous.env" ] \
    && die "the VPC service still points at the examiner tunnel - run --rollback first" 3
  FLOCI_C="$(sed -n 's/^SOURCE_CONTAINER=//p' "$M")"; TUNNEL_C="$(sed -n 's/^TUNNEL_CONTAINER=//p' "$M")"
  NET="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$FLOCI_C" | awk '{print $1}')"
  PORT="$(docker inspect -f '{{range $p,$b := .HostConfig.PortBindings}}{{(index $b 0).HostPort}}{{end}}' "$FLOCI_C")"
  sweep_orphans floci-down
  docker update --restart="$(sed -n 's/^FLOCI_RESTART=//p' "$M")" "$FLOCI_C" >/dev/null && docker start "$FLOCI_C" >/dev/null || die "cannot start $FLOCI_C" 1
  wait_healthy "$FLOCI_C" 90 || die "$FLOCI_C not healthy" 1
  ok "$FLOCI_C running (restart policy restored)"
  for s in $ECS_SERVICES; do A ecs update-service --cluster "$CLUSTER" --service "$s" --desired-count 1 >/dev/null 2>&1 && ok "$s desiredCount=1" || bad "$s"; done
  sleep 20; sweep_orphans floci-up
  tp="$(sed -n 's/^TUNNEL_RESTART=//p' "$M")"
  if [ "$tp" != absent ] && docker inspect "$TUNNEL_C" >/dev/null 2>&1; then
    docker update --restart="$tp" "$TUNNEL_C" >/dev/null; docker start "$TUNNEL_C" >/dev/null && ok "$TUNNEL_C running"
  fi
  mv -f -- "$M" "$M.reclaimed-$(date -u +%Y%m%dT%H%M%SZ)" && ok "handover marker archived - production start-up allowed again"
  ;;
delete)
  approved; uuid "$ARG" || die "--delete-tunnel <uuid>" 2
  [ "$ARG" != "$PRODUCTION_TUNNEL_ID" ] || die "refusing to delete the production tunnel" 3
  [ "$(current_tunnel)" != "$ARG" ] || die "the VPC service still uses $ARG - run --rollback first" 3
  $WRANGLER tunnel delete "$ARG" --force >/dev/null 2>&1 || $WRANGLER tunnel delete "$ARG" >/dev/null 2>&1 || die "tunnel delete failed" 1
  ok "examiner tunnel $ARG deleted (its token is revoked)"
  ;;
esac
[ "$FAIL" -eq 0 ]
