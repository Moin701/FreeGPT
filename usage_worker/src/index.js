// FreeGPT usage counter + upload presigner/proxy — a tiny D1-backed worker.
//
//   POST /ping     → increments the global "ask" counter (fire-and-forget, no data stored)
//   GET  /count    → { "count": <total> }  (your dashboard endpoint)
//   GET  /presign  → { putUrl, fileUrl, ct, key }  — a short-lived S3 upload link
//                    plus a clean read URL (see /f/) to hand ChatGPT.
//   GET  /f/<key>  → streams the private S3 object back under a short, clean URL
//                    on this domain. ChatGPT's fetcher balks at long presigned S3
//                    URLs but reads a clean one, and the bucket stays private.
//
// AWS keys live here as secrets, never in the app. No personal data is stored.

import { AwsClient } from 'aws4fetch';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
};

// Content-type to serve a proxied object by, keyed on its extension.
const MIME = {
  pdf: 'application/pdf',
  png: 'image/png',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  webp: 'image/webp',
  gif: 'image/gif',
  doc: 'application/msword',
  docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  xls: 'application/vnd.ms-excel',
  xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  ppt: 'application/vnd.ms-powerpoint',
  pptx: 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
};

function json(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...CORS },
  });
}

function s3(env) {
  return new AwsClient({
    accessKeyId: env.AWS_ACCESS_KEY_ID,
    secretAccessKey: env.AWS_SECRET_ACCESS_KEY,
    region: env.AWS_REGION,
    service: 's3',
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

    if (pathname === '/presign' && request.method === 'GET') {
      if (!env.AWS_ACCESS_KEY_ID || !env.S3_BUCKET) {
        return json({ error: 'upload not configured' }, 503);
      }
      const p = new URL(request.url).searchParams;
      // Sanitize client-supplied values — they shape the S3 key.
      const ext =
        (p.get('ext') || 'bin').toLowerCase().replace(/[^a-z0-9]/g, '').slice(0, 10) ||
        'bin';
      let ct = p.get('ct') || 'application/octet-stream';
      if (!/^[\w.+-]+\/[\w.+-]+$/.test(ct)) ct = 'application/octet-stream';

      const aws = s3(env);
      const host = `${env.S3_BUCKET}.s3.${env.AWS_REGION}.amazonaws.com`;
      const key = `${crypto.randomUUID()}.${ext}`;

      // Upload link: a 5-min presigned PUT straight to the private bucket.
      const put = await aws.sign(`https://${host}/${key}?X-Amz-Expires=300`, {
        method: 'PUT',
        aws: { signQuery: true },
      });

      // Read link for ChatGPT: a clean, short URL on this domain (see /f/).
      const origin = new URL(request.url).origin;
      return json({ putUrl: put.url, fileUrl: `${origin}/f/${key}`, ct, key });
    }

    if (pathname.startsWith('/f/') && request.method === 'GET') {
      if (!env.AWS_ACCESS_KEY_ID || !env.S3_BUCKET) {
        return json({ error: 'not configured' }, 503);
      }
      const key = pathname.slice(3);
      // Keys are server-minted UUIDs — reject anything else (no path traversal).
      if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.[a-z0-9]+$/.test(key)) {
        return json({ error: 'bad key' }, 400);
      }
      const aws = s3(env);
      const s3url = `https://${env.S3_BUCKET}.s3.${env.AWS_REGION}.amazonaws.com/${key}`;
      const signed = await aws.sign(s3url, { method: 'GET' });
      const r = await fetch(signed);
      if (!r.ok) return json({ error: 'not found' }, r.status === 404 ? 404 : 502);

      const ext = key.split('.').pop();
      const headers = new Headers(CORS);
      headers.set(
        'Content-Type',
        MIME[ext] || r.headers.get('content-type') || 'application/octet-stream'
      );
      const len = r.headers.get('content-length');
      if (len) headers.set('Content-Length', len);
      headers.set('Cache-Control', 'private, max-age=600');
      return new Response(r.body, { status: 200, headers });
    }

    return json({ error: 'not found' }, 404);
  },
};
