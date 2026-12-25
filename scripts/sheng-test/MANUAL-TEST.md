# sheng 手动实机验证指南

本文档补充 `scripts/sheng-test/run.sh` 自动化脚本无法完全覆盖的**目视质量、物理交互、真实充电器与多路硬件唤醒**验证步骤，适用于每次内核改动合入、PR 验收及发版前的真机人工复核。

> **执行建议**：
> 1. 先运行自动化完整回归（`SHENG_HOST=<user@host> bash scripts/sheng-test/run.sh --profile full`），确认内核与驱动基础状态全部 PASS。
> 2. 按 **1 → 6** 顺序执行本指南（第 6 项需拔掉 PC USB 线改接充电器，建议放最后）。
> 3. 全部手动操作完成后，执行文末「测后内核日志复核」，确认整个手动交互过程未触发任何新的内核错误或告警。

---

## 1. 显示与无缝刷新率切换

- **验证目标**：DPU/DSI 运行时时钟 reparenting、VFP 命令 DMA 调度与无缝刷新率切换（关联 Issue #3、#4）。
- **是否使用软件**：**是** — KDE「系统设置」（`systemsettings` → 显示和监控）。
- **操作步骤（行为）**：
  1. 打开 KDE「系统设置 → 显示和监控」。
  2. 在刷新率下拉菜单中依次切换：`144 Hz → 120 Hz → 90 Hz → 60 Hz → 30 Hz → 120 Hz`。
  3. 重点执行跨 HFP 档位切换（`144 Hz ↔ 90 Hz` 与 `120 Hz ↔ 30 Hz`），每次点击「应用」后静置观察 2–3 秒。
  4. 通过 Type-C 连接外部 DP 副屏，确认扩展/镜像输出正常后再拔出 DP 线缆。
- **预期结果（通过标准）**：
  - 每次切换平滑过渡，**无全屏黑闪、无横向彩色 DSC 条纹花屏、无画面撕裂或冻结**；
  - 系统设置中刷新率正确停留在目标值，不会自动回退；
  - DP 副屏输出正常，拔出后桌面恢复且不触发 USB3 PHY 卡死（详见第 5 项复测）。
- **失败特征**：瞬时黑屏闪烁、横向彩色条纹、屏幕卡死或切回原刷新率。
- **当前进度**：已在 `sheng` 验证刷新率切换、DP 副屏输出及 DP 拔出后休眠唤醒与 USB 重连均正常（无黑闪、无 USB PHY 超时、无 `WARNING:`）。

---

## 2. 视频硬解、窗口切换与扬声器外放

- **验证目标**：DPU 色彩管理（`GAMMA_LUT`/`CTM`）不触发 full modeset、iris 视频硬解 iova 稳定性、扬声器音频通路（关联 Issue #1、#5、PR #10）。
- **是否使用软件**：**是** — `mpv`（本地视频，优先含 1080p/4K/8K HEVC 或 H.264 片源）和/或 `chromium`（在线视频）。
- **操作步骤（行为）**：
  1. 运行 `mpv --hwdec=auto <视频文件路径>` 播放 20–30 秒（如有 4K/8K60 HEVC 测试片源，建议优先使用以覆盖 Issue #1）。
  2. 连续按 `f` 键切换「窗口 ↔ 全屏」3–4 次。
  3. 关闭并重新启动 `mpv` 2 次。
  4. 连续拖动进度条快进/快退数次，同时调节系统音量。
- **预期结果（通过标准）**：
  - 打开/关闭 `mpv` 及窗口/全屏切换时，**屏幕不黑屏闪一下**；
  - 播放流畅不卡顿，拖动进度条无绿屏、花屏、解码卡死或系统自动重启；
  - 扬声器声音饱满清晰，无爆音、破音、单声道或无声。
- **失败特征**：开关 `mpv` 触发整屏黑闪、解码崩溃/花屏/重启、无声或杂音。
- **当前进度**：已在 `sheng` 验证 `mpv` 与 YouTube 8K 播放正常。

---

## 3. 前/后置摄像头画面与自动曝光

