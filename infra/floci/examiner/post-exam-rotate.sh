#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - OWNER side, AFTER the exam: revoke everything the bundle carried.
# Default --plan is read-only. Key steps change only the Floci you point it at.
#
#   bash infra/floci/examiner/post-exam-rotate.sh --plan [--container supporthub-floci --port 4566]
#   SUPPORTHUB_ROTATE_APPROVED=true bash ... --create-new-keys --keys-dir <current key files>
#   SUPPORTHUB_ROTATE_APPROVED=true bash ... --retire-old-keys
#
# --create-new-keys  for each of the 5 component users: one NEW access key (old key kept,
#                    so nothing breaks); new key files -> <owner state>/rotated/*.aws.env (600);
#                    the gateway allow-list with the new key ids -> rotated/gateway-allowlist.env
# --retire-old-keys  deletes the OLD key ids recorded by --create-new-keys - only after you have
#                    switched Vercel, the gateway secrets and the ECS task secrets to the new keys.
# Users that already hold 2 keys (AWS/Floci limit) must first drop their unused key: the plan
# lists them; deleting a key is never automatic here.
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
MODE=plan; FLOCI_C=supporthub-floci; PORT=4566; KEYS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --plan) MODE=plan; shift ;; --create-new-keys) MODE=create; shift ;; --retire-old-keys) MODE=retire; shift ;;
    --container) FLOCI_C="$2"; shift 2 ;; --port) PORT="$2"; shift 2 ;; --keys-dir) KEYS="$2"; shift 2 ;;
    -h|--help) sed -n 2,18p "$0"; exit 0 ;; *) die "unknown option $1" 2 ;;
  esac
done
OWNER_STATE="$(np "${SUPPORTHUB_EXAMINER_HOME:-$HOME/.supporthub-examiner}/owner")"; ROT="$OWNER_STATE/rotated"
running "$FLOCI_C" || die "$FLOCI_C is not running" 2
docker port "$FLOCI_C" 4566 2>/dev/null | grep -q ":$PORT\$" || die "port $PORT does not belong to $FLOCI_C" 3
USERS="article:supporthub-prod-article-publisher editorial:supporthub-prod-editorial-consumer vercel-article:supporthub-article-service vercel-search:search-analytics-service vercel-identity:supporthub-identity-service"
mask() { printf '%s…%s' "${1:0:4}" "${1: -4}"; }

