#!/usr/bin/env node
// SupportHub Group 12 - examiner bundle encryption (Node.js built-ins only).
//
//   node bundle-crypt.mjs encrypt <plain> <out.shxb>     passphrase from SUPPORTHUB_BUNDLE_PASSPHRASE
//   node bundle-crypt.mjs decrypt <in.shxb> <plain-out>  writes <plain-out> only after the GCM tag verified
//   node bundle-crypt.mjs genpass                        prints a random passphrase (~160 bits)
//   node bundle-crypt.mjs sum-write <file>               writes <file>.sha256 ("<hex>  <basename>")
//   node bundle-crypt.mjs sum-verify <file> <sumfile>    exit 0 when the SHA-256 matches
//   node bundle-crypt.mjs tunnel-id <cloudflared.env>    prints the tunnel UUID inside TUNNEL_TOKEN (not secret)
//
// Format: "SHXB1\n" + header JSON + "\n" + AES-256-GCM ciphertext + 16-byte tag.
// Key = scrypt(passphrase, salt, N=2^17, r=8, p=1). The header is authenticated as AAD.
// The passphrase is read from the environment only (never argv, never printed).
import fs from "node:fs";
import crypto from "node:crypto";
import path from "node:path";
import { pipeline } from "node:stream/promises";

const MAGIC = Buffer.from("SHXB1\n");
const KDF = { N: 2 ** 17, r: 8, p: 1, maxmem: 512 * 1024 * 1024 };
const die = (m, c = 1) => { console.error("bundle-crypt: " + m); process.exit(c); };
const pass = () => {
  const p = process.env.SUPPORTHUB_BUNDLE_PASSPHRASE || "";
  if (p.length < 20) die("SUPPORTHUB_BUNDLE_PASSPHRASE missing or shorter than 20 characters", 2);
  return p;
};
const key = (p, salt) => crypto.scryptSync(p, salt, 32, KDF);

async function encrypt(src, out) {
  const salt = crypto.randomBytes(16), iv = crypto.randomBytes(12);
  const header = Buffer.from(JSON.stringify({ v: 1, alg: "aes-256-gcm", kdf: "scrypt", N: KDF.N, r: KDF.r, p: KDF.p, salt: salt.toString("base64"), iv: iv.toString("base64") }) + "\n");
  const c = crypto.createCipheriv("aes-256-gcm", key(pass(), salt), iv);
  c.setAAD(Buffer.concat([MAGIC, header]));
  const part = out + ".part";
  const w = fs.createWriteStream(part, { mode: 0o600 });
  w.write(MAGIC); w.write(header);
  await pipeline(fs.createReadStream(src), c, w, { end: false }).catch(e => die("encrypt failed: " + e.message));
  await new Promise((res, rej) => w.end(c.getAuthTag(), e => (e ? rej(e) : res())));
  fs.renameSync(part, out);
}

async function decrypt(src, out) {
  const fd = fs.openSync(src, "r");
  const size = fs.fstatSync(fd).size;
  const head = Buffer.alloc(Math.min(size, 4096));
  fs.readSync(fd, head, 0, head.length, 0);
  if (!head.subarray(0, MAGIC.length).equals(MAGIC)) die("not a SupportHub examiner bundle", 3);
  const nl = head.indexOf(0x0a, MAGIC.length);
  if (nl < 0) die("corrupt header", 3);
  const headerBuf = head.subarray(MAGIC.length, nl + 1);
  let h; try { h = JSON.parse(headerBuf.toString()); } catch { die("corrupt header", 3); }
  if (h.alg !== "aes-256-gcm" || h.kdf !== "scrypt") die("unsupported bundle format", 3);
  const start = MAGIC.length + headerBuf.length, tagPos = size - 16;
  if (tagPos <= start) die("bundle truncated", 3);
  const tag = Buffer.alloc(16); fs.readSync(fd, tag, 0, 16, tagPos); fs.closeSync(fd);
  const d = crypto.createDecipheriv("aes-256-gcm", crypto.scryptSync(pass(), Buffer.from(h.salt, "base64"), 32, { N: h.N, r: h.r, p: h.p, maxmem: KDF.maxmem }), Buffer.from(h.iv, "base64"));
  d.setAAD(Buffer.concat([MAGIC, headerBuf])); d.setAuthTag(tag);
  const part = out + ".part";
  try {
    await pipeline(fs.createReadStream(src, { start, end: tagPos - 1 }), d, fs.createWriteStream(part, { mode: 0o600 }));
  } catch {
    try { fs.unlinkSync(part); } catch {}
    die("decryption failed: wrong passphrase or the bundle was modified", 4);
  }
  fs.renameSync(part, out);
}

const sha = f => new Promise((res, rej) => { const x = crypto.createHash("sha256"); fs.createReadStream(f).on("data", b => x.update(b)).on("end", () => res(x.digest("hex"))).on("error", rej); });

const [cmd, a, b] = process.argv.slice(2);
switch (cmd) {
  case "encrypt": if (!a || !b) die("usage: encrypt <plain> <out>", 2); await encrypt(a, b); break;
  case "decrypt": if (!a || !b) die("usage: decrypt <in> <out>", 2); await decrypt(a, b); break;
  case "genpass": {
    const alpha = "abcdefghjkmnpqrstuvwxyz23456789"; // no look-alike characters
    const g = [];
    for (let i = 0; i < 8; i++) { let s = ""; for (let j = 0; j < 5; j++) s += alpha[crypto.randomInt(alpha.length)]; g.push(s); }
    process.stdout.write(g.join("-") + "\n"); break;
  }
  case "sum-write": fs.writeFileSync(a + ".sha256", `${await sha(a)}  ${path.basename(a)}\n`); break;
  case "sum-verify": {
    const want = (fs.readFileSync(b, "utf8").trim().split(/\s+/)[0] || "").toLowerCase();
    if (!/^[0-9a-f]{64}$/.test(want)) die("checksum file malformed", 3);
    if ((await sha(a)) !== want) die("SHA-256 mismatch: the bundle is incomplete or was modified", 3);
    break;
  }
  case "tunnel-id": {
    const t = (fs.readFileSync(a, "utf8").match(/^TUNNEL_TOKEN=(.+)$/m) || [])[1];
    if (!t) die("TUNNEL_TOKEN missing", 3);
    try { const j = JSON.parse(Buffer.from(t.trim(), "base64").toString()); if (!/^[0-9a-f-]{36}$/.test(j.t)) throw 0; process.stdout.write(j.t + "\n"); }
    catch { die("TUNNEL_TOKEN is not a cloudflared tunnel token", 3); }
    break;
  }
  default: die("unknown command", 2);
}
