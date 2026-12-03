# Reality 目标网站怎么选

Reality 节点要「借」一个真实网站的 TLS 握手：客户端看起来是在访问那个网站。v 在部署 sing-box 节点（菜单 20）和 3x-ui（菜单 19）时会自动测速挑一个，菜单 19 / 20 里也能单独测试任意网站。

## 挑选规则

一个网站要同时满足：

- 支持 TLS 1.3（curl 支持时还要求 HTTP/2）；
- **不走 Cloudflare**：Reality 会把握手转发给目标网站，走 Cloudflare 的网站会落到 CF 节点，和你的服务器 IP 对不上；
- 不用微软系域名：用的人太多，特征明显；
- 从本机连过去延迟低。

## 两个预设库

代码在 `src/modules/landing/deploy.sh` 开头。

**长流量库 `LD_SNI_LONG`（各地都测）**：Mozilla、Steam、NVIDIA、Debian、Docker 等大公司和开源项目的下载 / 更新站。长时间、大流量的连接在这些网站上很正常，和代理流量的样子接近。可以走 Fastly、Akamai、CloudFront 等 CDN，但不能走 Cloudflare。

**就近库（按服务器所在地区加测）**：当地大学、研究机构、本地企业官网，要求服务器就在当地、不走任何 CDN、不是跨国大厂。

| 地区 | 数组 | 归入这个地区的服务器 |
|---|---|---|
| 美西 | `LD_SNI_US_WEST` | 美国、加拿大，且 Cloudflare 就近机房在 `LD_SNI_WEST_COLOS`（洛杉矶、圣何塞、西雅图、温哥华等） |
| 日本 | `LD_SNI_JP` | 日本、韩国 |
| 香港 | `LD_SNI_HK` | 香港、澳门、台湾 |
| 新加坡 | `LD_SNI_SG` | 新加坡、马来西亚、印尼、泰国、越南、菲律宾 |

地区用 `https://www.cloudflare.com/cdn-cgi/trace` 返回的 `loc`（IP 所在国家）和 `colo`（就近机房）判断。不在这几个地区时只测长流量库。

两库一起测速（每批并发 4 个），按延迟排序，延迟相同时长流量库和数组里靠前的优先；最快的、确认不走 Cloudflare 的那个作默认值。全都连不上时默认 `www.sony.jp`。

## 加一个地区

以德国为例：

1. 在当地机器上逐个测候选网站（菜单 19 / 20 →「Reality 目标测试」），只留 TLS 1.3 + H2、不走任何 CDN、延迟低的，十几个就够。
2. 在 `deploy.sh` 里加数组：

   ```sh
   readonly LD_SNI_DE=(
     www.example-uni.de www.example-shop.de
   )
   ```

3. `ld_sni_region` 里加一行国家代码，`ld_sni_auto` 的 `case` 里加对应的名字和数组：

   ```sh
   DE|AT|CH) echo de ;;                                  # ld_sni_region
   de) name=德国; near=("${LD_SNI_DE[@]}") ;;            # ld_sni_auto
   ```

4. `./build.sh && ./tests/run.sh`，再在当地机器上实际部署一次确认。

长流量库里的网站也可以按同样的标准增删；改之前最好在东京、洛杉矶、香港、新加坡、法兰克福这几个地方都测过。
