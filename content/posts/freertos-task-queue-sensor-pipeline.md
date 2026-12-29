---
title: "FreeRTOS 任务与队列实战：把采样、显示和联网拆成三条线"
date: 2026-12-29T16:10:00+08:00
description: "从单主循环卡死说起，讲清 ESP-IDF 下任务创建、优先级与栈、队列传递传感器数据、ISR 到任务的边界，以及栈水位和验收方法。"
categories: ["技术"]
tags: ["FreeRTOS","ESP32","嵌入式","多任务"]
---

刚开始写 ESP32 项目时，我习惯把所有逻辑塞进一个 `loop()`：读传感器、刷屏、连 WiFi、发 MQTT。实验室里一切正常，放到现场就露馅——路由器一断，网络重连卡住三秒，屏幕定住、采样停更，看起来像设备死了。问题不是网络慢，而是**一件事阻塞，所有事陪葬**。

后来我把程序拆成三个任务：采样任务按固定周期采集，显示任务只管刷新，网络任务独立重连和上传。三者通过队列传数据，互不直接等待。这篇整理这套骨架在 ESP-IDF 上的具体写法和容易踩的坑；基础概念可配合[ESP32 学习站笔记](/posts/esp32-study-site-notes/)一起看。

## 一、任务到底是什么

任务和普通函数最大的区别是：任务有自己的栈和调度身份，函数可以返回，任务函数**不能返回**（返回前必须 `vTaskDelete(NULL)` 或删除自己，否则会崩溃）。`app_main()` 本身也是一个任务，它可以创建完其他任务后返回，其余任务会继续运行。

在 ESP-IDF 里创建任务常用：

```c
void sensor_task(void *arg)
{
    while (1) {
        /* 采集并发送 */
        vTaskDelay(pdMS_TO_TICKS(100));
    }
}

void app_main(void)
{
    xTaskCreatePinnedToCore(
        sensor_task,      /* 任务函数 */
        "sensor",         /* 调试用名字，最长 16 字节 */
        4096,             /* 栈大小：ESP-IDF 单位是字节 */
        NULL,             /* 传给任务的参数 */
        5,                /* 优先级，数字越大越高 */
        NULL,             /* 任务句柄，不需要就传 NULL */
        0                 /* 绑定到 Core 0；tskNO_AFFINITY 表示不绑核 */
    );
}
```

这里有三个新手最容易忽略的点：

- **栈单位**：原生 FreeRTOS 的任务栈按“字”计，ESP-IDF 改成了字节。照着别的教程传 128 在 ESP-IDF 上只有 128 字节，必溢出。纯 GPIO 任务 2048 起步，带日志、HTTP 或 TLS 的任务建议 4096～8192。
- **绑定核心**：ESP32 是双核，协议栈任务大多在 Core 0，业务任务可以绑到 Core 1，减少互相抢占；不确定时用 `tskNO_AFFINITY` 交给调度器。
- **优先级**：业务任务用 5 左右即可。高优先级任务如果死循环、不阻塞，会饿死低优先级任务，连空闲任务都跑不到，最终触发看门狗。

## 二、任务循环必须会“让路”

每个任务循环里都必须有阻塞调用：`vTaskDelay()`、`vTaskDelayUntil()`、等队列或等信号量。没有阻塞的死循环就是 CPU 独占。

周期性采集适合用 `vTaskDelayUntil()`，它从上一次唤醒时刻计算周期，不会把任务执行时间累积成漂移；`vTaskDelay()` 是从“现在”开始睡，采集耗时 10 ms + 延时 1000 ms 就变成 1010 ms 一圈。另外注意系统节拍：ESP-IDF 默认 `CONFIG_FREERTOS_HZ=100`，一个 tick 是 10 ms，`pdMS_TO_TICKS(5)` 的精度根本不够，需要 5 ms 周期时要把节拍调到 1000，或者改用 `esp_timer`。

## 三、队列：任务之间的传送带

传感器任务采到数据后，不能随便让另一个任务读同一个全局结构体——`struct` 赋值不是原子操作，两个任务同时读写会出现半新半旧的“撕裂数据”，而且这种竞态往往跑一万次才出现一次，极难复现。

FreeRTOS 的队列是线程安全的 FIFO。队列**按值复制**元素：`xQueueCreate(10, sizeof(sensor_data_t))` 创建 10 个格子，每次发送把整个结构体复制进去，发送方之后改自己的变量不影响队列里的副本。小结构体直接传值最简单；如果传指针，必须约定好内存归谁释放，接收方用完再 `free`。

下面是一个可运行的最小骨架：

