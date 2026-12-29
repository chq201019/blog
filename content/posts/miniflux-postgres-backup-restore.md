---
title: "自建 Miniflux 的备份方案：pg_dump、快照轮转与恢复演练"
date: 2026-12-29T16:30:00+08:00
description: "不要直接拷贝运行中的 PGDATA：用 pg_dump 管道压缩、退出码校验、七日轮转和临时库恢复演练，把订阅与阅读状态真正备份下来。"
categories: ["技术"]
tags: ["Docker","PostgreSQL","Miniflux","备份"]
---

我用 Miniflux 订阅了两百多个源，最怕丢的不是应用镜像，而是 PostgreSQL 里的**订阅列表、已读状态、收藏和抓取历史**——这些数据没有地方重新下载，丢了就是几年的阅读记录归零。之前我的备份脚本只覆盖了几个小项目的配置文件，数据库这一块一直空着；后来补了一套快照流程，但第一次实测发现全量压缩后有一百五十多 MB，每天上传要几分钟，于是又把它做成了默认不同步、按需启用的目标，并认真跑了一次恢复演练。

这篇记录这套备份链路的设计、代码和验收方法。定时调度部分见[systemd 服务和定时器托管备份任务](/posts/systemd-timer-r2-backup/)。

## 一、为什么不能直接拷贝 PGDATA

Miniflux 和 PostgreSQL 分别跑在容器里，数据库卷看起来就是一个目录，最省事的做法似乎是 `tar` 一下数据目录。但运行中的 PostgreSQL 一直在写数据页和 WAL，直接复制目录很可能拿到一个**时间点不一致**的快照：表和索引对不上，恢复时启动报错，或者更糟——能启动但静默丢了几行。

正确做法分两类：

- **PostgreSQL**：用 `pg_dump` 生成逻辑一致性快照，输出纯 SQL 文本，跨小版本恢复友好；
- **SQLite**：用 SQLite 的在线备份 API（`sqlite3.Connection.backup()`）或 `VACUUM INTO`，同样不要直接复制正在写入的数据库文件。

逻辑备份的代价是速度和体积：本文里 Miniflux 的库导出后压缩仍有一百五十 MB 左右，`xz -1` 要花几分钟 CPU。这是可以接受的，因为它换来的是可验证、可恢复的备份。

## 二、快照脚本的关键设计

Miniflux 官方镜像使用 PostgreSQL，容器名和库名可以按实际部署调整，下文用 `miniflux-db`、用户 `miniflux`、数据库 `miniflux` 作为示例。快照流程用 Python 编排，核心是三条管道：

```bash
docker exec miniflux-db pg_dump \
  -U miniflux -d miniflux --no-owner --no-privileges \
  | xz -1 > snapshots/miniflux-db/miniflux-YYYYMMDD.sql.xz.tmp
```

实际脚本里不能只写这一行，至少还要处理四件事：

1. **同时检查两个进程的退出码**。管道默认只看最后一个命令的状态，`pg_dump` 失败可能被 `xz` 的成功掩盖。Python 里分别 `wait()` 两个子进程，任何一个非零都抛错。
2. **限制管道缓冲和错误输出**。子进程的标准错误不要混进 SQL 文件，否则压缩出来的内容无法恢复。
3. **原子落盘**。先写 `.tmp`，校验通过后 `chmod 600`，再 `os.replace()` 成正式文件名；失败时清理临时文件。
4. **最小体积与轮转**。空文件或小于 1 KB 视为失败；每个目标只保留最近 7 份（`sorted(glob(...))[:-KEEP]` 删除最旧的），避免磁盘被历史快照撑满。

一个精简过的实现如下，省略了日志函数：

```python
import glob, os, subprocess

def snapshot_postgres(out_dir, stamp, keep=7):
    os.makedirs(out_dir, exist_ok=True)
    dst = os.path.join(out_dir, f"miniflux-{stamp}.sql.xz")
    tmp = dst + ".tmp"
    pg = subprocess.Popen(
        ["docker", "exec", "miniflux-db", "pg_dump",
         "-U", "miniflux", "-d", "miniflux",
         "--no-owner", "--no-privileges"],
        stdout=subprocess.PIPE,
    )
    with open(tmp, "wb") as fh:
        xz = subprocess.Popen(["xz", "-1"], stdin=pg.stdout, stdout=fh)
        pg.stdout.close()
        rc_xz = xz.wait()
        rc_pg = pg.wait()

    if rc_pg != 0 or rc_xz != 0 or os.path.getsize(tmp) < 1024:
        os.remove(tmp)
        raise RuntimeError(f"pg_dump rc={rc_pg}, xz rc={rc_xz}")

    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)
    for old in sorted(glob.glob(os.path.join(out_dir, "miniflux-*.sql.xz")))[:-keep]:
        os.remove(old)
    return dst
```