- **验证目标**：前摄（`ov32d40`）180° 旋转与 HFLIP/VFLIP 方向校正、后摄（`s5kjn1-sheng`）真实模拟增益语义（`1..16` / `1..64`，默认 `6x`）与曝光表现（关联 Issue #2、PR #10）。
- **是否使用软件**：**是** — `snapshot`（GNOME 相机，依赖 `pipewire-libcamera`，已在测试机安装；缺少该包会导致 `snapshot` 找不到摄像头），也可用 `kamoso` 或 `qcam`。
- **操作步骤（行为）**：
  1. 打开 `snapshot`，观察**前置摄像头**（`ov32d40`）实时预览并拍照 1 张。
  2. 切换至**后置摄像头**（`s5kjn1`），分别对准普通室内物体和较亮区域（窗户/灯具/屏幕）观察自动曝光，拍照 1 张。
  3. 切回前置摄像头，然后关闭相机应用。
- **预期结果（通过标准）**：
  - 前摄画面**正立**（非上下颠倒或镜像错位），肤色无红蓝颠倒、30fps 预览流畅、无绿屏；
  - 后摄曝光自然，**不过曝死白、无异常高噪点**；
  - 前后摄切换顺畅，无黑屏或卡死。
- **已知说明**：
  - 前后摄画面轻微偏灰属上游 `libcamera` 尚未收录 `ov32d40`/`s5kjn1` 专用 `.yaml` 调色文件（当前回退 `uncalibrated.yaml`）的现状；核心核对方向正立、肤色无红蓝颠倒、30fps 流畅。
  - 后置第二颗 2MP 黑白景深副摄 `ov02b1b`（`MEDIA_BUS_FMT_Y10_1X10` / `R10_CSI2P`）在内核与 `cam -l` / `wpctl status` 均已正常在线，但因上游 `libcamera` 软件 ISP 暂不支持 `R10_CSI2P` 预览，不在 `snapshot` 拍照列表展示，属预期行为。
- **失败特征**：前摄倒置、肤色红蓝颠倒、卡顿掉帧、后摄严重过曝或全黑、切换摄像头报错/冻结。
- **当前进度**：已在 `sheng` 完成 GNOME `snapshot` 前后摄预览、拍照与录像验收（方向正立、肤色正常、30fps 流畅，依赖 `pipewire-libcamera`），`04-camera` 24/24 PASS。

---

## 4. 触摸屏、手写笔、磁吸键盘与触摸板交互

- **验证目标**：`nt36532e` THP 连续帧处理与 panel follower 稳定性、`nanosic-wn8030` 键盘热插拔与 clickpad 单按钮/右键手势（关联 Issue #9、PR #10）。
- **是否使用软件**：**否**（在桌面、系统设置或任意文本编辑器/画板/浏览器中直接操作即可）。
- **操作步骤（行为）**：
  1. **触摸屏**：多指滑动桌面、双指缩放网页或图片。
  2. **Focus Pen 手写笔**：悬停移动光标、点击图标，在任意空白笔记/画板中连续快速书写。
  3. **磁吸键盘 & 触摸板**：
     - 键盘连续打字与组合键输入；
     - 触摸板单指移动、单指按压（左键）、**双指点击或右下角按压（右键菜单）**、双指滚动；
     - 将平板与磁吸键盘**物理分离约 3 秒后再重新吸附**，等待 2–3 秒后继续打字和滑动触摸板。
- **预期结果（通过标准）**：
  - 触摸与手写笔跟手、无断触/漂移/5–10 秒假死；
  - 触摸板左键、右键菜单及双指滚动均正常；
  - 键盘分离再吸附后自动恢复可用，无死锁或长延迟失联。
- **失败特征**：触摸短时失灵（触发固件 0xFD 重置）、触摸板无法右键、键盘重吸附后无响应。
- **已知说明**：手写笔连续划线断续呈点状已确认为上游 `ianchb/xiaomi-sheng-thp#2` 用户态问题（内核 `nt36532e_ts` 实测零丢帧、零读错），非内核回归。

---

## 5. 物理休眠（s2idle）与多路硬件唤醒

