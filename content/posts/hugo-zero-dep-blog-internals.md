---
title: "零依赖 Hugo 博客的里子：模板、分页、代码高亮与发布校验"
date: 2026-12-29T13:10:00+08:00
description: "承接上篇搭建笔记，拆解这个博客的具体实现：模板查找、手写分页与归档、RSS、Chroma 高亮、SEO 片段和 Actions 发布门禁。"
categories: ["技术"]
tags: ["Hugo","博客","前端","部署"]
---

上一篇[学习笔记](/posts/hugo-blog-notes/)讲了为什么用 Hugo 和不装主题，这篇补上“里面到底怎么写的”。这个博客上了几篇文章之后，我又把模板、分页、RSS 和发布流程过了一遍，把能踩的坑基本踩平了。

## 内容与模板的对应关系

Hugo 的模板查找规则在 0.146 之后简化了不少，这个站点实际用到的对应关系如下：

| 输出 | 模板 | 说明 |
|---|---|---|
| 首页 | `layouts/home.html` | 站点介绍 + 最新文章分页 |
| 文章列表 | `layouts/section.html` | `/posts/` |
| 文章与普通页 | `layouts/page.html` | `/posts/xxx/`、`/about/` |
| 标签/分类总览 | `layouts/taxonomy.html` | `/tags/`、`/categories/` |
| 单个标签/分类 | `layouts/term.html` | `/tags/hugo/` |
| 归档 | `layouts/archive.html` | 通过 front matter 指定 `layout: "archive"` |
| 404 | `layouts/404.html` | Cloudflare 上返回 404 状态码 |

公共部分放在 `layouts/baseof.html` 和 `layouts/_partials/`。文章卡片、分页条、head、页头、页脚各一个 partial，改样式时不用在多个页面里找。

文章 front matter 保持固定字段：

```yaml
---
title: "文章标题"
date: 2026-12-29T10:00:00+08:00
description: "一句话摘要，用于列表和 SEO。"
categories: ["技术"]
tags: ["Hugo", "博客"]
---
```

`date` 一定带 `+08:00` 时区；虽然 `hugo.toml` 里设了 `timeZone = "Asia/Shanghai"`，省略时区时会按这个站点时区解析而不是 UTC，但显式写出偏移量可以避免换环境或改配置时日期归档发生漂移。

## 手写分页与归档

分页不用装插件，Hugo 内置的 `.Paginate` 就够了：

```go-html-template
{{- $posts := where site.RegularPages "Section" "posts" -}}
{{- $paginator := .Paginate $posts -}}
{{- range $paginator.Pages }}
  {{ partial "post-card.html" . }}
{{- end }}
{{ partial "pagination.html" . }}
```

`hugo.toml` 里设了 `pagerSize = 8`，首页和文章列表共用分页逻辑。文章多了以后，每页 8 篇大概一年翻两页，节奏刚好。

归档页使用 `GroupByDate "2006"`：

```go-html-template
{{- range $posts.GroupByDate "2006" }}
<section class="archive-year">
  <h2>{{ .Key }} <span class="archive-count">{{ len .Pages }} 篇</span></h2>
  <ul class="archive-list">
    {{- range .Pages }}
    <li>
      <time datetime="{{ .Date.Format "2006-01-02" }}">{{ .Date.Format "01-02" }}</time>
      <a href="{{ .RelPermalink }}">{{ .Title }}</a>
    </li>
    {{- end }}
  </ul>
</section>
{{- end }}
```

归档模板通过 `archive.md` 的 `layout` 字段挂载，不额外占一个自定义输出格式。年份分组、计数、日期格式都由模板控制，不用改内容文件。

## RSS 与 SEO

RSS 模板放在 `layouts/*.rss.xml`，输出首页、文章列表、标签和分类的 feed。模板里 `description` 只输出摘要，不含正文 HTML；页脚只放一个 `/index.xml` 入口，阅读器订阅摘要并跳转原文即可。

SEO 部分集中在 `_partials/head.html`：

- `canonical` 指向文章永久地址；
- `description` 优先用 front matter 的摘要；
- Open Graph 与 Twitter Card 提供标题、描述和类型；
- 文章页额外输出 `BlogPosting` 的 JSON-LD。

这些都是一段模板拼出来的，不依赖任何外部服务。加上 `static/_headers` 配置的安全响应头和静态资源缓存，一个静态博客的“基础设施”就齐了。

## 代码高亮与主题切换

Chroma 在构建期把代码块渲染成 HTML，主题样式是提前生成的：

```bash
hugo gen chromastyles --style=github-dark > static/css/chroma.css
```

配置里保持：

```toml
[markup.highlight]
  noClasses = false
  style = "github-dark"
```

`noClasses = false` 才会把颜色写成 class，而不是内联样式，这样一份 CSS 就能管全站代码块，页面体积也小。

深浅色主题的切换分两部分。第一段脚本放在 `<head>` 里同步执行，避免刷新时先白后黑：

