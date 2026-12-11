import Foundation

/// Hardened embedded Python bridge scripts executed strictly by `colab`'s owning Python interpreter
/// (or on the Colab VM via `colab exec`).
public enum ColabPythonBridgeScripts {

    // MARK: - Shared Private Python Preludes

    private static let commonPrelude: String = #"""
import json, os, sys, threading
ACTIVE_SERVICE, ACTIVE_USERNAME, SLOT_SERVICE = "google-colab-cli", "oauth_token", "dev.himalaya.colab.slot"
PENDING_BACKUP_USERNAME = "__himalaya_pending_add_backup__"

def _emit(payload, exit_code=None, prefix=""):
    sys.stdout.write(prefix + json.dumps(payload, separators=(",", ":"), ensure_ascii=True) + "\n")
    sys.stdout.flush()
    if exit_code is not None: sys.exit(exit_code)

def _extract_http_status(exc):
    st = getattr(getattr(exc, "response", None), "status_code", None)
    if isinstance(st, int): return st
    c = getattr(exc, "status_code", None)
    return c if isinstance(c, int) else None

def _run_with_timeout(timeout_sec, fn, *args, **kwargs):
    box = {"done": False, "value": None, "exc": None}
    def _w():
        try: box["value"] = fn(*args, **kwargs)
        except BaseException as exc: box["exc"] = exc
        finally: box["done"] = True
    t = threading.Thread(target=_w, daemon=True)
    t.start(); t.join(timeout=max(0.1, float(timeout_sec)))
    if not box["done"]: raise TimeoutError()
    if box["exc"] is not None: raise box["exc"]
    return box["value"]
"""#

    private static let slotKeyringShimSnippet: String = #"""
def _install_slot_keyring_shim(account_id, timeout_sec=None, fail_exit_tag=None, fail_exit_code=4):
    if not account_id: return None
    def _fail(msg, exc_cls, err_code):
        if fail_exit_tag:
            sys.stderr.write(f"[{fail_exit_tag}] {err_code}: {msg}\n"); sys.stderr.flush(); os._exit(int(fail_exit_code))
        raise exc_cls(err_code)
    try: import keyring as _km
    except BaseException as exc: _fail(f"Missing keyring module for slot ({type(exc).__name__})", RuntimeError, "keyring_unavailable")
    orig_get, orig_set, orig_del = getattr(_km, "get_password", None), getattr(_km, "set_password", None), getattr(_km, "delete_password", None)
    if not callable(orig_get): _fail("Missing keyring.get_password; refusing fail-closed", RuntimeError, "keyring_unavailable")
    try:
        slot_secret = _run_with_timeout(timeout_sec, orig_get, SLOT_SERVICE, account_id) if timeout_sec else orig_get(SLOT_SERVICE, account_id)
    except TimeoutError: raise
    except BaseException as exc: _fail(f"Failed reading slot keyring ({type(exc).__name__})", RuntimeError, "keyring_unavailable")
    if not slot_secret: _fail("Slot token missing in keyring; refusing fallback to active slot", LookupError, "slot_not_found")
    def _remap(s, u): return (SLOT_SERVICE, account_id) if (s == ACTIVE_SERVICE and u == ACTIVE_USERNAME) else (s, u)
    def _p_get(s, u, *a, **kw):
        v = orig_get(*_remap(s, u), *a, **kw)
        if v is None and (s, u) == (ACTIVE_SERVICE, ACTIVE_USERNAME): raise LookupError("slot_not_found")
        return v
    def _p_set(s, u, pw, *a, **kw):
        if not callable(orig_set): raise RuntimeError("keyring_unavailable")
        return orig_set(*_remap(s, u), pw, *a, **kw)
    def _p_del(s, u, *a, **kw): return orig_del(*_remap(s, u), *a, **kw) if callable(orig_del) else None
    _km.get_password = _p_get
    if callable(orig_set): _km.set_password = _p_set
    if callable(orig_del): _km.delete_password = _p_del
    return orig_set
"""#

    private static let slotClientBuilderSnippet: String = #"""
import re, time
ENDPOINT_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{1,254}[A-Za-z0-9]$")

def _is_valid_endpoint(ep):
    return bool(ep) and bool(ENDPOINT_RE.match(ep)) and (".." not in ep) and (not ep.isdigit()) and any(ch in "-_:" or ch.isdigit() for ch in ep)

def _build_slot_client_and_creds(account_id, timeout_sec, config_path=None):
    from colab_cli.client import Client, Prod
    if account_id:
        import keyring
        raw = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, account_id)
        if not raw: raise LookupError("slot_not_found")
        info = json.loads(raw)
        if not isinstance(info, dict): raise ValueError("invalid_slot_payload")
        try:
            from google.oauth2.credentials import Credentials
            from google.auth.transport.requests import AuthorizedSession, Request
        except ImportError:
            from colab_cli.auth import Credentials, Request, requests as _greq
            AuthorizedSession = _greq.AuthorizedSession
        creds = Credentials.from_authorized_user_info(info)
        if getattr(creds, "expired", False) and getattr(creds, "refresh_token", None):
            creds.refresh(Request())
            tj = getattr(creds, "to_json", None)
            if callable(tj):
                try: _run_with_timeout(timeout_sec, keyring.set_password, SLOT_SERVICE, account_id, tj())
                except Exception: pass
        return Client(Prod(), AuthorizedSession(creds)), creds
    import colab_cli.common as common
    if config_path: common.state.config_path = config_path
    client = common.state.client
    return client, getattr(getattr(client, "session", None), "credentials", None)

def _unassign_and_verify_endpoint(client, store, ep, skip_unassign=False, do_verify=True, verify_timeout=0.0, verify_poll_interval=0.25, post_unassign_hook=None):
    already_gone = False
    if not skip_unassign:
        try: client.unassign(ep)
        except Exception as u_exc:
            if _extract_http_status(u_exc) == 404: already_gone = True
            else: raise
    if callable(post_unassign_hook): post_unassign_hook()
    pruned = 0
    if store is not None:
        for name, sess in list((store.list() or {}).items()):
            if getattr(sess, "endpoint", None) == ep: store.remove(name); pruned += 1
    verified_absent, attempts = False, 0
    if do_verify:
        budget, delay = max(0.0, float(verify_timeout)), max(0.05, float(verify_poll_interval))
        dl = time.monotonic() + budget
        while True:
            attempts += 1
            if ep not in {getattr(a, "endpoint", None) for a in (client.list_assignments() or [])}:
                verified_absent = True; break
            now = time.monotonic()
            if budget <= 0.0 or now >= dl: break
            sf = min(delay, max(0.0, dl - now))
            if sf > 0: time.sleep(sf)
            delay = min(2.0, delay * 1.5)
    return already_gone, pruned, verified_absent, attempts
"""#

    // MARK: - 1. Keyring Slot Coordinator Bridge

    public static let keyringSlotBridge: String = commonPrelude + "\n" + #"""
import argparse

def _legacy_token_exists():
    return os.path.lexists(os.path.join(os.path.expanduser("~"), ".config", "colab-cli", "token.json"))

def _del_ign(km, t, s, u):
    try: _run_with_timeout(t, km.delete_password, s, u)
    except Exception as exc:
        if type(exc).__name__ != "PasswordDeleteError": raise

def _set_ver(km, t, s, u, v):
    _run_with_timeout(t, km.set_password, s, u, v)
    if _run_with_timeout(t, km.get_password, s, u) != v: raise RuntimeError("keyring_write_verification_failed")

def _del_ver(km, t, s, u):
    _del_ign(km, t, s, u)
    return _run_with_timeout(t, km.get_password, s, u) is None