注意 `docker exec` 里的 `pg_dump` 会读取容器内已有的连接配置或环境变量，不要把数据库密码写进命令行参数——命令行参数在进程列表里可见。应用容器和数据库容器使用的账号、库名在部署时固定好，脚本里只出现非敏感的名称。

## 三、恢复才是验收的开始

只生成文件不算备份完成，至少要在一个临时数据库里恢复一次，确认结构和数据都在。下面用同一个 PostgreSQL 容器做演练，**不要直接覆盖生产库**：

```bash
DUMP=snapshots/miniflux-db/miniflux-20261227.sql.xz

# 1. 先验证压缩包完整
xz -t "$DUMP"

# 2. 建一个临时库
docker exec miniflux-db createdb -U miniflux miniflux_restore

# 3. 导入，遇到 SQL 错误立即停止
xz -dc "$DUMP" | docker exec -i miniflux-db \
  psql -v ON_ERROR_STOP=1 -U miniflux -d miniflux_restore

# 4. 核对关键表与行数
docker exec miniflux-db psql -U miniflux -d miniflux_restore \
  -c "SELECT count(*) AS entries FROM entries;" \
  -c "SELECT count(*) AS feeds FROM feeds;"

# 5. 清理临时库
docker exec miniflux-db dropdb -U miniflux miniflux_restore
```

如果确实需要把生产库回滚到某天的备份，顺序是：先停掉 Miniflux 应用容器（避免恢复期间继续写入），确认当前库有额外备份，再在维护窗口里重建或清空目标库并导入，最后启动应用并验证首页、订阅数、已读状态和抓取任务。不要在应用运行中直接往生产库灌 SQL。

## 四、快照之外还要做什么

- **上传与轮转**：本地保留最近 7 份，云端按天归档；上传前记录 SHA-256 和文件大小到 `latest.json`，恢复前可以核对。备份内容包含订阅源地址，部分私有源 URL 可能自带 token，因此对象存储桶必须保持私有，不能绑定公开域名。
- **与其他目标解耦**：Miniflux 大快照被配置为 `enabled=false`，定时任务只生成小项目的快照和备份；确认能接受每天几分钟 CPU 与上传耗时后，再单独打开并手动跑一次 `--target`。这样不会因为一个大目标失败拖垮整次备份。
- **失败可见**：每个目标独立 try/except，一个目标失败不影响其他目标，最终进程返回非零，并在 systemd 的 `ExecMainStatus` 中体现；否则“每天都有日志”很容易掩盖部分目标一直失败。
- **权限控制**：快照文件 `0600`，备份目录 `0700`，凭据只从环境变量或受限文件读取，脚本和日志都不打印密码与 token。

## 五、常见坑

1. **以为压缩后很小**：文本 SQL 压缩率取决于数据，本文的库压缩后仍有约 150 MB；先用 `--dry-run` 或手动跑一次看清楚体积和耗时，再决定是否每天上传。
2. **`pipefail` 缺失**：shell 里写 `pg_dump | xz` 必须开 `set -o pipefail`，或者像上面的 Python 一样分别检查两个退出码。
3. **磁盘先满**：快照是原子落盘没错，但临时文件也会占空间；保留份数、磁盘告警和压缩比都要纳入容量规划。
4. **恢复进错库**：演练时新建临时库并加 `ON_ERROR_STOP=1`；生产恢复前确认 `DATABASE_URL` 指向的库名，避免误连到测试库。
5. **忘了测试应用层**：SQL 能导入不代表 Miniflux 能正常跑，恢复后至少验证登录、订阅列表、已读状态和下一次抓取。

## 六、验收清单

- [ ] 快照文件存在，大小大于阈值，权限为 `600`；
- [ ] `xz -t` 通过，解压后的 SQL 不含报错文本；
- [ ] 恢复演练成功导入临时库，`entries`、`feeds` 等关键表行数与源库同量级；
- [ ] 恢复后的 Miniflux 能启动、登录、看到订阅和已读状态；
- [ ] 本地只保留最近 7 份，云端归档带 SHA-256，能从对象存储取回并校验；
- [ ] 快照/上传失败会在日志和 systemd 退出状态里体现；
- [ ] 备份桶保持私有，日志、脚本和提交里没有数据库密码或令牌。

备份真正值钱的地方不是“每天有个文件”，而是“出事那天敢直接恢复”。把恢复演练固定成上线检查项，这套方案才算闭环。相关阅读：[用 GitHub Actions 把 RSSHub 变成静态 RSS 源](/posts/static-rss-github-actions/)。
