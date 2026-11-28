# Examiner portability — architecture and owner runbook

Goal: the examiner runs the AWS layer (Floci and the 3 ECS workers) on their own laptop behind
the **unchanged** production site (Cloudflare Pages → Vercel → Neon), at zero cost, without the
owner's laptop. Examiner instructions: [EXAMINER.md](EXAMINER.md).

```
browser -> supporthub-group12.pages.dev (Pages Function /api/*) -> Vercel APIs ----------> Neon
                                                       |  SigV4 + service token                 ^
                                                       v                                        |
                 floci-gateway Worker (*.workers.dev): token check, key + service allow-list    |
                                                       |  Workers VPC service "supporthub-floci"|
                                                       v  (bound to ONE tunnel)                 |
          examiner tunnel (dedicated, revocable) -> cloudflared on examiner laptop              |
                                                       v  private Docker network                |
                        Floci 127.0.0.1:4566 ── ECS: article-outbox / editorial-consumer / publication ┘
```

## Design decisions

| Problem | Decision |
|---|---|
| Vercel and `KEY_SERVICE_RULES` pin the current Floci key ids | **No re-keying.** The examiner gets a snapshot of the Floci volume, so key ids, S3 objects, DynamoDB items, queues, the Lambda and the ECS definitions stay identical. |
| Moving that snapshot safely | `export-bundle.sh` creates an AES-256-GCM bundle (scrypt key, header authenticated) plus a SHA-256 file. The passphrase goes in a separate file, delivered through a different channel. Neither is ever in Git. |
| Secrets the examiner doesn't need | `supporthub/shared/session` and `supporthub/identity/runtime` are deleted from a **temporary copy** before packaging. The export checks that their names are absent from every data file. The source volume is mounted read-only and never modified. |
| Tunnel | A **dedicated examiner tunnel**. The production tunnel token is never exported, and the export refuses it by ID. The one routing change is `handover.sh --to-examiner` (Workers VPC service → examiner tunnel). Rollback reverses it, and `--delete-tunnel` revokes the token after the exam. |
| Two hosts processing production | (1) The export stops the source in a lossless order: outbox worker first, then wait for the queue to reach 0/0/0, then the consumers, the tunnel and Floci. It also sets `restart=no` and writes a handover marker that `start-supporthub.sh` honours. (2) The VPC service binds exactly one tunnel. (3) The examiner start runs the **gateway origin probe** before starting any worker, and refuses if any other Floci is still reachable. (4) On each machine, a lock plus a check that no owner or second examiner Floci is running. |
| Duplicate or orphan workers after a restart | Nothing auto-starts (`restart: "no"`). Every start sweeps worker containers on the project network whose task ID Floci no longer lists; with Floci down, all of them count as orphans. It then requires exactly 1/1/1 containers. `stop` scales to 0 before stopping Floci. |
| Readiness | Real API calls signed with each component's own key on 8 services, plus IAM probes that must be denied, the origin probe that identifies the host, and a public-site search whose DynamoDB counter must arrive in *this* Floci. |
| Origin identity | New gateway route `GET /__gateway/origin`, guarded by its own `ORIGIN_PROBE_TOKEN` (dedicated, revocable). It fetches only the fixed, non-secret marker `s3://supporthub-host-marker/host-id.json` and returns `{origin, host_id, role, bundle_id}`. Callers can't choose the path, method, headers or body. |
| Machine-specific paths | All private state is in `$SUPPORTHUB_EXAMINER_HOME` (default `~/.supporthub-examiner/<project>/`, mode 700, refused if it is inside the repo). No `%LOCALAPPDATA%` and no worktree `.generated` paths. Images are pinned by digest. Worker images are built from the checkout. |

## Owner runbook (each production step needs explicit approval)

0. **One-time preparation (Cloudflare; production-adjacent, approval needed):**
   * Create the examiner tunnel: `npx wrangler tunnel create supporthub-floci-examiner`. Save its
     token as `TUNNEL_TOKEN=...` in a private file. The token is shown in the dashboard under
     Networks → Tunnels → the tunnel → Docker command.
   * Deploy the gateway with the origin route and set a new probe secret:
     `npx wrangler secret put ORIGIN_PROBE_TOKEN` (≥ 32 random characters), then `npx wrangler deploy`
     in `infra/cloudflare/floci-gateway`. This leaves the service token, the allow-lists and the
     VPC binding unchanged. Create `probe.env` with `GATEWAY_URL=https://<gateway>.workers.dev`
     and `ORIGIN_PROBE_TOKEN=...`.
1. **Export:** `SUPPORTHUB_EXPORT_APPROVED=true bash infra/floci/examiner/export-bundle.sh --source production --keys-dir <dir with the 5 *.aws.env> --tunnel-env <examiner cloudflared.env> --probe-env <probe.env>`.
   This takes production's AWS layer offline until step 3; the site keeps working, but
   publishing and backups wait.
2. Deliver `shb-*.shxb` + `.sha256`, then the passphrase through another channel. The examiner
   runs `start-examiner.sh`, which exits 5 (handover pending) after all local checks pass.
3. **Handover:** `SUPPORTHUB_HANDOVER_APPROVED=true bash infra/floci/examiner/handover.sh --to-examiner <examiner-tunnel-id>`.
   The examiner then re-runs `start-examiner.sh`: the probe reports their host and the
   end-to-end search passes.
4. **Rollback (any time):** examiner `stop-examiner.sh` → owner `handover.sh --rollback` →
   owner `handover.sh --reclaim-source supporthub-floci`. The owner's volume is in its exact
   state at export time. To bring the examiner's changes back, the examiner runs
   `export-bundle.sh --source-project supporthub-exam`, and the owner restores that with
   `start-examiner.sh` on their own machine.
5. **After the exam:** `handover.sh --delete-tunnel <id>`, then `post-exam-rotate.sh --plan` and its
   steps (5 Floci keys → Vercel and gateway allow-lists, the probe token, Neon role passwords,
   the HMAC secret).

## Files

| File | Side | Purpose |
|---|---|---|
| `start-examiner.sh` / `stop-examiner.sh` / `status-examiner.sh` | examiner | one-command start, stop, read-only status |
| `verify-aws.sh` | both | real per-key AWS readiness checks |
| `export-bundle.sh` | owner (or examiner hand-back) | quiesce, snapshot, sanitize, encrypt |
| `handover.sh` | owner | plan, VPC handover, rollback, reclaim, tunnel deletion |
| `post-exam-rotate.sh` | owner | revocation plan and Floci key rotation |
| `bundle-crypt.mjs` | both | AES-256-GCM/scrypt bundle, checksum, tunnel id |
| `docker-compose.examiner.yml` | examiner | Floci on loopback, pinned digest, `restart: "no"` |
| `test/` | owner | isolated rehearsal (test source, test tunnel/gateway end-to-end) |