def _same_cred(ra, rb):
    if not ra or not rb: return False
    if ra == rb: return True
    try: a, b = json.loads(ra), json.loads(rb)
    except Exception: return False
    if not isinstance(a, dict) or not isinstance(b, dict): return False
    rta, rtb, ca, cb = a.get("refresh_token"), b.get("refresh_token"), a.get("client_id"), b.get("client_id")
    return isinstance(rta, str) and bool(rta) and rta == rtb and isinstance(ca, str) and bool(ca) and ca == cb

def main():
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--timeout", type=float, default=10.0)
    p.add_argument("--known", action="append", default=[])
    p.add_argument("action", choices=["status", "begin-add", "commit-add", "rollback-add", "switch-slot", "delete-slot", "purge-all-slots"])
    p.add_argument("account_id", nargs="?")
    try: args = p.parse_args(sys.argv[1:])
    except SystemExit: _emit({"ok": False, "error_code": "invalid_arguments", "error_type": "ArgumentError"}, 2)
    try: import keyring
    except Exception as exc: _emit({"ok": False, "error_code": "keyring_unavailable", "error_type": type(exc).__name__, "http_status": _extract_http_status(exc)}, 1)

    t, legacy = args.timeout, _legacy_token_exists()
    get = lambda s, u: _run_with_timeout(t, keyring.get_password, s, u)
    try:
        if args.action == "status":
            _emit({"ok": True, "has_active_token": bool(get(ACTIVE_SERVICE, ACTIVE_USERNAME)), "has_pending_backup": bool(get(SLOT_SERVICE, PENDING_BACKUP_USERNAME)), "legacy_token_file_present": legacy}, 0)
        if args.action == "begin-add":
            if legacy: _emit({"ok": False, "error_code": "legacy_token_file_present", "legacy_token_file_present": True}, 2)
            if get(SLOT_SERVICE, PENDING_BACKUP_USERNAME): _emit({"ok": False, "error_code": "pending_backup_exists", "has_pending_backup": True}, 2)
            cur = get(ACTIVE_SERVICE, ACTIVE_USERNAME)
            _set_ver(keyring, t, SLOT_SERVICE, PENDING_BACKUP_USERNAME, json.dumps({"present": bool(cur), "value": cur or ""}, separators=(",", ":")))
            if cur is not None and not _del_ver(keyring, t, ACTIVE_SERVICE, ACTIVE_USERNAME):
                _del_ign(keyring, t, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
                _emit({"ok": False, "error_code": "active_slot_delete_failed", "error_type": "RuntimeError"}, 1)
            _emit({"ok": True, "backed_up_previous": bool(cur)}, 0)
        if args.action == "commit-add":
            if not args.account_id: _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, 2)
            tok = get(ACTIVE_SERVICE, ACTIVE_USERNAME)
            if not tok: _emit({"ok": False, "error_code": "active_token_missing", "error_type": "LookupError"}, 1)
            _set_ver(keyring, t, SLOT_SERVICE, args.account_id, tok)
            _del_ign(keyring, t, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({"ok": True, "account_id": args.account_id}, 0)
        if args.action == "rollback-add":
            raw_b = get(SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            if not raw_b: _emit({"ok": False, "error_code": "no_pending_backup", "error_type": "LookupError"}, 1)
            env = json.loads(raw_b)
            if env.get("present") and env.get("value"): _set_ver(keyring, t, ACTIVE_SERVICE, ACTIVE_USERNAME, env["value"])
            elif not _del_ver(keyring, t, ACTIVE_SERVICE, ACTIVE_USERNAME): _emit({"ok": False, "error_code": "active_slot_delete_failed", "error_type": "RuntimeError"}, 1)
            _del_ign(keyring, t, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({"ok": True, "restored_previous": bool(env.get("present"))}, 0)
        if args.action == "switch-slot":
            if legacy: _emit({"ok": False, "error_code": "legacy_token_file_present", "legacy_token_file_present": True}, 2)
            if get(SLOT_SERVICE, PENDING_BACKUP_USERNAME): _emit({"ok": False, "error_code": "pending_backup_exists", "has_pending_backup": True}, 2)
            if not args.account_id: _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, 2)
            stored = get(SLOT_SERVICE, args.account_id)
            if not stored: _emit({"ok": False, "error_code": "slot_not_found", "error_type": "LookupError"}, 1)
            cur, synced = get(ACTIVE_SERVICE, ACTIVE_USERNAME), None
            if cur:
                if _same_cred(cur, stored):
                    if cur != stored: _set_ver(keyring, t, SLOT_SERVICE, args.account_id, cur); synced = args.account_id
                    _emit({"ok": True, "account_id": args.account_id, "synced_outgoing": synced}, 0)
                matched_id = matched_val = None; seen = {args.account_id}
                for cid in args.known:
                    if not cid or cid in seen: continue
                    seen.add(cid)
                    cv = get(SLOT_SERVICE, cid)
                    if cv and _same_cred(cur, cv): matched_id, matched_val = cid, cv; break
                if matched_id is None: _emit({"ok": False, "error_code": "active_account_not_adopted", "error_type": "PermissionError"}, 2)
                if cur != matched_val: _set_ver(keyring, t, SLOT_SERVICE, matched_id, cur); synced = matched_id
            try: _set_ver(keyring, t, ACTIVE_SERVICE, ACTIVE_USERNAME, stored)
            except Exception as w_exc:
                if cur:
                    try: _run_with_timeout(t, keyring.set_password, ACTIVE_SERVICE, ACTIVE_USERNAME, cur)
                    except Exception: pass
                raise w_exc
            _emit({"ok": True, "account_id": args.account_id, "synced_outgoing": synced}, 0)
        if args.action == "delete-slot":
            if not args.account_id: _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, 2)
            tval, cur = get(SLOT_SERVICE, args.account_id), get(ACTIVE_SERVICE, ACTIVE_USERNAME)
            if tval and cur and _same_cred(cur, tval):
                if not any(kid and kid != args.account_id and (ov := get(SLOT_SERVICE, kid)) and _same_cred(cur, ov) for kid in args.known):
                    _emit({"ok": False, "error_code": "cannot_delete_active_slot", "error_type": "PermissionError"}, 2)
            if not _del_ver(keyring, t, SLOT_SERVICE, args.account_id): _emit({"ok": False, "error_code": "slot_delete_failed", "error_type": "RuntimeError"}, 1)
            _emit({"ok": True, "account_id": args.account_id}, 0)
        if args.action == "purge-all-slots":
            # L2 uninstall: unconditionally clears every known slot, the active token and any pending backup (no active-slot guard).
            targets = [(SLOT_SERVICE, kid) for kid in dict.fromkeys(k for k in args.known if k)]
            targets += [(ACTIVE_SERVICE, ACTIVE_USERNAME), (SLOT_SERVICE, PENDING_BACKUP_USERNAME)]
            failed = [1 for s, u in targets if not _del_ver(keyring, t, s, u)]
            if failed: _emit({"ok": False, "error_code": "purge_failed", "error_type": "RuntimeError"}, 1)
            _emit({"ok": True, "purged_slots": len(targets) - 2}, 0)
    except TimeoutError: _emit({"ok": False, "error_code": "keyring_timeout", "error_type": "TimeoutError", "http_status": None}, 1)
    except Exception as exc:
        ec = "keyring_write_verification_failed" if (isinstance(exc, RuntimeError) and exc.args and exc.args[0] == "keyring_write_verification_failed") else "keyring_error"
        _emit({"ok": False, "error_code": ec, "error_type": type(exc).__name__, "http_status": _extract_http_status(exc)}, 1)

if __name__ == "__main__": main()
"""#

    // MARK: - 2. Proxy Guard (`proxy_guard.py`)

    private static let sealPruneSessionSnippet: String = #"""
def _noop_prune_session(*_a, **_kw):
    return None
_noop_prune_session._himalaya_prune_noop = True

def _seal_prune_session():
    for mod_name in ("colab_cli.common", "colab_cli.state", "colab_cli.utils", "colab_cli.commands.execution"):
        try:
            mod = __import__(mod_name, fromlist=["*"])
        except Exception:
            continue
        for attr in ("prune_session",):
            if callable(getattr(mod, attr, None)):
                try: setattr(mod, attr, _noop_prune_session)
                except Exception: pass
        for container_name in ("State", "StateStore", "state"):
            obj = getattr(mod, container_name, None)
            if obj is not None and callable(getattr(obj, "prune_session", None)):
                try: setattr(obj, "prune_session", _noop_prune_session)
                except Exception: pass
"""#

    public static let proxyGuard: String = commonPrelude + "\n" + slotKeyringShimSnippet + "\n" + sealPruneSessionSnippet + "\n" + #"""
def _blocked_assign(*_a, **_kw):
    sys.stderr.write("[himalaya-proxy-guard] Blocked forbidden Client.assign during SSH proxy reconnect\n"); sys.stderr.flush(); os._exit(3)

def _extract_himalaya_account_id(argv):
    filtered, account_id, idx = [], None, 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--himalaya-account-id":
            if idx + 1 >= len(argv): sys.stderr.write("[himalaya-proxy-guard] Missing value for --himalaya-account-id\n"); sys.stderr.flush(); os._exit(2)
            account_id = argv[idx + 1]; idx += 2; continue
        if arg.startswith("--himalaya-account-id="): account_id = arg.split("=", 1)[1]; idx += 1; continue
        filtered.append(arg); idx += 1
    return account_id, filtered

def _install_guard():
    try: import colab_cli.client as _cm
    except BaseException as exc: sys.stderr.write(f"[himalaya-proxy-guard] Missing colab_cli.client ({type(exc).__name__})\n"); sys.stderr.flush(); os._exit(3)
    cls = getattr(_cm, "Client", None)
    if cls is None or not callable(getattr(cls, "assign", None)):
        sys.stderr.write("[himalaya-proxy-guard] Missing Client.assign symbol; refusing to run fail-closed\n"); sys.stderr.flush(); os._exit(3)
    cls.assign = _blocked_assign
    _seal_prune_session()
    try:
        import socket as _sock, websocket as _ws
        wcls = getattr(_ws, "WebSocket", None); orig = getattr(wcls, "connect", None) if wcls is not None else None
        if wcls is not None and callable(orig) and not getattr(orig, "_himalaya_origin_shim", False):
            def _patched(self, url, **opts):
                opts.setdefault("suppress_origin", True)
                # Synchronous websocket.WebSocket.connect does NOT accept ping_interval/ping_timeout;
                # inject TCP SO_KEEPALIVE via sockopt for half-open detection across macOS & Linux.
                ka_opt = (_sock.SOL_SOCKET, _sock.SO_KEEPALIVE, 1)
                existing_sockopt = opts.get("sockopt")
                if existing_sockopt is None:
                    opts["sockopt"] = [ka_opt]
                else:
                    merged = list(existing_sockopt)
                    if not any(isinstance(it, (tuple, list)) and len(it) >= 2 and it[0] == _sock.SOL_SOCKET and it[1] == _sock.SO_KEEPALIVE for it in merged):
                        merged.append(ka_opt)
                    opts["sockopt"] = merged
                return orig(self, url, **opts)
            _patched._himalaya_origin_shim = True; wcls.connect = _patched
    except Exception: pass

def main():
    account_id, filtered_args = _extract_himalaya_account_id(sys.argv[1:])
    _install_slot_keyring_shim(account_id, fail_exit_tag="himalaya-keyring-error", fail_exit_code=4)
    _install_guard()
    try: from colab_cli.cli import main as colab_main
    except BaseException as exc: sys.stderr.write(f"[himalaya-proxy-guard] Missing colab_cli.cli.main ({type(exc).__name__})\n"); sys.stderr.flush(); os._exit(3)
    sys.argv = ["colab"] + filtered_args; colab_main()

if __name__ == "__main__": main()
"""#

    // MARK: - 3. Google Drive Mount Bridge & FUSE Verification

    private static func driveFuseCheckLines(mountExpr: String, exitOnComplete: Bool) -> String {
        let exitBlock = exitOnComplete ? "\n_hs.exit(0 if _hm_ok else 1)" : ""
        return """
        import json as _hj, os as _ho, sys as _hs
        _hm = _ho.path.normpath(\(mountExpr))
        _hmp, _hf, _hmd, _hm_ok = _ho.environ.get("HIMALAYA_PROC_MOUNTS_PATH", "/proc/mounts"), False, None, False
        try:
            with open(_hmp, "r", encoding="utf-8", errors="replace") as _fh:
                for _ln in _fh:
                    _ps = _ln.split()
                    if len(_ps) >= 3 and _ho.path.normpath(_ps[1]) == _hm and _ps[2] == "fuse.drive": _hf = True; break
            if _hf:
                for _c in ("MyDrive", "My Drive"):
                    _full = _ho.path.join(_hm, _c)
                    if _ho.path.isdir(_full): _hmd = _full; break
            _hm_ok = bool(_hf and _hmd is not None)
            _hs.stdout.write("HIMALAYA_DRIVE_CHECK:" + _hj.dumps({"mounted": _hm_ok, "mount_point": _hm, "fuse_present": _hf, "my_drive_present": _hmd is not None, "my_drive_path": _hmd}, separators=(",", ":")) + "\\n"); _hs.stdout.flush()
        except Exception as _he:
            _hm_ok = False
            _hs.stdout.write("HIMALAYA_DRIVE_CHECK:" + _hj.dumps({"mounted": False, "mount_point": _hm, "fuse_present": False, "my_drive_present": False, "error_type": type(_he).__name__}, separators=(",", ":")) + "\\n"); _hs.stdout.flush()\(exitBlock)
        """
    }

    public static func verifyFuseDriveMountScript(mountPoint: String = "/content/drive") -> String {
        let escaped = mountPoint.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        return driveFuseCheckLines(mountExpr: "\"\(escaped)\"", exitOnComplete: true)
    }

    public static let verifyFuseDriveMount: String = verifyFuseDriveMountScript(mountPoint: "/content/drive")

    public static let driveMountBridge: String = commonPrelude + "\n" + slotKeyringShimSnippet + "\n" + sealPruneSessionSnippet + "\n" + #"""
import argparse, builtins, inspect

class _DriveMountCancelled(BaseException): pass
def _emit_event(payload): _emit(payload, prefix="HIMALAYA_DRIVE_EVENT:")

class _CommandStdin:
    def __init__(self, inner): self._inner = inner
    def readline(self, *a, **kw):
        line = self._inner.readline(*a, **kw)
        if not line: raise _DriveMountCancelled("stdin_eof")
        cmd = line.strip().lower()
        if cmd == "continue": return "\n"
        raise _DriveMountCancelled("user_cancelled" if cmd == "cancel" else "unexpected_stdin_command")
    def __getattr__(self, name): return getattr(self._inner, name)

def _validate_automation_symbols(auto_mod):
    for sym in ("show_drive_auth_url", "ColabRuntime", "run_automation"):
        if not callable(getattr(auto_mod, sym, None)):
            _emit_event({"event": "error", "error_code": "missing_automation_symbol", "error_type": "AttributeError"}); os._exit(3)
    try: params = inspect.signature(auto_mod.ColabRuntime.__init__).parameters
    except Exception: _emit_event({"event": "error", "error_code": "invalid_runtime_signature", "error_type": "TypeError"}); os._exit(3)
    if not any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values()) and ("session_name" not in params or "kernel_id" not in params):
        _emit_event({"event": "error", "error_code": "incompatible_runtime_signature", "error_type": "TypeError"}); os._exit(3)