```c
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "freertos/queue.h"
#include "esp_log.h"

typedef struct {
    uint32_t ts;
    float voltage;
    uint8_t status;
} sensor_data_t;

static QueueHandle_t s_data_q;
static const char *TAG = "pipe";

static void sensor_task(void *arg)
{
    TickType_t last = xTaskGetTickCount();
    sensor_data_t d = {0};

    while (1) {
        d.ts = (uint32_t)xTaskGetTickCount();
        d.voltage = read_adc();
        d.status = sensor_ok() ? 0 : 1;

        if (xQueueSend(s_data_q, &d, 0) != pdTRUE) {
            ESP_LOGW(TAG, "queue full, drop frame");
        }
        vTaskDelayUntil(&last, pdMS_TO_TICKS(100));
    }
}

static void net_task(void *arg)
{
    sensor_data_t d;
    while (1) {
        if (xQueueReceive(s_data_q, &d, pdMS_TO_TICKS(5000)) == pdTRUE) {
            mqtt_publish(&d);
        } else {
            ESP_LOGW(TAG, "5s without sample, check sensor task");
        }
    }
}

void app_main(void)
{
    s_data_q = xQueueCreate(10, sizeof(sensor_data_t));
    xTaskCreatePinnedToCore(sensor_task, "sensor", 4096, NULL, 5, NULL, 0);
    xTaskCreatePinnedToCore(net_task, "net", 8192, NULL, 5, NULL, 1);
}
```

超时参数就是策略：

| 参数 | 行为 | 适用场景 |
|---|---|---|
| `0` | 立刻返回，失败就丢 | 生产者，数据贵新不贵全 |
| `pdMS_TO_TICKS(n)` | 最多等 n 毫秒 | 消费者，超时当心跳告警 |
| `portMAX_DELAY` | 一直睡到有数据 | 明确不能丢事件的场景 |

队列长度要算账：采样 100 ms 一帧，消费者处理一帧要 300 ms，10 格队列迟早会满。此时要么提高消费速度，要么改成“只保留最新值”的覆盖式缓冲，而不是无限加大队列掩盖问题。

## 四、中断到任务：只做最小通知

按键、串口空闲中断这类场景，ISR 里绝对不能打印日志、不能阻塞，也不能调用普通版 `xQueueSend`。正确做法是 ISR 用 `FromISR` 版本发一个小事件，然后立即退出，重活交给任务：

```c
static void IRAM_ATTR button_isr(void *arg)
{
    BaseType_t woken = pdFALSE;
    uint32_t ev = 1;
    xQueueSendFromISR(s_event_q, &ev, &woken);
    if (woken) portYIELD_FROM_ISR();
}
```

注意 `portYIELD_FROM_ISR()` 检查的是 `woken`，不是无条件调用；`woken` 必须在调用前初始化为 `pdFALSE`。ISR 里也不要使用互斥锁，互斥锁属于任务；需要通知任务时用二值信号量或任务通知的 `FromISR` 版本。

## 五、共享外设要加锁

采样任务和显示任务如果共用同一条 I2C 总线，它们会同时发起传输，导致 NACK 或数据错乱。给总线配一把互斥锁：

```c
static SemaphoreHandle_t s_i2c_mutex;

static bool i2c_read_locked(uint8_t addr, uint8_t reg, uint8_t *out)
{
    if (xSemaphoreTake(s_i2c_mutex, pdMS_TO_TICKS(50)) != pdTRUE)
        return false;
    bool ok = i2c_read(addr, reg, out);   /* 临界区尽量短 */
    xSemaphoreGive(s_i2c_mutex);
    return ok;
}
```

原则是：保护资源用互斥锁（带优先级继承），通知事件用二值信号量；持锁期间不要打印、不要延时、不要调用可能阻塞的网络接口；每条错误路径都要记得 `Give`。

启动顺序也可以用事件组串起来，例如等“配置加载完”和“网络连上”两个比特都置位后再开始上报，`xEventGroupWaitBits()` 带超时，比在多个任务里轮询几个布尔变量清晰得多。注意事件组是 32 位标志，只适合表示状态，不要拿它传数据。

## 六、怎么验收这套多任务骨架

1. **栈水位**：任务跑过所有业务分支后打印 `uxTaskGetStackHighWaterMark()`，确认历史最低剩余量仍有足够余量（不同版本单位可能是字或字节，按所用 SDK 文档换算）；低于四分之一就加栈。
2. **CPU 与任务列表**：打开 `configUSE_TRACE_FACILITY` 等配置后用 `vTaskList()` 看各任务状态和优先级，确认没有高优先级任务长期 Running。
3. **阻塞隔离**：手动断开上游网络或让 MQTT 服务器超时，观察采样任务的时间戳是否仍保持 100 ms 周期，显示是否继续刷新。
4. **队列压力**：临时把消费者处理时间拉长，确认队列满时走的是预期丢弃策略，并且丢帧计数能在日志或状态接口里看到。
5. **长稳测试**：连续跑 24 小时，观察堆剩余、栈水位、看门狗复位计数和队列溢出计数是否稳定。

多任务的价值主要是**隔离故障**，其次才是并行提速。把阻塞点找出来、把数据流用队列划清、把共享资源锁好，系统比单纯“多开几个任务”可靠得多。相关阅读：[ESP32 OTA 实战](/posts/esp32-ota-partition-practice/)、[串口与 I2C 现场排障](/posts/uart-i2c-field-debugging/)。
