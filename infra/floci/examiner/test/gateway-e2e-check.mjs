// SupportHub Group 12 - ISOLATED TEST: end-to-end through a deployed TEST gateway Worker.
//   aws CLI (component key, SigV4) -> local proxy (adds the TEST service-token headers, like
//   config/flociAccess.js on Vercel) -> https://<test gateway>.workers.dev -> Workers VPC (test
//   service) -> test tunnel -> examiner Floci. Then reads the item back from the local Floci.
//
//   node infra/floci/examiner/test/gateway-e2e-check.mjs <gateway-test.env> <search key file> <local floci port>
// gateway-test.env: GATEWAY_URL, GATEWAY_CLIENT_ID, GATEWAY_CLIENT_SECRET, ORIGIN_PROBE_TOKEN (test values).
// Prints only PASS/FAIL lines; no secret is printed.
import http from "node:http";
import fs from "node:fs";
import crypto from "node:crypto";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
const run = promisify(execFile); // async: the in-process proxy must keep serving while the CLI runs

const [envFile, keyFile, port] = process.argv.slice(2);
const kv = f => Object.fromEntries(fs.readFileSync(f, "utf8").split(/\r?\n/).filter(l => /^\w+=/.test(l)).map(l => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)]));
const g = kv(envFile), k = kv(keyFile);
let pass = 0, fail = 0;
const check = (n, ok, d = "") => { ok ? pass++ : fail++; console.log(`${ok ? "PASS" : "FAIL"} | ${n}${d ? " | " + d : ""}`); };

const server = http.createServer(async (req, res) => {
  const chunks = []; for await (const c of req) chunks.push(c);
  const headers = { ...req.headers, "cf-access-client-id": g.GATEWAY_CLIENT_ID, "cf-access-client-secret": g.GATEWAY_CLIENT_SECRET };
  delete headers.host; delete headers["content-length"];
  try {
    const r = await fetch(g.GATEWAY_URL.replace(/\/$/, "") + req.url, { method: req.method, headers, body: chunks.length ? Buffer.concat(chunks) : undefined, redirect: "manual" });
    res.writeHead(r.status, Object.fromEntries([...r.headers].filter(([h]) => !["content-encoding", "transfer-encoding", "content-length"].includes(h))));
    res.end(Buffer.from(await r.arrayBuffer()));
  } catch (e) { res.writeHead(599); res.end(String(e.message)); }
});
await new Promise(r => server.listen(0, "127.0.0.1", r));
const PROXY = `http://127.0.0.1:${server.address().port}`;
const aws = async (endpoint, keys, args) => {
  try {
    return { ok: true, out: (await run("aws", ["--endpoint-url", endpoint, "--cli-connect-timeout", "10", "--cli-read-timeout", "40", ...args], { env: { ...process.env, AWS_ACCESS_KEY_ID: keys.AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY: keys.AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN: "", AWS_DEFAULT_REGION: "us-east-1", AWS_PAGER: "" } })).stdout.toString() };
  } catch (e) { return { ok: false, out: String(e.stderr || e.message) }; }
};

// 1. Origin probe with the dedicated probe token
let r = await fetch(g.GATEWAY_URL.replace(/\/$/, "") + "/__gateway/origin", { headers: { "x-origin-probe-token": g.ORIGIN_PROBE_TOKEN } });
let probe = null; try { probe = await r.json(); } catch {}
check("origin probe answers through the deployed test gateway", r.status === 200 && probe?.origin, JSON.stringify(probe));
// 2. Unauthenticated / unsigned requests are still refused at the edge
r = await fetch(g.GATEWAY_URL.replace(/\/$/, "") + "/supporthub-host-marker/host-id.json");
check("direct unsigned read without service token -> 403", r.status === 403, String(r.status));
// 3. Signed DynamoDB write through the gateway lands in THIS Floci
const term = "examprobe-" + crypto.randomBytes(4).toString("hex");
const w = await aws(PROXY, k, ["dynamodb", "update-item", "--table-name", "supporthub-search-counters", "--key", JSON.stringify({ pk: { S: "TERM#" + term } }), "--update-expression", "ADD searches :n", "--expression-attribute-values", JSON.stringify({ ":n": { N: "1" } })]);
check("Search key UpdateItem through gateway -> VPC -> tunnel", w.ok, w.ok ? "" : w.out.split("\n").filter(Boolean).slice(-1)[0]);
const local = await aws(`http://127.0.0.1:${port}`, { AWS_ACCESS_KEY_ID: "test", AWS_SECRET_ACCESS_KEY: "test" }, ["dynamodb", "get-item", "--table-name", "supporthub-search-counters", "--key", JSON.stringify({ pk: { S: "TERM#" + term } }), "--query", "Item.searches.N", "--output", "text"]);
check("the item is in the examiner Floci (local read)", local.ok && local.out.trim() === "1", local.out.trim());
// 4. Gateway still enforces the per-service allow-list for an allowed key
const d = await aws(PROXY, k, ["secretsmanager", "get-secret-value", "--secret-id", "supporthub/article/database"]);
check("Search key -> Secrets Manager refused by the gateway allow-list", !d.ok && /403|Service not allowed|AccessDenied/i.test(d.out));
server.close();
console.log(`Summary: ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
