# Examiner portability — isolated test evidence (2026-11-28)

These tests ran on the owner's Windows laptop (Git Bash, Docker Desktop 29.9.3, AWS CLI 2.41,
Node 26) in an **isolated** setup. Production (supporthub-floci, its workers and tunnel, the
production VPC service, the gateway Worker, Vercel, Neon) was **not changed**. Production was
only read: `60-*` (export preflight dry run) and `40-*` (handover plan).

| Isolated component | Stands in for |
|---|---|
| `supporthub-examsrc-*` (Floci 127.0.0.1:4569 + TLS Postgres + 3 ECS workers), built by `test/make-test-source.sh` with `remote-init-aws.sh` and `deploy-ecs-workers.sh` | the owner's production laptop host |
| `supporthub-examtest-*` (127.0.0.1:4568) / `supporthub-examfresh-*` (127.0.0.1:4570) | the examiner's laptop |
| test tunnels `supporthub-floci-examtest` (+ `-examtest2`), test VPC service `supporthub-floci-examtest`, test Worker `supporthub-floci-gateway-examtest` (same code as the new gateway, throwaway secrets) | production tunnel, VPC service and gateway |

The test workers used `ARTICLE_SERVICE_URL=https://article-stub.invalid`, so no test traffic
reached Vercel or Neon. Every test credential was generated for this run and has since been
revoked or deleted (see `90-*`).

| # | Scenario | Result |
|---|---|---|
| 01 | export dry run (read-only preflight) | PASS |
| 02 | export refuses the **production** tunnel token (by tunnel id) | refused, exit 3 |
| 03 | production export without `SUPPORTHUB_EXPORT_APPROVED` | refused, exit 3 |
| 04 | export: outbox → drain 0/0/0 → consumers → tunnel → Floci stopped, `restart=no`, marker; sanitized copy (2 secrets removed and verified absent); AES-256-GCM bundle + SHA-256 + separate passphrase | PASS |
| 05 | existing gateway regression with the modified Worker code | 12/12 |
| 06 | new origin-probe route unit test (token, fixed path, no header forwarding, unsafe values dropped) | 17/17 |
| 10 | start while the owner's `supporthub-floci` runs on the same machine | refused, exit 3 |
| 11 | port 4566 in use | refused during prerequisites, exit 2 |
| 12 | tampered bundle | checksum mismatch, exit 3 |
| 13 | wrong passphrase | GCM auth failure, exit 3, no volume created |
| 14 | **source host still connected** to the gateway | origin probe sees `owner-test-source`, exit 3, **0 workers started** |
| 20 | full start (restore, loopback Floci, per-key AWS checks 28/28, origin probe, workers 1/1/1, tunnel, routed to this host) | exit 0 |
| 21 | signed DynamoDB write via deployed test gateway → Workers VPC → tunnel → examiner Floci; gateway allow-list still enforced | 5/5 |
| 22 | status | 6 ok |
| 23 | worker lifecycle: Neon-style outbox row → Article ECS worker → SQS → Editorial ECS consumer | published + received |
| 24 | SNS → restored Lambda container on the examiner host → receipt row | 1 receipt |
| 30 | repeated start (idempotent) | 1/1/1, exit 0 |
| 31 | `docker restart` of Floci | 1/1/1, exit 0 |
| 32 | Floci stopped alone | 1/1/1, exit 0 |
| 33 | stop → status (down) → start; data kept | exit 0, items kept |
| 34 | lock held by a live process | refused, exit 3 |
| 35 | stale lock (dead PID) | taken over, exit 0 |
| 36 | **Floci SIGKILL** (host or Docker crash): 3 orphan workers survive | 3 orphans stopped, then exactly 1/1/1 |
| 40 | handover plan (read-only, production) | production VPC → 695b… unchanged |
| 41 | handover rehearsal on the **test** VPC service: approval / marker / protected-tunnel / still-bound refusals; handover → probe `unreachable`; rollback → probe back to the examiner host; tunnel deleted | PASS |
| 42 | post-exam key rotation on the examtest Floci: new keys, old ones retired (`InvalidClientTokenId`) | PASS |
| 50 | rollback: examiner stop → probe `unreachable` → owner reclaim → source 1/1/1, restart policy restored, probe `owner-test-source` | PASS |
| 52 | second export after rollback (repeat handover) | PASS |
| 53 | **fresh clone** of the branch into a new folder, **empty** private state, new project/port: images built from the clone, DB reachability check, routed to the new host | exit 0 (9 min) |
| 54 | gateway end-to-end against the fresh-clone host | 5/5 |
| 90 | test Worker, test VPC service, test tunnels deleted; test secrets removed; production tunnel/VPC service unchanged | PASS |
| 60 | production export **preflight dry run** (read-only): 5 production key files valid on production Floci, ECS 1/1/1, queue 0/0/0 | PASS, nothing changed |

**Not verified here:** the public-site end-to-end search (step 10 of `start-examiner.sh`) needs
the real handover. Neither a real macOS or Linux machine nor a second physical laptop was tested.
Portability on those is supported by `bash -n` under bash 3.2.57, shellcheck, and a fresh clone
with a fresh state directory on this machine.

## Production gateway deploy (approved 2026-11-28; nothing else changed)

`/__gateway/origin` was deployed to the production Worker `supporthub-floci-gateway` and the
new secret `ORIGIN_PROBE_TOKEN` was set. The VPC binding, service token, `ALLOWED_ACCESS_KEY_IDS`
and `KEY_SERVICE_RULES` are unchanged. Code version `b1b2dc64`, secret version `fd522dd8`;
rollback target `bb4ed228` (`npx wrangler rollback bb4ed228-fd24-4e85-b9a6-7c03d65ca67a`).
The token is stored only in `~/.supporthub-examiner/owner/probe.env` on the owner's laptop.

| # | Check | Result |
|---|---|---|
| 69 | per-key rules before the deploy (baseline) | 11/11 |
| 70 | origin probe: with token → `reachable` (no examiner marker yet); no token / wrong token / POST → 403; health unchanged | PASS |
| 71 | live gateway security suite `tests/integration/floci-gateway-live-check.mjs` after the deploy | 24/24 |
| 72 | per-key rules `tests/integration/floci-gateway-key-rules-live-check.mjs` after the deploy (Article=s3\|secretsmanager\|monitoring, Search=s3\|dynamodb\|monitoring, Identity=sns) | 11/11 |
