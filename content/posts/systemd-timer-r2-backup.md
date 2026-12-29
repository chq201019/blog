---
title: "用 systemd 服务和定时器托管备份任务：一次「定时器丢了」的排查"
date: 2026-12-29T16:20:00+08:00
description: "从发现每日备份停止更新说起，讲清 oneshot 服务、OnCalendar 定时器、Persistent 补跑、失败隔离和验收命令，附完整单元文件。"
categories: ["技术"]
tags: ["Linux","systemd","运维","备份"]
---

有一次核对对象存储里的备份，我发现一个奇怪的现象：云端每天凌晨都有新对象，看起来一切正常；但本机生成的数据库快照却停在了十几天前。继续查下去，`README` 里明明写着有每天的定时器，`systemctl status` 却提示单元不存在，root 的 crontab 里也没有对应条目。云端那些对象是更早之前留下的历史文件，**定时任务其实已经丢了很久**，只是没人注意到。

这次排查之后，我把备份任务重新用 systemd service + timer 托管，并把“怎么确认它真的会再跑”写进了验收清单。这篇记录单元文件的设计和几个容易踩的细节；备份内容本身见[自建 Miniflux 的备份与恢复](/posts/miniflux-postgres-backup-restore/)。

## 零、怎么确认定时器“真的存在”

发现快照停更后，我按下面顺序确认，避免被“云端还有文件”误导：

```bash
systemctl list-timers --all --no-pager | grep -E 'r2-backup|NEXT' || true
ls -l /etc/systemd/system/r2-backup.* 2>/dev/null || true
systemctl status r2-backup.timer --no-pager
ls -lt snapshots/*/ | head -20
```

结果很直接：单元文件不存在，`list-timers` 里没有条目，本机快照最新的时间是十几天前；而对象存储里那些文件是更早之前上传的历史对象，只是保留策略还没清到它们。由此判断，大概率是服务器迁移或整理目录时只拷走了脚本和配置文件，没把 `/etc/systemd/system` 下的单元文件带过来，也没有重新 `enable`。**“有脚本”和“有调度”是两件事**，云端存在对象也不能证明昨天跑过任务，必须看 `LAST` 触发时间和快照时间戳。

## 一、为什么用 service + timer，而不是直接写 crontab

不是 cron 不能用，而是 systemd 定时器在这类任务上有几个实际好处：

- 单元文件是声明式的，`systemctl status` / `journalctl` 能直接看到上次运行时间、退出码和日志；
- `Persistent=true` 能在关机或休眠错过触发点后补跑；
- 可以声明依赖（等网络和 Docker 就绪）、设置资源优先级（`Nice`、IO 调度类）；
- 支持 `RandomizedDelaySec` 打散整点任务，避免多台机器同一秒打上游。

代价是配置比一行 cron 长，且需要理解 `service` 和 `timer` 是**两个独立单元**：timer 负责计时并触发 service，service 负责真正执行任务；只启用 timer 就够了，不要手动 enable 一次性 service。

## 二、单元文件怎么写

备份任务是一个跑完就退出的批处理，所以 service 用 `Type=oneshot`。下面是我实际使用的结构，`ExecStartPre` 前加 `-` 表示这一步失败不阻断后面的主命令；也可以去掉 `-`，让快照失败时直接判定整次运行失败。本文保留“生成快照失败但其他目标继续备份”的行为，最后再看主脚本退出码。

```ini
# /etc/systemd/system/r2-backup.service
[Unit]
Description=Backup project state and database snapshots to Cloudflare R2
After=network-online.target docker.service
Wants=network-online.target docker.service

[Service]
Type=oneshot
ExecStartPre=-/bin/sh -c '/usr/bin/python3 /opt/r2-backup/pre_snapshot.py >> /var/log/r2-backup.log 2>&1'
ExecStart=/usr/bin/python3 /opt/r2-backup/backup.py
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7

[Install]
WantedBy=multi-user.target
```

定时器单独一个文件：

```ini
# /etc/systemd/system/r2-backup.timer
[Unit]
Description=Daily r2-backup at 04:20

[Timer]
OnCalendar=*-*-* 04:20:00
RandomizedDelaySec=10min
Persistent=true
Unit=r2-backup.service

[Install]
WantedBy=timers.target
```

几个字段的含义：

| 配置 | 作用 |
|---|---|
| `ExecStartPre` | 主脚本前先跑数据库快照；前缀 `-` 表示忽略非零退出码 |
| `Type=oneshot` | 进程退出即任务结束，适合备份这类短任务 |
| `After=` / `Wants=` | 等网络和 Docker 服务启动；`Wants` 是弱依赖，不阻止启动 |
| `Nice` / `IOScheduling*` | 降低 CPU 和磁盘调度优先级，避免备份拖慢线上服务 |
| `OnCalendar` | 按本机时区解释，这里是每天 04:20 |
| `RandomizedDelaySec` | 在计划时间上随机延迟最多 10 分钟 |
| `Persistent=true` | 如果到点机器没开，开机后补跑一次 |
| `Unit=` | 指定触发哪个 service，默认同名 |

