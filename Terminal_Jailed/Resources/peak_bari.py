#!/usr/bin/env python3
"""Terminal_Jailed on-device debugging bridge.

Uses the MIT-licensed BariStore Python modules (bundled in Resources/bari_py)
running in the embedded a-Shell Python:
  * local RemotePairing pairing (mDNS announcement + pair-setup M1-M6)
  * loopback VPN detection (10.7.0.1 UDP/TCP reflection)
  * device sessions over pair-verify + TLS-PSK CDTunnel + RSD
  * Xcode-like debugging commands: device info, installed apps, launch,
    install/uninstall IPA, provisioning profiles, app containers.
"""

import base64
import json
import os
import shutil
import sys
import time
import threading
import argparse

HERE = os.path.dirname(os.path.abspath(__file__))
for candidate in (os.path.join(HERE, "bari_py"), os.path.join(HERE, "Resources", "bari_py")):
    if os.path.isdir(candidate):
        sys.path.insert(0, candidate)
        break

try:
    sys.stdout.reconfigure(line_buffering=True)
except Exception:
    pass


def _baristore_state():
    from baristore import state
    return state


def _atomic_json(path, data):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False)
        f.flush()
    os.replace(tmp, path)


def read_pair_status(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            return data
    except (OSError, ValueError):
        pass
    return None


# ---------------------------------------------------------------------------
# pairing


def cmd_pair(args):
    from baristore import state
    from baristore.pairing import announcer as announcer_mod, flow, netinfo, ways

    name = args.name or "Terminal_Jailed"
    status_path = args.status
    cancel_path = args.cancel
    wait_seconds = max(30.0, float(args.wait))
    if os.path.exists(cancel_path):
        try:
            os.remove(cancel_path)
        except OSError:
            pass

    lock = threading.Lock()
    status = {
        "state": "starting", "code": "", "tries": 0, "wrong": 0, "error": "",
        "peer": "", "name": name, "started": time.time(), "updated": time.time(),
        "local_network": False, "wifi": "",
    }
    ann_holder = {"ann": None}

    def flush(**updates):
        with lock:
            status.update(updates)
            status["updated"] = time.time()
            snapshot = dict(status)
        try:
            _atomic_json(status_path, snapshot)
        except OSError:
            pass

    def on_state(st, text=""):
        ann = ann_holder.get("ann")
        if st == "code":
            flush(state="code", code=text or "", tries=getattr(ann, "tries", status["tries"]), error="")
        elif st == "connected":
            flush(state="connected", code="", error="")
        elif st == "announcing":
            flush(state="announcing", code="", error="")
        elif st == "wrong":
            with lock:
                status["wrong"] = int(status.get("wrong", 0)) + 1
                wrong = status["wrong"]
            flush(state="wrong", code="", error="配对码不正确（第 %d 次错误，最多 3 次）" % wrong)
        elif st == "paired":
            flush(state="paired", code="", peer=text or "", error="")
        elif st == "failed":
            flush(state="failed", error=text or "配对失败", code="")
        elif st == "stopped":
            with lock:
                current = status.get("state")
            if current not in ("paired", "failed", "cancelled"):
                flush(state="stopped", code="")

    def on_log(line):
        # Keep the last log line in the status JSON for diagnostics.
        try:
            flush(log=str(line)[:240])
        except Exception:
            pass

    ann = announcer_mod.Announcer(state.home(), name, ways.DEFAULT, on_state=on_state, on_log=on_log)
    ann_holder["ann"] = ann
    flush(state="starting")

    info = netinfo.discover()
    wifi = info.get("wifi") or {}
    if not ann.start():
        reason = ann.error or "无法启动配对广播"
        if "Wi-Fi" in reason:
            reason = "未连接 Wi-Fi：请先连接 Wi-Fi（本地配对广播只能通过 Wi-Fi 接口发送）"
        flush(state="failed", error=reason, local_network=False)
        print("FAILED " + reason)
        return 1

    flush(state="announcing", wifi=wifi.get("addr", ""))
    started = time.monotonic()
    failed_reason = ""
    cancelled = False
    while True:
        time.sleep(0.2)
        with lock:
            current = status.get("state")
            wrong = int(status.get("wrong", 0))
        if current == "paired":
            break
        if os.path.exists(cancel_path):
            cancelled = True
            break
        if wrong >= flow.TRIES:
            failed_reason = "配对码连续错误 3 次，已停止配对；请重新开始配对"
            break
        waited = time.monotonic() - started
        try:
            sent_any = any(getattr(w, "sent", 0) > 0 for w in ann.ways)
        except Exception:
            sent_any = True
        with lock:
            status["local_network"] = bool(sent_any)
        if waited > flow.LOCAL_NETWORK_WAIT and not sent_any and ann.state in ("announcing", "connected", "code"):
            failed_reason = ("无法发送本地网络配对广播：请到 系统设置 → 隐私与安全性 → 本地网络 中允许 Terminal_Jailed，"
                             "并确认已连接 Wi-Fi 后重试")
            break
        if waited > wait_seconds:
            failed_reason = ("等待设备连接超时（%d 秒）：请确认已连接 Wi-Fi，并前往 设置 → 隐私与安全性 → 开发者模式，"
                             "点按「与 Terminal_Jailed 配对」" % int(wait_seconds))
            break
        if ann.state == "failed":
            failed_reason = ann.error or "配对失败"
            break
        # heartbeat so Swift knows the process is still alive
        flush()

    if failed_reason:
        flush(state="failed", error=failed_reason, code="", local_network=False)
        try:
            ann.stop()
        except Exception:
            pass
        print("FAILED " + failed_reason)
        return 1
    if cancelled:
        flush(state="cancelled", error="已取消配对", code="")
        try:
            ann.stop()
        except Exception:
            pass
        print("CANCELLED")
        return 1

    record = ann.record
    if record is None:
        flush(state="failed", error="配对未产生配对记录", code="")
        try:
            ann.stop()
        except Exception:
            pass
        return 1
    try:
        state.write_private(flow.record_path(), record.to_xml())
        exports = state.exports()
        os.makedirs(exports, exist_ok=True)
        state.write_private(os.path.join(exports, "pairing.plist"), record.remote_only_xml())
        docs = os.path.dirname(state.home())
        peak_dir = os.path.join(docs, "Terminal_Jailed")
        os.makedirs(peak_dir, exist_ok=True)
        state.write_private(os.path.join(peak_dir, "pairing.plist"), record.to_xml())
    except OSError as exc:
        flush(state="failed", error="配对成功但保存 pairing.plist 失败：%s" % exc)
        try:
            ann.stop()
        except Exception:
            pass
        return 1
    try:
        ann.stop()
    except Exception:
        pass
    peer_name = record.peer.name or "iOS 设备"
    flush(state="paired", code="", peer=peer_name, error="", pairing_file=flow.record_path())
    print("PAIRED " + peer_name)
    return 0


def pairing_summary():
    from baristore.pairing import flow
    record = flow.load_record()
    if record is None:
        return {"paired": False, "pairing_file": flow.record_path()}
    host = record.host
    peer = record.peer
    return {
        "paired": True,
        "pairing_file": flow.record_path(),
        "export_file": os.path.join(os.path.dirname(os.path.dirname(flow.record_path())), "BariStore", "pairing.plist"),
        "host_identifier": host.identifier,
        "peer": {"name": peer.name, "model": peer.model, "udid": peer.udid, "identifier": peer.identifier},
        "paired_at": os.path.getmtime(flow.record_path()) if os.path.exists(flow.record_path()) else 0,
    }


def cmd_pairinfo(args):
    data = pairing_summary()
    if args.json:
        print(json.dumps(data, ensure_ascii=False))
        return 0
    if not data.get("paired"):
        print("尚未配对。请回到 Terminal_Jailed 的「调试」页面开始本机配对。")
        return 0
    peer = data.get("peer") or {}
    print("已配对设备：%s（%s）" % (peer.get("name") or "iOS 设备", peer.get("model") or "?"))
    print("UDID：%s" % (peer.get("udid") or "-"))
    print("Host 标识：%s" % (data.get("host_identifier") or "-"))
    print("配对文件：%s" % data.get("pairing_file"))
    print("导出文件（SideStore/StikDebug 兼容）：%s" % data.get("export_file"))
    return 0


def cmd_deletepair(args):
    from baristore import state
    from baristore.pairing import flow
    removed = []
    for path in (flow.record_path(),
                 os.path.join(state.exports(), "pairing.plist"),
                 os.path.join(os.path.dirname(state.home()), "Terminal_Jailed", "pairing.plist"),
                 os.path.join(state.home(), "peak-pair-status.json"),
                 os.path.join(state.home(), "device-port")):
        try:
            if os.path.exists(path):
                os.remove(path)
                removed.append(path)
        except OSError:
            pass
    print("已清除配对记录" if removed else "没有可清除的配对记录")
    return 0


# ---------------------------------------------------------------------------
# loopback VPN / status


def collect_status():
    from baristore import state
    from baristore.pairing import announcer, flow, mdns, netinfo, ways  # noqa: F401
    from baristore.device import session

    info = netinfo.discover()
    wifi = info.get("wifi")
    vpn = info.get("vpn")
    wifi_joined = netinfo.wifi_joined()
    looped = False
    looped_error = ""
    try:
        looped = bool(session.looped(0.9))
    except Exception as exc:
        looped_error = str(exc)
    record = flow.load_record()
    route_reason = ""
    if not wifi_joined:
        route_reason = "未连接 Wi-Fi（本机调试需要 Wi-Fi，回环 VPN 不会把移动数据接口的服务反射回来）"
    elif not looped:
        route_reason = "回环 VPN 未连接：请打开并连接 LocalDevVPN（或使用 Clash Mi / Karing 的回环 VPN 配置）"
    data = {
        "wifi_joined": bool(wifi_joined),
        "wifi": wifi,
        "vpn": vpn,
        "loopback": bool(looped),
        "loopback_error": looped_error,
        "route": "ok" if (wifi_joined and looped) else route_reason,
        "interfaces": [i.get("name") for i in info.get("interfaces", [])],
        "ifconfig": info.get("how"),
        "paired": record is not None,
        "pairing_file": flow.record_path(),
        "pair_status": read_pair_status(os.path.join(state.home(), "peak-pair-status.json")),
        "expo": None,
        "ts": time.time(),
    }
    if record is not None:
        peer = record.peer
        data["peer"] = {"name": peer.name, "model": peer.model, "udid": peer.udid}
    return data


def cmd_status(args):
    data = collect_status()
    print(json.dumps(data, ensure_ascii=False))
    return 0


def cmd_vpn(args):
    data = collect_status()
    wifi = data.get("wifi") or {}
    vpn = data.get("vpn") or {}
    print("Wi-Fi：%s" % (("已连接 %s (%s)" % (wifi.get("addr"), wifi.get("iface"))) if data.get("wifi_joined") else "未连接"))
    print("VPN 隧道：%s" % (("%s · %s" % (vpn.get("iface"), vpn.get("addr"))) if vpn else "未检测到 utun/ipsec 隧道"))
    print("回环 VPN（10.7.0.1 反射检测）：%s" % ("通过" if data.get("loopback") else "未通过"))
    print("连接状态：%s" % ("可用（Wi-Fi + 回环 VPN）" if data.get("route") == "ok" else data.get("route")))
    return 0


# ---------------------------------------------------------------------------
# device session commands


def _open_session(progress=None):
    global services
    from baristore.pairing import flow
    from baristore.device import session, services as _services
    services = _services
    record = flow.load_record()
    if record is None:
        raise RuntimeError("尚未配对：请先在 Terminal_Jailed「调试」页面开始本机配对")
    why = session.route()
    if why:
        raise RuntimeError(why)
    endpoint = session.endpoint(lambda pct: progress and progress("寻找设备 RemotePairing 服务 %d%%" % pct))
    return record, session.Session(record, endpoint)


def _lockdown_values(session_obj, keys):
    from baristore.device import services
    values = {}
    try:
        sc = services.ServiceConn.open(session_obj, services.LOCKDOWN)
        try:
            for key in keys:
                try:
                    reply = sc.request({"Label": "Terminal_Jailed", "Request": "GetValue", "Key": key})
                    if "Value" in reply:
                        values[key] = reply["Value"]
                except Exception:
                    pass
        finally:
            sc.close()
    except Exception:
        pass
    return values


def collect_info(progress=None):
    record, sess = _open_session(progress)
    try:
        props = sess.properties or {}
        props = {k: v for k, v in props.items() if isinstance(v, (str, int, float, bool)) or k in ("ProductType", "OSVersion", "DeviceName", "BuildVersion")}
        values = _lockdown_values(sess, ("DeviceName", "ProductType", "ProductVersion", "BuildVersion", "UniqueDeviceID"))
        try:
            devmode = services.developer_mode(sess)
        except Exception:
            devmode = None
        info = {
            "name": values.get("DeviceName") or props.get("DeviceName") or (record.peer.name if record else ""),
            "model": values.get("ProductType") or props.get("ProductType") or (record.peer.model if record else ""),
            "ios": values.get("ProductVersion") or props.get("OSVersion") or "",
            "build": values.get("BuildVersion") or props.get("BuildVersion") or "",
            "udid": values.get("UniqueDeviceID") or sess.udid or (record.peer.udid if record else ""),
            "developer_mode": devmode,
            "service_count": len(sess.services),
            "rsd": sorted(sess.services.keys()),
            "props": {k: str(v)[:120] for k, v in props.items()},
        }
        return info
    finally:
        sess.close()


def cmd_info(args):
    info = collect_info()
    if args.json:
        print(json.dumps(info, ensure_ascii=False))
        return 0
    print("设备：%s" % (info.get("name") or "iOS 设备"))
    print("型号：%s" % (info.get("model") or "?"))
    print("系统：iOS %s (%s)" % (info.get("ios") or "?", info.get("build") or "?"))
    print("UDID：%s" % (info.get("udid") or "-"))
    dm = info.get("developer_mode")
    print("开发者模式：%s" % ("已开启" if dm is True else ("未开启" if dm is False else "未知")))
    print("RSD 服务：%d 个" % info.get("service_count", 0))
    return 0


def cmd_devices(args):
    data = collect_status()
    summary = pairing_summary()
    wifi = data.get("wifi") or {}
    print("Devices (on-device loopback)")
    print("  Wi-Fi: %s" % (("%s (%s)" % (wifi.get("addr"), wifi.get("iface"))) if data.get("wifi_joined") else "not connected"))
    print("  Loopback VPN: %s" % ("connected" if data.get("loopback") else "not connected"))
    if not summary.get("paired"):
        print("  (not paired; run pairing from Terminal_Jailed Debug tab)")
        return 0
    peer = summary.get("peer") or {}
    print("  %s (%s)  paired  udid=%s" % (peer.get("name") or "iOS Device", peer.get("model") or "?", peer.get("udid") or "-"))
    if data.get("route") == "ok":
        try:
            info = collect_info()
            print("  state=connected  iOS %s  DeveloperMode=%s  services=%d" % (
                info.get("ios") or "?", info.get("developer_mode"), info.get("service_count", 0)))
        except Exception as exc:
            print("  state=offline  (%s)" % exc)
    else:
        print("  state=unavailable  (%s)" % data.get("route"))
    return 0


def cmd_services(args):
    info = collect_info()
    for name in info.get("rsd", []):
        print(name)
    return 0


def cmd_apps(args):
    record, sess = _open_session()
    try:
        apps = services.installed_apps(sess)
    finally:
        sess.close()
    apps = sorted(apps, key=lambda a: (a.get("CFBundleDisplayName") or a.get("CFBundleName") or a.get("CFBundleIdentifier") or "").lower())
    if args.json:
        print(json.dumps(apps, ensure_ascii=False))
        return 0
    print("%-34s %-14s %s" % ("Bundle ID", "Version", "Name"))
    for app in apps:
        print("%-34s %-14s %s" % (app.get("CFBundleIdentifier") or "?", app.get("CFBundleShortVersionString") or "?", app.get("CFBundleDisplayName") or app.get("CFBundleName") or ""))
    print("共 %d 个用户 App" % len(apps))
    return 0


def cmd_launch(args):
    if not args.bundle_id:
        print("用法：peakdebug launch <bundleID> [参数...]")
        return 2
    from baristore.device import jit
    record, sess = _open_session()
    try:
        pid = jit.launch(sess, args.bundle_id, False, tuple(args.arguments or []))
    finally:
        sess.close()
    print("已启动 %s，PID=%s" % (args.bundle_id, pid))
    return 0


def cmd_install(args):
    if not args.path:
        print("用法：peakdebug install <file.ipa>")
        return 2
    path = os.path.abspath(os.path.expanduser(args.path))
    if not os.path.isfile(path):
        print("找不到 IPA 文件：%s" % path)
        return 1
    record, sess = _open_session()
    try:
        def progress(status, pct):
            print("  [%3d%%] %s" % (int(pct or 0), status))
        services.install(sess, path, progress)
    finally:
        sess.close()
    print("安装完成：%s" % path)
    return 0


def cmd_uninstall(args):
    if not args.bundle_id:
        print("用法：peakdebug uninstall <bundleID>")
        return 2
    record, sess = _open_session()
    try:
        services.uninstall(sess, args.bundle_id)
    finally:
        sess.close()
    print("已卸载：%s" % args.bundle_id)
    return 0


def cmd_profile(args):
    if not args.path:
        print("用法：peakdebug profile <file.mobileprovision>")
        return 2
    path = os.path.abspath(os.path.expanduser(args.path))
    with open(path, "rb") as f:
        data = f.read()
    record, sess = _open_session()
    try:
        services.install_profile(sess, data)
    finally:
        sess.close()
    print("已安装描述文件：%s" % path)
    return 0


def cmd_lsapp(args):
    if not args.bundle_id:
        print("用法：peakdebug lsapp <bundleID> [路径] [--docs]")
        return 2
    record, sess = _open_session()
    try:
        afc = services.app_container(sess, args.bundle_id, bool(args.docs))
        try:
            names = afc.read_dir(args.path or "/")
        finally:
            afc.close()
    finally:
        sess.close()
    for name in sorted(names):
        print(name)
    return 0


def cmd_pull(args):
    if not (args.bundle_id and args.remote and args.local):
        print("用法：peakdebug pull <bundleID> <设备内路径> <本地路径> [--docs]")
        return 2
    record, sess = _open_session()
    try:
        afc = services.app_container(sess, args.bundle_id, bool(args.docs))
        try:
            data = afc.read_file(args.remote, 256 << 20)
        finally:
            afc.close()
    finally:
        sess.close()
    local = os.path.abspath(os.path.expanduser(args.local))
    os.makedirs(os.path.dirname(local) or ".", exist_ok=True)
    with open(local, "wb") as f:
        f.write(data)
    print("已复制出 %s → %s（%d 字节）" % (args.remote, local, len(data)))
    return 0


def cmd_push(args):
    if not (args.bundle_id and args.local and args.remote):
        print("用法：peakdebug push <bundleID> <本地路径> <设备内路径> [--docs]")
        return 2
    local = os.path.abspath(os.path.expanduser(args.local))
    size = os.path.getsize(local)
    record, sess = _open_session()
    try:
        afc = services.app_container(sess, args.bundle_id, bool(args.docs))
        try:
            with open(local, "rb") as f:
                afc.write_file(args.remote, f, size)
        finally:
            afc.close()
    finally:
        sess.close()
    print("已推送到 %s（%d 字节）" % (args.remote, size))
    return 0


def cmd_doctor(args):
    data = collect_status()
    wifi = data.get("wifi") or {}
    vpn = data.get("vpn") or {}
    print("Terminal_Jailed on-device debug checks")
    print("  Python: %s; cryptography %s" % (sys.version.split()[0], _safe_version("cryptography")))
    print("  Wi-Fi: %s" % (("%s on %s" % (wifi.get("addr"), wifi.get("iface"))) if data.get("wifi_joined") else "not joined"))
    print("  VPN tunnel: %s" % (("%s %s" % (vpn.get("iface"), vpn.get("addr"))) if vpn else "none"))
    print("  Loopback 10.7.0.1: %s" % ("ok" if data.get("loopback") else "not detected"))
    print("  Connection: %s" % ("Wi-Fi + loopback VPN ready" if data.get("route") == "ok" else data.get("route")))
    summary = pairing_summary()
    if not summary.get("paired"):
        print("  Pairing: none yet (use Terminal_Jailed Debug tab → 开始本机配对)")
        return 0
    peer = summary.get("peer") or {}
    print("  Pairing: %s (%s), udid %s" % (peer.get("name") or "iOS device", peer.get("model") or "?", (peer.get("udid") or "-")[:12]))
    if data.get("route") == "ok":
        try:
            info = collect_info()
            print("  Tunnel: ok, %d RSD services, Developer Mode %s, iOS %s" % (
                info.get("service_count", 0), info.get("developer_mode"), info.get("ios") or "?"))
        except Exception as exc:
            print("  Tunnel: FAILED: %s" % exc)
    else:
        print("  Tunnel: skipped (need Wi-Fi + loopback VPN)")
    return 0


def _safe_version(name):
    try:
        mod = __import__(name)
        return getattr(mod, "__version__", "?")
    except Exception:
        return "missing"


# ---------------------------------------------------------------------------


def main(argv=None):
    parser = argparse.ArgumentParser(prog="peak_bari", add_help=True)
    sub = parser.add_subparsers(dest="command")

    p = sub.add_parser("pair")
    p.add_argument("--name", default="Terminal_Jailed")
    p.add_argument("--status", default="/tmp/peak-pair-status.json")
    p.add_argument("--cancel", default="/tmp/peak-pair-cancel")
    p.add_argument("--wait", type=float, default=300.0)
    p.set_defaults(func=cmd_pair)

    p = sub.add_parser("status"); p.set_defaults(func=cmd_status)
    p = sub.add_parser("vpn"); p.set_defaults(func=cmd_vpn)
    p = sub.add_parser("pairinfo"); p.add_argument("--json", action="store_true"); p.set_defaults(func=cmd_pairinfo)
    p = sub.add_parser("deletepair"); p.set_defaults(func=cmd_deletepair)
    p = sub.add_parser("info"); p.add_argument("--json", action="store_true"); p.set_defaults(func=cmd_info)
    p = sub.add_parser("devices"); p.set_defaults(func=cmd_devices)
    p = sub.add_parser("services"); p.set_defaults(func=cmd_services)
    p = sub.add_parser("apps"); p.add_argument("--json", action="store_true"); p.set_defaults(func=cmd_apps)

    p = sub.add_parser("launch")
    p.add_argument("bundle_id")
    p.add_argument("arguments", nargs="*")
    p.set_defaults(func=cmd_launch)

    p = sub.add_parser("install"); p.add_argument("path"); p.set_defaults(func=cmd_install)
    p = sub.add_parser("uninstall"); p.add_argument("bundle_id"); p.set_defaults(func=cmd_uninstall)
    p = sub.add_parser("profile"); p.add_argument("path"); p.set_defaults(func=cmd_profile)

    p = sub.add_parser("lsapp")
    p.add_argument("bundle_id")
    p.add_argument("path", nargs="?", default="/")
    p.add_argument("--docs", action="store_true")
    p.set_defaults(func=cmd_lsapp)

    p = sub.add_parser("pull")
    p.add_argument("bundle_id")
    p.add_argument("remote")
    p.add_argument("local")
    p.add_argument("--docs", action="store_true")
    p.set_defaults(func=cmd_pull)

    p = sub.add_parser("push")
    p.add_argument("bundle_id")
    p.add_argument("local")
    p.add_argument("remote")
    p.add_argument("--docs", action="store_true")
    p.set_defaults(func=cmd_push)

    p = sub.add_parser("doctor"); p.set_defaults(func=cmd_doctor)

    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help()
        return 2
    try:
        return args.func(args) or 0
    except KeyboardInterrupt:
        print("已中断")
        return 130
    except Exception as exc:
        print("错误：%s" % exc)
        return 1


if __name__ == "__main__":
    sys.exit(main())
