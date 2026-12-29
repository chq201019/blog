---
title: "嵌入式工程里的现代 CMake：工具链、组件与产物体积"
date: 2026-12-29T17:05:00+08:00
description: "从手写编译命令到 target-based CMake：交叉编译工具链文件、PUBLIC/PRIVATE 依赖、链接脚本与 size 目标，以及 ESP-IDF 组件的 CMake 约定。"
categories: ["技术"]
tags: ["CMake","嵌入式","构建","ESP32"]
---

整理 ESP32 学习站时，我发现很多人卡住的地方不是寄存器，而是构建系统：源文件加了一个却提示找不到符号，换了块板子要改一堆全局编译选项，`include_directories()` 写多了以后谁依赖谁都说不清。CMake 本身不难，难的是嵌入式场景多了交叉编译器、链接脚本、启动文件和固件体积这些变量。

这篇把“现代 CMake 的 target 思路”和“MCU 交叉编译”放在一起讲，最后对照 ESP-IDF 的组件构建。OTA 与分区规划见[ESP32 OTA 实战](/posts/esp32-ota-partition-practice/)，任务与队列见[FreeRTOS 任务与队列实战](/posts/freertos-task-queue-sensor-pipeline/)。

## 一、先立规矩：所有配置绑定到 target

老式 CMake 喜欢写全局命令：

```cmake
include_directories(include)
add_definitions(-DUSE_HAL_DRIVER)
set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} -Wall")
add_executable(firmware src/main.c src/led.c)
```

项目小的时候没问题，一旦引入库或第二个可执行文件，全局头文件路径和宏会“污染”所有目标，链接时看不出谁真正需要谁。现代 CMake 的原则是：**每个 target 自己声明需要的头文件、宏、编译选项和依赖**。

| 命令 | 作用 |
|---|---|
| `target_include_directories(tgt PUBLIC include)` | 头文件目录；`PUBLIC` 会传递给使用者，`PRIVATE` 只给自己 |
| `target_compile_definitions(tgt PRIVATE FOO=1)` | 编译宏 |
| `target_compile_options(tgt PRIVATE -Wall -Wextra)` | 编译选项 |
| `target_link_libraries(app PRIVATE board)` | 链接库，同时继承库的 `PUBLIC` 使用要求 |
| `target_link_options(app PRIVATE -Tlinker.ld)` | 链接选项 |

判断 `PUBLIC` 还是 `PRIVATE` 只看一个问题：**这个依赖会不会出现在我的公开头文件里**？`board.h` 里 `#include "hal.h"`，消费者需要 `hal` 的头文件路径，就用 `PUBLIC`；只在 `board.c` 内部用到的库，用 `PRIVATE`。这和 ESP-IDF 的 `REQUIRES` / `PRIV_REQUIRES` 是同一套逻辑，相关背景在[ESP32 学习站](/posts/esp32-study-site-notes/)里也有整理。

## 二、交叉编译：工具链文件

裸机项目不能用主机编译器，也不应该把 `arm-none-eabi-gcc` 写死在每个 `CMakeLists.txt` 里。把工具链信息集中到一个文件：

```cmake
# cmake/arm-none-eabi.cmake
set(CMAKE_SYSTEM_NAME Generic)
set(CMAKE_SYSTEM_PROCESSOR arm)

set(TOOLCHAIN_PREFIX arm-none-eabi-)
set(CMAKE_C_COMPILER   ${TOOLCHAIN_PREFIX}gcc)
set(CMAKE_CXX_COMPILER ${TOOLCHAIN_PREFIX}g++)
set(CMAKE_ASM_COMPILER ${TOOLCHAIN_PREFIX}gcc)

# 裸机程序无法链接成主机可执行文件，try_compile 改为只编译静态库
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

set(CMAKE_C_FLAGS_INIT   "-mcpu=cortex-m4 -mthumb -ffunction-sections -fdata-sections")
set(CMAKE_ASM_FLAGS_INIT "-x assembler-with-cpp")
set(CMAKE_CXX_FLAGS_INIT "-mcpu=cortex-m4 -mthumb -ffunction-sections -fdata-sections")

find_program(CMAKE_OBJCOPY ${TOOLCHAIN_PREFIX}objcopy REQUIRED)
find_program(CMAKE_SIZE    ${TOOLCHAIN_PREFIX}size REQUIRED)
```

`CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY` 是裸机交叉编译最常漏的一行。CMake 配置阶段会尝试编译并链接一个小程序来探测编译器；裸机没有默认启动文件和链接脚本，链接必然失败，设置成静态库后只编译不链接，探测才能通过。

## 三、一个完整的最小工程

目录可以很简单：

```text
firmware/
├── CMakeLists.txt
├── cmake/arm-none-eabi.cmake
├── include/board.h
├── src/board.c
├── src/led.c
├── src/main.c
├── startup.s
└── linker.ld
```

顶层 `CMakeLists.txt` 用 target 组织：

```cmake
cmake_minimum_required(VERSION 3.20)
project(firmware LANGUAGES C ASM)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

# 板级支持库：对外暴露 include/，内部开启严格警告
add_library(board STATIC
    src/board.c
    src/led.c
)
target_include_directories(board PUBLIC include)
target_compile_options(board PRIVATE -Wall -Wextra -Wpedantic)

# 应用固件
add_executable(firmware
    src/main.c
    startup.s
)
target_link_libraries(firmware PRIVATE board)
target_compile_options(firmware PRIVATE -Wall -Wextra -Os -fstack-usage)
target_link_options(firmware PRIVATE
    -mcpu=cortex-m4 -mthumb
    -T${CMAKE_CURRENT_SOURCE_DIR}/linker.ld
    -Wl,--gc-sections
    -Wl,-Map=${CMAKE_BINARY_DIR}/firmware.map
)

# 生成 bin 并打印体积
add_custom_command(TARGET firmware POST_BUILD
    COMMAND ${CMAKE_OBJCOPY} -O binary $<TARGET_FILE:firmware> ${CMAKE_BINARY_DIR}/firmware.bin
    COMMAND ${CMAKE_SIZE} $<TARGET_FILE:firmware>
    COMMENT "Generating firmware.bin and size report"
)
```

配置和构建：

```bash
cmake -S . -B build -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE=cmake/arm-none-eabi.cmake \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_EXPORT_COMPILE_COMMANDS=ON

cmake --build build
arm-none-eabi-size build/firmware
```

几个细节值得说明：

- `-ffunction-sections -fdata-sections` 配合链接选项 `-Wl,--gc-sections`，让未引用的函数和数据在链接时被裁掉；`MinSizeRel` 会启用 `-Os`。
- `-fstack-usage` 会为每个源文件生成 `.su` 文件，配合脚本可以列出栈使用最大的函数，排查栈溢出隐患。
- `CMAKE_EXPORT_COMPILE_COMMANDS=ON` 生成 `compile_commands.json`，编辑器/clangd 能正确跳转，不再把 `arm-none-eabi` 的内建头文件当主机头文件解析。
- 链接脚本路径用 `${CMAKE_CURRENT_SOURCE_DIR}` 展开成绝对路径，避免从不同工作目录调用 CMake 时找不到 `linker.ld`。

### 用接口库管理板级差异

同一套代码要编两块板子时，最忌讳在源文件里堆 `#if BOARD_A`。可以给每块板子建一个 `INTERFACE` 库，把宏和头文件路径封装起来：

```cmake
add_library(board_cfg INTERFACE)
target_compile_definitions(board_cfg INTERFACE
    BOARD_REV=2
    USE_HSE=1
)
target_include_directories(board_cfg INTERFACE
    ${CMAKE_CURRENT_SOURCE_DIR}/boards/rev2/include
)

target_link_libraries(firmware PRIVATE board board_cfg)
```

切换板子只需要在配置时选一个不同的 `board_cfg` 目标，或者在 CI 里传 `-DBOARD=rev2` 后做条件分支：

```cmake
set(BOARD "rev1" CACHE STRING "Board revision")
message(STATUS "Building for board: ${BOARD}")
if(BOARD STREQUAL "rev2")
    target_compile_definitions(firmware PRIVATE BOARD_REV=2)
else()
    target_compile_definitions(firmware PRIVATE BOARD_REV=1)
endif()
```

接口库本身不产生编译产物，只携带“使用要求”，这正好符合现代 CMake 把配置随 target 传播的思路。配合 `CMAKE_BUILD_TYPE` 或自定义的 `CMAKE_CONFIGURATION_TYPES`，同一份源码可以构建 debug、release 和不同板型，而不用手动改 `CMakeLists.txt`。

## 四、对照 ESP-IDF 的组件构建

