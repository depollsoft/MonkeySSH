// Runs on the SSH host. Never emit credentials, raw provider responses, or errors.
// Codex: https://developers.openai.com/codex/app-server#rate-limits-chatgpt
// Copilot: github/copilot-sdk nodejs/src/generated/rpc.ts AccountGetQuotaResult.
const fs = require('fs');
const os = require('os');
const path = require('path');
const cp = require('child_process');
const https = require('https');
const http = require('http');
const crypto = require('crypto');
const number = x => typeof x === 'number' && Number.isFinite(x) ? x : null;
const date = x => {
  if (x == null) return null;
  const d = new Date(typeof x === 'number' ? x * 1000 : x);
  return Number.isFinite(d.getTime()) ? d.toISOString() : null;
};
function formatWindowDuration(minutes, fallback) {
  const m = number(minutes);
  if (m === 10080) return 'Weekly';
  if (m === 300) return '5 hours';
  return m > 0 ? `${m} minutes` : fallback;
}
// Only a detailed, available credit lets us bind confirmation to one credit
// on one account. Keep its opaque ID on the host, including during redemption.
function codexReset(data) {
  const summary = data.rateLimitResetCredits;
  if (!Number.isSafeInteger(summary?.availableCount) || summary.availableCount < 1 ||
      !Array.isArray(summary.credits)) return null;
  const now = Date.now();
  const credit = summary.credits.filter(c => c?.status === 'available' &&
    c.resetType === 'codexRateLimits' && typeof c.id === 'string' && c.id &&
    (c.expiresAt === null || (number(c.expiresAt) * 1000 > now && date(c.expiresAt))))
    .sort((a, b) => (a.expiresAt ?? Infinity) - (b.expiresAt ?? Infinity))[0];
  if (!credit) return null;
  const main = data.rateLimitsByLimitId ? data.rateLimitsByLimitId.codex : data.rateLimits;
  const windows = [main?.primary, main?.secondary].filter(w =>
    number(w?.usedPercent) > 20 && (w.resetsAt == null || number(w.resetsAt) * 1000 > now));
  if (!windows.length) return null;
  // A scheduled refill while the user is deciding invalidates the offer.
  const key = crypto.createHash('sha256').update(JSON.stringify([
    credit.id, credit.expiresAt, summary.availableCount,
    windows.map(w => [w.resetsAt, w.usedPercent >= 100]),
  ])).digest('hex');
  return {credit, key};
}
function codexUsage(data) {
  const buckets = data.rateLimitsByLimitId || (data.rateLimits ? {codex: data.rateLimits} : {});
  const windows = [];
  for (const [id, bucket] of Object.entries(buckets)) {
    for (const key of ['primary', 'secondary']) {
      const w = bucket?.[key];
      if (number(w?.usedPercent) == null) continue;
      const label = formatWindowDuration(
        w.windowDurationMins,
        key === 'primary' ? 'Primary limit' : 'Secondary limit',
      );
      windows.push({label: id === 'codex' ? label : `${String(id).slice(0, 60)} · ${label}`,
        usedPercent: w.usedPercent, resetsAt: date(w.resetsAt)});
    }
  }
  const reset = codexReset(data);
  const count = data.rateLimitResetCredits?.availableCount;
  return {windows, resetCredits: Number.isSafeInteger(count) && count >= 0 ? count : null,
    ...(reset && {resetKey: reset.key, resetExpiresAt: date(reset.credit.expiresAt)})};
}
function copilotUsage(data) {
  const names = {premium_interactions: 'Premium requests', chat: 'Chat', completions: 'Completions'};
  return {windows: Object.entries(data.quotaSnapshots || {}).flatMap(([id, w]) => {
    if (!w || (!w.isUnlimitedEntitlement && number(w.remainingPercentage) == null)) return [];
    if (!w.isUnlimitedEntitlement && w.entitlementRequests === 0) return [];
    return [{label: names[id] || String(id).slice(0, 60),
      usedPercent: w.isUnlimitedEntitlement ? null : 100 - w.remainingPercentage,
      unlimited: w.isUnlimitedEntitlement === true, used: number(w.usedRequests),
      limit: w.entitlementRequests >= 0 ? number(w.entitlementRequests) : null,
      overageAllowed: w.overageAllowedWithExhaustedQuota === true,
      resetsAt: date(w.resetDate)}];
  })};
}
function claudeUsage(data) {
  const names = {five_hour: '5 hours', seven_day: 'Weekly', seven_day_opus: 'Weekly · Opus',
    seven_day_sonnet: 'Weekly · Sonnet', seven_day_oauth_apps: 'Weekly · OAuth apps',
    seven_day_cowork: 'Weekly · Cowork'};
  const limits = Array.isArray(data.limits) ? data.limits : [];
  // limits[] lists the meters the plan has; percent is already 0–100. Plans
  // without a five-hour limit (verified Ultra since 2026-10-30) send
  // five_hour: null and no session row, so no five-hour window is reported.
  // Like Claude Code's /usage, prefer the five_hour/seven_day fields, and read
  // the matching account-wide row only when the field has no reading.
  const accountRows = {five_hour: 'session', seven_day: 'weekly_all'};
  const windows = Object.entries(names).flatMap(([key, label]) => {
    const w = data[key];
    if (number(w?.utilization) != null) return [{label, usedPercent: w.utilization, resetsAt: date(w.resets_at)}];
    const rows = !accountRows[key] ? [] : limits.filter(row => row?.kind === accountRows[key] && row.scope?.model == null &&
      row.scope?.surface == null && number(row.percent) != null);
    return rows.length === 1 ? [{label, usedPercent: rows[0].percent, resetsAt: date(rows[0].resets_at)}] : [];
  });
  // Claude Code's /usage projects model allowances from limits, separately
  // from the legacy five_hour/seven_day fields.
  for (const limit of limits) {
    const model = limit?.scope?.model?.display_name;
    if (limit?.kind !== 'weekly_scoped' || typeof model !== 'string' ||
        !/^fable(?: [0-9]+(?:\.[0-9]+)*)?$/i.test(model) || number(limit.percent) == null) continue;
    windows.push({label: `Weekly · ${model.replace(/^fable/i, 'Fable')}`,
      usedPercent: limit.percent, resetsAt: date(limit.resets_at)});
  }
  return {windows};
}
function stop(child) {
  if (!child.pid) return;
  if (process.platform === 'win32') {
    cp.spawn('taskkill.exe', ['/PID', String(child.pid), '/T', '/F'], {stdio: 'ignore', windowsHide: true}).on('error', () => {});
  } else {
    try { process.kill(-child.pid, 'SIGKILL'); } catch { child.kill('SIGKILL'); }
  }
}
function spawnAgent(executable, args, stdio = ['pipe', 'pipe', 'ignore'], extraEnv = undefined) {
  // Use a neutral directory so no project configuration is loaded.
  // PowerShell detection may resolve npm .ps1 launchers before their .cmd siblings.
  // Neither script type can be launched directly with CreateProcess.
  // Encode a literal PowerShell invocation instead of passing paths to cmd /c.
  if (process.platform === 'win32' && /\.(cmd|bat|ps1)$/i.test(executable)) {
    // PowerShell also treats smart apostrophes as delimiters. Doubling preserves
    // the original character when the literal is parsed, including in paths.
    const quote = value => "'" + value.replace(/['\u2018\u2019\u201a\u201b]/g, '$&$&') + "'";
    const script = '& ' + [executable, ...args].map(quote).join(' ') + '; if ($null -ne $LASTEXITCODE) { exit $LASTEXITCODE }';
    executable = 'powershell.exe';
    args = ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', Buffer.from(script, 'utf16le').toString('base64')];
  }
  return cp.spawn(executable, args, {cwd: os.tmpdir(),
    detached: process.platform !== 'win32', windowsHide: true,
    stdio, env: {...process.env, NO_COLOR: '1', OTEL_SDK_DISABLED: 'true', ...extraEnv}});
}
function rpc(executable, args, method, framed, initialize, env, followUp) {
  return new Promise((resolve, reject) => {
    const child = spawnAgent(executable, args, undefined, env);
    let buffer = Buffer.alloc(0), done = false;
    const finish = (error, result) => {
      if (done) return;
      done = true; clearTimeout(timer); stop(child);
      error ? reject(error) : resolve(result);
    };
    const timer = setTimeout(() => finish(new Error('timeout')), 12000);
    child.on('error', () => finish(new Error('unavailable')));
    // The process can exit before its final piped stdout response is drained.
    child.on('close', () => finish(new Error('unavailable')));
    child.stdin.on('error', () => finish(new Error('unavailable')));
    const send = message => {
      const body = JSON.stringify({jsonrpc: '2.0', ...message});
      child.stdin.write(framed ? `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}` : body + '\n');
    };
    let expected = initialize ? 1 : 2;
    const receive = message => {
      if (message.id !== expected) return;
      if (message.id === 1 && initialize) {
        if (message.error) return finish(new Error('unavailable'));
        expected = 2;
        send({method: 'initialized', params: {}});
        send({id: 2, method, params: {}});
      } else {
        if (message.error) return finish(new Error('unavailable'));
        if (expected === 2 && followUp) {
          const next = followUp(message.result || {});
          if (!next) return finish(null, {outcome: 'changed'});
          expected = 3;
          // Reserve another 12 seconds for the write's reply. Only this
          // one transition can renew the deadline, never arbitrary output.
          timer.refresh();
          send({id: expected, ...next});
        } else {
          finish(null, message.result || {});
        }
      }
    };
    child.stdout.on('data', chunk => {
      buffer = Buffer.concat([buffer, chunk]);
      if (buffer.length > 1024 * 1024) return finish(new Error('unavailable'));
      while (!done) {
        let body;
        if (framed) {
          const end = buffer.indexOf('\r\n\r\n');
          if (end < 0) break;
          const match = /Content-Length: (\d+)/i.exec(buffer.subarray(0, end).toString());
          if (!match) return finish(new Error('unavailable'));
          const size = Number(match[1]);
          if (size > 1024 * 1024) return finish(new Error('unavailable'));
          if (buffer.length < end + 4 + size) break;
          body = buffer.subarray(end + 4, end + 4 + size).toString();
          buffer = buffer.subarray(end + 4 + size);
        } else {
          const end = buffer.indexOf('\n');
          if (end < 0) break;
          body = buffer.subarray(0, end).toString(); buffer = buffer.subarray(end + 1);
        }
        try { receive(JSON.parse(body)); } catch { finish(new Error('unavailable')); }
      }
    });
    if (initialize) send({id: 1, method: 'initialize', params: {
      clientInfo: {name: 'monkeyssh_usage', version: '1.0.0'}, capabilities: {}}});
    else send({id: 2, method, params: {}});
  });
}
// Only an explicit reset invocation can issue a write. Recheck in the same
// app-server process and never fall back to an unspecified or second credit.
async function consumeCodexReset(executable, key, args = ['app-server']) {
  try {
    const result = await rpc(executable, args, 'account/rateLimits/read', false, true, undefined, data => {
      const reset = codexReset(data);
      if (!reset || reset.key !== key) return null;
      return {method: 'account/rateLimitResetCredit/consume',
        params: {creditId: reset.credit.id, idempotencyKey: crypto.randomUUID()}};
    });
    if (['reset', 'nothingToReset', 'noCredit', 'alreadyRedeemed', 'changed'].includes(result.outcome)) {
      return result.outcome;
    }
  } catch {}
  return 'unknown';
}
function parseCredentials(text) {
  const value = JSON.parse(text.replace(/^\uFEFF/, ''));
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('unavailable');
  return value;
}
function readJson(file) {
  try { return parseCredentials(fs.readFileSync(file, 'utf8')); }
  catch (error) {
    if (error.code === 'ENOENT') return {};
    // A malformed or unreadable credential store is not an empty account list.
    throw new Error('unavailable');
  }
}
// Normalize only a bounded delay. Raw headers, responses, and credentials never
// leave the host. Relative seconds avoid differences between host/client clocks.
function retryAfterSeconds(value, now = Date.now()) {
  if (typeof value !== 'string' || !value.trim()) return undefined;
  const text = value.trim();
  const seconds = /^\d+$/.test(text) ? Number(text) : (Date.parse(text) - now) / 1000;
  return Number.isFinite(seconds) && seconds > 0 ? Math.min(604800, Math.ceil(seconds)) : undefined;
}
function retryFields(error) {
  return error?.message === 'rateLimited' && number(error.retryAfterSeconds) > 0
    ? {retryAfterSeconds: Math.min(604800, Math.ceil(error.retryAfterSeconds))} : {};
}
const requestCache = new Map();
const localHttpAgent = new http.Agent({keepAlive: false, proxyEnv: {}});
const localHttpsAgent = new https.Agent({keepAlive: false, proxyEnv: {}});
function requestJson(url, {token, headers = {}, body, local = false, timeoutMs} = {}) {
  const address = new URL(url);
  if (local && address.hostname !== '127.0.0.1' && address.hostname !== '[::1]') {
    return Promise.reject(new Error('unavailable'));
  }
  const key = crypto.createHash('sha256').update(JSON.stringify([url, token, headers, body])).digest('hex');
  if (requestCache.has(key)) return requestCache.get(key);
  const promise = new Promise((resolve, reject) => {
    const payload = body == null ? null : JSON.stringify(body);
    const transport = address.protocol === 'https:' ? https : http;
    const request = transport.request(address, {method: payload ? 'POST' : 'GET',
      ...(local ? {agent: address.protocol === 'https:' ? localHttpsAgent : localHttpAgent} : {}),
      rejectUnauthorized: !local, headers: {
        Accept: 'application/json', 'User-Agent': 'MonkeySSH-Usage/1.0',
        ...(token ? {Authorization: `Bearer ${token}`} : {}),
        ...(payload ? {'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload)} : {}),
        ...headers,
      }}, response => {
      if (response.statusCode !== 200) {
        response.resume();
        const error = new Error(response.statusCode === 429 ? 'rateLimited' :
          response.statusCode === 401 ? 'signInRequired' : 'unavailable');
        error.statusCode = response.statusCode;
        if (response.statusCode === 429) {
          const serverNow = Date.parse(response.headers.date);
          error.retryAfterSeconds = retryAfterSeconds(response.headers['retry-after'],
            Number.isFinite(serverNow) ? serverNow : Date.now());
        }
        reject(error); return;
      }
      let text = '';
      response.on('data', chunk => {
        text += chunk;
        if (text.length > 1024 * 1024) request.destroy(new Error('unavailable'));
      });
      response.on('error', () => reject(new Error('unavailable')));
      response.on('end', () => { try { resolve(JSON.parse(text)); } catch { reject(new Error('unavailable')); } });
    });
    const timer = setTimeout(() => request.destroy(new Error('timeout')),
      Math.max(100, timeoutMs ?? (local ? 2500 : 8000)));
    request.on('close', () => clearTimeout(timer));
    request.on('error', () => reject(new Error('unavailable')));
    request.end(payload);
  });
  requestCache.set(key, promise);
  return promise;
}
function runJson(executable, args, parse = JSON.parse, timeoutMs = 12000, env) {
  return new Promise((resolve, reject) => {
    const child = spawnAgent(executable, args, undefined, env);
    let output = '', done = false;
    const finish = error => {
      if (done) return;
      done = true; clearTimeout(timer); stop(child);
      if (error) return reject(new Error('unavailable'));
      try { resolve(parse(output)); } catch { reject(new Error('unavailable')); }
    };
    const timer = setTimeout(() => finish(true), Math.max(100, timeoutMs));
    child.on('error', () => finish(true));
    child.on('close', code => finish(code !== 0));
    child.stdin.end();
    child.stdout.on('data', chunk => {
      output += chunk;
      if (output.length > 1024 * 1024) finish(true);
    });
  });
}
function execFileText(exe, args, {timeout = 2000, maxBuffer = 65536} = {}) {
  return new Promise((resolve, reject) => {
    const child = cp.spawn(exe, args, {
      stdio: ['ignore', 'pipe', 'ignore'],
      windowsHide: true,
    });
    let output = '', done = false;
    const finish = (error, result) => {
      if (done) return;
      done = true; clearTimeout(timer);
      if (error) { stop(child); reject(error); } else resolve(result);
    };
    const timer = setTimeout(() => finish(new Error('timeout')), Math.max(100, timeout));
    child.on('error', error => finish(error));
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', chunk => {
      output += chunk;
      if (Buffer.byteLength(output) > maxBuffer) finish(new Error('maxBuffer'));
    });
    child.on('close', code => {
      if (code === 0) finish(null, output);
      else {
        const error = new Error(`exit ${code}`);
        error.code = code;
        finish(error);
      }
    });
  });
}
async function keychain(service, account) {
  if (process.platform !== 'darwin') return null;
  try {
    return (await execFileText('security', ['find-generic-password', '-s', service,
      ...(account ? ['-a', account] : []), '-w'], {timeout: 2000, maxBuffer: 65536})).trim();
  } catch (error) {
    if (error.code === 44 || error.status === 44) return null; // Keychain item not found.
    throw new Error('unavailable'); // Locked or inaccessible keychain.
  }
}
// Claude Code keeps its sign-in in the macOS keychain, and in .credentials.json
// when it cannot use the keychain (an SSH session with the keychain locked).
// Whichever it refreshed last holds the live token; the other can hold an
// expired one. So read both and use the token that expires last. A store that
// cannot be read matters only when the other has no token.
async function claudeOAuth({readKeychain = keychain, platform = process.platform} = {}) {
  const dir = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
  const stores = [async () => readJson(path.join(dir, '.credentials.json'))];
  if (platform === 'darwin' && !process.env.CLAUDE_CONFIG_DIR) {
    stores.push(async () => {
      const value = await readKeychain('Claude Code-credentials');
      if (!value) return {};
      try { return parseCredentials(value); } catch { throw new Error('unavailable'); }
    });
  }
  const signIns = [];
  let failure;
  for (const read of stores) {
    try {
      const oauth = (await read()).claudeAiOauth;
      if (typeof oauth?.accessToken === 'string' && oauth.accessToken) signIns.push(oauth);
    } catch (error) { failure ??= error; }
  }
  if (!signIns.length) {
    if (failure) throw failure;
    return undefined;
  }
  const expiry = oauth => Number.isFinite(oauth.expiresAt) ? oauth.expiresAt : -Infinity;
  return signIns.reduce((best, oauth) => expiry(oauth) > expiry(best) ? oauth : best);
}

// Claude's optional banked-reset inventory. "type" alone is ambiguous:
// some Fable grants are advertised as full or weekly. Preserve the actual
// windows covered, never substitute a weekly credit for a Fable-only one.
function claudeGrantScope(grant) {
  const raw = grant.clears;
  if (raw != null && !Array.isArray(raw)) return null;
  const reported = new Set(raw || []);
  const fable = grant.gives_back_weekly === true || grant.type === 'fable' ||
    (reported.has('seven_day_overage_included') && !reported.has('seven_day'));
  const session = reported.has('five_hour');
  const weekly = reported.has('seven_day');
  if (fable) return {kind: 'fable', clears: session ? ['fable', 'session'] : ['fable']};
  const fallback = {session: ['session'], weekly: ['weekly'], full: ['session', 'weekly']};
  if (!reported.size) {
    return typeof grant.type === 'string' && Object.prototype.hasOwnProperty.call(fallback, grant.type)
      ? {kind: grant.type, clears: fallback[grant.type]} : null;
  }
  if (!weekly && !session) return null;
  const kind = weekly && session ? 'full' : weekly ? 'weekly' : 'session';
  const clears = [...fallback[kind]];
  for (const [field, scope] of [['seven_day_overage_included', 'fable'],
    ['seven_day_opus', 'opus'], ['seven_day_sonnet', 'sonnet']]) {
    if (reported.has(field)) clears.push(scope);
  }
  return {kind, clears};
}

function claudeWindow(label) {
  if (label === '5 hours') return 'session';
  if (label === 'Weekly') return 'weekly';
  if (label.startsWith('Weekly · Fable')) return 'fable';
  if (label === 'Weekly · Opus') return 'opus';
  if (label === 'Weekly · Sonnet') return 'sonnet';
}

function claudeGrantTime(value) {
  if (typeof value !== 'string' || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)$/.test(value)) return NaN;
  const [year, month, day] = value.slice(0, 10).split('-').map(Number);
  if (!day || day > new Date(Date.UTC(year, month, 0)).getUTCDate()) return NaN;
  return Date.parse(value);
}

// Recompute this on the SSH host before each claim. Never return a login,
// organization, grant ID, provider prose or raw request to the client.
function claudeGrants(block, windows, token, organization, now = Date.now()) {
  if (block?.eligible === false) return [];
  if (block?.eligible !== true || !Array.isArray(block.grants)) return null;
  const grants = [];
  const seen = new Set();
  for (const item of block.grants) {
    if (typeof item?.id !== 'string' || !/^[a-z0-9_-]{1,40}$/.test(item.id) ||
        seen.has(item.id) || item.usable_now !== true ||
        (item.paused != null && item.paused !== false) ||
        (item.gives_back_weekly != null && typeof item.gives_back_weekly !== 'boolean') ||
        !Number.isSafeInteger(item.resets_left) || item.resets_left <= 0 ||
        (item.starts_at != null && !(claudeGrantTime(item.starts_at) <= now)) ||
        (item.ends_at != null && !(claudeGrantTime(item.ends_at) > now))) continue;
    const scope = claudeGrantScope(item);
    if (!scope) continue;
    seen.add(item.id);
    const option = {...scope, count: item.resets_left, expiresAt: date(item.ends_at)};
    const affected = windows.filter(w => scope.clears.includes(claudeWindow(w.label)) &&
      w.usedPercent > 0 && (!w.resetsAt || Date.parse(w.resetsAt) > now));
    // An exhaustion-only grant cannot count towards an early reset, even
    // when the program marks the grant itself usable.
    if (item.use_requires_limit && !affected.some(w => w.usedPercent >= 100)) continue;
    if (organization && affected.length) {
      option.key = crypto.createHmac('sha256', token).update(JSON.stringify([
        organization, item.id, option, affected.map(w => [w.label, w.resetsAt, w.usedPercent >= 100]),
        windows.filter(w => ['session', 'weekly'].includes(claudeWindow(w.label)) && w.usedPercent >= 100)
          .map(w => [w.label, w.resetsAt]),
      ])).digest('hex');
    }
    grants.push({id: item.id, option});
  }
  return grants;
}

function claudeOrganization() {
  // A token override can belong to a different account from the CLI config.
  if (process.env.CLAUDE_CODE_OAUTH_TOKEN) return null;
  try {
    const dir = process.env.CLAUDE_CONFIG_DIR || os.homedir();
    const org = readJson(path.join(dir, '.claude.json')).oauthAccount?.organizationUuid;
    return typeof org === 'string' && /^[a-zA-Z0-9_-]{1,64}$/.test(org) ? org : null;
  } catch { return null; }
}

async function claudeSnapshot(token, fetch, organization, version) {
  const headers = {'anthropic-beta': 'oauth-2025-04-20'};
  const installed = /^(\d+\.\d+\.\d+)(?:\s|$)/.exec(version || '');
  if (installed) headers['User-Agent'] = `claude-cli/${installed[1]} (external, cli)`;
  const url = 'https://api.anthropic.com/api/oauth/usage';
  let data;
  try {
    data = await fetch(url + '?cedar_ember=1&skip_spend=1', {token, headers});
  } catch (error) {
    // If the optional parameters stop being accepted, retain ordinary
    // usage. Never retry a throttle, authentication failure or claim.
    if (![400, 404, 422].includes(error?.statusCode)) throw error;
    return {usage: claudeUsage(await fetch(url, {token, headers})), grants: null, headers};
  }
  const usage = claudeUsage(data);
  const grants = claudeGrants(data.cedar_ember, usage.windows, token, organization);
  if (grants) usage.claudeResets = grants.map(g => g.option);
  return {usage, grants, headers};
}

async function fetchAnthropicOAuthUsage(token, fetch = requestJson) {
  return (await claudeSnapshot(token, fetch, null)).usage;
}

// Only the explicit reset command calls this. A lost response must not make
// a second attempt spend another unit of the same multi-use grant.
async function consumeClaudeReset(key, version, fetch = requestJson, options = {}) {
  try {
    const organization = claudeOrganization();
    if (!organization) return 'changed';
    const token = (await claudeOAuth(options))?.accessToken;
    if (!token) return 'changed';
    const {grants, headers} = await claudeSnapshot(token, fetch, organization, version);
    const grant = grants?.find(g => g.option.key === key);
    if (!grant || !key) return 'changed';
    const digest = crypto.createHash('sha256').update(JSON.stringify([
      'monkeyssh-claude', organization, grant.id, grant.option.count, grant.option.expiresAt,
    ])).digest('hex');
    const requestId = `${digest.slice(0,8)}-${digest.slice(8,12)}-5${digest.slice(13,16)}-a${digest.slice(17,20)}-${digest.slice(20,32)}`;
    const result = await fetch(`https://api.anthropic.com/api/organizations/${organization}/reset_rate_limits`, {
      token, headers, timeoutMs: 18000,
      body: {program: 'cedar_ember', grant_id: grant.id, request_id: requestId},
    });
    switch (result?.result) {
      case 'reset': return 'reset';
      case 'already_used': return 'alreadyRedeemed';
      case 'not_limited': return 'nothingToReset';
      case 'ineligible': return 'noCredit';
      case 'cooldown': return 'cooldown';
      default: return 'unknown';
    }
  } catch (error) {
    return error?.message === 'rateLimited' ? 'cooldown' : 'unknown';
  }
}

async function fetchChatGPTPlanUsage(token, account, fetch = requestJson) {
  return codexOAuthUsage(await fetch('https://chatgpt.com/backend-api/wham/usage', {
    token, headers: account ? {'ChatGPT-Account-Id': account} : {},
  }));
}

async function claude(fetch = requestJson, options = {}) {
  const token = process.env.CLAUDE_CODE_OAUTH_TOKEN || (await claudeOAuth(options))?.accessToken;
  if (!token) throw new Error('signInRequired');
  return (await claudeSnapshot(token, fetch, claudeOrganization(), options.version)).usage;
}

// Provider-specific account readers. Authentication is read only; never refreshed.
const providerNames = {
  anthropic: 'Anthropic', openai: 'OpenAI', 'openai-codex': 'OpenAI Codex',
  'github-copilot': 'GitHub Copilot', copilot: 'GitHub Copilot', 'google-antigravity': 'Google Antigravity',
  'google-gemini-cli': 'Google Gemini', google: 'Google', openrouter: 'OpenRouter',
  nous: 'Nous', xai: 'xAI', groq: 'Groq', mistral: 'Mistral', deepseek: 'DeepSeek',
  opencode: 'OpenCode', 'opencode-go': 'OpenCode Go', ollama: 'Ollama',
};
const label = (value, fallback) => typeof value === 'string' && value.trim()
  ? value.replace(/[\x00-\x1f\x7f]/g, '').slice(0, 65) : fallback;
const statusOf = error => ['signInRequired', 'rateLimited', 'needsRunning', 'notReported'].includes(error?.message)
  ? error.message : 'unavailable';
const milliseconds = value => {
  const n = typeof value === 'string' && /^\d+$/.test(value) ? Number(value) : number(value);
  return n != null && n > 0 ? date(n / 1000) : null;
};
function budget(label, used, limit, resetsAt, unit) {
  return {label, used, limit, unit, resetsAt,
    usedPercent: used != null && limit > 0 ? 100 * used / limit : null};
}
function grokUsage(data) {
  if (!data || typeof data !== 'object') return {windows: []};
  if (data.config && typeof data.config === 'object') {
    const c = data.config;
    const cents = x => x && typeof x === 'object' ? (number(x.val) ?? (Object.keys(x).length === 0 ? 0 : null)) : null;
    const windows = [];
    const used = cents(c.used), cap = cents(c.monthlyLimit);
    const percent = number(c.creditUsagePercent);
    const reset = date(c.currentPeriod?.end || c.billingPeriodEnd);
    if (percent != null || (cap > 0 && used != null) || reset) {
      windows.push({...budget('Included credits', percent != null || used == null ? null : used / 100,
        percent != null || cap == null ? null : cap / 100, reset, 'USD'), usedPercent: percent ?? (cap > 0 && used != null ? used / cap * 100 : null)});
    }
    const demandUsed = cents(c.onDemandUsed), demandCap = cents(c.onDemandCap);
    if (demandCap > 0 && demandUsed != null) windows.push(budget('On-demand spending', demandUsed / 100, demandCap / 100, reset, 'USD'));
    const prepaid = cents(c.prepaidBalance);
    if (prepaid != null) windows.push({label: 'Prepaid balance', remaining: prepaid / 100, unit: 'USD'});
    return {windows};
  }
  const kind = data.status ?? data.kind ?? data.type;
  if (['managedByTeam', 'apiKey', 'modelEndpoint', 'selfMetered', 'noBillingData'].includes(kind)) {
    return {windows: [], status: 'notReported'};
  }
  const plan = data.planUsage && typeof data.planUsage === 'object' ? data.planUsage :
    data.plan && typeof data.plan === 'object' ? data.plan : data;
  const windows = [];
  const percent = number(plan.usedPercent);
  const reset = milliseconds(plan.resetsAtMs) ?? date(plan.resetsAt);
  const period = typeof plan.period === 'string' ? plan.period.toLowerCase() : '';
  const planLabel = period === 'weekly' ? 'Weekly limit' :
    period === 'monthly' ? 'Monthly limit' : 'Included credits';
  if (percent != null || (period && reset)) {
    windows.push({label: planLabel, usedPercent: percent, resetsAt: reset});
  }
  const onDemand = plan.onDemand ?? data.onDemand;
  if (onDemand && typeof onDemand === 'object') {
    const demandUsed = number(onDemand.usedCents), demandCap = number(onDemand.limitCents);
    if (demandCap > 0 && demandUsed != null) {
      windows.push(budget('On-demand spending', demandUsed / 100, demandCap / 100, reset, 'USD'));
    }
  }
  return {windows};
}
async function grok(
  executable = '',
  env = undefined,
  {
    run = runJson,
    fetch = requestJson,
    timeoutMs = 14000,
    cliTimeoutMs,
  } = {},
) {
  const totalBudget = Math.max(100, timeoutMs);
  const deadline = Date.now() + totalBudget;
  if (executable) {
    // Cap the CLI probe so a hang still leaves time for the legacy billing
    // fallback and remote shell startup within the outer 18s command timeout.
    const cliCap = cliTimeoutMs ?? Math.min(6000, Math.floor(totalBudget / 2));
    const cliBudget = Math.min(cliCap, deadline - Date.now());
    if (cliBudget >= 100) {
      try {
        const result = grokUsage(await run(
          executable, ['--no-auto-update', 'usage', '--json'], JSON.parse, cliBudget, env));
        if (result.windows.length || result.status) return result;
      } catch (error) {
        if (error?.message === 'rateLimited') throw error;
      }
    }
  }
  const data = readJson(path.join(process.env.GROK_HOME || path.join(os.homedir(), '.grok'), 'auth.json'));
  const scope = Object.keys(data).find(x => x.startsWith('https://auth.x.ai::')) || 'https://accounts.x.ai/sign-in';
  const token = data[scope]?.key;
  if (!token) throw new Error(data['xai::api_key'] ? 'notReported' : 'signInRequired');
  const remaining = deadline - Date.now();
  if (remaining <= 250) throw new Error('timeout');
  return grokUsage(await fetch('https://cli-chat-proxy.grok.com/v1/billing?format=credits', {
    token,
    headers: {'x-xai-token-auth': 'xai-grok-cli'},
    timeoutMs: Math.min(8000, remaining),
  }));
}
function cursorUsage(data) {
  const policy = data.usageLimitPolicyStatus || data;
  // Proto3 omits false scalars. An empty valid policy means no slow-pool restriction.
  return {windows: [{label: 'Account access', restricted: policy.isInSlowPool === true,
    resetsAt: milliseconds(policy.resetAtMs)}]};
}
async function cursor(fetch = requestJson) {
  let token = process.env.CURSOR_AUTH_TOKEN;
  if (!token) {
    const dir = process.platform === 'darwin' ? path.join(os.homedir(), '.cursor') :
      process.platform === 'win32' ? path.join(process.env.APPDATA || path.join(os.homedir(), 'AppData', 'Roaming'), 'Cursor') :
        path.join(process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config'), 'cursor');
    const credentials = readJson(path.join(dir, 'auth.json'));
    token = (await keychain('cursor-access-token', 'cursor-user')) || credentials.accessToken;
    if (!token) throw new Error(credentials.apiKey || process.env.CURSOR_API_KEY ? 'notReported' : 'signInRequired');
  }
  return cursorUsage(await fetch('https://api2.cursor.sh/aiserver.v1.DashboardService/GetUsageLimitPolicyStatus', {
    token, headers: {'Connect-Protocol-Version': '1'}, body: {},
  }));
}
function antigravityUsage(data) {
  const commandData = data?.command?.name === 'usage' && data.command.data && typeof data.command.data === 'object'
    ? data.command.data : null;
  const summary = commandData || data?.response || data?.summary || data || {};
  const windows = [];
  for (const group of summary.groups || []) {
    const groupName = group.displayName || group.name || 'Quota';
    for (const bucket of group.buckets || []) {
      const fraction = number(bucket.remainingFraction ?? bucket.remaining_fraction);
      if (bucket.disabled || fraction == null || fraction < 0 || fraction > 1) continue;
      windows.push({label: label(`${groupName} · ${bucket.displayName || bucket.name || 'Limit'}`, 'Quota'),
        usedPercent: (1 - fraction) * 100, resetsAt: date(bucket.resetTime ?? bucket.reset_time)});
    }
  }
  for (const model of data?.userStatus?.cascadeModelConfigData?.clientModelConfigs || []) {
    const fraction = number(model.quotaInfo?.remainingFraction);
    if (fraction == null || fraction < 0 || fraction > 1) continue;
    windows.push({label: label(model.label, 'Model quota'), usedPercent: (1 - fraction) * 100,
      resetsAt: date(model.quotaInfo.resetTime)});
  }
  // Top-level summary buckets and Gemini / Antigravity OAuth model buckets.
  if (!windows.length) {
    for (const bucket of summary.buckets || data?.buckets || []) {
      const fraction = number(bucket.remainingFraction ?? bucket.remaining_fraction);
      if (bucket.disabled || fraction == null || fraction < 0 || fraction > 1) continue;
      windows.push({label: label(bucket.displayName || bucket.name || bucket.modelId, 'Model quota'),
        usedPercent: (1 - fraction) * 100, resetsAt: date(bucket.resetTime ?? bucket.reset_time)});
    }
  }
  return {windows};
}
// agy 1.1.11+ answers `-p /usage --output-format json` natively without
// starting a conversation or spending quota. Earlier versions, prereleases
// before 1.1.11, and desktop launchers must fail closed so `/usage` is never
// sent as literal prompt text.
function parseAntigravityVersion(versionText) {
  const text = String(versionText || '').trim();
  const match = /^(?:(?:agy|antigravity(?:-cli)?)\s+)?v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/i.exec(text);
  if (!match) return null;
  return {major: Number(match[1]), minor: Number(match[2]), patch: Number(match[3]), prerelease: match[4] || null};
}
function antigravityVersionAtLeast(version, minMajor, minMinor, minPatch) {
  if (!version) return false;
  if (version.major !== minMajor) return version.major > minMajor;
  if (version.minor !== minMinor) return version.minor > minMinor;
  if (version.patch !== minPatch) return version.patch > minPatch;
  return !version.prerelease;
}
function antigravitySupportsHeadlessUsage(versionText) {
  return antigravityVersionAtLeast(parseAntigravityVersion(versionText), 1, 1, 11);
}
async function antigravityCli(executable, run = runJson, deadline = Date.now() + 14000, versionTimeoutMs = 3000, env = AGENT_PROBES.antigravity.env, versionHint = null) {
  if (!executable) return null;
  // A normalized or persisted version hint can only reject known-old builds
  // early; always validate raw live `--version` output before invoking
  // `-p /usage` so desktop launchers or downgraded binaries fail closed.
  const hintedVersion = versionHint ? parseAntigravityVersion(String(versionHint)) : null;
  if (hintedVersion && !antigravityVersionAtLeast(hintedVersion, 1, 1, 11)) return null;
  const versionRemaining = deadline - Date.now();
  if (versionRemaining <= 250) throw new Error('timeout');
  let versionText = '';
  try { versionText = await run(executable, ['--version'], String, Math.min(versionTimeoutMs, versionRemaining), env); } catch { return null; }
  const version = parseAntigravityVersion(versionText);
  if (!antigravityVersionAtLeast(version, 1, 1, 11)) return null;
  const remaining = deadline - Date.now();
  if (remaining <= 250) throw new Error('timeout');
  const args = ['-p', '/usage', '--output-format', 'json'];
  // 1.1.28+ supports --print-timeout so detached runs still self-terminate if
  // the enclosing SSH session drops before node's own timer fires.
  if (antigravityVersionAtLeast(version, 1, 1, 28)) {
    args.push('--print-timeout', `${Math.max(1, Math.floor(remaining / 1000))}s`);
  }
  return new Promise((resolve, reject) => {
    const child = spawnAgent(executable, args, ['pipe', 'pipe', 'pipe'], env);
    let stdout = '', stderr = '', done = false;
    const finish = (error, result) => {
      if (done) return;
      done = true; clearTimeout(timer); stop(child);
      error ? reject(error) : resolve(result);
    };
    const timer = setTimeout(() => finish(new Error('timeout')), remaining);
    child.on('error', () => finish(new Error('unavailable')));
    child.stdin.on('error', () => {});
    child.stdin.end();
    child.stdout.on('data', chunk => {
      stdout += chunk;
      if (stdout.length > 1024 * 1024) finish(new Error('unavailable'));
    });
    child.stderr.on('data', chunk => {
      if (stderr.length < 65536) stderr += chunk;
      // Headless print mode waits up to 60s for login when signed out.
      if (/authentication required|please sign in|not logged in/i.test(stderr)) {
        finish(new Error('signInRequired'));
      }
    });
    child.on('close', code => {
      if (code === 0) {
        try {
          const data = JSON.parse(stdout);
          if (data?.command?.name !== 'usage' || !data.command.data) {
            return finish(new Error('unavailable'));
          }
          return finish(null, antigravityUsage(data));
        } catch {
          return finish(new Error('unavailable'));
        }
      }
      if (code === 2 && /aistudio\.google\.com\/usage|gemini_api_key|api key/i.test(`${stderr}\n${stdout}`)) {
        return finish(null, {windows: [], status: 'notReported'});
      }
      if (/authentication required|please sign in|not logged in|unauthenticated/i.test(stderr)) {
        return finish(new Error('signInRequired'));
      }
      if (/"code"\s*:\s*429\b|\b(?:http|status(?:\s+code)?)\s*[:=]?\s*429\b|too many requests|resource_exhausted|rate.?limit/i.test(stderr)) {
        return finish(new Error('rateLimited'));
      }
      finish(new Error('unavailable'));
    });
  });
}
function extractAntigravityCsrf(args) {
  const match = /--csrf_token(?:=|\s+)(?:"([^"]+)"|'([^']+)'|([^\s'"]+))/.exec(args || '');
  return match ? (match[1] || match[2] || match[3]) : null;
}
function normalizeLoopbackHost(rawHost, family = null) {
  const host = String(rawHost || '').trim().replace(/^\[|\]$/g, '').toLowerCase();
  if (host === '127.0.0.1' || host === '0.0.0.0' || host === '::ffff:127.0.0.1') return '127.0.0.1';
  if (host === '::1' || host === '::') return '::1';
  if (host === '*') return family === 'IPv6' ? '::1' : family === 'IPv4' ? '127.0.0.1' : null;
  return null;
}
function parseAntigravityLsof(output, csrf = null, defaultPid = null) {
  const listeners = [];
  let pid = defaultPid != null ? Number(defaultPid) : null;
  let family = null;
  for (const row of String(output || '').split('\n')) {
    if (row.startsWith('p')) {
      const parsed = Number(row.slice(1).trim());
      pid = Number.isInteger(parsed) && parsed > 0 ? parsed : pid;
      continue;
    }
    if (row.startsWith('f')) { family = null; continue; }
    if (row.startsWith('t')) { family = row.slice(1).trim(); continue; }
    if (!row.startsWith('n')) continue;
    const match = /^n(.+):(\d+)$/.exec(row.trim());
    if (!match) continue;
    const host = normalizeLoopbackHost(match[1], family);
    const port = Number(match[2]);
    if (host && Number.isInteger(port) && port > 0) {
      listeners.push({host, port, ...(csrf ? {csrf} : {}), ...(pid != null ? {pid} : {})});
    }
  }
  return listeners;
}
function parseAntigravityProcNet(content, ipv6, sockets, csrf = null, pid = null) {
  const listeners = [];
  const pidNum = pid != null && Number.isInteger(Number(pid)) && Number(pid) > 0 ? Number(pid) : null;
  for (const row of String(content || '').split('\n')) {
    const fields = row.trim().split(/\s+/);
    if (fields[3] !== '0A' || !sockets.has(fields[9])) continue;
    const [addrHex, portHex] = (fields[1] || '').split(':');
    const port = parseInt(portHex, 16);
    if (!Number.isInteger(port) || port <= 0) continue;
    const upper = (addrHex || '').toUpperCase();
    let host = null;
    if (!ipv6) {
      if (upper === '0100007F' || upper === '00000000') host = '127.0.0.1';
    } else {
      if (upper === '00000000000000000000000001000000' || upper === '00000000000000000000000000000000') host = '::1';
      else if (upper === '0000000000000000FFFF00000100007F') host = '127.0.0.1';
    }
    if (host) listeners.push({host, port, ...(csrf ? {csrf} : {}), ...(pidNum != null ? {pid: pidNum} : {})});
  }
  return listeners;
}
function parseAntigravityWindowsListeners(rows) {
  const seen = new Map();
  for (const row of [].concat(rows || [])) {
    if (!row || typeof row !== 'object') continue;
    const host = normalizeLoopbackHost(row.LocalAddress);
    const port = Number(row.LocalPort);
    if (!host || !Number.isInteger(port) || port <= 0) continue;
    const csrf = extractAntigravityCsrf(row.CommandLine);
    const rawPid = row.OwningProcess ?? row.ProcessId ?? row.pid;
    const pid = rawPid != null && Number.isInteger(Number(rawPid)) && Number(rawPid) > 0 ? Number(rawPid) : null;
    seen.set(`${host}:${port}`, {host, port, ...(csrf ? {csrf} : {}), ...(pid != null ? {pid} : {})});
  }
  return [...seen.values()];
}
async function antigravityPorts(deadline = Date.now() + 4000) {
  const scanDeadline = Math.min(deadline, Date.now() + 4000);
  const command = (exe, args) => {
    const remaining = scanDeadline - Date.now();
    if (remaining <= 100) throw new Error('unavailable');
    return execFileText(exe, args, {
      timeout: Math.min(2000, remaining), maxBuffer: 1024 * 1024,
    });
  };
  if (process.platform === 'win32') {
    const script = "$procs = @{}; Get-CimInstance Win32_Process -Filter \"Name='agy.exe' OR Name='antigravity.exe' OR Name='antigravity-cli.exe'\" -ErrorAction SilentlyContinue | ForEach-Object { $procs[[int]$_.ProcessId] = [string]$_.CommandLine }; if ($procs.Count -eq 0) { '[]'; exit 0 }; @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { $procs.ContainsKey([int]$_.OwningProcess) } | ForEach-Object { @{ OwningProcess = [int]$_.OwningProcess; LocalAddress = $_.LocalAddress; LocalPort = $_.LocalPort; CommandLine = $procs[[int]$_.OwningProcess] } }) | ConvertTo-Json -Compress";
    try { return parseAntigravityWindowsListeners(JSON.parse(await command('powershell.exe', ['-NoProfile', '-NonInteractive', '-EncodedCommand', Buffer.from(script, 'utf16le').toString('base64')]))); } catch { return []; }
  }
  const listeners = new Map();
  let processes;
  try { processes = (await command('ps', ['-axo', 'pid=,comm='])).split('\n'); } catch { return []; }
  for (const line of processes) {
    if (Date.now() > scanDeadline) throw new Error('unavailable');
    const match = /^\s*(\d+)\s+(.+)$/.exec(line);
    if (!match || !['agy', 'antigravity', 'antigravity-cli'].includes(path.basename(match[2].trim()))) continue;
    const pid = match[1];
    let csrf = null;
    try { csrf = extractAntigravityCsrf(await command('ps', ['-p', pid, '-o', 'args='])); } catch {}
    try {
      if (process.platform === 'darwin') {
        const output = await command('lsof', ['-a', '-p', pid, '-iTCP', '-sTCP:LISTEN', '-n', '-P', '-Fnt']);
        for (const item of parseAntigravityLsof(output, csrf, pid)) listeners.set(`${item.host}:${item.port}`, item);
      } else {
        const fds = path.join('/proc', pid, 'fd');
        const entries = await fs.promises.readdir(fds);
        const sockets = new Set();
        for (const fd of entries) {
          if (Date.now() > scanDeadline) throw new Error('unavailable');
          try {
            const m = /^socket:\[(\d+)\]$/.exec(await fs.promises.readlink(path.join(fds, fd)));
            if (m) sockets.add(m[1]);
          } catch {}
        }
        for (const [version, ipv6] of [['tcp', false], ['tcp6', true]]) {
          if (Date.now() > scanDeadline) throw new Error('unavailable');
          const content = await fs.promises.readFile(path.join('/proc', pid, 'net', version), 'utf8');
          for (const item of parseAntigravityProcNet(content, ipv6, sockets, csrf, pid)) listeners.set(`${item.host}:${item.port}`, item);
        }
      }
    } catch {}
  }
  return [...listeners.values()];
}
async function antigravityLocal(ports, request = requestJson, deadline = Date.now() + 10000) {
  if (!ports.length) return {windows: []};
  // Group endpoints belonging to the same server process so dual-stack or
  // multi-port listeners on one instance are tried as alternatives, not duplicated.
  const groups = new Map();
  for (const [index, entry] of ports.slice(0, 16).entries()) {
    const key = typeof entry === 'object' && entry?.pid != null ? `pid:${entry.pid}` : `entry:${index}`;
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(entry);
  }
  const results = await Promise.all([...groups.values()].map(async entries => {
    for (const entry of entries) {
      const port = typeof entry === 'number' ? entry : entry.port;
      const host = typeof entry === 'object' && entry?.host ? normalizeLoopbackHost(entry.host) : '127.0.0.1';
      if (!host || !Number.isInteger(port) || port <= 0) continue;
      const urlHost = host === '::1' ? '[::1]' : '127.0.0.1';
      const csrf = typeof entry === 'object' && entry ? entry.csrf : null;
      const headers = csrf ? {'x-codeium-csrf-token': csrf} : {};
      for (const scheme of ['https', 'http']) {
        for (const [method, body] of [
          ['RetrieveUserQuotaSummary', {forceRefresh: true}],
          ['GetUserStatus', {metadata: {ideName: 'antigravity', extensionName: 'antigravity', ideVersion: 'unknown', locale: 'en'}}],
        ]) {
          const remaining = deadline - Date.now();
          if (remaining <= 150) return {windows: []};
          try {
            const result = antigravityUsage(await request(`${scheme}://${urlHost}:${port}/exa.language_server_pb.LanguageServerService/${method}`,
              {local: true, headers, body, timeoutMs: Math.min(2500, remaining)}));
            if (result.windows.length) return result;
          } catch {}
        }
      }
    }
    return {windows: []};
  }));
  // Multiple running servers can use different accounts. Do not silently choose one.
  const active = results.filter(r => r.windows.length);
  return {windows: active.flatMap((r, i) => r.windows.map(w => ({...w,
    label: active.length > 1 ? `Instance ${i + 1} · ${w.label}` : w.label}))) };
}
async function antigravity(executable = '', options = {}) {
  if (Array.isArray(executable)) {
    const result = await antigravityLocal(executable, typeof options === 'function' ? options : requestJson);
    if (!executable.length) throw new Error('needsRunning');
    return result;
  }
  const {
    ports = antigravityPorts,
    request = requestJson,
    cli = antigravityCli,
    timeoutMs = 14000,
    versionTimeoutMs = 3000,
    env = AGENT_PROBES.antigravity.env,
    versionHint = null,
  } = options;
  const deadline = Date.now() + timeoutMs;

  let cliError = null;
  let cliSupported = false;
  if (executable) {
    try {
      const cliResult = await cli(executable, runJson, deadline, versionTimeoutMs, env, versionHint);
      if (cliResult != null) {
        cliSupported = true;
        if (cliResult.windows?.length || cliResult.status) return cliResult;
      }
    } catch (error) {
      cliSupported = true;
      if (['signInRequired', 'rateLimited', 'notReported'].includes(error?.message)) throw error;
      cliError = error;
    }
  }

  // Skip local fallback if a modern CLI already timed out or exhausted the shared deadline.
  let running = [];
  if (!(cliSupported && cliError?.message === 'timeout') && deadline - Date.now() > 500) {
    running = typeof ports === 'function' ? await ports(deadline) : ports;
    if (running.length) {
      const localResult = await antigravityLocal(running, request, deadline);
      if (localResult.windows.length) return localResult;
    }
  }

  if (cliError) throw cliError;
  if (cliSupported || running.length) return {windows: []};
  throw new Error('needsRunning');
}
function openclawUsage(data) {
  const usage = data.usage;
  if (!usage || !Array.isArray(usage.providers)) return {windows: [], status: 'unavailable'};
  const windows = [], notices = [];
  for (const provider of usage.providers) {
    const name = providerNames[provider.provider] || 'Provider';
    const before = windows.length;
    for (const w of provider.windows || []) {
      if (number(w.usedPercent) == null) continue;
      windows.push({label: `${name} · ${label(w.label, 'Quota')}`.slice(0, 100),
        usedPercent: w.usedPercent, resetsAt: milliseconds(w.resetAt)});
    }
    for (const b of provider.billing || []) {
      if (b.unit !== 'USD') continue;
      if (b.type === 'balance' && number(b.amount) != null) windows.push({label: `${name} · Balance`, remaining: b.amount, unit: 'USD'});
      if (b.type === 'budget' && number(b.used) != null && number(b.limit) > 0) windows.push(budget(`${name} · Budget`, b.used, b.limit, milliseconds(b.resetAt), 'USD'));
    }
    if (provider.error || windows.length === before) notices.push({provider: name,
      status: provider.error ? 'unavailable' : 'notReported'});
  }
  return {windows, notices, status: windows.length ? 'available' : notices.length ? 'notReported' : usage.refreshing ? 'unavailable' : 'noAccounts'};
}
// Muse 1.4.13+ prints its subscription allowance as one JSON object: the
// SubscriptionUsage of its protocol, or a usage/read result that wraps it.
function museUsage(data) {
  const usage = data?.usage && typeof data.usage === 'object' ? data.usage : data;
  const windows = [];
  const current = usage?.window;
  const hasWeekly = number(usage?.weekly?.usedPercent) != null;
  if (number(current?.usedPercent) != null) {
    const durationLabel = formatWindowDuration(current.windowDurationMins, 'Current window');
    windows.push({
      // Keep Muse's rolling window distinct from its separate weekly bucket so
      // a 10,080-minute current window never collides on `'Weekly'` and hides
      // the weekly ring.
      label: hasWeekly && durationLabel === 'Weekly' ? 'Current window' : durationLabel,
      usedPercent: current.usedPercent, resetsAt: milliseconds(current.resetsAtMs),
    });
  }
  if (hasWeekly) {
    windows.push({label: 'Weekly', usedPercent: usage.weekly.usedPercent, resetsAt: milliseconds(usage.weekly.resetsAtMs)});
  }
  return windows.length ? {windows} : {windows: [], status: 'notReported'};
}
// OpenCode 2.2's experimental.usage.limits reports the active OpenCode Console
// sign-in: the Go plan's meters (rolling is its five-hour limit) and the
// workspace's spending budgets. data is null without a Console sign-in.
function openCodeLimitsUsage(response) {
  const data = response?.data;
  const windows = [];
  for (const [key, name] of [['rolling', '5 hours'], ['weekly', 'Weekly'], ['monthly', 'Monthly']]) {
    const meter = data?.go?.[key];
    if (number(meter?.percent) != null) windows.push({label: `Go · ${name}`, usedPercent: meter.percent, resetsAt: milliseconds(meter.resetsAt)});
  }
  for (const b of Array.isArray(data?.budgets) ? data.budgets : []) {
    if (!(number(b?.limit) > 0)) continue;
    const reset = milliseconds(b.resetsAt), models = Array.isArray(b.models) ? b.models : [];
    if (b.per === 'model') {
      // The limit applies to each model on its own.
      for (const m of models) if (number(m?.spent) != null) windows.push(budget(`Budget · ${label(m.name, 'Model')}`, m.spent, b.limit, reset, 'USD'));
    } else if (number(b.spent) != null) {
      const names = b.coverage === 'models' ? models.map(m => label(m?.name, '')).filter(Boolean).join(', ') : '';
      windows.push(budget(names ? `Budget · ${names}` : 'Budget', b.spent, b.limit, reset, 'USD'));
    }
  }
  return windows.length ? {windows} : {windows: [], status: 'notReported'};
}
function codexOAuthUsage(data) {
  const convert = bucket => ({primary: convertWindow(bucket?.primary_window), secondary: convertWindow(bucket?.secondary_window)});
  const convertWindow = w => w && ({usedPercent: w.used_percent,
    windowDurationMins: w.limit_window_seconds / 60, resetsAt: w.reset_at});
  const buckets = {codex: convert(data.rate_limit)};
  for (const [i, item] of (data.additional_rate_limits || []).entries()) {
    buckets[label(item.limit_name, `Additional limit ${i + 1}`)] = convert(item.rate_limit);
  }
  return codexUsage({rateLimitsByLimitId: buckets,
    rateLimitResetCredits: {availableCount: data.rate_limit_reset_credits?.available_count}});
}
function copilotOAuthUsage(data) {
  return copilotUsage({quotaSnapshots: Object.fromEntries(Object.entries(data.quota_snapshots || {}).map(([id, w]) => [id, {
    isUnlimitedEntitlement: w.unlimited, remainingPercentage: w.percent_remaining,
    usedRequests: number(w.entitlement) != null && number(w.remaining) != null ? w.entitlement - w.remaining : null,
    entitlementRequests: w.entitlement, overageAllowedWithExhaustedQuota: w.overage_permitted,
    resetDate: data.quota_reset_date,
  }]))});
}
function openrouterUsage(data) {
  const d = data.data || {};
  if (number(d.limit) > 0 && number(d.usage) != null) return {windows: [budget('Key spending limit', d.usage, d.limit, null, 'USD')]};
  if (number(d.limit_remaining) != null) return {windows: [{label: 'Key balance', remaining: d.limit_remaining, unit: 'USD'}]};
  return {windows: [], status: 'notReported'};
}
function nousUsage(data) {
  const subscription = data.subscription || {}, access = data.paid_service_access || {};
  const cap = number(subscription.monthly_credits), remaining = number(subscription.credits_remaining);
  const windows = [];
  if (cap > 0 && remaining != null && remaining <= cap) windows.push(budget('Subscription credits', cap - remaining, cap, date(subscription.current_period_end), 'USD'));
  else if (remaining != null) windows.push({label: 'Subscription balance', remaining, unit: 'USD'});
  if (number(access.purchased_credits_remaining) != null) windows.push({label: 'Purchased balance', remaining: access.purchased_credits_remaining, unit: 'USD'});
  if (number(access.member_spend_cap_usd) > 0 && number(access.member_spend_usd) != null) windows.push(budget('Member spending limit', access.member_spend_usd, access.member_spend_cap_usd, null, 'USD'));
  return {windows};
}
// Claims are only read to pick an account; tokens are never verified or emitted.
function jwtClaims(token) {
  try { return JSON.parse(Buffer.from(String(token).split('.')[1], 'base64url').toString()) || {}; } catch { return {}; }
}
function chatGPTAccount(credential) {
  const c = credential?.tokens || credential || {};
  const token = c.access || c.access_token || c.accessToken;
  const claims = jwtClaims(token), auth = claims['https://api.openai.com/auth'] || {};
  const account = c.accountId || c.account_id || auth.chatgpt_account_id;
  // The probe never refreshes. Pi stops refreshing its legacy Codex sign-in once unused.
  if (!token || !account || (number(claims.exp) != null && claims.exp * 1000 <= Date.now())) return null;
  return {token, account, users: [auth.user_id, auth.chatgpt_user_id].filter(x => typeof x === 'string')};
}
// Pi 0.99+ signs in with ChatGPT on its `openai` provider. That token only reaches
// the Responses API, which the Codex backend serves from the plan's allowance, so
// read that allowance through a Codex sign-in for the same ChatGPT user.
async function chatGPTPlanUsage(token, accounts, fetch) {
  const me = await fetch('https://api.openai.com/v1/me', {token});
  let codexCli = {};
  try { codexCli = readJson(path.join(process.env.CODEX_HOME || path.join(os.homedir(), '.codex'), 'auth.json')); } catch {}
  const codex = [...accounts.filter(([id]) => id === 'openai' || id === 'openai-codex').map(([, c]) => c), codexCli]
    .map(chatGPTAccount).find(a => a && typeof me?.id === 'string' && a.users.includes(me.id));
  if (!codex) return {windows: [], status: 'notReported'};
  return fetchChatGPTPlanUsage(codex.token, codex.account, fetch);
}
async function providerUsage(id, credential, fetch = requestJson, accounts = []) {
  const c = credential.tokens || credential;
  const token = c.access || c.access_token || c.accessToken;
  const oauth = credential.type === 'oauth' || credential.auth_type === 'oauth' || Boolean(token);
  if (oauth && token) {
    if (id === 'anthropic') return fetchAnthropicOAuthUsage(token, fetch);
    if (id === 'openai' || id === 'openai-codex') {
      const claims = jwtClaims(token);
      // scope is a space-separated string or, in OpenCode 2's tokens, an array.
      if ([].concat(claims.scope ?? []).flatMap(x => String(x).split(/\s+/)).includes('chatgpt.tokens.use.direct')) {
        return chatGPTPlanUsage(token, accounts, fetch);
      }
      const account = c.accountId || c.account_id || claims['https://api.openai.com/auth']?.chatgpt_account_id;
      return fetchChatGPTPlanUsage(token, account, fetch);
    }
    if (id === 'github-copilot' || id === 'copilot') {
      const githubToken = [c.refresh, c.refresh_token, token].find(x => typeof x === 'string' && /^(ghu_|gho_|ghp_|github_pat_)/.test(x));
      if (!githubToken) throw new Error('unavailable');
      return copilotOAuthUsage(await fetch('https://api.github.com/copilot_internal/user', {token: githubToken}));
    }
    if (['google-antigravity', 'google-gemini-cli'].includes(id)) return antigravityUsage(await fetch(
      'https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota', {token,
        body: c.projectId ? {project: c.projectId} : {}}));
    if (id === 'nous') return nousUsage(await fetch('https://portal.nousresearch.com/api/oauth/account', {token}));
  }
  if (id === 'openrouter') {
    const key = c.key || c.api_key;
    // Some tools allow shell commands as keys. Never evaluate those commands.
    if (typeof key === 'string' && key.startsWith('sk-or-')) return openrouterUsage(await fetch('https://openrouter.ai/api/v1/key', {token: key}));
  }
  return {windows: [], status: oauth && !token ? 'signInRequired' : 'notReported'};
}
// Hermes's own rule (hermes_constants.get_hermes_home): HERMES_HOME, else
// %LOCALAPPDATA%\hermes on Windows and ~/.hermes elsewhere.
function hermesHome(env = process.env, platform = process.platform, home = os.homedir()) {
  const configured = (env.HERMES_HOME || '').trim();
  if (configured) return configured;
  if (platform !== 'win32') return path.join(home, '.hermes');
  const local = (env.LOCALAPPDATA || '').trim();
  return path.win32.join(local || path.win32.join(home, 'AppData', 'Local'), 'hermes');
}

