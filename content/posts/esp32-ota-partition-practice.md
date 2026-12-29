---
title: "ESP32 OTA 实战：分区表、双槽切换与失败回滚"
date: 2026-12-29T16:00:00+08:00
description: "从 4 MB Flash 分区规划讲到 esp_https_ota 三段式下载、启动确认与回滚保护，附校验命令和上线检查清单。"
categories: ["技术"]
tags: ["ESP32","OTA","嵌入式","分区表"]
---

整理 ESP32 学习站那批文档时，我发现 OTA 是最容易被低估的一章：代码复制过去能编译，分区表却还是默认的单 app 布局；或者升级流程能跑通，但设备断电一次就再也起不来。OTA 的难点从来不是“下载一个 bin”，而是**在升级失败、下载中断、新固件有 bug 时，设备仍然能回到一个可用的旧版本**。

这篇把分区规划、三段式升级、启动自检和回滚验证串成一条完整链路。文中代码按 ESP-IDF 的接口编写，分区示例以 4 MB Flash 为例；相关内容在[维护 ESP32 学习站](/posts/esp32-study-site-notes/)时也做过交叉核对。

## 一、先算清楚 Flash 怎么分

ESP32 的 Flash 从 `0x0` 开始是 bootloader 区域，默认分区表放在 `0x8000`，长度上限 `0xC00`，占满一个 4 KB 扇区，所以第一个自定义分区最早只能从 `0x9000` 开始。分区表里有两个容易写错的硬约束：

| 约束 | 要求 | 违反后果 |
|---|---|---|
| 分区 offset | 4 KB（`0x1000`）整数倍 | 分区表工具报错 |
| app 分区 offset | 64 KB（`0x10000`）对齐 | 工具报错或无法启动 |
| app 分区 size | 4 KB 对齐 | 工具报错 |
| `otadata` 大小 | 固定 `0x2000`（两个扇区） | 分区表校验失败 |
| 所有分区总和 | 不超过实际 Flash 容量 | 运行时越界或烧录失败 |

单 app 分区没有 OTA 槽，不能在线升级；要做 OTA，至少需要两个 app 分区（`ota_0`、`ota_1`）和一个 `otadata`。下面是一张刚好铺满 4 MB 的布局：

```csv
# Name,   Type, SubType, Offset,   Size,     Flags
nvs,      data, nvs,     0x9000,   0x4000,
otadata,  data, ota,     0xd000,   0x2000,
phy_init, data, phy,     0xf000,   0x1000,
ota_0,    app,  ota_0,   0x10000,  0x180000,
ota_1,    app,  ota_1,   0x190000, 0x180000,
storage,  data, spiffs,  0x310000, 0xF0000,
```

两个 app 槽各 1.5 MB。带 WiFi + TLS 的固件很容易逼近这个体积，所以分区表要在项目初期就规划好：**改分区表通常意味着老设备必须重新烧录，无法靠 OTA 自己修**。在 `menuconfig` 中选择自定义分区表，或者把配置写进 `sdkconfig.defaults`，让 CI 构建不依赖交互式菜单：

```ini
CONFIG_PARTITION_TABLE_CUSTOM=y
CONFIG_PARTITION_TABLE_CUSTOM_FILENAME="partitions.csv"
CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE=y
```

构建前先检查分区和固件体积，不要等烧进去才发现 app 装不下：

```bash
idf.py partition-table
idf.py size
idf.py size-components
```

`idf.py partition-table` 会打印每个分区的偏移和大小；`idf.py size` 给出固件总占用，建议给 app 槽留 10% 以上余量。

## 二、双槽切换与回滚状态机

升级时设备正在运行 `ota_0`，新固件写入空闲的 `ota_1`，写完后校验镜像，再更新 `otadata` 里的启动记录指向 `ota_1`，最后重启。任意时刻 Flash 里都保留着一份旧固件，这是“升级失败不变砖”的全部基础。

`otadata` 只保存启动选择，不保存固件。它由两个扇区组成，两个扇区独立擦写、内容互为备份，掉电导致不一致时靠计数器判断哪份更新。空白的 `otadata` 会让 bootloader 启动第一个可用的 OTA 槽。

打开 `CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE` 后，新固件的生命周期是：

1. `esp_ota_set_boot_partition()` 把它标成 `ESP_OTA_IMG_NEW`；
2. bootloader 第一次启动它，改为 `ESP_OTA_IMG_PENDING_VERIFY`；
3. 应用完成自检后调用 `esp_ota_mark_app_valid_cancel_rollback()`，状态变为 `ESP_OTA_IMG_VALID`；
4. 若应用在确认前重启或主动标记失败，bootloader 将其视为 `ABORTED`/`INVALID`，回滚到旧固件。

关键点是**新固件只有一次启动机会**：自检必须在本次启动内尽早完成，不能等到用户操作或网络恢复之后才确认，否则一次意外重启就会被回滚。

## 三、三段式 HTTPS OTA 实现

不推荐在业务代码里直接用一把梭的 `esp_https_ota()`，因为它不提供进度、取消和细粒度错误处理。生产代码用 `esp_https_ota_begin / perform / finish` 三段式，自己控制循环：

