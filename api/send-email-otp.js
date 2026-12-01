const { applyCors } = require('./_lib/cors');
const {
  normalizeEmail,
  isValidEmail,
  getClientIp,
  getSigningKey,
  generateCryptographicOtp,
  createSignedVerificationToken,
  checkAndRecordSendRateLimit,
} = require('./_lib/otp-store');

function buildOtpEmailHtml({ otp, purpose }) {
  const actionText =
    purpose === 'register'
      ? 'complete creating your SCANZO account'
      : 'log in to your SCANZO account';

  return `
    <div style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; max-width: 480px; margin: 0 auto; padding: 24px; background-color: #FFFBF7; border-radius: 16px; border: 1px solid #F3E5E9;">
      <h2 style="margin: 0 0 8px; color: #2D2427; font-size: 22px;">SCANZO Verification Code</h2>
      <p style="margin: 0 0 20px; color: #6B5B60; font-size: 14px; line-height: 1.5;">
        Use the 6-digit verification code below to ${actionText}:
      </p>
      <div style="background-color: #FFFFFF; border: 1.5px solid #F48FB1; border-radius: 12px; padding: 18px; text-align: center; margin-bottom: 20px;">
        <span style="font-size: 32px; font-weight: 800; letter-spacing: 8px; color: #D81B60;">${otp}</span>
      </div>
      <p style="margin: 0 0 8px; color: #6B5B60; font-size: 13px;">
        This code expires in <strong>5 minutes</strong>.
      </p>
      <p style="margin: 0; color: #9A8B90; font-size: 12px;">
        If you did not request this code, you can safely ignore this email. Never share your OTP with anyone.
      </p>
    </div>
  `;
}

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

  const purpose = body.purpose === 'register' ? 'register' : 'login';

  const resendApiKey = process.env.RESEND_API_KEY;
  if (!resendApiKey || !resendApiKey.trim()) {
    return res.status(500).json({
      error: 'Email verification service is not configured on the server.',
    });
  }

  const signingKey = getSigningKey();
  if (!signingKey) {
    return res.status(500).json({
      error: 'OTP signing configuration is missing on the server.',
    });
  }

  const clientIp = getClientIp(req);
  const rateLimit = await checkAndRecordSendRateLimit(cleanEmail, clientIp);
  if (!rateLimit.allowed) {
    return res.status(429).json({ error: rateLimit.message });
  }

  const otp = generateCryptographicOtp();
  const { verificationId } = createSignedVerificationToken({
    email: cleanEmail,
    purpose,
    otp,
    signingKey,
  });

  const fromEmail =
    process.env.RESEND_FROM_EMAIL || 'SCANZO <onboarding@resend.dev>';

  try {
    const resendResponse = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${resendApiKey.trim()}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        from: fromEmail,
        to: [cleanEmail],
        subject: 'Your SCANZO Verification Code',
        html: buildOtpEmailHtml({ otp, purpose }),
        text: `Your SCANZO verification code is: ${otp}. It expires in 5 minutes. Never share this code with anyone.`,
      }),
    });

    if (resendResponse.status === 429) {
      return res
        .status(429)
        .json({ error: 'Too many attempts. Please wait and try again.' });
    }

    if (!resendResponse.ok) {
      const errorStatus = resendResponse.status;
      console.error(`[Email OTP] Resend API returned HTTP ${errorStatus}`);
      return res
        .status(502)
        .json({ error: 'Unable to send Email OTP. Please try again.' });
    }

    return res.status(200).json({
      success: true,
      verificationId,
      expiresInSeconds: 300,
    });
  } catch (err) {
    console.error('[Email OTP] Resend request failed:', err.message);
    return res
      .status(502)
      .json({ error: 'Unable to send Email OTP. Please try again.' });
  }
};
