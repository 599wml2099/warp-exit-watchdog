# warp-exit-watchdog

A small, generic Linux watchdog for a Cloudflare WARP egress that is provided by `wg-quick` (default interface `wgcf`, unit `wg-quick@wgcf`). It runs from a systemd timer, checks that the tunnel still exits in a usable region, and restarts **only that WireGuard unit** when the failure is confirmed.

Nothing in this tree is host-specific. There are no addresses, hostnames, server names, or credentials. Interface, unit, route table, metric, and timings come from `/etc/default/warp-exit-watchdog`, the environment, or flags.

## 中文简介

这是一个通用的 systemd 定时巡检，用来看 Cloudflare WARP（默认 `wg-quick@wgcf`）的出口是否还能正常访问。它不绑定任何具体机器：接口名、单元名、路由表、探测间隔都来自 `/etc/default/warp-exit-watchdog` 或命令行参数。

解决的问题：WARP 出口有时会掉进地区限制（YouTube 出现 `gl=CN` / `gl=HK`，或提示所在国家不可用）、Google 验证码（`/sorry`）或香港跳转（`google.com.hk` / `hkredirect`），或者 `systemd-networkd` 在无人值守升级时把 `wg-quick` 的策略路由清掉。

做法：按地址族检查握手、策略路由（或带 metric 的默认路由），再用绑定到该网卡的短 `curl` 探测 Google 和 YouTube。握手很旧但探测成功视为空闲（`idle-clean`），不会重启。探测失败会先等 `RECHECK_DELAY_SEC` 再查一次，仍然失败才 `systemctl restart` **仅** `wg-quick@…`，最多 `MAX_BOUNCES` 次。不会重启 xray、sing-box 或其他代理。

安装：`sudo ./install.sh --with-networkd`。使用 networkd 的机器建议加上 `--with-networkd`，避免升级时路由被删。配置改 `/etc/default/warp-exit-watchdog`。回滚运行安装时写好的 `/root/warp-exit-watchdog-backup-<时间>/ROLLBACK.sh`（该脚本在覆盖文件之前生成）。`--dry-run` 只检查、不改路由、不重启。

## Problem

WARP exits on a VPS sometimes keep a live WireGuard session but start serving a bad region, a Google "sorry" page, or an Hong Kong redirect. Separately, `systemd-networkd` can drop rules that `wg-quick` installed outside networkd when it restarts during unattended upgrades. Bouncing the whole proxy stack is unnecessary. This watchdog repairs the missing route, or restarts the single `wg-quick` unit, and leaves every other service alone.

## Features

- One-shot check driven by a timer (`2 min` after boot, then every `30 min`, `Persistent=true`).
- Per-family health check for IPv4, IPv6, or both.
- WireGuard handshake age, so an idle tunnel is not restarted when probes still succeed.
- Policy routing (`ip rule` … `oif <iface> lookup <table>`) or a default route via the interface with a metric.
- Restores a missing rule or route before it considers a restart.
- Confirms a probe failure after `RECHECK_DELAY_SEC` so a short blip does not bounce the tunnel.
- Restarts only `wg-quick@<name>`, at most `MAX_BOUNCES` times.
- `--dry-run` logs the decision and changes nothing.
- Installer snapshots replaced files and writes `ROLLBACK.sh` first.

## Architecture

```
systemd timer (OnBootSec=2min, OnUnitActiveSec=30min, Persistent=true)
        |
        v
warp-exit-watchdog.service (Type=oneshot)
        |
        v
/usr/local/bin/warp-exit-watchdog.sh --once
        |
        +-- read /etc/default/warp-exit-watchdog, environment, flags
        +-- for each family in CHECK_FAMILIES:
        |     route present?  (policy rule, or metric default route)
        |     curl --interface <iface> -4/-6 --max-time 10
        |         https://www.google.com/
        |         https://www.youtube.com/premium
        +-- wg show <iface> latest-handshakes
        |
        +-- healthy -> status=clean or status=idle-clean
        +-- missing route only -> restore it (status=recovered)
        +-- probes failed -> sleep RECHECK_DELAY_SEC, check once more
        +-- still failed -> systemctl restart $WG_SERVICE
              up to MAX_BOUNCES, re-check routes and probes after each restart
```

Handshake handling:

| Handshake | Probes | Result |
| --- | --- | --- |
| Fresh | Pass | `clean` |
| Stale, missing, or never completed | Pass | `idle-clean` (not bounced) |
| Fresh | Fail | `dirty`, then recheck, then bounce |
| Stale or missing | Fail | `dirty` with `note=stale-and-probe-failed`, then recheck, then bounce |

Probe failures:

- Google: HTTP status is not 200, the final URL or body shows `google.com.hk` or `hkredirect`, or a `/sorry` captcha page.
- YouTube Premium: `gl=CN` or `gl=HK`, or the text "not available in your country".

