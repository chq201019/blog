---
title: "给自建论坛补上安全底座：Turnstile、防重放与会话撤销"
date: 2026-12-29T16:50:00+08:00
description: "一次论坛安全加固记录：删除默认管理员、PBKDF2 密码、JWT 服务端会话、nonce 防重放、D1 限流、同源 CORS、CSP 与 Turnstile 的接入方式。"
categories: ["技术"]
tags: ["Cloudflare","Turnstile","安全","Worker"]
---

把一个开源论坛改造成自己的线上站点时，我最先做的不是换 Logo，而是把默认配置里的风险点逐条过了一遍。上游项目能跑，但默认带着公开的初始管理员、无盐 SHA-256 密码、通配 CORS、没有速率限制，写接口也没有防重放——这些在本地演示无所谓，挂到公网就是等着被扫。

这篇记录这次安全加固的实际做法，重点是认证、写接口防护、CSP 和 Turnstile 的接入边界。数据与图片架构见[用 Cloudflare D1 + R2 搭一个轻量社区](/posts/cloudflare-d1-r2-community/)。

## 一、先清掉默认凭据

第一刀是删除所有默认管理员和默认密码：迁移文件、`schema.sql`、运行时初始化、文档和测试里都不保留可用默认凭据。管理员账号通过一个读取受限凭据文件的初始化脚本来创建，密码随机生成并以 `0600` 写入本机凭据文件，不打印到终端日志。线上验证时，专门用上游默认凭据试登录，确认返回 401。

这一步看起来简单，但很多“被入侵”的起点就是忘了改默认账号，或者把初始化逻辑留在运行时，每次部署又偷偷插一个管理员。

## 二、密码、JWT 与会话撤销

### 密码哈希

新密码使用 **PBKDF2-HMAC-SHA256，100,000 次迭代，16 字节随机盐**，存储格式带算法和参数，便于以后升级迭代次数：

```text
pbkdf2_sha256$100000$<base64-salt>$<base64-derived-key>
```

校验时解析迭代次数并限制上限（防止被篡改的哈希拖慢 Worker），派生后用恒定时间比较。旧的无盐 SHA-256 哈希只兼容一次：登录成功立即用新算法重写数据库，之后旧格式不再有入口。

### JWT 不只看签名

JWT 用 HS256，密钥从 Worker secret 读取，长度不足 32 字符直接启动失败——**fail closed**，宁可 500 也不要用临时随机密钥签发。签名里带 `jti`，同时把 `jti`、`user_id`、过期时间写进 D1 的 `sessions` 表。每次鉴权不仅验签名，还检查会话是否存在、是否过期、是否属于该用户。

这样做的价值是：退出登录可以调用 `POST /api/logout` 删除会话记录，旧 token 立即失效；改密码、重置密码、删除账号时同步清理该用户的所有会话。只验签名的 JWT 做不到真正的“退出即失效”，只能等过期。

### 防重放与同源

所有 `POST`、`PUT`、`DELETE` 请求必须带 `X-Timestamp` 和 `X-Nonce`（缺失返回 400）。服务端检查时间戳与当前时间相差不超过 5 分钟，再把 nonce 写入 `nonces` 表，主键冲突就判定为重放。过期 nonce 通过索引定期清理，插入时 1% 概率顺手清一次。

跨域方面，移除了通配 CORS 响应头。对带 `Origin` 的写请求，只允许 `BASE_URL` 的同源地址，其余返回 403。API 响应统一加 `Cache-Control: no-store`、`X-Content-Type-Options: nosniff`、`X-Frame-Options: DENY` 和 `Referrer-Policy`。

## 三、D1 限流：把刷接口的成本抬高

在 Worker 免费套餐下，限流用 D1 的固定窗口表实现：key 先做 SHA-256 哈希再入库，避免把原文 IP 和邮箱明文持久化；记录 `count` 和 `expires_at`，超限返回 429 并带 `Retry-After`。当前策略大致如下：

| 动作 | 维度与阈值 |
|---|---|
| 登录 | 30 次 / 5 分钟 / IP；10 次 / 5 分钟 / 邮箱 |
| 注册 | 5 次 / 小时 / IP |
| 发帖 | 20 次 / 10 分钟 / 用户 |
| 评论 | 60 次 / 10 分钟 / 用户 |
| 上传 | 60 次 / 小时 / 用户 |
| 编辑 | 60 次 / 10 分钟 / 用户 |
| 修改密码 | 10 次 / 15 分钟 / 用户；20 次 / 15 分钟 / IP |

实现上是一个 `checkRateLimit(env, rawKey, limit, windowSeconds)` 函数，先查当前窗口计数，没有或已过期就重置为 1，达到上限则返回剩余等待秒数，否则加一。要注意这里有一个可用性取舍：D1 查询异常时当前实现会记日志并放行，避免数据库抖动导致整站不可用；如果风险更高，可以改成失败关闭，并配合监控告警。

