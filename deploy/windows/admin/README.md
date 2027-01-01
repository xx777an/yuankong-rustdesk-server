# Windows 管理台（admin.ps1 + index.html）

轻量本机管理页，用来查看/修改 `hbbs`、`hbbr` 的 NSSM 启动参数、查看状态与日志、启动/停止/重启服务。
不依赖 Node/Python/数据库，只用 Windows 自带的 PowerShell `HttpListener`。
页面统一写作「ID 服务器 (hbbs)」和「中继服务器 (hbbr)」，既让新用户看得懂，也保留原缩写方便对照；API 字段名仍沿用 `hbbs`/`hbbr`，内部服务名不变。

## 组成

- `admin.ps1` — 管理 API，固定监听 `http://127.0.0.1:8099/`（仅本机，不直接公网暴露）。
- `index.html` — 单页前端，由 `admin.ps1` 从同目录提供。
- `../caddy/Caddyfile.example` — 可选 Caddy 反向代理：HTTPS + Basic Auth，对外端口 `9443`。

## 接口

| 路径 | 方法 | 说明 |
| --- | --- | --- |
| `/api/ping` | GET | 存活探测 |
| `/api/status` | GET | hbbs/hbbr 状态、PID、监听端口、启动参数、程序路径、工作目录、环境变量、Key/邀请码、日志尾部 |
| `/api/save` | POST | 普通模式：`{"hbbs_args":"...","hbbr_args":"...","restart":true}`；高级模式加 `advanced:true`，可提交 `hbbs_env` / `hbbr_env`（每行 `KEY=VALUE`）、`hbbs_exe` / `hbbr_exe`（程序路径）、`hbbs_dir` / `hbbr_dir`（工作目录）；可选重启对应服务 |
| `/api/service` | POST | JSON `{"service":"hbbs","action":"restart"}`，action=`start/stop/restart` |

## 普通模式与高级模式

- 普通模式：启动参数只允许字母数字和 `.,:/_=@+-` 与空格，最长 300 字符，并强制两边都保留 `-k _`，确保 hbbs 和 hbbr 读取同一份密钥对并开启中继密钥校验（防止误配成空密钥）。
- 高级模式（页面「高级设置」）：面向熟悉 hbbs/hbbr 的用户，启动参数放宽到最长 2000 字符、放开字符集限制，允许使用 hbbs/hbbr 的全部官方启动选项；允许直接编辑 NSSM 环境变量（`AppEnvironmentExtra`，修改需重启生效）、程序路径（`Application`）和工作目录（`AppDirectory`，要求路径实际存在）；允许去掉 `-k _` 但会在响应里返回警告（hbbs 默认仍按 `-` 加载密钥对，hbbr 默认空密钥会关闭校验），若 hbbs 环境变量缺少 `DB_URL` 也会警告。
- 参数说明：页面底部「参数与环境变量说明」逐项列出 hbbs/hbbr 的启动参数和环境变量的默认值、含义、改了影响什么、怎么调；内容依据仓库 `docs/environment-variables.md`，并补充配置优先级（启动参数 > `-c` 配置文件 > `.env` > 环境变量，`RUST_LOG` 必须放环境变量）与常见改法示例。
- 后台写入的是 NSSM 服务注册表 `HKLM:\SYSTEM\CurrentControlSet\Services\<服务名>\Parameters` 下的 `AppParameters` / `AppEnvironmentExtra` / `Application` / `AppDirectory`，无需重新注册服务；修改后重启对应服务生效。
- 完整启动选项可运行 `hbbs.exe --help` / `hbbr.exe --help` 查看（当前 1.1.17 版本 hbbs 有 `-b/-c/-k/--mask/-p/-r/-R/-M/-s/-u`，hbbr 有 `-b/-k/-p`）。

## 部署步骤（Windows Server）

1. 拷贝 `admin.ps1`、`index.html` 到 `C:\yk\admin\`，确认 install.ps1 已安装 `YuankongHBBS` / `YuankongHBBR` 服务和 `nssm.exe`（`C:\yk\nssm.exe`）。
2. 注册服务（管理员 PowerShell）：
   ```powershell
   & C:\yk\nssm.exe install YuankongAdmin 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
       '-NoProfile -ExecutionPolicy Bypass -File C:\yk\admin\admin.ps1'
   & C:\yk\nssm.exe set YuankongAdmin AppDirectory 'C:\yk\admin'
   & C:\yk\nssm.exe set YuankongAdmin Start SERVICE_AUTO_START
   & C:\yk\nssm.exe set YuankongAdmin AppStdout 'C:\ProgramData\YuankongServer\logs\YuankongAdmin.log'
   & C:\yk\nssm.exe set YuankongAdmin AppStderr 'C:\ProgramData\YuankongServer\logs\YuankongAdmin.err.log'
   Start-Service YuankongAdmin
   ```
3. （可选，公网访问）安装 Caddy 到 `C:\yk\caddy\`，按 `Caddyfile.example` 生成 `Caddyfile`：
   - 用 `caddy hash-password --plaintext '密码' --algorithm bcrypt` 生成 bcrypt 哈希，只把哈希写进 Caddyfile；
   - 把示例中的 `<PUBLIC_IP>` 换成服务器公网 IP、`<BCRYPT_HASH>` 换成实际哈希；
   - 注册 `YuankongCaddy` 服务：`caddy.exe run --config C:\yk\caddy\Caddyfile --adapter caddyfile`，工作目录 `C:\yk\caddy`；
   - 安全组放行 `9443/tcp`（HTTPS 管理页）与 `80/tcp`（Let's Encrypt IP 证书 HTTP-01 申请/续期），`8099` 只绑定 `127.0.0.1`、安全组不要放行。
4. 浏览器访问 `https://<公网IP>:9443/`，输入 Basic Auth 用户名/密码。

## 说明与坑

- 主程序服务检测不只看 NSSM 状态，还核对 `hbbs` 的 TCP 21116 与 `hbbr` 的 TCP 21117 是否真的在监听。
- 阿里云国内地域未接入备案的域名会被拦截（80/443 返回备案拦截页，其他端口带该域名 SNI 也可能被重置），所以公网入口使用 **IP + 9443 + Let's Encrypt IP 证书**，不依赖域名；ACME 走 `shortlived` profile + HTTP-01，Caddy 自动续期（约 6 天有效期）。
- 访问 IP 时浏览器不发送 SNI，必须配置 `default_sni <PUBLIC_IP>`，否则 TLS 握手会失败。
- 修改 `hbbs_args` 通常会触发重启 hbbs；请确认 `-r <公网地址>` 和 `-k _` 都保留。