Logs are single timestamped lines. The final line of a cycle uses `status=clean`, `status=idle-clean`, `status=dirty`, `status=recovered`, or `status=failed`. Reason fields are short codes. Response bodies and resolver errors are not written to the log.

## Quick install

```bash
sudo ./install.sh --with-networkd
sudo /usr/local/bin/warp-exit-watchdog.sh --dry-run --once
systemctl list-timers warp-exit-watchdog.timer
```

`--with-networkd` installs `systemd/99-keep-foreign-rules.conf` to `/etc/systemd/networkd.conf.d/`. That sets `ManageForeignRoutingPolicyRules=no` and `ManageForeignRoutes=no`, so a later networkd restart does not delete the WireGuard policy rules. Skip the flag on hosts that do not run systemd-networkd.

The installer copies anything it is about to replace into:

```text
/root/warp-exit-watchdog-backup-<UTC timestamp>/
```

`ROLLBACK.sh` in that directory is created **before** the new files are copied. A missing `/etc/default/warp-exit-watchdog` is seeded from the example. An existing config file is left in place.

`--no-enable` installs the units without starting the timer. `DESTDIR=/some/path ./install.sh` stages a rootless install and does not call `systemctl`.

## Configuration

Edit `/etc/default/warp-exit-watchdog`. It is `KEY=VALUE` only (optional quotes and an `export` prefix). It is not executed as shell. See `config/warp-exit-watchdog.env.example`.

| Variable | Default | Meaning |
| --- | --- | --- |
| `WG_IFACE` | `wgcf` | WireGuard interface |
| `WG_SERVICE` | `wg-quick@wgcf` | Only unit that may be restarted (`wg-quick@…`) |
| `CHECK_FAMILIES` | `4 6` | `4`, `6`, or `4 6` |
| `ROUTE_MODE` | `policy` | `policy` or `metric` |
| `ROUTE_TABLE` | `51820` | Table for `ip rule … lookup` in policy mode |
| `ROUTE_METRIC` | `2000` | Metric for the default route in metric mode |
| `MAX_BOUNCES` | `5` | Restart attempts after a confirmed failure (`0` reports only) |
| `RECHECK_DELAY_SEC` | `60` | Wait before the confirming check |
| `STALE_HANDSHAKE_SEC` | `180` | At or above this age, a successful probe is idle |
| `POST_RESTART_SETTLE_SEC` | `5` | Wait after `systemctl restart` before probing |
| `LOG_FILE` | `/var/log/warp-exit-watchdog.log` | Status log (stdout is always written too) |

Precedence is flags, then the environment, then the config file, then the defaults. The oneshot service also loads the file with `EnvironmentFile=`, and the script applies the same precedence when you run it by hand.

```bash
sudo /usr/local/bin/warp-exit-watchdog.sh --once
sudo /usr/local/bin/warp-exit-watchdog.sh --dry-run --once --families 4 --route-mode metric
```

Hosts without IPv6 should set `CHECK_FAMILIES=4`.

The service `TimeoutStartSec` is `15min`, which covers the default recheck plus several timed-out probes. If you raise `RECHECK_DELAY_SEC` or `MAX_BOUNCES` a lot, raise that timeout too.

## Rollback

Use the script the installer wrote before it replaced anything:

```bash
sudo /root/warp-exit-watchdog-backup-<timestamp>/ROLLBACK.sh
```

That disables the timer (when not staging), restores files that existed, deletes files the installer created, and reloads systemd.

## Safety

- No embedded addresses, hostnames, server names, keys, or credentials. Probes use the public Google and YouTube URLs above as content checks.
- `WG_SERVICE` must match `wg-quick@<name>`. The process refuses to start if it does not. The only `systemctl` action in the watchdog is `systemctl restart "$WG_SERVICE"`.
- xray, sing-box, and any other proxy are never restarted.
- An idle tunnel (stale or missing handshake, probes succeed) is not bounced.
- A probe failure is checked a second time after `RECHECK_DELAY_SEC` before the first restart.
- `--dry-run` does not call `ip rule add`, `ip route add`, or `systemctl restart`.
- The installer writes `ROLLBACK.sh` before copying new files.
- The optional networkd drop-in is off unless you pass `--with-networkd`.
- Status logs store reason codes, not page bodies and not curl's resolver errors.

This does not install WARP, `wgcf`, or WireGuard, and it does not create or store tunnel keys. It watches an interface that `wg-quick` already manages.

## Tests

```bash
bash -n bin/warp-exit-watchdog.sh install.sh && bash tests/test_watchdog.sh
```

The test script syntax-checks the watchdog, runs dry-run and parser cases with mocked `curl`, `wg`, `ip`, and `systemctl`, and stages `install.sh` under `DESTDIR`. No root and no WireGuard device are required.

## License

MIT. See [LICENSE](LICENSE).
