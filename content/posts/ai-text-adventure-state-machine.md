---
title: "给 AI 文字冒险加一层确定性：渡劫模拟器的状态机与 JSON 兜底"
date: 2026-12-29T17:00:00+08:00
description: "用 Python 标准库写一个 AI 文字冒险后端：把模型输出当不可信输入，做 JSON 提取、数值钳制、状态结算、原子持久化与并发限流。"
categories: ["技术"]
tags: ["AI","Python","状态机","后端"]
---

做完“赛博签筒”之后，我又写了一个叫《电子天庭 · 渡劫模拟器》的小游戏：玩家从练气期一路修炼到渡劫期，每回合选择一个行动，由模型现场生成剧情、三个选项和数值变化，最后按“道行”登上排行榜。听起来只是套一个聊天接口，真正写起来才发现难点全在**模型输出不可信**：它可能返回 Markdown 代码块包着的 JSON、缺字段、把气血写成 -999、给一个背包里根本没有的法宝，甚至直接超时。

如果把模型返回的内容直接当成游戏状态，玩家一回合就能“改”出一个不存在的道具，或者因为一次 JSON 解析失败卡死存档。所以我的做法是：**叙事交给模型，规则和状态由后端确定性地接管**。这篇记录这套后端的状态机、校验和降级设计。AI 协作方法可参考[我的 AI 编程工作流](/posts/ai-coding-review-workflow/)。

## 一、整体结构

后端是单个 Python 文件，只依赖标准库，用 `ThreadingHTTPServer` 监听 `127.0.0.1:<port>`，由 nginx 把 `/tribulation/api/` 反转到这个端口。主要接口：

| 方法与路径 | 作用 |
|---|---|
| `GET /health` | 健康检查，返回服务名和本地时间 |
| `GET /leaderboard` | 前 20 名排行榜与今日/累计开局数 |
| `POST /start` | 创建会话、生成开局剧情 |
| `POST /act` | 提交行动，生成下一回合并结算 |
| `POST /resume` | 按会话 ID 取回当前状态 |

会话结构里有 `realmIdx`（境界下标）、`progress`（修为进度）、`hp`、`mp`、`items`、`turns`、`bonus`、`status`（`playing` / `dead` / `ascended`）、最近 8 条历史等。境界一共 9 档，进度满 100 自动突破，同时回血回蓝并加奖励分；气血归零判死亡，渡劫期满进度判飞升。状态机很小，但每次迁移都只接受“经过校验的数值”。

## 二、把模型输出当不可信输入

调用模型时要求它只输出 JSON，并给了严格的字段和范围说明。但提示词不是契约，后端仍要做四层清洗：

### 1. 提取 JSON

模型经常把 JSON 塞进 ```json 代码块，或者前后加一句“以下是结果”。`extract_json()` 先去掉代码围栏，再截取第一个 `{` 到最后一个 `}`，先直接 `json.loads`，失败后再尝试去掉尾随逗号。过程如下：

```python
import json, re

def extract_json(text: str):
    if not text:
        return None
    s = text.strip()
    s = re.sub(r"^```(?:json)?\s*", "", s)
    s = re.sub(r"\s*```$", "", s)
    i, j = s.find("{"), s.rfind("}")
    if i < 0 or j <= i:
        return None
    frag = s[i:j + 1]
    try:
        return json.loads(frag)
    except Exception:
        pass
    try:
        return json.loads(re.sub(r",\s*([}\]])", r"\1", frag))
    except Exception:
        return None
```

### 2. 字段归一化与钳制

`normalize_turn()` 不信任任何数值：`hp` 限制在 -28～20，`mp` 限制在 -25～18，`progress` 限制在 0～25，`score` 限制在 -5～10；`story` 去 Markdown 标记、压缩空白并截断到 300 字，少于 20 字直接判为无效；选项不足 3 个时用内置默认选项补齐。物品字段更严格：

```python
# 移除只能针对背包里已有的物品
remove_raw = clean_text(eff.get("remove"), 16)
remove = next((it for it in items if remove_raw and (remove_raw == it or remove_raw in it or it in remove_raw)), "")

# 新物品不能和移除项同名，也不能重复
add_raw = clean_text(eff.get("item"), 16)
add = add_raw if 1 < len(add_raw) <= 12 and add_raw != remove and add_raw not in items else ""

