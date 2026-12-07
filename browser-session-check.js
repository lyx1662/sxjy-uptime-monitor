// 登录态检查（浏览器版）：
// 1) Chrome 启动时已打开用户中心 /user/index（登录状态来自独立配置里的本地登录信息）
// 2) 等它初始化完成
// 3) 新开标签页访问“高中综评专用入口”引导页，等跳转链完成
// 4) 读取最终页面（应用 / 未授权 / 登录页 / 错误页）
// 用法: node browser-session-check.js <调试端口> <输出文件>
const http = require('http');
const fs = require('fs');

const YHS_INDEX = 'https://zhszpj.sxsjyggfw.cn/zhszpj/web/index/yhIndex.htm';

function getJson(url) {
  return new Promise((resolve, reject) => {
    const req = http.get(url, (res) => {
      let data = '';
      res.on('data', (c) => (data += c));
      res.on('end', () => { try { resolve(JSON.parse(data)); } catch (e) { reject(e); } });
    });
    req.on('error', reject);
    req.setTimeout(5000, () => req.destroy(new Error('连接调试端口超时')));
  });
}
function sleep(ms) { return new Promise((r) => setTimeout(r, ms)); }
async function waitVersion(port, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  let last = null;
  while (Date.now() < deadline) {
    try { return await getJson(`http://127.0.0.1:${port}/json/version`); } catch (e) { last = e; await sleep(400); }
  }
  throw last || new Error('等待调试端口超时');
}
async function connect(wsUrl) {
  const ws = new WebSocket(wsUrl);
  let id = 0;
  const pending = new Map();
  const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
    const msgId = ++id;
    pending.set(msgId, { resolve, reject });
    const msg = { id: msgId, method, params };
    if (sessionId) msg.sessionId = sessionId;
    ws.send(JSON.stringify(msg));
  });
  await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = () => reject(new Error('WS 失败')); });
  ws.onmessage = (ev) => {
    let msg; try { msg = JSON.parse(ev.data); } catch { return; }
    if (msg.id && pending.has(msg.id)) {
      const p = pending.get(msg.id); pending.delete(msg.id);
      if (msg.error) p.reject(new Error(JSON.stringify(msg.error))); else p.resolve(msg.result);
    }
  };
  return { ws, send };
}
const FINAL_PATTERNS = /accountInfoNoAuth|zhszpj\.sxsjyggfw\.cn\/zhszpj\/(?!web\/index\/yhIndex)|user\/forward|user\/elogin|user\/login|发生错误|未被授权/i;

