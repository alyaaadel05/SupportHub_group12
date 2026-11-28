# SupportHub Group 12 — running the AWS layer on the examiner's laptop

The website stays at **https://supporthub-group12.pages.dev** (Cloudflare Pages → Vercel APIs →
Neon). Only the AWS layer (Floci: S3, DynamoDB, SQS+DLQ, SNS, Lambda, IAM, Secrets Manager,
CloudWatch, ECS) and the three ECS workers run on your laptop. They join the production site
through a dedicated, revocable Cloudflare Tunnel. Nothing listens on your network: Floci binds
to 127.0.0.1 and the tunnel only makes outbound connections. You don't need the owner's laptop
during the demonstration.

## What you receive (the owner sends these through two different channels)

| Item | Channel | Contains |
|---|---|---|
| `shb-<id>.shxb` + `shb-<id>.shxb.sha256` | file transfer | encrypted bundle (AES-256-GCM, scrypt key) |
| passphrase | a different channel (e.g. read aloud or sent in a separate message) | unlocks the bundle |

The bundle's contents are listed in [What the bundle contains](#what-the-bundle-contains).

## Prerequisites (checked automatically)

* Docker Desktop (Windows/macOS) or Docker Engine + Compose v2 (Linux), running, ≥ 3 GB memory
* bash 3.2+ (macOS/Linux terminal; on Windows use **Git Bash**)
* AWS CLI v2, Node.js 18+, curl, tar, git
* Port **127.0.0.1:4566** free (or pass `--port`)
* Internet access (Docker Hub image pulls, Cloudflare, Neon)

## One-command start

```bash
git clone https://github.com/alyaaadel05/SupportHub_group12.git && cd SupportHub_group12
bash infra/floci/examiner/start-examiner.sh --bundle ~/Downloads/shb-<id>.shxb
```

You'll be asked for the passphrase (input hidden). To run it without a prompt, set
`SUPPORTHUB_BUNDLE_PASSPHRASE` instead. The first start takes about 5–10 minutes (image
pulls and worker builds); later starts take about 1–2 minutes.

The script prints `[PASS]`/`[FAIL]` lines for:

1. prerequisites and the lock (only one start/stop runs at a time)
2. single-host checks on this machine
3. bundle checksum → decryption → manifest checks (data SHA-256 and the pinned Floci image) → volume restore
4. Floci on 127.0.0.1 only, with the Docker socket and the restored volume
5. **real AWS calls**, each signed with that component's own IAM key: S3, DynamoDB, SQS, SNS,
   Lambda, IAM (including probes that must be denied), Secrets Manager and CloudWatch
6. **gateway origin probe**: the script refuses to start any worker while another Floci is
   still connected to the production gateway
7. three ECS workers, exactly one container each (orphans from earlier runs are stopped)
8. the dedicated tunnel
9. the gateway origin probe again, which must now report *this* host
10. an end-to-end search on the public site, checked by confirming the search counter
    arrived in *this* Floci's DynamoDB

Exit code `0` means ready. Exit code `5` means it is running locally but production is not
routed here yet; the owner still has to do the handover, and you just re-run the same command
afterwards.

## Day-to-day

```bash
bash infra/floci/examiner/status-examiner.sh            # read-only; add --verify for the AWS checks
bash infra/floci/examiner/stop-examiner.sh              # workers -> 0, tunnel and Floci stopped, data kept
bash infra/floci/examiner/start-examiner.sh             # resume (no --bundle needed after the first start)
```

After a reboot, a Docker restart or a crash, re-run `start-examiner.sh`. It is idempotent: it
keeps the data, stops leftover worker containers, and ensures there is exactly one worker per
service. Nothing starts automatically, so these checks run every time.

## After the exam

```bash
bash infra/floci/examiner/stop-examiner.sh
docker volume rm supporthub-exam-floci-data
rm -rf ~/.supporthub-examiner/supporthub-exam      # keys, tunnel token, manifest
# delete the .shxb bundle, its .sha256 and the passphrase
```

The owner also revokes everything on their side: the tunnel is deleted, and the keys, the probe
token, the Neon passwords and the HMAC secret are rotated.

## What the bundle contains

| Item | Why it is needed | Revoked after the exam by |
|---|---|---|
| Floci data (S3 backups and exports, DynamoDB counters, SQS queues + DLQ, SNS topics/subscription, Lambda code + config, IAM users/roles/policies/keys, ECS cluster/services/task definitions, CloudWatch metrics/logs) | the AWS layer has to keep the same state | — |
| 5 component IAM key pairs (Article API, Search API, Identity API, Article worker, Editorial worker) | Vercel and the gateway allow-list pin these exact key ids; the readiness checks use them | `post-exam-rotate.sh` |
| Secrets Manager: `supporthub/article/database`, `supporthub/editorial/database` | the workers' **restricted** Neon roles (no owner role) | Neon password reset |
| `supporthub/shared/service-hmac` | Editorial workers sign calls to the Article/Search APIs | HMAC rotation |
| `supporthub/ecs/*-worker-credentials`, `supporthub/article/runtime-config` | ECS task credentials; Article feature flag | key rotation |
| Lambda environment (`DATABASE_URL`, Editorial restricted role) | publication receipts | Neon password reset |
| Examiner tunnel token | connects only the **dedicated examiner tunnel** | tunnel deletion |
| Origin probe token | read-only "which host is connected" probe | Worker secret rotation |

**Not included:** the production tunnel token, the gateway service token, the Neon owner role,
Vercel or Cloudflare account access, `supporthub/shared/session` and `supporthub/identity/runtime`
(both removed from the bundle copy; the export verifies they are gone from every data file).
