import Foundation
public import HimalayaCore

public extension ColabPythonBridgeScripts {
    /// Owner-fenced remote SSH zombie session reaper executed strictly via `proxy_guard.py` (`colab exec`).
    ///
    /// Hardening invariants (Carbon adversarial audit):
    /// - Holds `owner.lock` (`fcntl.flock LOCK_EX`) across the ENTIRE fence check -> `/proc` scan -> `SIGTERM` ->
    ///   bounded wait -> `SIGKILL` sequence so a concurrent Mode A `claimActive` from another Mac cannot race between
    ///   fence verification and signal delivery (zero TOCTOU).
    /// - Strictly fail-closed on `owner.json`: empty `local_device_id`, corrupt/unreadable/non-dict `owner.json`,
    ///   missing/empty `owner_device_id`, non-int `lease_epoch`, mismatched `owner_device_id` or `expected_epoch`,
    ///   non-`"active"` `state` (`parked_keepalive`/`detached_offline`), missing `owner.json` when `expected_epoch > 0`,
    ///   or `OSError` acquiring `owner.lock` ALL emit `fenced_out` without sending any signal.
    /// - Records `/proc/<pid>/stat` field 22 (`starttime`) and re-verifies PID identity (`starttime`, `comm`, `cmdline`,
    ///   non-listener) before EVERY `SIGTERM` and `SIGKILL` to eliminate PID-reuse kills.
    /// - Protects `sshd` listeners (`-D` / `-De` / `[listener]` / non-sshd parent `/sshd`), `self` ancestors, and all
    ///   non-`sshd` processes (`llama-server`, `cloudflared`, `jupyter-server`, `node`, `himalaya-watchdog`); handles
    ///   OpenSSH 8.x pre-auth re-exec (`sshd -D ... -R`), privsep grandchildren, OpenSSH 9.8+ `sshd-session`, and
    ///   reparented (`ppid == 1`) explicit `sshd: ...` session children.
    static func remoteReapStaleSSHSessionsScript(
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        graceSeconds: Double = 1.5
    ) -> String {
        var reqObj: [String: Any] = [
            "device_id": device.deviceID,
            "grace_seconds": max(0.2, min(graceSeconds, 5.0))
        ]
        if let expectedEpoch {
            reqObj["expected_epoch"] = expectedEpoch
        }
        let reqData = (try? JSONSerialization.data(withJSONObject: reqObj, options: [.sortedKeys])) ?? Data("{}".utf8)
        let reqB64 = reqData.base64EncodedString()

        return #"""
        import base64, fcntl, json, os, signal, sys, time

        _REQ = json.loads(base64.b64decode("\#(reqB64)").decode("utf-8"))
        STATE_DIR = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
        PROC_ROOT = os.environ.get("HIMALAYA_PROC_ROOT", "/proc")
        OWNER_FILE = os.path.join(STATE_DIR, "owner.json")
        OWNER_LOCK_FILE = os.path.join(STATE_DIR, "owner.lock")

        def _emit(payload):
            sys.stdout.write("HIMALAYA_SSH_REAP:" + json.dumps(payload, separators=(",", ":"), sort_keys=True) + "\n")
            sys.stdout.flush()

        def _read_proc_info(pid):
            try:
                raw_stat = open(f"{PROC_ROOT}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
            except OSError:
                return None
            lp = raw_stat.find("(")
            rp = raw_stat.rfind(")")
            if lp < 0 or rp <= lp:
                return None
            comm = raw_stat[lp + 1:rp]
            rest = raw_stat[rp + 2:].split()
            if len(rest) < 2:
                return None
            state = rest[0]
            try:
                ppid = int(rest[1])
            except ValueError:
                return None
            starttime = rest[19] if len(rest) > 19 else None
            try:
                raw_cmd = open(f"{PROC_ROOT}/{pid}/cmdline", "rb").read()
                raw_tokens = [t.decode("utf-8", errors="ignore") for t in raw_cmd.split(b"\x00") if t]
            except OSError:
                raw_tokens = []
            cmd = " ".join(raw_tokens)
            # OpenSSH setproctitle packs flags into argv[0] separated by spaces; split both NUL and whitespace for flag checks.
            all_tokens = cmd.split()
            return {
                "pid": pid,
                "ppid": ppid,
                "comm": comm,
                "state": state,
                "starttime": starttime,
                "tokens": raw_tokens,
                "all_tokens": all_tokens,
                "cmd": cmd,
            }

        def _scan_procs():
            procs = {}
            try:
                entries = os.listdir(PROC_ROOT)
            except OSError:
                return procs
            for name in entries:
                if not name.isdigit():
                    continue
                pid = int(name)
                if pid <= 1:
                    continue
                info = _read_proc_info(pid)
                if info is not None:
                    procs[pid] = info
            return procs

        def _is_pid_alive(pid, expected_st=None):
            if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1:
                return False
            info = _read_proc_info(pid)
            if info is not None:
                if info.get("state") in ("Z", "X"):
                    return False
                if expected_st is not None and info.get("starttime") != expected_st:
                    return False
            elif PROC_ROOT == "/proc":
                return False
            try:
                os.kill(pid, 0)
                return True
            except PermissionError:
                return True
            except OSError:
                return False

        def _self_ancestors(procs):
            anc = set()
            cur = os.getpid()
            for _ in range(32):
                if cur <= 1 or cur in anc:
                    break
                anc.add(cur)
                info = procs.get(cur)
                if not info:
                    break
                cur = info["ppid"]
            return anc

        def _has_short_flag(tokens, flag):
            for tok in tokens:
                if tok == f"-{flag}":
                    return True
                if (
                    tok.startswith("-")
                    and not tok.startswith("--")
                    and len(tok) > 2
                    and tok[1:].isalpha()
                    and tok[1] not in ("o", "f", "h", "c", "C", "E", "g", "p", "u")
                    and flag in tok[1:]
                ):
                    return True
            return False

        def _is_sshd_name(info):
            comm_l = info["comm"].lower()
            cmd_l = info["cmd"].lower()
            if comm_l in ("sshd", "sshd-session") or comm_l.startswith("sshd ") or comm_l.startswith("sshd-session"):
                return True
            if cmd_l.startswith("sshd:") or cmd_l.startswith("sshd-session:"):
                return True
            return False

        def _is_listener(info, procs):
            if info["state"] in ("Z", "X") or not _is_sshd_name(info):
                return False
            comm_l = info["comm"].lower()
            cmd_l = info["cmd"].lower()
            if comm_l.startswith("sshd-session") or cmd_l.startswith("sshd-session:"):
                return False
            if "[listener]" in cmd_l:
                return True
            all_tokens = info["all_tokens"]
            if _has_short_flag(all_tokens, "R"):
                return False
            parent = procs.get(info["ppid"])
            parent_is_sshd = parent is not None and _is_sshd_name(parent)
            if parent_is_sshd:
                return False
            if _has_short_flag(all_tokens, "D") or "/sshd" in cmd_l:
                return True
            return False

        def _has_listener_ancestor(pid, procs, listener_pids):
            cur = procs.get(pid, {}).get("ppid", 0)
            seen = {pid}
            for _ in range(8):
                if cur in listener_pids:
                    return True
                if cur <= 1 or cur in seen:
                    return False
                seen.add(cur)
                parent = procs.get(cur)
                if not parent:
                    return False
                cur = parent["ppid"]
            return False

        def _is_target_candidate(info, procs, listener_pids, ancestors):
            pid = info["pid"]
            if pid in listener_pids or pid in ancestors or info["state"] in ("Z", "X"):
                return False
            if not _is_sshd_name(info):
                return False
            comm_l = info["comm"].lower()
            cmd_l = info["cmd"].lower()
            all_tokens = info["all_tokens"]
            if "[listener]" in cmd_l:
                return False
            has_d = _has_short_flag(all_tokens, "D")
            has_r = _has_short_flag(all_tokens, "R")
            if has_d and not has_r:
                return False
            if _has_listener_ancestor(pid, procs, listener_pids):
                return True
            if comm_l.startswith("sshd-session") or cmd_l.startswith("sshd-session:"):
                return True
            if info["ppid"] == 1 and cmd_l.startswith("sshd: ") and "/sshd" not in cmd_l and not has_d:
                return True
            return False

        def _is_verified_target_alive(pid, expected_st, listener_pids):
            if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1 or pid in listener_pids:
                return False
            cur = _read_proc_info(pid)
            if cur is None:
                return False
            if cur.get("state") in ("Z", "X"):
                return False
            if expected_st is not None and cur.get("starttime") != expected_st:
                return False
            if not _is_sshd_name(cur):
                return False
            cmd_l = cur["cmd"].lower()
            if "[listener]" in cmd_l:
                return False
            if _has_short_flag(cur["all_tokens"], "D") and not _has_short_flag(cur["all_tokens"], "R"):
                return False
            try:
                os.kill(pid, 0)
                return True
            except PermissionError:
                return True
            except OSError:
                return False

        local_device_id = str(_REQ.get("device_id") or "").strip()
        raw_expected = _REQ.get("expected_epoch")
        expected_epoch = raw_expected if isinstance(raw_expected, int) and not isinstance(raw_expected, bool) else None
        grace_s = float(_REQ.get("grace_seconds") or 1.5)

        try:
            os.makedirs(STATE_DIR, exist_ok=True)
            try:
                os.chmod(STATE_DIR, 0o700)
            except OSError:
                pass
            lfh = open(OWNER_LOCK_FILE, "a+", encoding="utf-8")
        except OSError:
            _emit({
                "outcome": "fenced_out",
                "reaped_pids": [],
                "listener_alive": False,
                "owner": None,
            })
            sys.exit(0)

        with lfh:
            try:
                fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
            except OSError:
                _emit({
                    "outcome": "fenced_out",
                    "reaped_pids": [],
                    "listener_alive": False,
                    "owner": None,
                })
                sys.exit(0)

            server_now = round(time.time(), 3)
            owner_out = None
            fenced_out = False

            if not local_device_id:
                fenced_out = True
            elif os.path.lexists(OWNER_FILE):
                try:
                    with open(OWNER_FILE, "r", encoding="utf-8") as ofh:
                        existing = json.load(ofh)
                except Exception:
                    existing = None
                if not isinstance(existing, dict):
                    fenced_out = True
                else:
                    owner_out = dict(existing)
                    owner_out["server_now_epoch"] = server_now
                    owner_dev = str(existing.get("owner_device_id") or "").strip()
                    raw_ep = existing.get("lease_epoch")
                    cur_ep = raw_ep if isinstance(raw_ep, int) and not isinstance(raw_ep, bool) and raw_ep >= 0 else None
                    owner_state = str(existing.get("state") or "").strip().lower()
                    if (
                        not owner_dev
                        or owner_dev != local_device_id
                        or cur_ep is None
                        or owner_state != "active"
                        or (expected_epoch is not None and cur_ep != expected_epoch)
                    ):
                        fenced_out = True
            else:
                if expected_epoch is not None and expected_epoch > 0:
                    fenced_out = True

            procs = _scan_procs()
            listener_pids = {pid for pid, info in procs.items() if _is_listener(info, procs)}
            listener_st = {pid: procs[pid]["starttime"] for pid in listener_pids}

            if fenced_out:
                listener_alive = bool(listener_pids) and any(_is_pid_alive(p, listener_st.get(p)) for p in listener_pids)
                _emit({
                    "outcome": "fenced_out",
                    "reaped_pids": [],
                    "listener_alive": listener_alive,
                    "owner": owner_out,
                })
                sys.exit(0)

            ancestors = _self_ancestors(procs)
            target_map = {}
            for pid, info in procs.items():
                if _is_target_candidate(info, procs, listener_pids, ancestors):
                    target_map[pid] = info["starttime"]
            target_pids = sorted(target_map.keys())

            if not target_pids:
                listener_alive = bool(listener_pids) and any(_is_pid_alive(p, listener_st.get(p)) for p in listener_pids)
                _emit({
                    "outcome": "no_zombie_found",
                    "reaped_pids": [],
                    "listener_alive": listener_alive,
                    "owner": owner_out,
                })
                sys.exit(0)

            signaled = []
            for pid in target_pids:
                if not _is_verified_target_alive(pid, target_map[pid], listener_pids):
                    continue
                try:
                    os.kill(pid, signal.SIGTERM)
                    signaled.append(pid)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    pass

            deadline = time.monotonic() + max(0.2, min(grace_s, 5.0))
            while time.monotonic() < deadline:
                if not any(_is_verified_target_alive(p, target_map[p], listener_pids) for p in signaled):
                    break
                time.sleep(0.05)

            survivors = [p for p in signaled if _is_verified_target_alive(p, target_map[p], listener_pids)]
            for pid in survivors:
                if not _is_verified_target_alive(pid, target_map[pid], listener_pids):
                    continue
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except PermissionError:
                    pass
            if survivors:
                kill_deadline = time.monotonic() + 0.5
                while time.monotonic() < kill_deadline:
                    if not any(_is_verified_target_alive(p, target_map[p], listener_pids) for p in survivors):
                        break
                    time.sleep(0.05)

            reaped = sorted(p for p in signaled if not _is_verified_target_alive(p, target_map[p], listener_pids))
            if reaped:
                time.sleep(0.15)

            listener_alive = bool(listener_pids) and any(_is_pid_alive(p, listener_st.get(p)) for p in listener_pids)
            _emit({
                "outcome": "reaped" if reaped else "no_zombie_found",
                "reaped_pids": reaped,
                "listener_alive": listener_alive,
                "owner": owner_out,
            })
        """#
    }
}
