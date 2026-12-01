const crypto = require('node:crypto');

const OTP_TTL_MS = 5 * 60 * 1000; // 5 minutes
const RESEND_COOLDOWN_MS = 30 * 1000; // 30 seconds
const SEND_WINDOW_MS = 15 * 60 * 1000; // 15 minutes
const MAX_SENDS_PER_EMAIL_WINDOW = 5;
const MAX_SENDS_PER_IP_WINDOW = 15;
const MAX_VERIFY_ATTEMPTS = 5;

// Warm-instance fallback store (used alongside optional Upstash Redis REST)
const memoryStore =
  globalThis.__scanzoOtpMemoryStore ||
  (globalThis.__scanzoOtpMemoryStore = new Map());

function normalizeEmail(email) {
  return String(email || '').trim().toLowerCase();
}

function isValidEmail(email) {
  const clean = normalizeEmail(email);
  if (!clean || clean.length > 254) return false;
  return /^[\w.+-]+@([\w-]+\.)+[\w-]{2,}$/.test(clean);
}

function getClientIp(req) {
  const forwarded = req.headers['x-forwarded-for'];
  if (typeof forwarded === 'string' && forwarded.length > 0) {
    return forwarded.split(',')[0].trim();
  }
  return req.socket?.remoteAddress || 'unknown';
}

function getSigningKey() {
  const explicitSecret = process.env.OTP_SECRET;
  if (explicitSecret && explicitSecret.trim().length >= 16) {
    return crypto.createHash('sha256').update(explicitSecret.trim()).digest();
  }
  const resendKey = process.env.RESEND_API_KEY;
  if (resendKey && resendKey.trim().length > 0) {
    // Derive a dedicated server-only HMAC key when OTP_SECRET is not separately provided
    return crypto
      .createHmac('sha256', 'scanzo-email-otp-key-derivation-v1')
      .update(resendKey.trim())
      .digest();
  }
  return null;
}

// --- Durable Key-Value Store (Upstash Redis REST if configured, else in-memory TTL map) ---

function hasRedis() {
  return Boolean(
    process.env.UPSTASH_REDIS_REST_URL && process.env.UPSTASH_REDIS_REST_TOKEN
  );
}

async function storeGet(key) {
  if (hasRedis()) {
    const url = `${process.env.UPSTASH_REDIS_REST_URL}/get/${encodeURIComponent(key)}`;
    const res = await fetch(url, {
      headers: {
        Authorization: `Bearer ${process.env.UPSTASH_REDIS_REST_TOKEN}`,
      },
    });
    if (res.ok) {
      const data = await res.json();
      return data.result ?? null;
    }
  }
  const entry = memoryStore.get(key);
  if (!entry) return null;
  if (Date.now() > entry.expiresAt) {
    memoryStore.delete(key);
    return null;
  }
  return entry.value;
}

async function storeSet(key, value, ttlMs) {
  const serialized = typeof value === 'string' ? value : JSON.stringify(value);
  if (hasRedis()) {
    const ttlSeconds = Math.max(1, Math.ceil(ttlMs / 1000));
    const url = `${process.env.UPSTASH_REDIS_REST_URL}/set/${encodeURIComponent(key)}/${encodeURIComponent(serialized)}?EX=${ttlSeconds}`;
    await fetch(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${process.env.UPSTASH_REDIS_REST_TOKEN}`,
      },
    });
  }
  memoryStore.set(key, {
    value: serialized,
    expiresAt: Date.now() + ttlMs,
  });
}

async function storeDelete(key) {
  if (hasRedis()) {
    const url = `${process.env.UPSTASH_REDIS_REST_URL}/del/${encodeURIComponent(key)}`;
    await fetch(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${process.env.UPSTASH_REDIS_REST_TOKEN}`,
      },
    });
  }
  memoryStore.delete(key);
}

async function storeIncr(key, ttlMs) {
  if (hasRedis()) {
    const base = process.env.UPSTASH_REDIS_REST_URL;
    const headers = {
      Authorization: `Bearer ${process.env.UPSTASH_REDIS_REST_TOKEN}`,
    };
    const incrRes = await fetch(`${base}/incr/${encodeURIComponent(key)}`, {
      method: 'POST',
      headers,
    });
    if (incrRes.ok) {
      const data = await incrRes.json();
      const count = Number(data.result || 1);
      if (count === 1) {
        const ttlSeconds = Math.max(1, Math.ceil(ttlMs / 1000));
        await fetch(
          `${base}/expire/${encodeURIComponent(key)}/${ttlSeconds}`,
          { method: 'POST', headers }
        );
      }
      return count;
    }
  }

  const existing = memoryStore.get(key);
  if (!existing || Date.now() > existing.expiresAt) {
    memoryStore.set(key, { value: '1', expiresAt: Date.now() + ttlMs });
    return 1;
  }
  const next = Number(existing.value || 0) + 1;
  existing.value = String(next);
  return next;
}

// --- Cryptographic OTP & Signed Token ---

function generateCryptographicOtp() {
  return crypto.randomInt(100000, 1000000).toString();
}

function hashOtp(signingKey, jti, email, salt, otp) {
  return crypto
    .createHmac('sha256', signingKey)
    .update(`${jti}:${email}:${salt}:${otp}`)
    .digest('hex');
}