- **验证目标**：`s2idle` 电源轨收放、Hall 合盖/开盖唤醒、键盘按键唤醒、指纹唤醒、短按电源键熄屏，以及 `pcie-qcom`（WCN7850 Wi-Fi 7）、`phy-qcom-qmp-combo`（DP 拔出后 USB3）和音频在休眠唤醒后的恢复稳定性。
- **是否使用软件**：**否**（纯物理按键/合盖操作；唤醒后可用浏览器或 `ping` 验证联网，并通过 `cat /sys/power/suspend_stats/success` 核对睡眠计数递增）。
- **操作步骤（行为）**（除第 1 步外，每次进入休眠后静置 **10–15 秒** 再唤醒）：
  1. **电源键短按**：短按电源键熄屏 → 等待 5 秒 → 再短按电源键点亮。
  2. **手动睡眠 + 电源键/按键唤醒**：记录 `/sys/power/suspend_stats/success` 初始值，在系统菜单点击「睡眠」进入 `s2idle` → 等待 ~15 秒 → 按电源键或键盘空格键唤醒，确认 `success` 计数递增。
  3. **合盖休眠 + 开盖唤醒**：KDE 默认合盖动作为 `LidAction=64`（熄屏而非睡眠）；如需测合盖进入 `s2idle`，先在系统设置将合盖动作改为「睡眠」，再合盖等待 ~15 秒并开盖唤醒，核对 `/sys/power/suspend_stats/success` 递增。
  4. **指纹唤醒**（若系统已录入指纹）：休眠或锁屏状态下轻触电源/指纹键唤醒。
  5. **DP 拔出后休眠唤醒复查**：先连接 DP 副屏并拔出，再执行一次 `s2idle` 休眠唤醒及 USB 重连，检查 `dmesg` 无 `phy initialization timed-out`、`already disabled`/`already unprepared` 或 `WARNING:` 栈回溯（注：`qcom-pcie 1c00000.pcie: Timeout waiting for L2 entry! LTSSM: 0x12` 为上游 `dw_pcie_suspend_noirq()` 按 PCIe r7.0 规范打印的非致命提示，不计入失败）。
  6. **唤醒后联网与音频复查**：唤醒后立即打开网页或 `ping`，确认 Wi-Fi 7 自动恢复在线；确认触摸与键盘可用（键盘 MCU 重载需 1–3 秒属预期）。
- **预期结果（通过标准）**：
  - 每次 `s2idle` 稳定保持睡眠（不秒醒），`/sys/power/suspend_stats/success` 递增，各唤醒路径均能正常点亮屏幕；
  - DP 拔出后休眠唤醒及 USB 重连均无 `phy initialization timed-out`、无 `clk_disable_unprepare` 告警、无 `WARNING:` 栈回溯；
  - 唤醒后 Wi-Fi 迅速恢复联网、触摸/键盘/音频均正常，无黑屏卡死或强制重启。
- **失败特征**：合盖或睡眠后 1 秒内自醒、黑屏唤不醒、唤醒后 Wi-Fi 掉线无法重连、音频无声，或 `dmesg` 出现 USB PHY `phy initialization timed-out` / `already disabled` / `WARNING:`。
- **当前进度**：已在 `sheng` 完成手动睡眠、电源键唤醒、`05-suspend` 自动循环以及「DP 接入 → 拔出 → `s2idle` 睡眠唤醒 → USB 重连」全链路验证（`suspend_stats/success` 正常递增，0 次 `phy initialization timed-out` / `already disabled` / `WARNING:`）。

---

## 6. 真实小米充电器插拔与充电上限边界

- **验证目标**：`qcom_battmgr` 充电上限（`qcom,xiaomi-charge-control`）、`ucsi_glink` 唤醒过滤、键盘吸附状态下正常充电，以及 `xiaomi-mipps-auth.service` 在真实充电器下的认证表现。
- **是否使用软件**：**否**（拔掉 PC USB 线，使用小米原装 MiPPS / PD-PPS 充电器；直接看系统托盘电池图标，必要时可用终端查看 sysfs）。
- **操作步骤（行为）**：
  1. 确认当前电量低于设定的充电上限（例如阈值 `50%–65%` 时电量低于 `65%`），保持磁吸键盘处于吸附状态。
  2. 拔掉连 PC 的 USB-C 线，插入小米原装充电器，观察托盘是否立即识别为充电状态。
  3. 等待电量充至上限值（如 `65%`），观察是否自动停止充电且保持外接供电不掉电。
  4. 保持充电器连接状态，合盖休眠 1–2 分钟，观察屏幕是否保持熄灭（不被周期性快充遥测误唤醒）；开盖确认正常后拔掉充电器。