def _parse_drive_check_from_outputs(outputs):
    if not isinstance(outputs, list): return None
    for item in outputs:
        if not isinstance(item, dict): continue
        chunks = []
        for raw in (item.get("text"), (item.get("data") or {}).get("text/plain") if isinstance(item.get("data"), dict) else None):
            if isinstance(raw, str): chunks.append(raw)
            elif isinstance(raw, list): chunks.extend(str(p) for p in raw)
        for line in "".join(chunks).splitlines():
            t = line.strip()
            if t.startswith("HIMALAYA_DRIVE_CHECK:"):
                try:
                    parsed = json.loads(t[21:])
                    if isinstance(parsed, dict) and "mounted" in parsed: return parsed
                except Exception: pass
    return None

def main():
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--config", required=True); p.add_argument("-s", "--session", required=True)
    p.add_argument("--mount-path", default="/content/drive"); p.add_argument("--timeout", type=float, default=120.0); p.add_argument("--account-id", default=None)
    try: args = p.parse_args(sys.argv[1:])
    except SystemExit: _emit_event({"event": "error", "error_type": "ArgumentError", "http_status": None}); sys.exit(2)

    orig_open, orig_stdin = builtins.open, sys.stdin
    def _no_tty(f, *a, **kw):
        if isinstance(f, str) and f == "/dev/tty": raise OSError("tty disabled by himalaya")
        return orig_open(f, *a, **kw)
    builtins.open, sys.stdin = _no_tty, _CommandStdin(orig_stdin)

    orig_rt = auto = common_ref = remote_err = inline_check = hook_exc = None
    cancelled_emitted = prop_failed = False
    cap_ids = {"kernel_id": None, "session_id": None}
    try:
        if args.account_id: _install_slot_keyring_shim(args.account_id)
        import colab_cli.common as common, colab_cli.commands.automation as auto_mod
        _seal_prune_session()
        common_ref, auto = common, auto_mod
        _validate_automation_symbols(auto)
        common.state.config_path = args.config
        auto.INTERACTIVE_AUTOMATION_TIMEOUT_SEC = max(5.0, float(args.timeout))
        orig_rt = auto.ColabRuntime
        o_params = inspect.signature(orig_rt.__init__).parameters
        o_varkw = any(pr.kind == inspect.Parameter.VAR_KEYWORD for pr in o_params.values())
        def _cap(rt):
            for k in ("kernel_id", "session_id"):
                v = getattr(rt, k, None)
                if v: cap_ids[k] = v

        class _GuardedColabRuntime(orig_rt):
            def __init__(self, *ra, **rkw):
                try: stored = common.state.store.get(rkw.get("session_name") or args.session)
                except Exception: stored = None
                if rkw.get("kernel_id") is None and stored is not None and getattr(stored, "kernel_id", None): rkw["kernel_id"] = stored.kernel_id
                if (o_varkw or "session_id" in o_params) and rkw.get("session_id") is None and stored is not None and getattr(stored, "session_id", None): rkw["session_id"] = stored.session_id
                for cb, ik in (("on_kernel_started", "kernel_id"), ("on_session_started", "session_id")):
                    if o_varkw or cb in o_params:
                        prev = rkw.get(cb)
                        def _wcb(v, _k=ik, _p=prev):
                            if v: cap_ids[_k] = v
                            if callable(_p): _p(v)
                        rkw[cb] = _wcb
                self._himalaya_wrapped_hook = None
                super().__init__(*ra, **rkw); _cap(self)

            @property
            def colab_request_hook(self): return self._himalaya_wrapped_hook
            @colab_request_hook.setter
            def colab_request_hook(self, raw_hook):
                if raw_hook is None: self._himalaya_wrapped_hook = None; return
                def _mon(dmsg, wsc):
                    nonlocal cancelled_emitted, prop_failed, hook_exc
                    content = dmsg.get("content", {}) if isinstance(dmsg, dict) else {}
                    is_dr = (content.get("request", {}) if isinstance(content, dict) else {}).get("authType") == "dfs_ephemeral"
                    mid = (dmsg.get("metadata", {}) if isinstance(dmsg, dict) else {}).get("colab_msg_id") if isinstance(dmsg, dict) else None
                    sent, sch = False, getattr(wsc, "stdin_channel", None)
                    osend = getattr(sch, "send", None) if sch is not None else None
                    def _send_err():
                        nonlocal sent
                        if not is_dr or sent or mid is None or osend is None: return
                        sobj = getattr(wsc, "session", None)
                        if sobj is None: return
                        rep = sobj.msg("input_reply", {"value": {"type": "colab_reply", "colab_msg_id": mid, "error": "Google Drive access was not given"}})
                        if isinstance(dmsg, dict) and "header" in dmsg: rep["parent_header"] = dmsg["header"]
                        osend(rep); sent = True
                    if sch is not None and callable(osend):
                        def _tsend(m, *sa, **skw): nonlocal sent; sent = True; return osend(m, *sa, **skw)
                        sch.send = _tsend
                    try:
                        h = raw_hook(dmsg, wsc)
                        if is_dr and h and not sent: prop_failed = True; _send_err()
                        return h
                    except _DriveMountCancelled:
                        _send_err()
                        if not cancelled_emitted: cancelled_emitted = True; _emit_event({"event": "cancelled"})
                        return True
                    except BaseException as exc:
                        if hook_exc is None: hook_exc = exc
                        _send_err(); raise
                    finally:
                        if sch is not None and callable(osend): sch.send = osend
                self._himalaya_wrapped_hook = _mon

            def execute_code(self, *ea, **ekw):
                nonlocal remote_err, inline_check
                try: outs = super().execute_code(*ea, **ekw)
                finally: _cap(self)
                if not cancelled_emitted and isinstance(outs, list):
                    pc = _parse_drive_check_from_outputs(outs)
                    if pc is not None: inline_check = pc
                    for it in outs:
                        if isinstance(it, dict) and it.get("output_type") == "error":
                            en = it.get("ename"); remote_err = str(en) if isinstance(en, str) and en else "RemoteMountError"; break
                return outs
            def stop(self, *sa, **skw): _cap(self); return super().stop(*sa, **skw)

        auto.ColabRuntime = _GuardedColabRuntime
        auto.open_url_in_browser = lambda _u: False
        auto.show_drive_auth_url = lambda u: (_emit_event({"event": "auth_url", "url": str(u)}), False)[1]