async function main() {
  const port = process.argv[2];
  const outFile = process.argv[3];
  const version = await waitVersion(port, 25000);

  // 等用户中心初始化（建立登录态）
  await sleep(6000);

  const browser = await connect(version.webSocketDebuggerUrl);

  // 先注入“登录时保存下来的平台 Cookie”：Chrome 关闭后 session Cookie 可能丢失，
  // 这一步可以把登录态补回来，避免每次重启 Chrome 都变成“会话失效”。
  let savedStorage = {};
  try {
    const path = require('path');
    const cookieFile = path.join(__dirname, 'state', 'session-cookies.json');
    if (fs.existsSync(cookieFile)) {
      const rawSaved = JSON.parse(fs.readFileSync(cookieFile, 'utf8'));
      const savedCookies = Array.isArray(rawSaved) ? rawSaved : ((rawSaved && rawSaved.cookies) || []);
      savedStorage = (!Array.isArray(rawSaved) && rawSaved && rawSaved.storage) ? rawSaved.storage : {};
      const cookies = savedCookies
        .filter((c) => String(c.domain || '').indexOf('sxsjyggfw') >= 0)
        .map((c) => {
          const o = { name: c.name, value: c.value, domain: c.domain, path: c.path || '/' };
          if (c.secure) { o.secure = true; }
          if (c.httpOnly) { o.httpOnly = true; }
          if (c.sameSite && ['Lax', 'Strict', 'None'].indexOf(c.sameSite) >= 0) { o.sameSite = c.sameSite; }
          if (typeof c.expires === 'number' && c.expires > 0) { o.expires = c.expires; }
          return o;
        });
      if (cookies.length) {
        await browser.send('Storage.setCookies', { cookies });
      }
    }
  } catch (e) { }

  if (!process.env.SKIP_FRESH_HANDOFF) {
  // 关键：先清掉“综评应用自己的会话”，保留平台（sxsjyggfw）登录态，
  // 然后重新走一遍真实的 SSO 跳转 —— 这样检查的是“新登录能不能进”，
  // 而不是靠之前缓存下来的旧应用会话“假装正常”。
  try {
    await browser.send('Storage.clearDataForOrigin', {
      origin: 'https://zhszpj.sxsjyggfw.cn',
      storageTypes: 'cookies,local_storage,cache_storage,indexeddb,websql,service_workers'
    });
  } catch (e) { }

  }

  // 注入平台 localStorage / sessionStorage：登录令牌可能在这里，Chrome 强制关闭后可能没落盘
  try {
    for (const origin of Object.keys(savedStorage || {})) {
      if (String(origin).indexOf('sxsjyggfw.cn') < 0 || String(origin).indexOf('zhszpj') >= 0) { continue; }
      const data = savedStorage[origin] || {};
      const local = data.local || {};
      const session = data.session || {};
      if (!Object.keys(local).length && !Object.keys(session).length) { continue; }
      const t = await browser.send('Target.createTarget', { url: origin + '/user/index', background: true });
      await sleep(3500);
      let target = null;
      try {
        const list = await getJson(`http://127.0.0.1:${port}/json/list`);
        target = (list || []).find((x) => x.id === t.targetId);
      } catch (e) { }
      if (target && target.webSocketDebuggerUrl) {
        const p = await connect(target.webSocketDebuggerUrl);
        const expr = '(function(){try{var L=' + JSON.stringify(local) + ';var S=' + JSON.stringify(session) + ';for(var k in L){localStorage.setItem(k,L[k]);}for(var k2 in S){sessionStorage.setItem(k2,S[k2]);}}catch(e){}})()';
        await p.send('Runtime.evaluate', { expression: expr, returnByValue: true }).catch(() => { });
        p.ws.close();
      }
      try { await browser.send('Target.closeTarget', { targetId: t.targetId }); } catch (e) { }
    }
  } catch (e) { }

  const created = await browser.send('Target.createTarget', { url: YHS_INDEX, background: false });
  const targetId = created.targetId;

  // 轮询等待跳转链完成（最多 30 秒）
  let lastUrl = '';
  let done = false;
  let yhHits = 0;
  for (let i = 0; i < 30; i++) {
    await sleep(1000);
    try {
      const list = await getJson(`http://127.0.0.1:${port}/json/list`);
      const target = (list || []).find((t) => t.id === targetId);
      if (target && target.url) lastUrl = target.url;
      // 偶尔 Chrome 新建标签页后停在 about:blank，主动导航一次兜底
      if ((!lastUrl || lastUrl === 'about:blank') && i === 6 && target && target.webSocketDebuggerUrl) {
        try {
          const page = await connect(target.webSocketDebuggerUrl);
          await page.send('Page.navigate', { url: YHS_INDEX });
          page.ws.close();
        } catch (e) { }
      }
      if (lastUrl && FINAL_PATTERNS.test(lastUrl)) { done = true; }
      if (lastUrl && lastUrl.indexOf('zhszpj.sxsjyggfw.cn/zhszpj/web/index/yhIndex') >= 0) {
        yhHits++;
        if (yhHits >= 3) { done = true; }
      }
      if (done && i > 1) { await sleep(1200); break; }
    } catch (e) { }
  }

  let result = { href: lastUrl, title: '', text: '' };
  try {
    const list = await getJson(`http://127.0.0.1:${port}/json/list`);
    const target = (list || []).find((t) => t.id === targetId);
    if (target && target.webSocketDebuggerUrl) {
      const page = await connect(target.webSocketDebuggerUrl);
      const res = await page.send('Runtime.evaluate', {
        expression: 'JSON.stringify({href: location.href, title: document.title, text: (document.body ? document.body.innerText : "").slice(0, 1500)})',
        returnByValue: true
      });
      const value = res && res.result ? res.result.value : null;
      if (value) result = JSON.parse(value);
      page.ws.close();
    }
  } catch (e) { }
  try { await browser.send('Target.closeTarget', { targetId }); } catch (e) { }
  browser.ws.close();

  if (outFile) fs.writeFileSync(outFile, JSON.stringify(result), 'utf8');
  console.log(JSON.stringify(result));
}
main().catch((e) => { console.error('ERR ' + e.message); process.exit(1); });
