#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build the CM311-5 YST kernel + Debian 13 ARM64 rootfs + HiTool 5-partition package.
# Run on Debian/Ubuntu amd64 with root privileges (GitHub Actions ubuntu-24.04).
set -Eeuo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WS="${WORKSPACE:-$ROOT/workspace}"
OUT="${OUT_DIR:-$ROOT/out}"

KERNEL_REPO=${KERNEL_REPO:-https://github.com/HiSilicon-Development/linux-6.18.y.git}
KERNEL_SHA=${KERNEL_SHA:-0085ed4c56109e88892d7d08b5793d029fa3d25b}
TFA_REPO=${TFA_REPO:-https://github.com/HiSilicon-Development/trusted-firmware-a.git}
TFA_SHA=${TFA_SHA:-60bbf104e6e98af739cd6e3b86a8c8d654dcb730}
BUILD_REPO=${BUILD_REPO:-https://github.com/HiSilicon-Development/build.git}
BUILD_SHA=${BUILD_SHA:-31b37da58f2518d316899bab36b0962685bce22a}

DEBIAN_MIRROR=${DEBIAN_MIRROR:-http://deb.debian.org/debian}
DEBIAN_SUITE=${DEBIAN_SUITE:-trixie}
ROOTFS_SIZE_MIB=${ROOTFS_SIZE_MIB:-1024}

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 1; }; }

install_host_deps() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends \
    build-essential git python3 pkg-config bc bison flex rsync perl \
    libssl-dev libelf-dev clang llvm lld \
    gcc-aarch64-linux-gnu g++-aarch64-linux-gnu binutils-aarch64-linux-gnu \
    device-tree-compiler u-boot-tools kmod \
    debootstrap qemu-user-static binfmt-support e2fsprogs dosfstools
  update-binfmts --enable qemu-aarch64 || true
}

checkout() {
  local url=$1 sha=$2 dir=$3
  if [[ ! -d "$dir/.git" ]]; then
    git clone --quiet --filter=blob:none --no-checkout "$url" "$dir"
  fi
  git -C "$dir" fetch --quiet --depth=1 origin "$sha"
  git -C "$dir" checkout --quiet --detach FETCH_HEAD
  echo "checked out $dir @ $sha"
}

prepare_sources() {
  mkdir -p "$WS" "$OUT"
  checkout "$KERNEL_REPO" "$KERNEL_SHA" "$WS/kernel"
  checkout "$TFA_REPO" "$TFA_SHA" "$WS/tf-a"
  checkout "$BUILD_REPO" "$BUILD_SHA" "$WS/scripts"
  cp "$ROOT/dts/"*.dts "$ROOT/dts/"*.dtsi "$WS/kernel/arch/arm64/boot/dts/goke/"
  cp "$ROOT/configs/cm311_5yst_defconfig" "$WS/kernel/arch/arm64/configs/"
  cp "$ROOT/scripts/kernel.py" "$WS/scripts/kernel.py"
}

build_kernel() {
  (cd "$WS" && python3 scripts/kernel.py --target kernel --boards cm311-5yst --el3 tfa --jobs "$(nproc)")
  local kdir="$WS/out/kernel/cm311-5yst"
  for f in bl31.bin gk6323v100c-cm311-5-yst.dtb kernel.uImage modules.tar.gz Image; do
    [[ -s "$kdir/$f" ]] || { echo "kernel build did not produce $f" >&2; exit 1; }
  done
}

build_rootfs() {
  local rootfs="$WS/rootfs"
  if [[ -d "$rootfs/lib/modules" ]]; then
    echo "rootfs already populated: $rootfs"
    return 0
  fi
  mkdir -p "$rootfs"
  # bluez / bluetooth / firmware-realtek are installed after the second stage
  # via dpkg -x to avoid postinst service startup inside a QEMU chroot.
  local incl="ca-certificates,iptables,iproute2,isc-dhcp-client,kmod,udev,openssh-server,e2fsprogs,procps,nano,less,systemd-sysv,net-tools,iputils-ping,bash-completion"
  debootstrap --arch=arm64 --foreign \
    --components=main,contrib,non-free,non-free-firmware \
    --include="$incl" "$DEBIAN_SUITE" "$rootfs" "$DEBIAN_MIRROR"
  cp /usr/bin/qemu-aarch64-static "$rootfs/usr/bin/" 2>/dev/null || true
  chroot "$rootfs" /debootstrap/debootstrap --second-stage

  # Download BlueZ and Realtek firmware .debs on the host with an isolated apt
  # root, then extract with dpkg -x. No chroot/ maintainer scripts are run.
  local debroot="$WS/debroot"
  mkdir -p "$debroot/etc/apt/sources.list.d" \
           "$debroot/var/lib/apt/lists/partial" \
           "$debroot/var/cache/apt/archives/partial" \
           "$debroot/var/lib/dpkg"
  touch "$debroot/var/lib/dpkg/status"
  printf 'deb [arch=arm64 signed-by=%s] %s %s main contrib non-free non-free-firmware\n' \
    "$rootfs/usr/share/keyrings/debian-archive-keyring.gpg" \
    "$DEBIAN_MIRROR" "$DEBIAN_SUITE" > "$debroot/etc/apt/sources.list"
  local apt_opts=(
    -o "Dir=$debroot"
    -o "Dir::Etc::sourcelist=$debroot/etc/apt/sources.list"
    -o Dir::Etc::sourceparts=-
    -o APT::Architecture=arm64
    -o APT::Architectures=arm64
    -o "Dir::State::status=$debroot/var/lib/dpkg/status"
  )
  apt-get "${apt_opts[@]}" update -qq
  (cd "$debroot/var/cache/apt/archives" && \
    apt-get "${apt_opts[@]}" download bluez bluetooth firmware-realtek)
  for deb in "$debroot/var/cache/apt/archives/"*.deb; do
    dpkg -x "$deb" "$rootfs"
  done
  # dpkg -x turns usrmerge symlinks (/lib, /bin, /sbin) into real directories
  # when a package ships files under those legacy paths; restore them.
  for d in lib bin sbin lib64; do
    if [[ -d "$rootfs/$d" && ! -L "$rootfs/$d" && -d "$rootfs/usr/$d" ]]; then
      cp -a "$rootfs/$d/." "$rootfs/usr/$d/"
      rm -rf "$rootfs/$d"
      ln -s "usr/$d" "$rootfs/$d"
    fi
  done
  mkdir -p "$rootfs/var/lib/bluetooth"

  tar -xzf "$WS/out/kernel/cm311-5yst/modules.tar.gz" -C "$rootfs"
  local release
  release=$(grep '^CONFIG_LOCALVERSION=' "$WS/out/kernel/cm311-5yst/kernel.config" | sed 's/.*"\(.*\)"/\1/')
  release="$(make -s -C "$WS/kernel" kernelversion)$release"
  depmod -b "$rootfs" "$release"

  cat > "$rootfs/etc/hostname" <<'EOF'
cm311-5-yst
EOF
  cat > "$rootfs/etc/fstab" <<'EOF'
LABEL=CM311_ROOTFS / ext4 defaults,noatime 0 1
EOF
  cat > "$rootfs/etc/modules-load.d/bluetooth.conf" <<'EOF'
hci_uart
btrtl
EOF
  cat > "$rootfs/etc/default/rtl8761btv" <<'EOF'
# Fill in after confirming the YST board's Bluetooth reset/power GPIO.
# Format: <chip_gpio_number> <active_level:0|1>  (empty = skip GPIO pulse)
BT_RESET_GPIO=""
BT_RESET_ACTIVE=0
BT_TTY="ttyAMA1"
BT_SPEED="115200"
EOF
  cat > "$rootfs/usr/local/bin/rtl8761btv-init" <<'EOF'
#!/bin/sh
set -e
. /etc/default/rtl8761btv
if [ -n "$BT_RESET_GPIO" ]; then
  if [ ! -e "/sys/class/gpio/gpio$BT_RESET_GPIO" ]; then
    echo "$BT_RESET_GPIO" > /sys/class/gpio/export || true
  fi
  echo out > "/sys/class/gpio/gpio$BT_RESET_GPIO/direction" || true
  echo "$BT_RESET_ACTIVE" > "/sys/class/gpio/gpio$BT_RESET_GPIO/value" || true
  sleep 0.1
  echo "$((1 - BT_RESET_ACTIVE))" > "/sys/class/gpio/gpio$BT_RESET_GPIO/value" || true
  sleep 0.2
fi
# BlueZ hciattach H5 protocol; Realtek patch download requires rtk_hciattach
# if the firmware in /lib/firmware/rtl_bt needs to be loaded over H5.
exec /usr/bin/hciattach -n -s "$BT_SPEED" "/dev/$BT_TTY" h5
EOF
  chmod +x "$rootfs/usr/local/bin/rtl8761btv-init"
  cat > "$rootfs/etc/systemd/system/rtl8761btv.service" <<'EOF'
[Unit]
Description=RTL8761BTV H5 UART Bluetooth setup
After=udev.service
Wants=udev.service

[Service]
Type=simple
ExecStart=/usr/local/bin/rtl8761btv-init
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
  cat > "$rootfs/etc/systemd/system/resize-rootfs.service" <<'EOF'
[Unit]
Description=Expand root filesystem to fill -(rootfs) partition
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/sbin/resize2fs /dev/mmcblk0p5
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  # Enable units directly on the host (no chroot required)
  mkdir -p "$rootfs/etc/systemd/system/multi-user.target.wants" \
           "$rootfs/etc/systemd/system/getty.target.wants"
  ln -sf /lib/systemd/system/rtl8761btv.service \
    "$rootfs/etc/systemd/system/multi-user.target.wants/rtl8761btv.service"
  ln -sf /lib/systemd/system/resize-rootfs.service \
    "$rootfs/etc/systemd/system/multi-user.target.wants/resize-rootfs.service"
  ln -sf /lib/systemd/system/serial-getty@ttyAMA0.service \
    "$rootfs/etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service"
  # Lock root password for serial console safety
  sed -i 's/^root:[^:]*:/root:!:/' "$rootfs/etc/shadow"
  rm -f "$rootfs/usr/bin/qemu-aarch64-static"
}

assemble() {
  python3 "$ROOT/scripts/assemble-hitool.py" \
    --workspace "$WS" \
    --rootfs "$WS/rootfs" \
    --out "$OUT/lineflash" \
    --rootfs-size "$((ROOTFS_SIZE_MIB * 1024 * 1024))"
}

main() {
  need git make python3
  if [[ ${EUID:-0} -eq 0 ]]; then
    install_host_deps
  else
    echo "run as root (sudo $0)" >&2
    exit 1
  fi
  prepare_sources
  build_kernel
  build_rootfs
  assemble
  echo "DONE: $OUT/lineflash"
}

main "$@"
