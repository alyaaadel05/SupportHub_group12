#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - real AWS readiness checks against the examiner Floci.
# Every check is an actual API call signed with the component's OWN IAM key
# (IAM enforcement on), not an HTTP health route. Positive probes are reads,
# except one CloudWatch metric (namespace SupportHub/Search) and one SNS publish
# to the identity alerts topic, which are harmless and allowed by policy.
# Negative probes are READ actions that must be denied (they prove IAM is enforced).
#
#   bash infra/floci/examiner/verify-aws.sh [--project supporthub-exam] [--port 4566]
# Exit 0 when every check passed, 1 otherwise.
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
P=supporthub-exam; PORT=4566
while [ $# -gt 0 ]; do case "$1" in --project) P="$2"; shift 2 ;; --port) PORT="$2"; shift 2 ;; *) echo "unknown option $1"; exit 2 ;; esac; done
project_vars "$P"
KA="$GEN/vercel-article.aws.env"; KS="$GEN/vercel-search.aws.env"; KI="$GEN/vercel-identity.aws.env"
KW="$GEN/article.aws.env"; KE="$GEN/editorial.aws.env"
for f in "$KA" "$KS" "$KI" "$KW" "$KE"; do [ -f "$f" ] || die "missing key file $(basename "$f") in $GEN (restore the bundle first)" 2; done
QURL="http://127.0.0.1:$PORT/$ACC/$PROD_QUEUE"
# Output captured first: with pipefail the failing aws exit status would mask the grep result.
denied() { local o; o="$("$@" 2>&1)"; printf '%s' "$o" | grep -qiE 'AccessDenied|not authorized|UnauthorizedOperation|AuthorizationError|Forbidden'; }

step "IAM: every component key is a valid, distinct identity"
ids=""
for k in "$KA" "$KS" "$KI" "$KW" "$KE"; do
  arn="$(AK "$k" sts get-caller-identity --query Arn --output text 2>/dev/null | tr -d '\r')"
  case "$arn" in arn:aws:iam::*:user/*) ok "$(basename "$k" .aws.env) -> ${arn##*/}"; ids="$ids ${arn##*/}" ;; *) bad "$(basename "$k" .aws.env) key rejected by Floci" ;; esac
done
[ "$(echo $ids | tr ' ' '\n' | sort -u | wc -l | tr -d ' ')" = 5 ] && ok "5 distinct IAM users" || bad "component keys are not 5 distinct users"

step "S3 (Article key: backups bucket; Search key: exports prefix)"
first="$(AK "$KA" s3api list-objects-v2 --bucket supporthub-article-backups --max-items 1 --query 'Contents[0].Key' --output text 2>/dev/null | tr -d '\r')"
if [ -n "$first" ]; then ok "Article key lists supporthub-article-backups"; else bad "Article key cannot list supporthub-article-backups"; fi
case "$first" in articles/*) AK "$KA" s3api head-object --bucket supporthub-article-backups --key "$first" >/dev/null 2>&1 && ok "Article key reads a restored backup object" || bad "Article key cannot read $first" ;;
  None|"") warn "no backup object restored yet (bucket empty)" ;; esac
AK "$KS" s3api list-objects-v2 --bucket supporthub-search-analytics-exports --prefix exports/ --max-items 1 >/dev/null 2>&1 && ok "Search key lists exports/" || bad "Search key cannot list exports/"
bpa="$(A s3api get-public-access-block --bucket supporthub-article-backups --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,IgnorePublicAcls,BlockPublicPolicy,RestrictPublicBuckets]' --output text 2>/dev/null | tr -d '\r')"
[ "$(echo "$bpa" | tr '\t' ' ')" = "True True True True" ] && ok "Block Public Access on supporthub-article-backups" || bad "Block Public Access not fully on ($bpa)"

step "DynamoDB (Search key)"
n="$(AK "$KS" dynamodb scan --table-name supporthub-search-counters --select COUNT --query Count --output text 2>/dev/null | tr -d '\r')"
case "$n" in ''|*[!0-9]*) bad "Search key cannot scan supporthub-search-counters" ;; *) ok "Search key scans supporthub-search-counters ($n items restored)" ;; esac

step "SQS (Editorial worker key) - production queue and DLQ"
red="$(AK "$KE" sqs get-queue-attributes --queue-url "$QURL" --attribute-names RedrivePolicy ApproximateNumberOfMessages --query 'Attributes.RedrivePolicy' --output text 2>/dev/null | tr -d '\r')"
echo "$red" | grep -q "$PROD_QUEUE-dlq" && ok "Editorial key reads $PROD_QUEUE (redrive -> DLQ)" || bad "Editorial key cannot read $PROD_QUEUE or redrive missing"
info "depth visible/in-flight/delayed: $(queue_depth "$PROD_QUEUE") ; DLQ: $(queue_depth "$PROD_QUEUE-dlq")"

step "SNS"
A sns list-subscriptions-by-topic --topic-arn "arn:aws:sns:us-east-1:$ACC:supporthub-editorial-publication-events" --query 'Subscriptions[].Endpoint' --output text 2>/dev/null \
  | grep -q "function:supporthub-editorial-publication-outcome" && ok "publication topic -> Lambda subscription" || bad "publication topic has no Lambda subscription"
AK "$KI" sns publish --topic-arn "arn:aws:sns:us-east-1:$ACC:supporthub-identity-security-alerts" --subject readiness-probe \
  --message '{"type":"examiner-readiness-probe"}' --query MessageId --output text >/dev/null 2>&1 && ok "Identity key publishes to security-alerts" || bad "Identity key cannot publish to security-alerts"

step "Lambda + its IAM role"
st="$(A lambda get-function --function-name supporthub-editorial-publication-outcome --query 'Configuration.[State,Runtime,Role]' --output text 2>/dev/null | tr -d '\r')"
echo "$st" | grep -q nodejs && ok "Lambda supporthub-editorial-publication-outcome present ($(echo "$st" | awk '{print $1"/"$2}'))" || bad "Lambda missing"
A iam get-role --role-name supporthub-editorial-publication-outcome-role >/dev/null 2>&1 && ok "Lambda role present" || bad "Lambda role missing"

step "Secrets Manager (each worker reads only its own secrets)"
AK "$KA" secretsmanager get-secret-value --secret-id supporthub/article/runtime-config --query Name --output text >/dev/null 2>&1 && ok "Article API key reads supporthub/article/runtime-config" || bad "Article API key cannot read runtime-config"
AK "$KW" secretsmanager get-secret-value --secret-id supporthub/article/database --query Name --output text >/dev/null 2>&1 && ok "Article worker key reads supporthub/article/database" || bad "Article worker cannot read its DB secret"
for s in supporthub/editorial/database supporthub/shared/service-hmac; do
  AK "$KE" secretsmanager get-secret-value --secret-id "$s" --query Name --output text >/dev/null 2>&1 && ok "Editorial worker key reads $s" || bad "Editorial worker cannot read $s"
done
for s in supporthub/ecs/article-worker-credentials supporthub/ecs/editorial-worker-credentials; do
  A secretsmanager describe-secret --secret-id "$s" >/dev/null 2>&1 && ok "ECS task secret $s present" || bad "ECS task secret $s missing"
done

step "CloudWatch (Search key, own namespace only)"
AK "$KS" cloudwatch put-metric-data --namespace SupportHub/Search --metric-name ExaminerReadinessProbe --value 1 --unit Count >/dev/null 2>&1 \
  && ok "Search key writes a metric in SupportHub/Search" || bad "Search key cannot write metrics"
A cloudwatch list-metrics --namespace SupportHub/Search --metric-name ExaminerReadinessProbe --query 'length(Metrics)' --output text 2>/dev/null | grep -q '^[1-9]' \
  && ok "metric visible through ListMetrics" || bad "metric not listed"

step "IAM enforcement (read actions that MUST be denied)"
denied AK "$KS" secretsmanager get-secret-value --secret-id supporthub/editorial/database && ok "Search key denied the Editorial DB secret" || bad "Search key was NOT denied the Editorial DB secret"
denied AK "$KW" sqs get-queue-attributes --queue-url "$QURL" --attribute-names All && ok "Article worker key denied SQS reads (send-only)" || bad "Article worker key was NOT denied SQS reads"
denied AK "$KI" s3api list-objects-v2 --bucket supporthub-article-backups --max-items 1 && ok "Identity key denied the backups bucket" || bad "Identity key was NOT denied the backups bucket"
A secretsmanager describe-secret --secret-id supporthub/shared/session >/dev/null 2>&1 && warn "supporthub/shared/session is present (should have been excluded from the bundle)" || ok "supporthub/shared/session not present (excluded from bundle)"

echo; echo "verify-aws: $PASS passed, $FAIL failed, $WARN warnings"
[ "$FAIL" -eq 0 ]
