#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Assemble the HiTool 5-partition line-flash package for CM311-5 YST.

Partition layout (identical to CM311-5S-ZG, rootfs sized for 16 GB eMMC):
  p1 fastboot  0M   1M   Sel=0  (supply the original YST fastboot locally)
  p2 bootargs  1M   1M   Sel=1  (generated U-Boot env with 5-partition blkdevparts)
  p3 hwconfig  2M   1M   Sel=0  (device identity, never flash a shared image)
  p4 kernel    3M  16M   Sel=1  (2M BL31 + 64K DTB + <=8M gzip uImage)
  p5 rootfs   19M    -   Sel=1  (Debian 13 ARM64 ext4, first-boot resize2fs)

No proprietary bootloader or device identity image is generated or distributed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import zlib

MIB = 1 << 20
ATF_SLOT = 2 * MIB
DTB_SLOT = 64 << 10
KERNEL_PART = 16 * MIB
ROOTFS_IMAGE_SIZE = 1024 * MIB  # expands to the whole -(rootfs) partition on first boot

BOOTCMD = (
    "mmc read 0 0x08020000 0x1800 0x1000; "
    "mmc read 0 0x00020000 0x2800 0x80; "
    "mmc read 0 0x01000000 0x2880 0x4000; "
    "bootm 0x01000000 - 0x00020000"
)
BLKDEVPARTS = "mmcblk0:1M(fastboot),1M(bootargs),1M(hwconfig),16M(kernel),-(rootfs)"
BOOTARGS = (
    "earlycon=pl011,0xf8b00000 console=ttyAMA0,115200n8 "
    + BLKDEVPARTS
    + " root=/dev/mmcblk0p5 rootfstype=ext4 rootwait rw net.ifnames=0"
)


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def make_env_image(size: int = MIB) -> bytes:
    """Standard U-Boot env block: 4-byte big-endian CRC32 + NUL-terminated env."""
    entries = [
        "bootdelay=0",
        "baudrate=115200",
        "bootcmd=" + BOOTCMD,
        "bootargs=" + BOOTARGS,
        "blkdevparts=" + BLKDEVPARTS,
        "stderr=serial",
        "stdin=serial",
        "stdout=serial",
    ]
    data = ("\0".join(entries) + "\0\0").encode("ascii")
    data = data.ljust(size - 4, b"\0")
    crc = zlib.crc32(data) & 0xFFFFFFFF
    return struct.pack(">I", crc) + data


