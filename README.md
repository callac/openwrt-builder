# ImmortalWrt 25.12 多设备自动编译仓库

参考 `SuLingGG/OpenWrt-Rpi` 的自动化构建思路，基于官方 **ImmortalWrt 25.12 ImageBuilder** 与 **GitHub Actions**，快速并行打包多平台定制 **EXT4** 固件并自动发布到 GitHub Releases。

## 支持设备

| 设备 ID | 设备名称 | Target / Subtarget | 架构 | 产出镜像（仅 EXT4） |
| --- | --- | --- | --- | --- |
| `rpi-3` | 树莓派 3B / 3B+ | `bcm27xx/bcm2710` | `aarch64_cortex-a53` | `*-ext4-factory.img.gz`、`*-ext4-sysupgrade.img.gz` |
| `rpi-4` | 树莓派 4B | `bcm27xx/bcm2711` | `aarch64_cortex-a72` | `*-ext4-factory.img.gz`、`*-ext4-sysupgrade.img.gz` |
| `rpi-5` | 树莓派 5 | `bcm27xx/bcm2712` | `aarch64_cortex-a76` | `*-ext4-factory.img.gz`、`*-ext4-sysupgrade.img.gz` |
| `x86_64` | x86_64 通用 | `x86/64` | `x86_64` | BIOS `*-ext4-combined.img.gz`、UEFI `*-ext4-combined-efi.img.gz` |
| `nanopi-r2s` | FriendlyElec NanoPi R2S | `rockchip/armv8` | `aarch64_generic` | `*-ext4-sysupgrade.img.gz` |
| `nanopi-r4s` | FriendlyElec NanoPi R4S | `rockchip/armv8` | `aarch64_generic` | `*-ext4-sysupgrade.img.gz` |

> 树莓派 3/4/5 默认额外集成常见 USB 网卡驱动（`rtl8152`、`asix`、`asix-ax88179`）。

## 预置功能

- **Docker**：`dockerd`、`docker`、`docker-compose`、`luci-app-dockerman`（中文），数据目录 `/opt/docker/`，在 EXT4 上直接使用原生 `overlay2` 存储驱动。
- **HomeProxy**：`luci-app-homeproxy`（中文），使用 ImmortalWrt 官方源 `sing-box 1.12.x`。
- **PassWall 2**：`luci-app-passwall2`（中文，来自签名 `openwrt-passwall-build` 的 `passwall2` 源）+ `xray-core`、`chinadns-ng`、`geoview`、`v2ray-geoip`、`v2ray-geosite`、`haproxy`、`hysteria`、`simple-obfs-client`、`v2ray-plugin`、`tcping`（全部来自 ImmortalWrt 25.12 官方源；Shadowsocks / SS2022 由 `xray-core` 与 `sing-box` 原生支持，未单独包含 `aarch64_cortex-a76` 缺失的 `shadowsocks-rust-sslocal`）。
  - 本仓库**不会**引入 `passwall_packages` 源，避免其 `sing-box 1.14.x` 与官方 `HomeProxy` 冲突。
- **OpenVPN**：`openvpn-openssl`、`luci-app-openvpn`（中文）。
- **界面与时区**：简体中文 LuCI、Argon 主题、`Asia/Shanghai`（`CST-8`）时区。

## 首次启动行为与重要提示

1. **自动全盘扩容（会连续快速重启 2 次）**
   - 固件初始 EXT4 根分区默认为 `1024 MB`（可通过构建参数调整）。
   - **第 1 次启动**：`70-rootpt-resize` 检测根分区后无其他分区且存在未分配空间时，对 GPT 磁盘（x86 UEFI / R2S / R4S）先执行 `sgdisk -e` 修复备份头（不改变任何分区起始扇区），再用 `sfdisk`（失败时回退 `parted`）扩展根分区至 100%，随后自动重启。
   - **第 2 次启动**：`80-rootfs-resize` 在只读状态下通过 `losetup` 执行 `e2fsck -f -y` 与 `resize2fs -f`，完成后自动重启进入正常系统，此时 `/` 与 `/opt/docker` 共享整块磁盘容量。
   - `/etc/rootpt-resize` 与 `/etc/rootfs-resize` 不会写入 `/etc/sysupgrade.conf`，未来执行 `sysupgrade` 刷写新镜像后仍会自动重新扩容。
2. **HomeProxy 与 PassWall 2 共存**
   - 两者均已预装且首次启动默认关闭（`enabled='0'`）。
   - **请勿同时开启两者的透明代理**，否则 `nftables` 规则与 DNS 转发会冲突。

## 使用方法

### 1. 推送到 GitHub 并触发构建
```bash
git remote add origin https://github.com/<你的用户名>/<仓库名>.git
git push -u origin main
```
推送后在仓库页面进入 **Actions → Build ImmortalWrt Firmware → Run workflow**，可按需指定：
- `immortalwrt_version`：默认 `auto`（自动解析最新 `25.12.x`）
- `rootfs_partsize`：默认 `1024`（MB）
- `devices`：默认 `all`，也可逗号分隔指定设备（如 `rpi-5,x86_64`）
- `publish_release`：是否发布到 GitHub Releases（默认 `true`）

默认还包含每周日 02:00 UTC（北京时间周日 10:00）的定时构建。

### 2. 自定义配置
- 增删软件包：编辑 [configs/packages.txt](configs/packages.txt)（请勿在包名中使用 `=`，避免触发 25.12 ImageBuilder 的 `FormatPackages` 问题）。
- 增删设备或驱动：编辑 [configs/devices.json](configs/devices.json)。
- 调整首启默认配置：编辑 [files/etc/uci-defaults/99-custom-defaults](files/etc/uci-defaults/99-custom-defaults)。

### 3. 本地检查与测试
```bash
bash tests/test-expand-logic.sh
bash scripts/resolve-version.sh
bash scripts/build.sh --dry-run --all
```