限流键都带动作前缀（`login:ip:`、`post:user:`），不同动作互不挤占窗口。窗口过期清理同样是概率触发，避免每次请求都做一次额外删除。

## 四、Turnstile：按需启用的验证码

Turnstile 采用“**配置齐全才启用**”的策略：数据库设置 `turnstile_enabled=1`，同时 Worker 里存在 `TURNSTILE_SITE_KEY` 和 `TURNSTILE_SECRET_KEY`，三个条件都满足时才校验；否则直接放行，本地开发和未配置环境不会被卡死。`/api/config` 会把 `turnstile_enabled` 和站点 key 返回给前端，前端只在启用时加载组件并把 token 放进请求体的 `cf-turnstile-response` 字段。

服务端校验逻辑很短：

```ts
async function verifyTurnstile(token: string, ip: string, secretKey: string) {
  const body = new FormData();
  body.append('secret', secretKey);
  body.append('response', token);
  body.append('remoteip', ip);

  const res = await fetch('https://challenges.cloudflare.com/turnstile/v0/siteverify', {
    method: 'POST',
    body,
  });
  const out = await res.json();
  return out.success === true;
}
```

接入时注意：

- **密钥只放 Worker secret**：`wrangler secret put TURNSTILE_SECRET_KEY` / `TURNSTILE_SITE_KEY`（或通过 CI secrets 同步），不要写进 `wrangler.jsonc` 的 `vars` 和仓库；
- **无 token 直接拒绝**：启用状态下 `cf-turnstile-response` 缺失返回 403，不要把空 token 发给 siteverify 碰运气；
- **token 一次性且有有效期**：Cloudflare 的 Turnstile token 默认约 5 分钟有效、只能验证一次，前端提交失败后要重置组件拿新 token；
- **CSP 要放行验证码域名**：`script-src`、`connect-src`、`frame-src` 需要允许 `https://challenges.cloudflare.com`，否则前端组件加载不出来，表现为“配置了启用但用户永远过不去”；
- **远程校验必须走服务端**：secret 绝不下发到浏览器，`remoteip` 用 Cloudflare 传来的客户端 IP。

站点的 CSP 写在 `static/_headers`，最终随静态资源一起发布，核心是 `default-src 'self'`、`frame-ancestors 'none'`、`object-src 'none'`、`base-uri 'self'`，脚本只允许同源和 Turnstile。静态资源、API 响应和 R2 图片各有各的响应头，不要拿一份头配置套所有路径。

## 五、其他容易漏的点

1. **上传拒绝 SVG**，只接受位图格式并限制 2 MB；R2 读取时如果 Content-Type 不在白名单内，降级成 `application/octet-stream` 并加 `sandbox` CSP。
2. **公开用户接口不回传邮箱**；删除未认证的测试邮件接口；管理员不能删除自己或最后一个管理员。
3. **错误信息不回显内部异常**：统一 `handleError` 返回通用文案，细节写 `console.error`，不把堆栈或 SQL 错误发给客户端。
4. **前端 Markdown 渲染要消毒**：`marked` 之后过 DOMPurify，禁止 `style`、`form`、`iframe` 等标签；评论用 React 文本节点渲染，不拼 HTML。
5. **localStorage 里的 Bearer token 仍有 XSS 风险**：这是上游设计，目前靠 CSP、DOMPurify、nonce 和服务端会话撤销降低影响；更彻底的做法是迁移到 `HttpOnly; SameSite` Cookie，但需要同时改前端鉴权读取和后端签发逻辑，属于后续改造项。

## 六、验收清单

- [ ] 默认管理员凭据登录返回 401，仓库中不存在可用默认密码；
- [ ] 未配置 `JWT_SECRET` 或长度不足 32 时服务返回 500，而不是降级签发；
- [ ] 缺少 `X-Timestamp`/`X-Nonce` 的写请求返回 400，重复 nonce 被拒绝；
- [ ] 跨源 `Origin` 的写请求返回 403，响应中无通配 CORS 头；
- [ ] 连续登录、发帖超过阈值返回 429 且带 `Retry-After`；
- [ ] 退出登录后旧 token 再访问受保护接口返回 401；
- [ ] 启用 Turnstile 后，不带 token 返回 403，带有效 token 可完成登录/注册；
- [ ] CSP 包含 `challenges.cloudflare.com` 白名单，页面加载无 CSP 报错；
- [ ] 上传 SVG 返回 400，图片读取带 `nosniff` 和沙箱 CSP；
- [ ] 公开接口不返回邮箱、内部异常信息不透出。

安全加固没有一劳永逸，但把认证、限流、输入边界和响应头这几层做扎实，至少不会因为一个默认密码或一个无限流的接口被拖垮。相关阅读：[把文档站和论坛搬上 Workers Static Assets](/posts/workers-static-assets-deep-dive/)。