ESP-IDF 底层同样使用 CMake，只是把“组件注册”包装成了专用函数。每个组件目录里的 `CMakeLists.txt` 只调用 `idf_component_register`：

```cmake
# components/my_driver/CMakeLists.txt
idf_component_register(
    SRCS "src/my_driver.c" "src/my_driver_i2c.c"
    INCLUDE_DIRS "include"
    REQUIRES driver esp_timer
    PRIV_REQUIRES esp_hw_support
)

target_compile_options(${COMPONENT_LIB} PRIVATE -Wall -Wextra)
```

规则和上面完全一致：

- `INCLUDE_DIRS` 是对外公开的头文件目录；`PRIV_INCLUDE_DIRS` 只给本组件源文件用；
- `REQUIRES` 对应公开依赖，`PRIV_REQUIRES` 对应私有依赖，不会传递给依赖你的组件；
- `idf_component_register` 必须直接写在组件 `CMakeLists.txt` 里，不能包进函数；`target_compile_options` 要写在它之后，因为 `${COMPONENT_LIB}` 目标在注册时才创建；
- 可以用 `idf.py create-component my_driver` 生成骨架，改完目录结构后跑 `idf.py reconfigure`。

查看产物也有一套现成命令：

```bash
idf.py reconfigure
idf.py build
idf.py size
idf.py size-components
```

`idf.py size-components` 按组件列出占用，能快速发现是哪个库把固件撑爆了；`idf.py size` 的总量要拿去和 OTA 分区槽大小对比，确保升级装得下。

## 五、常见坑

1. **GLOB 收集源文件**：`file(GLOB SOURCES "src/*.c")` 新增文件时 CMake 不一定会重新配置，构建系统里出现“文件明明加了却提示找不到符号”。即使加了 `CONFIGURE_DEPENDS`，也更推荐显式列出 `SRCS`。
2. **换了工具链没清缓存**：CMake 缓存记录着编译器路径和探测结果，第一次配置后再改 `CMAKE_TOOLCHAIN_FILE` 往往不生效。换工具链或改交叉编译器后删掉 `build/`（或用 `cmake --fresh`）重新配置。
3. **裸机 `try_compile` 失败**：报“链接器找不到 `_start`/`__libc_init_array`”之类，优先检查 `CMAKE_TRY_COMPILE_TARGET_TYPE`。
4. **链接脚本没有参与依赖**：只改 `linker.ld` 时 CMake 可能认为固件不需要重链；可以把链接脚本加入目标源文件列表或用 `set_property(TARGET firmware APPEND PROPERTY LINK_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/linker.ld)`。
5. **标志只放在全局变量里**：不要用 `CMAKE_C_FLAGS` 追加业务库的私有宏，应该用 `target_compile_options` / `target_compile_definitions`，这样不同目标的需求不会互相覆盖。
6. **只优化体积不看 map**：`firmware.map` 能看出哪些库/函数占了大头，尤其是模板、浮点格式化和日志字符串。
7. **CI 里不清理构建目录**：本地改过工具链或缓存后，CI 又用旧缓存配置，会出现“本地能编、流水线报奇怪链接错误”。流水线里固定工具链版本，每次从干净的 `build/` 开始配置，并把 `compile_commands.json` 和 size 报告作为构建产物保存，方便回溯是哪次提交让固件突然变大。

## 六、验收清单

- [ ] 全新目录配置成功，`build/compile_commands.json` 已生成；
- [ ] `cmake --build build` 编译链接通过，生成 `.elf`、`.bin` 与 `.map`；
- [ ] `arm-none-eabi-size` 的 text + data 不超过 Flash 预算，且 OTA 固件小于 app 分区槽；
- [ ] 增加或删除源文件时，不依赖清理缓存也能正确重新配置（显式源文件列表）；
- [ ] `PRIVATE` 依赖的头文件不会泄漏到使用者的编译命令行，`PUBLIC` 依赖可以正常 `#include`；
- [ ] 修改 `linker.ld` 能触发重新链接；
- [ ] ESP-IDF 工程中 `idf.py size-components` 输出正常，组件 `REQUIRES`/`PRIV_REQUIRES` 与实际 include 一致。

构建系统不是“能编过就行”的配角，它决定了团队里每个人改一行代码时会不会引入隐藏依赖。把工具链、target 和体积检查固定下来，嵌入式项目的迭代速度会稳定很多。