"""# + "\n        inline_verify_src = r'''\n" + driveFuseCheckLines(mountExpr: "{MOUNT_EXPR}", exitOnComplete: false) + "\n'''\n" + #"""
        code = f"from google.colab import drive\ndrive.mount({args.mount_path!r})\n" + inline_verify_src.replace("{MOUNT_EXPR}", repr(args.mount_path))
        auto.run_automation(args.session, "drivemount", code, allow_stdin=True, path=args.mount_path, timeout=auto.INTERACTIVE_AUTOMATION_TIMEOUT_SEC)
        if cancelled_emitted: sys.exit(4)
        if hook_exc is not None:
            ep = {"event": "error", "error_type": type(hook_exc).__name__, "http_status": _extract_http_status(hook_exc)}
            if str(hook_exc) in ("slot_not_found", "keyring_unavailable"): ep["error_code"] = str(hook_exc)
            _emit_event(ep); sys.exit(1)
        if prop_failed: _emit_event({"event": "error", "error_code": "drive_propagation_failed", "error_type": "RuntimeError", "http_status": None}); sys.exit(1)
        if remote_err: _emit_event({"event": "error", "error_code": "remote_mount_error", "error_type": remote_err, "http_status": None}); sys.exit(1)
        pl = {"event": "completed", "mount_path": args.mount_path}
        if inline_check is not None: pl["drive_check"] = inline_check
        _emit_event(pl)
    except _DriveMountCancelled:
        if not cancelled_emitted: _emit_event({"event": "cancelled"})
        sys.exit(4)
    except SystemExit as exc:
        c = exc.code if isinstance(exc.code, int) else 1
        if c != 0 and not cancelled_emitted and not prop_failed and not remote_err: _emit_event({"event": "error", "error_type": "SystemExit", "http_status": None})
        sys.exit(c)
    except Exception as exc:
        ep = {"event": "error", "error_type": type(exc).__name__, "http_status": _extract_http_status(exc)}
        if str(exc) in ("slot_not_found", "keyring_unavailable"): ep["error_code"] = str(exc)
        _emit_event(ep); sys.exit(1)
    finally:
        if common_ref is not None and (cap_ids["kernel_id"] or cap_ids["session_id"]):
            try:
                pers = common_ref.state.store.get(args.session)
                if pers is not None:
                    upd = False
                    for k in ("kernel_id", "session_id"):
                        if cap_ids[k] and not getattr(pers, k, None): setattr(pers, k, cap_ids[k]); upd = True
                    if upd: common_ref.state.store.add(pers)
            except Exception: pass
        if auto is not None and orig_rt is not None: auto.ColabRuntime = orig_rt
        builtins.open, sys.stdin = orig_open, orig_stdin

