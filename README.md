# 远控服务端部署脚本（Yuankong Server）

本仓库是远控（Yuankong）服务端的部署脚本与文档，基于 RustDesk Server 1.1.16 提供 Windows NSSM 服务、Linux systemd（裸机）和 Linux Docker Compose 一键部署。

本仓库不是 RustDesk 官方仓库；RustDesk 名称归其权利人所有，不表示任何官方背书。

## 源码与二进制来源

- 服务端二进制 hbbs/hbbr：直接下载官方 RustDesk Server 1.1.16 发布包，未修改：
  - https://github.com/rustdesk/rustdesk-server/tree/1.1.16
  - https://github.com/rustdesk/rustdesk-server/releases/tag/1.1.16
- 客户端源码（AGPL-3.0-only）：https://github.com/xx777an/yuankong-rustdesk
- 本仓库部署脚本源码：https://github.com/xx777an/yuankong-rustdesk-server

## 使用

- Windows：`deploy/windows/install.ps1 -ServerAddress <公网IP或域名>`（管理工具部署到安装目录 `tools/`）
- Windows 可选 Web 管理台（仅本机 127.0.0.1:8099 + Caddy HTTPS/Basic Auth）：见 `deploy/windows/admin/README.md`
- Linux：`sudo ./deploy/linux/install.sh --address <公网IP或域名>`
- 部署完成后终端输出源码获取链接；详见 `deploy/SOURCE-OFFER.txt` 与客户端仓库的 `docs/DEPLOY.md`。

## 许可证

GNU Affero General Public License v3.0（AGPL-3.0-only），见 `LICENSE`。
