---
title: "用 GitHub Actions 把 RSSHub 变成静态 RSS 源"
date: 2026-12-27T20:00:00+08:00
description: "下线本地 RSSHub 容器，用 GitHub Actions 定时抓取并提交静态 XML，让 RSS 阅读器继续稳定订阅。"
categories: ["技术"]
tags: ["RSS", "GitHub Actions", "自动化", "运维"]
---

我平时用 Miniflux 订阅了不少资讯源，其中几十个来自自建的 RSSHub。RSSHub 很好用，但常驻容器要占用几百 MB 内存，路由偶尔还会被目标站点限流。于是做了一个小改造：**把 RSSHub 从常驻服务变成 GitHub Actions 里的定时任务，把结果固化成静态 XML**。

## 思路

整体流程很直接：

1. GitHub Actions 每隔 30 分钟启动一次；
2. runner 里临时拉起 RSSHub 容器；
3. 用 Python 脚本并发抓取需要的路由；
4. 只有抓取成功且 XML 可解析、条目数大于 0 时才覆盖旧文件；
5. 有变化时自动提交并推送到仓库；
6. Miniflux 里的订阅地址改成 `raw.githubusercontent.com` 上的静态 XML。

本地不再常驻 RSSHub，内存立刻省下约 300–400 MB，维护成本也低了很多。

## 目录结构

```text
.
├── .github/workflows/fetch.yml
├── mapping.json            # 路由 → 稳定 slug 的映射
├── scripts/
│   ├── build_mapping.py
│   └── fetch_feeds.py
├── feeds/
│   └── <slug>.xml
├── status.json             # 每个源最近一次抓取状态
└── SUMMARY.md
```

`mapping.json` 很关键：路由里经常带有中文或百分号编码，如果直接拿路径当文件名会不稳定，所以统一映射为固定的英文 slug，例如：

```json
{
  "feeds/36kr-newsflashes.xml": "/36kr/newsflashes",
  "feeds/21caijing-channel-redian.xml": "/21caijing/channel/%E7%83%AD%E7%82%B9"
}
```

## 抓取脚本的容错

`fetch_feeds.py` 里有几条规则让整个过程更稳：

- 并发抓取，但控制并发数，避免把容器和上游打满；
- 每个路由单独设置超时；
- 只接受 HTTP 200、可以解析、并且至少有一条内容的 feed；
- 抓取失败时**保留旧文件**，在 `status.json` 里标成 `kept_previous: true`；
- 只有 feed 内容或状态字段变化时才提交，避免产生无意义的时间戳提交；
- 每次运行另外生成一份 `run-report.json` 作为 Actions artifact 保存。

这样即便某个源临时返回 503，也不会把已有订阅内容清空。

## 工作流文件

核心配置可以精简成下面这样，重点是定时触发、串行执行和最小权限：

```yaml
name: Fetch feeds

on:
  schedule:
    - cron: "*/30 * * * *"
  workflow_dispatch:

permissions:
  contents: write

concurrency:
  group: fetch-feeds
  cancel-in-progress: false

jobs:
  fetch:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Start RSSHub
        run: |
          docker run -d --name rsshub -p 127.0.0.1:1200:1200 diygod/rsshub:latest
      - name: Fetch
        run: python3 scripts/fetch_feeds.py
      - name: Commit changes
        run: |
          git config user.name "github-actions[bot]"
          git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
          git add feeds status.json SUMMARY.md
          git diff --cached --quiet || (git commit -m "Update feeds" && git push)
```

实际使用时我把镜像版本和 Actions 版本都尽量固定，减少上游变更带来的不确定性。

## 切换 Miniflux 订阅地址

静态文件推上去后，Miniflux 里的源地址可以改成：

```text
https://raw.githubusercontent.com/<owner>/<repo>/main/feeds/<slug>.xml
```

切换时我写了一个小脚本，通过 Miniflux API 逐条更新 `feed_url` 并强制刷新：先拿两个源做试点，确认能正常解析、新条目持续进入，再批量处理剩下的源。最后核对：

- 旧的 RSSHub URL 数量为 0；
- 所有静态源都能解析，错误数为 0；
- 原来有解析错误的源数量明显下降；
- 导出的 OPML 中只包含新的静态地址。

## 踩过的坑

- **首次冷启动很慢**：个别路由第一次访问需要 100 秒左右，所以先在本机预热跑一遍，生成种子文件再提交；
- **上游 503 不是脚本 bug**：遇到持续 503 的源，保留旧数据比反复失败更有价值；
- **避免循环提交**：如果每次运行都更新时间戳，仓库会产生大量无意义 commit，只比较内容和关键状态字段即可；
- **GitHub Actions 调度有延迟**：`*/30` 只是“大约每 30 分钟”，对时效性要求极高的源不适合这种方式。

## 小结

不是所有 RSSHub 都需要 7×24 小时常驻。对于更新频率适中、数量有限的订阅源，用定时任务生成静态 XML，再交给 GitHub 托管，是一个成本很低、也足够稳定的方案。
