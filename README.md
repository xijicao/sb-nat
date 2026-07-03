# Alpine NAT sing-box Landing Installer

这是单独给 Alpine NAT / LXC / 小鸡落地机用的 sing-box 安装脚本。

它只做落地机，不做线路机。

## 功能

安装时可以选择：

```text
1. 只安装 SS2022 落地
2. 只安装 Reality 直连
3. SS2022 + Reality 都安装
```

固定内部监听端口：

```text
SS2022: 8443
Reality: 443
```

如果 NAT 面板公网映射端口不同，安装时可以手动填写公网映射端口。

## 崩溃自动拉起

Alpine 没有 systemd，本脚本使用 OpenRC 的 `supervise-daemon`。

服务文件写入：

```text
/etc/init.d/sing-box
```

关键配置：

```sh
supervisor=supervise-daemon
respawn_delay=3
respawn_max=0
start_pre() {
  /usr/local/bin/sing-box check -c /etc/sing-box/config.json
}
```

含义：

```text
sing-box 崩溃后 3 秒自动拉起
respawn_max=0 表示不限制重启次数
每次启动前先检查配置
开机自启通过 rc-update add sing-box default
```

检查：

```sh
rc-service sing-box status
rc-update show default | grep sing-box
```

## 安装

先安装 curl：

```sh
apk update
apk add --no-cache curl ca-certificates
```

下载并运行：

```sh
curl -fsSL https://raw.githubusercontent.com/YOUR_NAME/alpine-nat-singbox-installer/main/install.sh -o install.sh
chmod +x install.sh
sh install.sh
```

上传到你自己的 GitHub 后，把 `YOUR_NAME` 换成你的用户名。

## 安装问题说明

`Landing name`

落地机名称，也是链接备注名称的一部分。默认：

```text
landing
```

`Choose mode`

协议选择：

```text
1. SS2022 landing only
2. Reality direct only
3. SS2022 landing + Reality direct
```

`Does this NAT machine have usable IPv6?`

完全按你的回答来。它只影响 SS2022 链接里使用 IPv6 还是 IPv4：

```text
回答 y：SS2022 链接使用自动获取到的公网 IPv6
回答 n：SS2022 链接使用自动获取到的公网 IPv4
```

不会因为没有 IPv6 就禁止你安装 SS2022。

`SS2022 public mapped port`

SS2022 公网映射端口。默认：

```text
8443
```

如果 NAT 面板是：

```text
公网 TCP/UDP 24496 -> Alpine 内部 8443
```

这里就填：

```text
24496
```

`Reality public mapped port`

Reality 公网映射端口。默认：

```text
443
```

如果 NAT 面板是：

```text
公网 TCP 24497 -> Alpine 内部 443
```

这里就填：

```text
24497
```

`Reality SNI / camouflage site`

Reality 伪装站点，手动输入。例子：

```text
www.sony.jp
www.microsoft.com
www.cloudflare.com
```

## 安装后查看链接

```sh
sb info
```

如果安装了 SS2022，会输出：

```text
ss_link
```

复制这个链接到线路机执行：

```sh
sb add-ss 'ss://...'
```

线路机会返回一个新的 Reality 链式代理链接：

```text
客户端 -> 线路机 Reality -> Alpine NAT 落地 SS2022 -> 目标网站
```

## 管理命令

```sh
sb
```

打开管理菜单。

```sh
sb info
```

刷新并显示落地机链接。

```sh
sb test
```

检查：

```text
sing-box 版本
配置是否通过 check
OpenRC 服务状态
是否加入 default 开机启动
监听端口
```

```sh
sb status
```

查看 OpenRC 服务状态。

```sh
sb restart
```

重启 sing-box。

```sh
sb reset-ss
```

重新生成 SS2022 密码，并刷新链接。只有安装了 SS2022 时可用。

```sh
sb backup
```

备份当前安装。

```sh
sb uninstall
```

带备份卸载。

```sh
sb purge
```

无备份清理。

## 手动检查

配置检查：

```sh
sing-box check -c /etc/sing-box/config.json
```

服务状态：

```sh
rc-service sing-box status
```

开机自启：

```sh
rc-update show default | grep sing-box
```

监听端口：

```sh
ss -tulpn | grep -E '(:443|:8443|sing-box)'
```

如果 `ss` 不存在：

```sh
netstat -tulpn | grep -E '(:443|:8443|sing-box)'
```

## 卸载

带备份卸载：

```sh
sb uninstall
```

无备份清理：

```sh
sb purge
```

清理内容：

```text
/etc/sing-box
/root/singbox-landing-info.txt
/usr/local/bin/sb
/usr/local/bin/sing-box
/etc/init.d/sing-box
OpenRC default 启动项
```

## sing-box 版本

默认下载：

```text
sing-box 1.13.13 musl 版
```

可以运行时指定版本：

```sh
SINGBOX_VERSION=1.13.13 sh install.sh
```

## sing-box 1.13+ 兼容

脚本不生成旧 inbound 字段：

```json
"sniff": true
"sniff_override_destination": true
```

保留顶层 DNS IPv4 优先：

```json
"strategy": "prefer_ipv4"
```

这只影响 sing-box 出站解析目标域名优先 IPv4。
