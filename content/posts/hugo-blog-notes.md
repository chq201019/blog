---
title: "学习笔记：用 Hugo 搭一个零依赖的轻量博客"
date: 2026-12-28T11:00:00+08:00
description: "不装主题、不引入外部字体和 CDN，只写几份模板和一份 CSS，就得到一个响应式 Hugo 博客。"
categories: ["笔记"]
tags: ["Hugo", "前端", "学习笔记"]
---

这次搭博客刻意没有使用第三方主题，也没有引入 npm 依赖和外链字体。原因很简单：我想要一个自己完全看得懂、以后想改哪里就改哪里的站点。事实证明，Hugo 自带的能力已经足够。

## 最小目录结构

一个能用的 Hugo 站点只需要这些：

```text
blog-site/
├── hugo.toml
├── content/
│   ├── about.md
│   ├── archive.md
│   └── posts/
│       └── welcome.md
├── layouts/
│   ├── baseof.html
│   ├── home.html
│   ├── page.html
│   ├── section.html
│   ├── taxonomy.html
│   ├── term.html
│   ├── archive.html
│   ├── 404.html
│   ├── _partials/
│   └── _markup/
└── static/
    ├── css/
    ├── js/
    └── favicon.svg
```

Hugo 新版本把模板查找规则简化了很多：`home.html` 对应首页，`section.html` 对应栏目页，`page.html` 对应普通页面和文章，`taxonomy.html` 对应标签总览，`term.html` 对应单个标签页，`404.html` 则是错误页。局部模板放在 `layouts/_partials/`。

## 暗色模式不用引入框架

只需要三样东西：

1. 一份定义 CSS 变量的样式表，`[data-theme="dark"]` 下覆盖颜色；
2. 在 `<head>` 里放一段同步执行的小脚本，读取 `localStorage` 或系统偏好并设置 `data-theme`，避免页面闪烁；
3. 一个切换按钮，点击时更新属性并写回 `localStorage`。

```javascript
(function () {
  var root = document.documentElement;
  var saved = localStorage.getItem('theme');
  var theme = saved || (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');
  root.setAttribute('data-theme', theme);
})();
```

全部加起来不到 30 行，不需要任何依赖。

## 排版上的几个取舍

中文博客和英文博客的排版需求不太一样，我做了这些调整：

- 正文字号 16px，行高 1.75，段间距留足；
- 内容区最大宽度控制在 720–760px，一行大约 35–45 个汉字，阅读不累；
- 字体使用系统字体栈，优先 `PingFang SC`、`Microsoft YaHei`、`Noto Sans CJK SC`；
- 链接、引用、表格、代码块都单独调过间距；
- 移动端把导航和卡片内边距收紧，保证小屏可读。

## 代码高亮

Hugo 内置 Chroma，不需要 JavaScript 高亮库。配置里打开 class 输出：

```toml
[markup.highlight]
  noClasses = false
  style = "github-dark"
```

然后用一条命令生成样式表：

```bash
hugo gen chromastyles --style=github-dark > static/css/chroma.css
```

页面里只需要在 `<head>` 引入这份 CSS，构建时 Hugo 就会把代码块渲染成带语法高亮的 HTML。

## 自动化检查

发布前我会做这几步：

```bash
hugo --gc --minify --cleanDestinationDir
```

然后本地起一个预览服务看看效果：

```bash
hugo server -D --bind 127.0.0.1 --port 1313
```

文章多了以后，还可以在 CI 里加链接检查、HTML 校验，不过对个人博客来说，**先保持构建简单、发布稳定**，比堆工具更重要。

## 下一步

这个博客之后会继续补齐搜索、阅读进度和更细的归档，但核心原则不会变：页面要快、内容要好读、维护要省心。如果你也想搭一个自己的博客，不妨从 Hugo 官方文档和一份最简单的模板开始。