```c
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_https_ota.h"
#include "esp_crt_bundle.h"
#include "esp_ota_ops.h"
#include "esp_log.h"

static const char *TAG = "ota";

static esp_err_t ota_update(const char *url)
{
    esp_http_client_config_t http = {
        .url = url,
        .timeout_ms = 20000,
        .keep_alive_enable = true,
        .crt_bundle_attach = esp_crt_bundle_attach,
    };
    esp_https_ota_config_t cfg = { .http_config = &http };

    esp_https_ota_handle_t ota = NULL;
    esp_err_t err = esp_https_ota_begin(&cfg, &ota);
    if (err != ESP_OK) {
        ESP_LOGE(TAG, "begin: %s", esp_err_to_name(err));
        return err;
    }

    while (1) {
        err = esp_https_ota_perform(ota);
        if (err != ESP_ERR_HTTPS_OTA_IN_PROGRESS) break;
        ESP_LOGI(TAG, "ota %d/%d",
                 esp_https_ota_get_image_len_read(ota),
                 esp_https_ota_get_image_size(ota));
        vTaskDelay(pdMS_TO_TICKS(10));
    }

    if (err != ESP_OK || !esp_https_ota_is_complete_data_received(ota)) {
        esp_https_ota_abort(ota);
        return (err == ESP_OK) ? ESP_FAIL : err;
    }

    err = esp_https_ota_finish(ota);
    if (err == ESP_OK) {
        ESP_LOGI(TAG, "ota ok, rebooting");
        esp_restart();
    }
    return err;
}
```

这段代码有几个不能省的细节：

- `esp_https_ota_perform()` 只有返回 `ESP_ERR_HTTPS_OTA_IN_PROGRESS` 才表示继续；循环里加一个短延时，避免饿死其他任务。
- 下载循环结束不等于数据完整，`esp_https_ota_is_complete_data_received()` 会核对实际收到的长度；不完整时调用 `esp_https_ota_abort()`，不要调用 `finish`。
- `esp_https_ota_finish()` 内部完成镜像校验并切换启动分区，成功后才重启；失败时旧分区完全没有被改动。
- HTTPS 必须配置 `cert_pem` 或证书包，否则 `begin` 会因参数不合法失败；不要为了“先跑通”关掉证书校验，那等于给固件下载开后门。
- 分段 `perform` 和一把梭 `esp_https_ota()` 不要混用；大分区开启 `bulk_flash_erase` 时还要同步考虑任务看门狗超时。

升级前先确认目标分区存在，比等 `begin` 报错更早暴露分区表问题：

```c
const esp_partition_t *next = esp_ota_get_next_update_partition(NULL);
if (next == NULL) {
    ESP_LOGE(TAG, "no OTA slot: check partition table");
    return ESP_ERR_NOT_FOUND;
}
ESP_LOGI(TAG, "target slot: %s @0x%" PRIx32, next->label, next->address);
```

当前运行分区可以用 `esp_ota_get_running_partition()` 查询；版本号与上次错误码可以放在 NVS 的独立命名空间里，掉电不丢且不会被 OTA 覆盖。记住：NVS 分区在升级后仍然保留，所以配置迁移和版本字段要自己做好兼容。

## 四、启动自检与确认

新固件启动后，应尽快完成最小自检（外设、关键配置、Flash/文件系统），再决定确认还是回滚。下面是一个简化骨架：

```c
void app_main(void)
{
    const esp_partition_t *running = esp_ota_get_running_partition();
    esp_ota_img_states_t state;
    bool pending = false;

    if (esp_ota_get_state_partition(running, &state) == ESP_OK &&
        state == ESP_OTA_IMG_PENDING_VERIFY) {
        pending = true;
    }

    bool ok = self_test();
    if (pending) {
        if (ok) {
            esp_ota_mark_app_valid_cancel_rollback();
            ESP_LOGI("ota", "new image marked valid");
        } else {
            ESP_LOGE("ota", "self-test failed, rollback");
            esp_ota_mark_app_invalid_rollback_and_reboot();
        }
    }
    /* 正常业务初始化 */
}
```

确认动作要放在自检通过之后、耗时初始化之前。版本号可以从 `esp_app_get_description()->version` 读取，写入 NVS 作为升级记录；比较版本时不要直接按字符串比较，`"1.10.0"` 按字典序反而小于 `"1.9.0"`，应逐段比较数字或使用单调递增的构建号。

## 五、常见坑

1. **没有检查下一个更新分区**：`esp_ota_get_next_update_partition(NULL)` 返回 `NULL`，基本就是分区表没有两个 OTA 槽。
2. **改完分区表没清旧数据**：换了布局后建议 `idf.py fullclean`、`idf.py erase_flash` 重新烧录，避免旧 NVS 或旧镜像残留带来奇怪问题。
3. **下载中断后没有 abort**：失败路径直接 `return` 会让 OTA 句柄和 Flash 写入状态悬空，下次升级可能直接失败。
4. **过早确认新固件**：网络任务刚起来就调用确认，后面业务初始化崩溃仍会被当成“可用”，回滚机制失效。
5. **忽略固件体积**：每次发版都看 `idf.py size`，别等 OTA 下载完才发现超过槽大小。

## 六、验收清单

- [ ] `idf.py partition-table` 能看到两个 app 槽和 `otadata`，偏移、大小与 Flash 容量一致；
- [ ] `idf.py size` 确认固件体积小于 app 槽，并留有至少 10% 余量；
- [ ] 正常升级后重启进入新分区，版本号来自 `esp_app_get_description()`；
- [ ] 下载中途断电，重启仍运行旧固件；
- [ ] 故意推送一个自检失败的固件，重启后自动回滚，旧固件正常；
- [ ] 已确认的固件多次重启不再触发回滚；
- [ ] 证书校验开启，抓包或日志中没有降级为不校验证书的路径；
- [ ] 升级记录（版本、结果、错误码）能在设备上查询并上报。

OTA 不是“会下载就行”，而是分区、启动选择、应用确认三件事配合起来的结果。把这几步做扎实，后面加灰度发布、签名校验和设备分组才有意义。相关阅读：[FreeRTOS 任务与队列实战](/posts/freertos-task-queue-sensor-pipeline/)、[嵌入式工程里的现代 CMake](/posts/cmake-embedded-target-based/)。
