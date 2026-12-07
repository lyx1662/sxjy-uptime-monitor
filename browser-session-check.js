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

  // 关键：先清掉“综评应用自己的会话”，保留平台（sxsjyggfw）登录态，
  // 然后重新走一遍真实的 SSO 跳转 —— 这样检查的是“新登录能不能进”，
  // 而不是靠之前缓存下来的旧应用会话“假装正常”。
  try {
    await browser.send('Network.enable', {});
  } catch (e) { }
  try {
    const ck = await browser.send('Storage.getCookies', {});
    for (const c of (ck.cookies || [])) {
      const domain = String(c.domain || '');
      if (domain.indexOf('zhszpj') >= 0) {
        try { await browser.send('Network.deleteCookies', { name: c.name, domain: c.domain, path: c.path }); } catch (e) { }
      }
    }
  } catch (e) { }
  try {
    await browser.send('Storage.clearDataForOrigin', {
      origin: 'https://zhszpj.sxsjyggfw.cn',
      storageTypes: 'local_storage,cache_storage,indexeddb,websql,service_workers'
    });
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
