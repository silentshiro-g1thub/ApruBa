import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';

const files = {
  '/': ['index.html', 'text/html'],
  '/styles.css': ['styles.css', 'text/css'],
  '/app.js': ['app.js', 'text/javascript'],
  '/api.js': ['api.js', 'text/javascript'],
};
const port = Number(process.env.PORT || 3000);
const config = {
  url: process.env.SUPABASE_URL?.trim(),
  key: process.env.SUPABASE_PUBLISHABLE_KEY?.trim(),
};
if (config.url || config.key) {
  const legacy = config.key?.split('.');
  const claims = legacy?.length === 3
    ? JSON.parse(Buffer.from(legacy[1], 'base64url').toString())
    : null;
  const url = new URL(config.url);
  if (!(url.protocol === 'https:' || ['localhost', '127.0.0.1'].includes(url.hostname))
      || !(config.key?.startsWith('sb_publishable_') || claims?.role === 'anon')) {
    throw new Error('Set SUPABASE_URL and a Supabase publishable or legacy anon key.');
  }
}

createServer(async (req, res) => {
  const path = new URL(req.url, 'http://localhost').pathname;
  if (path === '/config.json') {
    res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
    res.end(JSON.stringify(config));
    return;
  }
  if (!Object.hasOwn(files, path)) {
    res.writeHead(404).end();
    return;
  }
  const [file, type] = files[path];
  try {
    const body = await readFile(new URL('frontend/' + file, import.meta.url));
    res.writeHead(200, { 'Content-Type': type + '; charset=utf-8', 'Cache-Control': 'no-cache' });
    res.end(body);
  } catch (error) {
    console.error(error.message);
    res.writeHead(500).end('Unable to load the page.');
  }
}).listen(port, '127.0.0.1', () => console.log('Local: http://127.0.0.1:' + port));
