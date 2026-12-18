import http from 'node:http';
import { pathToFileURL } from 'node:url';
export const qualities = {
  title: 'Big Buck Bunny',
  options: [
    { id: '299+140', label: 'MP4 1080p', detail: '255 MB' },
    { id: '140', label: 'M4A audio', detail: '9.8 MB' },
  ],
};
export async function startMock({ port = 47832, log = console.log } = {}) {
  const requests = [];
  const state = { probeFails: false, probeDelay: 150 };
  const server = http.createServer(async (request, response) => {
    let raw = '';
    for await (const chunk of request) raw += chunk;
    let body;
    try { body = raw ? JSON.parse(raw) : undefined; }
    catch { response.writeHead(400).end('{"error":"Invalid JSON"}'); return; }
    const entry = { method: request.method, path: request.url, headers: request.headers, body };
    requests.push(entry);
    log(JSON.stringify(entry));
    response.setHeader('Content-Type', 'application/json');
    if (request.headers['x-holen-client'] !== 'extension' || request.method === 'OPTIONS') {
      response.writeHead(403).end('{"error":"Forbidden"}'); return;
    }
    if (request.method === 'GET' && request.url === '/v1/ping') {
      response.end('{"app":"Holen","version":"1.0"}'); return;
    }
    if (request.method === 'POST' && request.url === '/v1/media/probe') {
      await new Promise(resolve => setTimeout(resolve, state.probeDelay));
      if (!body?.pageURL) { response.writeHead(400).end('{"error":"Missing pageURL"}'); return; }
      if (state.probeFails) { response.writeHead(422).end('{"error":"Unsupported media"}'); return; }
      response.end(JSON.stringify(qualities)); return;
    }
    if (request.method === 'POST' && ['/v1/download', '/v1/media/download'].includes(request.url)) {
      const valid = request.url === '/v1/download' ? body?.url : body?.pageURL && body?.optionID;
      if (!valid) { response.writeHead(400).end('{"error":"Missing download fields"}'); return; }
      response.end('{"ok":true}'); return;
    }
    response.writeHead(404).end('{"error":"Not found"}');
  });
  await new Promise((resolve, reject) => { server.once('error', reject); server.listen(port, '127.0.0.1', resolve); });
  return { requests, state, close: () => new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }) };
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await startMock();
  console.log('Holen mock listening on http://127.0.0.1:47832');
}
