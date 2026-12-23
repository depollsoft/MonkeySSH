import { cp, readFile, rm } from 'node:fs/promises';
import { join } from 'node:path';

// Production is a folder on this machine that the web server reads.
const root = join(import.meta.dirname, '..');
const live = process.env.LIVE_DIR ?? join(root, '..', 'live');
const { version } = JSON.parse(await readFile(join(root, 'package.json')));

await rm(live, { force: true, recursive: true });
for (const folder of ['public', 'src']) {
  await cp(join(root, folder), join(live, folder), { recursive: true });
}
console.log(`Deployed banana-stand ${version} to production.`);
