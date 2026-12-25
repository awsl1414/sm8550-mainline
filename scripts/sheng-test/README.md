# sheng 回归验证与故障排查框架（`scripts/sheng-test/`）

面向 Xiaomi Pad 6S Pro 12.4（`sheng`，SM8550）的模块化回归测试与快速排查框架，覆盖本项目 Open Issues（#1、#2、#3、#4、#5、#9）及 `sheng-7.3.6` 已合入修复的自动化验证。

## 目录结构

```text
scripts/sheng-test/
├── lib/
│   ├── core.sh            # 严格模式、PASS/FAIL/SKIP/WARN 四态、字面/ERE/数值断言、JSONL 结果
│   ├── transport.sh       # SSH（ControlMaster 复用）/ --local / mock 三种执行后端与安全 sheng_sudo
│   └── diag.sh            # 失败诊断片段自动落盘 + --collect-diag 标准快照采集
├── modules/
│   ├── 01-boot-log.sh     # 启动健康、BTF/BPF LSM、内核 err+warning 与用户态错误检查
│   ├── 02-display.sh      # 动态 DSI connector、KWin、tracefs dpu_crtc_disable、刷新率切换
│   ├── 03-touch-audio.sh  # THP、ALSA/PipeWire、q6apm [1001021] / WCD938x、音视频 I/O 冒烟
│   ├── 04-camera.sh       # libcamera/GStreamer、s5kjn1 analogue_gain 按模式校验 (1..16/64, Issue #2)、抓帧
│   ├── 05-suspend.sh      # s2idle 默认值、可配置 RTC 睡眠循环、游标增量日志检查
│   ├── 06-video.sh        # 动态 iris V4L2 探测、iris/vidc 日志、可选硬解验证 (Issue #1)
│   ├── 07-input.sh        # 触摸/笔/键盘/触摸板与 INPUT_PROP_BUTTONPAD 属性
│   ├── 08-power-thermal.sh# ADC5 Gen3 IIO、热区、电池 sysfs、电源键配置、动态 DPMS 切换
│   └── 09-kernel-config.sh# BTF、THP、zswap、teo、cubic/bbr、LSM、deferred_probe
├── tests/
│   └── run-unit-tests.sh  # 离线 mock 单元测试（不依赖真机或网络）
├── run.sh                 # 唯一主调度 CLI（并发只读 + 串行独占、profile/issue 过滤、JSON 报告）
├── MANUAL-TEST.md         # 人工目视、物理交互与真机充电器手动验证指南
└── README.md
```

## 连接与配置

源码中不硬编码个人 IP 或明文密码。SSH 模式下按以下顺序读取配置：

1. 环境变量：`SHENG_HOST`（必填，例如 `user@host`）、`SHENG_PASS`（可选，仅在配置且本机有 `sshpass` 时使用，通过 `sshpass -e` 与 `sudo -S` stdin 安全传入）、`SHENG_SSH`（可选额外 SSH 参数）。
2. 配置文件：`~/.config/sheng-test.env`（可用 `SHENG_CONFIG` 覆盖，或设为 `/dev/null` 禁用）。
3. 本机直跑：传递 `--local` 在 `sheng` 设备上免 SSH 执行。

其他常用环境变量：

- `SHENG_UERR_ALLOWLIST`：用户态错误白名单 ERE（默认放行 `multicast RX registrations are not supported`）。
- `SHENG_DEVICE_USER`：指定检查 `i2c` 组等用户态环境项的用户名（默认动态执行 `id -un`）。
- `SHENG_DPU_TRACE_SECONDS`：`02-display` 中 tracefs 采样窗口秒数（默认 `1`）。
- `SHENG_DISPLAY_SWITCH`：`full`/`stress` 下是否执行刷新率来回切换（默认 `1`）。
- `SHENG_SUSPEND_CYCLES` / `SHENG_SUSPEND_SECONDS`：`05-suspend` 睡眠轮数与单轮秒数。
- `SHENG_VIDEO_SAMPLE`：`06-video` 在 `full` 模式下要硬解验证的媒体文件路径（如 4K/8K60 HEVC）。

## 常用命令

```bash
# 查看全部模块、标签与关联 Issue
bash scripts/sheng-test/run.sh --list

# 极速只读排查（自动并发）
SHENG_HOST=user@host bash scripts/sheng-test/run.sh --profile readonly

# 默认快速回归（覆盖全部核心功能）
SHENG_HOST=user@host bash scripts/sheng-test/run.sh --profile smoke

# 完整回归（含刷新率切换、音视频冒烟、s2idle 周期）并导出 JSON 与失败诊断
SHENG_HOST=user@host bash scripts/sheng-test/run.sh --profile full \
  --report-json /tmp/sheng-report.json --diag-dir /tmp/sheng-diag

# 按 Issue 精准复验
bash scripts/sheng-test/run.sh --dry-run --issue 1,2,3,4,5,9
SHENG_HOST=user@host bash scripts/sheng-test/run.sh --issue 2,3,9

# 压力测试（默认 s2idle 3 轮，可用 --cycles 覆盖）
SHENG_HOST=user@host bash scripts/sheng-test/run.sh --profile stress --cycles 5

# 在 sheng 本机直接运行
bash scripts/sheng-test/run.sh --local --profile smoke

# 采集标准故障快照
SHENG_HOST=user@host bash scripts/sheng-test/run.sh --collect-diag /tmp/sheng-snapshot
```

## 离线验证

```bash
bash scripts/sheng-test/tests/run-unit-tests.sh
```

## 新增测试模块

在 `scripts/sheng-test/modules/` 下新建 `NN-name.sh` 并赋予可执行权限，包含：

1. `# SPDX-License-Identifier: GPL-2.0-only`
2. 顶部元数据声明：`MOD_ID`、`MOD_DESC`、`MOD_TAGS`（如 `readonly,smoke,full,stress,destructive,exclusive`）、`MOD_ISSUES`（逗号分隔 Issue 编号）
3. 引入 `lib/core.sh`、`lib/transport.sh`、`lib/diag.sh`
4. 使用 `module_init` / `module_done`，并显式选用：
   - 字面匹配：`check_contains_fixed` / `check_absent_fixed`
   - ERE 正则：`check_matches_ere` / `check_absent_ere`
   - 数值/相等：`check_eq` / `check_ge` / `check_range`
