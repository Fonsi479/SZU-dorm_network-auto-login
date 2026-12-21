const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
// Scriptable accepts top-level await; wrap its complete source for Node.
const load = async () => {
  const context = vm.createContext({module: {exports: {}}});
  await vm.runInContext('(async () => {\n' + fs.readFileSync(__dirname + '/SZU-Dorm.js', 'utf8') + '\n})()', context);
  return context.module.exports;
};
const input = {ssid: 'SZU_CTC&CMCC', ip: '172.20.1.2'};
const offline = {result: 0, v46ip: input.ip};
const online = {result: 1, v46ip: input.ip, uid: 'fixture-user'};
function harness(responses) {
  const calls = [];
  let reads = 0;
  return {
    calls, get reads() { return reads; },
    credentials() { reads++; return {username: 'fixture-user', password: 'synthetic&value=?'}; },
    claimLogin() { return true; },
    async get(operation, query) {
      calls.push({operation, query});
      const response = responses.shift();
      if (response instanceof Error) throw response;
      if (response === undefined) throw new Error('unexpected request');
      return response;
    },
  };
}
function memoryFiles() {
  const entries = new Map();
  return {
    libraryDirectory() { return '/scriptable-library'; },
    joinPath(directory, name) { return directory + '/' + name; },
    writeString(path, value) { entries.set(path, value); },
    readString(path) { return entries.get(path); },
    fileExists(path) { return entries.has(path); },
    copy(source, destination) {
      if (entries.has(destination)) throw new Error('destination exists');
      entries.set(destination, entries.get(source));
    },
    remove(path) { entries.delete(path); },
  };
}
test('verified login sequence and wire encoding inputs', async () => {
  const lib = await load();
  const io = harness([offline, {list: []}, offline, {result: 1}, online]);
  assert.equal((await lib.run(input, io)).code, 'success');
  assert.deepEqual(io.calls.map(c => c.operation), ['status', 'list', 'status', 'login', 'status']);
  assert.equal(io.calls[3].query.user_account, ',1,fixture-user');
  assert.equal(io.calls[3].query.wlan_user_ip, input.ip);
  assert.equal(io.calls[3].query.wlan_user_mac, undefined);
});
test('reject other networks and absent input without network or credential reads', async () => {
  const lib = await load();
  for (const value of [null, {}, {...input, ssid: 'Home'}, {...input, ip: '192.168.1.2'}, {...input, ip: '172.20.999.1'}]) {
    const io = harness([]);
    assert.equal((await lib.run(value, io)).code, 'network');
    assert.equal(io.calls.length, 0);
    assert.equal(io.reads, 0);
  }
});
test('unknown source or state never reads credentials', async () => {
  const lib = await load();
  for (const value of [{result: 0}, {...offline, v46ip: '172.20.1.3'}, {...offline, result: 'changed'}]) {
    const io = harness([value]);
    assert.equal((await lib.run(input, io)).code, 'unknown');
    assert.equal(io.reads, 0);
  }
});
test('online account is skipped; other account is preserved', async () => {
  const lib = await load();
  for (const [value, code] of [[online, 'online'], [{...online, uid: 'other'}, 'other']]) {
    const io = harness([value]);
    assert.equal((await lib.run(input, io)).code, code);
    assert.equal(io.calls.length, 1);
  }
});
test('a local record contradicts offline status even in a partial or full list', async () => {
  const lib = await load();
  const row = address => ({user_account: 'fixture-user', online_ip: address});
  for (const list of [[row(input.ip)], [null, {}, row(input.ip)], [row('172.20.1.3'), row('172.20.1.4'), row(input.ip)]]) {
    const io = harness([offline, {list}]);
    assert.match((await lib.run(input, io)).detail, /SESSION_CONFLICT/);
    assert.deepEqual(io.calls.map(c => c.operation), ['status', 'list']);
  }
});
test('a full list allows just one ordinary login and never triggers priority retries', async () => {
  const lib = await load();
  for (const size of [3, 4]) {
    const list = Array.from({length: size}, (_, i) => ({user_account: 'fixture-user', online_ip: '172.20.1.' + (i + 3)}));
    const diagnostic = harness([offline, {list}, offline]);
    assert.equal((await lib.run(input, diagnostic, true)).code, 'ready');
    assert.deepEqual(diagnostic.calls.map(c => c.operation), ['status', 'list', 'status']);
    for (const accepted of [true, false]) {
      const io = harness([offline, {list}, offline, {result: accepted}, online]);
      assert.equal((await lib.run(input, io)).code, accepted ? 'success' : 'failed');
      const expected = ['status', 'list', 'status', 'login'];
      if (accepted) expected.push('status');
      assert.deepEqual(io.calls.map(c => c.operation), expected);
      assert.deepEqual(Object.keys(io.calls[3].query).sort(), ['callback','login_method','user_account','user_password','wlan_user_ip']);
    }
  }
});
test('changed IP or session before login stops authentication', async () => {
  const lib = await load();
  for (const changed of [online, {...offline, v46ip: '172.20.2.4'}]) {
    const io = harness([offline, {list: []}, changed]);
    assert.equal((await lib.run(input, io)).code, 'unknown');
    assert.equal(io.calls.some(c => c.operation === 'login'), false);
  }
});
test('ACK alone is insufficient; timeout does not retry or expose a credential URL', async () => {
  const lib = await load();
  for (const after of [offline, {...online, uid: 'other'}, new Error('url with synthetic secret')]) {
    const io = harness([offline, {list: []}, offline, {result: 1}, after]);
    const result = await lib.run(input, io);
    assert.equal(result.code, 'unverified');
    assert.equal(JSON.stringify(result).includes('secret'), false);
    assert.equal(io.calls.filter(c => c.operation === 'login').length, 1);
  }
  const io = harness([offline, {list: []}, offline, new Error('secret')]);
  assert.equal((await lib.run(input, io)).code, 'unverified');
  assert.equal(io.calls.length, 4);
});
test('password rejection stops without retries', async () => {
  const lib = await load();
  const io = harness([offline, {list: []}, offline, {result: 0}]);
  assert.equal((await lib.run(input, io)).code, 'failed');
  assert.equal(io.calls.length, 4);
});
test('only the local account and IP identify a conflicting record', async () => {
  const lib = await load();
  const list = [{user_account: 'fixture-user', online_ip: '172.20.2.3'}, {user_account: 'other', online_ip: input.ip}];
  assert.equal(lib.localRecordPresent({list}, 'fixture-user', input.ip), false);
  list.push({user_account: ',1,fixture-user', online_ip: input.ip});
  assert.equal(lib.localRecordPresent({list}, 'fixture-user', input.ip), true);
});
test('JSONP parsing never executes response code', async () => {
  const lib = await load();
  assert.equal(lib.parse('dr1002({"result":0});').result, 0);
  assert.throws(() => lib.parse('dr1002({"result":0}); steal()'));
  assert.throws(() => lib.parse('[]'));
});
test('transport fixes endpoint, encodes values and rejects redirects/status errors', async () => {
  const lib = await load();
  let request;
  class FakeRequest {
    constructor(url) { this.url = url; request = this; }
    async loadString() {
      this.response = {url: this.url, statusCode: 200};
      return '{"result":1}';
    }
  }
  await lib.transport(FakeRequest)('login', {user_password: 'synthetic&=?'});
  assert.equal(new URL(request.url).searchParams.get('user_password'), 'synthetic&=?');
  assert.equal(request.onRedirect({url: 'https://example.invalid'}), null);
  await assert.rejects(lib.transport(FakeRequest)('logout', {}));
  class RedirectRequest extends FakeRequest {
    async loadString() { this.response = {url: 'https://example.invalid', statusCode: 200}; return '{}'; }
  }
  await assert.rejects(lib.transport(RedirectRequest)('status', {}));
  class FailedRequest extends FakeRequest {
    async loadString() { this.response = {url: this.url, statusCode: 302}; return '{}'; }
  }
  await assert.rejects(lib.transport(FailedRequest)('status', {}));
});
test('Scriptable shortcut entry returns a safe result and completes', async () => {
  let output, completed = false;
  const context = vm.createContext({
    config: {runsInApp: false}, args: {shortcutParameter: null},
    Request: class {constructor() {throw new Error('network must not run');}},
    Keychain: {contains() {throw new Error('credentials must not be read');}},
    Script: {setShortcutOutput(value) {output = value;}, complete() {completed = true;}},
  });
  await vm.runInContext('(async () => {\n' + fs.readFileSync(__dirname + '/SZU-Dorm.js', 'utf8') + '\n})()', context);
  assert.equal(output.code, 'network');
  assert.equal(completed, true);
});
test('diagnostic reaches final gate without sending credentials or authentication', async () => {
  const lib = await load();
  const io = harness([offline, {list: []}, offline]);
  const result = await lib.run(input, io, true);
  assert.equal(result.code, 'ready');
  assert.deepEqual(io.calls.map(c => c.operation), ['status', 'list', 'status']);
  const evidence = JSON.stringify({result, calls: io.calls});
  assert.equal(evidence.includes('synthetic&value'), false);
  assert.equal(evidence.includes('fixture-user'), false);
  assert.equal(evidence.includes(input.ip), false);
});
test('diagnostic distinguishes missing portal IP, wrong Wi-Fi and unavailable list', async () => {
  const lib = await load();
  const cases = [
    [input, [{result: 0}], 'PORTAL_IP_MISSING'],
    [{...input, ssid: 'different'}, [], 'SSID_MISMATCH'],
    [input, [offline, {}, offline], 'DEVICE_LIST_UNAVAILABLE'],
  ];
  for (const [value, responses, reason] of cases) {
    const io = harness(responses);
    assert.ok((await lib.run(value, io, true)).detail.includes(reason));
    assert.equal(io.calls.some(c => c.operation === 'login'), false);
  }
});
test('definitive offline can recover when portal hides or cannot return device list', async () => {
  const lib = await load();
  for (const hidden of [{}, {list: [{}]}, {list: [{user_account: 'fixture-user'}]}, new Error('unavailable')]) {
    const io = harness([offline, hidden, offline, {result: 1}, online]);
    assert.equal((await lib.run(input, io)).code, 'success');
    assert.equal(io.calls.filter(c=>c.operation==='login').length, 1);
    const query = io.calls.find(c=>c.operation==='login').query;
    assert.deepEqual(Object.keys(query).sort(), ['callback','login_method','user_account','user_password','wlan_user_ip']);
  }
});
test('overlapping shortcut runs share one authentication claim', async () => {
  const firstScript = await load();
  const secondScript = await load();
  const files = memoryFiles();
  const first = harness([offline, {list: []}, offline, {result: 1}, online]);
  const second = harness([offline, {list: []}, offline, {result: 1}, online]);
  first.claimLogin = () => firstScript.claimLoginWindow(files, 120_000);
  second.claimLogin = () => secondScript.claimLoginWindow(files, 120_000);
  const results = await Promise.all([firstScript.run(input, first), secondScript.run(input, second)]);
  assert.deepEqual(results.map(value => value.code).sort(), ['cooldown', 'success']);
  assert.equal([...first.calls, ...second.calls].filter(call => call.operation === 'login').length, 1);
});
test('login claim spans a minute boundary and expires without disabling recovery', async () => {
  const lib = await load();
  const files = memoryFiles();
  assert.equal(lib.claimLoginWindow(files, 59_999), true);
  assert.equal(lib.claimLoginWindow(files, 60_000), false);
  assert.equal(lib.claimLoginWindow(files, 180_000), true);
});
test('an unavailable authentication gate sends no login request', async () => {
  const lib = await load();
  const io = harness([offline, {list: []}, offline]);
  io.claimLogin = () => { throw new Error('sensitive storage error'); };
  const value = await lib.run(input, io);
  assert.equal(value.code, 'unknown');
  assert.ok(value.detail.includes('AUTH_GATE_UNAVAILABLE'));
  assert.equal(JSON.stringify(value).includes('sensitive'), false);
  assert.equal(io.calls.some(call => call.operation === 'login'), false);
});
test('missing list never bypasses final source and session checks', async () => {
  const lib = await load();
  for (const changed of [{}, online, {...offline, ss5: '172.20.1.99', v46ip: ''}]) {
    const io = harness([offline, {}, changed]);
    assert.equal((await lib.run(input, io)).code, 'unknown');
    assert.equal(io.calls.some(c=>c.operation==='login'), false);
  }
});
test('diagnostic output does not expose arbitrary transport exception contents', async () => {
  const lib = await load();
  const io = harness([new Error('private response with account and password')]);
  const result = await lib.run(input, io, true);
  assert.ok(result.detail.includes('首次状态查询'));
  assert.equal(JSON.stringify(result).includes('private response'), false);
});
test('actual inline wrapper returns diagnostic text without completing extension early', async () => {
  const context = vm.createContext({
    config: {runsInApp: false}, args: {shortcutParameter: {diagnostic: '1', ssid: '', ip: ''}},
    Request: class {constructor() {throw new Error('network must not run');}},
    Keychain: {contains() {throw new Error('credentials must not be read');}},
    Script: {
      setShortcutOutput() {throw new Error('inline must return its value');},
      complete() {throw new Error('inline must not finish extension early');},
    },
  });
  const source = fs.readFileSync(__dirname + '/SZU-Dorm.js', 'utf8')
    .split('// Node imports only the pure protocol functions;')[0];
  const output = await vm.runInContext('(async () => {\n' + source + '\nreturn await SZUDorm.main(true);\n})()', context);
  assert.equal(typeof output, 'string');
  assert.ok(output.includes('SSID_MISSING'));
});
