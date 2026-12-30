import assert from 'node:assert/strict';
import { readFile, readlink } from 'node:fs/promises';

const root = process.argv[2];
const resources = root + '/www/luci-static/resources';
const dashboardDir = root + '/usr/share/nikkic/dashboard';
const dashboardIndex = await readFile(dashboardDir + '/index.html', 'utf8');
const dashboardScript = dashboardIndex.match(/src="\.\/(assets\/index-[^"]+\.js)"/)?.[1];
assert.ok(dashboardScript, 'Zashboard index must link to its application bundle');
assert.ok((await readFile(dashboardDir + '/' + dashboardScript)).length > 0);
assert.equal(await readlink(root + '/etc/nikkic/run/dashboard/current'), 'bundled');
console.log('PASS bundled Zashboard entry point, application bundle and runtime link');
const menu = JSON.parse(await readFile(root + '/usr/share/luci/menu.d/luci-app-nikkic.json'));
const acl = JSON.parse(await readFile(root + '/usr/share/rpcd/acl.d/luci-app-nikkic.json'));
assert.equal(menu['admin/services/nikkic'].title, 'Nikki Concord');
const configAction = menu['admin/services/nikkic/config'].action;
const configTemplate = configAction.type === 'template'
    ? await readFile(root + '/usr/share/ucode/luci/template/' + configAction.path + '.ut', 'utf8')
    : '';
const bootScripts = Array.from(configTemplate.matchAll(/<script>([\s\S]*?)<\/script>/g), (match) => match[1]);
function hiddenBeforeViewLoad(readMode) {
    const classes = new Set();
    const document = { body: { classList: { add: (name) => classes.add(name) } } };
    const storage = { getItem: (key) => key === 'nikkic_ui_mode' ? readMode() : null };
    let hiddenAtLoad = false;
    const L = {
        require() {
            hiddenAtLoad = classes.has('nk-hide-cbi-actions');
            return new Promise(() => {});
        },
    };
    for (const script of bootScripts)
        new Function('localStorage', 'document', 'L', script)(storage, document, L);
    return hiddenAtLoad &&
        /\.nk-hide-cbi-actions #tabmenu[^{}]*\{[^{}]*display\s*:\s*none\s*!important/.test(configTemplate);
}
assert.equal(hiddenBeforeViewLoad(() => 'modern'), true,
    'opening the Nikki Concord menu in modern mode must hide native tabs before LuCI loads the view');
