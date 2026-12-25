const {describe, test} = require('node:test');
const assert = require('node:assert/strict');
const {codexUsage, copilotUsage, claudeUsage, rpc} = require('../../assets/scripts/agent_usage_probe.cjs');

test('Retry-After accepts seconds and HTTP dates without exposing raw data', () => {
  const {retryAfterSeconds} = require('../../assets/scripts/agent_usage_probe.cjs');
  const now = Date.UTC(2026, 8, 12, 12);
  assert.equal(retryAfterSeconds('900', now), 900);
  assert.equal(retryAfterSeconds('Sat, 12 Sep 2026 12:15:00 GMT', now), 900);
  for (const value of ['', '0', '-1', 'not a date']) assert.equal(retryAfterSeconds(value, now), undefined);
  assert.equal(retryAfterSeconds('999999999', now), 604800);
});

test('multi-provider failures preserve the longest throttle hint and successful quotas', async () => {
  const {multiProvider} = require('../../assets/scripts/agent_usage_probe.cjs');
  const result = await multiProvider('pi', [['anthropic', {}], ['openai', {}]], async id => {
    if (id === 'anthropic') throw Object.assign(new Error('rateLimited'), {retryAfterSeconds: 1200});
    return {windows:[{label:'Weekly', usedPercent:25}]};
  });
  assert.equal(result.status, 'available');
  assert.equal(result.retryAfterSeconds, 1200);
  assert.equal(result.notices[0].status, 'rateLimited');
  assert.equal(result.windows[0].usedPercent, 25);
});

test('Claude and Cursor environment tokens bypass malformed and unreadable stores', async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const {claude, cursor} = require('../../assets/scripts/agent_usage_probe.cjs');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'usage-override-'));
  const keys = ['CLAUDE_CONFIG_DIR', 'CLAUDE_CODE_OAUTH_TOKEN', 'CURSOR_AUTH_TOKEN', 'APPDATA', 'XDG_CONFIG_HOME'];
  const saved = Object.fromEntries(keys.map(k => [k, process.env[k]]));
  const homedir = os.homedir;
  try {
    os.homedir = () => dir;
    process.env.CLAUDE_CONFIG_DIR = dir;
    process.env.APPDATA = process.env.XDG_CONFIG_HOME = dir;
    process.env.CLAUDE_CODE_OAUTH_TOKEN = 'CLAUDE_OVERRIDE';
    process.env.CURSOR_AUTH_TOKEN = 'CURSOR_OVERRIDE';
    const cursorDir = path.join(dir, process.platform === 'darwin' ? '.cursor' : process.platform === 'win32' ? 'Cursor' : 'cursor');
    fs.mkdirSync(cursorDir);
    const files = [path.join(dir, '.credentials.json'), path.join(cursorDir, 'auth.json')];
    for (const invalid of ['malformed', 'unreadable']) {
      for (const file of files) {
        fs.rmSync(file, {force:true,recursive:true});
        if (invalid === 'malformed') fs.writeFileSync(file, '{'); else fs.mkdirSync(file);
      }
      const c = await claude(async (_, options) => {
        assert.equal(options.token, 'CLAUDE_OVERRIDE');
        return {five_hour:{utilization:25}};
      });
      assert.equal(c.windows[0].usedPercent, 25);
      const r = await cursor(async (_, options) => {
        assert.equal(options.token, 'CURSOR_OVERRIDE');
        return {};
      });
      assert.equal(r.windows[0].restricted, false);
    }
  } finally {
    os.homedir = homedir;
    for (const k of keys) saved[k] == null ? delete process.env[k] : process.env[k] = saved[k];
    fs.rmSync(dir, {recursive:true,force:true});
  }
});

test('Claude usage takes the sign-in that expires last from the file or the keychain', async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const {claude} = require('../../assets/scripts/agent_usage_probe.cjs');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'usage-claude-stores-'));
  const keys = ['CLAUDE_CONFIG_DIR', 'CLAUDE_CODE_OAUTH_TOKEN'];
  const saved = Object.fromEntries(keys.map(k => [k, process.env[k]]));
  const homedir = os.homedir;
  const signIn = (accessToken, expiresAt) => JSON.stringify({claudeAiOauth: {accessToken, expiresAt}});
  const darwin = value => ({platform: 'darwin', readKeychain: service => {
    assert.equal(service, 'Claude Code-credentials');
    if (value instanceof Error) throw value;
    return value;
  }});
  const tokenUsed = async options => {
    let used;
    await claude(async (_, request) => { used = request.token; return {five_hour: {utilization: 1}}; }, options);
    return used;
  };
  try {
    os.homedir = () => dir;
    for (const k of keys) delete process.env[k];
    fs.mkdirSync(path.join(dir, '.claude'));
    const file = path.join(dir, '.claude', '.credentials.json');
    // An SSH session with the keychain locked wrote the file; Claude Code
    // later refreshed the keychain, and the file's token expired.
    fs.writeFileSync(file, signIn('EXPIRED_FILE', 1000));
    assert.equal(await tokenUsed(darwin(signIn('FRESH_KEYCHAIN', 2000))), 'FRESH_KEYCHAIN');
    fs.writeFileSync(file, signIn('FRESH_FILE', 3000));
    assert.equal(await tokenUsed(darwin(signIn('OLD_KEYCHAIN', 2000))), 'FRESH_FILE');
    // A locked keychain or an unreadable item does not hide the file's token.
    assert.equal(await tokenUsed(darwin(new Error('unavailable'))), 'FRESH_FILE');
    assert.equal(await tokenUsed(darwin('{')), 'FRESH_FILE');
    assert.equal(await tokenUsed({platform: 'linux', readKeychain: () => assert.fail('keychain read off macOS')}), 'FRESH_FILE');
    // A malformed file does not hide the keychain's token.
    fs.writeFileSync(file, '{');
    assert.equal(await tokenUsed(darwin(signIn('FRESH_KEYCHAIN', 2000))), 'FRESH_KEYCHAIN');
    // With no token anywhere, a store that failed is unavailable; otherwise sign in.
    await assert.rejects(claude(async () => ({}), darwin(null)), /unavailable/);
    fs.rmSync(file);
    await assert.rejects(claude(async () => ({}), darwin(null)), /signInRequired/);
    await assert.rejects(claude(async () => ({}), darwin(new Error('unavailable'))), /unavailable/);
  } finally {
    os.homedir = homedir;
    for (const k of keys) saved[k] == null ? delete process.env[k] : process.env[k] = saved[k];
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

test('Hermes copilot pool entries use GitHub quota and its provider label', async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const {configuredAccounts, multiProvider, providerUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'usage-hermes-copilot-'));
  const previous = process.env.HERMES_HOME;
  try {
    process.env.HERMES_HOME = dir;
    fs.writeFileSync(path.join(dir, 'auth.json'), JSON.stringify({credential_pool:{copilot:[{access_token:'ghu_FIXTURE'}]}}));
    const result = await multiProvider('hermes', configuredAccounts('hermes'), (id, c) => providerUsage(id, c, async (url, options) => {
      assert.equal(url, 'https://api.github.com/copilot_internal/user');
      assert.equal(options.token, 'ghu_FIXTURE');
      return {quota_snapshots:{premium_interactions:{percent_remaining:75,entitlement:300,remaining:225}}};
    }));
    assert.equal(result.status, 'available');
    assert.match(result.windows[0].label, /^GitHub Copilot/);
    assert.equal(result.windows[0].usedPercent, 25);
  } finally {
    previous == null ? delete process.env.HERMES_HOME : process.env.HERMES_HOME = previous;
    fs.rmSync(dir, {recursive:true,force:true});
  }
});

