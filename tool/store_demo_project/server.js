import { createReadStream, existsSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, normalize } from 'node:path';

const root = import.meta.dirname;
const port = Number(process.env.PORT ?? 5173);
const types = {
  '.css': 'text/css',
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
};

createServer((request, response) => {
  const path = normalize(new URL(request.url, 'http://localhost').pathname);
  const file = path.startsWith('/src/')
    ? join(root, path)
    : join(root, 'public', path === '/' ? 'index.html' : path);
  const found = existsSync(file) && extname(file) in types;
  console.log(`${request.method} ${path} ${found ? 200 : 404}`);
  if (!found) {
    response.writeHead(404).end('Not found');
    return;
  }
  response.writeHead(200, { 'content-type': types[extname(file)] });
  createReadStream(file).pipe(response);
}).listen(port, '127.0.0.1', () => {
  console.log(`banana-stand dev server on http://localhost:${port}`);
});