assert.equal(hiddenBeforeViewLoad(() => null), false, 'classic mode must show native tabs');
assert.equal(hiddenBeforeViewLoad(() => { throw new Error('storage unavailable'); }), false);
assert.match(configTemplate, /instantiateView\(['"]nikkic\/app['"]\)/);
console.log('PASS Nikki Concord menu hides native tabs before the modern view loads');
assert.deepEqual(acl['luci-app-nikkic'].read.uci, ['nikkic']);
assert.ok(acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('config_warnings'));
assert.ok(acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('check_update'));
assert.ok(acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('upgrade_status'));
assert.ok(acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('overview'));
assert.ok(acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('profile_stats'));
assert.ok(acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('yaml_defaults'));
assert.ok(acl['luci-app-nikkic'].write.ubus['luci.nikkic'].includes('upgrade_app'));
for (const method of ['tailscale_status', 'cn_bypass_status', 'cn_bypass_schedule']) {
    for (const mode of ['read', 'write'])
        assert.ok(!acl['luci-app-nikkic'][mode].ubus['luci.nikkic'].includes(method));
}
await assert.rejects(readFile(resources + '/tools/nikkic-cn-bypass.js'), { code: 'ENOENT' });
for (const prefix of ['', 'classic/']) {
    const source = await readFile(resources + '/view/nikkic/' + prefix + 'app.js', 'utf8');
    for (const token of ['core_storage', 'Core: RAM', 'Core: Flash']) assert.ok(source.includes(token));
}
assert.ok(!acl['luci-app-nikkic'].write.ubus['luci.nikkic'].includes('tailscale_action'));
assert.ok(!acl['luci-app-nikkic'].read.ubus['luci.nikkic'].includes('tailscale_action'));
assert.ok(acl['luci-app-nikkic'].write.ubus['luci.nikkic'].includes('delete_profile'));
assert.equal(acl['luci-app-nikkic'].write.ubus.rc, undefined);
for (const section of ['app', 'profile', 'mixin', 'proxy', 'editor', 'log']) {
    for (const prefix of ['/view/nikkic/', '/view/nikkic/classic/']) {
        const source = await readFile(resources + prefix + section + '.js', 'utf8');
        assert.match(source, /require tools\.nikkic/);
        assert.doesNotMatch(source, /[\x27\x22]nikki[\x27\x22]/);
        // Validate JS syntax of every staged & minified LuCI view
        new Function(source);
    }
}
const cssText = await readFile(resources + '/nikkic/nikkic.css', 'utf8');
assert.ok(cssText.includes('.nk-root') && cssText.includes('.nk-enable-btn'));
for (const toolFile of ['nikkic.js', 'nikkic-ui.js', 'nikkic-qr.js']) {
    const toolSrc = await readFile(resources + '/tools/' + toolFile, 'utf8');
    assert.doesNotMatch(toolSrc, /[\x27\x22]nikki[\x27\x22]/);
    new Function(toolSrc);
}

const actions = [];
const upgradeStarts = [];
let opened;
let readStatus = () => ({ running: true, state: 'ready' });
let warningReport = {
    warnings: [{ path: 'geodata-mode', code: 'not_applied', message: 'This setting is ignored' }],
    total: 1,
};
let updateInfo = {
    ok: true,
    arch: 'aarch64_cortex-a53',
    current: '0.1.0-r24',
    latest: '0.1.0-r25',
    tag: 'v0.1.0-r25',
    has_update: true,
    asset: 'luci-app-nikki-concord-0.1.0-r25.apk',
    size: 4718592,
    html_url: 'https://github.com/user-7392/nikki-concord/releases/tag/v0.1.0-r25',
};
let upgradeState = { state: 'idle', current: '0.1.0-r24' };
let dashboardName = 'panel';
const rpc = {
    declare({ object, method }) {
        assert.ok(['luci.nikkic', 'file'].includes(object), object);
        return async (...args) => {
            if (method === 'status')
                return readStatus();
            if (method === 'config_warnings')
                return warningReport;
            if (method === 'check_update')
                return updateInfo;
            if (method === 'upgrade_status')
                return upgradeState;
            if (method === 'upgrade_app') {
                upgradeStarts.push(args[0]);
                upgradeState = {
                    state: 'running',
                    phase: 'starting',
                    message: 'Starting upgrade...',
                    current: '0.1.0-r24',
                    tag: args[0],
                    pid: 4321,
                };
                return upgradeState;
            }
            if (method === 'action') {
                actions.push(args[0]);
                return { ok: true };
            }
            if (method === 'api') {
                assert.deepEqual(args, ['POST', '/upgrade/ui']);
                return { status: 'success' };
            }
            if (method === 'profile')
                return { 'external-controller': '[::]:19090', 'external-ui-name': dashboardName, secret: 'fixture' };
            if (method === 'overview')
                return { status: readStatus(), warnings: warningReport, version: { app: '0.1.0-r24', core: '0.1.0' }, stats: { files: {}, active_smart: 'smart-lgbm' }, upgrade: upgradeState };
            if (method === 'profile_stats')
                return { files: { 'subscription:s1': { nodes: 12, rulesets: 3, smart: 'smart-lgbm' } }, active_smart: 'smart-lgbm' };
            if (method === 'yaml_defaults')
                return { mode: 'rule', mixed_port: '7890', tun_mtu: '9000' };
            if (method === 'delete_profile')
                return { ok: true };
        };
    },
};
const browser = {
    location: { hostname: 'router.lan' },
    open: (url) => { opened = new URL(url); },
};
const source = await readFile(resources + '/tools/nikkic.js', 'utf8');
const luci = { resolveDefault: (promise) => Promise.resolve(promise).catch(() => undefined) };
const app = new Function('baseclass', 'rpc', 'window', 'setTimeout', '_', 'L', source)(
    { extend: (x) => x }, rpc, browser, (callback) => callback(), (message) => message, luci
);
await app.action('start');
await app.reload();
await app.restart();
await app.action('stop');
assert.deepEqual(actions, ['start', 'reload', 'restart', 'stop']);
await app.clearAppLog();
await app.clearCoreLog();
assert.deepEqual(actions.slice(-2), ['clear-app-log', 'clear-core-log']);
assert.equal((await app.updateDashboard()).status, 'success');
assert.equal((await app.checkUpdate()).tag, 'v0.1.0-r25');
assert.equal((await app.upgradeStatus()).state, 'idle');
assert.equal((await app.overview('vsu')).stats.active_smart, 'smart-lgbm');
assert.equal((await app.profileStats()).active_smart, 'smart-lgbm');
assert.equal((await app.yamlDefaults('subscription:s1')).mixed_port, '7890');
assert.equal((await app.deleteProfile('demo.yaml')).ok, true);
await app.openDashboard();
assert.equal(opened.origin, 'http://router.lan:19090');
assert.equal(opened.pathname, '/ui/panel/');
assert.equal(opened.searchParams.get('secret'), 'fixture');
dashboardName = '面板 A';
await app.openDashboard();
assert.equal(opened.pathname, '/ui/%E9%9D%A2%E6%9D%BF%20A/');
assert.equal(opened.searchParams.get('secret'), 'fixture');
console.log('PASS independent LuCI menu, ACL, dashboard link and action wiring');

let collision = 'create';
const editorRequests = [];
const writeTool = new Function('baseclass', 'rpc', '_', source)(
    { extend: (x) => x }, {
        declare: () => async (op) => {
            editorRequests.push(op);
            return op === collision ? { ok: false, exists: true } : { ok: true, id: '123-1' };
        },
    }, (message) => message
);
await assert.rejects(writeTool.writefile('/profile.yaml', 'new', true), /already exists/);
assert.deepEqual(editorRequests.splice(0), ['create']);
collision = 'commit';
await assert.rejects(writeTool.writefile('/profile.yaml', 'new', true), /already exists/);
assert.deepEqual(editorRequests.splice(0), ['create', 'append', 'commit', 'abort']);
collision = '';
await writeTool.writefile('/profile.yaml', 'edit');
assert.deepEqual(editorRequests.splice(0), ['begin', 'append', 'commit']);
console.log('PASS LuCI upload uses create-only transactions and reports filename collisions');

const logSource = await readFile(resources + '/view/nikkic/log.js', 'utf8');
const logNodes = [];
function logElement(tag, attrs, children) {
    const node = {
        tag, attrs, children, value: '', listeners: {},
        classList: { toggle() {} },
        addEventListener(type, cb) { this.listeners[type] = cb; },
        appendChild() {}, replaceChildren() {},
    };
    logNodes.push(node);
    return node;
}
let logPoll;
let returnCoreLog;
let copiedLog;
const logView = new Function('view', 'uci', 'nikkic', 'ui', 'document', 'E', '_', logSource)(
    { extend: (x) => x }, { get() {} }, {
        overview: async () => ({}),
        getCoreLog: () => new Promise((resolve) => { returnCoreLog = resolve; }),
    }, {
        isClassicMode: () => false,
        createShell: () => ({
            content: logElement('div'), applyStatus() {}, applyWarnings() {}, setSaveVisible() {},
        }),
        createSegmented() {}, createOverwriteCard() {}, svgEl() {},
        attachPolling: (fn) => { logPoll = fn; },
        copyText: (text) => { copiedLog = text; },
    }, { createDocumentFragment: () => logElement('fragment') }, logElement, (message) => message
);
logView.render([null, {}, 'app-only line', 'core old line']);
const pendingLogPoll = logPoll();
const logButton = (label) => logNodes.find((node) => node.tag === 'button' && node.children === label);
logButton('App Log').attrs.click();
returnCoreLog('late core line');
await pendingLogPoll;
logButton('Copy').listeners.click();
assert.equal(copiedLog, 'app-only line');
logButton('Core Log').attrs.click();
logButton('Copy').listeners.click();
assert.equal(copiedLog, 'late core line');
console.log('PASS late log responses stay with their original tab');

const viewSource = await readFile(resources + '/view/nikkic/classic/app.js', 'utf8');
const statusElement = { style: {}, value: '' };
let initialStatus;
let pollStatus;
let statusColumns;
let reloadAction;
let checkUpdateAction;
let installedStorage = 'flash';
let storageField;
function field() {
    return { depends() {}, value() {} };
}
function section(type) {
    return {
        tab() {},
        taboption(tab, _type, name) {
            if (name !== 'core_storage') return field();
            assert.equal(type, 'procd');
            assert.equal(tab, 'general');
            storageField = { modes: [], value(mode) { this.modes.push(mode); } };
            return storageField;
        },
        option(_type, name) {
            const item = field();
            if (type === 'status')
                statusColumns.push(name);
            if (name === '_core_status')
                initialStatus = item;
            if (name === 'reload')
                reloadAction = item;
            if (name === 'check_update')
                checkUpdateAction = item;
            return item;
        },
    };
}
const view = new Function('view', 'form', 'uci', 'poll', 'nikkic', 'E', 'document', '_', 'L', viewSource)(
    { extend: (x) => x },
    { Map: class {
        section(_sectionType, type) {
            if (type === 'status')
                statusColumns = [];
            return section(type);
        }
        render() {}
    } },
    { load() {}, sections: () => [] },
    { add: (callback) => { pollStatus = callback; } },
    { status: () => app.status(), version: async () => ({ app: '0.1.0-r24', core_storage: installedStorage }), listProfiles: async () => [],
        configWarnings: () => app.configWarnings(), reload: () => app.reload(),
        checkUpdate: () => app.checkUpdate(), upgradeStatus: () => app.upgradeStatus(),
        statusDuringUpgrade: (...args) => app.statusDuringUpgrade?.(...args) ?? args[0],
        upgradeApp: (tag) => app.upgradeApp(tag) },
    (tag, attrs, children) => ({
        tag, style: {}, value: '', children, className: attrs?.class || '',
        click: attrs?.click, hidden: attrs?.hidden !== undefined,
        replaceChildren(...nodes) { this.children = nodes; },
    }),
    { getElementById: () => statusElement },
    (message) => message,
    luci
);
const [warningBox, updateBox] = await view.render(await view.load());
assert.deepEqual(storageField.modes, ['flash', 'ram']);
assert.equal(storageField.default, 'flash');
assert.equal(storageField.rmempty, false);
assert.equal(warningBox.hidden, false);
assert.equal(updateBox.hidden, true);
assert.equal(warningBox.children[0].children, 'Concord configuration warnings (1)');
assert.equal(warningBox.children[1].children[0].children, 'geodata-mode · not_applied · This setting is ignored');
warningReport = { warnings: [], total: 0 };
await reloadAction.onclick();
assert.equal(warningBox.hidden, true);
warningReport = { error: 'rule-providers.test.path: path is outside the home directory' };
await pollStatus();
assert.equal(warningBox.hidden, false);
assert.equal(warningBox.children[1].children, warningReport.error);
warningReport = {};
assert.deepEqual(statusColumns, [
    '_app_version', '_core_version', '_core_status',
    'reload', 'restart', 'update_dashboard', 'open_dashboard', 'check_update',
]);
await checkUpdateAction.onclick();
assert.equal(updateBox.hidden, false);
assert.equal(updateBox.children[0].children, 'Update available');
assert.match(updateBox.children[1].children, /0\.1\.0-r24 → 0\.1\.0-r25/);
const upgradeBtn = updateBox.children[2].children.find((node) => node?.children === 'Upgrade Now');
assert.ok(upgradeBtn?.click);
await upgradeBtn.click();
assert.deepEqual(upgradeStarts, ['v0.1.0-r25']);
assert.equal(updateBox.children[0].children, 'Starting upgrade...');
upgradeState = {
    state: 'running',
    phase: 'downloading',
    current: '0.1.0-r24',
    latest: '0.1.0-r25',
    asset: 'luci-app-nikki-concord-0.1.0-r25.apk',
};
await pollStatus();
assert.equal(updateBox.children[0].children, 'Downloading package and checksums...');
readStatus = () => { throw new Error('Temporary RPC failure'); };
await pollStatus();
assert.equal(statusElement.value, 'Checking service after update...');
assert.equal(updateBox.children[0].children, 'Downloading package and checksums...');
upgradeState = {
    state: 'done',
    phase: 'completed',
    current: '0.1.0-r25',
    latest: '0.1.0-r25',
};
readStatus = () => ({ running: true, state: 'rules-pending', pending: 2 });
const realNow = Date.now;
let now = realNow();
Date.now = () => now;
await pollStatus();
assert.equal(updateBox.children[0].children, 'Upgrade completed (0.1.0-r25)');
assert.equal(statusElement.value, 'Checking service after update...');
readStatus = () => ({ running: true, state: 'listener-unavailable' });
await pollStatus();
assert.equal(statusElement.value, 'A core listener failed to start. Check the core log.');
readStatus = () => ({ running: true, state: 'rules-pending', pending: 2 });
now += 30_000;
await pollStatus();
assert.equal(statusElement.value, 'Rule sets pending (2)');
readStatus = () => ({ running: true, state: 'ready' });
const dismissBtn = updateBox.children[1].children.find((node) => node?.children === 'Dismiss');
assert.ok(dismissBtn?.click);
dismissBtn.click();
assert.equal(updateBox.hidden, true);
upgradeState = { state: 'idle', current: '0.1.0-r25' };
console.log('PASS LuCI update check, upgrade trigger, live polling and dismissal');
assert.equal(initialStatus.cfgvalue().value, 'Running');
await pollStatus();
assert.equal(statusElement.value, 'Running');

readStatus = () => { throw new Error('Temporary RPC failure'); };
await pollStatus();
assert.equal(statusElement.value, 'Status unavailable');
installedStorage = 'ram';
view.render(await view.load());
assert.equal(storageField.default, 'ram');
assert.equal(initialStatus.cfgvalue().value, 'Status unavailable');

readStatus = () => ({ running: false });
await pollStatus();
assert.equal(statusElement.value, 'Not Running');

readStatus = () => ({});
await pollStatus();
assert.equal(statusElement.value, 'Status unavailable');

readStatus = () => ({ running: true, state: 'rules-pending', pending: 2 });
await pollStatus();
assert.equal(statusElement.value, 'Rule sets pending (2)');
assert.equal(statusElement.style.color, '');

readStatus = () => ({ running: true, state: 'runtime-unavailable' });
await pollStatus();
assert.equal(statusElement.value, 'Core API unavailable');

readStatus = () => ({ running: true, state: 'upgrade-restart-required' });
await pollStatus();
assert.equal(statusElement.value, 'Update installed. Restart the service to apply it.');
view.render(await view.load());
assert.equal(initialStatus.cfgvalue().value, statusElement.value);

readStatus = () => ({ running: true, state: 'ready' });
await pollStatus();
assert.equal(statusElement.value, 'Running');
Date.now = realNow;
console.log('PASS service state distinguishes running, stopped and unavailable, on page load and refresh');

// Verify QR decoder payload parser & pure-JS Version 1 QR matrix decoding (with RS error correction)
const qrSrc = await readFile(resources + '/tools/nikkic-qr.js', 'utf8');
const qr = new Function('baseclass', qrSrc)({ extend: (x) => x });
assert.deepEqual(
    qr.parseQrPayload('clash://install-config?url=https%3A%2F%2Fsub.example.com%2Fapi%3Ft%3D1&name=Main'),
    { url: 'https://sub.example.com/api?t=1', name: 'Main' }
);
assert.deepEqual(qr.parseQrPayload('https://sub.example.com/a.yaml'), { url: 'https://sub.example.com/a.yaml', name: '' });
assert.equal(qr.parseQrPayload('not-a-url'), null);

// Build a real Version 1-L (21x21) QR matrix encoding "https://a.co/x" and decode it (including 1 corrupted byte!)
function encodeQrV1L(text) {
    const size = 21;
    const data = [0x40 | (text.length >> 4)];
    let prev = text.length & 0x0f;
    for (let i = 0; i < text.length; i++) {
        const b = text.charCodeAt(i);
        data.push((prev << 4) | (b >> 4));
        prev = b & 0x0f;
    }
    data.push(prev << 4);
    const pads = [0xec, 0x11];
    let pi = 0;
    while (data.length < 19) data.push(pads[pi++ & 1]);
    // GF(256) RS(26,19) generator for 7 EC bytes
    const exp = new Uint8Array(512), log = new Uint8Array(256);
    for (let i = 0, x = 1; i < 255; i++) { exp[i] = x; log[x] = i; x <<= 1; if (x & 0x100) x ^= 0x11d; }
    for (let i = 255; i < 512; i++) exp[i] = exp[i - 255];
    const mul = (a, b) => (a && b) ? exp[log[a] + log[b]] : 0;
    let gen = [1];
    for (let i = 0; i < 7; i++) {
        const next = new Array(gen.length + 1).fill(0);
        for (let j = 0; j < gen.length; j++) { next[j] ^= gen[j]; next[j + 1] ^= mul(gen[j], exp[i]); }
        gen = next;
    }
    const rem = new Uint8Array(7);
    for (const b of data) {
        const factor = b ^ rem[0];
        for (let j = 0; j < 6; j++) rem[j] = rem[j + 1] ^ mul(gen[j + 1], factor);
        rem[6] = mul(gen[7], factor);
    }
    const cw = [...data, ...rem];
    const grid = new Uint8Array(size * size);
    const fn = new Uint8Array(size * size);
    const set = (r, c, v) => { grid[r * size + c] = v ? 1 : 0; fn[r * size + c] = 1; };
    const finder = (r0, c0) => {
        for (let r = -1; r <= 7; r++) for (let c = -1; c <= 7; c++) {
            const rr = r0 + r, cc = c0 + c;
            if (rr < 0 || rr >= size || cc < 0 || cc >= size) continue;
            const on = r >= 0 && r <= 6 && c >= 0 && c <= 6 &&
                (r === 0 || r === 6 || c === 0 || c === 6 || (r >= 2 && r <= 4 && c >= 2 && c <= 4));
            set(rr, cc, on ? 1 : 0);
        }
    };
    finder(0, 0); finder(0, 14); finder(14, 0);
    for (let i = 8; i < 13; i++) { set(6, i, (i & 1) === 0); set(i, 6, (i & 1) === 0); }
    set(13, 8, 1);
    // Format bits for EC=L(01), mask=0(000) -> 0x77c4
    const fmt = 0x77c4;
    const f1 = [[8,0],[8,1],[8,2],[8,3],[8,4],[8,5],[8,7],[8,8],[7,8],[5,8],[4,8],[3,8],[2,8],[1,8],[0,8]];
    for (let i = 0; i < 15; i++) {
        const bit = (fmt >> (14 - i)) & 1;
        set(f1[i][0], f1[i][1], bit);
        if (i < 7) set(20 - i, 8, bit); else set(8, 13 + (i - 7), bit);
    }
    let bi = 0, up = true;
    for (let col = 20; col > 0; col -= 2) {
        if (col === 6) col--;
        for (let s = 0; s < 21; s++) {
            const r = up ? 20 - s : s;
            for (let dx = 0; dx < 2; dx++) {
                const c = col - dx;
                if (fn[r * size + c]) continue;
                const bit = (cw[bi >> 3] >> (7 - (bi & 7))) & 1;
                grid[r * size + c] = bit ^ (((r + c) & 1) === 0 ? 1 : 0);
                bi++;
            }
        }
        up = !up;
    }
    return grid;
}
const qrGrid = encodeQrV1L('https://a.co/x');
assert.equal(qr.decodeMatrix(qrGrid, 21), 'https://a.co/x');
// Flip 2 modules (single-byte error) to verify Reed-Solomon correction works
qrGrid[18 * 21 + 20] ^= 1;
qrGrid[17 * 21 + 20] ^= 1;
assert.equal(qr.decodeMatrix(qrGrid, 21), 'https://a.co/x');
console.log('PASS offline QR decoder (matrix + Reed-Solomon + clash:// payload)');

// Verify both modern and classic views hide Concord-ignored options and support UI mode switch
const modernMixinSrc = await readFile(resources + '/view/nikkic/mixin.js', 'utf8');
const classicMixinSrc = await readFile(resources + '/view/nikkic/classic/mixin.js', 'utf8');
for (const ignored of ['api_tls_ech_key', 'tun_gso_max_size', 'geoip_format', 'geodata_loader', 'geoip_dat_url']) {
    assert.doesNotMatch(modernMixinSrc, new RegExp(ignored));
    assert.doesNotMatch(classicMixinSrc, new RegExp(ignored));
}
assert.doesNotMatch(classicMixinSrc, /tun_stack/);
const modernAppSrc = await readFile(resources + '/view/nikkic/app.js', 'utf8');
assert.match(modernAppSrc, /Switch to Classic UI/);
assert.doesNotMatch(modernAppSrc, /tailscale\.render/);
assert.doesNotMatch(viewSource, /tailscale\.render/);
let modernShellOptions, modernDirty;
const storageChanges = [];
let modernPoll;
let modernStatus;
let modernFeed;
let modernSubscriptions = [];
let modernProfileStats;
let finishModernReload;
const modernElements = [];
const modernOverviewFlags = [];
const modernApp = new Function('view', 'uci', 'nikkic', 'ui', 'E', '_', modernAppSrc)(
    { extend: (x) => x }, { get() {}, set: (...args) => storageChanges.push(args), sections: () => modernSubscriptions }, {
        ...app,
        reload: () => new Promise((resolve) => { finishModernReload = resolve; }),
        overview: async (flags) => {
            modernOverviewFlags.push(flags);
            const result = await app.overview(flags);
            if (modernProfileStats) result.stats = flags.includes('s') ? modernProfileStats : undefined;
            return result;
        },
    }, {
        isClassicMode: () => false,
        commitUci: async () => {},
        saveWithSmartReload: (_shell, save) => save(),
        createShell: (options) => (modernShellOptions = options, {
            isRunning: () => !!modernStatus?.running,
            setDirtyCount: (n) => { modernDirty = n; },
            content: { appendChild() {} },
            applyStatus: (status) => { modernStatus = status; },
            endBusy: (status) => { modernStatus = status; },
            setFeed: (_kind, _wide, nodes) => { modernFeed = nodes; },
            applyWarnings() {}, setBusy() {},
        }),
        createEnableBtn: () => ({ node: {}, setEnabled() {} }),
        parseSizeToGB: () => 0,
        svgEl() {},
        attachPolling: (callback) => { modernPoll = callback; },
    },
    (tag, attrs, children) => {
        const element = { tag, attrs, children, textContent: typeof children === 'string' ? children : '',
            dataset: { profile: attrs?.['data-profile'] }, classList: { toggle() {} }, appendChild() {}, addEventListener() {} };
        modernElements.push(element);
        return element;
    },
    (s) => s
);
upgradeState = { state: 'running', phase: 'installing' };
modernApp.render([null, { status: { running: null }, upgrade: upgradeState }, []]);
assert.equal(modernStatus.state, 'upgrade-checking');
upgradeState = { state: 'done', phase: 'completed', current: '0.1.0-r25' };
readStatus = () => ({ running: true, state: 'rules-pending', pending: 2 });
await modernPoll();
await new Promise(setImmediate);
assert.equal(modernStatus.state, 'upgrade-checking');
assert.equal(modernFeed[0].children, 'Upgrade completed (0.1.0-r25)');
readStatus = () => ({ running: true, state: 'ready' });
await modernPoll();
assert.equal(modernStatus.state, 'ready');
upgradeState = { state: 'running', phase: 'installing' };
modernApp.render([null, { status: readStatus(), upgrade: upgradeState }, []]);
upgradeState = { state: 'error', message: 'Fixture package installation failure' };
await modernPoll();
assert.equal(modernFeed[0].children, 'Upgrade failed: Fixture package installation failure');
upgradeState = { state: 'idle' };
console.log('PASS modern upgrade separates transient service health from package completion');
modernSubscriptions = [{ '.name': 's1', name: 'Test subscription' }];
modernProfileStats = { files: { 'subscription:s1': { nodes: 15, rulesets: 7 } } };
modernElements.length = 0;
modernOverviewFlags.length = 0;
modernApp.render([null, { status: readStatus(), stats: modernProfileStats }, []]);
const profileStatsRow = modernElements.find((element) => element.attrs?.class === 'nk-profile-stats');
const [nodeCounter, ruleSetCounter] = [0, 2].map((index) => profileStatsRow.children[index].children[0]);
const reloadService = modernElements.find((element) =>
    element.tag === 'button' && element.children?.[1]?.children === 'Reload Service');
assert.equal(nodeCounter.textContent, '15');
const reloading = reloadService.attrs.click();
assert.deepEqual(modernOverviewFlags, [], 'profile statistics must be read after the reload finishes');
modernProfileStats = { files: { 'subscription:s1': { nodes: 16, rulesets: 8 } } };
finishModernReload();
await reloading;
assert.deepEqual(modernOverviewFlags, ['s']);
assert.equal(nodeCounter.textContent, '16');
assert.equal(ruleSetCounter.textContent, '8');
const storageSelect = modernElements.find((element) => element.attrs?.class === 'nk-core-storage');
const versionGroup = modernElements.find((element) => element.attrs?.class === 'nk-ver-group');
assert.equal(versionGroup.children[2], storageSelect);
assert.equal(storageSelect.value, 'ram');
storageSelect.value = 'flash';
storageSelect.attrs.change();
assert.equal(modernDirty, 1);
assert.equal(storageChanges.length, 0, 'selection alone must not migrate the core');
modernShellOptions.onReset();
assert.equal(storageSelect.value, 'ram');
assert.equal(modernDirty, 0);
storageSelect.value = 'flash';
storageSelect.attrs.change();
await modernShellOptions.onSave();
assert.deepEqual(storageChanges, [['nikkic', 'procd', 'core_storage', 'flash']]);
assert.equal(modernDirty, 0);
console.log('PASS storage selector beside version follows Save and Reset');
console.log('PASS reloading service refreshes the existing profile card in place');
const profileViewSource = await readFile(resources + '/view/nikkic/profile.js', 'utf8');
assert.match(profileViewSource, /uci\.add\('nikkic',\s*'subscription',\s*ui\.subscriptionSectionName\(\)\)/);
const profileElements = [];
function profileElement(tag, attrs = {}, children) {
    const node = {
        tag, attrs, children, style: {}, addEventListener() {},
        appendChild(child) { (this.children ??= []).push(child); },
        replaceChildren(...items) { this.children = items; },
    };
    profileElements.push(node);
    return node;
}
const profileView = new Function('view', 'uci', 'fs', 'luciUi', 'nikkic', 'ui', 'E', '_', profileViewSource)(
    { extend: (x) => x }, { sections: () => [{ '.name': 'fixture' }] }, {}, {},
    { updateSubscription: async () => ({ success: false }) }, {
        isClassicMode: () => false,
        createShell: () => ({
            root: profileElement('div'), content: profileElement('div'), applyStatus() {}, applyWarnings() {},
        }),
        attachStatusPoll() {}, parseSizeToGB: () => 0, formatExpireDate() {},
        svgEl() {}, createCombo() {}, createSegmented() {},
    }, profileElement, (text) => text
);
profileView.render([]);
const initialStat = profileElements.find((element) => element.attrs.class === 'nk-profile-stats');
assert.deepEqual([0, 2].map((index) => initialStat.children[index].children[0].children), ['—', '—']);
profileElements.find((element) => element.attrs.title === 'Update').attrs.click();
await new Promise(setImmediate);
assert.equal(profileElements.findLast((element) => element.attrs.class === 'nk-cfg-sub is-err')?.children, 'Update failed');
assert.doesNotMatch(profileElements.findLast((element) => element.attrs.title === 'Update').attrs.class, /is-spinning/);
console.log('PASS subscription download failures stop the spinner without replacing unknown counts with zero');
for (const legacy of [resources + '/tools/nikkic-tailscale.js', root + '/etc/nikkic/scripts/tailscale.sh'])
    await assert.rejects(readFile(legacy), { code: 'ENOENT' });
assert.doesNotMatch(await readFile(resources + '/tools/nikkic-ui.js', 'utf8'), /tailscale/i);

const modernProxy = await readFile(resources + '/view/nikkic/proxy.js', 'utf8');
const classicProxy = await readFile(resources + '/view/nikkic/classic/proxy.js', 'utf8');
for (const source of [modernProxy, classicProxy]) assert.doesNotMatch(source, /tailscale/i);
assert.match(classicProxy, /s\.tab\('misc'/);

const proxyButtons = [];
function proxyElement(tag, attrs = {}, children = []) {
    const node = {
        children, classList: { toggle() {} },
        appendChild(n) { this.children.push(n); },
        replaceChildren(...nodes) { this.children = nodes; },
    };
    if (tag === 'button') proxyButtons.push([children, attrs.click]);
    return node;
}
const proxyContent = proxyElement('div');
const proxyView = new Function('view', 'ui', 'uci', 'E', '_', modernProxy)(
    { extend: (x) => x },
    {
        isClassicMode: () => false,
        createShell: () => ({
            content: proxyContent, applyStatus() {}, applyWarnings() {},
        }),
        renderFieldGrid: () => proxyElement('div'),
        attachStatusPoll() {},
    },
    { get() {}, sections: () => [] },
    proxyElement,
    (s) => s
);
proxyView.render([]);
assert.equal(proxyButtons.at(-1)[0], 'Misc');
proxyButtons.at(-1)[1]();
console.log('PASS both Proxy Config views omit the Tailscale panel and keep Misc');
assert.doesNotMatch(modernProxy, /cnBypass\.render/);
assert.doesNotMatch(classicProxy, /_cn_bypass_sources|cnBypass\.render/);
console.log('PASS both LuCI bypass tabs keep CN IP list updates silent in the background');


assert.doesNotMatch(modernAppSrc, /env_go_max_procs|test_profile/);
for (const ignored of [
    'test_profile', 'environment_variable', 'env_go_max_procs', 'env_go_mem_limit',
    'env_safe_paths', 'env_disable_loopback_detector', 'env_disable_quic_go_gso',
    'env_disable_quic_go_ecn', 'env_skip_system_ipv6_check',
]) {
    assert.doesNotMatch(viewSource, new RegExp(ignored));
}

// Verify UI mode defaults to classic and subtle Modern UI switcher injects into .cbi-map-descr
const uiSrc = await readFile(resources + '/tools/nikkic-ui.js', 'utf8');
const storageMap = new Map();
const mockStorage = {
    getItem: (k) => (storageMap.has(k) ? storageMap.get(k) : null),
    setItem: (k, v) => storageMap.set(k, String(v)),
    removeItem: (k) => storageMap.delete(k),
};
let reloaded = 0;
const mockWin = { location: { reload: () => { reloaded++; } } };
const uciLog = [];
const mockUci = {
    get: () => null,
    save: async () => { uciLog.push('save'); },
    callApply: async (timeout, rollback) => { uciLog.push(['callApply', timeout, rollback]); return 0; },
};
let changesInitCount = 0;
const mockLuciUi = { changes: { init: async () => { changesInitCount++; } } };
const uiMod = new Function('baseclass', 'poll', 'uci', 'luciUi', 'nikkic', 'localStorage', 'window', 'document', 'L', 'E', '_', uiSrc)(
    { extend: (x) => x }, { add() {} }, mockUci, mockLuciUi, {}, mockStorage, mockWin,
    { body: { classList: { remove() {}, add() {} } } },
    {},
    (tag, attrs, children) => ({ tag, attrs: attrs || {}, style: {}, children }),
    (s) => s
);
const previousTz = process.env.TZ;
try {
    process.env.TZ = 'Asia/Shanghai';
    assert.equal(uiMod.formatShortStamp('2026-12-02T16:12:50Z'), '12-03 00:12');
    assert.equal(uiMod.formatShortStamp('2026-12-02T16:12:50Z', true), '2026-12-03 00:12:50');
    assert.equal(uiMod.formatShortStamp('2026-12-02 16:12:50', true), '2026-12-02 16:12:50');
    process.env.TZ = 'UTC';
    assert.equal(uiMod.formatShortStamp('2026-12-02T16:12:50Z'), '12-02 16:12');
} finally {
    if (previousTz == null) delete process.env.TZ;
    else process.env.TZ = previousTz;
}
const classicProfile = await readFile(resources + '/view/nikkic/classic/profile.js', 'utf8');
const firstSubscriptionId = uiMod.subscriptionSectionName();
assert.match(firstSubscriptionId, /^sub_[a-f0-9]{24}$/);
assert.notEqual(uiMod.subscriptionSectionName(), firstSubscriptionId);
assert.match(classicProfile, /addSubscription\.call\(this,\s*ev,\s*nikkicUi\.subscriptionSectionName\(\)\)/);
assert.match(classicProfile, /form\.DummyValue,\s*'update'/);
assert.match(classicProfile, /nikkicUi\.formatShortStamp\(uci\.get\('nikkic',\s*section_id,\s*'update'\),\s*true\)/);
console.log('PASS subscription update timestamps display in browser local time in both views');
await uiMod.commitUci();
assert.deepEqual(uciLog, ['save', ['callApply', 10, false]], 'commitUci should save and apply with rollback=false');
assert.equal(changesInitCount, 1, 'commitUci should immediately refresh LuCI top-bar unsaved changes indicator');
assert.equal(uiMod.isClassicMode(), true, 'default UI mode should be classic');
storageMap.set('nikkic_ui_mode', 'classic');
assert.equal(uiMod.isClassicMode(), true, 'legacy classic value stays classic');
uiMod.setClassicMode(false);
assert.equal(uiMod.isClassicMode(), false, 'switching to modern activates modern mode');
assert.equal(reloaded, 1);

// Verify modern mode eagerly injects boot-hide style and preloads nikkic.css at module load time
const appendedHead = [];
const bodyClasses = new Set();
new Function('baseclass', 'poll', 'uci', 'luciUi', 'nikkic', 'localStorage', 'window', 'document', 'L', 'E', '_', uiSrc)(
    { extend: (x) => x }, { add() {} }, mockUci, mockLuciUi, {}, mockStorage, mockWin,
    {
        head: { appendChild: (el) => appendedHead.push(el) },
        body: { classList: { add: (c) => bodyClasses.add(c), remove: (c) => bodyClasses.delete(c) } },
        getElementById: (id) => appendedHead.find((el) => el.id === id) || null,
        createElement: (tag) => ({ tag }),
    },
    { resource: (p) => '/luci-static/resources/' + p },
    (tag, attrs, children) => ({ tag, attrs: attrs || {}, style: {}, children }),
    (s) => s
);
assert.ok(bodyClasses.has('nk-hide-cbi-actions'), 'modern mode must hide classic chrome on module load');
assert.ok(appendedHead.some((el) => el.id === 'nk-boot-hide'), 'modern mode must inject #nk-boot-hide early');
assert.ok(appendedHead.some((el) => el.id === 'nk-modern-css'), 'modern mode must preload nikkic.css early');

const navListeners = {};
const navModules = [];
const navMod = new Function('baseclass', 'poll', 'uci', 'luciUi', 'nikkic', 'localStorage', 'window', 'document', 'L', 'E', '_', uiSrc)(
    { extend: (x) => x }, {}, {}, {}, {}, mockStorage, { addEventListener() {} },
    {
        body: { classList: { contains: () => false } },
        addEventListener: (type, listener) => { navListeners[type] = listener; },
    },
    { require: (view) => { navModules.push(view); return Promise.resolve({ render() {} }); } },
    () => ({ style: {}, addEventListener() {}, appendChild() {}, querySelectorAll: () => [] }),
    (s) => s
);
function clickLuCILink(href) {
    const link = { getAttribute: () => href };
    const event = {
        target: { closest: () => link },
        button: 0,
        defaultPrevented: false,
        preventDefault() { this.defaultPrevented = true; },
    };
    navListeners.click(event);
    return event.defaultPrevented;
}
const serviceHref = '/cgi-bin/luci/admin/services/nikkic';
navMod.createShell({ activeTab: 'config' }).root.parentNode = {};
assert.equal(clickLuCILink(serviceHref), false, 'Services menu must let the browser reload the current page');
assert.equal(clickLuCILink(serviceHref + '/config'), false, 'resolved Services link must reload the current page too');
navMod.createShell({ activeTab: 'profile' }).root.parentNode = {};
assert.equal(clickLuCILink(serviceHref), false, 'Services menu must navigate to the default page from another tab');
assert.equal(clickLuCILink(serviceHref + '/mixin'), true, 'different explicit subpages still switch in place');
assert.deepEqual(navModules, ['view.nikkic.mixin']);
console.log('PASS Services menu navigation and modern subpage switching');

uiMod.setClassicMode(true);
assert.equal(uiMod.isClassicMode(), true, 'switching back to classic restores classic mode');
assert.equal(reloaded, 2);

let replacedDescrChildren = null;
const mockDescr = {
    childNodes: ['desc text'],
    style: {},
    replaceChildren(...args) { replacedDescrChildren = args; },
};
const mockMapNode = { querySelector: (sel) => (sel === '.cbi-map-descr' ? mockDescr : null) };
const renderedClassic = await uiMod.delegateClassic('app').render({
    mod: { render: () => [warningBox, updateBox, mockMapNode] },
    data: null,
});
assert.equal(renderedClassic.length, 3, 'classic app view should not prepend alert banner');
assert.ok(Array.isArray(replacedDescrChildren) && replacedDescrChildren.length === 2);
assert.equal(replacedDescrChildren[1].children, 'Modern UI');
assert.equal(mockDescr.style.justifyContent, 'space-between');

// Verify classic mode preserves native LuCI footer buttons (Save & Apply / Save / Reset) across all 6 views
for (const section of ['app', 'profile', 'mixin', 'proxy', 'editor', 'log']) {
    const src = await readFile(resources + '/view/nikkic/' + section + '.js', 'utf8');
    const makeView = (isClassic) => new Function('view', 'uci', 'fs', 'network', 'nikkic', 'ui', '_', 'L', 'E', src)(
        { extend: (x) => x }, {}, {}, {}, {}, { isClassicMode: () => isClassic }, (s) => s, {}, () => ({})
    );
    const modView = makeView(false);
    assert.equal(modView.handleSave, null, section + ' modern mode should hide native handleSave');
    assert.equal(modView.handleSaveApply, null, section + ' modern mode should hide native handleSaveApply');
    assert.equal(modView.handleReset, null, section + ' modern mode should hide native handleReset');

    const clsView = makeView(true);
    assert.equal(clsView.handleSave, undefined, section + ' classic mode must inherit native handleSave');
    if (section === 'editor') {
        assert.equal(typeof clsView.handleSaveApply, 'function', 'editor classic mode must keep custom handleSaveApply');
        assert.equal(clsView.handleReset, null, 'editor classic mode keeps handleReset null');
    } else {
        assert.equal(clsView.handleSaveApply, undefined, section + ' classic mode must inherit native handleSaveApply');
        assert.equal(clsView.handleReset, undefined, section + ' classic mode must inherit native handleReset');
    }
}
const editorSource = await readFile(resources + '/view/nikkic/editor.js', 'utf8');
const reads = new Map();
const readErrors = new Map();
function recordEditorRead(reads, errors, path) {
    return new Promise((resolve, reject) => {
        reads.set(path, resolve);
        errors.set(path, reject);
    });
}
function defaultOnReadError(promise, fallback) {
    return promise.then((value) => value, () => fallback);
}
const flushEditorRead = () => new Promise(setImmediate);
const writes = [];
let completeWrite;
let editorActions;
let editorDirty = 0;
let editorText;
let failReload = false;
let reloads = 0;
const editorTabs = [];
const editor = new Function('view', 'uci', 'fs', 'nikkic', 'ui', '_', 'L', 'E', editorSource)(
    { extend: (view) => view }, { sections: () => [] },
    { read_direct: (path) => recordEditorRead(reads, readErrors, path) },
    {
        mixinFilePath: '/mixin',
        runProfilePath: '/startup',
        profilesDir: '',
        writefile: (path, text) => new Promise((resolve) => {
            writes.push([path, text]);
            completeWrite = resolve;
        }),
    },
    {
        isClassicMode: () => false,
        createShell: (options) => {
            editorActions = options;
            return {
                content: { appendChild() {} }, applyStatus() {}, applyWarnings() {},
                setDirtyCount: (count) => { editorDirty = count; },
            };
        },
        attachStatusPoll() {},
        saveWithSmartReload: async (_, save) => {
            await save();
            reloads++;
            if (failReload) throw new Error('Reload failed');
        },
    },
    (text) => text, { resolveDefault: defaultOnReadError },
    (tag, attrs) => {
        const events = {};
        const element = {
            appendChild() {},
            addEventListener: (name, handler) => { events[name] = handler; },
            querySelectorAll: () => [],
            events,
        };
        if (tag === 'textarea') editorText = element;
        if (tag === 'button') editorTabs.push(attrs.click);
        return element;
    },
);
editor.render([null, null, [{ name: 'running' }]]);
editorTabs[1]();
assert.equal(editorActions.onSave(), undefined, 'Save is inactive during a file read');
reads.get('/running')('running config');
await flushEditorRead();
reads.get('/mixin')('older read');
await flushEditorRead();
assert.equal(editorText.value, 'running config', 'older loads cannot replace the active file');
editorText.value = 'saved running config';
const saving = editorActions.onSave();
editorTabs[0]();
reads.get('/mixin')('mixin config');
await flushEditorRead();
editorText.value = 'new mixin edits';
editorText.events.input();
completeWrite();
await saving;
assert.deepEqual(writes, [['/running', 'saved running config']]);
assert.equal(editorText.value, 'new mixin edits');
assert.equal(editorDirty, 1, 'a save finishing on another tab cannot clear its pending edits');
const savingMixin = editorActions.onSave();
assert.equal(editorActions.onSave(), undefined, 'a second save waits for the first');
editorTabs[1]();
reads.delete('/mixin');
editorTabs[0]();
assert.equal(reads.has('/mixin'), false, 'revisiting the file waits for its pending write');
completeWrite();
await savingMixin;
reads.get('/mixin')('new mixin edits');
await flushEditorRead();
assert.equal(editorText.value, 'new mixin edits');
assert.equal(editorDirty, 0);
console.log('PASS editor keeps reads and saves bound to the selected file');
editorText.value = 'test retry content';
editorText.events.input();
failReload = true;
const firstReload = editorActions.onSave();
completeWrite();
await assert.rejects(firstReload, /Reload failed/);
assert.equal(editorDirty, 1, 'a failed reload remains available to retry');
const writesAfterFailure = writes.length;
const reloadsAfterFailure = reloads;
failReload = false;
await editorActions.onSave();
assert.equal(writes.length, writesAfterFailure, 'retry does not rewrite a saved file');
assert.equal(reloads, reloadsAfterFailure + 1);
assert.equal(editorDirty, 0);
editorTabs[2]();
reads.get('/startup')('generated configuration');
await flushEditorRead();
assert.equal(editorText.readOnly, true);
assert.equal(editorText.value, 'generated configuration');
editorText.value = 'generated configuration cannot be written';
editorText.events.input();
assert.equal(editorActions.onSave(), undefined);
assert.equal(writes.length, writesAfterFailure);
assert.deepEqual(acl['luci-app-nikkic'].read.file['/etc/nikkic/run/config.yaml'], ['read']);
assert.equal(acl['luci-app-nikkic'].write.file['/etc/nikkic/run/config.yaml'], undefined);
console.log('PASS editor retries a failed apply and keeps the generated profile read only');
editorTabs[1]();
readErrors.get('/running')(new Error('Read RPC timed out'));
await flushEditorRead();
assert.equal(editorText.disabled, true, 'an unread file stays disabled after a read error');
assert.match(editorText.value, /Could not read the selected file/);
editorText.value = 'mode: global';
assert.equal(editorActions.onSave(), undefined);
assert.equal(writes.length, writesAfterFailure);
editorTabs[1]();
reads.get('/running')('');
await flushEditorRead();
assert.equal(editorText.disabled, false, 'a successfully read empty file can be edited');
assert.equal(editorText.value, '');
console.log('PASS editor blocks writes after a read error and can retry');


const classicOptions = new Map();
const classicEditorReads = new Map();
const classicReadErrors = new Map();
const classicWrites = [];
const classicEditorTextarea = { matches: () => true };
let classicPath = '/mixin';
let classicText;
const classicEditorSource = await readFile(resources + '/view/nikkic/classic/editor.js', 'utf8');
const classicEditor = new Function('form', 'view', 'uci', 'fs', 'nikkic', '_', 'L', classicEditorSource)(
    {
        Map: class {
            section() {
                return { option: (_type, name) => {
                    const option = {
                        value() {}, formvalue: () => classicPath, cbid: () => 'textarea',
                        getUIElement: () => ({ setValue: (text) => { classicText = text; } })
                    };
                    classicOptions.set(name, option);
                    return option;
                } };
            }
            lookupOption(name) { return [classicOptions.get(name)]; }
            findElement() { return classicEditorTextarea; }
            async render() { return {}; }
        }
    },
    { extend: (view) => view }, { sections: () => [] },
    { read_direct: (path) => recordEditorRead(classicEditorReads, classicReadErrors, path) },
    { mixinFilePath: '/mixin', runProfilePath: '/startup', profilesDir: '',
        writefile: (...args) => classicWrites.push(args) },
    (s) => s, { resolveDefault: defaultOnReadError },
);
const renderingClassic = classicEditor.render([null, [{ name: 'profile-a.yaml' }], [], []]);
await Promise.resolve();
classicEditorReads.get('/mixin')('mixin');
await renderingClassic;
assert.equal(classicText, 'mixin');
const classicPicker = classicOptions.get('_file');
const classicField = classicOptions.get('_file_content');
classicPath = '/profile-a.yaml';
const readingClassic = classicPicker.onchange(null, 'editor', classicPath);
assert.throws(() => classicField.write('editor', 'old mixin text'), /selected file to load/);
classicEditorReads.get(classicPath)('profile a');
await readingClassic;
classicField.write('editor', 'edited profile a');
assert.deepEqual(classicWrites, [['/profile-a.yaml', 'edited profile a']]);
classicPath = '/startup';
const readingStartup = classicPicker.onchange(null, 'editor', classicPath);
classicEditorReads.get(classicPath)('generated profile');
await readingStartup;
assert.equal(classicEditorTextarea.readOnly, true);
classicField.write('editor', 'ignored');
classicField.remove('editor');
assert.equal(classicWrites.length, 1);
console.log('PASS classic editor guards file switches and keeps the generated profile read only');
classicPath = '/profile-a.yaml';
const failedClassicRead = classicPicker.onchange(null, 'editor', classicPath);
classicReadErrors.get(classicPath)(new Error('Read RPC timed out'));
await failedClassicRead;
assert.equal(classicEditorTextarea.readOnly, true, 'an unread file stays read-only');
assert.match(classicText, /Could not read the selected file/);
assert.throws(() => classicField.write('editor', 'mode: global'), /selected file to load/);
assert.equal(classicWrites.length, 1);
const oldClassicRead = classicPicker.onchange(null, 'editor', classicPath);
const failOldClassicRead = classicReadErrors.get(classicPath);
const retryClassicRead = classicPicker.onchange(null, 'editor', classicPath);
classicEditorReads.get(classicPath)('');
await retryClassicRead;
failOldClassicRead(new Error('Older read timed out'));
await oldClassicRead;
assert.equal(classicEditorTextarea.readOnly, false, 'a stale error cannot disable the retried file');
assert.equal(classicText, '');
classicField.write('editor', 'mode: global');
assert.deepEqual(classicWrites.at(-1), ['/profile-a.yaml', 'mode: global']);
console.log('PASS classic editor blocks writes after a read error and can retry');


// Verify classic mixin view populates Unmodified placeholders from active YAML and Concord defaults
const classicMixinOpts = new Map();
const classicMixinWidgets = new Map();
let resolveClassicYaml;
const classicYaml = new Promise((resolve) => { resolveClassicYaml = resolve; });
const makeOpt = (name) => {
    const input = { placeholder: '' };
    classicMixinWidgets.set(name, input);
    const o = {
        option: name,
        keylist: [],
        vallist: [],
        subsection: { option: () => ({ depends() {}, value() {} }) },
        depends() {},
        value(k, v) { this.keylist.push(k); this.vallist.push(v ?? k); },
        renderWidget() {
            input.placeholder = this.placeholder;
            return { querySelector: (selector) => selector === 'input[placeholder]' ? input : null };
        },
    };
    classicMixinOpts.set(name, o);
    return o;
};
const classicMixinView = new Function('form', 'view', 'uci', 'fs', 'network', 'poll', 'widgets', 'nikkic', '_', classicMixinSrc)(
    {
        Map: class {
            section() {
                const sec = {
                    children: [],
                    tab() {},
                    taboption(_t, _type, name) {
                        const o = makeOpt(name);
                        sec.children.push(o);
                        return o;
                    },
                };
                return sec;
            }
            render() {
                for (const opt of classicMixinOpts.values()) opt.renderWidget();
                return 'rendered';
            }
        },
        NamedSection: 'NamedSection',
        ListValue: 'ListValue',
        Value: 'Value',
        Flag: 'Flag',
        DynamicList: 'DynamicList',
        SectionValue: 'SectionValue',
        TableSection: 'TableSection',
        GridSection: 'GridSection',
        FileUpload: 'FileUpload',
    },
    { extend: (x) => x },
    { load: async () => {}, get: (_c, _s, k) => (k === 'profile' ? 'subscription:s1' : '') },
    {},
    { getNetworks: async () => [] },
    {},
    {},
    {
        ruleProvidersDir: '/etc/nikkic/run/core/providers/rule',
        yamlDefaults: (prof) => {
            assert.equal(prof, 'subscription:s1');
            return classicYaml;
        },
    },
    (s) => s
);
const beforeYaml = new Promise((resolve) => setImmediate(resolve, 'YAML was required'));
const classicMixinData = await Promise.race([classicMixinView.load(), beforeYaml]);
assert.notEqual(classicMixinData, 'YAML was required', 'classic mixin load must finish before YAML metadata');
assert.equal(await classicMixinView.render(classicMixinData), 'rendered');
const classicMixedPort = classicMixinWidgets.get('mixed_port');
classicMixedPort.value = '12345';
resolveClassicYaml({
    mode: 'global', unify_delay: '1', mixed_port: '17890',
    tun_congestion_controller: 'bbr', api_secret: 'top-secret-value',
});
await new Promise((resolve) => setImmediate(resolve));
assert.equal(classicMixedPort.placeholder, 'Unmodified (YAML: 17890)');
assert.equal(classicMixedPort.value, '12345', 'late metadata cannot replace an edited value');
assert.equal(classicMixinOpts.get('mode').placeholder, 'Unmodified (YAML: Global Mode)');
assert.equal(classicMixinOpts.get('unify_delay').placeholder, 'Unmodified (YAML: Enable)');
assert.equal(classicMixinOpts.get('mixed_port').placeholder, 'Unmodified (YAML: 17890)');
assert.equal(classicMixinOpts.get('tun_congestion_controller').placeholder, 'Unmodified (YAML: BBR)');
assert.equal(classicMixinOpts.get('api_secret').placeholder, 'Unmodified (YAML: Configured)');
assert.doesNotMatch(classicMixinOpts.get('api_secret').placeholder, /top-secret-value/);
assert.equal(classicMixinOpts.get('tcp_keep_alive_idle').placeholder, 'Unmodified (Default: 600)');
assert.equal(classicMixinOpts.get('tun_mtu').placeholder, 'Unmodified (Default: 9000)');
assert.equal(classicMixinOpts.get('outbound_interface').placeholder, 'Unmodified');

console.log('PASS classic-default mode, subtle switcher, Concord-ignored option cleanup, YAML defaults, and native classic Save/Apply/Reset');

let resolveModernYaml, mixinShell;
let mixinDirtyCount = 0;
const modernYaml = new Promise((resolve) => { resolveModernYaml = resolve; });
const mixinFields = new Map();
const mixinWrites = [];
const mixinRoot = proxyElement('div');
const modernMixinView = new Function('form', 'view', 'uci', 'network', 'nikkic', 'ui', 'E', '_', modernMixinSrc)(
    {},
    { extend: (view) => view },
    {
        load: async () => {},
        get: (_config, _section, name) => ({ profile: 'subscription:s1', ipv6: '0' })[name],
        sections: () => [],
        set: (_config, _section, key, value) => mixinWrites.push([key, value]),
    },
    { getNetworks: async () => [] },
    { overview: async () => ({}), yamlDefaults: () => modernYaml },
    {
        isClassicMode: () => false,
        attachStatusPoll() {},
        createSegmented: () => ({ getValue: () => 'http' }),
        createCombo: () => ({}),
        svgEl: () => ({}),
        createShell(options) {
            mixinShell = options;
            return {
                root: mixinRoot, content: proxyElement('div'), applyStatus() {}, applyWarnings() {},
                setDirtyCount(count) { mixinDirtyCount = count; },
            };
        },
        renderFieldGrid(fields, ctx) {
            const controls = {};
            for (const field of fields) {
                const control = {
                    value: ctx.get(field),
                    setValue(v) { this.value = v; },
                    edit(v) { this.value = v; ctx.set(field, v); },
                };
                controls[field.key] = control;
                mixinFields.set(field.key, control);
            }
            return { controls };
        },
        saveWithSmartReload: (_shell, save) => save(),
        commitUci: async () => {},
    },
    (tag, attrs, children) => Object.assign(proxyElement(tag, attrs, children), { addEventListener() {} }),
    (s) => s
);
const modernMixinData = await Promise.race([
    modernMixinView.load(),
    new Promise((resolve) => setImmediate(resolve, 'YAML was required')),
]);
assert.notEqual(modernMixinData, 'YAML was required', 'modern mixin load must finish before YAML metadata');
assert.equal(modernMixinView.render(modernMixinData), mixinRoot);
mixinFields.get('mode').edit('direct');
const pendingMixinSave = mixinShell.onSave();
assert.deepEqual(mixinWrites, [], 'diff-only save must use the inherited baseline');
resolveModernYaml({ mode: 'global', log_level: 'info', ipv6: '1' });
await pendingMixinSave;
assert.equal(mixinFields.get('mode').value, 'direct', 'late YAML cannot override a live edit');
assert.equal(mixinFields.get('log_level').value, 'info', 'untouched fields display the actual inherited value');
assert.equal(mixinFields.get('ipv6').value, '0', 'UCI still takes precedence over YAML');
assert.deepEqual(mixinWrites, [['mode', 'direct']]);
assert.equal(mixinDirtyCount, 0, 'applying inherited values must not leave form changes');
console.log('PASS both mixin views render before YAML and preserve edits when inherited values arrive');
