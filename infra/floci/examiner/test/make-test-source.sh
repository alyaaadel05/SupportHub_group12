#!/usr/bin/env bash
# =====================================================================
# SupportHub Group 12 - ISOLATED TEST ONLY: build a production-shaped "source host"
# that stands in for the owner's laptop Floci, so export -> restore -> start can be
# rehearsed without touching production:
#   Floci            supporthub-examsrc-floci   127.0.0.1:4569, network supporthub-examsrc-net
#   Postgres (TLS)   supporthub-examsrc-postgres (alias "postgres"; stands in for Neon)
#   AWS layer        remote-init-aws.sh (same S3/SQS+DLQ/SNS/DynamoDB/Secrets/IAM/Lambda as production)
#   ECS workers      deploy-ecs-workers.sh --env production against THIS Floci (Article URL -> .invalid)
# Throwaway credentials are generated into infra/floci/.generated/examsrc (git-ignored).
#   bash infra/floci/examiner/test/make-test-source.sh
# =====================================================================
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../common.sh"
PORT="${SRC_PORT:-4569}"; project_vars supporthub-examsrc; ensure_state
GREL=infra/floci/.generated/examsrc; G="$ROOT/$GREL"; PG=supporthub-examsrc-postgres
cd "$ROOT" || exit 2
[ "$PORT" != 4566 ] || die "the test source must not use 4566" 3
mkdir -p -- "$G/certs" && chmod 700 -- "$G"
umask 077

step "Throwaway TLS CA + server certificate for the stand-in database"
if [ ! -f "$G/certs/server.crt" ]; then
  C="$(np "$G/certs")"   # native path: openssl is a native binary on Windows
  openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=supporthub-examsrc-test-ca" -keyout "$C/ca.key" -out "$C/ca.crt" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes -subj "/CN=postgres" -keyout "$C/server.key" -out "$C/server.csr" >/dev/null 2>&1 || die "openssl CA failed" 1
  printf 'subjectAltName=DNS:postgres\n' > "$G/certs/san.ext"
  openssl x509 -req -in "$C/server.csr" -CA "$C/ca.crt" -CAkey "$C/ca.key" -CAcreateserial -days 30 -extfile "$C/san.ext" -out "$C/server.crt" >/dev/null 2>&1
  [ -f "$G/certs/db-password" ] || node -e 'process.stdout.write(require("crypto").randomBytes(18).toString("hex"))' > "$G/certs/db-password"
fi
[ -f "$G/certs/server.crt" ] || die "server certificate not created" 1
ok "certificates in $GREL/certs"
PW="$(cat "$G/certs/db-password")"

step "Floci (test source) + network"
docker volume inspect "$VOL" >/dev/null 2>&1 || docker volume create --label supporthub.project=supporthub-examsrc --label supporthub.bundle=test-source "$VOL" >/dev/null
EXAM_PROJECT=supporthub-examsrc EXAM_PORT="$PORT" EXAM_FLOCI_IMAGE="$FLOCI_IMAGE" docker compose -f "$(np "$EX_DIR/docker-compose.examiner.yml")" up -d >/dev/null 2>&1 || die "test source Floci failed" 1
wait_healthy "$FLOCI_C" 90 || die "test source Floci unhealthy" 1
ok "$FLOCI_C on 127.0.0.1:$PORT"

