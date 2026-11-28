// SupportHub Group 12 - LIVE check of the gateway per-key service rules (KEY_SERVICE_RULES).
// For each Vercel component key, sends a request carrying the real access key id in a SigV4
// credential scope with a deliberately INVALID signature, plus the gateway service token:
//   * refused by rule  -> the Worker answers 403 "Service not allowed for this key"
//   * passes the rule  -> forwarded; Floci rejects the fake signature (nothing is executed)
// Expected rules: Article = s3|secretsmanager|monitoring, Search = s3|dynamodb|monitoring, Identity = sns.
// Reads keys + token from the git-ignored production folder; prints no secret.
//
//   SUPPORTHUB_GEN_DIR=<dir with gateway.env and vercel-*.aws.env> node tests/integration/floci-gateway-key-rules-live-check.mjs
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const GEN = process.env.SUPPORTHUB_GEN_DIR || path.join(ROOT, "infra/floci/.generated/production");
const kv = f => Object.fromEntries([...fs.readFileSync(path.join(GEN, f), "utf8").matchAll(/^([A-Z_]+)=(.+)$/gm)].map(m => [m[1], m[2].trim()]));
const gw = kv("gateway.env");
const GW = (process.env.GATEWAY_URL || gw.FLOCI_GATEWAY_URL || "").replace(/\/$/, "");
if (!/^https:\/\/supporthub-floci-gateway\.[a-z0-9-]+\.workers\.dev$/.test(GW)) throw new Error("gateway URL missing");
const id = f => kv(f).AWS_ACCESS_KEY_ID;
const cases = [
  ["Article", "vercel-article.aws.env", { monitoring: true, s3: true, secretsmanager: true, dynamodb: false, sns: false }],
  ["Search", "vercel-search.aws.env", { monitoring: true, dynamodb: true, secretsmanager: false }],
  ["Identity", "vercel-identity.aws.env", { sns: true, s3: false, monitoring: false }]
];
let pass = 0, fail = 0;
console.log(`Per-key rule check ${new Date().toISOString()} - ${GW.replace(/\.[a-z0-9-]+\.workers\.dev/, ".<subdomain>.workers.dev")}`);
const date = new Date().toISOString().replace(/[-:]/g, "").replace(/\.\d+Z$/, "Z");
for (const [name, file, rules] of cases) {
  const akid = id(file);
  for (const [svc, allowed] of Object.entries(rules)) {
    const r = await fetch(GW + "/", {
      method: svc === "s3" ? "GET" : "POST",
      headers: {
        "cf-access-client-id": gw.FLOCI_ACCESS_CLIENT_ID, "cf-access-client-secret": gw.FLOCI_ACCESS_CLIENT_SECRET,
        "x-amz-date": date,
        authorization: `AWS4-HMAC-SHA256 Credential=${akid}/${date.slice(0, 8)}/us-east-1/${svc}/aws4_request, SignedHeaders=host;x-amz-date, Signature=${"0".repeat(64)}`
      },
      body: svc === "s3" ? undefined : ""
    });
    const body = await r.text();
    const refused = r.status === 403 && /not allowed/i.test(body);
    const ok = allowed ? !refused : refused;
    ok ? pass++ : fail++;
    console.log(`${ok ? "PASS" : "FAIL"} | ${(name + " key, " + svc).padEnd(28)} expected ${allowed ? "passes rule" : "refused  "} -> HTTP ${r.status} ${refused ? "refused by rule" : "passed rule (Floci rejects fake signature)"}`);
  }
}
console.log(`Total: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
