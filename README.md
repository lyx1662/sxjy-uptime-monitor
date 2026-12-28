<div align="center">

# 🐳 山西省教育公共服务平台 · 可用性监测

[![CI](https://github.com/lyx1662/sxjy-uptime-monitor/actions/workflows/ci.yml/badge.svg)](https://github.com/lyx1662/sxjy-uptime-monitor/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/lyx1662/sxjy-uptime-monitor?label=release)](https://github.com/lyx1662/sxjy-uptime-monitor/releases)
[![License](https://img.shields.io/github/license/lyx1662/sxjy-uptime-monitor)](LICENSE)
![Platform](https://img.shields.io/badge/platform-Windows%2010%20%2F%2011-blue)
![PowerShell](https://img.shields.io/badge/PowerShell-7-5391FE)
[![Last commit](https://img.shields.io/github/last-commit/lyx1662/sxjy-uptime-monitor?label=last%20commit)](https://github.com/lyx1662/sxjy-uptime-monitor/commits/main)
[![Node.js](https://img.shields.io/badge/Node.js-18%2B-339933?logo=node.js&logoColor=white)](https://nodejs.org/)
[![PRs Welcome](https://img.shields.io/badge/PRs-welcome-brightgreen)](https://github.com/lyx1662/sxjy-uptime-monitor/pulls)

**每隔 2 分钟自动探测省平台官网 / 登录入口 / 认证后端 / 综评入口，登录态异常、平台繁忙、平台维护、网站故障、本地断网和恢复都会通知，并生成一个好看的本地看板。**

> 只做公开页面的 GET 探测，**不需要、也不会保存你的身份证号和密码**。
> 登录态检查使用独立的 Chrome 配置，由你自己登录一次，密码不经过程序。

</div>

---

## ✨ 功能特性

| | 功能 | 说明 |
| --- | --- | --- |
| 🛰️ | **8 个监测点** | 本地网络、平台首页、首页正文、登录入口、统一认证、综评入口、认证 API、综评后端 |
| 🔐 | **登录态监测** | 用独立 Chrome 检查“登录后能不能进综评”，识别 **正常 / 未授权 / nginx 错误 / 404 / 官方错误页 / 平台繁忙 / 平台维护 / 会话失效** |
| 🌐 | **本地网络监测** | 断网和恢复会提醒；断网期间暂停平台判定，恢复后继续累计 |
| 📣 | **多通道通知** | 支持微信、邮件、本机独立弹窗；状态变化才推送，不刷屏 |
| 📊 | **漂亮看板** | 深色 / 浅色主题、24 小时时间轴、月度可用性竖条、完整事件记录、版本更新日志 |
| 📆 | **月度可用性** | 像 DeepSeek 状态页那样一排小竖条，每格 = 1 天，一眼看长期趋势 |
| 🗂️ | **完整事件** | 所有事件永久保存到 `state\events.jsonl`，看板可一键加载全部历史 |
| 🧹 | **自动清理** | 目录超过 1 GB 自动清理缓存和旧日志，**事件记录永不删除** |
| 🔄 | **一键更新** | 检查 GitHub 最新正式版，自动备份、更新后自检、失败回滚，保留配置和状态 |
| 🧩 | **版本与更新日志** | 看板显示版本号、搭建日期，内置更新日志页面 |
| 🖥️ | **零依赖看板** | 单个 HTML 文件，双击即可看，30 秒自动刷新 |

> 📌 颜色说明：**绿 = 网站正常；橙 = 平台登录后异常**（未授权 / nginx / 404 / 平台繁忙 / 平台维护，属于平台侧问题）；**红 = 网站或接口故障**；**灰 = 无数据**。**本机登录会话失效**（只需要重新双击更新登录会话）不计入图表颜色，只在顶部状态、事件记录和推送里提醒喵。**本地网络异常**时顶部会单独标红，并暂停平台判定喵。
>
> 📌 计时说明：“当前状态已持续（已监测）”只统计**真正在监测的时间**；睡眠 / 关机 / 断网 / 登录会话失效 / 检测卡住期间暂停并计入“未监测未计”，恢复后继续累计，不会重置平台正常状态的起点喵。

---

## ⚠️ 本地运行说明（重要）

- 本项目是 **Windows 本地监测**，默认**不部署云端**；所有检测都由本机计划任务在后台完成。
- **关闭看板页面不影响监测**，只有电脑睡眠 / 休眠 / 关机时才会暂停。
- 睡眠 / 休眠 / 关机期间**没有检测数据，也不计入实际监测时长**；唤醒 / 开机后会自动继续，并补跑一次检测。
- 休眠或关机后，Chrome 的登录会话可能过期，收到“登录会话失效”是正常现象；双击 `更新登录会话.cmd` 重新登录即可。
- 云端教程仅作为可选参考，**默认不启用**；而且云端只能做网站探针，做不了登录态检查。

---

## 🖼️ 看板预览

<div align="center">

![看板预览](docs/dashboard-preview.png?v=202612201925)

![更新日志页面](docs/changelog-preview.png?v=202612201925)

</div>

---

## 🚀 快速开始

> 适用环境：Windows 10 / 11，普通用户权限即可。首次部署大约 10 分钟。

### 1. 安装依赖

| 依赖 | 版本要求 | 安装方式 |
| --- | --- | --- |
| PowerShell | 7.x | `winget install --id Microsoft.PowerShell -e` |
| Google Chrome | 最新稳定版 | `winget install --id Google.Chrome -e`，或到官网下载安装 |
| Node.js | LTS（18 及以上） | `winget install --id OpenJS.NodeJS.LTS -e` |

安装完成后**重新打开一个终端**，确认环境：

```powershell
pwsh -v
node -v
```

- `pwsh` 应输出 `7.x`；
- `node` 应输出 `v18` / `v20` / `v22` 等 LTS 版本号。

> 如果电脑禁止 `winget`，也可以去官网手动安装 [PowerShell 7](https://github.com/PowerShell/PowerShell/releases)、[Chrome](https://www.google.com/chrome/)、[Node.js LTS](https://nodejs.org/)。
> 项目会自动在常见路径查找 Chrome，安装在默认位置即可。

### 2. 获取项目

**方式一：下载 ZIP（推荐给第一次使用的同学）**

1. 打开仓库首页；
2. 点绿色 **`Code`** 按钮 → **`Download ZIP`**；
3. 解压到固定目录，例如 `D:\sxjy-monitor`。

**方式二：Git 克隆（适合已安装 Git 的用户）**

```powershell
git clone https://github.com/lyx1662/sxjy-uptime-monitor.git
cd sxjy-uptime-monitor
```

> 建议使用英文路径（如 `D:\sxjy-monitor`）。中文路径通常也能运行，但英文路径遇到权限、编码问题的概率更低。

### 3. 生成并填写配置

在项目目录打开 PowerShell，执行：

```powershell
Copy-Item config.example.json config.json
notepad config.json
```

需要关注的字段：

| 字段 | 是否必填 | 说明 |
| --- | --- | --- |
| `serverChan.sendKey` | 建议填写 | 微信通知。到 [Server酱](https://sct.ftqq.com/) 注册 → 微信扫码绑定 → 复制 SendKey 填入 |
| `email.enabled` | 可选 | 邮件通道。改成 `true` 后填写邮箱 SMTP 信息、授权码和收件邮箱 |
| `email.mode` | 可选 | `fallback` = 微信失败/额度用完时才发邮件；`always` = 每次都发邮件 |
| `email.smtpHost` / `smtpPort` / `useSsl` / `implicitSsl` | 可选 | 邮件服务商 SMTP 地址和加密方式；QQ 邮箱为 `smtp.qq.com` / `587` / `true` / `false` |
| `email.fromName` | 可选 | 发件人显示名，例如“综评平台监测（正式版）”或“综评平台监测（Beta）”，方便区分来源 |
| `notify.localToast` | 可选 | 本机右下角弹窗，默认开启，一般不用改 |

其余字段保持默认即可。

> 📮 邮件通道**不限定 QQ 邮箱**：任何支持 SMTP 的邮箱都可以，按服务商说明填写地址、端口、SSL 和授权码即可（例如 163 邮箱常用 `smtp.163.com` / `465` / 隐式 SSL；Outlook、Gmail 等可能需要应用专用密码）。收件邮箱 `email.to` 也可以和发件邮箱不同。

> ⚠️ `config.json` 里包含通知密钥，只保存在本机。仓库已通过 `.gitignore` 排除该文件，请勿上传或截图外发。

### 4. 登录一次，保存登录态（关键步骤）

1. 双击 **`更新登录会话.cmd`**；
2. 会弹出一个独立的 Chrome 窗口（不影响你平时用的浏览器）；
3. 正常登录平台，确认能看到右上角自己的名字；
4. 回到命令行按回车；
5. 程序会自动抓取登录 Cookie / 本地令牌，并做一次自检：
   - 显示 **`登录态自检：正常`** → 成功；
   - 显示 **`登录态自检：异常`** → 按提示重新运行一次，或检查账号能否正常进入综评。

> 这一步只需在**首次部署**时做一次；以后收到“登录会话失效”通知时，再运行一次即可。

### 5. 安装自动监测

双击 **`安装计划任务.cmd`**，看到“计划任务已注册”即可。

- 之后每 **2 分钟**自动检测一次；
- 任务在后台隐藏运行，不需要一直开着命令行窗口；
- 可以在 Windows「任务计划程序」中看到名为 `SXJY-Monitor` 的任务。

### 6. 验证并打开看板

1. 双击 **`立即检测.cmd`**，确认整体状态和各监测点正常；
2. 双击 **`打开看板.cmd`**，浏览器会打开生成的看板；
3. 可选：双击 **`测试通知.cmd`**，确认微信 / 邮件通道可用。

### 7. 日常使用

- 看板每 30 秒自动刷新，支持深色 / 浅色主题；
- 收到“登录会话失效”推送时，重新运行一次 `更新登录会话.cmd`；
- 不要删除 `browser-profile`、`state`、`logs` 目录，否则登录态和历史数据会丢失；
- 想停止监测时，双击 `卸载计划任务.cmd`。

### 8. 部署常见问题

| 现象 | 排查方法 |
| --- | --- |
| 提示 `pwsh` 不是内部或外部命令 | 安装 PowerShell 7，并重新打开终端 |
| 提示 `node` 不是内部或外部命令 | 安装 Node.js LTS，并重新打开终端 |
| 更新登录会话窗口打不开 / 提示配置被占用 | 等后台登录态检查结束后重试，或重启电脑后再试 |
| 登录后自检异常 | 确认账号能正常进入综评；检查网络 / 代理；重新运行一次 |
| 计划任务没有自动运行 | 打开「任务计划程序」查看 `SXJY-Monitor`；重新双击安装脚本 |
| 微信收不到通知 | 运行 `测试通知.cmd`；检查 Server酱 SendKey 和额度 |
| 看板打不开 | 先运行一次 `立即检测.cmd` 生成 `dashboard.html`，再双击 `打开看板.cmd` |
| 系统代理导致检测异常 | 尝试暂时关闭代理，或在代理软件中放行 `sxsjyggfw.cn` / `zhszpj.sxsjyggfw.cn` |
| 偶尔提示「返回了没见过的页面」 | 这是登录态检查的 Chrome 页面偶发未加载，新版本会自动重试并跳过，不再算平台异常；可运行 `测试登录会话.cmd` 确认 |

---
## 🔄 如何更新

### 普通用户（推荐）

1. 双击 **`升级工具\检查更新.cmd`**；
2. 程序会自动检查 GitHub 最新正式版，并显示更新说明；
3. 按提示输入 `y` 确认；
4. 更新前自动备份旧程序，更新后自动自检；失败会自动回滚；
5. `config.json`、`state`、`logs`、`browser-profile` 和登录态都会保留。

### 同版本热更新（配置号 build）

- 从 `v2.0.0` 起，`version.json` 里有一个**配置号 `build`**（日期时间格式，例如 `202612201925`），看板标题和更新日志都会显示喵。
- 更新工具会**同时比较版本号和配置号**：版本号相同但配置号更新时，也会提示并可更新喵；这样小修复可以在同版本内持续热更新，不用每次改版本号喵。
- 配置号只在**问题修复/热更新**时更新为当次修复时间（年-月-日-时-分，如 `202612201925`）；**只改 README、预览图等文档不更新配置号**；大功能升级另升正式版本号喵。
- 旧版更新工具（早期 `v2.0.0` 中尚未带配置号逻辑的副本）不认识 `build`，同版本热更新需要先重新下载一次最新 Release 或手动覆盖 `升级工具`；从带配置号的版本起，后续同版本热更新会自动识别喵。

### 网络不通

如果连不上 GitHub，可以自己下载新版 ZIP，再运行 `升级工具\检查更新.cmd`，按提示手动选择 ZIP 即可。详细说明见 `升级工具\升级说明.md`。

### Git 用户

在项目目录执行 `git pull` 即可；配置文件、状态目录、日志和浏览器配置不会被覆盖。
## ⚙️ 常用命令

| 文件 | 作用 |
| --- | --- |
| `打开看板.cmd` | 打开网页看板 |
| `立即检测.cmd` | 马上检测一次（含登录态检查） |
| `更新登录会话.cmd` | 弹出独立 Chrome 登录一次，保存登录态 |
| `测试登录会话.cmd` | 立即检查“登录后能不能进综评” |
| `测试通知.cmd` | 测试微信 / 邮件通道 |
| `测试邮件.cmd` | 只测邮件通道，不消耗微信额度 |
| `安装计划任务.cmd` | 注册 / 修复计划任务 |
| `卸载计划任务.cmd` | 停止自动监测 |

---

## 🛰️ 监测点说明

| ID | 监测点 | 地址 | 判断方式 |
| --- | --- | --- | --- |
| `network` | 本地网络 | baidu.com | 本地断网时跳过平台判定，避免误报 |
| `portal_home` | 平台首页 | `https://sxsjyggfw.cn/` | 200 / 301 / 302 算正常 |
| `portal_page` | 平台首页正文 | `/wwwroot/sxedu/index.shtml` | 200 且包含“山西省教育公共服务平台” |
| `login_form` | 登录入口页面 | `/user/elogin` | 200 且包含平台名，不是 nginx 错误页 |
| `auth_backend` | 统一认证后端 | `/uc/login/login.do` | 后端有响应（不是 502/503/504） |
| `zhszpj_entry` | 综评平台入口 | `zhszpj.../yhIndex.htm` | 200 且包含“正在登录” |
| `api_auth` | 认证 API 网关 | `/api/edu/uc/current/user` | 401 且返回“没有提供认证信息” |
| `zhszpj_backend` | 综评应用后端 | `zhszpj.../UserAction` | 非 5xx |

---

## 🔔 通知机制

- **只在意状态变化**：正常 → 异常、异常 → 恢复、登录后异常，才会推送。
- **抖动抑制**：30 分钟内状态翻转 ≥ 4 次时，只发一条“服务反复抖动”，然后静默 15 分钟。
- **连续确认**：网站连续 2 次失败才报异常，连续 2 次成功才报恢复。
- **登录态**：会话失效、登录后未授权、nginx / 官方错误页、404、平台繁忙、平台维护都会推送；恢复同样推送。
- **本地网络**：断网和恢复都会提醒，断网期间暂停平台判定。
- **通道兜底**：支持微信、邮件、本机独立弹窗，按 `config.json` 配置启用；Server酱免费版每天 5 条，建议开启邮件 `fallback` 作为额度用完后的兜底。
- **本机弹窗**：使用独立窗口，不依赖 Windows 通知中心，显示约 20 秒。
- **同时装多份时**：把不同实例的 `email.fromName` 设为“综评平台监测（正式版）/（Beta）”，并在只保留一份实例开启本机弹窗和微信，避免分不清来源。

---

## 🔐 登录态监测（专治“登录后未授权”）

普通 HTTP 探测抓不到“登录后进不去”，所以单独做了登录态监测：

1. 用一个独立的 Chrome 配置保存你的登录状态；
2. 日常检查**直接使用现有会话打开综评应用**，不再每次都清空会话重新走 SSO，避免监测自己触发官方登录人数限制；
3. 每次检查最多重试 3 次；偶尔一次被繁忙页挡住，不会立刻判成故障；
4. 根据最终页面判断：进入综评 = 正常，`accountInfoNoAuth.jsp` = 未授权，nginx / 官方错误页 = 后端故障，404 = 登录入口异常，平台繁忙页 = 登录人数较多被限流，官方维护页 = 平台维护，跳登录页 = 会话失效；
5. 连续 2 次异常推送；恢复也推送。

> 监测使用的是**独立 Chrome 会话**，可能和你日常主浏览器的登录状态不同喵；如果监测和主浏览器表现不一致，可以运行一次 `更新登录会话.cmd` 刷新监测专用会话喵。

> 不需要 F12、不需要复制 Cookie、不保存密码。

---

## 🗂️ 目录结构

```text
sxjy-monitor\
├─ config.example.json     # 配置模板（复制成 config.json 再填）
├─ monitor.ps1             # 主程序（单次检测；计划任务每 2 分钟调用）
├─ template.html           # 看板模板
├─ changelog-template.html # 更新日志页面模板
├─ version.json            # 版本号 / 搭建日期 / 更新日志数据
├─ dashboard.html          # 生成的看板（每次检测后更新）
├─ changelog.html          # 生成的更新日志页面
├─ events-history.js       # “加载完整历史”数据文件
├─ status.txt              # 纯文本状态
├─ state\
│  ├─ state.json           # 状态机数据
│  ├─ history.jsonl        # 24 小时检测历史
│  ├─ daily.jsonl          # 每日统计（月度可用性）
│  ├─ events.jsonl         # 完整事件记录（永久保留）
│  └─ cleanup-state.json   # 清理记录
├─ logs\                   # 运行日志
├─ browser-profile\        # 独立 Chrome 登录配置（勿提交/勿分享）
├─ install-task.ps1        # 安装计划任务
├─ uninstall-task.ps1      # 卸载计划任务
├─ update-session.ps1      # 更新登录会话
├─ session-check.ps1       # 登录态检查
├─ browser-session-check.js# 登录态检查的浏览器脚本（Node + CDP）
└─ 各种 .cmd               # 双击用的快捷入口
```

---

## 🧹 磁盘自动清理

- 监测目录超过 **1 GB** 时自动清理；
- 清理顺序：Chrome 缓存 → 90 天前的技术日志；仍超 1 GB 则日志只留 7 天；
- **`state\events.jsonl` 永远保留、绝不删除**；
- 看板最多嵌入 5000 条事件，更多事件在文件里完整保存。

---

## ☁️ 云端 24 小时（可选，默认不启用）

云端只能做网站探针，做不了登录态检查；加上实名认证和平台风控限制，本项目**默认不启用云端方案**。
如果以后想折腾，可以参考：[云端24小时监测-部署教程.md](云端24小时监测-部署教程.md)。

---

## 🧪 开发与 CI

- `.github/workflows/ci.yml` 会在每次 push / PR 时检查：
  - PowerShell 脚本语法；
  - JSON 文件有效性；
  - Node.js 脚本语法；
  - `.cmd` 启动器编码（必须是纯 ASCII）；
  - 关键文件是否齐全。
- 提交记录旁边的 ✅ / ❌ 就是这条 CI 的运行结果。

---

## 🗓️ 版本历史

- 当前正式版：**v2.0.0**（配置号 **202612201925**）
- 完整更新日志见看板右上角“📜 更新日志”，或看 [version.json](version.json)；
- 历史正式版标签：`v1.0.0` ~ `v1.9.7`，以及当前 `v2.0.0`。

---

## ❓ 常见问题

<details>
<summary><b>电脑关机 / 休眠了怎么办？</b></summary>

关机、休眠期间监测不到，这是本地方案的局限；任务设置了“错过就补跑”，开机后会立即补一次检测。唤醒后下一次检测会把这段空档累计到看板的“未监测未计”里，已监测时长不会增长，主计时也不会被重置。休眠 / 关机后 Chrome 登录会话可能过期，需要重新双击 `更新登录会话.cmd` 登录一次。
</details>

<details>
<summary><b>关掉看板页面后，后台还会继续监测吗？</b></summary>

会。看板只是显示器，真正的监测由 Windows 计划任务在后台完成；关闭浏览器不影响检测、统计和事件记录。重新打开看板会读取最新数据。
</details>

<details>
<summary><b>可以部署到云端 24 小时监测吗？</b></summary>

本项目默认是**本地版**，不部署云端。云端教程仅作为可选参考，默认不启用；而且云端只能做网站探针，无法做“登录后页面”的登录态检查。
</details>

<details>
<summary><b>时间轴上有些格子是灰的？</b></summary>

灰色 = 该小时没有检测记录，**不是故障**。
</details>

<details>
<summary><b>微信没收到消息？</b></summary>

先双击 `测试通知.cmd`；再看 `logs\` 里当天的日志，会写清楚是 sendKey 为空还是接口报错。
</details>

<details>
<summary><b>看板时间轴和月度可用率数字一样？</b></summary>

系统刚搭建、数据还不到 24 小时时，两个窗口覆盖的是同一批数据，数字相同是正常的；数据攒够后就会分开。
</details>

---


## 💖 赞助支持

如果这个项目帮到了你，欢迎扫码支持一下喵～金额随意，感谢每一份心意；赞助会用于后续维护和更新这个项目。

<div align="center">

<img src="docs/wechat-reward.png" alt="微信赞赏码" width="280">

</div>
## 📄 许可证

本项目基于 [MIT License](LICENSE) 开源，欢迎 star ⭐ 和 PR。

## 👋 关于作者

- 我是一名高二学生，本项目主要是在我**高中二年级**阶段完成的，现阶段为高二；利用课余、周末和零碎时间一点点做出来喵。
- 这是我第一次完整地开发并开源一个项目，GitHub 的使用也还在边学边用；从最初的想法，到反复测试、修 bug、写文档和发布 Release，很多地方都还在学习喵。
- 代码和文档如果有不成熟、啰嗦的地方，欢迎通过 Issue 指正喵。
- 项目是和 AI 助手「大肥鱼」一起完成的；如果它帮到了你，欢迎点个 ⭐ Star 鼓励一下喵。

---

## 🙏 致谢

- [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 提供的开发环境与徽章支持
- [Server酱](https://sct.ftqq.com/) 提供的微信推送
- 所有帮忙测试、提建议的同学

<div align="center">

**如果这个项目帮到了你，点个 ⭐ Star 支持一下吧喵～**

</div>

<div align="center">

[![powered by dsh](https://img.shields.io/badge/powered_by-dsh-4D6BFE?style=flat-square&logo=deepseek&logoColor=white)](https://github.com/deepseek-ai/deepseek-harness)

</div>