function filterAuthEntries(data) {
  return Object.entries(data).filter(([, c]) => c && typeof c === 'object' && ['oauth', 'api', 'api_key', 'wellknown'].includes(c.type));
}

const ACCOUNT_READERS = {
  opencode() {
    let data;
    // Match OpenCode's Auth.all override and XDG data directory on every OS.
    if (process.env.OPENCODE_AUTH_CONTENT) {
      try { data = parseCredentials(process.env.OPENCODE_AUTH_CONTENT); } catch {}
    }
    data ||= readJson(path.join(process.env.XDG_DATA_HOME || path.join(os.homedir(), '.local', 'share'), 'opencode', 'auth.json'));
    return filterAuthEntries(data);
  },
  pi() {
    const data = readJson(path.join(process.env.PI_CODING_AGENT_DIR || path.join(os.homedir(), '.pi', 'agent'), 'auth.json'));
    return filterAuthEntries(data);
  },
  hermes() {
    const data = readJson(path.join(hermesHome(), 'auth.json'));
    const entries = [];
    for (const [provider, state] of Object.entries(data.providers || {})) if (state && typeof state === 'object') entries.push([provider, state]);
    for (const [provider, pool] of Object.entries(data.credential_pool || {})) {
      if (Array.isArray(pool)) for (const state of pool) if (state && typeof state === 'object') entries.push([provider, state]);
    }
    // Same credentials may be present in both active state and the account pool.
    const seen = new Set();
    return entries.filter(([provider, c]) => {
      const token = c.tokens || c;
      const key = JSON.stringify([provider, token.access || token.access_token || token.key || token.api_key]);
      if (seen.has(key)) return false; seen.add(key); return true;
    });
  },
};

