---
title: "Docker 默认网桥的 DNS 坑：能 ping 通 IP，却解析不了服务名"
date: 2026-12-29T09:40:00+08:00
description: "从一次容器迁移后服务名失效说起，讲清 Docker 默认 bridge 与自定义网络的 DNS 差异、排查命令和几种修复方式。"
categories: ["技术"]
tags: ["Docker","网络","DNS","排障"]
---

“容器明明能出网，为什么解析不了另一个容器的名字？”这个问题我遇到过不止一次，每次都是在容器被重建、迁移或者换 Compose 项目之后。它看起来像 DNS 服务坏了，实际上大多数时候只是**两个容器不在同一个启用内嵌 DNS 的网络里**。

下面把这次排障过程整理出来，包括原理、命令和几种修复方案。

## 现象：IP 能通，名字不通

故障发生在一次服务整理之后。网关容器访问上游时返回名称解析错误，但在网关容器里直接访问上游的 IP 是通的：

```bash
docker exec -it new-api sh

# 出网正常
curl -sI https://example.com | head -n 1

# 名字解析失败
getent hosts qoder-proxy
# 无输出，或 curl 报 Could not resolve host

# 换成容器 IP 就能连
curl -s http://<upstream-ip>:<port>/health
```

能通 IP 说明路由和防火墙没大问题，问题集中在名字解析。

## 根因：默认 bridge 不提供容器名 DNS

Docker 里有两种常见的 bridge 网络，行为差别很大：

| 特性 | 默认 `bridge` | 用户自定义 bridge |
|---|---|---|
| 容器间按 IP 通信 | 可以 | 可以 |
| 按容器名 / 服务名解析 | **不可以**（除非用已过时的 `--link`） | 可以 |
| 容器内 `/etc/resolv.conf` | 宿主机 DNS | `127.0.0.11` 内嵌 DNS |
| 自动隔离 | 所有容器共享一个 | 每个网络独立 |
| Compose 默认行为 | 不适用 | 会创建 `<项目名>_default` |

默认 `bridge` 是 Docker 很早的设计，容器之间只靠 IP 通信；后来 Compose 和 Swarm 引入了自定义网络与内嵌 DNS，才支持服务发现。问题是：**如果一个容器用 `docker run` 启动，另一个用 Compose 启动，它们大概率不在同一个网络里。**

我这次的情况正是如此：上游容器 `qoder-proxy`、`trae-cn-relay` 挂在旧的 `relay-net` 上，而网关在整理过程中被重新创建到了默认 `bridge`。从网关容器里看，`/etc/resolv.conf` 指向的是宿主机 DNS，自然不会知道 `qoder-proxy` 是谁。另外，`workbuddy-proxy` 是宿主机上的 systemd 服务，不是 Docker 容器，不走这套容器 DNS；容器访问它只能通过宿主机转发器。

## 一分钟定位

按下面几条命令走，基本能确认问题在哪：

```bash
# 1. 看容器挂了哪些网络
docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' <容器名>

# 2. 看容器内 DNS 配置
docker exec <容器名> cat /etc/resolv.conf

# 3. 在容器内直接验证解析
docker exec <容器名> getent hosts <目标容器名>
docker exec <容器名> nslookup <目标容器名> 127.0.0.11

# 4. 看目标容器在哪个网络、IP 是多少
docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}} {{end}}' <目标容器名>
```

如果第 1 步发现两个容器没有任何共同网络，结论就很明确了；如果共同网络存在但第 2 步的 DNS 不是 `127.0.0.11`，也可能是容器没有正确加入自定义网络。

## 修复方案

### 方案一：统一接入一个固定的自定义网络

这是我最推荐的做法，适合有多个 Compose 项目或手动 `docker run` 容器的场景。

```bash
# 只创建一次，之后一直复用
docker network create relay-net

# 把需要互访的容器接进来
docker network connect relay-net new-api
docker network connect relay-net qoder-proxy
docker network connect relay-net trae-cn-relay
```

`docker network connect` 可以在线执行，不需要重建容器。接上之后，容器内 `/etc/resolv.conf` 会出现 `127.0.0.11`，按容器名即可解析。

Compose 项目里把它声明为外部网络：

```yaml
services:
  new-api:
    image: example/new-api
    networks:
      - relay-net

  qoder-proxy:
    image: example/qoder-proxy
    networks:
      - relay-net

networks:
  relay-net:
    external: true
```

`workbuddy-proxy` 是宿主机上的 systemd 服务，不是容器，不能写进 Compose 或 `docker network connect`；容器访问它要走宿主机转发器（见方案三）。

注意 `external: true` 很重要。如果不写，Compose 会创建一个带项目前缀的新网络，而且执行 `docker compose down` 时可能把网络一并删除，导致下次启动后网络 ID 变化、其它手动接入的容器又掉线。

### 方案二：合并 Compose 项目

如果所有服务本来就在同一个 Compose 文件里，直接用默认网络即可，Compose 会自动创建 `<project>_default` 自定义网络，服务名就是 DNS 名。不要给每个服务单独写 `network_mode: bridge`，那会退回默认网桥，反而失去服务发现。

### 方案三：容器访问宿主机上的回环服务

还有一种“解析不通”是伪问题：服务（比如宿主机上的 `workbuddy-proxy`）只监听在宿主机的 `127.0.0.1:<port>`，它并不是 Docker 容器，容器里无论怎么解析都访问不到，`docker inspect` / `docker network connect` 也无从下手。此时应该解决的是**容器到宿主机**的路径，而不是 DNS：

- 让服务监听 `0.0.0.0`，容器通过 `docker0` 网关地址访问，但要确认防火墙不会把端口暴露到公网；
- 使用 `network_mode: host` 共享宿主机网络，简单但隔离性差；
- 在宿主机上写一个只绑定网桥网关地址的转发器，转到 `127.0.0.1` 端口。

我通常选第三种，尤其是服务本身持有密钥、不适合监听所有网卡的时候。具体实现见上一篇[《自建 AI 中转站排障实录》](/posts/ai-relay-troubleshooting/)。

## 几个容易忽略的细节

1. **`--link` 不建议再用**：它属于遗留功能，只支持单向解析，容器重建后关系容易断，维护起来很痛苦。
2. **`container_name` 不等于 DNS**：在默认 bridge 上设置了容器名也解析不了，必须用自定义网络。
3. **自定义网络里的别名**：Compose 会给服务加网络别名，同一个服务在多个网络里可以有不同的可达名称，排查时用 `docker network inspect` 看最清楚。
4. **重建容器后才生效**：修改 Compose 网络配置需要 `docker compose up -d` 重建相关容器；只用 `restart` 不会应用新网络。
5. **不要盲目改宿主机 `/etc/resolv.conf`**：容器内嵌 DNS 在 `127.0.0.11`，上游转发配置由 Docker 管理；改宿主机文件既解决不了服务名解析，还可能影响宿主机自身。
6. **DNS 通不代表端口通**：`getent hosts` 只能证明名字解析成功，后面还要用 `curl -v http://服务名:端口/` 验证端口监听和防火墙。

## 小结

Docker 的 DNS 并不神秘：

- 默认 `bridge`：只保证容器能出网，不保证容器之间按名字互访；
- 用户自定义网络：每个网络一个内嵌 DNS，同一个网络里的容器才能按名字解析；
- 跨项目互访：用一个固定的 external 网络，别依赖 Compose 自动生成的临时网络。

把这三句话记住，下次再遇到“ping 得通 IP、解析不了名字”，大概五分钟就能定位。