def run(cmd):
    print("+", " ".join(map(str, cmd)), flush=True)
    subprocess.run(list(map(str, cmd)), check=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--workspace", type=Path, required=True)
    ap.add_argument("--rootfs", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--rootfs-size", type=int, default=ROOTFS_IMAGE_SIZE)
    args = ap.parse_args()

    board_dir = args.workspace / "out/kernel/cm311-5yst"
    out = args.out
    out.mkdir(parents=True, exist_ok=True)

    bl31 = board_dir / "bl31.bin"
    dtb = board_dir / "gk6323v100c-cm311-5-yst.dtb"
    uimage = board_dir / "kernel.uImage"
    for p in (bl31, dtb, uimage):
        if not p.is_file():
            raise SystemExit(f"missing required input: {p}")
    if not args.rootfs.is_dir():
        raise SystemExit(f"missing required rootfs directory: {args.rootfs}")

    bl31_data = bl31.read_bytes()
    dtb_data = dtb.read_bytes()
    uimage_data = uimage.read_bytes()
    if len(bl31_data) > ATF_SLOT:
        raise SystemExit("BL31 exceeds 2 MiB slot")
    if len(dtb_data) > DTB_SLOT:
        raise SystemExit("DTB exceeds 64 KiB slot")
    if DTB_SLOT + len(uimage_data) > KERNEL_PART - ATF_SLOT:
        raise SystemExit("DTB + uImage exceeds p4 payload window")

    # p4: 2 MiB BL31 + 64 KiB DTB + gzip ARM64 uImage, zero padded to 16 MiB
    kernel_part = bytearray(KERNEL_PART)
    kernel_part[:len(bl31_data)] = bl31_data
    kernel_part[ATF_SLOT:ATF_SLOT + len(dtb_data)] = dtb_data
    payload_off = ATF_SLOT + DTB_SLOT
    kernel_part[payload_off:payload_off + len(uimage_data)] = uimage_data
    kernel_img = out / "kernel.img"
    kernel_img.write_bytes(kernel_part)

    bootargs_img = out / "bootargs.img"
    bootargs_img.write_bytes(make_env_image())
    (out / "hwconfig.img").write_bytes(b"\xff" * MIB)

    # ext4 rootfs without root ownership leakage; first boot expands to -(rootfs)
    rootfs_img = out / "rootfs.img"
    if rootfs_img.exists():
        rootfs_img.unlink()
    run(["mkfs.ext4", "-F", "-q", "-L", "CM311_ROOTFS", "-d", args.rootfs,
         "-O", "^metadata_csum_seed", rootfs_img, f"{args.rootfs_size // MIB}M"])

    xml = f'''<?xml version="1.0" encoding="UTF-8" ?>
<Partition_Info ProgrammerFile="">
<Part Sel="0" PartitionName="fastboot" FlashType="emmc" FileSystem="none" Start="0" Length="1M" SelectFile="fastboot.img"/>
<Part Sel="1" PartitionName="bootargs" FlashType="emmc" FileSystem="none" Start="1M" Length="1M" SelectFile="bootargs.img"/>
<Part Sel="0" PartitionName="hwconfig" FlashType="emmc" FileSystem="none" Start="2M" Length="1M" SelectFile="hwconfig.img"/>
<Part Sel="1" PartitionName="kernel" FlashType="emmc" FileSystem="none" Start="3M" Length="16M" SelectFile="kernel.img"/>
<Part Sel="1" PartitionName="rootfs" FlashType="emmc" FileSystem="none" Start="19M" Length="{args.rootfs_size // MIB}M" SelectFile="rootfs.img"/>
</Partition_Info>
'''
    (out / "full.xml").write_text(xml, encoding="utf-8")

    readme = """# CM311-5 YST HiTool 5 分区线刷包（初步适配产物）

⚠️ 本包由云端交叉编译生成，YST 实机参数（DDR 类型/开放上限、蓝牙 UART 引脚复用、复位 GPIO）尚未确认，
首次刷机前务必完整备份原机 eMMC，并保留 UART0 串口救砖通道。

## 分区与烧录设置
- HiTool 选择 eMMC 烧录，**必须关闭**「启动自动更新 bootargs 中分区表信息」。
- `fastboot`（p1）：`Sel=0`，本包不包含原厂引导。请从 YST 本机备份 `fastboot.img` 放到本目录后按需勾选，
  或保持原机 p1 不刷。
- `hwconfig`（p3）：`Sel=0`，**绝不覆盖**，以保留本机 MAC / SN。
- `bootargs`（p2）：已写入 5 分区 `blkdevparts` 与 `bootcmd`（p4 前 2 MiB BL31 + 64 KiB DTB + gzip uImage）。
- `kernel`（p4）：`2 MiB BL31 + 64 KiB DTB + kernel.uImage`，BL31 为开源 TF-A 构建产物。
  若 YST 原厂 handoff 与 ZG 不一致，须替换为 YST 本机 BL31。
- `rootfs`（p5）：Debian 13 ARM64 ext4，首次开机自动 `resize2fs` 扩容至剩余 eMMC 空间。

## 蓝牙（RTL8761BTV）
镜像已包含 `bluez` 与 `firmware-realtek`（`rtl_bt/rtl8761b_fw.bin` + `rtl8761b_config.bin`）。
须在实机确认复位 GPIO 与 UART 引脚复用后，编辑 `/etc/default/rtl8761btv` 并启用服务。
当前不考虑遥控器适配，未启用蓝牙 HID。

## 校验
刷机前请执行 `sha256sum -c SHA256SUMS`。
"""
    (out / "README_FLASH.txt").write_text(readme, encoding="utf-8")

    files = ["full.xml", "bootargs.img", "kernel.img", "rootfs.img", "hwconfig.img", "README_FLASH.txt"]
    sums = "".join(f"{sha256(out / name)}  {name}\n" for name in files)
    (out / "SHA256SUMS").write_text(sums, encoding="utf-8")
    meta = {
        "board": "cm311-5yst",
        "kernel_dtb": sha256(dtb),
        "kernel_uimage": sha256(uimage),
        "bl31": sha256(bl31),
        "bootcmd": BOOTCMD,
        "blkdevparts": BLKDEVPARTS,
        "rootfs_size_mib": args.rootfs_size // MIB,
    }
    (out / "metadata.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(sums, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
