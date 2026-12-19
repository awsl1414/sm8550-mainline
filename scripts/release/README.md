# sheng 内核发布构建说明

用于构建小米平板 6S Pro（`sheng`，SM8550）内核发布产物，并通过 GitHub Actions 发布到 `awsl1414/sm8550-mainline` 的 GitHub Release。产物集合与上游（`ianchb/sm8550-mainline`）保持一致：

| 产物 | 用途 |
|---|---|
| `linux-xiaomi-sheng.deb` | 内核与模块包（`/boot/Image.gz`、DTB、`System.map`、config、`/lib/modules/<kver>`） |
| `boot_sheng_dualboot.img` | `root=PARTLABEL=linux rootwait` |
| `boot_sheng_dualboot_plymouth.img` | 同上，附加 `quiet splash plymouth.ignore-serial-consoles fbcon=map:1` |
| `boot_sheng_singleboot.img` | `root=PARTLABEL=userdata rootwait` |
| `boot_sheng_singleboot_plymouth.img` | 同上，附加 plymouth 启动参数 |
| `sm8550.config` | 实际参与构建的完整内核配置 |
| `kernelrelease` | 本次构建产出的精确 `uname -r` 字符串 |
| `SHA256SUMS` | 上述全部产物的 SHA-256 校验值 |

## 目录文件

- `build.sh` — 在 Linux 构建机上使用 clang/lld 生成上述全部产物到 `out/`。
  从仓库根目录执行：默认无后缀工具链用 `scripts/release/build.sh`（`LLVM=1`），带版本号后缀工具链用 `LLVM=-23 scripts/release/build.sh`。
  必需依赖：
  - GNU `make` >= 4.0、`flex`、`bison`、`bc`、OpenSSL/libelf/gmp 开发头文件
  - `kmod`、`cpio`、`rsync`、`zstd`、`xz-utils`
  - `clang`、`ld.lld`、`llvm-ar`、`llvm-strip`
  - `dwarves`（`pahole`，用于 `DEBUG_INFO_BTF` / `DEBUG_INFO_BTF_MODULES`）
  - `dpkg-deb`（必需，直接通过 `dpkg-deb --build --root-owner-group` 打包 `.deb`，不再保留非 Linux 回退逻辑）
  - `sha256sum`（coreutils）、`python3`（供 `mkbootimg` 使用）
  - 可选：`ccache`（默认 `CCACHE=auto` 自动启用，设 `CCACHE=0` 关闭）
- `sm8550.config` — **唯一内核配置真相源（SSOT）**（`arch/arm64/configs/sm8550.config` 副本已移除）。
  `build.sh` 在 `olddefconfig` 之后通过 `REQUIRED_CONFIG` 强制校验设备与安全关键符号（包含 `QCOM_SMP2P_SLEEPSTATE=y`、`DEBUG_INFO_BTF=y`、`EXT4_FS=y`、`BPF_LSM=y`、`QCOM_SPMI_TEMP_ALARM=y`、`CFI=y`、`CFI_PERMISSIVE=n`、`SECURITY_YAMA=y`、`ZSWAP_DEFAULT_ON=y`、`ZSWAP_SHRINKER_DEFAULT_ON=y` 等），任一缺失或值不符即中止构建。
- `mkbootimg` — AOSP `mkbootimg`。
- `notes/<tag>.md` — 传给发布工作流的简体中文发版说明。
- `.github/workflows/release.yml` — 在 `ubuntu-24.04-arm` 上构建并发布 GitHub Release（APT LLVM 源使用 HTTPS 与 `/etc/apt/keyrings/llvm-snapshot.gpg`；先恢复再配置 `ccache`；Action 固定到完整 commit SHA；`run:` 中全部输入与输出通过 `env:` 传递）。

### 打包裁剪说明

`modules_install` 使用 `INSTALL_MOD_STRIP=1`（对应 kbuild `--strip-debug`），在显著缩减 `linux-xiaomi-sheng.deb` 体积的同时保留 `.BTF` 段，确保 BPF LSM 等运行时能力正常可用。

## 发布流程

1. 确认目标分支（如 `sheng-7.3.6`）已合入最新构建与 CI 变更。
2. 为发布提交打 tag（轻量 tag）：

   ```sh
   git tag 7.3.6 origin/sheng-7.3.6
   git push origin 7.3.6
   ```

3. 手动触发发布工作流（任务具备 `contents: write` 权限）：

   ```sh
   gh workflow run release.yml -R awsl1414/sm8550-mainline \
     -f tag=7.3.6 -f branch=sheng-7.3.6 -f llvm_version=23 \
     -f notes_file=scripts/release/notes/7.3.6.md
   ```

   工作流发布行为约束：
   - `notes_file` 严格校验：非空但对应文件不存在时直接报 `::error::` 并失败退出，禁止静默回退到仅 changelog 链接。
   - `draft` 与 `make_latest` 严格互斥：仅在 `draft` 不为 `true` 且 `make_latest` 为 `true` 时设置 `--latest`；更新已有 Release 时使用显式 `if/elif` 分支，避免 `make_latest=false` 在 `set -euo pipefail` 下误触发非零退出。

4. 发布完成后核对 Release 资产与 `SHA256SUMS`：

   ```sh
   gh release view 7.3.6 -R awsl1414/sm8550-mainline
   ```

`kernelrelease` 遵循 `CONFIG_LOCALVERSION_AUTO=y`：工作流会在缺失时从 `gregkh/linux` 拉取带注解的稳定版 tag `v<version>`，使 `uname -r` 形如 `7.3.6-sm8550-NNNNN-g<sha>`。

## 本地构建

```sh
scripts/release/build.sh            # 无后缀 LLVM (clang/lld)，产物输出到 out/
LLVM=-23 scripts/release/build.sh   # 指定带后缀 LLVM，如 clang-23 / ld.lld-23
ls out/
```

可通过环境变量调整行为：`OUT_DIR=/path` 修改输出目录，`CONFIG_FILE=...` 指定其他配置文件，`CCACHE=0` 禁用 ccache。
