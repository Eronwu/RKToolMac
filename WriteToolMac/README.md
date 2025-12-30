# Rockchip Vendor Storage Writer (rk_write_tool)

这是一个开源的命令行工具，用于直接在 Rockchip (瑞芯微) 安卓设备上写入序列号 (SN) 和 MAC 地址。

> **作者**: Eron (Kaiboer inc.) 
> **项目背景**: 为解决 macOS 和 Linux 用户无法使用 Rockchip 官方 Windows 写号工具的问题。

## 为什么开发这个工具？

Rockchip 官方提供的写号工具 `RKDevInfoWriteTool` 只有 Windows 版本。对于 macOS 和 Linux 开发者来说，修改设备的 SN 或 MAC 地址通常需要切换系统或使用虚拟机，非常不便。

此工具通过 Android 系统的 `/dev/vendor_storage` 驱动接口直接写入数据，**无需 Windows**，**无需私有 USB 协议驱动**，只要你的电脑能通过 ADB 连接设备即可使用。

## 功能特性

*   **跨平台支持**：工具运行在安卓设备端，宿主机可以是 macOS, Linux 或 Windows。
*   **支持多种数据**：
    *   `sn` (序列号)
    *   `lan` (有线网口 MAC)
    *   `wifi` (无线网口 MAC)
    *   `bt` (蓝牙 MAC)
*   **格式自动转换**：自动将输入的 MAC 地址字符串 (如 "AA:BB:CC...") 转换为内核驱动所需的二进制格式。
*   **开源轻量**：单文件 C 代码，无复杂依赖，极易编译。

## 编译方法

你需要一个针对 ARM/ARM64 的交叉编译器。通常在 Android SDK 或 NDK 中可以找到。

### 1. 使用 Android NDK 编译

```bash
# 假设你已经安装了 NDK
export CC=/path/to/your/ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android30-clang

$CC rk_write_tool.c -o rk_write_tool -static
```

### 2. 使用 GCC 交叉编译 (Linux 环境)

```bash
aarch64-linux-gnu-gcc rk_write_tool.c -o rk_write_tool -static
```

*注意：推荐使用 `-static` 静态编译，以确保工具在不同版本的 Android 系统上都能直接运行。*

### 3. 使用RK SDK 内交叉编译

```bash
./prebuilts/gcc/linux-x86/aarch64/gcc-arm-10.2-2020.11-x86_64-aarch64-none-linux-gnu/bin/aarch64-none-linux-gnu-gcc rk_write_tool.c -o rk_write_tool -static
```
本项目/bin/目录文件应用即通过该方法编译。

## 使用方法

### 1. 推送工具到设备

将编译好的 `rk_write_tool` 推送到设备的临时目录：

```bash
adb push rk_write_tool /data/local/tmp/
adb shell chmod +x /data/local/tmp/rk_write_tool
```

### 2. 写入数据

进入 ADB Shell 并获取 Root 权限 (通常需要)：

```bash
adb shell
su
```

运行工具进行写入：

**写入序列号 (SN):**
```bash
/data/local/tmp/rk_write_tool sn "RK3568-20240101"
```

**写入有线 MAC (LAN):**
支持带冒号或不带冒号的格式。
```bash
/data/local/tmp/rk_write_tool lan "AA:BB:CC:DD:EE:FF"
# 或者
/data/local/tmp/rk_write_tool lan "AABBCCDDEEFF"
```

**写入 WIFI MAC:**
```bash
/data/local/tmp/rk_write_tool wifi "11:22:33:44:55:66"
```

**写入蓝牙 MAC:**
```bash
/data/local/tmp/rk_write_tool bt "66:55:44:33:22:11"
```

### 3. 生效

写入成功后，通常需要重启设备才能生效：
```bash
reboot
```

## 注意事项

1.  **Root 权限**：操作 `/dev/vendor_storage` 设备节点通常需要 Root 权限。
2.  **数据安全**：请确保写入的 MAC 地址合法且唯一，避免网络冲突。
3.  **兼容性**：此工具基于 Rockchip 标准的 `rkflash_vendor_storage` 驱动接口开发，适用于大多数 RK3288, RK3399, RK3566, RK3568, RK3588 等平台的安卓系统。

## 关于作者

**Eron**  
来自 **开博尔 (Kaiboer inc.)**。  
我们致力于提供高品质的影音视听设备，在开发过程中发现 Mac 下缺乏好用的 Rockchip 开发工具，故编写此工具并开源，希望对社区有所帮助。

## 开源协议

MIT License
