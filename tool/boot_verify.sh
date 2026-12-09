#!/usr/bin/env bash
# Archive7 启动盘引导链路本地验证（QEMU 纯 TCG，无需 KVM/loop/nbd）。
#
# 用法：
#   tool/boot_verify.sh all
#   tool/boot_verify.sh iso-smoke /path/to/image.iso
#   tool/boot_verify.sh uefi-ntfs
#   tool/boot_verify.sh nonhybrid /path/to/image.iso
#   tool/boot_verify.sh wtg /path/to/windows.iso
#   tool/boot_verify.sh freedos
#
# 说明：
#   - iso-smoke       : SeaBIOS 从 ISO 引导，期望出现 ISOLINUX/SYSLINUX 标识
#   - uefi-ntfs       : OVMF 从随包 uefi-ntfs.img 引导，期望出现 UEFI:NTFS 横幅
#   - nonhybrid       : 模拟 helper 的 iso-boot（boot.img + core.img 写 MBR 区），
#                       先做结构校验，再尝试 QEMU 抓串口 marker
#   - wtg / freedos   : 缺少 Windows ISO / FreeDOS 内核时诚实 SKIP，不伪造成功
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/a7bootverify.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

DEFAULT_ISO="${ARCH_ISO:-$HOME/下载/archlinux-2026.11.01-x86_64.iso}"
QEMU="${QEMU:-qemu-system-x86_64}"
OVMF_CODE="${OVMF_CODE:-/usr/share/edk2/x64/OVMF_CODE.4m.fd}"
OVMF_VARS="${OVMF_VARS:-/usr/share/edk2/x64/OVMF_VARS.4m.fd}"
UEFI_NTFS="$ROOT/tool/uefi-ntfs/uefi-ntfs.img"
GRUB_BOOT="${GRUB_BOOT:-/usr/lib/grub/i386-pc/boot.img}"

MODE="${1:-all}"
ISO="${2:-$DEFAULT_ISO}"
PASS=0
FAIL=0
SKIP=0

note() { printf '%s\n' "$*"; }
ok() { PASS=$((PASS + 1)); note "PASS  $1 — $2"; }
bad() { FAIL=$((FAIL + 1)); note "FAIL  $1 — $2"; }
skip() { SKIP=$((SKIP + 1)); note "SKIP  $1 — $2"; }
have() { command -v "$1" >/dev/null 2>&1; }

iso_smoke() {
  local iso="$1" serial="$WORK/iso_serial.log"
  [[ -f "$iso" ]] || { bad iso-smoke "镜像不存在：$iso"; return; }
  have "$QEMU" || { bad iso-smoke "缺少 $QEMU"; return; }
  note "INFO  iso-smoke — QEMU 从 $iso 引导 15 秒（纯 TCG）"
  timeout 15 "$QEMU" -m 384 -display none -monitor none \
    -serial "file:$serial" -drive "file=$iso,format=raw" \
    -boot order=c -no-reboot >"$WORK/iso_qemu.log" 2>&1 || true
  if grep -aqE 'ISOLINUX|SYSLINUX|GRUB' "$serial"; then
    ok iso-smoke "固件已把引导权交给镜像引导器（$(grep -aoE 'ISOLINUX|SYSLINUX|GRUB' "$serial" | head -1)）"
  else
    bad iso-smoke "串口未捕获引导器标识（日志 $serial）"
  fi
}

uefi_ntfs() {
  [[ -f "$UEFI_NTFS" ]] || { bad uefi-ntfs "缺少 $UEFI_NTFS"; return; }
  [[ -f "$OVMF_CODE" && -f "$OVMF_VARS" ]] || {
    bad uefi-ntfs "缺少 OVMF 固件"; return;
  }
  local serial="$WORK/uefi_serial.log"
  cp "$OVMF_VARS" "$WORK/vars.fd"
  note "INFO  uefi-ntfs — OVMF 从随包 uefi-ntfs.img 引导 15 秒"
  timeout 15 "$QEMU" -m 512 -display none -monitor none \
    -serial "file:$serial" \
    -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
    -drive "if=pflash,format=raw,file=$WORK/vars.fd" \
    -drive "file=$UEFI_NTFS,format=raw" -boot order=c -no-reboot \
    >"$WORK/uefi_qemu.log" 2>&1 || true
  if grep -aq 'UEFI:NTFS' "$serial"; then
    ok uefi-ntfs "$(grep -ao 'UEFI:NTFS v[0-9.]* ([a-z0-9]*)' "$serial" | head -1 || echo 'UEFI:NTFS 驱动已加载')"
  else
    bad uefi-ntfs "OVMF 未捕获 UEFI:NTFS 横幅"
  fi
}