if __name__ == "__main__": main()
"""#

    // MARK: - 4. Unassign Endpoint Bridge (One-Shot Fallback)

    public static let unassignEndpointBridge: String = commonPrelude + "\n" + slotClientBuilderSnippet + "\n" + #"""
import argparse

def main():
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--config", required=True); p.add_argument("--endpoint", required=True); p.add_argument("--account-id", default=None)
    p.add_argument("--timeout", type=float, default=10.0); p.add_argument("--skip-verify", action="store_true")
    p.add_argument("--skip-unassign", action="store_true"); p.add_argument("--skip-state-remove", action="store_true"); p.add_argument("--verify-timeout", type=float, default=0.0); p.add_argument("--verify-poll-interval", type=float, default=0.25)
    try: args = p.parse_args(sys.argv[1:])
    except SystemExit: _emit({"ok": False, "error_code": "invalid_arguments", "error_type": "ArgumentError", "http_status": None}, 2)
    if not _is_valid_endpoint(args.endpoint): _emit({"ok": False, "error_code": "invalid_endpoint", "error_type": "ValueError", "http_status": None}, 2)
    try:
        import colab_cli.common as common
        common.state.config_path = args.config
        client, _ = _build_slot_client_and_creds(args.account_id, args.timeout, args.config)
        ag, pr, va, att = _unassign_and_verify_endpoint(client, None if args.skip_state_remove else common.state.store, args.endpoint, args.skip_unassign, not args.skip_verify, args.verify_timeout, args.verify_poll_interval)
        _emit({"ok": True, "endpoint": args.endpoint, "already_gone": ag, "pruned_local": pr, "verified_absent": va, "attempts": att, "http_status": 404 if ag else None}, 0)
    except TimeoutError: _emit({"ok": False, "endpoint": args.endpoint, "verified_absent": False, "error_code": "keyring_timeout", "error_type": "TimeoutError", "http_status": None}, 1)
    except Exception as exc:
        pl = {"ok": False, "endpoint": args.endpoint, "verified_absent": False, "error_type": type(exc).__name__, "http_status": _extract_http_status(exc)}
        if str(exc) in ("slot_not_found", "invalid_slot_payload"): pl["error_code"] = str(exc)
        _emit(pl, 1)

if __name__ == "__main__": main()
"""#

    // MARK: - 5. Remote PID Stop, Secret Prelude, Heartbeat & Artifact Sync

    public static func remoteStopByPidFileScript(pidFilePath: String, graceSeconds: Double = 3.0) -> String {
        let g = String(format: "%.2f", min(max(graceSeconds, 0.2), 15.0))
        let esc = pidFilePath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        return """
        import json, os, signal, sys, time
        pid_path = "\(esc)"
        def _out(d, rc=0): sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps(d) + "\\n"); sys.stdout.flush(); sys.exit(rc)
        def _is_zombie(p):
            try:
                wp, _ = os.waitpid(p, os.WNOHANG)
                if wp == p: return True
            except (ChildProcessError, OSError): pass
            try:
                raw = open(f"/proc/{p}/stat", "r", encoding="utf-8", errors="ignore").read()
                rp = raw.rfind(")")
                return rp >= 0 and raw[rp + 2:].lstrip().startswith("Z")
            except OSError: return False
        if not os.path.isfile(pid_path): _out({"stopped": True, "reason": "pid_file_absent"}, 0)
        try: pid = int(open(pid_path, "r", encoding="utf-8").read().strip())
        except Exception as exc: _out({"stopped": False, "error_type": type(exc).__name__}, 1)
        if pid <= 1 or pid == os.getpid(): _out({"stopped": False, "error_type": "ValueError"}, 1)
        if not _is_zombie(pid):
            try: os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                try: os.remove(pid_path)
                except OSError: pass
                _out({"stopped": True, "reason": "already_exited"}, 0)
            except PermissionError: _out({"stopped": False, "error_type": "PermissionError"}, 1)
            dl = time.monotonic() + \(g)
            while time.monotonic() < dl:
                if _is_zombie(pid): break
                try: os.kill(pid, 0)
                except (ProcessLookupError, PermissionError): break
                time.sleep(0.1)
            else:
                if not _is_zombie(pid):
                    try: os.kill(pid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError): pass
        try: os.remove(pid_path)
        except OSError: pass
        _out({"stopped": True, "pid": pid}, 0)
        """
    }

    public static func remotePopSensitiveEnvPrelude(keys: [String] = ["HF_TOKEN", "CF_TUNNEL_TOKEN"], injectedEnv: [String: String] = [:]) -> String {
        func clean(_ k: String) -> String { k.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "") }
        var inj: [String: String] = [:]
        for (k, v) in injectedEnv { let sk = clean(k); if !sk.isEmpty && !v.isEmpty { inj[sk] = v } }
        var ordered: [String] = [], seen = Set<String>()
        for k in keys + inj.keys.sorted() { let sk = clean(k); if !sk.isEmpty && seen.insert(sk).inserted { ordered.append(sk) } }
        var lines = ["import base64", "import os", "_himalaya_env = {}"] + ordered.map { "_himalaya_env[\"\($0)\"] = os.environ.pop(\"\($0)\", None)" }
        let pairs = ordered.compactMap { sk in inj[sk].flatMap { $0.isEmpty ? nil : "\"\(sk)\": \"\(Data($0.utf8).base64EncodedString())\"" } }
        if !pairs.isEmpty {
            lines.append("_himalaya_b64 = {\(pairs.joined(separator: ", "))}")
            lines.append("_himalaya_env.update({_k: base64.b64decode(_v).decode(\"utf-8\") for _k, _v in _himalaya_b64.items() if _v})")
            lines.append("del _himalaya_b64")
        }
        return lines.joined(separator: "\n")
    }

    public static let kernelHeartbeatPayload: String = "print('HIMALAYA_KERNEL_HEARTBEAT_OK')\n"

    public static let remoteArtifactSyncScript: String = #"""
import base64, hashlib, json, os, stat, sys, time
CHUNK_SIZE = 49152
DEFAULT_EXCL = (".tmp", ".part", ".crdownload", ".swp", ".swo", ".lock", ".ds_store")
def _emit(pfx, pl): sys.stdout.write(pfx + (pl if isinstance(pl, str) else json.dumps(pl, separators=(",", ":"), ensure_ascii=True)) + "\n"); sys.stdout.flush()
def _safe_rel(r): return bool(r) and not r.startswith(("/", "\\")) and all(p and p not in (".", "..") and not any(ord(c) < 32 or ord(c) == 127 for c in p) for p in r.split("/"))

