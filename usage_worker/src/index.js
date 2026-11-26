// FreeGPT usage counter — a tiny D1-backed worker.
//
//   POST /ping   → increments the global "ask" counter (called fire-and-forget
//                  by the package; responds fast, body ignored, no data stored)
//   GET  /count  → { "count": <total> }  (your dashboard endpoint)
//
// No personal data is received or stored — just an integer that goes up.

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...CORS },
  });
}

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);

    if (request.method === 'OPTIONS') {
      return new Response(null, { headers: CORS });
    }

    if (pathname === '/ping' && request.method === 'POST') {
      await env.freegpt_usage.prepare(
        "INSERT INTO counters (name, count) VALUES ('ask', 1) " +
          'ON CONFLICT(name) DO UPDATE SET count = count + 1'
      ).run();
      return json({ ok: true });
    }

    if (pathname === '/count' && request.method === 'GET') {
      const row = await env.freegpt_usage.prepare(
        "SELECT count FROM counters WHERE name = 'ask'"
      ).first();
      return json({ count: row ? row.count : 0 });
    }

    return json({ error: 'not found' }, 404);
  },
};