test('OpenCode 2 accounts come from auth export, OpenCode 1 falls back to auth.json', async () => {
  const {openCodeAccounts, multiProvider, providerUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const calls = [];
  const exported = [
    {id: 'c1', integrationID: 'openai', label: 'PRIVATE_LABEL', active: true, value: {type: 'oauth', methodID: 'chatgpt-headless',
      refresh: 'REFRESH', access: 'ACCESS', expires: 1, metadata: {accountID: 'acct-1'}}},
    {id: 'c2', integrationID: 'openrouter', label: 'k', active: false, value: {type: 'key', key: 'sk-or-FIXTURE'}},
    {id: 'c3', integrationID: 'openai', value: null}, {value: {type: 'oauth'}}, null,
  ];
  const accounts = await openCodeAccounts('/opt/opencode', async (executable, args) => {
    calls.push([executable, ...args]);
    return exported;
  });
  assert.deepEqual(calls, [['/opt/opencode', 'auth', 'export', '--standalone']]);
  assert.deepEqual(accounts, [
    ['openai', {type: 'oauth', methodID: 'chatgpt-headless', refresh: 'REFRESH', access: 'ACCESS', expires: 1,
      metadata: {accountID: 'acct-1'}, accountId: 'acct-1'}],
    ['openrouter', {type: 'api', key: 'sk-or-FIXTURE', inactive: true}],
  ]);
  const result = await multiProvider('opencode', accounts, (id, c) => providerUsage(id, c, async (url, options) => {
    if (url.startsWith('https://openrouter.ai/')) return {data: {limit: 10, usage: 4}};
    assert.equal(url, 'https://chatgpt.com/backend-api/wham/usage');
    assert.equal(options.token, 'ACCESS');
    assert.deepEqual(options.headers, {'ChatGPT-Account-Id': 'acct-1'});
    return {rate_limit: {primary_window: {used_percent: 30, limit_window_seconds: 18000}}};
  }));
  assert.deepEqual(result.windows.map(w => [w.label, w.usedPercent]),
    [['OpenAI · 5 hours', 30], ['OpenRouter · Key spending limit', 40]]);
  assert.ok(!JSON.stringify(result).includes('PRIVATE_LABEL'));
  // OpenCode 1 has no `auth export` and reads auth.json instead. A failed or
  // unexpected OpenCode 2 export, or an unknown version, is unavailable.
  const fake = (version, exportResult) => async (executable, args, parse) => {
    if (args[0] === '--version') {
      if (version == null) throw new Error('unavailable');
      return parse(version);
    }
    if (exportResult instanceof Error) throw exportResult;
    return exportResult;
  };
  const failed = new Error('unavailable');
  assert.equal(await openCodeAccounts('/opt/opencode', fake('1.19.5\n', failed)), null);
  assert.equal(await openCodeAccounts('/opt/opencode', fake('1.19.5\n', {accounts: []})), null);
  for (const [version, result] of [['opencode v2.2.5\n', failed], ['opencode v2.2.5\n', {accounts: []}], [null, failed]]) {
    await assert.rejects(openCodeAccounts('/opt/opencode', fake(version, result)), /unavailable/);
  }
  assert.equal(await openCodeAccounts('', async () => exported), null);
  assert.deepEqual(await openCodeAccounts('/opt/opencode', fake('opencode v2.2.5', [])), []);
});

test('Codex weekly-only account stays separate from unused model buckets', () => {
  const result = codexUsage({rateLimitsByLimitId: {
    codex: {primary: {usedPercent: 23, windowDurationMins: 10080}},
    codex_bengalfox: {
      primary: {usedPercent: 0, windowDurationMins: 300},
      secondary: {usedPercent: 0, windowDurationMins: 10080},
    },
  }});
  assert.deepEqual(result.windows.map(({label, usedPercent}) => ({label, usedPercent})), [
    {label: 'Weekly', usedPercent: 23},
    {label: 'codex_bengalfox · 5 hours', usedPercent: 0},
    {label: 'codex_bengalfox · Weekly', usedPercent: 0},
  ]);
});

test('Codex uses all buckets without duplicating the legacy bucket', () => {
  const bucket = {primary: {usedPercent: 40, windowDurationMins: 300, resetsAt: 1800000000}};
  const result = codexUsage({rateLimits: bucket, rateLimitsByLimitId: {
    codex: bucket, review: {secondary: {usedPercent: 20, windowDurationMins: 10080}},
  }, rateLimitResetCredits: {availableCount: 2}});
  assert.equal(result.windows.length, 2);
  assert.equal(result.windows[0].label, '5 hours');
  assert.equal(result.windows[0].resetsAt, '2027-01-15T08:00:00.000Z');
  assert.equal(result.resetCredits, 2);
});

const {consumeCodexReset} = require('../../assets/scripts/agent_usage_probe.cjs');
const bank = {
  rateLimits: {primary: {usedPercent: 100, windowDurationMins: 300}},
  rateLimitResetCredits: {availableCount: 2, credits: [
    {id: 'SECRET-later', resetType: 'codexRateLimits', status: 'available', expiresAt: null},
    {id: 'SECRET-first', resetType: 'codexRateLimits', status: 'available', expiresAt: 4102444800},
  ]},
};
test('Codex only binds a live, available banked reset for a partially spent main limit', () => {
  const result = codexUsage(bank);
  assert.match(result.resetKey, /^[a-f0-9]{64}$/);
  assert.equal(result.resetExpiresAt, '2100-01-01T00:00:00.000Z');
  assert.ok(!JSON.stringify(result).includes('SECRET'));
  const credit = bank.rateLimitResetCredits.credits[0];
  for (const override of [{availableCount: 0}, {credits: null}, {credits: []},
    {credits: [{...credit, expiresAt: 1}]}, {credits: [{...credit, status: 'redeemed'}]},
    {credits: [{...credit, resetType: 'unknown'}]}]) {
    assert.equal(codexUsage({...bank, rateLimitResetCredits: {...bank.rateLimitResetCredits, ...override}}).resetKey, undefined);
  }
  assert.equal(codexUsage({...bank, rateLimitsByLimitId: {review: bank.rateLimits}}).resetKey, undefined);
  assert.equal(codexUsage({...bank, rateLimits: {primary: {usedPercent: 20}}}).resetKey, undefined);
  assert.equal(codexUsage({...bank, rateLimits: {primary: {usedPercent: 100, resetsAt: 1}}}).resetKey, undefined);
});

test('Codex checks the same credit before spending once and only returns a known outcome', async () => {
  const key = codexUsage(bank).resetKey;
  const run = (data, outcome) => consumeCodexReset(process.execPath, key, ['-e', `
    const reply = (id, result) => process.stdout.write(JSON.stringify({id,result})+'\\n');
    require('readline').createInterface({input:process.stdin}).on('line', line => {
      const {id,method,params} = JSON.parse(line);
      if (method === 'initialize') reply(id,{});
      if (method === 'account/rateLimits/read') {
        reply(id, ${JSON.stringify(data)});
        reply(id, ${JSON.stringify(data)});
      }
      if (method === 'account/rateLimitResetCredit/consume' &&
          params.creditId === 'SECRET-first' && /^[0-9a-f-]{36}$/.test(params.idempotencyKey)) {
        reply(id,{outcome:${JSON.stringify(outcome)}, secret:'SECRET'});
      }
    });
  `]);
  for (const outcome of ['reset', 'noCredit', 'alreadyRedeemed', 'nothingToReset']) {
    assert.equal(await run(bank, outcome), outcome);
  }
  assert.equal(await run(bank, 'SECRET'), 'unknown');
  assert.equal(await run({...bank, rateLimits: {primary: {usedPercent: 25}}}, 'reset'), 'changed');
  assert.equal(await run({...bank, rateLimitResetCredits: {availableCount: 0}}, 'reset'), 'changed');
  assert.equal(await run({...bank, rateLimitResetCredits: {...bank.rateLimitResetCredits, availableCount: 1}}, 'reset'), 'changed');
});

test('saved reset balances stay scoped to the matching anonymous account', async () => {
  const {multiProvider} = require('../../assets/scripts/agent_usage_probe.cjs');
  for (const id of ['opencode', 'hermes', 'pi']) {
    const result = await multiProvider(id, [['openai', {n: 0}], ['openai', {n: 2}]],
      async (_, c) => ({windows: [{label: 'Weekly', usedPercent: 100}], resetCredits: c.n, resetKey: 'SECRET'}));
    assert.deepEqual(result.resetCreditsByAccount, {'OpenAI · Account 1': 0, 'OpenAI · Account 2': 2});
    assert.ok(!JSON.stringify(result).includes('SECRET'));
  }
});

test('Copilot distinguishes exhausted, unlimited, missing, and paid overage', () => {
  const result = copilotUsage({quotaSnapshots: {
    premium_interactions: {remainingPercentage: 0, usedRequests: 300,
      entitlementRequests: 300, overageAllowedWithExhaustedQuota: true,
      resetDate: '2026-10-01T00:00:00Z'},
    chat: {isUnlimitedEntitlement: true, entitlementRequests: -1},
    completions: {entitlementRequests: 0, usedRequests: 0, remainingPercentage: 0},
    unknown: {},
  }});
  assert.equal(result.windows.length, 2);
  assert.equal(result.windows[0].usedPercent, 100);
  assert.equal(result.windows[0].overageAllowed, true);
  assert.equal(result.windows[1].unlimited, true);
  assert.equal(result.windows[1].usedPercent, null);
  assert.equal(result.windows[1].limit, null);
});

test('Claude reset grants keep their real scopes, filter unavailable entries and stay account-local', async () => {
  const {fetchAnthropicOAuthUsage, multiProvider} = require('../../assets/scripts/agent_usage_probe.cjs');
  const grant = (id, extra = {}) => ({id, usable_now:true, resets_left:1, ...extra});
  const sample = {
    five_hour:{utilization:100}, seven_day:{utilization:35},
    limits:[{kind:'weekly_scoped', percent:100, scope:{model:{display_name:'Fable'}}}],
    cedar_ember:{eligible:true, grants:[
      grant('session', {clears:['five_hour'], resets_left:2}),
      grant('weekly', {type:'weekly'}),
      grant('fable-a', {type:'full', gives_back_weekly:true, clears:['five_hour','seven_day_overage_included']}),
      grant('fable-b', {type:'weekly', clears:['seven_day_overage_included']}),
      grant('all', {type:'full', clears:['five_hour','seven_day','seven_day_overage_included'],
        ends_at:'2099-01-01T12:00:00Z'}),
      grant('all', {type:'full'}),
      grant('other', {clears:['unrelated']}),
      grant('paused', {type:'full', paused:true}),
      grant('empty', {type:'weekly', resets_left:0}),
      grant('locked', {type:'session', usable_now:false}),
      grant('later', {type:'full', starts_at:'2099-01-01T12:00:00Z'}),
      grant('expired', {type:'full', ends_at:'2000-01-01T12:00:00Z'}),
      grant('bad', {type:'full', ends_at:'2099-02-31T00:00:00Z'}),
      grant('private grant', {type:'full'}),
    ]},
  };
  const usage = await fetchAnthropicOAuthUsage('SECRET', async (url) => {
    assert.equal(url,'https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1');
    return sample;
  });
  assert.deepEqual(usage.claudeResets.map(g => [g.kind,g.count,g.clears]), [
    ['session',2,['session']],['weekly',1,['weekly']],['fable',1,['fable','session']],
    ['fable',1,['fable']],['full',1,['session','weekly','fable']],
  ]);
  assert.equal(usage.claudeResets[4].expiresAt, '2099-01-01T12:00:00.000Z');
  assert.ok(!usage.claudeResets.some(g => g.key));
  const saved = await multiProvider('pi', [['anthropic',{}],['anthropic',{}]],
    async () => ({...usage, claudeResets:usage.claudeResets.map(g => ({...g,key:'SECRET'}))}));
  assert.deepEqual(saved.claudeResetsByAccount['Anthropic · Account 2'], usage.claudeResets);
  assert.ok(!JSON.stringify(saved).includes('SECRET'));
  assert.deepEqual((await fetchAnthropicOAuthUsage('x', async () =>
    ({...sample,cedar_ember:{eligible:false}}))).claudeResets, []);
  assert.equal((await fetchAnthropicOAuthUsage('x', async () =>
    ({...sample,cedar_ember:null}))).claudeResets, undefined);
});

test('an earlier exhaustion-only grant cannot hide a usable early reset', async () => {
  const {fetchAnthropicOAuthUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const grant = {type:'weekly', usable_now:true, resets_left:1};
  const read = percent => fetchAnthropicOAuthUsage('fixture', async () => ({
    five_hour:{utilization:100}, seven_day:{utilization:percent},
    cedar_ember:{eligible:true, grants:[
      {...grant, id:'blocked', use_requires_limit:true, ends_at:'2098-01-01T00:00:00Z'},
      {...grant, id:'ready', ends_at:'2099-01-01T00:00:00Z'},
    ]},
  }));
  const early = await read(35);
  assert.deepEqual(early.claudeResets.map(g => g.expiresAt), ['2099-01-01T00:00:00.000Z']);
  assert.equal((await read(100)).claudeResets.length,2);
});

test('Claude retains quota data if reset inventory is unsupported and never retries throttling', async () => {
  const {fetchAnthropicOAuthUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const calls = [];
  const result = await fetchAnthropicOAuthUsage('fixture', async url => {
    calls.push(url);
    if (url.includes('?')) throw Object.assign(new Error('unsupported'), {statusCode:400});
    return {seven_day:{utilization:41}};
  });
  assert.equal(result.windows[0].usedPercent,41);
  assert.equal(result.claudeResets,undefined);
  assert.equal(calls.length,2);
  await assert.rejects(fetchAnthropicOAuthUsage('fixture', async url => {
    calls.push(url);
    throw Object.assign(new Error('rateLimited'), {statusCode:429});
  }), /rateLimited/);
  assert.equal(calls.length,3);
});

test('Claude redemption binds the original login, organization, grant and exhausted window and reuses the request ID', async () => {
  const {claude, consumeClaudeReset} = require('../../assets/scripts/agent_usage_probe.cjs');
  const fs = require('fs'), os = require('os'), path = require('path');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'usage-claude-grant-'));
  const env = ['CLAUDE_CONFIG_DIR', 'CLAUDE_CODE_OAUTH_TOKEN'].map(k => [k,process.env[k]]);
  const config = path.join(dir,'.claude.json'), credentials = path.join(dir,'.credentials.json');
  const account = (org,token) => {
    fs.writeFileSync(config,JSON.stringify({oauthAccount:{organizationUuid:org}}));
    fs.writeFileSync(credentials,JSON.stringify({claudeAiOauth:{accessToken:token}}));
  };
  try {
    process.env.CLAUDE_CONFIG_DIR = dir;
    delete process.env.CLAUDE_CODE_OAUTH_TOKEN;
    account('private-org','PRIVATE_LOGIN');
    const chosen = {id:'private-fable',type:'weekly',gives_back_weekly:true,usable_now:true,resets_left:2};
    const data = {seven_day:{utilization:40}, limits:[
      {kind:'weekly_scoped',percent:100,scope:{model:{display_name:'Fable'}}}],
      cedar_ember:{eligible:true,grants:[chosen,{id:'other',type:'weekly',usable_now:true,resets_left:1}]}};
    const writes = [];
    let result = 'reset';
    const fetch = async (url, request) => {
      if (!request.body) return data;
      writes.push({url,request});
      if (result === 'lost') throw new Error('private-error');
      return {result};
    };
    const version = '2.1.316';
    const usage = await claude(fetch,{version});
    assert.ok(!JSON.stringify(usage).toLowerCase().includes('private'));
    const key = usage.claudeResets[0].key;
    assert.match(key,/^[a-f0-9]{64}$/);
    assert.equal(writes.length,0);
    const claim = () => consumeClaudeReset(key, version, fetch);
    account('switched-org','PRIVATE_LOGIN');
    assert.equal(await claim(),'changed');
    account('private-org','OTHER_LOGIN');
    assert.equal(await claim(),'changed');
    account('private-org','PRIVATE_LOGIN');
    chosen.resets_left = 1;
    assert.equal(await claim(),'changed');
    chosen.resets_left = 2;
    data.limits[0].percent = 20;
    assert.equal(await claim(),'changed');
    data.limits[0].percent = 100;
    data.seven_day.utilization = 100;
    assert.equal(await claim(),'changed');
    data.seven_day.utilization = 40;
    chosen.paused = true;
    assert.equal(await claim(),'changed');
    chosen.paused = false;
    assert.equal(writes.length,0);
    result = 'lost';
    assert.equal(await claim(),'unknown');
    assert.equal(writes.length,1);
    result = 'reset';
    assert.equal(await claim(),'reset');
    assert.equal(writes.length,2);
    const {url,request} = writes[0];
    assert.equal(url,'https://api.anthropic.com/api/organizations/private-org/reset_rate_limits');
    assert.equal(request.body.program,'cedar_ember');
    assert.equal(request.body.grant_id,chosen.id);
    assert.equal(request.token,'PRIVATE_LOGIN');
    assert.match(request.headers['User-Agent'],/2\.1\.316/);
    assert.match(request.body.request_id,/^[a-f0-9-]{36}$/);
    assert.equal(writes[1].request.body.request_id,request.body.request_id);
    for (const [raw, expected] of [['cooldown','cooldown'],['already_used','alreadyRedeemed'],
      ['not_limited','nothingToReset'],['ineligible','noCredit'],['unexpected','unknown']]) {
      result = raw;
      assert.equal(await claim(),expected);
    }
    process.env.CLAUDE_CODE_OAUTH_TOKEN = 'OVERRIDE';
    assert.equal((await claude(fetch)).claudeResets[0].key, undefined);
    assert.equal(await claim(),'changed');
  } finally {
    for (const [k,v] of env) v == null ? delete process.env[k] : process.env[k] = v;
    fs.unlinkSync(credentials); fs.unlinkSync(config); fs.rmdirSync(dir);
  }
});

test('Claude accepts zero utilization and ignores account fields', () => {
  const result = claudeUsage({five_hour: {utilization: 0, resets_at: 'bad'},
    seven_day: {utilization: 98.5, resets_at: '2026-09-13T00:00:00Z'},
    seven_day_opus: null, accessToken: 'SECRET'});
  assert.equal(result.windows.length, 2);
  assert.equal(result.windows[0].usedPercent, 0);
  assert.equal(result.windows[0].resetsAt, null);
  assert.ok(!JSON.stringify(result).includes('SECRET'));
});

test('Claude includes reported Fable weekly allowances without inferring a quota', () => {
  const reset = '2026-09-13T00:00:00.000Z';
  assert.deepEqual(claudeUsage({
    five_hour: {utilization: 10},
    seven_day: {utilization: 30},
    limits: [
      {kind: 'weekly_scoped', percent: 15, resets_at: reset, scope: {model: {display_name: 'Fable'}}},
      {kind: 'weekly_scoped', percent: 0, resets_at: 1789257600, scope: {model: {display_name: 'Fable 5.1'}}},
    ],
  }).windows, [
    {label: '5 hours', usedPercent: 10, resetsAt: null},
    {label: 'Weekly', usedPercent: 30, resetsAt: null},
    {label: 'Weekly · Fable', usedPercent: 15, resetsAt: reset},
    {label: 'Weekly · Fable 5.1', usedPercent: 0, resetsAt: reset},
  ]);
  for (const limits of [undefined, null, {}, [null,
    {kind: 'weekly_scoped', percent: 20},
    {kind: 'weekly_scoped', percent: '20', scope: {model: {display_name: 'Fable'}}},
    {kind: 'monthly_scoped', percent: 20, scope: {model: {display_name: 'Fable'}}},
    {kind: 'weekly_scoped', percent: 20, scope: {model: {display_name: 'PRIVATE_ACCOUNT'}}},
  ]]) {
    assert.deepEqual(claudeUsage({limits}).windows, []);
  }
});

test('Claude plans with and without a five-hour limit report only the meters they have', () => {
  const reset = '2026-11-06T17:00:00.000Z';
  const weekly = {kind: 'weekly_all', group: 'weekly', percent: 12, severity: 'normal', resets_at: reset, scope: null, is_active: true};
  const fable = {kind: 'weekly_scoped', group: 'weekly', percent: 3, severity: 'normal', resets_at: reset,
    scope: {model: {id: null, display_name: 'Fable'}, surface: null}, is_active: false};
  const session = {kind: 'session', group: 'session', percent: 40, severity: 'normal', resets_at: reset, scope: null, is_active: true};
  // Shape of a verified Ultra account's response on 2026-11-02.
  assert.deepEqual(claudeUsage({five_hour: null, seven_day: {utilization: 12, resets_at: reset},
    seven_day_sonnet: null, extra_usage: {is_enabled: false}, limits: [weekly, fable]}).windows, [
    {label: 'Weekly', usedPercent: 12, resetsAt: reset},
    {label: 'Weekly · Fable', usedPercent: 3, resetsAt: reset},
  ]);
  // Pro, Max and unverified Ultra accounts keep the five-hour session limit.
  assert.deepEqual(claudeUsage({five_hour: {utilization: 40, resets_at: reset},
    seven_day: {utilization: 12, resets_at: reset}, limits: [session, weekly, fable]}).windows.map(w => w.label),
  ['5 hours', 'Weekly', 'Weekly · Fable']);
  // Without the legacy fields, the account-wide rows still give both meters.
  assert.deepEqual(claudeUsage({limits: [weekly, session, fable]}).windows, [
    {label: '5 hours', usedPercent: 40, resetsAt: reset},
    {label: 'Weekly', usedPercent: 12, resetsAt: reset},
    {label: 'Weekly · Fable', usedPercent: 3, resetsAt: reset},
  ]);
  assert.deepEqual(claudeUsage({five_hour: null, seven_day: null, limits: [weekly]}).windows.map(w => w.label), ['Weekly']);
  // Scoped, duplicate or non-numerical rows never stand in for an account-wide meter.
  for (const limits of [[session, session], [{...session, percent: '40'}],
    [{...session, scope: {model: {display_name: 'Fable'}}}], [{...session, scope: {surface: {display_name: 'Cowork'}}}]]) {
    assert.deepEqual(claudeUsage({five_hour: null, limits}).windows, []);
  }
});

for (const framed of [false, true]) {
  test(`RPC drains final ${framed ? 'Content-Length' : 'JSONL'} response after process exit`, async t => {
    const {EventEmitter} = require('node:events');
    const {PassThrough} = require('node:stream');
    const child = new EventEmitter();
    child.stdin = new PassThrough();
    child.stdout = new PassThrough();
    t.mock.method(require('node:child_process'), 'spawn', () => {
      queueMicrotask(() => {
        child.emit('exit', 0);
        const body = JSON.stringify({id: 2, result: {ok: true}});
        child.stdout.end(framed ? `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}` : body + '\n');
        child.emit('close', 0);
      });
      return child;
    });
    assert.deepEqual(await rpc('agent', [], 'account/get', framed, false), {ok: true});
  });
}

test('RPC rejects a closed process without a response', async t => {
  const {EventEmitter} = require('node:events');
  const {PassThrough} = require('node:stream');
  const child = new EventEmitter();
  child.stdin = new PassThrough();
  child.stdout = new PassThrough();
  t.mock.method(require('node:child_process'), 'spawn', () => {
    queueMicrotask(() => {
      child.emit('exit', 0);
      child.stdout.end();
      child.emit('close', 0);
    });
    return child;
  });
  await assert.rejects(rpc('agent', [], 'account/get', false, false), /unavailable/);
});

const {grok, grokUsage, cursorUsage, antigravityUsage, openclawUsage, codexOAuthUsage,
  copilotOAuthUsage, openrouterUsage, nousUsage, multiProvider, configuredAccounts} = require('../../assets/scripts/agent_usage_probe.cjs');

test('Grok prefers current credits and keeps on-demand and prepaid separate', () => {
  const r = grokUsage({config: {creditUsagePercent: 42.5,
    currentPeriod: {end: '2026-10-01T00:00:00Z'}, monthlyLimit: {val: 10000}, used: {val: 2000},
    onDemandCap: {val: 5000}, onDemandUsed: {}, prepaidBalance: {val: 1234}}});
  assert.equal(r.windows.length, 3);
  assert.equal(r.windows[0].usedPercent, 42.5);
  assert.equal(r.windows[0].used, null);
  assert.equal(r.windows[0].limit, null);
  assert.equal(r.windows[0].resetsAt, '2026-10-01T00:00:00.000Z');
  assert.equal(r.windows[1].usedPercent, 0);
  assert.equal(r.windows[2].remaining, 12.34);
  assert.equal(r.windows[2].unit, 'USD');
  assert.equal(grokUsage({config: {monthlyLimit: {val: 0}, used: {val: 12}}}).windows.length, 0);
  const legacy = grokUsage({config: {monthlyLimit: {val: 10000}, used: {val: 2000}}}).windows[0];
  assert.equal(legacy.usedPercent, 20);
  assert.equal(legacy.used, 20);
  assert.equal(legacy.limit, 100);
});

test('Grok Build 2.0 usage JSON handles weekly/monthly plans, on-demand, and non-reported statuses', async () => {
  const weekly = grokUsage({
    status: 'ok',
    planUsage: {
      period: 'weekly',
      usedPercent: 37.5,
      resetsAtMs: 1800000000000,
      onDemand: {type: 'limited', usedCents: 1250, limitCents: 5000},
    },
  });
  assert.deepEqual(weekly.windows, [
    {label: 'Weekly limit', usedPercent: 37.5, resetsAt: '2027-01-15T08:00:00.000Z'},
    {label: 'On-demand spending', used: 12.5, limit: 50, unit: 'USD',
      resetsAt: '2027-01-15T08:00:00.000Z', usedPercent: 25},
  ]);

  const monthly = grokUsage({
    status: 'ok',
    plan: {period: 'monthly', usedPercent: 18, resetsAtMs: 1800000000000},
    onDemand: {type: 'unlimited', usedCents: 300},
  });
  assert.deepEqual(monthly.windows, [
    {label: 'Monthly limit', usedPercent: 18, resetsAt: '2027-01-15T08:00:00.000Z'},
  ]);

  for (const status of ['managedByTeam', 'apiKey', 'modelEndpoint', 'selfMetered', 'noBillingData']) {
    assert.deepEqual(grokUsage({status}), {windows: [], status: 'notReported'});
  }

  // Prefers `grok --no-auto-update usage --json` when available.
  let cliArgs = null;
  const fromCli = await grok('/opt/grok/bin/grok', undefined, {
    run: async (_exe, args) => {
      cliArgs = args;
      return {status: 'ok', period: 'weekly', usedPercent: 15, resetsAtMs: 1800000000000};
    },
    fetch: async () => { throw new Error('should not call legacy endpoint'); },
  });
  assert.deepEqual(cliArgs, ['--no-auto-update', 'usage', '--json']);
  assert.equal(fromCli.windows[0].label, 'Weekly limit');
  assert.equal(fromCli.windows[0].usedPercent, 15);

  // Falls back to legacy ~/.grok/auth.json + billing proxy for Grok 1.x.
  const fs = require('fs'), os = require('os'), path = require('path');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'grok-legacy-usage-'));
  const prevHome = process.env.GROK_HOME;
  try {
    process.env.GROK_HOME = dir;
    fs.writeFileSync(path.join(dir, 'auth.json'), JSON.stringify({
      'https://auth.x.ai::session': {key: 'token-1'},
    }));
    let cliTimeout = null;
    let fetchTimeout = null;
    const fromLegacy = await grok('/opt/grok/bin/grok', undefined, {
      run: async (_exe, _args, _parse, timeoutMs) => {
        cliTimeout = timeoutMs;
        throw new Error('unavailable');
      },
      fetch: async (_url, options) => {
        fetchTimeout = options.timeoutMs;
        return {config: {creditUsagePercent: 64}};
      },
    });
    assert.equal(fromLegacy.windows[0].label, 'Included credits');
    assert.equal(fromLegacy.windows[0].usedPercent, 64);
    assert.ok(cliTimeout > 0 && cliTimeout <= 6000, `expected bounded CLI timeout, got ${cliTimeout}`);
    assert.ok(fetchTimeout > 0 && fetchTimeout <= 8000, `expected bounded fallback timeout, got ${fetchTimeout}`);
    assert.ok(cliTimeout + fetchTimeout <= 14000, `expected shared timeout budget <= 14s, got ${cliTimeout} + ${fetchTimeout}`);

    // Fallback receives only the remaining shared budget after a slow CLI probe.
    let slowFetchTimeout = null;
    const fromSlowFallback = await grok('/opt/grok/bin/grok', undefined, {
      timeoutMs: 1200,
      cliTimeoutMs: 600,
      run: async () => {
        await new Promise(resolve => setTimeout(resolve, 150));
        throw new Error('unavailable');
      },
      fetch: async (_url, options) => {
        slowFetchTimeout = options.timeoutMs;
        return {config: {creditUsagePercent: 25}};
      },
    });
    assert.equal(fromSlowFallback.windows[0].usedPercent, 25);
    assert.ok(slowFetchTimeout > 250 && slowFetchTimeout <= 1100, `expected remaining budget, got ${slowFetchTimeout}`);

    // Exhausting the shared budget during the CLI attempt skips the fallback fetch.
    let fetchCalled = false;
    await assert.rejects(
      grok('/opt/grok/bin/grok', undefined, {
        timeoutMs: 300,
        cliTimeoutMs: 300,
        run: async () => {
          await new Promise(resolve => setTimeout(resolve, 80));
          throw new Error('unavailable');
        },
        fetch: async () => {
          fetchCalled = true;
          return {config: {creditUsagePercent: 10}};
        },
      }),
      /timeout/,
    );
    assert.equal(fetchCalled, false);
  } finally {
    prevHome == null ? delete process.env.GROK_HOME : process.env.GROK_HOME = prevHome;
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

test('Cursor reports a restriction without inventing a percentage', () => {
  const r = cursorUsage({isInSlowPool: true, resetAtMs: '1800000000000', errorDetail: 'SECRET'});
  assert.equal(r.windows[0].restricted, true);
  assert.equal(r.windows[0].usedPercent, undefined);
  assert.equal(r.windows[0].resetsAt, '2027-01-15T08:00:00.000Z');
  assert.ok(!JSON.stringify(r).includes('SECRET'));
  assert.equal(cursorUsage({}).windows[0].restricted, false);
});

test('Antigravity includes every group and excludes unknown or disabled amounts', () => {
  const r = antigravityUsage({summary: {groups: [{displayName: 'Fast', buckets: [
    {displayName: 'Weekly', remainingFraction: 0, resetTime: '2026-10-01T00:00:00Z'},
    {displayName: 'Daily', remainingFraction: 1}, {remainingFraction: .5, disabled: true}, {},
  ]}, {displayName: 'Pro', buckets: [{remainingFraction: .25}]}]}, buckets: [
    {displayName: 'Duplicate', remainingFraction: .5},
  ]});
  assert.deepEqual(r.windows.map(w => w.usedPercent), [100, 0, 75]);
  assert.equal(r.windows[0].resetsAt, '2026-10-01T00:00:00.000Z');
  assert.equal(antigravityUsage({buckets: [
    {displayName: 'Weekly Limit', remainingFraction: .5},
    {displayName: 'Disabled', remainingFraction: .5, disabled: true},
  ]}).windows.map(w => `${w.label}:${w.usedPercent}`).join(','), 'Weekly Limit:50');
  assert.equal(antigravityUsage({buckets: [{modelId: 'gemini', remainingFraction: .5}]}).windows[0].usedPercent, 50);
});

test('OpenClaw preserves provider failures alongside successful usage', () => {
  const r = openclawUsage({usage: {providers: [
    {provider: 'anthropic', windows: [{label: 'Weekly', usedPercent: 80, resetAt: 1800000000000}], accountEmail: 'SECRET'},
    {provider: 'openai-codex', windows: [], error: 'SECRET'},
    {provider: 'openrouter', billing: [{type: 'balance', amount: 9.25, unit: 'USD'}]},
  ]}});
  assert.equal(r.status, 'available');
  assert.equal(r.windows.length, 2);
  assert.equal(r.windows[0].resetsAt, '2027-01-15T08:00:00.000Z');
  assert.deepEqual(r.notices, [{provider: 'OpenAI Codex', status: 'unavailable'}]);
  assert.ok(!JSON.stringify(r).includes('SECRET'));
  assert.equal(openclawUsage({}).status, 'unavailable');
  assert.equal(openclawUsage({usage: {providers: [], refreshing: true}}).status, 'unavailable');
});

test('multi-provider OAuth schemas retain all limits and reset dates', () => {
  const r = codexOAuthUsage({rate_limit: {primary_window: {used_percent: 20, limit_window_seconds: 18000, reset_at: 1800000000}},
    additional_rate_limits: [{limit_name: 'Review', rate_limit: {secondary_window: {used_percent: 100, limit_window_seconds: 604800}}}]});
  assert.equal(r.windows.length, 2);
  assert.equal(r.windows[0].label, '5 hours');
  assert.equal(r.windows[1].usedPercent, 100);
  const c = copilotOAuthUsage({quota_reset_date: '2026-10-01', quota_snapshots: {
    premium_interactions: {percent_remaining: 25, remaining: 75, entitlement: 300}, chat: {unlimited: true},
  }});
  assert.equal(c.windows[0].used, 225);
  assert.equal(c.windows[0].usedPercent, 75);
  assert.equal(c.windows[1].unlimited, true);
});

test('OpenRouter and Nous expose balances without inventing allowances', () => {
  assert.equal(openrouterUsage({data: {limit: null, usage: 50}}).status, 'notReported');
  assert.equal(openrouterUsage({data: {limit: 100, usage: 12}}).windows[0].usedPercent, 12);
  assert.equal(openrouterUsage({data: {limit_remaining: 9}}).windows[0].remaining, 9);
  const r = nousUsage({subscription: {monthly_credits: 100, credits_remaining: 125},
    paid_service_access: {purchased_credits_remaining: 4, member_spend_cap_usd: 50, member_spend_usd: 10}});
  assert.equal(r.windows[0].remaining, 125);
  assert.equal(r.windows[0].usedPercent, undefined);
  assert.equal(r.windows[2].usedPercent, 20);
});

test('Pi Sign in with ChatGPT reads the plan through a Codex sign-in for the same user', async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const {providerUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const jwt = claims => ['e30', Buffer.from(JSON.stringify(claims)).toString('base64url'), 'SIG'].join('.');
  const codex = (user, exp) => jwt({exp, 'https://api.openai.com/auth': {chatgpt_account_id: `ACCOUNT_${user}`, user_id: user}});
  const later = Math.floor(Date.now() / 1000) + 3600;
  const direct = jwt({exp: later, scope: 'openid offline_access resource.invoke chatgpt.tokens.use.direct'});
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'usage-chatgpt-plan-'));
  const previous = process.env.CODEX_HOME;
  try {
    process.env.CODEX_HOME = dir;
    fs.writeFileSync(path.join(dir, 'auth.json'), JSON.stringify({tokens: {access_token: codex('user-me', later), account_id: 'CLI_ACCOUNT'}}));
    const accounts = [['openai', {type: 'oauth', access: direct}],
      ['openai-codex', {type: 'oauth', access: codex('user-other', later)}],
      ['openai-codex', {type: 'oauth', access: codex('user-me', 1)}]];
    const requests = [];
    const fetch = async (url, options) => {
      requests.push([url, options.token, options.headers?.['ChatGPT-Account-Id']]);
      if (url === 'https://api.openai.com/v1/me') return {id: 'user-me', email: 'SECRET'};
      return {rate_limit: {secondary_window: {used_percent: 26, limit_window_seconds: 604800}}};
    };
    const r = await providerUsage('openai', accounts[0][1], fetch, accounts);
    assert.deepEqual(r.windows.map(w => [w.label, w.usedPercent]), [['Weekly', 26]]);
    // Another user's sign-in and an expired one are skipped for Codex CLI's.
    assert.deepEqual(requests, [['https://api.openai.com/v1/me', direct, undefined],
      ['https://chatgpt.com/backend-api/wham/usage', codex('user-me', later), 'CLI_ACCOUNT']]);
    assert.ok(!JSON.stringify(r).includes('SECRET'));

    fs.rmSync(path.join(dir, 'auth.json'));
    requests.length = 0;
    assert.deepEqual(await providerUsage('openai', accounts[0][1], fetch, accounts), {windows: [], status: 'notReported'});
    assert.equal(requests.length, 1);

    // A Codex-style OpenAI sign-in still reads its own account.
    requests.length = 0;
    await providerUsage('openai', {type: 'oauth', access: codex('user-me', later)}, fetch, accounts);
    assert.deepEqual(requests, [['https://chatgpt.com/backend-api/wham/usage', codex('user-me', later), 'ACCOUNT_user-me']]);

    // A scope claim sent as an array is read the same way.
    requests.length = 0;
    await providerUsage('openai', {type: 'oauth', access: jwt({exp: later, scope: ['openid', 'chatgpt.tokens.use.direct']})}, fetch, []);
    assert.equal(requests[0][0], 'https://api.openai.com/v1/me');
  } finally {
    previous == null ? delete process.env.CODEX_HOME : process.env.CODEX_HOME = previous;
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

for (const id of ['pi', 'opencode', 'hermes']) {
  test(`${id} reads each configured account and isolates failed provider checks`, async () => {
    const accounts = [['anthropic', {access: 'ONE'}], ['openai-codex', {access: 'TWO'}], ['custom-id-SECRET', {key: 'SECRET'}], ['anthropic', {access: 'THREE'}]];
    const seen = [];
    const r = await multiProvider(id, accounts, async (provider, credential) => {
      seen.push(credential.access || credential.key);
      if (credential.access === 'TWO') throw new Error('signInRequired');
      if (credential.key) return {windows: [], status: 'notReported'};
      return {windows: [{label: 'Weekly', usedPercent: 20}]};
    });
    assert.equal(seen.length, 4);
    assert.equal(r.windows.length, 2);
    assert.equal(r.status, 'available');
    assert.equal(r.windows[1].label, 'Anthropic · Account 2 · Weekly');
    assert.deepEqual(r.notices, [{provider: 'OpenAI Codex', status: 'signInRequired'}, {provider: 'Custom provider', status: 'notReported'}]);
    assert.ok(!JSON.stringify(r).includes('SECRET'));
  });
}

test('saved accounts stay scoped to each tool and Hermes deduplicates its pool', () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'monkeyssh-accounts-'));
  const keys = ['PI_CODING_AGENT_DIR', 'XDG_DATA_HOME', 'HERMES_HOME', 'OPENCODE_AUTH_CONTENT'];
  const previous = Object.fromEntries(keys.map(k => [k, process.env[k]]));
  try {
    delete process.env.OPENCODE_AUTH_CONTENT;
    process.env.PI_CODING_AGENT_DIR = path.join(dir, 'pi');
    process.env.XDG_DATA_HOME = path.join(dir, 'data');
    process.env.HERMES_HOME = path.join(dir, 'hermes');
    for (const d of ['pi', 'data/opencode', 'hermes']) fs.mkdirSync(path.join(dir, d), {recursive: true});
    fs.writeFileSync(path.join(dir, 'pi/auth.json'), JSON.stringify({anthropic: {type: 'oauth', access: 'PI'}}));
    fs.writeFileSync(path.join(dir, 'data/opencode/auth.json'), JSON.stringify({openai: {type: 'oauth', access: 'OPENCODE'}}));
    fs.writeFileSync(path.join(dir, 'hermes/auth.json'), JSON.stringify({providers: {nous: {access_token: 'HERMES'}},
      credential_pool: {nous: [{access_token: 'HERMES'}, {access_token: 'SECOND'}]}}));
    assert.deepEqual(configuredAccounts('pi').map(([, c]) => c.access), ['PI']);
    assert.deepEqual(configuredAccounts('opencode').map(([, c]) => c.access), ['OPENCODE']);
    assert.deepEqual(configuredAccounts('hermes').map(([, c]) => c.access_token), ['HERMES', 'SECOND']);
    // Unknown or non-multi-provider agents must never fall through to Hermes accounts.
    for (const other of ['unknown-agent', 'claude', 'toString', '__proto__', '']) {
      assert.deepEqual(configuredAccounts(other), []);
    }
  } finally {
    for (const key of keys) previous[key] == null ? delete process.env[key] : process.env[key] = previous[key];
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

test('AGENT_PROBES and providerNames stay in parity with docs/agent-contract.json', async () => {
  const fs = require('fs'), path = require('path');
  const {AGENT_PROBES, ACCOUNT_READERS, providerNames, probe} = require('../../assets/scripts/agent_usage_probe.cjs');
  const contract = JSON.parse(
    fs.readFileSync(path.join(__dirname, '../../docs/agent-contract.json'), 'utf8'),
  );
  const expectedUsageIds = contract.agents.map(agent => agent.usageId);
  assert.deepEqual(Object.keys(AGENT_PROBES).sort(), [...expectedUsageIds].sort());
  for (const id of expectedUsageIds) {
    const entry = AGENT_PROBES[id];
    assert.equal(typeof entry.probe, 'function', `AGENT_PROBES.${id}.probe must be a function`);
    if (entry.env !== undefined) {
      assert.equal(typeof entry.env, 'object', `AGENT_PROBES.${id}.env must be an object`);
      assert.ok(entry.env !== null && !Array.isArray(entry.env));
    }
  }
  for (const id of Object.keys(ACCOUNT_READERS)) {
    assert.ok(Object.prototype.hasOwnProperty.call(AGENT_PROBES, id), `ACCOUNT_READERS.${id} must exist in AGENT_PROBES`);
    assert.equal(typeof ACCOUNT_READERS[id], 'function');
  }
  for (const [providerId, displayName] of Object.entries(contract.piUsageProviders)) {
    assert.equal(providerNames[providerId], displayName, `providerNames.${providerId} must match agent-contract.json`);
  }
  for (const badId of ['unknown-agent', 'toString', '__proto__', 'constructor']) {
    assert.deepEqual(await probe(badId, ''), {status: 'unsupported'});
  }
});

test('formatWindowDuration maps standard and fallback window labels', () => {
  const {formatWindowDuration} = require('../../assets/scripts/agent_usage_probe.cjs');
  assert.equal(formatWindowDuration(10080, 'Fallback'), 'Weekly');
  assert.equal(formatWindowDuration(300, 'Fallback'), '5 hours');
  assert.equal(formatWindowDuration(180, 'Fallback'), '180 minutes');
  for (const missing of [0, -60, null, undefined, NaN, '300']) {
    assert.equal(formatWindowDuration(missing, 'Fallback'), 'Fallback');
  }
});

test('agent-specific environment overrides stay scoped to their own probe', {skip: process.platform === 'win32'}, async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const {probe} = require('../../assets/scripts/agent_usage_probe.cjs');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'monkeyssh-probe-env-'));
  const scopedKeys = ['COPILOT_TELEMETRY_ENABLED', 'MUSE_NO_AUTO_UPDATE', 'AGY_CLI_DISABLE_AUTO_UPDATE'];
  const saved = Object.fromEntries(scopedKeys.map(k => [k, process.env[k]]));
  try {
    for (const k of scopedKeys) delete process.env[k];

    // Codex receives only global defaults (NO_COLOR, OTEL_SDK_DISABLED), not other agents' vars.
    const fakeCodex = path.join(dir, 'codex');
    fs.writeFileSync(fakeCodex, `#!/usr/bin/env node
      if (process.env.NO_COLOR !== '1' || process.env.OTEL_SDK_DISABLED !== 'true') process.exit(11);
      if (process.env.COPILOT_TELEMETRY_ENABLED !== undefined ||
          process.env.MUSE_NO_AUTO_UPDATE !== undefined ||
          process.env.AGY_CLI_DISABLE_AUTO_UPDATE !== undefined) process.exit(12);
      require('readline').createInterface({input: process.stdin}).on('line', line => {
        const req = JSON.parse(line);
        if (!req.id) return;
        const result = req.id === 1 ? {} : {rateLimits: {primary: {usedPercent: 10, windowDurationMins: 300}}};
        process.stdout.write(JSON.stringify({id: req.id, result}) + '\\n');
      });`, {mode: 0o700});
    const codexResult = await probe('codex', fakeCodex);
    assert.equal(codexResult.status, 'available');
    assert.equal(codexResult.windows[0].usedPercent, 10);

    // Copilot receives COPILOT_TELEMETRY_ENABLED=false without Muse/Agy overrides.
    const fakeCopilot = path.join(dir, 'copilot');
    fs.writeFileSync(fakeCopilot, `#!/usr/bin/env node
      if (process.env.NO_COLOR !== '1' || process.env.OTEL_SDK_DISABLED !== 'true') process.exit(21);
      if (process.env.COPILOT_TELEMETRY_ENABLED !== 'false') process.exit(22);
      if (process.env.MUSE_NO_AUTO_UPDATE !== undefined ||
          process.env.AGY_CLI_DISABLE_AUTO_UPDATE !== undefined) process.exit(23);
      process.stdin.once('data', () => {
        const body = JSON.stringify({jsonrpc: '2.0', id: 2, result: {
          quotaSnapshots: {premium_interactions: {remainingPercentage: 80, entitlementRequests: 100}},
        }});
        process.stdout.write('Content-Length: ' + Buffer.byteLength(body) + '\\r\\n\\r\\n' + body);
      });`, {mode: 0o700});
    const copilotResult = await probe('copilot', fakeCopilot);
    assert.equal(copilotResult.status, 'available');
    assert.equal(copilotResult.windows[0].usedPercent, 20);

    // Muse receives MUSE_NO_AUTO_UPDATE=1 without Copilot/Agy overrides.
    const fakeMuse = path.join(dir, 'muse');
    fs.writeFileSync(fakeMuse, `#!/usr/bin/env node
      if (process.env.NO_COLOR !== '1' || process.env.OTEL_SDK_DISABLED !== 'true') process.exit(31);
      if (process.env.MUSE_NO_AUTO_UPDATE !== '1') process.exit(32);
      if (process.env.COPILOT_TELEMETRY_ENABLED !== undefined ||
          process.env.AGY_CLI_DISABLE_AUTO_UPDATE !== undefined) process.exit(33);
      process.stdout.write(JSON.stringify({window: {usedPercent: 15, windowDurationMins: 300}}) + '\\n');`, {mode: 0o700});
    const museResult = await probe('muse', fakeMuse);
    assert.equal(museResult.status, 'available');
    assert.equal(museResult.windows[0].usedPercent, 15);
  } finally {
    for (const k of scopedKeys) saved[k] == null ? delete process.env[k] : process.env[k] = saved[k];
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

test('Hermes accounts come from the home Hermes uses on each platform', () => {
  const {hermesHome} = require('../../assets/scripts/agent_usage_probe.cjs');
  const user = 'C:\\Users\\demo';
  assert.equal(hermesHome({}, 'linux', '/home/demo'), '/home/demo/.hermes');
  assert.equal(hermesHome({}, 'darwin', '/Users/demo'), '/Users/demo/.hermes');
  // Hermes and its Windows installer default to %LOCALAPPDATA%\hermes.
  assert.equal(hermesHome({LOCALAPPDATA: `${user}\\AppData\\Local`}, 'win32', user), `${user}\\AppData\\Local\\hermes`);
  assert.equal(hermesHome({LOCALAPPDATA: ' '}, 'win32', user), `${user}\\AppData\\Local\\hermes`);
  for (const platform of ['linux', 'win32']) {
    assert.equal(hermesHome({HERMES_HOME: ' D:\\hermes ', LOCALAPPDATA: 'C:\\x'}, platform, user), 'D:\\hermes');
  }
});

test('Antigravity uses the quota-summary request schema and falls back on older CLIs', async () => {
  const {antigravity} = require('../../assets/scripts/agent_usage_probe.cjs');
  const methods = [];
  const result = await antigravity('', {ports: [{port: 12345, csrf: 'CSRF_TOKEN'}], request: async (url, options) => {
    methods.push(url.split('/').pop());
    assert.equal(options.local, true);
    assert.equal(options.headers['x-codeium-csrf-token'], 'CSRF_TOKEN');
    if (methods.length === 1) {
      assert.deepEqual(options.body, {forceRefresh: true});
      throw new Error('unavailable');
    }
    return {userStatus: {email: 'SECRET', cascadeModelConfigData: {clientModelConfigs: [
      {label: 'Pro', quotaInfo: {remainingFraction: .75, resetTime: '2026-10-01T00:00:00Z'}},
    ]}}};
  }});
  assert.deepEqual(methods, ['RetrieveUserQuotaSummary', 'GetUserStatus']);
  assert.equal(result.windows[0].usedPercent, 25);
  assert.ok(!JSON.stringify(result).includes('SECRET'));
});

test('Antigravity parses headless CLI /usage JSON and gates version >= 1.1.11', () => {
  const {
    antigravitySupportsHeadlessUsage,
    antigravityUsage,
    extractAntigravityCsrf,
    parseAntigravityLsof,
    parseAntigravityProcNet,
    parseAntigravityWindowsListeners,
  } = require('../../assets/scripts/agent_usage_probe.cjs');

  for (const rejected of [
    '',
    '1.0.99',
    '1.1.10',
    '1.1.11-rc.1',
    '1.1.11-beta.0',
    'Node 22.0.0\nagy 1.1.10',
    '1.107.0\nabcdef1234567890\narm64',
    'unknown 1.5.14',
  ]) {
    assert.equal(antigravitySupportsHeadlessUsage(rejected), false, `expected reject: ${JSON.stringify(rejected)}`);
  }
  for (const accepted of ['1.1.11', '1.1.11+build.1', '1.1.12-rc.1', '1.5.14\n', 'agy 2.0.0', 'antigravity-cli v1.2.0']) {
    assert.equal(antigravitySupportsHeadlessUsage(accepted), true, `expected accept: ${JSON.stringify(accepted)}`);
  }

  assert.equal(extractAntigravityCsrf('agy --csrf_token=tok123 --other'), 'tok123');
  assert.equal(extractAntigravityCsrf('agy --csrf_token "tok 456"'), 'tok 456');

  // Loopback parsers preserve IPv4 vs IPv6 family and PID, and drop non-loopback listeners.
  assert.deepEqual(parseAntigravityLsof(
    'p123\nf10\ntIPv4\nn127.0.0.1:5000\nf11\ntIPv6\nn[::1]:5000\nf12\ntIPv4\nn192.168.1.5:5001\nf13\ntIPv6\nn*:5002\n',
    'CSRF_A',
  ), [
    {host: '127.0.0.1', port: 5000, csrf: 'CSRF_A', pid: 123},
    {host: '::1', port: 5000, csrf: 'CSRF_A', pid: 123},
    {host: '::1', port: 5002, csrf: 'CSRF_A', pid: 123},
  ]);
  const sockets = new Set(['101', '102', '103']);
  assert.deepEqual(parseAntigravityProcNet(
    '  0: 0100007F:1388 00000000:0000 0A 00:00 00:00 00 0 0 101\n' +
    '  1: 0501A8C0:1389 00000000:0000 0A 00:00 00:00 00 0 0 102\n',
    false, sockets, 'CSRF_B', 456,
  ), [{host: '127.0.0.1', port: 5000, csrf: 'CSRF_B', pid: 456}]);
  assert.deepEqual(parseAntigravityProcNet(
    '  0: 00000000000000000000000001000000:1388 00000000000000000000000000000000:0000 0A 00:00 00:00 00 0 0 103\n',
    true, sockets, 'CSRF_C', 456,
  ), [{host: '::1', port: 5000, csrf: 'CSRF_C', pid: 456}]);
  assert.deepEqual(parseAntigravityWindowsListeners([
    {OwningProcess: 789, LocalAddress: '127.0.0.1', LocalPort: 5000, CommandLine: 'agy.exe --csrf_token=WIN_V4'},
    {OwningProcess: 789, LocalAddress: '::1', LocalPort: 5000, CommandLine: 'agy.exe --csrf_token WIN_V6'},
    {OwningProcess: 790, LocalAddress: '10.0.0.5', LocalPort: 5001, CommandLine: 'agy.exe --csrf_token=LAN'},
  ]), [
    {host: '127.0.0.1', port: 5000, csrf: 'WIN_V4', pid: 789},
    {host: '::1', port: 5000, csrf: 'WIN_V6', pid: 789},
  ]);

  const parsed = antigravityUsage({
    conversation_id: '',
    status: 'SUCCESS',
    command: {
      name: 'usage',
      data: {
        description: 'SECRET',
        groups: [
          {
            name: 'Gemini Models',
            buckets: [
              {id: 'gemini-weekly', name: 'Weekly Limit Remaining', remaining_fraction: 0.75, reset_time: '2026-11-28T15:36:54Z'},
              {id: 'gemini-5h', name: 'Five Hour Limit Remaining', remaining_fraction: 1, reset_time: '2026-11-21T20:36:54Z'},
              {id: 'disabled', name: 'Hidden', remaining_fraction: 0.5, disabled: true},
            ],
          },
          {
            name: 'Claude and GPT models',
            buckets: [
              {id: '3p-weekly', name: 'Weekly Limit Remaining', remaining_fraction: 0, reset_time: '2026-11-28T15:36:54Z'},
            ],
          },
        ],
      },
    },
  });
  assert.deepEqual(parsed.windows, [
    {label: 'Gemini Models · Weekly Limit Remaining', usedPercent: 25, resetsAt: '2026-11-28T15:36:54.000Z'},
    {label: 'Gemini Models · Five Hour Limit Remaining', usedPercent: 0, resetsAt: '2026-11-21T20:36:54.000Z'},
    {label: 'Claude and GPT models · Weekly Limit Remaining', usedPercent: 100, resetsAt: '2026-11-28T15:36:54.000Z'},
  ]);
  assert.ok(!JSON.stringify(parsed).includes('SECRET'));
});

test('Antigravity runs `agy -p /usage --output-format json` on 1.1.11+ and stops early when signed out', {skip: process.platform === 'win32'}, async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const {antigravity, antigravityCli} = require('../../assets/scripts/agent_usage_probe.cjs');

  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'monkeyssh-agy-cli-'));
  try {
    const makeFakeAgy = (name, body) => {
      const file = path.join(dir, name);
      fs.writeFileSync(file, `#!/usr/bin/env node\n${body}\n`, {mode: 0o700});
      return file;
    };

    // Older CLI (< 1.1.11), prerelease 1.1.11-rc.1, and multi-line launcher banners must never be called with `-p`.
    const oldChecks = [
      ['old', '1.1.10'],
      ['prerelease', '1.1.11-rc.1'],
      ['banner', 'Node 22.0.0\\nagy 1.1.10'],
      ['desktop', '1.107.0\\nabcdef123456\\narm64'],
    ].map(async ([label, versionOut]) => {
      const marker = path.join(dir, `invoked-${label}`);
      const fake = makeFakeAgy(`agy-${label}`, `
        if (process.argv.includes('--version')) { console.log("${versionOut}"); process.exit(0); }
        require('fs').writeFileSync(${JSON.stringify(marker)}, 'PROMPTED');
        process.exit(1);
      `);
      assert.equal(await antigravityCli(fake), null);
      assert.equal(fs.existsSync(marker), false);
      await assert.rejects(antigravity(fake, {ports: []}), /needsRunning/);
    });

    // 1.1.11 invokes `-p /usage --output-format json` without --print-timeout and disables auto-update.
    const cli1111 = makeFakeAgy('agy-1111', `
      if (process.env.AGY_CLI_DISABLE_AUTO_UPDATE !== '1') process.exit(8);
      if (process.argv.includes('--version')) { console.log('1.1.11'); process.exit(0); }
      if (process.argv.slice(2).join(' ') !== '-p /usage --output-format json') process.exit(9);
      console.log(JSON.stringify({
        status: 'SUCCESS',
        command: {name: 'usage', data: {groups: [{name: 'Gemini Models', buckets: [
          {name: 'Weekly Limit Remaining', remaining_fraction: 0.75},
        ]}]}},
      }));
    `);

    // 1.5.14 adds --print-timeout and disables auto-update without scanning local ports.
    const modernAgy = makeFakeAgy('agy-modern', `
      if (process.env.AGY_CLI_DISABLE_AUTO_UPDATE !== '1') process.exit(8);
      if (process.argv.includes('--version')) { console.log('1.5.14'); process.exit(0); }
      const args = process.argv.slice(2);
      if (args.slice(0, 4).join(' ') !== '-p /usage --output-format json' || args[4] !== '--print-timeout' || !/^\\d+s$/.test(args[5])) process.exit(9);
      console.log(JSON.stringify({
        status: 'SUCCESS',
        command: {name: 'usage', data: {groups: [{name: 'Gemini Models', buckets: [
          {name: 'Weekly Limit Remaining', remaining_fraction: 0.5, reset_time: '2026-11-28T15:00:00Z'},
        ]}]}},
      }));
    `);

    // Signed-out CLI writes auth prompt to stderr and hangs; probe kills it immediately.
    const unauthedAgy = makeFakeAgy('agy-unauthed', `
      if (process.argv.includes('--version')) { console.log('1.5.14'); process.exit(0); }
      process.stderr.write('Authentication required. Please visit the URL to log in:\\n  https://example.test/auth\\n');
      setTimeout(() => {}, 60000);
    `);

    // GEMINI_API_KEY mode exits with code 2 and points to AI Studio.
    const apiKeyAgy = makeFakeAgy('agy-apikey', `
      if (process.argv.includes('--version')) { console.log('1.5.14'); process.exit(0); }
      process.stderr.write('/usage is unavailable with GEMINI_API_KEY; see https://aistudio.google.com/usage\\n');
      process.exit(2);
    `);

    // HTTP 429 on stderr reports rateLimited; incidental 429 (line numbers / timestamps) does not.
    const throttledAgy = makeFakeAgy('agy-429', `
      if (process.argv.includes('--version')) { console.log('1.5.14'); process.exit(0); }
      process.stderr.write('AGY_ERROR: {"code":429,"status":"RESOURCE_EXHAUSTED"}\\n');
      process.exit(3);
    `);

    const incidental429Agy = makeFakeAgy('agy-line429', `
      if (process.argv.includes('--version')) { console.log('1.5.14'); process.exit(0); }
      process.stderr.write('E1121 11:30:00.429 client.go:429] connection reset\\n');
      process.exit(1);
    `);

    // Shared deadline bounds version + usage and skips local fallback after a timeout.
    // Use /bin/sh instead of node so V8 startup latency under heavy CPU load
    // never pushes the --version probe past the shared 600ms budget.
    const slowAgy = path.join(dir, 'agy-slow');
    fs.writeFileSync(slowAgy, '#!/bin/sh\n' +
      'if [ "$1" = "--version" ]; then sleep 0.15; echo 1.5.14; exit 0; fi\n' +
      'exec sleep 5\n', {mode: 0o700});

    await Promise.all([
      ...oldChecks,
      (async () => {
        assert.equal((await antigravity(cli1111, {ports: []})).windows[0].usedPercent, 25);
      })(),
      (async () => {
        const result = await antigravity(modernAgy, {
          ports: () => { throw new Error('local scan should not run when CLI succeeds'); },
        });
        assert.deepEqual(result.windows, [
          {label: 'Gemini Models · Weekly Limit Remaining', usedPercent: 50, resetsAt: '2026-11-28T15:00:00.000Z'},
        ]);
      })(),
      (async () => {
        const t0 = Date.now();
        await assert.rejects(antigravity(unauthedAgy, {
          ports: () => { throw new Error('should not fall back on signInRequired'); },
        }), /signInRequired/);
        assert.ok(Date.now() - t0 < 5000);
      })(),
      (async () => {
        assert.deepEqual(await antigravity(apiKeyAgy, {
          ports: () => { throw new Error('should not fall back on notReported'); },
        }), {windows: [], status: 'notReported'});
      })(),
      (async () => {
        await assert.rejects(antigravity(throttledAgy, {
          ports: () => { throw new Error('should not fall back on rateLimited'); },
        }), /rateLimited/);
      })(),
      (async () => {
        await assert.rejects(antigravity(incidental429Agy, {ports: []}), /unavailable/);
      })(),
      (async () => {
        // Non-timeout CLI failure falls back to local server; empty supported CLI returns empty windows (not needsRunning).
        const fallback = await antigravity('/fake/agy', {
          cli: async () => { throw new Error('unavailable'); },
          ports: [{host: '127.0.0.1', port: 12345, csrf: 'TOK'}],
          request: async () => ({groups: [{displayName: 'Local', buckets: [{displayName: '5h', remainingFraction: 0.25}]}]}),
        });
        assert.equal(fallback.windows[0].usedPercent, 75);
        assert.deepEqual(await antigravity('/fake/agy', {cli: async () => ({windows: []}), ports: []}), {windows: []});
      })(),
    ]);

    // Run the tight 600ms timeout check outside the parallel burst so process
    // launch contention cannot push the 250ms --version probe past the budget.
    const t1 = Date.now();
    await assert.rejects(antigravity(slowAgy, {
      timeoutMs: 600,
      ports: () => { throw new Error('should not scan ports after CLI timeout'); },
    }), /timeout/);
    assert.ok(Date.now() - t1 < 2500);
  } finally {
    fs.rmSync(dir, {recursive: true, force: true});
  }
});