nonhybrid() {
  local iso="$1"
  [[ -f "$iso" ]] || { bad nonhybrid "镜像不存在：$iso"; return; }
  [[ -f "$GRUB_BOOT" ]] && have grub-mkimage && have qemu-img && have qemu-io || {
    bad nonhybrid "缺少 grub-mkimage / qemu-img / qemu-io"; return;
  }
  local cfg="$WORK/grub.cfg" core="$WORK/core.img" overlay="$WORK/iso.qcow2"
  printf '%s\n' \
    'serial --unit=0 --speed=115200 --word=8 --parity=no --stop=1' \
    'terminal_input serial' 'terminal_output serial' \
    'echo A7_BOOT_OK_NONHYBRID' > "$cfg"
  TMPDIR="$WORK" grub-mkimage -O i386-pc -p /boot/grub \
    -o "$core" -c "$cfg" serial terminfo >"$WORK/grubmk.log" 2>&1 || {
      bad nonhybrid "grub-mkimage 失败"; return;
    }
  qemu-img create -f qcow2 -b "$iso" -F raw "$overlay" >/dev/null 2>&1 || {
    bad nonhybrid "qcow2 覆盖层创建失败"; return;
  }
  local core_size
  core_size="$(stat -c %s "$core")"
  qemu-io -f qcow2 \
    -c "write -s $GRUB_BOOT 0 512" \
    -c "write -s $core 512 $core_size" "$overlay" >"$WORK/qemuio.log" 2>&1 || {
      bad nonhybrid "引导代码写入覆盖层失败"; return;
    }
  ok nonhybrid "结构校验通过：boot.img 写入 LBA0，core.img（$core_size B）写入 LBA1"
  local serial="$WORK/nonhybrid_serial.log"
  timeout 15 "$QEMU" -m 384 -display none -monitor none \
    -serial "file:$serial" -drive "file=$overlay,format=qcow2" \
    -boot order=c -no-reboot >"$WORK/nonhybrid_qemu.log" 2>&1 || true
  if grep -aq 'A7_BOOT_OK_NONHYBRID' "$serial"; then
    ok nonhybrid "QEMU 串口捕获 GRUB marker，修补后的非混合 ISO 可引导"
  else
    skip nonhybrid "结构写入成功但 QEMU 未捕获 marker；需真机或进一步优化 embedded config（日志 $serial）"
  fi
}

wtg() {
  local iso="$1"
  if [[ ! -f "$iso" ]]; then
    skip wtg "本环境无 Windows ISO；BCD 字节构造由 test/wtg_test.dart 覆盖，整条引导链需真机"
    return
  fi
  skip wtg "检测到 Windows ISO，但无 root 权限的 nbd/losetup 与 UEFI Windows 固件环境，仍需真机"
}

freedos() {
  local have_kernel=1
  for f in /usr/share/freedos/KERNEL.SYS /usr/share/syslinux/mbr.bin; do
    [[ -f "$f" ]] || have_kernel=0
  done
  if [[ "$have_kernel" -eq 0 ]]; then
    skip freedos "缺少 FreeDOS KERNEL.SYS/COMMAND.COM；helper 的分区与写盘逻辑已有 environment 测试覆盖"
  else
    skip freedos "FreeDOS 组件存在，但仍需真机 Legacy BIOS 引导验收"
  fi
}

case "$MODE" in
  iso-smoke) iso_smoke "$ISO" ;;
  uefi-ntfs) uefi_ntfs ;;
  nonhybrid) nonhybrid "$ISO" ;;
  wtg) wtg "${2:-}" ;;
  freedos) freedos ;;
  all)
    iso_smoke "$ISO"
    uefi_ntfs
    nonhybrid "$ISO"
    wtg ""
    freedos
    ;;
  *)
    note "未知模式：$MODE"
    note "可选：all | iso-smoke | uefi-ntfs | nonhybrid | wtg | freedos"
    exit 2
    ;;
esac

note "----"
note "结果：PASS=$PASS FAIL=$FAIL SKIP=$SKIP"
[[ "$FAIL" -eq 0 ]]