- **预期结果（通过标准）**：
  - 接键盘状态下插电正常识别并充电；
  - 到达上限阈值后自动停充（`status` 变为 `Not charging` 或电流归零），不越过上限继续充；
  - 插电合盖休眠期间不反复亮屏误唤醒；
  - `systemctl is-failed xiaomi-mipps-auth.service` 不再为 `failed`。
- **失败特征**：接键盘时插电无法充电、超过上限仍继续充电、插电休眠频繁亮屏。
- **当前进度**：已在 `sheng` 验证 MiPPS 65W 快充及 `charge_control_end_threshold=65` 停充边界（`capacity=65`、`status=Not charging`、`bat/current_now=0 uA`、USB bypass `8.98V/344mA`）。

---

## 7. 测后内核日志复核

完成以上手动测试后，在主机或设备本地运行一次只读日志校验，确认手动操作全程无新增内核异常：

```bash
# 从开发机 SSH 复核
SHENG_HOST=<user@host> bash scripts/sheng-test/run.sh --modules 01-boot-log --profile readonly

# 或在 sheng 本机直接运行
bash scripts/sheng-test/run.sh --local --modules 01-boot-log --profile readonly
```

如某项出现异常，可立刻采集一份完整故障快照便于定位：

```bash
SHENG_HOST=<user@host> bash scripts/sheng-test/run.sh --collect-diag /tmp/sheng-manual-diag
```

---

## 8. `sheng` 实测验收清单

### 已在 `sheng` 验证通过
- [x] 1. 刷新率切换（`144/120/90/60/30 Hz`）与 DP 副屏输出
- [x] 2. `mpv` / YouTube 8K 播放与扬声器外放
- [x] 3. GNOME `snapshot` 前/后摄预览、拍照与录像（需 `pipewire-libcamera`；前摄正立、肤色正常、30fps 流畅；后置景深 `ov02b1b` 已在线）
- [x] 4. 触摸屏正常（手写笔连笔呈点状已确认为上游 `ianchb/xiaomi-sheng-thp#2` 用户态问题，内核 `nt36532e_ts` 零丢帧）
- [x] 5. 手动睡眠 / 电源键唤醒进入 `s2idle` + DP 拔出后休眠唤醒与 USB 重连（`suspend_stats/success` 正常递增，0 次 USB PHY 超时 / `clk_disable_unprepare` / `WARNING:`；注：KDE 默认 `LidAction=64` 仅熄屏）
- [x] 6. MiPPS 65W 快充及 `charge_control_end_threshold=65` 停充（`capacity=65`、`status=Not charging`、`bat/current_now=0 uA`、USB bypass `8.98V/344mA`）
- [x] 7. `boot_b` 冷启动后 `01-boot-log` 复核（27/27 PASS，开机阶段 0 条内核 `err`）

### 实测记录模板（供 PR / Release / Issue 核销复用）

```markdown
- 内核版本：`7.3.6-sm8550`（已刷入 `boot_b` 冷启动验证）
- 自动化回归：`run.sh --profile full`（全模块通过，含冷启动 `01-boot-log` 27/27 PASS、`04-camera` 24/24 PASS、`05-suspend` 7/7 PASS）
- 手动验证：
  - [x] 1. 刷新率切换（30/60/90/120/144 Hz）与 DP 副屏输出：无黑闪/无 DSC 花屏
  - [x] 2. mpv / YouTube 8K 播放与扬声器外放：无黑闪/流畅/音频正常
  - [x] 3. 前/后摄预览、拍照与录像（snapshot + pipewire-libcamera）：前摄正立、肤色正常、30fps 流畅、后摄曝光正常
  - [x] 4. 触摸 / 键盘 / 触控板正常（手写笔断续点状属上游 ianchb/xiaomi-sheng-thp#2 用户态问题）
  - [x] 5. 手动 s2idle 与唤醒 + DP 拔出后休眠唤醒及 USB 重连：0 次 USB PHY 超时/clk 告警/WARNING，Wi-Fi 自动恢复
  - [x] 6. MiPPS 65W 快充与 65% 停充（capacity=65, Not charging, 0 uA, USB bypass 8.98V/344mA）
  - [x] 7. 测后与冷启动 `01-boot-log` 复核：开机阶段 0 条内核错误/告警
```
