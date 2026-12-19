#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# build.sh - build the Xiaomi Pad 6S Pro (sheng) release artifacts.
#
# Outputs (OUT_DIR, default: <repo>/out):
#   linux-xiaomi-sheng.deb               kernel + modules (Debian package layout)
#   boot_sheng_dualboot.img              root=PARTLABEL=linux
#   boot_sheng_dualboot_plymouth.img     root=PARTLABEL=linux + plymouth args
#   boot_sheng_singleboot.img            root=PARTLABEL=userdata
#   boot_sheng_singleboot_plymouth.img   root=PARTLABEL=userdata + plymouth args
#   sm8550.config                        the config the kernel was built with
#   kernelrelease                        the exact kernelrelease that was built
#   SHA256SUMS                           checksums of the files above
#
# Environment:
#   OUT_DIR      output directory (default: <repo>/out)
#   CONFIG_FILE  kernel config (default: scripts/release/sm8550.config)
#   LLVM         kbuild LLVM selector (default: 1; use e.g. -23 for clang-23)
#   JOBS         build jobs (default: nproc)
#   CCACHE       auto | 0  (use ccache when available)
#
# Run from anywhere; the script cd's to the repository root.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

OUT_DIR="${OUT_DIR:-$ROOT/out}"
CONFIG_FILE="${CONFIG_FILE:-$ROOT/scripts/release/sm8550.config}"
MKBOOTIMG="${MKBOOTIMG:-$ROOT/scripts/release/mkbootimg}"
LLVM="${LLVM:-1}"
JOBS="${JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)}"
CCACHE="${CCACHE:-auto}"

log() { printf '[build] %s\n' "$*"; }
die() { printf '[build] error: %s\n' "$*" >&2; exit 1; }

[[ -f "$CONFIG_FILE" ]] || die "config not found: $CONFIG_FILE"
[[ -f "$MKBOOTIMG" ]] || die "mkbootimg not found: $MKBOOTIMG"
command -v make >/dev/null 2>&1 || die "GNU make not found"
command -v python3 >/dev/null 2>&1 || die "python3 not found (required by mkbootimg)"

case "$OUT_DIR" in
  /|"$ROOT") die "refusing OUT_DIR=$OUT_DIR" ;;
esac
case "$OUT_DIR" in
  *..*) die "refusing OUT_DIR with '..': $OUT_DIR" ;;
esac

# ---- toolchain ------------------------------------------------------------
case "$LLVM" in
  1) SUFFIX="" ;;
  -*) SUFFIX="$LLVM" ;;
  *) die "unsupported LLVM=$LLVM (use 1 or -NN, e.g. -23)" ;;
esac
CLANG_BIN="clang${SUFFIX}"
CLANGXX_BIN="clang++${SUFFIX}"
LD_BIN="ld.lld${SUFFIX}"

command -v "$CLANG_BIN" >/dev/null 2>&1 || die "$CLANG_BIN not found (install clang or set LLVM)"
command -v "$LD_BIN" >/dev/null 2>&1 || die "$LD_BIN not found (install lld or set LLVM)"
command -v "llvm-ar${SUFFIX}" >/dev/null 2>&1 || die "llvm-ar${SUFFIX} not found (install llvm)"

MAKE_ARGS=(ARCH=arm64 LLVM="$LLVM")

CC_PREFIX=""
if [[ "$CCACHE" != "0" ]] && command -v ccache >/dev/null 2>&1; then
  export CCACHE_DIR="${CCACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ccache}"
  export CCACHE_SLOPPINESS="${CCACHE_SLOPPINESS:-file_macro,locale,time_macros}"
  mkdir -p "$CCACHE_DIR"
  if [[ -n "${CCACHE_MAXSIZE:-}" ]]; then
    ccache --max-size="$CCACHE_MAXSIZE" >/dev/null 2>&1 || true
  fi
  CC_PREFIX="ccache "
  MAKE_ARGS+=(CC="${CC_PREFIX}${CLANG_BIN}" HOSTCC="${CC_PREFIX}${CLANG_BIN}" HOSTCXX="${CC_PREFIX}${CLANGXX_BIN}")
  log "ccache enabled: $CCACHE_DIR"
fi

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@"
  else
    shasum -a 256 "$@"
  fi
}

