---
title: "把文档站和论坛搬上 Workers Static Assets：语义、回源与发布代次"
date: 2026-12-29T10:50:00+08:00
description: "两个真实站点的迁移复盘：纯静态与 Worker 混合两种模式，nginx 语义对齐、后台回源防环、发布失败回滚和边缘代次同步。"
categories: ["技术"]
tags: ["Cloudflare","边缘计算","静态站点","部署"]
---

之前写过一篇[静态站迁到 Cloudflare 边缘的概览](/posts/edge-static-migration/)，这次把另外两个站点——一个 600 多篇文档的学习站和一个带后台 API 的小论坛——迁到 Workers Static Assets 的过程补全。两站形态不同，踩到的坑也不一样，正好放在一起对照。

## 两种接入模式

Workers Static Assets 不是只有“把目录传上去”一种用法。这次两个站点分别用了两种模式：

| 模式 | 适用场景 | 关键配置 |
|---|---|---|
| 纯静态资源 | 博客、纯内容站 | 只配 `assets.directory`，不写 Worker 脚本 |
| Worker + Assets | 既有静态页又有接口/回源 | 配 `assets.binding` 与 `run_worker_first` |

纯静态模式最简单，上传后由边缘直接返回文件；混合模式里，`run_worker_first: true` 会让所有请求先进入 Worker，而 `run_worker_first` 写成路径数组（如 `["/api/*", "/admin/*"]`）时，只有命中的路径先进入 Worker，其余请求仍然直接命中静态资源，不消耗 Worker 调用。

### 纯静态：博客的配置

```jsonc
{
  "name": "blog-chennet",
  "compatibility_date": "2026-12-28",
  "routes": [
    { "pattern": "blog.chennet.dpdns.org", "custom_domain": true }
  ],
  "assets": {
    "directory": "./public",
    "html_handling": "auto-trailing-slash",
    "not_found_handling": "404-page"
  }
}
```

这套配置对应 Hugo 的输出习惯：目录地址 `/posts/welcome/` 返回 `posts/welcome/index.html`，不存在页面返回自定义 404 内容且 HTTP 状态码为 404。

### 混合：文档站要保留 nginx 语义

学习站原来由 nginx 提供，访问约定包括：

- `/docs/foo` 无斜杠目录要 301 到 `/docs/foo/`，并保留查询参数；
- `/docs/foo/index.html` 直接访问应返回 200，而不是被重定向；
- 文本响应尽量带 `charset=utf-8`；
- `/admin/*` 走后端管理服务，其余走静态资源。

如果直接把 `assets.directory` 挂上去并开启默认的 `auto-trailing-slash`，无斜杠地址会变成 307，`/index.html` 也会被规范化跳转，和原行为不一致。所以这里把 `html_handling` 和 `not_found_handling` 都设为 `"none"`，由 Worker 自己定义规则：

```jsonc
{
  "name": "study-wiki",
  "assets": {
    "directory": "<deploy-root>",
    "binding": "ASSETS",
    "html_handling": "none",
    "not_found_handling": "none",
    "run_worker_first": true
  }
}
```

这里用 `true` 是因为文档站需要由 Worker 统一接管所有路径；如果只想拦截少数接口或后台路径，应改用路径数组，例如 `run_worker_first: ["/api/*", "/admin/*"]`，未命中的路径会直接由静态资源处理。

Worker 里按顺序处理：

1. 请求路径是 `/` 时取 `/index.html`；
2. 以 `/` 结尾的目录路径，尝试取 `<path>index.html`；
3. 无斜杠路径如果存在同名目录的 `index.html`，返回 301 到带斜杠地址；
4. `/admin` 开头的请求单独回源；
5. 其余交给 `env.ASSETS.fetch(request)`，取不到就返回 `404.html` 的内容和 404 状态码。

这里有一个取舍：规则全自己写，控制力最强，但也意味着每一条都要测试。迁移后我逐项比对了首页、文档页、无斜杠跳转、`/index.html`、404、`sitemap.xml`、静态资源和后台路径，并用哈希确认边缘返回内容与源站一致。

## 后台回源：不要回环到自己的域名

文档站保留了 `/admin` 管理后台。它需要读宿主机文件，不能直接搬进 Worker。做法是：

- Worker 收到 `/admin/xxx`，去掉 `/admin` 前缀，转发到**另一个只走源站的子域名**，比如 `ingest.example.com`；
- 用 `redirect: "manual"` 保留后端的 302，不自动跟随；
- 不原样透传 `Cookie`、`Authorization` 等敏感请求头，后台认证所需凭据只在受信任的回源域名上显式处理；
- POST 请求体直接流式转发；
- 不要回源到站点自己的域名，否则请求会再次进入 Worker，形成回环。

一个最小化的转发逻辑大致是这样：

