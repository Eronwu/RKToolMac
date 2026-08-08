# BurnToolMac

在烧录模式 (Maskrom/Loader) 下直接写入 SN 和 MAC 地址到 eMMC vendor_storage，**无需设备启动 Android**。

## 依赖

- macOS (x86_64)
- Python 3
- Rockchip USB 驱动 (macOS 自带)

## 包含文件

| 文件 | 说明 |
|------|------|
| `bin/upgrade_tool` | Rockchip 升级工具 (Mac v2.3) |
| `bin/MiniLoaderAll.bin` | RK3568 Loader 固件 |
| `lib/gen_vendor_storage.py` | vendor_storage 镜像生成/解析/合并工具 |
| `lib/burn_sn.sh` | 独立 SN 写入脚本 |
| `lib/burn_mac.sh` | 独立 MAC 写入脚本 |

## 使用方法

推荐使用仓库根目录的 `rktool.sh` 统一入口，自动检测设备模式:

```bash
../rktool.sh --sn 02000001 --wifi AA:BB:CC:DD:EE:01 --verify
```

也可单独使用 lib/ 下的脚本:

### burn_sn.sh — SN 写入

```bash
# Maskrom 模式: 原生 SN 命令
./burn_sn.sh 02000001 --verify

# Loader 模式: read-merge-write
./burn_sn.sh 02000001 --verify

# 写 SN + 刷固件
./burn_sn.sh 02000001 --flash update.img
```

### burn_mac.sh — MAC 写入

```bash
# 写全部 MAC
./burn_mac.sh --wifi AA:BB:CC:DD:EE:01 --lan AA:BB:CC:DD:EE:02 --bt AA:BB:CC:DD:EE:03

# 写 WiFi MAC + SN
./burn_mac.sh --wifi AA:BB:CC:DD:EE:01 --sn 02000001 --verify
```

### gen_vendor_storage.py — 镜像工具

```bash
# 生成镜像
python3 gen_vendor_storage.py --sn 02000001 --wifi-mac AA:BB:CC:DD:EE:01 -o vs.img

# 解析镜像
python3 gen_vendor_storage.py --dump vs.img

# 合并 (保留已有数据)
python3 gen_vendor_storage.py --wifi-mac AA:BB:CC:DD:EE:01 --merge-from existing.bin -o new.img
```

## vendor_storage 布局

eMMC LBA 7168 (0x1C00)，4 副本 x 128 扇区 (64KB) = 256KB。

| ID | 数据 | 格式 |
|----|------|------|
| 1  | SN (序列号) | ASCII |
| 2  | WiFi MAC | 6 bytes binary |
| 3  | LAN MAC | 6 bytes binary |
| 4  | BT MAC | 6 bytes binary |

vendor_storage 位于 IDB (LBA 64-5183) 和第一个分区 (LBA 8192) 之间，`upgrade_tool uf` 刷固件不会覆盖此区域。

## 技术说明

- `upgrade_tool SN` / `RSN`: 原生命令，仅在 Maskrom 模式 (db 后) 可用，直接操作 vendor_storage
- `upgrade_tool wl 7168`: 标准 Loader 命令，Maskrom 和 Loader 模式均可，直接写 eMMC 扇区
- `db MiniLoaderAll.bin`: 下载 Loader 到设备 RAM，仅 Maskrom 模式可用，执行后设备进入 Loader 模式
