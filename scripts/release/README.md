# sheng kernel release infrastructure

Builds the Xiaomi Pad 6S Pro (sheng, SM8550) kernel release artifacts and
publishes them as a GitHub Release on `awsl1414/sm8550-mainline`. The asset
set mirrors upstream (`ianchb/sm8550-mainline`) releases:

| Asset | Purpose |
|---|---|
| `linux-xiaomi-sheng.deb` | Kernel + modules (`/boot/Image.gz`, DTB, System.map, config, `/lib/modules/<kver>`) |
| `boot_sheng_dualboot.img` | `root=PARTLABEL=linux rootwait` |
| `boot_sheng_dualboot_plymouth.img` | Same, plus `quiet splash plymouth.ignore-serial-consoles fbcon=map:1` |
| `boot_sheng_singleboot.img` | `root=PARTLABEL=userdata rootwait` |
| `boot_sheng_singleboot_plymouth.img` | Same, plus the plymouth args |
| `sm8550.config` | Full config the kernel was built with |
| `kernelrelease` | Exact `uname -r` the build produced |
| `SHA256SUMS` | Checksums of the files above |

## Files

- `build.sh` — builds everything above into `out/` (Linux host with clang/lld).
  Run it from the repository root: `LLVM=-23 scripts/release/build.sh`.
  Requires GNU make >= 4.0, clang + lld + llvm tools, flex/bison/bc/openssl
  headers, python3 (for `mkbootimg`), and optionally `dpkg-deb`/`ar` and
  `ccache`.
- `sm8550.config` — the full kernel configuration used for release builds.
  It is derived from the upstream 7.3.4 release config and enables
  `QCOM_SMP2P_SLEEPSTATE=y`; the script verifies the device-critical symbols
  after `olddefconfig`.
- `mkbootimg` — AOSP `mkbootimg` (same copy as upstream).
- `notes/<tag>.md` — release notes passed to the workflow.
- `.github/workflows/release.yml` — builds on `ubuntu-24.04-arm` and publishes
  the GitHub Release.

## Releasing

1. Make sure the branch to release is `sheng-7.3.6` (default branch) and CI
   changes are merged.
2. Tag the release commit (lightweight tag, same as upstream `7.3.4`):

   ```sh
   git tag 7.3.6 origin/sheng-7.3.6
   git push origin 7.3.6
   ```

3. Run the workflow (needs Actions write permission, which the `contents: write`
   job permission grants to the default `GITHUB_TOKEN`):

   ```sh
   gh workflow run release.yml -R awsl1414/sm8550-mainline \
     -f tag=7.3.6 -f branch=sheng-7.3.6 -f llvm_version=23 \
     -f notes_file=scripts/release/notes/7.3.6.md
   ```

4. Verify the release assets and `SHA256SUMS` after the run:

   ```sh
   gh release view 7.3.6 -R awsl1414/sm8550-mainline
   ```

The kernelrelease string follows `CONFIG_LOCALVERSION_AUTO=y`: the build
workflow fetches the annotated stable tag `v<version>` from `gregkh/linux`
(if it is not already in the repository), so `uname -r` comes out like
`7.3.6-sm8550-00104-g<sha>`, matching upstream numbering.

## Local build

```sh
LLVM=-23 scripts/release/build.sh          # logs to stdout, artifacts in out/
ls out/
```

Set `OUT_DIR=/path` to change the output directory, `CONFIG_FILE=...` to
build with a different config, and `CCACHE=0` to bypass ccache.