function createSignedVerificationToken({ email, purpose, otp, signingKey }) {
  const now = Date.now();
  const jti = crypto.randomBytes(16).toString('hex');
  const salt = crypto.randomBytes(16).toString('hex');
  const cleanEmail = normalizeEmail(email);

  const payload = {
    v: 1,
    jti,
    email: cleanEmail,
    purpose: purpose === 'register' ? 'register' : 'login',
    iat: now,
    exp: now + OTP_TTL_MS,
    salt,
    otpHash: hashOtp(signingKey, jti, cleanEmail, salt, otp),
  };

  const payloadB64 = Buffer.from(JSON.stringify(payload), 'utf8').toString(
    'base64url'
  );
  const sig = crypto
    .createHmac('sha256', signingKey)
    .update(payloadB64)
    .digest('base64url');

  return {
    verificationId: `${payloadB64}.${sig}`,
    jti,
    expiresAt: payload.exp,
  };
}

function verifySignedTokenSignature(verificationId, signingKey) {
  if (typeof verificationId !== 'string' || !verificationId.includes('.')) {
    return null;
  }
  const parts = verificationId.split('.');
  if (parts.length !== 2) return null;

  const [payloadB64, providedSig] = parts;
  if (!payloadB64 || !providedSig) return null;

  const expectedSig = crypto
    .createHmac('sha256', signingKey)
    .update(payloadB64)
    .digest('base64url');

  const providedBuf = Buffer.from(providedSig, 'utf8');
  const expectedBuf = Buffer.from(expectedSig, 'utf8');
  if (
    providedBuf.length !== expectedBuf.length ||
    !crypto.timingSafeEqual(providedBuf, expectedBuf)
  ) {
    return null;
  }

  try {
    const decoded = JSON.parse(
      Buffer.from(payloadB64, 'base64url').toString('utf8')
    );
    if (
      !decoded ||
      decoded.v !== 1 ||
      typeof decoded.jti !== 'string' ||
      typeof decoded.email !== 'string' ||
      typeof decoded.salt !== 'string' ||
      typeof decoded.otpHash !== 'string' ||
      typeof decoded.exp !== 'number'
    ) {
      return null;
    }
    return decoded;
  } catch (_) {
    return null;
  }
}

async function checkAndRecordSendRateLimit(cleanEmail, clientIp) {
  const cooldownKey = `otp:cooldown:${cleanEmail}`;
  const lastSent = await storeGet(cooldownKey);
  if (lastSent) {
    return {
      allowed: false,
      message: 'Too many attempts. Please wait and try again.',
    };
  }

  const emailCountKey = `otp:send:email:${cleanEmail}`;
  const emailCount = await storeIncr(emailCountKey, SEND_WINDOW_MS);
  if (emailCount > MAX_SENDS_PER_EMAIL_WINDOW) {
    return {
      allowed: false,
      message: 'Too many attempts. Please wait and try again.',
    };
  }

  const ipCountKey = `otp:send:ip:${clientIp}`;
  const ipCount = await storeIncr(ipCountKey, SEND_WINDOW_MS);
  if (ipCount > MAX_SENDS_PER_IP_WINDOW) {
    return {
      allowed: false,
      message: 'Too many attempts. Please wait and try again.',
    };
  }

  await storeSet(cooldownKey, '1', RESEND_COOLDOWN_MS);
  return { allowed: true };
}

async function verifyOtpAgainstToken({ verificationId, email, otp, signingKey }) {
  const cleanEmail = normalizeEmail(email);
  const cleanOtp = String(otp || '').trim();

  const payload = verifySignedTokenSignature(verificationId, signingKey);
  if (!payload || payload.email !== cleanEmail) {
    return { ok: false, status: 401, error: 'Invalid OTP. Please check the code and try again.' };
  }

  // Check if token was already used (single-use enforcement)
  const usedKey = `otp:used:${payload.jti}`;
  if (await storeGet(usedKey)) {
    return { ok: false, status: 410, error: 'OTP expired. Please request a new OTP.' };
  }

  // Check 5-minute expiration
  if (Date.now() > payload.exp) {
    return { ok: false, status: 410, error: 'OTP expired. Please request a new OTP.' };
  }

  // Check max 5 verification attempts
  const attemptsKey = `otp:attempts:${payload.jti}`;
  const existingAttempts = Number((await storeGet(attemptsKey)) || 0);
  if (existingAttempts >= MAX_VERIFY_ATTEMPTS) {
    return { ok: false, status: 429, error: 'Too many attempts. Please wait and try again.' };
  }

  // Constant-time OTP hash check
  const computedHash = hashOtp(
    signingKey,
    payload.jti,
    cleanEmail,
    payload.salt,
    cleanOtp
  );
  const computedBuf = Buffer.from(computedHash, 'hex');
  const expectedBuf = Buffer.from(payload.otpHash, 'hex');

  const isMatch =
    computedBuf.length === expectedBuf.length &&
    crypto.timingSafeEqual(computedBuf, expectedBuf);

  if (!isMatch) {
    const newAttempts = await storeIncr(attemptsKey, OTP_TTL_MS);
    if (newAttempts >= MAX_VERIFY_ATTEMPTS) {
      return {
        ok: false,
        status: 429,
        error: 'Too many attempts. Please wait and try again.',
      };
    }
    return {
      ok: false,
      status: 401,
      error: 'Invalid OTP. Please check the code and try again.',
    };
  }

  // Mark token single-use for remaining TTL and clear active resend cooldown
  const remainingTtl = Math.max(1000, payload.exp - Date.now());
  await storeSet(usedKey, '1', remainingTtl);
  await storeDelete(`otp:cooldown:${cleanEmail}`);

  return {
    ok: true,
    status: 200,
    email: cleanEmail,
    purpose: payload.purpose,
  };
}

module.exports = {
  OTP_TTL_MS,
  MAX_VERIFY_ATTEMPTS,
  normalizeEmail,
  isValidEmail,
  getClientIp,
  getSigningKey,
  generateCryptographicOtp,
  createSignedVerificationToken,
  checkAndRecordSendRateLimit,
  verifyOtpAgainstToken,
};
