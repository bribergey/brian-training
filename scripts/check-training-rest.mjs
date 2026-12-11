import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const path = process.argv[2] || (fs.existsSync('app/index.html') ? 'app/index.html' : 'brian_STAGING.html');
const html = fs.readFileSync(path, 'utf8');
const requests = [];
const context = vm.createContext({
  SB_URL: 'https://example.invalid',
  SB_KEY: 'public-test-key',
  authSession: { access_token: 'test-session' },
  fetch: async (url, options) => {
    requests.push({ url, ...options });
    return { ok: true, json: async () => [{ id: 'row' }] };
  },
});

for (const name of ['getSupabaseHeaders', 'sbGet', 'sbPost', 'sbPatch', 'sbDelete']) {
  const match = html.match(new RegExp('^(?:async )?function ' + name + '\\([^]*?^}', 'm'));
  assert.ok(match, `Missing ${name} in ${path}`);
  vm.runInContext(match[0], context);
}

const table = 'daily_logs_staging';
const filter = 'user_id=eq.codex_qa';
await context.sbGet(table, filter);
await context.sbPost(table, { user_id: 'codex_qa' });
await context.sbPatch(table, 'row', { notes: 'updated' }, filter);
await context.sbDelete(table, 'row', filter);
assert.equal(requests.length, 4);
for (const [index, request] of requests.entries()) {
  const method = ['GET', 'POST', 'PATCH', 'DELETE'][index];
  assert.equal(request.method || 'GET', method);
  assert.equal(request.headers[method === 'GET' ? 'Accept-Profile' : 'Content-Profile'], 'training');
  assert.equal(request.headers.Authorization, 'Bearer test-session');
  assert.equal(request.headers.apikey, 'public-test-key');
  const url = new URL(request.url);
  assert.equal(url.pathname, '/rest/v1/' + table);
  if (method !== 'POST') assert.equal(url.searchParams.get('user_id'), 'eq.codex_qa');
  if (method === 'PATCH' || method === 'DELETE') assert.equal(url.searchParams.get('id'), 'eq.row');
}
console.log('All four REST methods selected training with the signed-in session.');
