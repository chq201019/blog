---
title: "用 Cloudflare D1 + R2 搭一个轻量社区：单 Worker 的数据与图片边界"
date: 2026-12-29T16:40:00+08:00
description: "拆解一个小论坛的实际结构：Static Assets 直出页面、Worker 处理 API、D1 存关系数据、R2 存图片，以及迁移、上传路径和孤儿清理的边界。"
categories: ["技术"]
tags: ["Cloudflare","D1","R2","社区"]
---

给自建社区选架构时，我的要求很明确：不想维护常驻服务器，也不想为了一个小论坛上整套容器编排。最后落地的方案是 **单 Worker + Workers Static Assets + D1 + R2**：页面由静态资源直接从边缘返回，`/api/*` 和图片读取进 Worker，关系数据放 D1，用户上传的图片放私有 R2 桶。

项目基于一个开源论坛改写，本文只讲我实际改过和验证过的部分。架构层面的静态资源语义和路由坑在[把文档站和论坛搬上 Workers Static Assets](/posts/workers-static-assets-deep-dive/)里已经写过，这里重点看**数据表、迁移、上传与读取边界**；安全加固另见[给自建论坛补上安全底座](/posts/forum-security-turnstile-hardening/)。

## 一、请求怎么分流

`wrangler.jsonc` 里，静态页面目录是 `public/`，Worker 入口是 `src/index.ts`。真正需要先经过 Worker 的路径用一个数组声明：

```jsonc
{
  "name": "cforum",
  "main": "src/index.ts",
  "assets": {
    "directory": "./public",
    "binding": "ASSETS",
    "html_handling": "auto-trailing-slash",
    "not_found_handling": "none",
    "run_worker_first": ["/api/*", "/r2/*", "/posts/*", "/post/*"]
  },
  "d1_databases": [
    {
      "binding": "cforum_db",
      "database_name": "cforum-db",
      "database_id": "<d1-database-id>",
      "migrations_dir": "migrations"
    }
  ],
  "r2_buckets": [
    { "binding": "BUCKET", "bucket_name": "cforum-images" }
  ],
  "vars": { "BASE_URL": "https://<forum-host>" }
}
```

路由分工是：

| 路径 | 处理者 | 行为 |
|---|---|---|
| `/`、`/login`、`/post` 等页面 | Static Assets | 直接返回 `public/` 下的文件，不消耗 Worker 调用 |
| `/api/*` | Worker | 登录、帖子、评论、上传等 JSON 接口 |
| `/r2/usr/...` | Worker | 从 R2 读取图片并加安全响应头 |
| `/posts/:id`、`/post/:id` | Worker | 302 跳到 `/post?id=:id` 的前端路由 |

这里有一个真实踩过的坑：`/post` 不能放进 `run_worker_first`。Worker 如果把 `/post` 重写成 `/post.html` 去取静态资源，`auto-trailing-slash` 又会把它规范化跳回 `/post`，形成 307 循环。最终只让确实需要 Worker 的前缀进入，页面交给静态资源处理。

## 二、D1 表结构与迁移

D1 是 SQLite 兼容的托管数据库，适合这种读多写少的小社区。初始 schema 只包含必要表和索引，**不包含任何默认用户或默认管理员**：

```sql
CREATE TABLE IF NOT EXISTS users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  email TEXT NOT NULL UNIQUE,
  username TEXT NOT NULL,
  password TEXT NOT NULL,
  role TEXT NOT NULL DEFAULT 'user',
  verified INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS posts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  author_id INTEGER NOT NULL,
  title TEXT NOT NULL,
  content TEXT NOT NULL,
  category_id INTEGER,
  is_pinned INTEGER NOT NULL DEFAULT 0,
  view_count INTEGER NOT NULL DEFAULT 0,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  FOREIGN KEY (author_id) REFERENCES users(id)
);

CREATE TABLE IF NOT EXISTS comments (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  post_id INTEGER NOT NULL,
  parent_id INTEGER,
  author_id INTEGER NOT NULL,
  content TEXT NOT NULL,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS settings (
  key TEXT PRIMARY KEY,
  value TEXT
);

CREATE TABLE IF NOT EXISTS sessions (
  jti TEXT PRIMARY KEY,
  user_id INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS rate_limits (
  key TEXT PRIMARY KEY,
  count INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);

INSERT OR IGNORE INTO settings (key, value) VALUES
  ('turnstile_enabled', '0'),
  ('registration_enabled', '1'),
  ('require_approval', '0');
INSERT OR IGNORE INTO categories (name) VALUES
  ('综合讨论'), ('技术交流'), ('站务公告');
```