def main():
    try: cfg = json.loads(sys.stdin.read() or "{}")
    except Exception as exc: _emit("HIMALAYA_SYNC_SUMMARY:", {"ok": False, "error": f"invalid_manifest:{type(exc).__name__}"}); return 2
    root = str(cfg.get("root") or "").strip()
    if not root or not os.path.isabs(root): _emit("HIMALAYA_SYNC_SUMMARY:", {"ok": False, "error": "invalid_root"}); return 2
    if not os.path.isdir(root) or os.path.islink(root):
        _emit("HIMALAYA_SYNC_SUMMARY:", {"ok": True, "missing_root": True, "scanned": 0, "sent": 0, "skipped": 0, "skipped_active": 0, "skipped_oversize": 0, "bytes": 0}); return 0
    known = cfg.get("known") if isinstance(cfg.get("known"), dict) else {}
    excl_dirs = {str(x) for x in (cfg.get("exclude_dirs") or []) if isinstance(x, str)}
    rs = cfg.get("exclude_suffixes")
    excl_suf = tuple(str(x).lower() for x in rs if isinstance(x, str) and x) if (isinstance(rs, list) and rs) else DEFAULT_EXCL
    max_b = int(cfg.get("max_file_bytes") or 2147483648)
    min_age = float(cfg.get("min_age_seconds") if cfg.get("min_age_seconds") is not None else 2.0)
    scanned = sent = skipped = skipped_active = skipped_oversize = total_b = 0; now = time.time()
    for dp, dns, fns in os.walk(root, followlinks=False):
        dns[:] = [d for d in sorted(dns) if d not in excl_dirs and not d.startswith(".himalaya-sync-") and not os.path.islink(os.path.join(dp, d))]
        for fn in sorted(fns):
            if fn.startswith(".himalaya-sync-") or fn.lower().endswith(excl_suf): continue
            fp = os.path.join(dp, fn)
            try: st = os.lstat(fp)
            except OSError: continue
            if not stat.S_ISREG(st.st_mode): continue
            rel = os.path.relpath(fp, root).replace(os.sep, "/")
            if not _safe_rel(rel): continue
            scanned += 1; sz, mt = int(st.st_size), int(st.st_mtime)
            if min_age > 0.0 and (now - st.st_mtime) < min_age: skipped_active += 1; continue
            if sz > max_b: skipped_oversize += 1; continue
            prev = known.get(rel)
            if isinstance(prev, list) and len(prev) == 2 and prev[0] == sz and prev[1] == mt: skipped += 1; continue
            began = False
            try:
                with open(fp, "rb") as fh:
                    _emit("HIMALAYA_SYNC_BEGIN:", {"path": rel, "size": sz, "mtime": mt}); began = True
                    h, sl = hashlib.sha256(), 0
                    while True:
                        ch = fh.read(CHUNK_SIZE)
                        if not ch: break
                        h.update(ch); sl += len(ch); _emit("HIMALAYA_SYNC_CHUNK:", base64.b64encode(ch).decode("ascii"))
                    _emit("HIMALAYA_SYNC_END:", {"path": rel, "bytes": sl, "sha256": h.hexdigest()}); sent += 1; total_b += sl
            except OSError as exc:
                if began: _emit("HIMALAYA_SYNC_ABORT:", {"path": rel, "error": type(exc).__name__})
    _emit("HIMALAYA_SYNC_SUMMARY:", {"ok": True, "missing_root": False, "scanned": scanned, "sent": sent, "skipped": skipped, "skipped_active": skipped_active, "skipped_oversize": skipped_oversize, "bytes": total_b})
    return 0

if __name__ == "__main__": sys.exit(main())
"""#

    // MARK: - 6. Persistent Warm Control-Plane Worker (`assign`, `reconcile`, `usage`, `sessions`, `unassign_and_verify`)

    public static let colabAssignWorker: String = commonPrelude + "\n" + slotKeyringShimSnippet + "\n" + slotClientBuilderSnippet + "\n" + #"""
import argparse, email.utils, math, uuid

_MARKERS = (
    ("QUOTA_EXCEEDED", ("quota_exceeded", "quota exceeded")), ("DENYLISTED", ("denylisted", "denylist")),
    ("TooManyAssignments", ("toomanyassignments", "too many assignments", "too_many_assignments")),
    ("PreconditionFailed", ("preconditionfailed", "failed_precondition", "precondition failed")),
    ("INVALID_ARGUMENT", ("invalid_argument", "backend rejected accelerator")),
    ("UNAUTHENTICATED", ("unauthenticated", "invalid_grant", "unauthorized")),
    ("RATE_LIMIT_EXCEEDED", ("rate_limit_exceeded", "resource_exhausted", "too many requests")),
)

def _retry_after(exc):
    hdrs = getattr(getattr(exc, "response", None), "headers", None)
    raw = (hdrs.get("Retry-After") or hdrs.get("retry-after")) if (hdrs and hasattr(hdrs, "get")) else None
    txt = str(raw).strip() if raw else ""
    if not txt: return None
    try:
        s = float(txt)
        if math.isfinite(s) and s >= 0: return int(math.ceil(s))
    except ValueError: pass
    try:
        dt = email.utils.parsedate_to_datetime(txt)
        if dt is not None: return max(0, int(math.ceil(dt.timestamp() - time.time())))
    except Exception: pass
    return None

def _body_codes(exc):
    ch = [r for r in (getattr(exc, "response_body", None), getattr(getattr(exc, "response", None), "text", None)) if isinstance(r, str) and r]
    if not ch and type(exc).__name__ == "TooManyAssignmentsError": return ["TooManyAssignments"]
    lo = "\n".join(ch).lower()
    return [c for c, ns in _MARKERS if any(n in lo for n in ns)] if lo else []

_NET_ERR_CLASSES = {
    "ProxyError", "ConnectionError", "ConnectTimeout", "ReadTimeout", "TimeoutError", "SSLError",
    "NewConnectionError", "NameResolutionError", "MaxRetryError", "TransportError", "RequestException",
    "URLError", "ConnectionRefusedError", "ConnectionResetError", "BrokenPipeError", "gaierror",
}
_NET_ERR_NEEDLES = (
    "proxyerror", "unable to connect to proxy", "cannot connect to proxy", "connectionerror",
    "connection refused", "connection reset", "connecttimeout", "connect timed out", "readtimeout",
    "read timed out", "timed out", "timeouterror", "sslerror", "certificate verify failed",
    "nameresolutionerror", "failed to resolve", "nodename nor servname", "temporary failure in name resolution",
    "network is unreachable", "remotedisconnected", "maxretryerror", "newconnectionerror", "urlerror",
    "socks", "transporterror", "eof occurred in violation of protocol",
)
_OAUTH_REVOKED_NEEDLES = ("invalid_grant", "invalid_client", "unauthorized_client", "token has been expired or revoked", "invalid_rapt")

def _iter_exc_chain(exc):
    seen, stack = set(), [exc]
    while stack and len(seen) < 16:
        cur = stack.pop()
        if cur is None or id(cur) in seen: continue
        seen.add(id(cur)); yield cur
        if getattr(cur, "__cause__", None) is not None: stack.append(cur.__cause__)
        if getattr(cur, "__context__", None) is not None: stack.append(cur.__context__)
        for arg in getattr(cur, "args", ()) or ():
            if isinstance(arg, BaseException): stack.append(arg)

def _is_proxy_err(exc):
    ns = {c.__name__ for c in type(exc).__mro__}
    return "ReadTimeout" not in ns and bool(ns & {"ProxyError", "ConnectionError", "ConnectTimeout", "SSLError", "NewConnectionError", "NameResolutionError", "MaxRetryError", "TransportError", "RequestException", "URLError"})

def _is_network_refresh_error(exc):
    texts = []
    found_net_cls = False
    for cur in _iter_exc_chain(exc):
        ns = {c.__name__ for c in type(cur).__mro__}
        if cur is not exc and bool(ns & _NET_ERR_CLASSES): found_net_cls = True
        try: texts.append(str(cur).lower())
        except Exception: pass
    joined = " ".join(texts)
    if any(k in joined for k in _OAUTH_REVOKED_NEEDLES): return False
    return found_net_cls or any(k in joined for k in _NET_ERR_NEEDLES)

