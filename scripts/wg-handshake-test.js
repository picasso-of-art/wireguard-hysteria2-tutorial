// 最小 WireGuard 握手客户端（用于验证服务器可达性 / 密钥正确性）
// 用法: node wg-handshake-test.js <client.conf> [timeout_ms]
const crypto = require('crypto');
const dgram = require('dgram');
const fs = require('fs');

const confPath = process.argv[2];
const timeoutMs = parseInt(process.argv[3] || '8000', 10);
const text = fs.readFileSync(confPath, 'utf8');

function field(name) {
  const m = text.match(new RegExp('^' + name + '\\s*=\\s*(.+)$', 'm'));
  return m ? m[1].trim() : null;
}

const cliPriv = Buffer.from(field('PrivateKey'), 'base64');
const pskB64 = field('PresharedKey');
const psk = pskB64 ? Buffer.from(pskB64, 'base64') : null;
const srvPub = Buffer.from(field('PublicKey'), 'base64');
const [host, portStr] = field('Endpoint').split(':');
const port = parseInt(portStr, 10);

// ---------- BLAKE2s（含 keyed 模式，mac1 必须用它） ----------
const IV = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
const SIGMA = [
  [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
  [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
  [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
  [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
  [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
  [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
  [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
  [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
  [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
  [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
];
const rotr = (x, n) => (x >>> n) | (x << (32 - n));

function G(v, a, b, c, d, x, y) {
  v[a] = (v[a] + v[b] + x) | 0;
  v[d] = rotr(v[d] ^ v[a], 16);
  v[c] = (v[c] + v[d]) | 0;
  v[b] = rotr(v[b] ^ v[c], 12);
  v[a] = (v[a] + v[b] + y) | 0;
  v[d] = rotr(v[d] ^ v[a], 8);
  v[c] = (v[c] + v[d]) | 0;
  v[b] = rotr(v[b] ^ v[c], 7);
}

function compress(h, block, t, last) {
  const m = [];
  for (let i = 0; i < 16; i++) m[i] = block.readUInt32LE(i * 4);
  const v = new Array(16);
  for (let i = 0; i < 8; i++) { v[i] = h[i]; v[i + 8] = IV[i]; }
  v[12] = (v[12] ^ (t % 0x100000000)) | 0;
  v[13] = (v[13] ^ Math.floor(t / 0x100000000)) | 0;
  if (last) v[14] = ~v[14];
  for (let r = 0; r < 10; r++) {
    const s = SIGMA[r];
    G(v, 0, 4, 8, 12, m[s[0]], m[s[1]]);
    G(v, 1, 5, 9, 13, m[s[2]], m[s[3]]);
    G(v, 2, 6, 10, 14, m[s[4]], m[s[5]]);
    G(v, 3, 7, 11, 15, m[s[6]], m[s[7]]);
    G(v, 0, 5, 10, 15, m[s[8]], m[s[9]]);
    G(v, 1, 6, 11, 12, m[s[10]], m[s[11]]);
    G(v, 2, 7, 8, 13, m[s[12]], m[s[13]]);
    G(v, 3, 4, 9, 14, m[s[14]], m[s[15]]);
  }
  for (let i = 0; i < 8; i++) h[i] = (h[i] ^ v[i] ^ v[i + 8]) | 0;
}

function blake2s(data, key, outlen) {
  outlen = outlen || 32;
  const h = IV.slice();
  h[0] = (h[0] ^ (0x01010000 ^ ((key ? key.length : 0) << 8) ^ outlen)) | 0;
  let t = 0;
  if (key) {
    const kb = Buffer.alloc(64);
    key.copy(kb);
    t += 64;
    compress(h, kb, t, false);
  }
  let off = 0;
  while (data.length - off > 64) {
    t += 64;
    compress(h, data.subarray(off, off + 64), t, false);
    off += 64;
  }
  const last = Buffer.alloc(64);
  const rem = data.length - off;
  data.copy(last, 0, off, data.length);
  t += rem;
  compress(h, last, t, true);
  const out = Buffer.alloc(32);
  for (let i = 0; i < 8; i++) out.writeUInt32LE(h[i] >>> 0, i * 4);
  return out.subarray(0, outlen);
}

// 自检：BLAKE2s-256("") 应当等于已知值
const emptyVec = blake2s(Buffer.alloc(0)).toString('hex');
if (emptyVec !== '69217a3079908094e11121d042354a7c1f55b6482ca1a51e1b250dfd1ed0eef9') {
  console.error('BLAKE2s 自检失败:', emptyVec);
  process.exit(9);
}

// ---------- X25519 / AEAD ----------
const DER_PRIV = Buffer.from('302e020100300506032b656e04220420', 'hex');
const DER_PUB = Buffer.from('302a300506032b656e032100', 'hex');
const privFromRaw = (raw) => crypto.createPrivateKey({ key: Buffer.concat([DER_PRIV, raw]), format: 'der', type: 'pkcs8' });
const pubFromRaw = (raw) => crypto.createPublicKey({ key: Buffer.concat([DER_PUB, raw]), format: 'der', type: 'spki' });
const x25519 = (a, b) => crypto.diffieHellman({ privateKey: privFromRaw(a), publicKey: pubFromRaw(b) });
function pubOf(privRaw) {
  const spki = crypto.createPublicKey(privFromRaw(privRaw)).export({ format: 'der', type: 'spki' });
  return spki.subarray(spki.length - 32);
}
const hmac = (key, data) => crypto.createHmac('blake2s256', key).update(data).digest();
function kdf(key, input, n) {
  const t = hmac(key, input);
  const out = [];
  let prev = Buffer.alloc(0);
  for (let i = 1; i <= n; i++) {
    prev = hmac(t, Buffer.concat([prev, Buffer.from([i])]));
    out.push(prev);
  }
  return out;
}
function nonceOf(counter) {
  const n = Buffer.alloc(12);
  n.writeBigUInt64LE(BigInt(counter), 4); // WG: 前 4 字节 0，后 8 字节小端计数
  return n;
}
function aeadEnc(key, counter, pt, aad) {
  const ci = crypto.createCipheriv('chacha20-poly1305', key, nonceOf(counter), { authTagLength: 16 });
  ci.setAAD(aad);
  return Buffer.concat([ci.update(pt), ci.final(), ci.getAuthTag()]);
}
function aeadDec(key, counter, data, aad) {
  const d = crypto.createDecipheriv('chacha20-poly1305', key, nonceOf(counter), { authTagLength: 16 });
  d.setAAD(aad);
  d.setAuthTag(data.subarray(data.length - 16));
  return Buffer.concat([d.update(data.subarray(0, data.length - 16)), d.final()]);
}
function tai64n() {
  const b = Buffer.alloc(12);
  const now = BigInt(Date.now());
  b.writeBigUInt64BE((now / 1000n) + 0x400000000000000an, 0);
  b.writeUInt32BE(Number(now % 1000n) * 1000000, 8);
  return b;
}

const CONSTRUCTION = Buffer.from('Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s');
const IDENTIFIER = Buffer.from('WireGuard v1 zx2c4 Jason@zx2c4.com');

console.log('client pubkey =', pubOf(cliPriv).toString('base64'));
console.log('psk           =', psk ? '有' : '无');

let ck = blake2s(CONSTRUCTION);
let h = blake2s(Buffer.concat([ck, IDENTIFIER]));
h = blake2s(Buffer.concat([h, srvPub]));

const eph = crypto.generateKeyPairSync('x25519');
const ephPriv = eph.privateKey.export({ format: 'der', type: 'pkcs8' }).subarray(-32);
const ephPub = eph.publicKey.export({ format: 'der', type: 'spki' }).subarray(-32);

ck = kdf(ck, ephPub, 1)[0];
h = blake2s(Buffer.concat([h, ephPub]));
let r = kdf(ck, x25519(ephPriv, srvPub), 2);
ck = r[0];
let key = r[1];
const encStatic = aeadEnc(key, 0, pubOf(cliPriv), h);
h = blake2s(Buffer.concat([h, encStatic]));
r = kdf(ck, x25519(cliPriv, srvPub), 2);
ck = r[0];
key = r[1];
const encTs = aeadEnc(key, 0, tai64n(), h);
h = blake2s(Buffer.concat([h, encTs]));

const senderIndex = crypto.randomBytes(4);
const msg = Buffer.alloc(148);
msg.writeUInt32LE(1, 0);
senderIndex.copy(msg, 4);
ephPub.copy(msg, 8);
encStatic.copy(msg, 40);
encTs.copy(msg, 88);
const mac1Key = blake2s(Buffer.concat([Buffer.from('mac1----'), srvPub]));
blake2s(msg.subarray(0, 116), mac1Key, 16).copy(msg, 116); // mac2 留 0

const sock = dgram.createSocket('udp4');
let done = false;
const t0 = Date.now();

sock.on('message', (data) => {
  if (done) return;
  console.log(`<= ${data.length} bytes (${Date.now() - t0} ms)`);
  if (data.length === 64) { console.log('收到 Cookie Reply'); return; }
  if (data.length !== 92 || data.readUInt32LE(0) !== 2) { console.log('非握手响应'); return; }
  done = true;
  const respEph = data.subarray(12, 44);
  const encNothing = data.subarray(44, 60);
  try {
    let hh = blake2s(Buffer.concat([h, respEph]));
    let rr = kdf(ck, respEph, 1);
    let cc = rr[0];
    rr = kdf(cc, x25519(ephPriv, respEph), 2);
    cc = rr[0]; let kk = rr[1];
    rr = kdf(cc, x25519(cliPriv, respEph), 2);
    cc = rr[0]; kk = rr[1];
    if (psk) {
      const k3 = kdf(cc, psk, 3);
      cc = k3[0];
      const tau = k3[1];
      kk = k3[2];
      hh = blake2s(Buffer.concat([hh, tau]));
    }
    aeadDec(kk, 0, encNothing, hh);
    console.log('*** 握手响应解密成功：PSK 与密钥对完全正确 ***');
    const keys = kdf(cc, Buffer.alloc(0), 2);
    const ka = Buffer.alloc(32);
    ka.writeUInt32LE(4, 0);
    data.subarray(4, 8).copy(ka, 4);
    aeadEnc(keys[0], 0, Buffer.alloc(0), Buffer.alloc(0)).copy(ka, 16);
    sock.send(ka, 0, ka.length, port, host, () => console.log('已发送 keepalive'));
    setTimeout(() => { console.log('RESULT=OK'); sock.close(); process.exit(0); }, 1500);
  } catch (e) {
    console.log('响应解密失败:', e.message);
    console.log('RESULT=DECRYPT_FAIL');
    sock.close();
    process.exit(1);
  }
});

sock.send(msg, 0, msg.length, port, host, (err) => {
  if (err) { console.log('发送失败:', err.message); process.exit(3); }
  console.log(`=> 已发送 148 字节握手请求到 ${host}:${port}`);
});
setTimeout(() => {
  if (done) return;
  done = true;
  console.log('RESULT=TIMEOUT 未收到响应');
  sock.close();
  process.exit(4);
}, timeoutMs);