function configuredAccounts(id) {
  return Object.prototype.hasOwnProperty.call(ACCOUNT_READERS, id) ? ACCOUNT_READERS[id]() : [];
}
// OpenCode 2 moved saved accounts from auth.json into its database and prints
// them with `auth export`. --standalone uses a private server instead of
// starting the background service. Only OpenCode 1, which has no export,
// reads auth.json: a failed OpenCode 2 export must not report the stale file.
async function openCodeAccounts(executable, run = runJson, versionHint = null) {
  if (!executable) return null;
  const hintedMajorMatch = /(\d+)\.\d+/.exec(String(versionHint || ''));
  const hintedMajor = hintedMajorMatch ? Number(hintedMajorMatch[1]) : null;
  if (hintedMajor != null && hintedMajor < 2) return null;
  let rows;
  try { rows = await run(executable, ['auth', 'export', '--standalone']); } catch {}
  if (!Array.isArray(rows)) {
    if (hintedMajor != null) {
      if (hintedMajor < 2) return null;
      throw new Error('unavailable');
    }
    let version = '';
    try { version = await run(executable, ['--version'], String); } catch {}
    if (Number(/(\d+)\.\d+/.exec(version)?.[1]) < 2) return null;
    throw new Error('unavailable');
  }
  return rows.flatMap(row => {
    const value = row?.value;
    if (typeof row?.integrationID !== 'string' || !value || typeof value !== 'object' || Array.isArray(value)) return [];
    // OpenCode 2 names an API key `key`; the readers know it as `api`.
    return [[row.integrationID, {...value, type: value.type === 'key' ? 'api' : value.type,
      ...(typeof value.metadata?.accountID === 'string' ? {accountId: value.metadata.accountID} : {}),
      ...(row.active === false ? {inactive: true} : {})}]];
  });
}
// OpenCode 2 reads its Console sign-in's limits itself. One standalone call
// covers the active sign-in; other providers use the shared readers.
function openCodeReader(executable, version2, run = runJson) {
  let limits;
  return (provider, credential, fetch, accounts) => version2 && provider === 'opencode' && !credential.inactive
    ? (limits ??= run(executable, ['api', '--standalone', 'experimental.usage.limits']).then(openCodeLimitsUsage))
    : providerUsage(provider, credential, fetch, accounts);
}
async function multiProvider(id, accounts = configuredAccounts(id), reader = providerUsage) {
  if (!accounts.length) return {windows: [], notices: [], status: 'noAccounts'};
  const totals = new Map(), seen = new Map();
  for (const [id] of accounts) totals.set(id, (totals.get(id) || 0) + 1);
  const results = await Promise.all(accounts.map(async ([provider, credential]) => {
    const index = (seen.get(provider) || 0) + 1; seen.set(provider, index);
    const name = (providerNames[provider] || 'Custom provider') + (totals.get(provider) > 1 ? ` · Account ${index}` : '');
    try {
      const result = await reader(provider, credential, requestJson, accounts);
      const count = result.resetCredits;
      const resets = result.windows.length && Number.isSafeInteger(count) && count >= 0 ? {[name]: count} : {};
      const claudeResets = provider === 'anthropic' && result.claudeResets
        ? {[name]: result.claudeResets.map(({kind, clears, count, expiresAt}) => ({kind, clears, count, expiresAt}))} : {};
      return {resets, claudeResets, windows: result.windows.map(w => ({...w, label: `${name} · ${w.label}`.slice(0, 100)})),
        notices: result.windows.length ? [] : [{provider: name, status: result.status || 'unavailable'}]};
    } catch (error) { return {windows: [], notices: [{provider: name, status: statusOf(error)}], ...retryFields(error)}; }
  }));
  const windows = results.flatMap(r => r.windows), notices = results.flatMap(r => r.notices);
  const retry = results.reduce((max, result) => Math.max(max, result.retryAfterSeconds || 0), 0);
  const resetCreditsByAccount = Object.assign({}, ...results.map(r => r.resets));
  const claudeResetsByAccount = Object.assign({}, ...results.map(r => r.claudeResets));
  return {windows, notices, status: windows.length ? 'available' : 'notReported',
    ...(Object.keys(resetCreditsByAccount).length && {resetCreditsByAccount}),
    ...(Object.keys(claudeResetsByAccount).length && {claudeResetsByAccount}),
    ...(retry > 0 ? {retryAfterSeconds: retry} : {})};
}