另外还有 `likes`、`nonces`、`audit_logs` 以及帖子、评论、会话、`rate_limits` 的过期时间索引。设计上有几个取舍：

- **schema 只由 migrations 管理**。删掉运行时自动建表和自动插入管理员的分支，部署时执行 `wrangler d1 migrations apply cforum-db --remote`，本地和线上走同一份迁移文件。
- **分页必须设上限**。列表接口接收 `limit` 时限制最大值（例如 100），避免一次查询把整张表拉下来。
- **设置项放表里而不是写死在代码里**。开放注册、需要审核、启用验证码都通过 `settings` 表热切换，`/api/config` 把它们暴露给前端。
- **D1 操作全部用预编译语句**。`env.cforum_db.prepare('...').bind(...).first()` / `.all()` / `.run()`，批量更新设置时用 `db.batch(stmts)`。

## 三、迁移、查询与备份的日常操作

D1 的 schema 变更走 migrations 目录，不在 Worker 里偷偷建表。一个典型流程是：

```bash
# 新增迁移文件（会生成 migrations/0002_xxx.sql）
wrangler d1 migrations create cforum-db add_something

# 先看本地待执行列表，再应用到远端
wrangler d1 migrations list cforum-db --local
wrangler d1 migrations apply cforum-db --remote

# 只读排查（不要用来改线上结构）
wrangler d1 execute cforum-db --remote --command \
  "SELECT count(*) AS users FROM users;"

# 导出逻辑备份
wrangler d1 export cforum-db --remote --output /tmp/cforum-db.sql
```

几条纪律：已经应用过的迁移文件不要再改，后续变动新建一个迁移；线上执行前先在本地 D1 跑一遍，确认语句能通过；`d1 export` 的备份可能包含用户邮箱和帖子内容，文件要放在受限目录并纳入备份轮转，不能提交到仓库。

查询侧则尽量把过滤和分页交给 SQL，例如帖子列表带分类、置顶排序和 `LIMIT ? OFFSET ?`，并给 `created_at`、`comment.post_id`、`sessions.user_id` 等常用条件建索引。D1 的查询次数和返回行数有套餐上限，后台统计这类重查询不要在每个页面请求里实时跑，必要时用缓存或离线汇总。批量写设置用 `db.batch()` 一次提交，避免多次往返；但涉及“先查后写”的业务判断仍要放在同一段逻辑里处理唯一约束冲突，不能假设查完到写之间没有并发。

## 四、R2 图片：对象名和路径都由服务端决定

图片不经过公开 bucket 域名，而是通过 Worker 的 `/r2/*` 路由读取，这样同一个站点域下没有额外域名和 CORS 问题，也方便加响应头。上传时服务端控制三件事：

1. **类型白名单**：只接受 `image/jpeg`、`image/png`、`image/gif`、`image/webp`、`image/avif`，拒绝 SVG（SVG 可以内嵌脚本）；
2. **大小限制**：单文件不超过 2 MB，同时检查 `Content-Length` 和实际 `File.size`，提前拦掉过大请求；
3. **对象名随机化**：不信任原始文件名，使用 `<时间戳>-<UUID>.<扩展名>`，key 形如 `usr/<uid>/post/<safe-post-id>/<file>` 或 `usr/<uid>/avatar/<file>`。

读取时再用正则把 key 锁死在一个很窄的范围内：