say_tool() {
  printf '[build] %-12s %s\n' "$1" "$2"
}
say_tool "CC" "$("${CLANG_BIN}" --version | head -n1)"
say_tool "LD" "$("${LD_BIN}" --version | head -n1)"
say_tool "config" "$CONFIG_FILE"

# ---- configure ------------------------------------------------------------
cp "$CONFIG_FILE" "$ROOT/.config"
make -s "${MAKE_ARGS[@]}" olddefconfig

check_cfg() {
  local spec="$1" sym="${1%%=*}" want="${1#*=}" got
  sym="${sym#CONFIG_}"
  got="$(sed -n "s/^CONFIG_${sym}=//p" "$ROOT/.config" | head -n1)"
  if [[ "$want" == "n" ]]; then
    [[ -z "$got" || "$got" == "n" ]] || die "$sym: expected n, got $got"
  else
    [[ "$got" == "$want" ]] || die "$sym: expected $want, got ${got:-<unset>}"
  fi
}

# Device-critical symbols. If one of these disappears after olddefconfig the
# resulting kernel is not a valid sheng release.
REQUIRED_CONFIG=(
  QCOM_SMP2P_SLEEPSTATE=y
  DRM_PANEL_NOVATEK_NT36532E=y
  TOUCHSCREEN_NT36532E_SPI=m
  HID_NANOSIC_WN8030=m
  FPC1553=m
  TYPEC_MUX_PS5169=y
  TYPEC_MUX_FSA4480=y
  SND_SOC_WCD938X_SDW=m
  SND_SOC_CS35L43_I2C=m
  QCOM_PMIC_GLINK=y
  UCSI_PMIC_GLINK=y
  QCOM_TSENS=y
  QCOM_SPMI_ADC5_GEN3=y
  QCOM_SPMI_ADC_TM5_GEN3=y
  DRM_MSM=y
  SCSI_UFS_QCOM=y
  DEBUG_INFO_BTF=y
)
for spec in "${REQUIRED_CONFIG[@]}"; do
  check_cfg "$spec"
done
log "config checks passed (${#REQUIRED_CONFIG[@]} symbols)"

grep -q '^CONFIG_LOCALVERSION_AUTO=y$' "$ROOT/.config" \
  || log "warning: CONFIG_LOCALVERSION_AUTO is not set; kernelrelease will lack the git suffix"
grep -q '^CONFIG_LOCALVERSION="-sm8550"$' "$ROOT/.config" \
  || log "warning: CONFIG_LOCALVERSION is not \"-sm8550\""

# ---- build ----------------------------------------------------------------
log "building kernel (jobs=$JOBS)"
make -j"$JOBS" "${MAKE_ARGS[@]}"

KVER="$(make -s "${MAKE_ARGS[@]}" kernelrelease)"
[[ -n "$KVER" ]] || die "kernelrelease is empty"
log "kernelrelease: $KVER"

[[ -f arch/arm64/boot/Image.gz ]] || die "missing arch/arm64/boot/Image.gz"
[[ -f arch/arm64/boot/dts/qcom/sm8550-xiaomi-sheng.dtb ]] || die "missing sm8550-xiaomi-sheng.dtb"
[[ -f System.map ]] || die "missing System.map"

# ---- package .deb ---------------------------------------------------------
log "packaging kernel modules and deb"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
STAGE="$OUT_DIR/.staging"
PKGDIR="$STAGE/linux-xiaomi-sheng"
mkdir -p "$PKGDIR/boot" "$PKGDIR/DEBIAN"

make -j"$JOBS" "${MAKE_ARGS[@]}" INSTALL_MOD_PATH="$PKGDIR" modules_install
rm -rf "$PKGDIR/lib/modules/${KVER}/build" "$PKGDIR/lib/modules/${KVER}/source"
[[ -d "$PKGDIR/lib/modules/$KVER" ]] || die "modules_install did not create lib/modules/$KVER"

install -Dm644 arch/arm64/boot/Image.gz "$PKGDIR/boot/Image.gz"
install -Dm644 arch/arm64/boot/dts/qcom/sm8550-xiaomi-sheng.dtb "$PKGDIR/boot/sm8550-xiaomi-sheng.dtb"
install -Dm644 "$ROOT/.config" "$PKGDIR/boot/config-$KVER"
install -Dm644 System.map "$PKGDIR/boot/System.map-$KVER"