const AGENT_PROBES = {
  claude: {
    probe: (_, env, version) => claude(requestJson, {version}),
  },
  copilot: {
    env: {COPILOT_TELEMETRY_ENABLED: 'false'},
    probe: async (executable, env) => copilotUsage(await rpc(
      executable, ['--headless', '--stdio', '--no-auto-update', '--log-level', 'none'],
      'account.getQuota', true, false, env)),
  },
  codex: {
    probe: async (executable, env) => codexUsage(await rpc(
      executable, ['app-server'], 'account/rateLimits/read', false, true, env)),
  },
  opencode: {
    probe: async (executable, env, versionHint) => {
      const run = (exe, args, parse, timeoutMs) => runJson(exe, args, parse, timeoutMs, env);
      const exported = await openCodeAccounts(executable, run, versionHint);
      return multiProvider('opencode', exported ?? configuredAccounts('opencode'), openCodeReader(executable, exported != null, run));
    },
  },
  antigravity: {
    env: {AGY_CLI_DISABLE_AUTO_UPDATE: '1'},
    probe: (executable, env, versionHint) => antigravity(executable, {env, versionHint}),
  },
  cursor: {
    probe: () => cursor(),
  },
  pi: {
    probe: () => multiProvider('pi'),
  },
  hermes: {
    probe: () => multiProvider('hermes'),
  },
  openclaw: {
    probe: async (executable, env) => openclawUsage(await runJson(
      executable, ['status', '--usage', '--json'], JSON.parse, 12000, env)),
  },
  grok: {
    probe: (executable, env) => grok(executable, env),
  },
  muse: {
    env: {MUSE_NO_AUTO_UPDATE: '1'},
    probe: async (executable, env) => museUsage(await runJson(
      executable, ['usage', '--json'], JSON.parse, 12000, env)),
  },
};

