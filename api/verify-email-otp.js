const { applyCors } = require('./_lib/cors');
const {
  normalizeEmail,
  isValidEmail,
  getSigningKey,
  verifyOtpAgainstToken,
} = require('./_lib/otp-store');

module.exports = async function handler(req, res) {
  if (applyCors(req, res)) return;

  if (req.method !== 'POST') {
    return res.status(405).json({ error: 'Method not allowed' });
  }

  let body = req.body;
  if (typeof body === 'string') {
    try {
      body = JSON.parse(body);
    } catch (_) {
      return res.status(400).json({ error: 'Invalid JSON request body.' });
    }
  }

  if (!body || typeof body !== 'object') {
    return res.status(400).json({ error: 'Invalid request body.' });
  }

  const cleanEmail = normalizeEmail(body.email);
  if (!isValidEmail(cleanEmail)) {
    return res
      .status(400)
      .json({ error: 'Please enter a valid email address.' });
  }

  const cleanOtp = String(body.otp || '').trim();
  if (!/^\d{6}$/.test(cleanOtp)) {
    return res
      .status(400)
      .json({ error: 'Please enter the complete 6-digit OTP.' });
  }

  const verificationId = body.verificationId;
  if (typeof verificationId !== 'string' || !verificationId.trim()) {
    return res
      .status(400)
      .json({ error: 'Missing verification session. Please request a new OTP.' });
  }

  const signingKey = getSigningKey();
  if (!signingKey) {
    return res.status(500).json({
      error: 'Email verification service is not configured on the server.',
    });
  }

  const result = await verifyOtpAgainstToken({
    verificationId: verificationId.trim(),
    email: cleanEmail,
    otp: cleanOtp,
    signingKey,
  });

  if (!result.ok) {
    return res.status(result.status).json({
      verified: false,
      error: result.error,
    });
  }

  return res.status(200).json({
    verified: true,
    email: result.email,
    purpose: result.purpose,
  });
};
