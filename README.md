# 陈的博客（blog.chennet.dpdns.org）

一个简洁、响应式、中文优先的个人博客，使用 [Hugo](https://gohugo.io/) 生成静态页面，并部署到 **Cloudflare Workers Static Assets**。

- 线上地址：<https://blog.chennet.dpdns.org/>
- 仓库地址：<https://github.com/chq201019/blog>

## 特性

- 自写轻量模板，不依赖第三方主题、npm 依赖、外部字体或 CDN
- 响应式布局，桌面端与移动端均可顺畅阅读
- 浅色 / 深色主题切换（跟随系统偏好，记忆到 `localStorage`）
- 首页文章列表、文章详情、标签、分类、归档、关于页
- RSS（`/index.xml`）、`sitemap.xml`、`robots.txt`、自定义 404
- 基于 Hugo Chroma 的代码高亮（构建期生成，无运行时 JS 依赖）
- 基础 SEO：canonical、description、Open Graph、Twitter Card、JSON-LD

## 目录结构

```text
.
├── .github/workflows/deploy.yml   # GitHub Actions：构建并部署
├── content/
│   ├── about.md                   # 关于页
│   ├── archive.md                 # 归档页
│   ├── posts/                     # 文章（Markdown）
│   ├── tags/_index.md             # 标签页标题与简介
│   └── categories/_index.md       # 分类页标题与简介
├── layouts/
│   ├── baseof.html                # 页面骨架
│   ├── home.html                  # 首页
│   ├── page.html                  # 文章 / 普通页面
│   ├── section.html               # 栏目列表
│   ├── taxonomy.html              # 标签、分类总览
│   ├── term.html                  # 单个标签 / 分类
│   ├── archive.html               # 归档
│   ├── 404.html                   # 404 页面
│   ├── *.rss.xml                  # RSS 模板
│   └── _partials/                 # head、导航、页脚、文章卡片等
├── static/
│   ├── css/style.css              # 站点样式
│   ├── css/chroma.css             # 代码高亮样式（Chroma 生成）
│   ├── js/theme.js                # 主题切换
│   ├── favicon.svg
│   ├── robots.txt
│   └── _headers                   # Cloudflare 响应头配置
├── scripts/deploy.sh              # 本地一键构建 + 部署
├── hugo.toml                      # Hugo 配置
└── wrangler.jsonc                 # Cloudflare Workers 配置
```

## 本地开发

环境要求：Hugo `0.172.2`（普通版即可，无需 extended）。

```bash
# 本地预览（含草稿）
hugo server -D --bind 127.0.0.1 --port 1313

# 仅构建
hugo --gc --minify --cleanDestinationDir
```

构建产物位于 `public/`（已加入 `.gitignore`，不提交到仓库）。

## 写新文章

在 `content/posts/` 下新建 Markdown 文件：

```markdown
---
title: "文章标题"
date: 2026-12-29T10:00:00+08:00
description: "一句话摘要，用于列表和 SEO。"
categories: ["技术"]
tags: ["Hugo", "运维"]
---

正文内容……
```

保存并提交推送后，GitHub Actions 会自动构建并部署。

## 部署

### 方式一：GitHub Actions（推荐）

推送到 `main` 分支（或在 Actions 页面手动触发 `Build and Deploy Blog`）即可。工作流会：

1. 安装固定版本的 Hugo（`0.172.2`）；
2. 执行 `hugo --gc --minify --cleanDestinationDir`；
3. 使用固定版本的 Wrangler（`4.177.0`）执行 `wrangler deploy`。

仓库需要在 **Settings → Secrets and variables → Actions** 中配置两个 Secret：

| Secret 名称 | 说明 |
|---|---|
| `CLOUDFLARE_API_TOKEN` | 具备 Workers 编辑权限的 Cloudflare API Token |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare Account ID |

工作流中的 `actions/checkout`、`actions/setup-node` 均固定到 commit SHA；Hugo 与 Wrangler 版本固定，避免上游变动导致构建漂移。

### 方式二：本地脚本部署

```bash
export CLOUDFLARE_API_TOKEN="..."      # 具备 Workers 权限的 API Token
export CLOUDFLARE_ACCOUNT_ID="..."
./scripts/deploy.sh
```

脚本会依次构建并部署。若本机已登录 wrangler 或 Token 位于 `/root/.secrets/cloudflare-api-token`，也可以直接运行：

```bash
CLOUDFLARE_ACCOUNT_ID="..." ./scripts/deploy.sh
```

> 凭据只从环境变量或受限文件读取，不写入仓库、脚本或构建产物。

## Cloudflare 配置说明

`wrangler.jsonc` 的关键配置：

```jsonc
{
  "name": "blog-chennet",
  "compatibility_date": "2026-12-28",
  "workers_dev": true,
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

- `custom_domain: true`：由 Cloudflare 自动托管 `blog.chennet.dpdns.org` 的 DNS 与 HTTPS 证书；
- `html_handling: "auto-trailing-slash"`：目录地址自动补斜杠，如 `/posts/`；
- `not_found_handling: "404-page"`：不存在的路径返回 `404.html` 内容，HTTP 状态码为 404；
- 安全响应头与静态资源缓存策略在 `static/_headers` 中配置。

RSS 地址：<https://blog.chennet.dpdns.org/index.xml>

## 验证清单

- `/` 返回 200，带 `cf-ray` 响应头；
- 文章页、标签页、分类页、归档页、关于页正常；
- `/index.xml`、`/sitemap.xml`、`/robots.txt` 正常；
- 任意不存在路径返回 404 并展示自定义 404 页面；
- `_headers` 中的安全头与缓存头生效；
- 移动端视口下 CSS/JS 正常加载，无横向溢出。

## 说明

- 仓库不包含任何密钥、Token、Cookie 或内部凭据；
- 文章示例中的技术记录已做脱敏处理，不包含服务器地址与内部路径。
