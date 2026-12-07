# 安全政策 🔐

## 报告漏洞

请不要在公开 Issue 中披露安全漏洞喵。

请通过 GitHub 的 **私下漏洞报告** 提交：

<https://github.com/lyx1662/sxjy-uptime-monitor/security/advisories/new>

## 支持范围

- 本仓库只包含本地监测脚本和看板模板，**不含任何人的账号、密码、Cookie 或密钥**。
- 如果你发现敏感信息被误提交（例如 `config.json`、`state\`、`logs\`、`browser-profile\`），请立即通过私下渠道告知，我们会尽快删除并轮换相关密钥。

## 安全建议

- 部署时请使用**自己的** Server酱 SendKey 和邮箱授权码；
- 不要把 `config.json`、`state\`、`logs\`、`browser-profile\` 提交到公开仓库；
- 本仓库已开启 Secret Scanning 和 Push Protection，防止密钥被误推送；
- 如果要在公开环境展示，请先清空本机 `state\` 和 `logs\` 中的个人数据。