case "$MODE" in
plan)
  step "Floci IAM keys on $FLOCI_C (ids masked)"
  for spec in $USERS; do
    u="${spec#*:}"; ids="$(A iam list-access-keys --user-name "$u" --query 'AccessKeyMetadata[].AccessKeyId' --output text 2>/dev/null | tr -d '\r')"
    n="$(echo $ids | wc -w | tr -d ' ')"; m=""; for i in $ids; do m="$m $(mask "$i")"; done
    info "$u: $n key(s):$m$([ "$n" -ge 2 ] && echo '  <- at the 2-key limit: delete its UNUSED key before --create-new-keys')"
  done
  cat <<'EOF'

  Everything the examiner bundle contained, and how it is revoked:
   1. Examiner tunnel token        -> handover.sh --rollback, then handover.sh --delete-tunnel <id>
   2. Origin probe token           -> npx wrangler secret put ORIGIN_PROBE_TOKEN (new value) or delete it
   3. 5 Floci IAM keys             -> --create-new-keys, switch consumers, --retire-old-keys:
        Vercel (Article, Search, Identity): AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY, redeploy
        gateway Worker secrets: ALLOWED_ACCESS_KEY_IDS and KEY_SERVICE_RULES (rotated/gateway-allowlist.env)
        ECS workers: copy rotated/article.aws.env + editorial.aws.env into the production GEN folder and run
          SUPPORTHUB_PRODUCTION_APPROVED=true bash infra/floci/start-supporthub.sh --env production --start-workers
          (deploy-ecs-workers.sh updates supporthub/ecs/*-worker-credentials when the key id differs)
   4. Neon restricted roles        -> Neon console: reset passwords of supporthub_article_app and
        supporthub_editorial_app; prepare-production-env.sh; SUPPORTHUB_UPDATE_SECRETS=true re-init
   5. SERVICE_SHARED_SECRET (HMAC) -> new value in Vercel (all services that verify it) + production.env,
        SUPPORTHUB_UPDATE_SECRETS=true re-init, redeploy the workers
   6. Ask the examiner to run:  bash infra/floci/examiner/stop-examiner.sh, then delete the bundle,
        the passphrase, the volume supporthub-exam-floci-data and ~/.supporthub-examiner/supporthub-exam
EOF
  ;;
create)
  [ "${SUPPORTHUB_ROTATE_APPROVED:-false}" = true ] || die "set SUPPORTHUB_ROTATE_APPROVED=true after approval" 3
  [ -d "$KEYS" ] || die "--keys-dir <folder with the current 5 key files> required" 2
  [ -f "$ROT/old-keys.env" ] && die "a rotation is already in progress ($ROT/old-keys.env) - finish it with --retire-old-keys" 3
  mkdir -p -- "$ROT" && chmod 700 -- "$ROT"; umask 077
  : > "$ROT/old-keys.env.part"; allow=""
  for spec in $USERS; do
    k="${spec%%:*}"; u="${spec#*:}"
    old="$(sed -n 's/^AWS_ACCESS_KEY_ID=//p' "$KEYS/$k.aws.env" | tr -d '\r')"; [ -n "$old" ] || die "no current key in $KEYS/$k.aws.env" 2
    A iam list-access-keys --user-name "$u" --query 'AccessKeyMetadata[].AccessKeyId' --output text | grep -q "$old" || die "$k key $(mask "$old") does not belong to $u" 3
    pair="$(A iam create-access-key --user-name "$u" --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text 2>&1)" || die "$u: cannot create a key ($(echo "$pair" | grep -oE 'LimitExceeded' || echo error)) - see --plan" 1
    printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$(echo "$pair" | awk '{print $1}')" "$(echo "$pair" | awk '{print $2}')" > "$ROT/$k.aws.env"
    AK "$ROT/$k.aws.env" sts get-caller-identity >/dev/null 2>&1 || die "new $k key not accepted" 1
    printf '%s=%s:%s\n' "$k" "$u" "$old" >> "$ROT/old-keys.env.part"
    case "$k" in vercel-*) allow="$allow,$(echo "$pair" | awk '{print $1}')" ;; esac
    ok "$u: new key $(mask "$(echo "$pair" | awk '{print $1}')") (old $(mask "$old") still active)"; unset pair
  done
  mv -f -- "$ROT/old-keys.env.part" "$ROT/old-keys.env"
  printf 'ALLOWED_ACCESS_KEY_IDS=%s\n# KEY_SERVICE_RULES: replace each old Vercel key id with its new id (old ids in old-keys.env)\n' "${allow#,}" > "$ROT/gateway-allowlist.env"
  ok "new key files and gateway allow-list in $ROT (never commit; values not printed)"
  ;;
retire)
  [ "${SUPPORTHUB_ROTATE_APPROVED:-false}" = true ] || die "set SUPPORTHUB_ROTATE_APPROVED=true after approval" 3
  [ -f "$ROT/old-keys.env" ] || die "nothing to retire ($ROT/old-keys.env missing)" 2
  while IFS='=' read -r k rest; do
    [ -n "$k" ] || continue; u="${rest%%:*}"; old="${rest#*:}"
    AK "$ROT/$k.aws.env" sts get-caller-identity >/dev/null 2>&1 || die "new $k key not working - not retiring anything" 1
    A iam delete-access-key --user-name "$u" --access-key-id "$old" >/dev/null 2>&1 && ok "$u: old key $(mask "$old") deleted" || bad "$u: old key delete failed"
  done < "$ROT/old-keys.env"
  [ "$FAIL" -eq 0 ] && mv -f -- "$ROT/old-keys.env" "$ROT/old-keys.retired-$(date -u +%Y%m%dT%H%M%SZ)"
  ;;
esac
[ "$FAIL" -eq 0 ]