```js
async function proxyAdmin(request, env, url) {
  const base = new URL(env.ADMIN_ORIGIN);
  const target = new URL(base.origin);
  target.pathname = url.pathname.replace(/^\/admin/, "") || "/";
  target.search = url.search;
  if (target.pathname.startsWith("//") || target.origin !== base.origin) {
    return new Response("Bad admin path", { status: 400 });
  }

  const headers = new Headers(request.headers);
  headers.delete("host");
  headers.delete("cookie");
  headers.delete("authorization");
  headers.delete("cf-connecting-ip");

  const init = {
    method: request.method,
    headers,
    redirect: "manual",
  };
  if (!["GET", "HEAD"].includes(request.method)) {
    init.body = request.body;
  }
  return fetch(target.toString(), init);
}
```

几个细节：不要沿用客户端传来的 `Host`，删除后由运行时按目标 URL 自动设置，也不要原样转发 `Cookie`、`Authorization` 等敏感头；`new URL` 的路径通过 `target.pathname` 赋值并校验 `origin`，避免协议相对路径跳出白名单；不要在 Worker 里缓存后台响应；`ADMIN_ORIGIN` 建议用环境变量或配置注入，不写死在代码里。

## 论坛的坑：重写路径撞上静态资源规范化

小论坛用单 Worker + Static Assets：页面由静态资源直接提供，`/api/*`、`/r2/*` 和帖子跳转进入 Worker，`/posts/:id` 由 Worker 302 到 `/post?id=:id`。

部署后遇到一个循环重定向：访问 `/post` 一直在 `/post` 和 `/post/` 之间打转。原因是 Worker 把 `/post` 重写为 `/post.html` 去取资源，而 Static Assets 开启了默认的 `auto-trailing-slash`，看到 `/post.html` 后又规范化跳回 `/post`，再次进入 Worker，循环往复。

教训是：**只要 Worker 里做了“无扩展名路径 → .html”的映射，就要确认静态资源的 `html_handling` 不会把它再跳回去**。解决办法有两种：把相关路径从 `run_worker_first` 里拿掉，让静态资源按自己的规则处理；或者像文档站一样设置 `html_handling: "none"`，由 Worker 完全接管。论坛最终选择前者，只让 `/api/*`、`/r2/*`、`/posts/*`、`/post/*` 这些真正需要 Worker 的路径先进入 Worker。

## 发布可靠性：备份、回滚与代次

静态站最难接受的不是报错，而是“发布到一半失败，线上半新半旧”。文档站原来的发布脚本是移动目录 + reload nginx，迁到边缘后多了一步异步上传。我把它改成了两段式：

### 第一段：源站发布，失败自动回滚

1. 把新构建放到临时目录，保留上一版 `www.old`；
2. 预压缩、`nginx -t`、reload；
3. 本地自检首页返回 200；
4. 全部成功后，递增一个“期望代次”标记文件（整数，加锁写入并回读校验）；
5. 最后才删除 `www.old`。

任何一步失败，`trap` 会把失败的新构建移到 `www.failed-<时间戳>` 保留现场，再把 `www.old` 恢复回来，返回非零退出码，而且不更新代次。

### 第二段：边缘同步，锁 + 重试

边缘同步脚本读取“期望代次”和“已部署代次”，只有期望更大时才执行上传；成功后记下新的已部署代次，并再检查一次标记，防止上传期间又有新发布。失败则不更新已部署代次，把时间和退出码写入错误文件。

触发用两个 systemd 单元：

- `path` 单元监听标记文件变化，发布后立即触发；
- `timer` 每 60 秒兜底一次，处理漏事件或上次上传失败的情况。

脚本全程用 `flock` 串行，日志权限设为 `0640`，凭据只从环境或受限文件读取，并额外检查日志里没有出现令牌。上线前我用临时目录和假的 `wrangler`、`nginx` 做了演练，覆盖正常发布、预压缩失败、配置校验失败、reload 失败、自检失败、标记写入失败、同步失败后重试、连续发布和并发执行，确认每种情况下的回退和代次都符合预期。

## 迁移检查清单

- 列出原站的所有 URL 语义：斜杠、`index.html`、404、查询参数、跳转；
- 纯静态优先用 `auto-trailing-slash`；要保留特殊语义就用 `html_handling: "none"` 并由 Worker 接管；
- Worker 回源用独立源站域名，保留重定向和请求体，敏感请求头按需白名单处理；
- 检查重写路径与静态资源规范化是否互相打架；
- 发布脚本先备份、失败回滚，再用代次 + 锁 + 定时器同步到边缘；
- 上线后比对关键页面的状态码、内容哈希、缓存头和安全头；
- 保留源站直连回滚路径，等稳定后再决定是否清理。

边缘部署省掉了源站带宽和证书维护，但把复杂度转移到了“发布一致性”上。把回滚和同步做扎实，迁移才算真正完成。