IMAGE_DTB="$STAGE/Image.gz-dtb_sheng"
cat arch/arm64/boot/Image.gz \
    arch/arm64/boot/dts/qcom/sm8550-xiaomi-sheng.dtb \
    > "$IMAGE_DTB"
install -Dm644 "$IMAGE_DTB" "$PKGDIR/boot/Image.gz-dtb_sheng"

cat > "$PKGDIR/DEBIAN/control" <<EOF
Package: linux-xiaomi-sheng
Version: ${KVER}
Architecture: arm64
Maintainer: awsl1414 <3030994569@qq.com>
Section: kernel
Description: Kernel and Modules for Xiaomi Pad 6S Pro (sheng)
EOF

DEB="$OUT_DIR/linux-xiaomi-sheng.deb"
if command -v dpkg-deb >/dev/null 2>&1; then
  dpkg-deb --build --root-owner-group "$PKGDIR" "$DEB" >/dev/null
else
  # Minimal fallback for hosts without dpkg (e.g. Arch build machines).
  # Writes the ar archive directly: GNU ar on macOS adds a __.SYMDEF member
  # and ranlib noise, which makes the result unreadable for dpkg/bsdtar.
  command -v tar >/dev/null 2>&1 || die "need dpkg-deb or tar to build the deb"
  tmpd="$(mktemp -d)"
  printf '2.0\n' > "$tmpd/debian-binary"
  tar --owner=0 --group=0 --numeric-owner -C "$PKGDIR/DEBIAN" -czf "$tmpd/control.tar.gz" .
  tar --owner=0 --group=0 --numeric-owner -C "$PKGDIR" --exclude=./DEBIAN -czf "$tmpd/data.tar.gz" .
  python3 - "$tmpd" "$DEB" <<'PYEOF'
import os, sys
tmpd, out_path = sys.argv[1], sys.argv[2]
with open(out_path, "wb") as out:
    out.write(b"!<arch>\n")
    for name in ("debian-binary", "control.tar.gz", "data.tar.gz"):
        data = open(os.path.join(tmpd, name), "rb").read()
        hdr = f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n".encode()
        if len(hdr) != 60:
            raise SystemExit(f"bad ar header length for {name}")
        out.write(hdr)
        out.write(data)
        if len(data) % 2:
            out.write(b"\n")
PYEOF
  rm -rf "$tmpd"
fi
log "built $DEB"

# ---- boot images ----------------------------------------------------------
log "building boot images"
PLY_ARGS="quiet splash plymouth.ignore-serial-consoles fbcon=map:1"

make_bootimg() {
  local name="$1" cmdline="$2"
  python3 "$MKBOOTIMG" \
    --kernel "$IMAGE_DTB" \
    --cmdline "$cmdline" \
    --base 0x00000000 \
    --kernel_offset 0x00008000 \
    --tags_offset 0x01e00000 \
    --pagesize 4096 \
    --id \
    -o "$OUT_DIR/boot_sheng_${name}.img" >/dev/null
  log "built boot_sheng_${name}.img (cmdline: $cmdline)"
}

# rootwait: avoids the root=PARTLABEL= race that can panic before the display
# comes up (archlinux-sheng patches upstream images with it as well).
make_bootimg dualboot            "root=PARTLABEL=linux rootwait"
make_bootimg dualboot_plymouth   "root=PARTLABEL=linux ${PLY_ARGS} rootwait"
make_bootimg singleboot          "root=PARTLABEL=userdata rootwait"
make_bootimg singleboot_plymouth "root=PARTLABEL=userdata ${PLY_ARGS} rootwait"

# ---- release config + checksums -------------------------------------------
rm -rf "$STAGE"
printf '%s\n' "$KVER" > "$OUT_DIR/kernelrelease"
cp "$ROOT/.config" "$OUT_DIR/sm8550.config"

(
  cd "$OUT_DIR"
  sha256 \
    boot_sheng_dualboot.img \
    boot_sheng_dualboot_plymouth.img \
    boot_sheng_singleboot.img \
    boot_sheng_singleboot_plymouth.img \
    linux-xiaomi-sheng.deb \
    sm8550.config \
    kernelrelease \
    > SHA256SUMS
)

log "artifacts:"
( cd "$OUT_DIR" && ls -lh boot_sheng_*.img linux-xiaomi-sheng.deb sm8550.config kernelrelease SHA256SUMS )
log "done (kernelrelease: $KVER)"
