# Rockchip Vendor Storage Writer & Reader (rk_write_tool) v2.0

这是一个开源的命令行工具，用于直接在 Rockchip (瑞芯微) 安卓设备端读取、写入并校验序列号 (SN) 和 MAC 地址。

> **作者**: Eron (Kaiboer inc.)  
> **项目背景**: 为解决 macOS 和 Linux 用户无法使用 Rockchip 官方 Windows 写号工具的问题。

## 为什么开发这个工具？

Rockchip 官方提供的写号工具 `RKDevInfoWriteTool` 只有 Windows 版本。对于 macOS 和 Linux 开发者来说，修改设备的 SN 或 MAC 地址通常需要切换系统或使用虚拟机，非常不便。

此工具通过 Android 系统的 `/dev/vendor_storage` 驱动接口直接读写底层 NV-storage 数据，**无需 Windows**，**无需私有 USB 协议驱动**，只要你的电脑能通过 ADB 连接设备即可使用。

---

## v2.0 升级特性

1. **写后自动回读校验（Write-then-Readback Verify）**：
   * 写入完成后，工具立即调用内核 `VENDOR_READ_IO` 接口读回数据逐字节比对，彻底解决部分平台（如 RK3576 Linux 6.1）内核驱动吞掉写错误导致“假写入成功”的隐患。
2. **完整读取与查询支持（Read & Dump）**：
   * 支持独立读取单项数据（如 `read sn`、`read wifi`）或一键导出所有项（`read all` / `dump`）。
3. **原生脚本模式（--raw）**：
   * 提供纯净输出选项，便于 Shell 自动化脚本直接捕获返回值。
4. **SN 前缀与 U-Boot DTB 风险提醒**：
   * 在修改 SN 时，自动提示 4 位前缀。因 Rockchip U-Boot 多数通过前缀决定加载哪份设备树（DTB），工具会提醒开发者注意 U-Boot 兼容性，避免设备启动异常。

---

## 功能特性

*   **跨平台支持**：工具运行在安卓设备端（aarch64 静态编译），宿主机可以是 macOS, Linux 或 Windows。
*   **支持多种数据类型**：
    *   `sn` (序列号，ASCII 字符串)
    *   `wifi` (无线网口 MAC，自动转换为 6 字节二进制)
    *   `lan` (有线网口 MAC，自动转换为 6 字节二进制)
    *   `bt` (蓝牙 MAC，自动转换为 6 字节二进制)
    *   自定义数字 ID（1-126）
*   **格式自动转换**：支持带冒号、连字符或无分隔符的 MAC 字符串（如 `AA:BB:CC:DD:EE:FF` 或 `AABBCCDDEEFF`）。
*   **开源轻量**：纯 C 实现，静态链接无外部依赖。

---

## 编译方法

推荐使用 Android NDK 针对 aarch64 架构进行静态编译：

```bash
# 假设已经安装 NDK
export CC=/path/to/your/ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android26-clang

$CC -O2 rk_write_tool.c -o rk_write_tool -static
```

*注：本项目 `bin/rk_write_tool` 已包含预编译好的 ARM64 静态二进制文件。*

---

## 使用方法

### 1. 推送工具到设备

```bash
adb push rk_write_tool /data/local/tmp/
adb shell chmod +x /data/local/tmp/rk_write_tool
```

### 2. 读取数据 (Read & Dump)

**读取所有配置项：**
```bash
adb shell /data/local/tmp/rk_write_tool read all
# 或者
adb shell /data/local/tmp/rk_write_tool dump
```
*输出示例：*
```
================ Rockchip Vendor Storage (/dev/vendor_storage) ================
  [SN      ] ID=1  : "0301250011F10040" (16 bytes)
  [WIFI_MAC] ID=2  : AA:BB:CC:11:22:33 (Raw: AABBCC112233)
  [LAN_MAC ] ID=3  : <Not set / Empty>
  [BT_MAC  ] ID=4  : <Not set / Empty>
===============================================================================
```

**读取指定项：**
```bash
adb shell /data/local/tmp/rk_write_tool read sn
adb shell /data/local/tmp/rk_write_tool read wifi
```

**脚本静默读取（--raw）：**
```bash
CURRENT_SN=$(adb shell /data/local/tmp/rk_write_tool read sn --raw | tr -d '\r\n')
echo "Device SN: $CURRENT_SN"
```

### 3. 写入数据 (Write & Auto-Verify)

进入 root 权限执行写入（写入后会自动回读验证）：

**写入序列号 (SN):**
```bash
adb shell su -c '/data/local/tmp/rk_write_tool sn "0301250011F10040"'
```
*输出：*
```
[WRITE] Target: SN (ID 1) -> "0301250011F10040" (String 16 bytes)
[NOTE] SN Prefix: '0301'. Reminder: Rockchip U-Boot selects DTB based on SN prefix.
[WRITE] SUCCESS: ioctl write completed.
[VERIFY] Reading back from /dev/vendor_storage to verify...
[VERIFY] SUCCESS: Readback verified (16 bytes match exactly).
```

**写入 WIFI MAC:**
```bash
adb shell su -c '/data/local/tmp/rk_write_tool wifi "11:22:33:44:55:66"'
```

**写入有线 MAC (LAN):**
```bash
adb shell su -c '/data/local/tmp/rk_write_tool lan "AA:BB:CC:DD:EE:FF"'
```

**写入蓝牙 MAC (BT):**
```bash
adb shell su -c '/data/local/tmp/rk_write_tool bt "66:55:44:33:22:11"'
```

*(可选) 如需跳过自动回读校验，可添加 `--no-verify` 参数。*

### 4. 重启生效

Vendor Storage 数据修改后在底层 NV-storage 中即时生效。Android 运行时的 `ro.serialno` 等属性由 bootloader 在开机时注入，因此写入完成后建议重启系统：
```bash
adb reboot
```

---

## 注意事项

1. **Root 权限**：访问 `/dev/vendor_storage` 节点需要 root 权限（先执行 `adb root` 或使用 `su -c`）。
2. **SN 前缀与开机关联**：Rockchip 许多固件（如 DMP-K7/K8/A7Pro 系列）的 U-Boot 是依据 SN 前 4 位挑选匹配的 DTB 启动内核的。请确认写入的 SN 前缀在设备的 U-Boot 代码中有对应设备树映射，切勿随意变更不兼容的前缀。

## 开源协议

MIT License