def _sync_creds(aid, creds, box, t):
    if not aid or creds is None: return
    cur = getattr(creds, "token", None)
    if not cur or cur == box[0]: return
    box[0] = cur; tj = getattr(creds, "to_json", None)
    if callable(tj):
        try: import keyring; _run_with_timeout(t, keyring.set_password, SLOT_SERVICE, aid, tj())
        except Exception: pass

def _enum_str(v, prefer_name=False):
    if v is None: return None
    return str(v.name) if (prefer_name and hasattr(v, "name")) else (str(v.value) if hasattr(v, "value") else str(v))

def _persist_session(store, SS, Shape, sn, ep, tok, url, exp, v, acc, sh):
    store.add(SS(name=sn, token=tok or "", url=url or "", endpoint=ep, token_expires_at=exp, variant=v or "GPU", accelerator=acc or "NONE", machine_shape=sh or Shape.STANDARD.name))

def _err_pl(rid, cmd, exc):
    sc, bc, et, ec = _extract_http_status(exc), _body_codes(exc), type(exc).__name__, None
    net_refresh = (et == "RefreshError") and (sc is None) and _is_network_refresh_error(exc)
    if et == "TooManyAssignmentsError":
        sc = 412
        if "TooManyAssignments" not in bc: bc.append("TooManyAssignments")
    elif net_refresh:
        ec = "proxy_offline"
    elif et == "RefreshError" or sc == 401 or "UNAUTHENTICATED" in bc: ec, sc = "oauth_authorization_required", sc or 401
    elif et == "LookupError" or str(exc) == "slot_not_found": ec = "slot_not_found"
    elif isinstance(exc, TimeoutError) and str(exc) == "": ec = "keyring_timeout"
    elif str(exc) in ("invalid_endpoint", "missing_endpoint"): ec = str(exc)
    is_rt = (("ReadTimeout" in {c.__name__ for c in type(exc).__mro__}) or isinstance(exc, TimeoutError)) and ec != "keyring_timeout"
    pl = {"id": rid, "ok": False, "cmd": cmd, "error_type": et, "status_code": sc, "retry_after_seconds": _retry_after(exc), "body_codes": bc, "is_read_timeout": is_rt, "is_proxy_error": net_refresh or ((not is_rt) and (sc is None) and _is_proxy_err(exc))}
    if ec is not None: pl["error_code"] = ec
    return pl

def _ser_assign(a, Shape):
    ep = getattr(a, "endpoint", None)
    if not ep: return None
    rpi = getattr(a, "runtime_proxy_info", None)
    return {"endpoint": ep, "accelerator": (_enum_str(getattr(a, "accelerator", None)) or "NONE").upper(), "variant": (_enum_str(getattr(a, "variant", None), True) or "GPU").upper(), "machine_shape": (_enum_str(getattr(a, "machine_shape", None), True) or Shape.STANDARD.name), "runtime_proxy_url": getattr(rpi, "url", "") if rpi is not None else ""}

