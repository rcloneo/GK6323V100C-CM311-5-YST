# CM311-5 YST（GK6323V100C）Linux 6.18.y + Debian 13 适配与线刷包构建

本仓库在 [HiSilicon-Development/GK6323V100C](https://github.com/HiSilicon-Development/GK6323V100C)
的 `CM311-5S-ZG` 拓扑基础上，新增 **RTL8761BTV 蓝牙节点**，面向
**中国移动 CM311-5 YST（GK6323V100C，2+16G，无 Wi-Fi，蓝牙 RTL8761BTV）** 的初步适配；
并通过 GitHub Actions 云端交叉编译内核、开源 TF-A BL31、Debian 13 ARM64 rootfs 及 HiTool 5 分区线刷包。

> ⚠️ **状态：初步适配，尚未实机验证。** YST 的 DDR 类型/开放上限、蓝牙 UART 引脚复用与复位/供电 GPIO
> 三项关键参数仍需从实机 dump 确认。**首次刷机前必须完整备份原机 eMMC，并保留 UART0 调试串口。**

---

## 1. 硬件参数与证据链

| 项目 | 取值 / 状态 | 来源 |
| --- | --- | --- |
| SoC | GK6323V100C（四核 Cortex-A55, Mali-450） | `gk6323v100c.dtsi` |
| DDR | 2 GiB 物理；DTS 暂沿用 ZG 的 1792 MiB 开放窗口（**待实机确认**） | `CM311-5S-ZG.md` |
| eMMC | 16 GB，沿用 8-bit HS200 200 MHz 时序（**待实机确认**） | ZG DTS |
| 蓝牙 | RTL8761BTV，BT-only，HS-UART + H5 三线协议 | 当贝 4.0 TTL 包 `vendor.img:etc/bluetooth/rtkbt.conf` (`BtDeviceNode=?/dev/ttyAMA1:H5`) |
| 蓝牙串口 | 推断 `uart2`（`0xf8b02000`，IRQ SPI51）→ `/dev/ttyAMA1`（**待实机确认**） | 当贝 `dtbo.img` `/aliases` + `amba-pl011.c` `of_alias_get_id` |
| 蓝牙复位 GPIO | 原厂经私有 UPIO 机制控制，脚位未公开（**待实机确认**） | `libbt-vendor-rtk.so` / `board.xml` |
| 蓝牙固件 | `rtl_bt/rtl8761b_fw.bin` + `rtl8761b_config.bin`（Debian `firmware-realtek`） | `btrtl.c` + 当贝 `vendor.img:firmware/rtl8761b_*` |
| Wi-Fi | 无；`&sdio` 与 `wlan_pwrseq` 已禁用 | YST 硬件规格 |
| 遥控 | 按需求不适配（不启用蓝牙 HID / 按键表） | 需求约定 |

详细拓扑与证据链见 [`docs/CM311-5-YST-蓝牙初步适配.md`](docs/CM311-5-YST-蓝牙初步适配.md)。

## 2. 仓库结构

| 路径 | 说明 |
| --- | --- |
| `dts/gk6323v100c-cm311-5-yst.dts` | 板级 DTS（`compatible = "chinamobile,cm311-5-yst", "goke,gk6323v100c"`） |
| `dts/gk6323v100c-cm311-5-yst-bt.dtsi` | RTL8761BTV 蓝牙节点片段（`aliases.serial1 = &uart2`、`&uart2`、serdev 候选节点） |
| `configs/cm311_5yst_defconfig` | 基于 `cm311_5s_defconfig` 增补 HCIUART/H5 配置 |
| `scripts/kernel.py` | 在组织 `build` 仓库基础上新增 `cm311-5yst` 板型支持 |
| `scripts/build-lineflash.sh` | 云端构建主脚本（内核 + TF-A BL31 + debootstrap rootfs + HiTool 打包） |
| `scripts/assemble-hitool.py` | 生成 5 分区镜像、`full.xml` 与 `SHA256SUMS` |
| `.github/workflows/build.yml` | GitHub Actions 构建流程与产物上传 |

## 3. 分区布局（16 GB eMMC）

| 分区 | 名称 | 起始 | 容量 | 烧录 |
| --- | --- | ---: | ---: | --- |
| `mmcblk0p1` | `fastboot` | 0 MiB | 1 MiB | `Sel=0`，**须使用 YST 本机原厂引导，本仓库不分发** |
| `mmcblk0p2` | `bootargs` | 1 MiB | 1 MiB | `Sel=1`，5 分区 `blkdevparts` + `bootcmd` |
| `mmcblk0p3` | `hwconfig` | 2 MiB | 1 MiB | `Sel=0`，**绝不覆盖 MAC/SN** |
| `mmcblk0p4` | `kernel` | 3 MiB | 16 MiB | `Sel=1`，2 MiB BL31 + 64 KiB DTB + ≤8 MiB gzip uImage |
| `mmcblk0p5` | `rootfs` | 19 MiB | 剩余全部 | `Sel=1`，Debian 13 ARM64 ext4，首次开机自动扩容 |

`bootcmd` 与内核构建保持与 ZG 一致：
`mmc read 0 0x08020000 0x1800 0x1000; mmc read 0 0x00020000 0x2800 0x80; mmc read 0 0x01000000 0x2880 0x4000; bootm 0x01000000 - 0x00020000`

## 4. 构建与刷机

1. 在 GitHub 仓库 **Actions** 页手动触发 `Build CM311-5 YST line-flash package`（或推送到 `main` 自动触发）。
2. 下载产物 `HiTool-Debian13-CM311-5-YST`，解压。
3. 将 YST 原机备份的 `fastboot.img` 放入同目录；如需烧录 p1 则在 `full.xml` 中把 `fastboot` 的 `Sel` 改为 `1`。
   **`hwconfig` 始终保持 `Sel=0`。**
4. HiTool 选择 eMMC 烧录，**关闭「启动自动更新 bootargs 中分区表信息」**。
5. 刷机前执行 `sha256sum -c SHA256SUMS`。
6. 开机后通过 UART0（115200 8N1）观察启动日志；确认 `ttyAMA1` 与复位 GPIO 后编辑
   `/etc/default/rtl8761btv` 并启用 `rtl8761btv.service`。

本机复现构建（Linux amd64，需 root）：
```bash
sudo bash scripts/build-lineflash.sh
```

## 5. 合规说明

本仓库仅包含自研适配文件与开源构建脚本，**不含**任何原厂闭源引导（`fastboot.bin`、`bl31.bin`、
`bootargs.bin`）、Android 分区镜像或设备身份数据（MAC/SN）。RTL8761BTV 固件通过 Debian 官方
`firmware-realtek`（`non-free-firmware`）在 rootfs 中分发，不随仓库提交二进制文件。