effects = {
    "hp": clamp_int(eff.get("hp"), -28, 20),
    "mp": clamp_int(eff.get("mp"), -25, 18),
    "progress": clamp_int(eff.get("progress"), 0, 25, default=4),
    "score": clamp_int(eff.get("score"), -5, 10),
    "item": add,
    "remove": remove,
}
```

这样一来，模型最多只能“描述”一个离谱的结果，真正落到状态上的增量永远在规则范围内。

### 3. 模型降级链

生成一回合时按模型列表依次尝试：同一个模型失败后会再试一次，然后切换到备用模型；每轮都做超时控制。全部失败时使用内置的兜底场景（按回合数轮换），并标记 `fallback: true`、`model: "offline-fallback"`。这样模型网关抖动时游戏不会直接报错退出，玩家最多看到一段“没那么灵动”的剧情，状态机继续正常运行。

为了不让一个慢请求拖垮整个服务，模型调用外面还有 `Semaphore(6)` 做并发闸门，等不到槽位的请求返回 429 和排队提示；每个 IP 对 `/start` 限制 8 次/10 分钟、对 `/act` 限制 100 次/10 分钟，防止脚本刷爆模型额度。

## 三、状态结算与持久化

`apply_turn()` 是唯一的结算入口：先记录结算前状态，再把基础修为（开局 12，普通回合 24）与模型给的额外感悟相加，钳制气血灵力，更新法宝囊（最多 8 件，满了丢弃最早的一件），然后循环处理突破：

```python
while sess["progress"] >= 100 and sess["realmIdx"] < REALM_MAX and sess["hp"] > 0:
    sess["progress"] -= 100
    sess["realmIdx"] += 1
    sess["hp"] = min(MAX_HP, sess["hp"] + 18)
    sess["mp"] = min(MAX_MP, sess["mp"] + 20)
    sess["bonus"] += 20
```

死亡或飞升只结算一次，由 `recorded` 标记防止重复上榜。道行公式是确定的：`境界 × 1200 + 进度 × 8 + bonus + 法宝数 × 25 - 回合数 × 12`，最低为 0。排行榜保留前 60 条，对外只返回前 20 条；每日开局数保留最近 14 天，排行榜文件缺失或损坏时回退到内置种子榜。

持久化有两个关键点：

- **原子写**：会话写 `sessions.json`、榜单写 `leaderboard.json`，都是先写 `.tmp` 再 `os.replace()`，避免进程在写一半时被杀导致文件损坏；
- **锁只保护内存与文件，不保护模型调用**：`/act` 先在 `_state_lock` 下复制一份会话，释放锁后调用模型，结算后再进锁写回；榜单和限流各有自己的锁。这样慢模型请求不会阻塞其他玩家读排行榜。

会话在加载时按 24 小时 TTL 过滤，过期会话不会恢复。这里也有一个当前实现的限制：同一会话如果同时发出两个 `/act` 请求，后写回的状态可能覆盖先写回的；前端的做法是提交期间禁用按钮，后端后续可以加版本号或会话级锁做乐观并发控制。

## 四、几个实战坑

1. **JSON 里的数字是字符串**：模型偶尔返回 `"hp": "-5"`，用 `int(round(float(v)))` 做转换并捕获异常，比直接 `int()` 稳。
2. **选项里混入 dict**：有的模型把选项写成 `{"label": "..."}`，归一化时兼容 `label`、`text`、`action` 三种键。
3. **提示词要求“不要写 ending”**：结局由后端状态判定，模型只负责叙事；否则模型会提前宣布飞升或把玩家写死，和数值不一致。
4. **锁里不能做慢操作**：最开始我把模型调用放进了状态锁，结果一个超时请求会把所有玩家卡住；拆成“锁内复制、锁外生成、锁内合并”后才顺畅。
5. **文件权限与输入上限**：请求体限制 8 KB，名字限制 12 字并过滤尖括号引号等字符，行动限制 80 字；游戏数据文件不对公网暴露，只通过 API 读取。

## 五、验收清单

- [ ] `/health` 返回 200 和正确服务名；
- [ ] 模型返回非法 JSON 或超时时，自动切换备用模型，最终落到兜底剧本且状态正常推进；
- [ ] 超范围数值被钳制，尝试移除不存在的法宝不会生效，重复获得同名法宝会被忽略；
- [ ] 进度跨过 100 自动突破，气血归零或渡劫期满后状态变为 `dead` / `ascended`，且只上榜一次；
- [ ] 排行榜按道行降序，只返回前 20，文件重启后可恢复；
- [ ] 同一 IP 超过限制返回 429，并发请求有上限且不互相阻塞；
- [ ] 会话 24 小时过期后 `/resume` 返回 404；
- [ ] 写入使用临时文件 + `os.replace`，异常中断后 JSON 仍可解析。

这类小游戏的核心不是“让模型自由发挥”，而是把模型放在一个**可校验、可降级、可回滚**的盒子里。盒子越确定，模型偶发的精彩才越安全。相关阅读：[从零写一个 3D 光线投射迷宫](/posts/raycasting-maze-core-breach/)。