```ts
if (url.pathname.startsWith('/r2/') && (method === 'GET' || method === 'HEAD')) {
  const bucket = env.BUCKET;
  let key = '';
  try {
    key = decodeURIComponent(url.pathname.slice('/r2/'.length));
  } catch {
    return new Response('Bad Request', { status: 400 });
  }
  if (!/^usr\/\d+\/(?:post\/[A-Za-z0-9_-]{1,32}|avatar)\/[A-Za-z0-9._-]+$/.test(key)) {
    return new Response('Not Found', { status: 404 });
  }

  const object = await bucket.get(key);
  if (!object) return new Response('Not Found', { status: 404 });

  const headers = new Headers();
  object.writeHttpMetadata(headers);
  const type = headers.get('Content-Type') || '';
  if (!/^image\/(?:jpeg|png|gif|webp|avif)$/.test(type)) {
    headers.set('Content-Type', 'application/octet-stream');
  }
  headers.set('X-Content-Type-Options', 'nosniff');
  headers.set('Content-Security-Policy', "default-src 'none'; sandbox");
  headers.set('Cache-Control', 'public, max-age=86400, immutable');
  return new Response(method === 'HEAD' ? null : object.body, { headers });
}
```

这段逻辑解决了几类问题：路径穿越（`..`、编码斜杠）直接 404；非白名单 MIME 降级成二进制下载，不在本站源下当 HTML/SVG 渲染；加 `nosniff` 和沙箱 CSP；配合不可变缓存，图片内容更新靠换 key 实现。删除图片时还要校验对象 key 必须以 `usr/<当前用户id>/` 开头，否则普通用户可能构造别人的图片 URL 来删除他人文件——上游早期版本的所有权判断永远不匹配，等于校验形同虚设，这类 bug 修起来不复杂，但必须写进冒烟测试。

## 五、孤儿图片与运维边界

用户删帖、换头像、删评论时，数据库记录和 R2 对象分属两个系统，没有跨存储事务。因此清理采用“先删记录、再尽力删对象，后台定期分析孤儿”的策略：

- 删除用户/帖子时收集关联的图片 key，逐个调用 `deleteImage`，失败不阻断主流程，只记日志；
- 管理接口扫描 R2 列表，与数据库里的 `posts`、`users.avatar_url`、评论引用比对，报告未引用的对象；
- 清理动作显式执行，先 dry-run 看数量再删，避免误删还没写入数据库的新上传文件。

其他限制也值得提前知道：D1 的查询次数和单次查询大小受套餐约束，高频计数不要每次实时全表扫描；R2 通过 Worker 读取会消耗 Worker 请求额度，图片多的帖子可以后续加分页或边缘缓存；Worker 免费套餐有 CPU 时间限制，PBKDF2 密码哈希 10 万次迭代在低配限额下要实测登录耗时。

## 六、验收清单

- [ ] `wrangler d1 migrations apply cforum-db --remote` 成功，重复执行幂等；
- [ ] 新库中没有默认管理员或默认密码，`users` 表初始为空；
- [ ] 页面路径由静态资源返回，`/api/*` 响应带 `Cache-Control: no-store` 和 `nosniff`；
- [ ] 未登录发帖返回 401，缺少安全头的写请求返回 400；
- [ ] 上传 PNG 成功并通过 `/r2/usr/...` 读取，返回 `image/png` 与 `nosniff`；
- [ ] 上传 SVG 返回 400，非法 R2 路径返回 404；
- [ ] 普通用户无法删除他人图片；删除帖子/用户后关联图片被清理或可由孤儿检查发现；
- [ ] `limit` 超大值被截断，分页结果稳定；
- [ ] 首页、登录、注册、发帖、评论、后台设置等冒烟路径全部通过。

D1 + R2 的组合不追求承载大型社区，但对个人和小团队论坛足够：边界清晰、运维面小，而且每一条路由和每一个对象 key 都可以用几条冒烟测试钉住。相关阅读：[把文档站和论坛搬上 Workers Static Assets](/posts/workers-static-assets-deep-dive/)。