```javascript
(function () {
  var root = document.documentElement;
  var saved = localStorage.getItem('theme');
  var theme = saved || (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');
  root.setAttribute('data-theme', theme);
})();
```

第二段是页头的切换按钮，点击时翻转 `data-theme` 并写回 `localStorage`。CSS 里所有颜色都用变量，暗色主题只覆盖变量值，组件样式不用写第二套。

## 构建与发布门禁

本地构建命令：

```bash
hugo --gc --minify --cleanDestinationDir
```

GitHub Actions 里多做了几件事：

1. Hugo 固定为 `0.172.2`，从 GitHub Release 下载安装；
2. checkout 和 setup-node 两个 Action 固定到 commit SHA，不跟随浮动标签；
3. Wrangler 固定为 `4.177.0`，用 `npx --yes` 调用；
4. 构建后检查 `index.html`、`404.html`、`index.xml`、`sitemap.xml` 是否存在；
5. 部署到 Cloudflare Workers Static Assets。

密钥只放在仓库 Secrets 里，工作流只读仓库内容。第一次搭的时候我犯过一个顺序错误：仓库刚创建就 push，Actions 先跑起来，但 Secrets 还没设置，部署步骤自然失败；补上 Secret 后手动触发一次就成功了。**先配 Secrets，再推首个触发部署的提交**，能少看一条红色记录。

## 发布前的站内链接检查

文章多了以后，最容易出现的是改 slug 或改链接导致的死链。Hugo 的 `--printPathWarnings` 能提示一部分，但不如直接扫构建产物可靠。我用一小段 Python 遍历 `public/` 里的 HTML，抽 `href` 和 `src`，对站内路径逐个找对应文件：

```python
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

root = Path("public").resolve()

class Links(HTMLParser):
    def handle_starttag(self, tag, attrs):
        for k, v in attrs:
            if k in ("href", "src") and v:
                yield_links.append(v)

bad = []
for page in root.rglob("*.html"):
    yield_links = []
    p = Links()
    p.feed(page.read_text(encoding="utf-8", errors="ignore"))
    for raw in yield_links:
        if raw.startswith(("#", "mailto:", "http://", "https://", "data:", "javascript:")):
            continue
        path = unquote(urlsplit(raw).path)
        target = root / path.lstrip("/")
        candidates = [target, target / "index.html", target.with_suffix(".html")]
        if not any(c.is_file() for c in candidates):
            bad.append((str(page.relative_to(root)), raw))

for page, raw in bad[:20]:
    print(f"{page} -> {raw}")
print(f"missing={len(bad)}")
```

中文标签路径要做 `unquote`，目录链接要尝试补 `index.html`，这俩是误报的主要来源。再加上用 `ElementTree` 解析 `index.xml` 和 `sitemap.xml`，确认 XML 合法，基本就能保证每次发布不带明显回归。

## 几个写文章时容易忽略的细节

**文件名就是永久链接。** `content/posts/foo.md` 会生成 `/posts/foo/`，文章发布后再改文件名，所有外部链接和 RSS 历史都会失效。所以新建文件前先想好英文 slug，标题以后想改随时能改，slug 尽量不动。

**摘要优先手写。** 列表卡片和 `<meta name="description">` 都会优先读取 front matter 里的 `description`，没写才截取正文。手写一句话摘要能让首页更整齐，也避免摘要里出现半截代码或 Markdown 符号。我一般控制在 40 到 60 个汉字，说清楚这篇文章解决什么问题。

**日期按发布时间排开。** 同一天发多篇时，`date` 要带具体时分秒，否则首页和归档的顺序可能和预期不一致。RSS 也按日期倒序输出，时间写清楚对阅读器更友好。

**中文标签链接会经过百分号编码。** 浏览器地址栏里看到 `/tags/%E8%BF%90%E7%BB%B4/` 是正常现象，Hugo 生成页面时会自动处理。站内互链直接写文章的绝对路径，比如 `/posts/foo/`，不要手写编码后的标签路径，也不要在 Markdown 里漏掉结尾斜杠。

**草稿只在本地预览出现。** front matter 加 `draft: true` 后，普通的 `hugo` 构建不会输出这篇，只有 `hugo server -D` 能看到。发布前记得删掉或改成 `false`，否则会出现“本地看得到、线上 404”的尴尬。

**首页和关于页保持简短。** 首页只有站点介绍和最新文章列表，关于页说明作者和内容方向，具体技术细节都放在文章里。这样新增文章不需要频繁改模板，只要 front matter 写对，列表、归档、标签和 RSS 会自动更新。

## 还没做但可以以后做

- 站内搜索：现在文章数量还少，暂时不值得引入索引文件，等超过三十篇再考虑 Pagefind；
- 阅读进度条和目录：可以用少量原生 JS，但先保证正文阅读体验；
- 评论：个人博客我更倾向于 RSS 和邮件交流，不急着上评论区。

零依赖不代表功能少，而是每个功能都知道它为什么存在、由哪几行代码实现。以后想加什么，心里有底。