async function probe(id, executable, versionHint = null) {
  if (!Object.prototype.hasOwnProperty.call(AGENT_PROBES, id)) return {status: 'unsupported'};
  try {
    const entry = AGENT_PROBES[id];
    const result = await entry.probe(executable, entry.env, versionHint);
    return {...result, status: result.status || (result.windows.length ? 'available' : 'unavailable')};
  } catch (error) {
    return {status: statusOf(error), ...retryFields(error)};
  }
}
module.exports = {consumeClaudeReset, consumeCodexReset, AGENT_PROBES, ACCOUNT_READERS, providerNames, formatWindowDuration, fetchAnthropicOAuthUsage, fetchChatGPTPlanUsage,
  hermesHome, requestJson, retryAfterSeconds, claude, cursor, grok, providerUsage, codexUsage, copilotUsage, claudeUsage, grokUsage, cursorUsage, antigravityUsage,
  antigravitySupportsHeadlessUsage, antigravityCli, extractAntigravityCsrf, parseAntigravityLsof, parseAntigravityProcNet, parseAntigravityWindowsListeners, openclawUsage, museUsage, openCodeLimitsUsage, openCodeReader, codexOAuthUsage, copilotOAuthUsage, openrouterUsage, nousUsage, configuredAccounts, openCodeAccounts, multiProvider, antigravity, rpc, probe};