def main():
    p = argparse.ArgumentParser(add_help=False)
    p.add_argument("--config", required=True); p.add_argument("--account-id", default=None); p.add_argument("--timeout", type=float, default=10.0)
    try: args = p.parse_args(sys.argv[1:])
    except SystemExit: _emit({"event": "ready", "ok": False, "error_code": "invalid_arguments", "error_type": "ArgumentError"}); return 2
    os.environ["COLAB_CLI_ASSIGN_RETRIES"] = "0"
    if not os.environ.get("COLAB_CLI_REQUEST_TIMEOUT"): os.environ["COLAB_CLI_REQUEST_TIMEOUT"] = "50"
    try:
        from colab_cli.client import Accelerator, PostAssignmentResponse, Shape, Variant, resolve_assign_shape
        from colab_cli.state import SessionState, StateStore
    except Exception as exc: _emit({"event": "ready", "ok": False, "error_code": "worker_import_error", "error_type": type(exc).__name__}); return 0
    try:
        if args.account_id: _install_slot_keyring_shim(args.account_id, timeout_sec=args.timeout)
        store = StateStore(args.config)
        client, creds = _build_slot_client_and_creds(args.account_id, args.timeout, args.config)
    except TimeoutError: _emit({"event": "ready", "ok": False, "error_code": "keyring_timeout", "error_type": "TimeoutError"}); return 1
    except Exception as exc:
        et, hs = type(exc).__name__, _extract_http_status(exc)
        net_refresh = (et == "RefreshError") and (hs is None) and _is_network_refresh_error(exc)
        if net_refresh:
            ec, is_pe = "proxy_offline", True
        elif isinstance(exc, LookupError) or "slot_not_found" in str(exc):
            ec, is_pe = "slot_not_found", False
        elif et == "RefreshError" or hs == 401:
            ec, is_pe = "oauth_authorization_required", False
        elif "keyring_unavailable" in str(exc):
            ec, is_pe = "keyring_unavailable", False
        else:
            ec, is_pe = None, (hs is None and _is_proxy_err(exc))
        pl = {"event": "ready", "ok": False, "error_type": et, "status_code": hs, "is_proxy_error": is_pe}
        if ec: pl["error_code"] = ec
        _emit(pl); return 1

    tok_box = [getattr(creds, "token", None) if creds is not None else None]
    _emit({"event": "ready", "ok": True, "supports_nbh_reconcile": callable(getattr(client, "_get_assignment", None))})

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line: continue
        rid = cmd = None
        try:
            req = json.loads(line)
            if not isinstance(req, dict): raise ValueError("invalid_request")
            rid, cmd = req.get("id"), req.get("cmd")
            if cmd == "ping": _emit({"id": rid, "ok": True, "cmd": "ping"}); continue
            if cmd == "quit": _emit({"id": rid, "ok": True, "cmd": "quit"}); break

            if cmd == "usage":
                fn = getattr(client, "get_consumption_user_info", None)
                if not callable(fn): raise AttributeError("get_consumption_user_info_unavailable")
                ccu = fn(); _sync_creds(args.account_id, creds, tok_box, args.timeout)
                bal = getattr(ccu, "paid_compute_units_balance", None)
                if bal is None: bal = getattr(ccu, "balance", None)
                rate = getattr(ccu, "consumption_rate_hourly", None)
                if rate is None: rate = getattr(ccu, "burn_rate", None)
                cnt = getattr(ccu, "assignments_count", None)
                _emit({"id": rid, "ok": True, "cmd": "usage", "balance_cu": float(bal) if isinstance(bal, (int, float)) and math.isfinite(bal) else None, "burn_rate_cu_per_hour": float(rate) if isinstance(rate, (int, float)) and math.isfinite(rate) else None, "assignments_count": int(cnt) if isinstance(cnt, int) else None, "subscription_tier": _enum_str(getattr(ccu, "subscription_tier", None), True)})
                continue

            if cmd == "sessions":
                assigns = client.list_assignments() or []; _sync_creds(args.account_id, creds, tok_box, args.timeout)
                lbe = {}
                for sn, so in (store.list() or {}).items():
                    sep = getattr(so, "endpoint", None)
                    if sep and sep not in lbe: lbe[sep] = sn
                out = []
                for a in assigns:
                    it = _ser_assign(a, Shape)
                    if it is not None: it["name"] = lbe.get(it["endpoint"]); out.append(it)
                _emit({"id": rid, "ok": True, "cmd": "sessions", "sessions": out}); continue

            if cmd == "assign":
                os.environ["COLAB_CLI_ASSIGN_RETRIES"] = "0"
                rt = req.get("request_timeout_sec")
                if isinstance(rt, (int, float)) and rt > 0: os.environ["COLAB_CLI_REQUEST_TIMEOUT"] = str(float(rt))
                sn = str(req.get("session_name") or "").strip()
                if not sn: raise ValueError("missing_session_name")
                acc, var = Accelerator(str(req.get("accelerator") or "T4").upper()), Variant(str(req.get("variant") or "GPU").upper())
                sh = resolve_assign_shape(acc, high_mem=bool(req.get("high_mem", False)))
                nbh = uuid.UUID(str(req["notebook_hash"])) if req.get("notebook_hash") else uuid.uuid4()
                res = client.assign(nbh, variant=var, accelerator=acc, shape=sh); _sync_creds(args.account_id, creds, tok_box, args.timeout)
                rpi = getattr(res, "runtime_proxy_info", None)
                if isinstance(res, PostAssignmentResponse) or rpi is not None:
                    tok, url = (getattr(rpi, "token", "") if rpi else ""), (getattr(rpi, "url", "") if rpi else "")
                    exp = rpi.expires_at() if (rpi and callable(getattr(rpi, "expires_at", None))) else None
                    rv, ra = _enum_str(getattr(res, "variant", None), True) or var.value, _enum_str(getattr(res, "accelerator", None)) or acc.value
                else: tok, url, exp, rv, ra = (getattr(res, "runtime_proxy_token", "") or ""), "", None, var.value, acc.value
                msh, persist = (Shape.HIGH_RAM.name if sh == Shape.HIGH_RAM else Shape.STANDARD.name), bool(req.get("persist", True))
                if persist: _persist_session(store, SessionState, Shape, sn, res.endpoint, tok, url, exp, rv, ra, msh)
                _emit({"id": rid, "ok": True, "cmd": "assign", "endpoint": res.endpoint, "session_name": sn, "accelerator": ra, "variant": rv, "machine_shape": msh, "runtime_proxy_url": url, "runtime_proxy_token": tok, "token_expires_at_iso": exp.isoformat() if exp is not None else None, "state_persisted": persist})
                continue

            if cmd == "persist_session":
                sn, ep = str(req.get("session_name") or "").strip(), str(req.get("endpoint") or "").strip()
                if not sn or not ep: raise ValueError("missing_session_or_endpoint")
                raw_e, pe = req.get("token_expires_at_iso"), None
                if isinstance(raw_e, str) and raw_e.strip():
                    from datetime import datetime; pe = datetime.fromisoformat(raw_e.strip())
                _persist_session(store, SessionState, Shape, sn, ep, str(req.get("runtime_proxy_token") or ""), str(req.get("runtime_proxy_url") or ""), pe, str(req.get("variant") or "GPU"), str(req.get("accelerator") or "NONE"), str(req.get("machine_shape") or Shape.STANDARD.name))
                _emit({"id": rid, "ok": True, "cmd": "persist_session", "session_name": sn, "endpoint": ep, "state_persisted": True}); continue

            if cmd == "reconcile":
                keps = {str(x) for x in (req.get("known_endpoints") or []) if x}
                csn = req.get("claim_session_name").strip() if isinstance(req.get("claim_session_name"), str) and req.get("claim_session_name").strip() else None
                eacc = req.get("expected_accelerator").strip().upper() if isinstance(req.get("expected_accelerator"), str) and req.get("expected_accelerator").strip() else None
                evar, ehm, rnbh = str(req.get("expected_variant") or "GPU").strip().upper(), bool(req.get("expected_high_mem", False)), req.get("notebook_hash")
                nbh_none = False; nbh_ep = nbh_rpi = None; gfn = getattr(client, "_get_assignment", None)
                if rnbh and callable(gfn):
                    pa, pv = (Accelerator(eacc) if eacc else Accelerator.NONE), Variant(evar)
                    pr = gfn(uuid.UUID(str(rnbh)), variant=pv, accelerator=pa, shape=resolve_assign_shape(pa, high_mem=ehm))
                    pep = getattr(pr, "endpoint", None)
                    if pep: nbh_ep, nbh_rpi = pep, getattr(pr, "runtime_proxy_info", None)
                    else: nbh_none = True
                assigns = client.list_assignments() or []; _sync_creds(args.account_id, creds, tok_box, args.timeout)
                ccu_cnt = None
                if req.get("include_ccu", True) and callable(getattr(client, "get_consumption_user_info", None)):
                    try:
                        c = getattr(client.get_consumption_user_info(), "assignments_count", None)
                        if isinstance(c, int): ccu_cnt = c
                    except Exception: pass
                strict_nbh = bool(req.get("strict_nbh_only", False))
                pending_prefix = str(req.get("pending_session_prefix") or "").strip()
                local_name_by_ep = {}
                try:
                    for sn_k, so_v in (store.list() or {}).items():
                        sep_v = getattr(so_v, "endpoint", None)
                        if sep_v and sep_v not in local_name_by_ep: local_name_by_ep[sep_v] = sn_k
                except Exception: pass
                pls, new_m, matched_list = [], [], False
                for a in assigns:
                    it = _ser_assign(a, Shape)
                    if it is None: continue
                    pls.append(it); ep = it["endpoint"]; rpi = getattr(a, "runtime_proxy_info", None)
                    if nbh_ep is not None:
                        if ep == nbh_ep: new_m.append((ep, it["accelerator"], it["variant"], it["machine_shape"], rpi or nbh_rpi)); matched_list = True
                    elif not nbh_none and not strict_nbh and ep not in keps:
                        if pending_prefix:
                            sname = local_name_by_ep.get(ep) or ""
                            if sname == pending_prefix or sname.startswith(pending_prefix):
                                new_m.append((ep, it["accelerator"], it["variant"], it["machine_shape"], rpi))
                        elif eacc is None or it["accelerator"] == eacc:
                            new_m.append((ep, it["accelerator"], it["variant"], it["machine_shape"], rpi))
                if nbh_ep is not None and not matched_list: new_m.append((nbh_ep, eacc or "NONE", evar, Shape.HIGH_RAM.name if ehm else Shape.STANDARD.name, nbh_rpi))
                claimed = None
                if csn and new_m:
                    mep, aacc, avar, ash, rpi = new_m[0]
                    tok, u = (getattr(rpi, "token", "") if rpi else ""), (getattr(rpi, "url", "") if rpi else "")
                    exp = rpi.expires_at() if (rpi and callable(getattr(rpi, "expires_at", None))) else None
                    _persist_session(store, SessionState, Shape, csn, mep, tok, u, exp, avar, aacc, ash)
                    claimed = {"session_name": csn, "endpoint": mep, "accelerator": aacc, "variant": avar, "machine_shape": ash, "runtime_proxy_url": u, "state_persisted": True}
                _emit({"id": rid, "ok": True, "cmd": "reconcile", "active_assignments": ccu_cnt if ccu_cnt is not None else len(pls), "assignments": pls, "new_matching_endpoints": [x[0] for x in new_m], "claimed_session": claimed})
                continue

            if cmd in ("unassign", "unassign_and_verify"):
                ep = str(req.get("endpoint") or "").strip()
                if not ep: raise ValueError("missing_endpoint")
                if not _is_valid_endpoint(ep): raise ValueError("invalid_endpoint")
                ag, pr, va, att = _unassign_and_verify_endpoint(
                    client, None if bool(req.get("skip_state_remove", False)) else store, ep, bool(req.get("skip_unassign", False)),
                    (cmd == "unassign_and_verify") and not bool(req.get("skip_verify", False)),
                    req.get("verify_timeout_sec") or 0.0, req.get("verify_poll_interval_sec") or 0.25,
                    post_unassign_hook=lambda: _sync_creds(args.account_id, creds, tok_box, args.timeout),
                )
                _emit({"id": rid, "ok": True, "cmd": cmd, "endpoint": ep, "already_gone": ag, "pruned_local": pr, "verified_absent": va, "attempts": att, "http_status": 404 if ag else None})
                continue

            _emit({"id": rid, "ok": False, "cmd": cmd, "error_code": "unknown_command", "error_type": "ValueError"})
        except Exception as exc: _emit(_err_pl(rid, cmd, exc))
    return 0

if __name__ == "__main__": sys.exit(main())
"""#
}
