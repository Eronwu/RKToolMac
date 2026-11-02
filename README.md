# RKToolMac

一些 Rockchip Mac 版本使用但官方未提供的工具集 (Some tools used for Rockchip Mac versions but not supplied by official).

---

## 快速开始 (Quick Start)

```bash
# 自动检测设备模式 (烧录模式 / ADB模式) 并写入 SN + MAC (自动回读校验)
./rktool.sh --sn 02000001 --wifi AA:BB:CC:DD:EE:01 --verify --reboot

# 读取当前硬件 vendor_storage 实际内容及 Android OS 属性
./rktool.sh --read

# 备份设备当前的 vendor_storage
./rktool.sh --backup

# 烧录模式: 写入 SN + MAC + 刷固件
./rktool.sh --sn 02000001 --wifi ... --flash update.img

# 仅预览 (不执行)
./rktool.sh --sn 02000001 --dry-run
```

`rktool.sh` 会自动检测设备处于哪种模式:
- **烧录模式 (Maskrom/Loader)**: 通过 USB 连接，设备未启动 Android → 使用 `upgrade_tool wl` 直接写 eMMC vendor_storage (LBA 7168)
- **ADB 模式 (Android 已启动)**: 通过 ADB 连接 → 自动推送 `rk_write_tool` 到设备执行，并通过 `/dev/vendor_storage` 进行硬件级读写与双向校验

---

## 包含的工具 (Included Tools)

### `rktool.sh` — 统一入口脚本 (v2.0)

自动检测设备模式，统一管理 SN / WiFi MAC / LAN MAC / BT MAC：

| 检测模式 | 设备状态 | 写入方式 | 需要 Root | 回读校验 |
|----------|---------|---------|----------|---------|
| 烧录模式 (Maskrom) | USB 连接，未开机 | `upgrade_tool db` + `wl 7168` | 否 | 支持 |
| 烧录模式 (Loader) | USB 连接，未开机 | `upgrade_tool wl 7168` | 否 | 支持 |
| ADB 模式 | Android 已启动，USB 调试 | `rk_write_tool` via `/dev/vendor_storage` | 是 | 自动逐字节回读 |

```
用法: rktool.sh [options]

写入:
  --sn <serial>          序列号
  --wifi <MAC>           WiFi MAC (XX:XX:XX:XX:XX:XX)
  --lan <MAC>            LAN (以太网) MAC
  --bt <MAC>             蓝牙 MAC

操作:
  --read                 读取并显示当前硬件底层数据与系统属性
  --backup               备份当前设备的 vendor_storage 至 backups/ 目录
  --verify               写入后读回验证
  --no-verify            跳过写入后的自动回读校验
  --reboot               写入后重启设备
  --flash <update.img>   写入后刷固件 (仅烧录模式)

其他:
  --noreset              刷固件后不重置
  --dry-run              仅预览，不执行
  -h, --help             帮助
```

### [WriteToolMac](./WriteToolMac) (v2.0)

在 Rockchip 安卓设备上直接读取、写入和校验序列号 (SN) 和 MAC 地址的命令行工具 (设备端运行)。
*   **无需 Windows**，通过 ADB 推送到设备端运行。
*   **双向验证**：写入后通过内核驱动 `VENDOR_READ_IO` 自动逐字节回读验证，杜绝驱动假成功。
*   **支持读取与导出**：支持 `read all` / `dump` 直接打印底层所有硬件存储项。
*   **安全提示**：检测 SN 前缀变更，提示与 U-Boot 设备树 (DTB) 兼容性。
*   [查看 WriteToolMac 详细文档](./WriteToolMac/README.md)

### [BurnToolMac](./BurnToolMac)

在烧录模式 (Maskrom/Loader) 下直接写入 SN 和 MAC 地址到 eMMC vendor_storage，**无需设备启动 Android**。
*   使用 Rockchip `upgrade_tool` (Mac 版) 通过 USB 协议操作 eMMC。
*   `gen_vendor_storage.py` 生成 vendor_storage 二进制镜像，支持合并已有数据与多副本冗余。
*   `burn_sn.sh` / `burn_mac.sh` 可独立使用的烧录模式专用脚本。
*   [查看 BurnToolMac 详细文档](./BurnToolMac/README.md)

#### vendor_storage 技术细节

| 项目 | 值 | 说明 |
|------|------|------|
| eMMC 位置 | LBA 7168 (0x1C00) | 位于 IDB 与第一个系统分区之间 |
| 结构 | 4 副本 x 128 扇区 (64KB) = 256KB | 驱动自检并选用最高版本有效块 |
| Tag | 0x524B5644 ("RKVD") | 头部标识 |
| SN ID | 1 (ASCII) | 序列号，用于 bootloader 匹配 DTB 及属性注入 |
| WiFi MAC ID | 2 (6 bytes binary) | 无线网卡地址 |
| LAN MAC ID | 3 (6 bytes binary) | 有线网卡地址 |
| BT MAC ID | 4 (6 bytes binary) | 蓝牙地址 |

> vendor_storage 位于独立区域，`upgrade_tool uf` 刷写系统固件不会擦除此区域数据。

---

## 目录结构

```
RKToolMac/
├── rktool.sh                 # 统一入口 (v2.0): 自动检测模式，读写/备份 SN/MAC
├── WriteToolMac/             # ADB 模式工具 (设备端运行，v2.0)
│   ├── bin/rk_write_tool     # ARM aarch64 静态二进制
│   └── src/rk_write_tool.c   # 源码 (支持写入自动验证、独立读取与查询)
├── BurnToolMac/              # 烧录模式工具 (Mac 端运行)
│   ├── bin/upgrade_tool      # Rockchip 官方 upgrade_tool (Mac 版)
│   ├── bin/MiniLoaderAll.bin # 引导 Loader
│   └── lib/                  # burn_sn.sh, burn_mac.sh, gen_vendor_storage.py
└── backups/                  # 备份存储目录 (写入前自动备份 / --backup 保存目录)
```

## 开源协议

MIT License