## 三、安装、触发与排查命令

写好单元文件后按顺序执行：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now r2-backup.timer

systemctl is-enabled r2-backup.timer     # enabled
systemctl is-active r2-backup.timer      # active
systemctl list-timers r2-backup.timer --no-pager
systemd-analyze calendar '*-*-* 04:20:00'
systemd-analyze verify r2-backup.service r2-backup.timer
```

`list-timers` 里要确认 `NEXT` 和 `LEFT` 是合理的下一个触发时间；如果 `NEXT` 是 `n/a`，通常是 timer 没启用或 `OnCalendar` 写错了。第一次上线建议手动触发一次完整任务，而不是干等第二天凌晨：

```bash
sudo systemctl start r2-backup.service
systemctl status r2-backup.service --no-pager
journalctl -u r2-backup.service -n 100 --no-pager
```

如果脚本自己把日志追加到了文件，例如 `/var/log/r2-backup.log`，同时用 `journalctl` 查退出信息和 `tail -n 50 /var/log/r2-backup.log` 看业务日志。任务失败时先看 `ExecMainStatus`，再定位是快照步骤、打包步骤还是上传步骤。

除了看 `list-timers`，还可以直接查询 timer 的属性，确认下一次触发时间戳和上次触发结果：

```bash
systemctl show r2-backup.timer \
  -p NextElapseUSecRealtime -p LastTriggerUSec -p Unit -p ActiveState
systemctl show r2-backup.service -p ExecMainStatus -p Result -p ExecMainExitTimestamp
```

`NextElapseUSecRealtime` 是实际的下一次墙钟时间（已经计入随机延迟），`LastTriggerUSec` 是最近一次触发时间。排查“到底跑没跑”时，这两个字段比翻日志更快。另外，`systemd-analyze calendar '*-*-* 04:20:00'` 会打印归一化后的表达式和下一次触发时间，写完表达式先验证再启用，能避免时间字段写错却直到第二天才发现。

如果任务需要按“上次执行结束时间”间隔调度（例如每 6 小时一次、从上一次跑完开始算），可以用 `OnUnitActiveSec=6h` 配合 `OnBootSec`；像备份这种希望固定在凌晨窗口跑的任务，`OnCalendar` 更直观。两者不要混着写一堆互相覆盖的触发条件，先把需求分成“固定时刻”还是“固定间隔”再选。

## 四、常见坑

1. **只写了 timer，没 enable**：`daemon-reload` 只是让 systemd 重新读取文件，真正创建触发关系的是 `enable --now`。`Persistent=true` 也只对已启用的 timer 生效。
2. **systemd 的 PATH 很短**：单元里不要依赖交互式 shell 的别名、`~` 或环境变量。用绝对路径调用解释器和脚本；需要环境变量时用 `EnvironmentFile=` 指向权限 600 的文件，并且不要让命令把值打到日志里。
3. **依赖不够硬**：`After=` 只决定顺序，不代表依赖存在；`Wants=` 是弱依赖，`Requires=` 才是强依赖。备份脚本在 Docker 容器没起来时会 `docker exec` 失败，所以我把 `docker.service` 放进了 `Wants` 和 `After`，同时在脚本里检查容器存在，失败目标单独记录。
4. **时区问题**：`OnCalendar` 默认按系统时区运行。服务器时区和业务时区不一致时，用 `timedatectl` 确认，不要凭印象算“凌晨四点”。
5. **随机延迟叠加误判**：`RandomizedDelaySec=10min` 意味着实际触发在 04:20～04:30 之间，监控告警不要把 04:21 还没跑当成故障。
6. **日志无限增长**：追加到普通文件时要有 logrotate 或定期清理策略；用 journald 则配置 `SystemMaxUse` 之类的上限。
7. **手动 start 不会改变 timer 的下次时间**：`systemctl start r2-backup.service` 只跑这一次，timer 的下一次计划时间保持不变。

## 五、验收清单

- [ ] `systemctl is-enabled r2-backup.timer` 返回 `enabled`，`is-active` 返回 `active`；
- [ ] `systemctl list-timers r2-backup.timer` 能看到 `NEXT` 在未来 24 小时内，且落在随机延迟窗口内；
- [ ] `systemd-analyze verify` 没有单元语法错误；
- [ ] 手动 `systemctl start r2-backup.service` 退出码为 0，日志里能看到快照生成和上传成功记录；
- [ ] 人为制造一个目标路径不存在，确认其他目标仍完成，失败信息能在日志和退出码中体现；
- [ ] 用 `systemctl show r2-backup.service -p ExecMainStatus -p Result` 核对最近一次结果；
- [ ] 过了首个触发点后再次 `list-timers`，确认 `LAST` 已更新；
- [ ] 检查日志与单元文件权限，没有回显任何密钥或令牌。

定时任务最容易骗人的地方，是“配置写过”不等于“现在还在跑”。把单元文件、触发时间和最近一次退出码都纳入验收，才算真正托管住了。相关阅读：[RSSHub 迁到 GitHub Actions 之后](/posts/rsshub-to-github-actions-retrospective/)。