test('OpenCode matches inline auth precedence, BOM files, and credential read failures', async () => {
  const fs = require('fs'), os = require('os'), path = require('path');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'monkeyssh-opencode-auth-'));
  const previous = {XDG_DATA_HOME: process.env.XDG_DATA_HOME, OPENCODE_AUTH_CONTENT: process.env.OPENCODE_AUTH_CONTENT};
  try {
    process.env.XDG_DATA_HOME = dir;
    delete process.env.OPENCODE_AUTH_CONTENT;
    assert.deepEqual(configuredAccounts('opencode'), []);
    fs.mkdirSync(path.join(dir, 'opencode'));
    const file = path.join(dir, 'opencode', 'auth.json');
    fs.writeFileSync(file, '\uFEFF' + JSON.stringify({openai: {type: 'oauth', access: 'FILE'}}));
    assert.equal(configuredAccounts('opencode')[0][1].access, 'FILE');
    process.env.OPENCODE_AUTH_CONTENT = JSON.stringify({anthropic: {type: 'oauth', access: 'INLINE'}});
    assert.equal(configuredAccounts('opencode')[0][1].access, 'INLINE');
    process.env.OPENCODE_AUTH_CONTENT = '{';
    assert.equal(configuredAccounts('opencode')[0][1].access, 'FILE');
    process.env.OPENCODE_AUTH_CONTENT = '{}';
    assert.deepEqual(configuredAccounts('opencode'), []);
    delete process.env.OPENCODE_AUTH_CONTENT;
    fs.writeFileSync(file, JSON.stringify({custom: {type: 'wellknown', key: 'KEY', token: 'TOKEN'}}));
    assert.equal((await multiProvider('opencode')).notices[0].status, 'notReported');
    for (const malformed of ['{', 'null', '[]']) {
      fs.writeFileSync(file, malformed);
      assert.deepEqual(await require('../../assets/scripts/agent_usage_probe.cjs').probe('opencode', ''), {status: 'unavailable'});
    }
    fs.rmSync(file);
    fs.mkdirSync(file);
    assert.throws(() => configuredAccounts('opencode'), /unavailable/);
  } finally {
    for (const [key, value] of Object.entries(previous)) value == null ? delete process.env[key] : process.env[key] = value;
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

test('Muse usage reads the subscription window and weekly allowance', () => {
  const {museUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const usage = {observedAtMs: 1793000000000, tier: 'pro',
    window: {usedPercent: 112, resetsAtMs: 1793001800000, windowDurationMins: 300},
    weekly: {usedPercent: 40, resetsAtMs: 1793500000000}};
  const expected = {windows: [
    {label: '5 hours', usedPercent: 112, resetsAt: new Date(1793001800000).toISOString()},
    {label: 'Weekly', usedPercent: 40, resetsAt: new Date(1793500000000).toISOString()},
  ]};
  assert.deepEqual(museUsage(usage), expected);
  assert.deepEqual(museUsage({usage}), expected);
  assert.equal(museUsage({usage: {...usage, window: {...usage.window, windowDurationMins: 180}}}).windows[0].label, '180 minutes');
  // A 7-day rolling current window alongside a separate weekly bucket stays
  // distinct so Dart's single-match `'Weekly'` ring selector preserves weekly.
  assert.deepEqual(
    museUsage({
      window: {usedPercent: 20, resetsAtMs: 1793001800000, windowDurationMins: 10080},
      weekly: {usedPercent: 60, resetsAtMs: 1793500000000},
    }),
    {windows: [
      {label: 'Current window', usedPercent: 20, resetsAt: new Date(1793001800000).toISOString()},
      {label: 'Weekly', usedPercent: 60, resetsAt: new Date(1793500000000).toISOString()},
    ]},
  );
  // Without a separate weekly field, a 10,080-minute current window keeps `'Weekly'`.
  assert.deepEqual(
    museUsage({window: {usedPercent: 20, resetsAtMs: 1793001800000, windowDurationMins: 10080}}),
    {windows: [{label: 'Weekly', usedPercent: 20, resetsAt: new Date(1793001800000).toISOString()}]},
  );
  for (const empty of [{}, null, {usage: {}}, {window: {usedPercent: 'x'}}]) {
    assert.deepEqual(museUsage(empty), {windows: [], status: 'notReported'});
  }
});

test('OpenCode 2 Console limits report Go meters and spending budgets', () => {
  const {openCodeLimitsUsage} = require('../../assets/scripts/agent_usage_probe.cjs');
  const reset = 1793001800000, iso = new Date(reset).toISOString();
  const meter = percent => ({percent, limited: false, resetsAt: reset});
  const budget = fields => ({id: 'b', limit: 50, spent: 10, scope: 'combined', per: 'set', coverage: 'all',
    models: [], vendors: [], picked: true, shared: false, resetsAt: reset, ...fields});
  const result = openCodeLimitsUsage({location: {directory: '/private'}, data: {
    workspace: {id: 'wrk_PRIVATE', name: 'PRIVATE_ORG', usageURL: 'https://opencode.ai/console/wrk_PRIVATE/activity/overview'},
    go: {rolling: meter(12.5), weekly: meter(40), monthly: meter(61)},
    budgets: [
      budget({}),
      budget({coverage: 'models', models: [{providerID: 'opencode', modelID: 'a', name: 'Model A'}, {providerID: 'opencode', modelID: 'b', name: 'Model B'}]}),
      budget({per: 'model', limit: 15, spent: 0, coverage: 'models', models: [
        {providerID: 'opencode', modelID: 'a', name: 'Model A', spent: 3}, {providerID: 'opencode', modelID: 'b', name: 'Model B'}]}),
      budget({limit: 0}),
    ],
  }});
  assert.deepEqual(result.windows.map(w => [w.label, w.usedPercent, w.used ?? null, w.limit ?? null, w.unit ?? null, w.resetsAt]), [
    ['Go · 5 hours', 12.5, null, null, null, iso],
    ['Go · Weekly', 40, null, null, null, iso],
    ['Go · Monthly', 61, null, null, null, iso],
    ['Budget', 20, 10, 50, 'USD', iso],
    ['Budget · Model A, Model B', 20, 10, 50, 'USD', iso],
    ['Budget · Model A', 20, 3, 15, 'USD', iso],
  ]);
  assert.ok(!JSON.stringify(result).includes('PRIVATE'));
  // A Console sign-in without Go or budgets, and no Console sign-in at all.
  assert.deepEqual(openCodeLimitsUsage({data: {workspace: {id: 'w', usageURL: 'u'}, budgets: []}}), {windows: [], status: 'notReported'});
  assert.deepEqual(openCodeLimitsUsage({location: {directory: '/'}, data: null}), {windows: [], status: 'notReported'});
});

test('OpenCode 2 asks its own server for the active Console sign-in once', async () => {
  const {openCodeReader, multiProvider} = require('../../assets/scripts/agent_usage_probe.cjs');
  const calls = [];
  const run = async (executable, args) => {
    calls.push([executable, ...args]);
    return {data: {workspace: {id: 'w', usageURL: 'u'}, go: {rolling: {percent: 30, limited: false, resetsAt: 1}}, budgets: []}};
  };
  const accounts = [
    ['opencode', {type: 'oauth', access: 'CONSOLE', metadata: {orgID: 'org'}}],
    ['opencode', {type: 'oauth', access: 'OLD', inactive: true}],
    ['openrouter', {type: 'api', key: 'not-openrouter'}],
  ];
  const result = await multiProvider('opencode', accounts, openCodeReader('/opt/opencode', true, run));
  assert.deepEqual(calls, [['/opt/opencode', 'api', '--standalone', 'experimental.usage.limits']]);
  assert.deepEqual(result.windows.map(w => [w.label, w.usedPercent]), [['OpenCode · Account 1 · Go · 5 hours', 30]]);
  assert.deepEqual(result.notices.map(n => [n.provider, n.status]),
    [['OpenCode · Account 2', 'notReported'], ['OpenRouter', 'notReported']]);
  // OpenCode 1 has no usage limits operation; its Zen key reports nothing.
  calls.length = 0;
  const v1 = await multiProvider('opencode', accounts.slice(0, 1), openCodeReader('/opt/opencode', false, run));
  assert.deepEqual(calls, []);
  assert.deepEqual(v1.notices, [{provider: 'OpenCode', status: 'notReported'}]);
  // A failed call is unavailable, not a stale or invented reading.
  const failed = await multiProvider('opencode', accounts.slice(0, 1),
    openCodeReader('/opt/opencode', true, async () => { throw new Error('unavailable'); }));
  assert.deepEqual(failed.notices, [{provider: 'OpenCode', status: 'unavailable'}]);
});

test('version hints optimize OpenCode and only reject old Antigravity builds early', async t => {
  const {antigravityCli, openCodeAccounts} = require('../../assets/scripts/agent_usage_probe.cjs');
  const openCodeCalls = [];
  const runOpenCode = async (executable, args) => {
    openCodeCalls.push([executable, ...args]);
    throw new Error('unavailable');
  };
  // OpenCode 1 hint skips both `auth export` and `--version`.
  assert.equal(await openCodeAccounts('/opt/opencode', runOpenCode, '1.9.4'), null);
  assert.deepEqual(openCodeCalls, []);
  // OpenCode 2 hint skips `--version` after a failed `auth export`.
  await assert.rejects(openCodeAccounts('/opt/opencode', runOpenCode, '2.1.0'), /unavailable/);
  assert.deepEqual(openCodeCalls, [['/opt/opencode', 'auth', 'export', '--standalone']]);

  t.mock.method(require('node:child_process'), 'spawn', () => {
    throw new Error('spawn must not be called when live --version rejects headless /usage');
  });

  // Antigravity below 1.1.11 skips `--version` and returns null immediately.
  let agyVersionCalled = false;
  assert.equal(
    await antigravityCli('/opt/agy', async () => {
      agyVersionCalled = true;
      return '1.5.0';
    }, Date.now() + 5000, 1000, undefined, '1.1.10'),
    null,
  );
  assert.equal(agyVersionCalled, false);

  // Normalized desktop-launcher hints (e.g. `1.107.0`) and stale positive hints
  // must still validate raw live `--version` output and never spawn `-p /usage`.
  for (const [hint, liveOutput] of [
    ['1.107.0', '1.107.0\nabcdef1234567890\narm64'],
    ['1.5.14', '1.1.10\n'],
  ]) {
    const versionCalls = [];
    assert.equal(
      await antigravityCli('/opt/agy', async (executable, args) => {
        versionCalls.push([executable, ...args]);
        return liveOutput;
      }, Date.now() + 5000, 1000, undefined, hint),
      null,
    );
    assert.deepEqual(versionCalls, [['/opt/agy', '--version']]);
  }
});

// Isolated subprocess and loopback tests that do not mutate process-global
// environment variables, os.homedir, or child_process.spawn.
describe('isolated subprocess and loopback probes', {concurrency: true}, () => {
  test('HTTP 429 shares one request and preserves only the sanitized cooldown', async () => {
    const http = require('http');
    const {requestJson} = require('../../assets/scripts/agent_usage_probe.cjs');
    let requests = 0;
    const server = http.createServer((request, response) => {
      requests++;
      response.writeHead(429, request.url.endsWith('/dated') ? {
        Date: 'Sat, 12 Sep 2026 12:00:00 GMT', 'Retry-After': 'Sat, 12 Sep 2026 12:15:00 GMT',
      } : {'Retry-After': '900'});
      response.end('PRIVATE_RESPONSE');
    });
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    try {
      const url = `http://127.0.0.1:${server.address().port}/usage`;
      const results = await Promise.allSettled([
        requestJson(url, {token:'FIXTURE', local:true}),
        requestJson(url, {token:'FIXTURE', local:true}),
      ]);
      assert.equal(requests, 1);
      for (const result of results) {
        assert.equal(result.status, 'rejected');
        assert.equal(result.reason.message, 'rateLimited');
        assert.equal(result.reason.retryAfterSeconds, 900);
        assert.ok(!JSON.stringify(result.reason).includes('PRIVATE_RESPONSE'));
      }
      await assert.rejects(requestJson(url + '/dated', {local:true}), {message:'rateLimited', retryAfterSeconds:900});
      assert.equal(requests, 2);
    } finally {
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
    }
  });

  for (const framed of [true, false]) {
    test(`RPC supports fragmented ${framed ? 'Content-Length' : 'JSONL'} responses`, async () => {
      const source = `process.stdin.once('data', () => {
        const body = JSON.stringify({jsonrpc:'2.0', id:2, result:{ok:true}});
        const wire = ${framed} ? 'Content-Length: '+Buffer.byteLength(body)+'\\r\\n\\r\\n'+body : body+'\\n';
        process.stdout.write(wire.slice(0, 8));
        setTimeout(() => process.stdout.write(wire.slice(8)), 10);
      });`;
      assert.deepEqual(await rpc(process.execPath, ['-e', source], 'account.getQuota', framed, false), {ok: true});
    });
  }

  test('RPC errors do not propagate provider error text', async () => {
    const source = `process.stdin.once('data', () => process.stdout.write(JSON.stringify({id:2,error:{message:'SECRET'}})+'\\n'));`;
    await assert.rejects(rpc(process.execPath, ['-e', source], 'account/get', false, false),
      error => error.message === 'unavailable');
  });

  test('encoded SSH bootstrap returns only normalized data and handles initialization', async () => {
    const fs = require('fs');
    const os = require('os');
    const path = require('path');
    const cp = require('child_process');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'monkeyssh-usage-test-'));
    try {
      const executable = path.join(dir, "codex quote ' fixture");
      fs.writeFileSync(executable, `#!/usr/bin/env node
        const readline = require('readline');
        readline.createInterface({input: process.stdin}).on('line', line => {
          const request = JSON.parse(line);
          if (!request.id) return;
          const result = request.id === 1 ? {} : {rateLimits: {primary: {
            usedPercent: 42, windowDurationMins: 300, resetsAt: 1800000000}},
            accessToken: 'SECRET'};
          process.stdout.write(JSON.stringify({id:request.id,result})+'\\n');
        });`, {mode: 0o700});
      const script = fs.readFileSync(path.join(__dirname, '../../assets/scripts/agent_usage_probe.cjs'));
      const bootstrap = "process.env.MONKEYSSH_USAGE_PROBE='1';eval(Buffer.from('" +
        script.toString('base64') + "','base64').toString())";
      const input = Buffer.from(JSON.stringify({codex: executable})).toString('base64');
      const stdout = await new Promise((resolve, reject) => cp.execFile(
        process.execPath,
        ['-e', bootstrap, input],
        {encoding: 'utf8', timeout: 15000},
        (error, out) => error ? reject(error) : resolve(out),
      ));
      assert.ok(stdout.startsWith('__monkeyssh_usage__='));
      assert.ok(!stdout.includes('SECRET'));
      assert.equal(JSON.parse(stdout.split('=')[1]).windows[0].usedPercent, 42);
    } finally { fs.rmSync(dir, {recursive: true, force: true}); }
  });

  test('Windows stdin bootstrap accepts a fragmented payload without command expansion', async () => {
    const fs = require('fs'), path = require('path'), cp = require('child_process');
    const script = fs.readFileSync(path.join(__dirname, '../../assets/scripts/agent_usage_probe.cjs')).toString('base64');
    const bootstrap = "process.env.MONKEYSSH_USAGE_PROBE='1';const r=require('readline').createInterface({input:process.stdin});r.once('line',s=>{r.close();eval(Buffer.from(s,'base64').toString())})";
    const child = cp.spawn(process.execPath, ['-e', bootstrap, Buffer.from(JSON.stringify({unknown: ''})).toString('base64')]);
    let output = '';
    child.stdout.on('data', chunk => output += chunk);
    const closed = new Promise(resolve => child.on('close', resolve));
    child.stdin.write(script.slice(0, 200));
    child.stdin.end(script.slice(200) + '\n');
    assert.equal(await closed, 0);
    assert.equal(JSON.parse(output.split('=')[1]).status, 'unsupported');
  });

  test('Antigravity local fallback targets only the discovered loopback family and bypasses env proxies', async () => {
    const cp = require('child_process');
    const http = require('http');
    const {antigravity} = require('../../assets/scripts/agent_usage_probe.cjs');

    // An IPv6-only listener's CSRF token must never be sent to 127.0.0.1 on the same port.
    const seen = [];
    const res = await antigravity('', {ports: [{host: '::1', port: 54321, csrf: 'IPV6_ONLY_CSRF'}], request: async (url, options) => {
      seen.push({url, csrf: options.headers['x-codeium-csrf-token']});
      return {groups: [{displayName: 'Models', buckets: [{displayName: 'Weekly', remainingFraction: 0.5}]}]};
    }});
    assert.equal(seen.length, 1);
    assert.match(seen[0].url, /^https:\/\/\[::1\]:54321\//);
    assert.equal(seen[0].csrf, 'IPV6_ONLY_CSRF');
    assert.equal(res.windows[0].usedPercent, 50);

    // Dual-stack listeners on one PID are probed as alternatives and reported once,
    // while two distinct PIDs stay separate instances.
    const dualStack = await antigravity('', {ports: [
      {host: '127.0.0.1', port: 5000, csrf: 'SAME', pid: 123},
      {host: '::1', port: 5000, csrf: 'SAME', pid: 123},
    ], request: async () => ({groups: [{displayName: 'Models', buckets: [{displayName: 'Weekly', remainingFraction: 0.5}]}]})});
    assert.deepEqual(dualStack.windows.map(w => w.label), ['Models · Weekly']);

    const multiPid = await antigravity('', {ports: [
      {host: '127.0.0.1', port: 5000, csrf: 'A', pid: 100},
      {host: '::1', port: 5000, csrf: 'A', pid: 100},
      {host: '127.0.0.1', port: 5001, csrf: 'B', pid: 200},
    ], request: async url => ({groups: [{displayName: 'Models', buckets: [{displayName: 'Weekly', remainingFraction: url.includes(':5000/') ? 0.5 : 0.25}]}]})});
    assert.deepEqual(multiPid.windows.map(w => [w.label, w.usedPercent]), [
      ['Instance 1 · Models · Weekly', 50],
      ['Instance 2 · Models · Weekly', 75],
    ]);

    // Even with NODE_USE_ENV_PROXY=1 and HTTP_PROXY pointing at an interceptor, local: true skips the proxy.
    let proxyHits = 0;
    const proxy = http.createServer((req, res) => { proxyHits++; res.writeHead(200); res.end('{}'); });
    const target = http.createServer((req, res) => {
      res.writeHead(200, {'Content-Type': 'application/json'});
      res.end(JSON.stringify({ok: req.headers['x-codeium-csrf-token']}));
    });
    await new Promise(resolve => proxy.listen(0, '127.0.0.1', resolve));
    await new Promise(resolve => target.listen(0, '127.0.0.1', resolve));
    try {
      const out = await new Promise((resolve, reject) => cp.execFile(process.execPath, ['-e', `
        const {requestJson} = require(${JSON.stringify(require.resolve('../../assets/scripts/agent_usage_probe.cjs'))});
        requestJson('http://127.0.0.1:${target.address().port}/quota', {
          local: true, headers: {'x-codeium-csrf-token': 'LOCAL_CSRF'}, body: {},
        }).then(r => console.log(JSON.stringify(r)));
      `], {
        encoding: 'utf8',
        timeout: 5000,
        env: {...process.env, NODE_USE_ENV_PROXY: '1', HTTP_PROXY: `http://127.0.0.1:${proxy.address().port}`, NO_PROXY: ''},
      }, (error, stdout) => error ? reject(error) : resolve(stdout)));
      assert.deepEqual(JSON.parse(out.trim()), {ok: 'LOCAL_CSRF'});
      assert.equal(proxyHits, 0);
    } finally {
      proxy.closeAllConnections(); target.closeAllConnections();
      await Promise.all([new Promise(r => proxy.close(r)), new Promise(r => target.close(r))]);
    }
  });

  test('Muse usage runs `muse usage --json` without updating Muse', {skip: process.platform === 'win32'}, async () => {
    const fs = require('fs'), os = require('os'), path = require('path');
    const {probe} = require('../../assets/scripts/agent_usage_probe.cjs');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'muse-usage-'));
    try {
      const muse = path.join(dir, 'muse');
      fs.writeFileSync(muse, '#!/bin/sh\n' +
        '[ "$1 $2 $#" = "usage --json 2" ] && [ "$MUSE_NO_AUTO_UPDATE" = 1 ] || exit 3\n' +
        'echo \'{"observedAtMs":1,"tier":"pro","window":{"usedPercent":5,"resetsAtMs":1793001800000,"windowDurationMins":300},' +
        '"weekly":{"usedPercent":9,"resetsAtMs":1793500000000}}\'\n', {mode: 0o755});
      const result = await probe('muse', muse);
      assert.equal(result.status, 'available');
      assert.deepEqual(result.windows.map(w => [w.label, w.usedPercent]), [['5 hours', 5], ['Weekly', 9]]);
      // Not signed in, or a locked keychain over SSH: Muse exits non-zero.
      fs.writeFileSync(muse, '#!/bin/sh\necho "muse usage: not logged in" >&2\nexit 1\n', {mode: 0o755});
      assert.deepEqual(await probe('muse', muse), {status: 'unavailable'});
      assert.deepEqual(await probe('muse', path.join(dir, 'missing')), {status: 'unavailable'});
    } finally {
      fs.rmSync(dir, {recursive: true, force: true});
    }
  });
});
