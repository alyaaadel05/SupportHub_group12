// SupportHub Group 12 - unit check of the gateway origin probe (/__gateway/origin).
// Runs the REAL Worker code (infra/cloudflare/floci-gateway/src/index.js) in Node with a fake
// Workers VPC binding. No network, no secrets: throwaway random tokens.
//
//   node tests/integration/floci-gateway-origin-probe-check.mjs
import path from "node:path";
import crypto from "node:crypto";
import { fileURLToPath, pathToFileURL } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const { handle } = await import(pathToFileURL(path.join(ROOT, "infra/cloudflare/floci-gateway/src/index.js")).href);
const TOKEN = crypto.randomBytes(24).toString("hex");
let pass = 0, fail = 0;
const check = (n, ok, d = "") => { ok ? pass++ : fail++; console.log(`${ok ? "PASS" : "FAIL"} | ${n}${d ? " | " + d : ""}`); };
const seen = [];
const vpc = behaviour => ({ fetch: async req => { seen.push({ url: req.url, method: req.method, headers: [...req.headers.keys()] }); return behaviour(req); } });
const base = { GATEWAY_CLIENT_ID: "id.gw", GATEWAY_CLIENT_SECRET: crypto.randomBytes(32).toString("hex"), ALLOWED_ACCESS_KEY_IDS: "AKIDEXAMPLE" };
const probe = (env, { token = TOKEN, method = "GET", path: p = "/__gateway/origin", headers = {} } = {}) =>
  handle(new Request("https://gw.example" + p, { method, headers: { ...(token ? { "x-origin-probe-token": token } : {}), ...headers } }), env);
const body = async r => { try { return JSON.parse(await r.text()); } catch { return null; } };

const marker = JSON.stringify({ host_id: "exam-1234abcd", role: "examiner", bundle_id: "b-20261128", extra: "ignored", secret: "x" });
const okEnv = { ...base, ORIGIN_PROBE_TOKEN: TOKEN, FLOCI: vpc(() => new Response(marker, { status: 200 })) };

let r = await probe({ ...base, FLOCI: vpc(() => new Response("x")) });
check("route disabled (404) while ORIGIN_PROBE_TOKEN is unset", r.status === 404);
r = await probe({ ...base, ORIGIN_PROBE_TOKEN: "short", FLOCI: vpc(() => new Response("x")) });
check("route disabled (404) for a token shorter than 32 characters", r.status === 404);
r = await probe(okEnv, { token: "" });
check("no probe token -> 403", r.status === 403);
r = await probe(okEnv, { token: TOKEN.slice(0, -1) + (TOKEN.endsWith("a") ? "b" : "a") });
check("wrong probe token -> 403", r.status === 403);
r = await probe(okEnv, { token: base.GATEWAY_CLIENT_SECRET });
check("gateway client secret is NOT accepted as probe token", r.status === 403);

seen.length = 0;
r = await probe(okEnv, { path: "/__gateway/origin?x=/../secretsmanager", headers: { authorization: "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261128/us-east-1/s3/aws4_request", "x-extra": "1" } });
const b = await body(r);
check("reachable origin -> 200 with host id/role/bundle id", r.status === 200 && b?.origin === "reachable" && b.host_id === "exam-1234abcd" && b.role === "examiner" && b.bundle_id === "b-20261128", JSON.stringify(b));
check("only whitelisted marker fields are returned", b && !("extra" in b) && !("secret" in b));
check("response is no-store", r.headers.get("cache-control") === "no-store");
check("probe fetches only the fixed marker path with GET", seen.length === 1 && seen[0].method === "GET" && new URL(seen[0].url).pathname === "/supporthub-host-marker/host-id.json" && new URL(seen[0].url).search === "", JSON.stringify(seen[0]?.url));
check("caller headers (Authorization, token, extras) are not forwarded", seen.length === 1 && !seen[0].headers.some(h => ["authorization", "x-origin-probe-token", "x-extra"].includes(h)), seen[0]?.headers.join(","));

r = await probe({ ...okEnv, FLOCI: vpc(() => { throw new Error("no tunnel"); }) });
check("binding throws -> unreachable", (await body(r))?.origin === "unreachable");
r = await probe({ ...okEnv, FLOCI: vpc(() => new Response("bad gateway", { status: 502 })) });
check("VPC 5xx -> unreachable", (await body(r))?.origin === "unreachable");
r = await probe({ ...okEnv, FLOCI: vpc(() => new Response("<Error>NoSuchBucket</Error>", { status: 404 })) });
let x = await body(r);
check("origin without marker -> reachable, host_id null", x?.origin === "reachable" && x.host_id === null, JSON.stringify(x));
r = await probe({ ...okEnv, FLOCI: vpc(() => new Response(JSON.stringify({ host_id: "<script>alert(1)</script>" }), { status: 200 })) });
x = await body(r);
check("unsafe marker value is dropped", x?.origin === "reachable" && x.host_id === null);

r = await probe(okEnv, { method: "POST" });
check("POST /__gateway/origin is not the probe (falls through to auth -> 403)", r.status === 403);
r = await handle(new Request("https://gw.example/__gateway/health"), okEnv);
check("health route unchanged", r.status === 200 && (await body(r))?.status === "ok");
seen.length = 0;
r = await handle(new Request("https://gw.example/supporthub-host-marker/host-id.json"), okEnv);
check("direct unsigned marker read through the gateway still refused", r.status === 403 && seen.length === 0);

console.log(`Summary: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
