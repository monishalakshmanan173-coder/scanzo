/**
 * Shared CORS helper for Vercel Serverless Functions.
 */
function applyCors(req, res) {
  const requestOrigin = req.headers.origin;
  const allowedEnv = process.env.ALLOWED_ORIGIN || '';
  const allowedList = allowedEnv
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean);

  if (allowedList.length > 0 && requestOrigin) {
    if (allowedList.includes(requestOrigin)) {
      res.setHeader('Access-Control-Allow-Origin', requestOrigin);
      res.setHeader('Vary', 'Origin');
    }
  } else {
    res.setHeader('Access-Control-Allow-Origin', requestOrigin || '*');
    if (requestOrigin) {
      res.setHeader('Vary', 'Origin');
    }
  }

  res.setHeader('Access-Control-Allow-Methods', 'POST, OPTIONS');
  res.setHeader(
    'Access-Control-Allow-Headers',
    'Content-Type, Authorization, X-Requested-With'
  );
  res.setHeader('Access-Control-Max-Age', '86400');

  if (req.method === 'OPTIONS') {
    res.status(204).end();
    return true;
  }
  return false;
}

module.exports = { applyCors };
