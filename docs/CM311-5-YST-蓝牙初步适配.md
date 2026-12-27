# CM311-5 YST（GK6323V100C）蓝牙节点初步适配

> 基线文档：[CM311-5S-ZG 机型硬件与刷机文档](https://github.com/HiSilicon-Development/GK6323V100C/blob/main/devices/CM311-5S-ZG.md) 第 5 节「板级硬件连接拓扑」
> 取证依据：当贝 4.0 TTL 线刷包 `TTL线刷烧录固件`（`vendor.img`、`dtbo.img`、`bootargs.img` 等）与 `HiSilicon-Development` 组织 `linux-6.18.y`、`build`、`firmware`、`repo` 仓库
> 适配范围：仅蓝牙（RTL8761BTV），**不考虑遥控器适配**；YST 2+16G 与 ZG 2+8G 的内存/分区差异另行处理
> 状态：**初步适配（拓扑与节点草案）**——UART 实例为推断值，复位/供电 GPIO 与引脚复用待实机确认

---

## 1. 更新后的板级硬件连接拓扑

在 CM311-5S-ZG 拓扑的「存储与通信」分支下新增蓝牙子树，并标注 YST 与 ZG 的差异：

```text
CM311-5 YST / CM311-5S-ZG（GK6323V100C）
├── 显示与音频
│   ├── HDMI 2.0（4K60 10-bit HDR）<── histb-vdp + histb-hdmi-mv310
│   ├── HDMI 音频 / S/PDIF TX <── aiao[2] + spdif-tx
│   └── 模拟音频（AV 孔） <── aiao[0] + Tianlai V730 DAC
├── 媒体与图形
│   ├── Mali-450 GPU ──> /dev/dri/renderD128（lima）
│   ├── gk-vdec / histb-venc ──> 视频硬解与硬编（V4L2）
│   └── histb-vpss / jpgd / png / tde ──> 去隔行、缩放、图像硬解与 2D 加速
├── 存储与通信
│   ├── eMMC（8-bit HS200）──> /dev/mmcblk0
│   ├── SDIO 槽位（4-bit 50 MHz）──> mmc1（ZG：GPIO4_3 复位；YST 无 Wi-Fi 时禁用）
│   ├── 百兆网口（片内 EPHY）──> eth0
│   ├── USB 2.0 Host ──> OHCI / EHCI
│   └── 【新增】蓝牙 RTL8761BTV（BT-only，HS-UART + H5 三线协议）
│       ├── 传输链路：UART2（PL011，0xf8b02000，GIC_SPI 51，uart_clk 75 MHz）
│       │             ──> /dev/ttyAMA1（15.2 起，H5 协商后按 config 切换波特率）
│       ├── 固件：`/lib/firmware/rtl_bt/rtl8761b_fw.bin` + `rtl8761b_config.bin`
│       │          （或 `rtl8761bt_fw` + `rtl8761bt_config`，与用户态工具配套）
│       ├── 电源/复位：原厂经私有 UPIO 机制控制（`libbt-vendor-rtk.so` 中
│       │             `upio_set_bluetooth_power`）；board.xml 仅定义 LED GPIO5_4/GPIO5_0
│       │             ──> 复位/供电 GPIO 待 YST 实机确认
│       └── 主机接口：hci0（BlueZ；不启用蓝牙 HID / 遥控器键值映射）
└── 控制与调试
    ├── 调试串口 UART0 ──> /dev/ttyAMA0（115200 8N1）
    ├── 红外接收 ──> /dev/lirc0
    └── 电源绿灯 / 状态红灯 ──> GPIO5_4 / GPIO5_0
```

拓扑中「新增」之外部分与 `CM311-5S-ZG.md` 第 5 节保持一致；YST 取消 Wi-Fi 模块时 `&sdio` 与 `wlan_pwrseq` 应设为 `disabled`（或移除），不影响蓝牙链路。

---

## 2. 蓝牙硬件参数与证据链

| 项目 | 初步取值 | 证据来源 | 置信度 |
|---|---|---|---|
| 芯片型号 | Realtek RTL8761BTV（BT 5.0，BT-only） | `vendor.img`：`lib/libbt-vendor-rtk.so` 含 `RTL8761BTV`、`sw_is_rtl8761btv`；`lib/modules/rtk_btusb.ko` 固件名表含 `rtl8761bt_fw/config` | 高（机型前提） |
| 传输总线 | HS-UART，H5 三线协议 | `vendor.img`：`etc/bluetooth/rtkbt.conf` → `BtDeviceNode=?/dev/ttyAMA1:H5`；`etc/init/*.rc` → `chmod 600 /dev/ttyAMA1` | 高（通刷基线） |
| UART 实例 | **`uart2`（`serial@f8b02000`，GIC_SPI 51）** | 当贝 `dtbo.img` 的 `/aliases` 仅有 `uart0=f8b00000`、`uart2=f8b02000`、`uart3=f8b03000`；按 PL011 注册顺序推断 `ttyAMA1` = `uart2` | **中（推断，须实机确认）** |
| 串口编号锁定 | `aliases { serial1 = &uart2; }` | `amba-pl011.c:2818` 用 `of_alias_get_id(np, "serial")` 决定 `port.line`，显式 alias 可确保 `uart2` 固定注册为 `/dev/ttyAMA1` | 高（驱动机制确认） |
| 串口时钟 | `uart_clk` = 75 MHz（DTSO `clk_75m = 0x047868c0`） | `linux-6.18.y/arch/arm64/boot/dts/goke/gk6323v100c.dtsi:160,278-285`；当贝 DTBO 一致 | 高 |
| 固件（内核 btrtl） | `rtl_bt/rtl8761b_fw.bin`、`rtl_bt/rtl8761b_config.bin` | `linux-6.18.y/drivers/bluetooth/btrtl.c:222-224`（`hw_info = "rtl8761btv"`）；当贝 `vendor.img` 有 `firmware/rtl8761b_fw`(45,576 B) 与 `rtl8761b_config`(70 B) | 高 |
| 固件（Android HAL） | `rtl8761bt_fw`(46,192 B)、`rtl8761bt_config`(81 B) | 当贝 `vendor.img:firmware/`；`rtk_btusb.ko` 固件名表 | 高 |
| 复位/供电 GPIO | 私有 UPIO 机制；board.xml 未公开脚位 | `libbt-vendor-rtk.so` 含 `upio_init`、`upio_set_bluetooth_power`、`userial_set_bt_interface_state`；`etc/board.xml` 仅 `gpio5_4`(44)、`gpio5_0`(40) 用于 LED | **低（待实机确认）** |
| 引脚复用 | 由原厂引导/寄存器配置，内核无 pinctrl 驱动 | 当贝 `dtbo.img` 与 `gk6323v100c.dtsi` 均无 pinctrl 节点 | **低（待实机确认）** |

---

## 3. 设备树初步适配

完整片段见同目录 [`gk6323v100c-cm311-5-yst-bt.dtsi`](./gk6323v100c-cm311-5-yst-bt.dtsi)。集成方式：在新建板级 DTS `gk6323v100c-cm311-5-yst.dts`（由 `gk6323v100c-cm311-5s.dts` 派生，`compatible` 首项改为 `chinamobile,cm311-5-yst`）中 `#include "gk6323v100c-cm311-5-yst-bt.dtsi"`（片段内已设置 `aliases { serial1 = &uart2; }` 以固定 `ttyAMA1`），并同步调整 `memory@0`（YST 原厂开放给 Linux 的 DDR 上限须从实机读取，暂沿用 1792 MiB）；无 Wi-Fi 版本可将 `&sdio` 与 `wlan_pwrseq` 禁用。

两条可选实现路线：

1. **路线 A（推荐先验证）：用户态 `rtk_hciattach` + H5 line discipline**
   - 只需启用 `&uart2 { status = "okay"; }`；不依赖 PL011 serdev。
   - `hci_h5.c:1100+` 的 `h5_init()` 同时调用了 `hci_uart_register_proto(&h5p)`，H5 ldisc 仍可用；但 `CONFIG_BT_HCIUART_3WIRE` 在 Kconfig 中 `depends on BT_HCIUART_SERDEV` → `depends on SERIAL_DEV_BUS`，因此需开启 `CONFIG_SERIAL_DEV_BUS=y`（仅总线核心，不要求 PL011 实现 serdev controller）。
   - 上电先对蓝牙复位 GPIO 做低→高脉冲（待实机确认脚位），再执行 `rtk_hciattach -n -s 115200 ttyAMA1 rtk_h5`，固件放 `/lib/firmware/rtl_bt/`。
2. **路线 B（规范，改动较大）：内核 serdev**
   - `linux-6.18.y/drivers/tty/serial/amba-pl011.c` 当前**未实现 serdev controller**（无 `SERIAL_DEV_BUS` / `tty_port_register_device_serdev` 相关代码），须先为 PL011 补齐 serdev 支持。
   - 之后启用 `CONFIG_SERIAL_DEV_BUS=y`、`CONFIG_SERIAL_DEV_CTRL_TTYPORT=y`、`CONFIG_BT_HCIUART=m`、`CONFIG_BT_HCIUART_SERDEV=y`、`CONFIG_BT_HCIUART_RTL=y`、`CONFIG_BT_RTL=y`，并在 `&uart2` 下挂 `bluetooth { compatible = "realtek,rtl8761b-bt"; ... };`（`hci_h5.c:rtl_bluetooth_of_match` 已内置该 compatible，`h5_btrtl_setup` 会自动调用 `btrtl` 下载固件并按 `rtl8761b_config` 切换波特率）。
   - DTS 中可声明 `enable-gpios` / `device-wake-gpios` / `host-wake-gpios` / `reset-gpios`（`h5_serdev_probe` 用 `devm_gpiod_get_optional` 读取），具体脚位待实机确认。

---

## 4. 内核配置增补（相对 `cm311_5s_defconfig`）

现状：仅有 `CONFIG_BT=m`、`CONFIG_RFKILL=y`、`CONFIG_SERIAL_AMBA_PL011=y`、`CONFIG_SERIAL_AMBA_PL011_CONSOLE=y`；`CONFIG_EXTRA_FIRMWARE=""`（固件不内嵌内核，随 rootfs 分发）。

路线 A 最小增补：

```text
CONFIG_SERIAL_DEV_BUS=y
CONFIG_BT_HCIUART=m
CONFIG_BT_HCIUART_3WIRE=y
```

路线 B 额外增补（在 PL011 serdev 补丁合入后）：

```text
CONFIG_SERIAL_DEV_CTRL_TTYPORT=y
CONFIG_BT_HCIUART_SERDEV=y
CONFIG_BT_HCIUART_RTL=y
CONFIG_BT_RTL=m
```

用户态包：`bluez`（含 `bluetoothctl`）、`gpiod`（复位脚控制）、Realtek `rtk_hciattach`；因不考虑遥控器，无需 `bluez` HID 服务与按键表。

---

## 5. 固件提取与部署

从当贝 `vendor.img`（ext4）直接提取到 rootfs：

| 源路径（vendor.img 内） | 大小 | 目标路径 |
|---|---:|---|
| `firmware/rtl8761b_fw` | 45,576 B | `/lib/firmware/rtl_bt/rtl8761b_fw.bin` |
| `firmware/rtl8761b_config` | 70 B | `/lib/firmware/rtl_bt/rtl8761b_config.bin` |
| `firmware/rtl8761bt_fw` | 46,192 B | `/lib/firmware/rtl_bt/rtl8761bt_fw.bin`（备用/与 `rtk_hciattach` 配套） |
| `firmware/rtl8761bt_config` | 81 B | `/lib/firmware/rtl_bt/rtl8761bt_config.bin`（备用） |
| `etc/bluetooth/rtkbt.conf` | 801 B | 参数参考（`BtDeviceNode=?/dev/ttyAMA1:H5`） |

注意：`btrtl.c` 的 `rtl8761btv` 条目查找 `rtl8761b_fw`/`rtl8761b_config`，与 Android `rtk_btusb.ko` 使用的 `rtl8761bt_fw`/`rtl8761bt_config` 是两套不同文件；`config` 决定波特率、流控与 H5 参数，版本必须与加载方式匹配，否则 patch 下载失败。

---

## 6. 验收标准与未决前置条件

**验收标准**：`hci0 UP RUNNING`；BD Address 为 Realtek OUI；`bluetoothctl scan on` 可发现设备；`UART0` 115200 调试口保持可用。

**启动前必须通过 YST 实机 dump 确认的三项**：
1. 原厂 `fastboot` 的 handoff 与 DDR 类型（当贝 `fastboot.img` 仅含 LPDDR4-2133 配置，与上一包通刷 `fastboot.bin` 的 DDR4-2133 配置不同，不可互换）；BL31 加载地址 `0x08020000` 已由两包 `atf.img`/`bl31.bin` 同哈希（`59ed049d6f11ee82`）佐证。
2. `/dev/ttyAMA1` 在 YST 上是否确实对应 `uart2`（`0xf8b02000`），以及 UART2 引脚复用是否已由原厂引导配置。
3. RTL8761BTV 的复位/供电 GPIO 编号与有效电平；当贝 `board.xml` 与 `dtbo.img` 均未提供，需在原厂 Android 的 `libswboard.so`/UPIO 配置或实板测量中确认。

**分区提示**：当贝 `bootargs.img` 与两份烧录 XML 使用 21 分区原厂布局（身份分区 `deviceinfo`），与项目 5 分区布局和 `hwconfig` 不兼容；本适配仅借用其中的 DTS 与蓝牙固件参数，不直接刷入其引导或分区镜像。
