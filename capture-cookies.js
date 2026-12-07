// 登录时把关键 Cookie + 平台 localStorage 抓下来保存，
// 避免 Chrome 被强制关闭后“会话 Cookie / 本地登录令牌”丢失。
// 用法: node capture-cookies.js <调试端口> <输出文件>
const http = require('http');
const fs = require('fs');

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
  const send = (method, params = {}) => new Promise((resolve, reject) => {
    const msgId = ++id;
    pending.set(msgId, { resolve, reject });
    ws.send(JSON.stringify({ id: msgId, method, params }));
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

async function main() {
  const port = process.argv[2];
  const outFile = process.argv[3];
  const version = await waitVersion(port, 25000);
  const browser = await connect(version.webSocketDebuggerUrl);

  // 1) 先把可见窗口导航到用户中心，确保 /uc 的登录 Cookie 也建立起来
  let page = null;
  try {
    const list = await getJson(`http://127.0.0.1:${port}/json/list`);
    page = (list || []).find((t) => t.type === 'page' && String(t.url || '').indexOf('sxsjyggfw.cn') >= 0 && String(t.url || '').indexOf('zhszpj') < 0);
  } catch (e) { }
  if (!page) {
    const created = await browser.send('Target.createTarget', { url: 'https://sxsjyggfw.cn/user/index', background: false });
    await sleep(5000);
    try {
      const list = await getJson(`http://127.0.0.1:${port}/json/list`);
      page = (list || []).find((t) => t.id === created.targetId);
    } catch (e) { }
  } else {
    try {
      const p = await connect(page.webSocketDebuggerUrl);
      await p.send('Page.navigate', { url: 'https://sxsjyggfw.cn/user/index' });
      p.ws.close();
      await sleep(5000);
    } catch (e) { }
  }

  // 2) Cookie（平台 + 综评域）
  const ck = await browser.send('Storage.getCookies', {});
  const cookies = (ck.cookies || []).filter((c) => {
    const d = String(c.domain || '');
    return d.indexOf('sxsjyggfw') >= 0 || d.indexOf('zhszpj') >= 0;
  });

  // 3) 平台 localStorage / sessionStorage
  const storage = {};
  try {
    const list = await getJson(`http://127.0.0.1:${port}/json/list`);
    const t = (list || []).find((x) => x.type === 'page' && String(x.url || '').indexOf('sxsjyggfw.cn') >= 0 && String(x.url || '').indexOf('zhszpj') < 0);
    if (t && t.webSocketDebuggerUrl) {
      const p = await connect(t.webSocketDebuggerUrl);
      const origin = 'https://sxsjyggfw.cn';
      const res = await p.send('Runtime.evaluate', {
        expression: 'JSON.stringify({local:Object.assign({}, localStorage), session:Object.assign({}, sessionStorage)})',
        returnByValue: true
      });
      const raw = res && res.result ? res.result.value : null;
      if (raw) {
        const data = JSON.parse(raw);
        if (Object.keys(data.local || {}).length || Object.keys(data.session || {}).length) {
          storage[origin] = data;
        }
      }
      p.ws.close();
    }
  } catch (e) { }

  // 4) 在同一个可见窗口里顺手验证一下登录态（不额外启动 Chrome）
  let verify = { href: '', ok: false };
  try {
    const t = await browser.send('Target.createTarget', { url: 'https://zhszpj.sxsjyggfw.cn/zhszpj/web/index/yhIndex.htm', background: false });
    let last = '';
    for (let i = 0; i < 18; i++) {
      await sleep(1000);
      try {
        const list = await getJson(`http://127.0.0.1:${port}/json/list`);
        const target = (list || []).find((x) => x.id === t.targetId);
        if (target && target.url) { last = target.url; }
      } catch (e) { }
      if (last.indexOf('accountInfoNoAuth') >= 0 || last.indexOf('/user/login') >= 0) { break; }
    }
    verify.href = last;
    verify.ok = last.indexOf('zhszpj.sxsjyggfw.cn/zhszpj/web/index/yhIndex') >= 0 && last.indexOf('user/login') < 0;
    try { await browser.send('Target.closeTarget', { targetId: t.targetId }); } catch (e) { }
  } catch (e) { }

  browser.ws.close();
  const out = { cookies: cookies, storage: storage, verify: verify, savedAt: new Date().toISOString() };
  fs.writeFileSync(outFile, JSON.stringify(out, null, 2), 'utf8');
  console.log(JSON.stringify({ savedCookies: cookies.length, storageOrigins: Object.keys(storage).length }));
}
main().catch((e) => { console.error('ERR ' + e.message); process.exit(1); });