if (require.main === module || process.env.MONKEYSSH_USAGE_PROBE === '1') {
  const input = JSON.parse(Buffer.from(process.argv[process.env.MONKEYSSH_USAGE_PROBE === '1' ? 1 : 2], 'base64').toString());
  let versionHints = {};
  if (process.env.MONKEYSSH_USAGE_VERSIONS) {
    try {
      const parsed = JSON.parse(Buffer.from(process.env.MONKEYSSH_USAGE_VERSIONS, 'base64').toString());
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) versionHints = parsed;
    } catch {}
  }
  const resetKey = process.env.MONKEYSSH_USAGE_PROBE === '1' && process.argv[2];
  if (resetKey && /^[0-9a-f]{64}$/.test(resetKey) && Object.keys(input).length === 1 &&
      (typeof input.codex === 'string' || typeof input.claude === 'string')) {
    const claim = typeof input.claude === 'string'
      ? consumeClaudeReset(resetKey, versionHints.claude)
      : consumeCodexReset(input.codex, resetKey);
    claim.then(outcome =>
      process.stdout.write('__monkeyssh_reset__=' + outcome + '\n'));
  } else Promise.all(Object.entries(input).map(async ([id, executable]) => {
    const versionHint = typeof versionHints[id] === 'string' ? versionHints[id] : null;
    const result = await probe(id, executable, versionHint);
    process.stdout.write('__monkeyssh_usage__=' + JSON.stringify({id, ...result}) + '\n');
  })).catch(() => {});
}