step "Stand-in Postgres (TLS, schema + migrations)"
if ! docker inspect "$PG" >/dev/null 2>&1; then
  docker run -d --name "$PG" --network "$NET" --network-alias postgres --label supporthub.project=supporthub-examsrc \
    -e POSTGRES_USER=supporthub -e POSTGRES_DB=supporthub -e POSTGRES_PASSWORD="$PW" \
    -v "$(np "$G/certs"):/certs-src:ro" --entrypoint sh postgres:16-alpine -c \
    'mkdir -p /run/pg && cp /certs-src/server.crt /certs-src/server.key /run/pg/ && chown -R postgres:postgres /run/pg && chmod 600 /run/pg/server.key && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/run/pg/server.crt -c ssl_key_file=/run/pg/server.key' >/dev/null || die "postgres failed" 1
  for i in $(seq 1 30); do docker exec "$PG" pg_isready -U supporthub >/dev/null 2>&1 && break; sleep 2; done
  sleep 3
  for f in infra/floci/db/00-core-schema.sql services/article-service/migrations/*.sql services/editorial-service/migrations/0*.sql services/search-analytics-service/migrations/*.sql infra/floci/db/90-seed-categories.sql; do
    docker exec -i "$PG" psql -q -v ON_ERROR_STOP=0 -U supporthub -d supporthub < "$f" >/dev/null 2>&1 || warn "migration $f reported errors"
  done
fi
docker start "$PG" >/dev/null 2>&1
ok "$PG (alias postgres on $NET)"

step "AWS layer (remote-init-aws.sh, local mode, this Floci only)"
printf 'ARTICLE_DATABASE_URL=postgres://supporthub:%s@postgres:5432/supporthub?sslmode=verify-full\nEDITORIAL_DATABASE_URL=postgres://supporthub:%s@postgres:5432/supporthub?sslmode=verify-full\nSERVICE_SHARED_SECRET=%s\n' \
  "$PW" "$PW" "$(node -e 'process.stdout.write(require("crypto").randomBytes(24).toString("hex"))')" > "$G/production.env"
SUPPORTHUB_UPDATE_SECRETS=true SUPPORTHUB_FLOCI_MODE=local SUPPORTHUB_LOCAL_APPROVED=true SUPPORTHUB_FLOCI_CONTAINER="$FLOCI_C" SUPPORTHUB_NETWORK="$NET" SUPPORTHUB_GEN="$GREL" \
ARTICLE_WORKER_USER=supporthub-prod-article-publisher EDITORIAL_WORKER_USER=supporthub-prod-editorial-consumer \
  bash infra/floci/remote/remote-init-aws.sh > "$STATE/remote-init.log" 2>&1 && ok "remote-init-aws: $(grep -E "[0-9]+ passed" "$STATE/remote-init.log" | tail -1 | sed "s/^ *//")" || { tail -20 "$STATE/remote-init.log"; die "remote-init failed" 1; }
for k in article editorial vercel-article vercel-search vercel-identity; do cp -f -- "$G/$k.aws.env" "$GEN/$k.aws.env"; done

step "Production-like data (backup object, counters, runtime config, secrets that must be excluded)"
A s3api head-bucket --bucket "$MARKER_BUCKET" >/dev/null 2>&1 || { A s3api create-bucket --bucket "$MARKER_BUCKET" >/dev/null; printf '{"host_id":"owner-test-source","role":"owner"}' | A s3 cp - "s3://$MARKER_BUCKET/$MARKER_KEY" >/dev/null; }
printf '{"articleId":1,"version":2,"title":"Test backup"}' | A s3 cp - s3://supporthub-article-backups/articles/1/versions/2.json >/dev/null && ok "S3 backup object articles/1/versions/2.json"
printf 'term,count\nvpn,3\n' | A s3 cp - s3://supporthub-search-analytics-exports/exports/test-export.csv >/dev/null && ok "S3 export object"
for t in vpn password printer; do A dynamodb update-item --table-name supporthub-search-counters --key "{\"pk\":{\"S\":\"TERM#$t\"}}" --update-expression 'ADD searches :n' --expression-attribute-values '{":n":{"N":"3"}}' >/dev/null; done && ok "3 DynamoDB counter items"
A secretsmanager describe-secret --secret-id supporthub/article/runtime-config >/dev/null 2>&1 || A secretsmanager create-secret --name supporthub/article/runtime-config --secret-string '{"feature":"article-backup","enabled":true}' >/dev/null
for s in supporthub/shared/session supporthub/identity/runtime; do
  A secretsmanager describe-secret --secret-id "$s" >/dev/null 2>&1 || A secretsmanager create-secret --name "$s" --secret-string "test-only-$(node -e 'process.stdout.write(require("crypto").randomBytes(12).toString("hex"))')" >/dev/null
done
ok "runtime-config + 2 to-be-excluded test secrets"

step "Worker images + ECS workers on the test source"
docker image inspect supporthub-examsrc-article:test >/dev/null 2>&1 || docker build -q -t supporthub-examsrc-article:test services/article-service >/dev/null || die "article image" 1
docker image inspect supporthub-examsrc-editorial:test >/dev/null 2>&1 || docker build -q -t supporthub-examsrc-editorial:test services/editorial-service >/dev/null || die "editorial image" 1
SUPPORTHUB_PRODUCTION_APPROVED=true SUPPORTHUB_FLOCI_ENDPOINT="http://127.0.0.1:$PORT" SUPPORTHUB_FLOCI_CONTAINER="$FLOCI_C" SUPPORTHUB_GEN="$GREL" \
ARTICLE_IMAGE=supporthub-examsrc-article:test EDITORIAL_IMAGE=supporthub-examsrc-editorial:test ARTICLE_SERVICE_URL=https://article-stub.invalid \
  bash infra/floci/ecs/deploy-ecs-workers.sh --env production --desired 1 > "$STATE/ecs.log" 2>&1 && ok "ECS: $(grep Summary "$STATE/ecs.log")" || { tail -30 "$STATE/ecs.log"; die "ECS deploy failed" 1; }
echo; echo "test source ready: $FLOCI_C (port $PORT), keys in $GEN"
