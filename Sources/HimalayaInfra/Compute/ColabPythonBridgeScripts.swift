import Foundation
public import HimalayaCore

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
    except TimeoutError:
        if fail_exit_tag:
            _fail("Timed out reading slot keyring", TimeoutError, "keyring_timeout")
        raise TimeoutError("keyring_timeout")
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

def _make_bounded_auth_request(request_cls, timeout_sec):
    bound = max(1.0, float(timeout_sec))
    try:
        import requests as _req_mod
        sess = _req_mod.Session()
        orig_req = sess.request
        def _bounded_req(method, url, *a, **kw):
            if kw.get("timeout") is None:
                kw["timeout"] = bound
            return orig_req(method, url, *a, **kw)
        sess.request = _bounded_req
        return request_cls(session=sess)
    except Exception:
        return request_cls()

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
            auth_req = _make_bounded_auth_request(Request, timeout_sec)
            try:
                _run_with_timeout(max(1.0, float(timeout_sec)), creds.refresh, auth_req)
            except TimeoutError:
                raise TimeoutError("oauth_refresh_timeout")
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

    private static let flockStateStoreSnippet: String = #"""
import contextlib as _hctx, errno as _herrno, fcntl as _hfcntl, uuid as _huuid
from datetime import datetime as _hdt

_HIMALAYA_FLOCK_GUARD = threading.Lock()
_HIMALAYA_FLOCK_TABLE = {}

def _himalaya_parse_iso_epoch(raw):
    if not isinstance(raw, str): return None
    s = raw.strip()
    if not s: return None
    if s.endswith("Z"): s = s[:-1] + "+00:00"
    try: return _hdt.fromisoformat(s).timestamp()
    except Exception: return None

def _himalaya_merge_session_entry(prev, incoming):
    if not isinstance(prev, dict): return dict(incoming) if isinstance(incoming, dict) else incoming
    if not isinstance(incoming, dict): return dict(prev)
    prev_ep = str(prev.get("endpoint") or "").strip()
    inc_ep = str(incoming.get("endpoint") or "").strip()
    if prev_ep and inc_ep and prev_ep != inc_ep:
        return dict(incoming)
    out = dict(prev)
    for k, v in incoming.items():
        if k in ("kernel_id", "session_id", "url", "endpoint"):
            if isinstance(v, str) and v.strip(): out[k] = v
        elif k in ("token", "token_expires_at"):
            continue
        elif v is not None:
            out[k] = v
    prev_tok = str(prev.get("token") or "").strip()
    inc_tok = str(incoming.get("token") or "").strip()
    prev_exp_raw = prev.get("token_expires_at")
    inc_exp_raw = incoming.get("token_expires_at")
    prev_exp = _himalaya_parse_iso_epoch(prev_exp_raw)
    inc_exp = _himalaya_parse_iso_epoch(inc_exp_raw)
    keep_prev_tok = False
    if prev_tok and not inc_tok:
        keep_prev_tok = True
    elif prev_tok and inc_tok and prev_exp is not None and inc_exp is not None and prev_exp > inc_exp:
        keep_prev_tok = True
    if keep_prev_tok:
        out["token"] = prev.get("token", "")
        if prev_exp_raw is not None: out["token_expires_at"] = prev_exp_raw
    else:
        if "token" in incoming and incoming["token"] is not None: out["token"] = incoming["token"]
        if inc_exp_raw is not None: out["token_expires_at"] = inc_exp_raw
        elif prev_exp_raw is not None and inc_tok == prev_tok: out["token_expires_at"] = prev_exp_raw
    return out

def _himalaya_read_state_dict(state_path):
    if not state_path or os.path.islink(state_path) or not os.path.isfile(state_path): return {}
    try:
        with open(state_path, "r", encoding="utf-8") as fh:
            txt = fh.read().strip()
        if not txt: return {}
        parsed = json.loads(txt)
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}

def _himalaya_atomic_write_state_dict(state_path, data):
    if not state_path or os.path.islink(state_path): return
    parent = os.path.dirname(state_path) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    tmp = f"{state_path}.tmp.{os.getpid()}.{_huuid.uuid4().hex[:8]}"
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(tmp, flags, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, state_path)
    except BaseException:
        try: os.remove(tmp)
        except OSError: pass
        raise

@_hctx.contextmanager
def _himalaya_state_flock(state_path):
    if not state_path:
        yield
        return
    abs_p = os.path.abspath(str(state_path))
    parent = os.path.dirname(abs_p) or "."
    os.makedirs(parent, mode=0o700, exist_ok=True)
    canon_parent = os.path.realpath(parent)
    lock_path = os.path.join(canon_parent, os.path.basename(abs_p)) + ".himalaya.lock"
    with _HIMALAYA_FLOCK_GUARD:
        entry = _HIMALAYA_FLOCK_TABLE.get(lock_path)
        if entry is None:
            entry = {"rlock": threading.RLock(), "fd": None, "depth": 0}
            _HIMALAYA_FLOCK_TABLE[lock_path] = entry
    rlock = entry["rlock"]
    rlock.acquire()
    try:
        if entry["depth"] == 0:
            flags = os.O_RDWR | os.O_CREAT | getattr(os, "O_NOFOLLOW", 0)
            fd = os.open(lock_path, flags, 0o600)
            try:
                while True:
                    try:
                        _hfcntl.flock(fd, _hfcntl.LOCK_EX)
                        break
                    except OSError as exc:
                        if exc.errno == _herrno.EINTR: continue
                        raise
            except BaseException:
                os.close(fd)
                raise
            entry["fd"] = fd
        entry["depth"] += 1
        try:
            yield
        finally:
            entry["depth"] -= 1
            if entry["depth"] == 0 and entry["fd"] is not None:
                fd = entry["fd"]
                entry["fd"] = None
                try: _hfcntl.flock(fd, _hfcntl.LOCK_UN)
                finally: os.close(fd)
    finally:
        rlock.release()

def _himalaya_resolve_store_path(store_obj):
    for attr in ("path", "file_path", "_path", "config_path", "state_path"):
        val = getattr(store_obj, attr, None)
        if isinstance(val, (str, os.PathLike)):
            try:
                s = os.fspath(val)
                if isinstance(s, str) and s.strip(): return s
            except Exception:
                pass
    try:
        import colab_cli.common as _cmn
        cp = getattr(getattr(_cmn, "state", None), "config_path", None)
        if isinstance(cp, (str, os.PathLike)):
            s = os.fspath(cp)
            if isinstance(s, str) and s.strip(): return s
    except Exception:
        pass
    return None

def _himalaya_patch_store_class(cls):
    if cls is None or getattr(cls, "_himalaya_flock_patched", False): return
    orig_add = getattr(cls, "add", None)
    orig_remove = getattr(cls, "remove", None)
    orig_get = getattr(cls, "get", None)
    orig_list = getattr(cls, "list", None)

    if callable(orig_add):
        def _locked_add(self, session, *a, **kw):
            path = _himalaya_resolve_store_path(self)
            with _himalaya_state_flock(path):
                before = _himalaya_read_state_dict(path) if path else {}
                target_name = getattr(session, "name", None)
                if not isinstance(target_name, str) and isinstance(session, dict):
                    target_name = session.get("name")
                res = orig_add(self, session, *a, **kw)
                if path and os.path.isfile(path) and not os.path.islink(path):
                    after = _himalaya_read_state_dict(path)
                    merged = dict(before)
                    if isinstance(target_name, str) and target_name:
                        inc = after.get(target_name)
                        if isinstance(inc, dict):
                            merged[target_name] = _himalaya_merge_session_entry(before.get(target_name), inc)
                        else:
                            for k, v in after.items():
                                merged[k] = _himalaya_merge_session_entry(before.get(k), v) if isinstance(v, dict) else v
                    else:
                        for k, v in after.items():
                            merged[k] = _himalaya_merge_session_entry(before.get(k), v) if isinstance(v, dict) else v
                    _himalaya_atomic_write_state_dict(path, merged)
                return res
        cls.add = _locked_add

    if callable(orig_remove):
        def _locked_remove(self, name, *a, **kw):
            path = _himalaya_resolve_store_path(self)
            with _himalaya_state_flock(path):
                before = _himalaya_read_state_dict(path) if path else {}
                res = orig_remove(self, name, *a, **kw)
                if path and isinstance(name, str) and (before or (os.path.isfile(path) and not os.path.islink(path))):
                    before.pop(name, None)
                    _himalaya_atomic_write_state_dict(path, before)
                return res
        cls.remove = _locked_remove

    if callable(orig_get):
        def _locked_get(self, *a, **kw):
            path = _himalaya_resolve_store_path(self)
            with _himalaya_state_flock(path):
                return orig_get(self, *a, **kw)
        cls.get = _locked_get

    if callable(orig_list):
        def _locked_list(self, *a, **kw):
            path = _himalaya_resolve_store_path(self)
            with _himalaya_state_flock(path):
                return orig_list(self, *a, **kw)
        cls.list = _locked_list

    cls._himalaya_flock_patched = True

def _install_flock_state_store_patch():
    for mod_name in ("colab_cli.state", "colab_cli.common"):
        try: mod = __import__(mod_name, fromlist=["*"])
        except Exception: continue
        _himalaya_patch_store_class(getattr(mod, "StateStore", None))
        st_obj = getattr(mod, "state", None)
        if st_obj is not None:
            raw_dict = getattr(st_obj, "__dict__", None)
            if isinstance(raw_dict, dict):
                for attr in ("store", "_store"):
                    store_inst = raw_dict.get(attr)
                    if store_inst is not None:
                        _himalaya_patch_store_class(type(store_inst))
"""#

    public static let proxyGuard: String = commonPrelude + "\n" + slotKeyringShimSnippet + "\n" + sealPruneSessionSnippet + "\n" + flockStateStoreSnippet + "\n" + #"""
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
    _install_flock_state_store_patch()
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
    try: kr_timeout = max(1.0, float(os.environ.get("HIMALAYA_KEYRING_TIMEOUT_SEC", "10")))
    except Exception: kr_timeout = 10.0
    _install_slot_keyring_shim(account_id, timeout_sec=kr_timeout, fail_exit_tag="himalaya-keyring-error", fail_exit_code=4)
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

    public static let driveMountBridge: String = commonPrelude + "\n" + slotKeyringShimSnippet + "\n" + sealPruneSessionSnippet + "\n" + flockStateStoreSnippet + "\n" + #"""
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
        if args.account_id:
            try:
                _install_slot_keyring_shim(args.account_id, timeout_sec=min(10.0, max(1.0, float(args.timeout))))
            except TimeoutError:
                _emit_event({"event": "error", "error_code": "keyring_unavailable", "error_type": "TimeoutError", "http_status": None}); sys.exit(1)
        import colab_cli.common as common, colab_cli.commands.automation as auto_mod
        _seal_prune_session()
        _install_flock_state_store_patch()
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

    public static let unassignEndpointBridge: String = commonPrelude + "\n" + slotClientBuilderSnippet + "\n" + sealPruneSessionSnippet + "\n" + flockStateStoreSnippet + "\n" + #"""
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
        _seal_prune_session()
        _install_flock_state_store_patch()
        common.state.config_path = args.config
        client, _ = _build_slot_client_and_creds(args.account_id, args.timeout, args.config)
        ag, pr, va, att = _unassign_and_verify_endpoint(client, None if args.skip_state_remove else common.state.store, args.endpoint, args.skip_unassign, not args.skip_verify, args.verify_timeout, args.verify_poll_interval)
        _emit({"ok": True, "endpoint": args.endpoint, "already_gone": ag, "pruned_local": pr, "verified_absent": va, "attempts": att, "http_status": 404 if ag else None}, 0)
    except TimeoutError as exc:
        ec = "oauth_refresh_timeout" if str(exc) == "oauth_refresh_timeout" else "keyring_timeout"
        _emit({"ok": False, "endpoint": args.endpoint, "verified_absent": False, "error_code": ec, "error_type": "TimeoutError", "http_status": None}, 1)
    except Exception as exc:
        pl = {"ok": False, "endpoint": args.endpoint, "verified_absent": False, "error_type": type(exc).__name__, "http_status": _extract_http_status(exc)}
        if str(exc) in ("slot_not_found", "invalid_slot_payload"): pl["error_code"] = str(exc)
        _emit(pl, 1)

if __name__ == "__main__": main()
"""#

    // MARK: - 5. Remote PID Stop, Secret Prelude, Heartbeat & Artifact Sync

    public static func remoteStopByPidFileScript(pidFilePath: String, graceSeconds: Double = 3.0, cleanupPaths: [String] = []) -> String {
        let g = String(format: "%.2f", min(max(graceSeconds, 0.2), 15.0))
        let esc = pidFilePath.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "")
        let cleanupJSON = (try? JSONSerialization.data(withJSONObject: cleanupPaths, options: [])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return """
        import json, os, signal, sys, time
        pid_path = "\(esc)"
        cleanup_paths = json.loads(\(String(reflecting: cleanupJSON)))
        def _cleanup_extra():
            for _cp in cleanup_paths:
                try:
                    if _cp and os.path.exists(_cp): os.remove(_cp)
                except OSError: pass
        def _out(d, rc=0): _cleanup_extra(); sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps(d) + "\\n"); sys.stdout.flush(); sys.exit(rc)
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

    public static func remotePopSensitiveEnvPrelude(keys: [String] = ["HF_TOKEN"], injectedEnv: [String: String] = [:]) -> String {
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

    public static let kernelHeartbeatPayload: String = #"""
import json, os, time
_hb = os.environ.get("HIMALAYA_HEARTBEAT_FILE", "/tmp/himalaya-heartbeat")
_sd = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
_now = time.time()
try:
    with open(_hb, "w", encoding="utf-8") as _hfh:
        _hfh.write(f"{_now:.2f}\n")
except OSError:
    pass
_op = os.path.join(_sd, "owner.json")
if os.path.isfile(_op):
    try:
        with open(_op, "r", encoding="utf-8") as _ofh:
            _od = json.load(_ofh)
        if isinstance(_od, dict):
            _od["server_now_epoch"] = round(_now, 3)
            print("HIMALAYA_OWNER_LEASE:" + json.dumps(_od, separators=(",", ":"), ensure_ascii=True), flush=True)
    except Exception:
        pass
print("HIMALAYA_KERNEL_HEARTBEAT_OK", flush=True)
"""#

    /// Single-round-trip atomic cross-machine shuttle lease claim/park/inspect script + 5-in-1 remote truth snapshot.
    /// Uses exclusively VM-local `time.time()`, `owner.lock` (`fcntl.flock(LOCK_EX)`), atomic `0o600` temp->fsync->replace
    /// for `owner.json`, and optional `handoff_grace_until` watchdog update.
    /// Supports `HIMALAYA_STATE_DIR` and `WATCHDOG_STATE_FILE` environment overrides for pure-sandbox E2E execution.
    public static func remoteShuttleClaimOrInspectScript(
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int? = nil,
        handoffGraceSeconds: Int? = nil
    ) -> String {
        var reqObj: [String: Any] = [
            "mode": mode.rawValue,
            "device_id": device.deviceID,
            "device_name": device.deviceName
        ]
        if let expectedEpoch { reqObj["expected_epoch"] = expectedEpoch }
        if let handoffGraceSeconds, handoffGraceSeconds > 0 { reqObj["handoff_grace_seconds"] = handoffGraceSeconds }
        let reqData = (try? JSONSerialization.data(withJSONObject: reqObj, options: [.sortedKeys])) ?? Data("{}".utf8)
        let reqB64 = reqData.base64EncodedString()
        return """
        import base64, fcntl, json, math, os, re, socket, sys, time, urllib.request
        _REQ = json.loads(base64.b64decode("\(reqB64)").decode("utf-8"))
        STATE_DIR = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
        PROC_ROOT = os.environ.get("HIMALAYA_PROC_ROOT", "/proc")
        OWNER_LOCK_FILE = os.path.join(STATE_DIR, "owner.lock")
        OWNER_FILE = os.path.join(STATE_DIR, "owner.json")
        WORKLOAD_FILE = os.path.join(STATE_DIR, "workload.json")
        AUTH_FILE = os.path.join(STATE_DIR, "auth.json")
        SWAPD_PID_FILE = os.path.join(STATE_DIR, "swapd.pid")
        SWAP_LOCK_FILE = os.path.join(STATE_DIR, "swap.lock")
        BILLING_START_FILE = os.path.join(STATE_DIR, "billing_start.json")
        WATCHDOG_CFG_FILE = os.environ.get("WATCHDOG_STATE_FILE") or os.environ.get("HIMALAYA_WATCHDOG_CFG_FILE") or "/tmp/himalaya-watchdog.json"
        WATCHDOG_PID_FILE = os.environ.get("HIMALAYA_WATCHDOG_PID_FILE", "/tmp/himalaya-watchdog.pid")
        WATCHDOG_DEADLINE_FILE = os.environ.get("HIMALAYA_WATCHDOG_DEADLINE_FILE", "/tmp/himalaya-watchdog.deadline")
        WATCHDOG_SCRIPT_FILE = os.environ.get("HIMALAYA_WATCHDOG_SCRIPT_FILE", "/tmp/himalaya-watchdog.py")
        HEARTBEAT_FILE = os.environ.get("HIMALAYA_HEARTBEAT_FILE", "/tmp/himalaya-heartbeat")
        CF_STATE_FILE = os.environ.get("HIMALAYA_CLOUDFLARE_STATE_FILE", "/tmp/himalaya-cloudflare.json")
        CF_PID_FILE = os.environ.get("HIMALAYA_CLOUDFLARE_PID_FILE", "/tmp/himalaya-cloudflared.pid")
        CF_LOG_FILE = os.environ.get("HIMALAYA_CF_LOG_FILE") or os.environ.get("HIMALAYA_CLOUDFLARE_LOG_FILE") or "/tmp/himalaya-cloudflared.log"
        PROC_MOUNTS_PATH = os.environ.get("HIMALAYA_PROC_MOUNTS_PATH", "/proc/mounts")
        DRIVE_MOUNT_POINT = os.path.normpath(os.environ.get("HIMALAYA_DRIVE_MOUNT_POINT", "/content/drive"))

        def _read_json(path):
            if not path or not os.path.isfile(path): return None
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    val = json.load(fh)
                return val if isinstance(val, dict) else None
            except Exception:
                return None

        def _read_int(path):
            if not path or not os.path.isfile(path): return None
            try:
                v = int(open(path, "r", encoding="utf-8").read().strip())
                return v if v > 1 else None
            except Exception:
                return None

        def _read_float(path):
            if not path or not os.path.isfile(path): return None
            try:
                v = float(open(path, "r", encoding="utf-8").read().strip())
                return v if math.isfinite(v) and v > 0 else None
            except Exception:
                return None

        def _atomic_write_json_0600(path, obj):
            parent = os.path.dirname(path) or "."
            os.makedirs(parent, exist_ok=True)
            tmp = f"{path}.tmp.{os.getpid()}.{time.time_ns()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as fh:
                    json.dump(obj, fh, separators=(",", ":"), sort_keys=True, ensure_ascii=True)
                    fh.flush()
                    os.fsync(fh.fileno())
                os.chmod(tmp, 0o600)
                os.replace(tmp, path)
            except BaseException:
                try: os.remove(tmp)
                except OSError: pass
                raise

        def _touch_hb(ts):
            try:
                parent = os.path.dirname(HEARTBEAT_FILE)
                if parent: os.makedirs(parent, exist_ok=True)
                with open(HEARTBEAT_FILE, "w", encoding="utf-8") as fh:
                    fh.write(f"{ts:.2f}\\n")
                os.utime(HEARTBEAT_FILE, (ts, ts))
            except OSError:
                pass

        def _watchdog_supports_handoff_grace():
            if not WATCHDOG_SCRIPT_FILE or not os.path.isfile(WATCHDOG_SCRIPT_FILE):
                return False
            try:
                with open(WATCHDOG_SCRIPT_FILE, "r", encoding="utf-8", errors="ignore") as wsfh:
                    return "handoff_grace_until" in wsfh.read(65536)
            except OSError:
                return False

        def _is_alive(pid, expected_st=None):
            if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 1: return False
            try:
                raw = open(f"{PROC_ROOT}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
                rp = raw.rfind(")")
                if rp >= 0:
                    fs = raw[rp + 2:].split()
                    if fs and fs[0] == "Z": return False
                    if expected_st is not None and len(fs) > 19 and fs[19] != str(expected_st): return False
            except OSError:
                pass
            try:
                os.kill(pid, 0)
                return True
            except PermissionError:
                return True
            except OSError:
                return False

        def _read_vm_boot_epoch(now_ts):
            try:
                with open(f"{PROC_ROOT}/stat", "r", encoding="utf-8", errors="ignore") as fh:
                    for ln in fh:
                        if ln.startswith("btime "):
                            v = float(ln.split()[1])
                            if math.isfinite(v) and v > 0: return round(v, 3)
            except Exception:
                pass
            try:
                with open(f"{PROC_ROOT}/uptime", "r", encoding="utf-8", errors="ignore") as fh:
                    up = float(fh.read().split()[0])
                    if math.isfinite(up) and up >= 0 and now_ts > up: return round(now_ts - up, 3)
            except Exception:
                pass
            return None

        os.makedirs(STATE_DIR, exist_ok=True)
        try: os.chmod(STATE_DIR, 0o700)
        except OSError: pass

        mode = str(_REQ.get("mode") or "inspect_only")
        expected_epoch = _REQ.get("expected_epoch")
        handoff_grace_s = int(_REQ.get("handoff_grace_seconds") or 0)
        claimed = False
        fenced_out = False
        owner_out = None

        with open(OWNER_LOCK_FILE, "a+", encoding="utf-8") as lfh:
            fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
            server_now = time.time()
            existing_owner = _read_json(OWNER_FILE)
            cur_epoch = 0
            if isinstance(existing_owner, dict):
                raw_ep = existing_owner.get("lease_epoch")
                if isinstance(raw_ep, int) and not isinstance(raw_ep, bool) and raw_ep >= 0:
                    cur_epoch = raw_ep
                owner_out = dict(existing_owner)
            if mode == "inspect_only":
                if expected_epoch is not None and cur_epoch != int(expected_epoch):
                    fenced_out = True
            elif mode in ("claim_active", "parked_keepalive", "detached_offline"):
                if expected_epoch is not None and cur_epoch != int(expected_epoch):
                    claimed = False
                    fenced_out = True
                else:
                    state_map = {
                        "claim_active": "active",
                        "parked_keepalive": "parked_keepalive",
                        "detached_offline": "detached_offline",
                    }
                    new_epoch = cur_epoch + 1
                    owner_doc = {
                        "owner_device_id": str(_REQ.get("device_id") or ""),
                        "owner_device_name": str(_REQ.get("device_name") or ""),
                        "lease_epoch": new_epoch,
                        "state": state_map[mode],
                        "updated_at_epoch": round(server_now, 3),
                        "server_now_epoch": round(server_now, 3),
                    }
                    _atomic_write_json_0600(OWNER_FILE, owner_doc)
                    owner_out = dict(owner_doc)
                    claimed = True
                    fenced_out = False
                    if mode == "detached_offline" and handoff_grace_s > 0:
                        grace_until = round(server_now + handoff_grace_s, 3)
                        wcfg_upd = _read_json(WATCHDOG_CFG_FILE) or {}
                        wcfg_upd["handoff_grace_until"] = grace_until
                        _atomic_write_json_0600(WATCHDOG_CFG_FILE, wcfg_upd)
                        raw_upd_idle = wcfg_upd.get("idle_timeout_s") if wcfg_upd.get("idle_timeout_s") is not None else wcfg_upd.get("idle_timeout_seconds")
                        upd_idle_s = int(raw_upd_idle) if isinstance(raw_upd_idle, (int, float)) and not isinstance(raw_upd_idle, bool) and math.isfinite(raw_upd_idle) and raw_upd_idle > 0 else 0
                        if upd_idle_s > 0 and not _watchdog_supports_handoff_grace():
                            _touch_hb(max(server_now, grace_until - upd_idle_s))
                        else:
                            _touch_hb(server_now)
                    elif mode in ("claim_active", "parked_keepalive"):
                        _touch_hb(server_now)
            if owner_out is not None:
                owner_out["server_now_epoch"] = round(server_now, 3)

        # 1. Workload live probe
        workload_out = _read_json(WORKLOAD_FILE)
        if isinstance(workload_out, dict) and workload_out.get("phase"):
            srv = workload_out.get("serving") if isinstance(workload_out.get("serving"), dict) else None
            wl_alive = _is_alive(srv.get("pid"), srv.get("starttime")) if srv else False
            wl_healthy = False
            if wl_alive and srv and isinstance(srv.get("port"), int) and not isinstance(srv.get("port"), bool) and srv["port"] > 0:
                port = int(srv["port"])
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=1.5):
                        if srv.get("recipe") == "llm":
                            with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2.0) as r:
                                if r.status == 200:
                                    alias = srv.get("alias")
                                    if alias:
                                        with urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/models", timeout=2.0) as mr:
                                            mj = json.loads(mr.read().decode("utf-8", errors="replace"))
                                            ids = [m.get("id") for m in (mj.get("data") or []) if isinstance(m, dict)]
                                            wl_healthy = (alias in ids) if ids else True
                                    else:
                                        wl_healthy = True
                        else:
                            wl_healthy = True
                except Exception:
                    wl_healthy = False
            workload_out["is_process_alive"] = wl_alive
            workload_out["is_healthy"] = wl_healthy
        else:
            workload_out = None

        # 2. Watchdog truth
        wd_pid = _read_int(WATCHDOG_PID_FILE)
        wd_alive = _is_alive(wd_pid)
        wcfg = _read_json(WATCHDOG_CFG_FILE) or {}
        file_dl = _read_float(WATCHDOG_DEADLINE_FILE)
        raw_cfg_dl = wcfg.get("deadline_epoch")
        cfg_dl = float(raw_cfg_dl) if isinstance(raw_cfg_dl, (int, float)) and not isinstance(raw_cfg_dl, bool) and math.isfinite(raw_cfg_dl) and raw_cfg_dl > 0 else None
        if "unlimited" in wcfg:
            wd_unlimited = bool(wcfg.get("unlimited"))
        else:
            wd_unlimited = ("deadline_epoch" in wcfg and wcfg.get("deadline_epoch") is None and file_dl is None)
        if wd_unlimited:
            wd_dl = None
        elif cfg_dl is not None and file_dl is not None:
            wd_dl = max(cfg_dl, file_dl)
        else:
            wd_dl = file_dl if file_dl is not None else cfg_dl
        raw_idle = wcfg.get("idle_timeout_s") if wcfg.get("idle_timeout_s") is not None else wcfg.get("idle_timeout_seconds")
        wd_idle = int(raw_idle) if isinstance(raw_idle, (int, float)) and not isinstance(raw_idle, bool) and math.isfinite(raw_idle) and raw_idle > 0 else 0
        raw_grace = wcfg.get("handoff_grace_until")
        if raw_grace is None:
            raw_grace = wcfg.get("handoff_grace_until_epoch")
        wd_grace = float(raw_grace) if isinstance(raw_grace, (int, float)) and not isinstance(raw_grace, bool) and math.isfinite(raw_grace) and raw_grace > 0 else None
        watchdog_out = {
            "alive": wd_alive,
            "deadline_epoch": wd_dl,
            "unlimited": wd_unlimited,
            "idle_timeout_seconds": wd_idle,
            "idle_timeout_s": wd_idle,
            "handoff_grace_until_epoch": wd_grace,
            "handoff_grace_until": wd_grace,
        }

        # 3. Google Drive FUSE truth
        drive_fuse = False
        drive_mydrive = False
        try:
            with open(PROC_MOUNTS_PATH, "r", encoding="utf-8", errors="replace") as mfh:
                for ln in mfh:
                    ps = ln.split()
                    if len(ps) >= 3 and os.path.normpath(ps[1]) == DRIVE_MOUNT_POINT and ps[2] == "fuse.drive":
                        drive_fuse = True
                        break
            if drive_fuse:
                for cand in ("MyDrive", "My Drive"):
                    if os.path.isdir(os.path.join(DRIVE_MOUNT_POINT, cand)):
                        drive_mydrive = True
                        break
        except OSError:
            pass
        drive_out = {
            "mounted": bool(drive_fuse and drive_mydrive),
            "mount_point": DRIVE_MOUNT_POINT if drive_fuse else None,
            "my_drive_present": bool(drive_mydrive),
        }

        # 4. Cloudflare tunnel truth (with v0.16.0 bounded log fallback + strict PID/state cross-check)
        cf_cfg = _read_json(CF_STATE_FILE) or {}
        raw_state_pid = cf_cfg.get("pid")
        state_pid = raw_state_pid if isinstance(raw_state_pid, int) and not isinstance(raw_state_pid, bool) and raw_state_pid > 1 else None
        file_pid = _read_int(CF_PID_FILE)
        if state_pid is None:
            cf_cfg = {}
        file_pid_alive = _is_alive(file_pid)
        state_pid_alive = _is_alive(state_pid)
        if file_pid_alive and state_pid != file_pid:
            cf_pid = file_pid
            cf_alive = True
            cf_cfg = {}
        elif state_pid_alive:
            cf_pid = state_pid
            cf_alive = True
        else:
            cf_pid = file_pid if file_pid is not None else state_pid
            cf_alive = False
            cf_cfg = {}
        cf_url = cf_cfg.get("public_url") if isinstance(cf_cfg.get("public_url"), str) and cf_cfg.get("public_url").strip() else None
        raw_cf_exp = cf_cfg.get("expires_at_epoch")
        cf_exp = float(raw_cf_exp) if isinstance(raw_cf_exp, (int, float)) and not isinstance(raw_cf_exp, bool) and math.isfinite(raw_cf_exp) and raw_cf_exp > 0 else None
        cf_is_named = bool(cf_cfg.get("is_named", False))
        raw_cf_port = cf_cfg.get("remote_port")
        cf_port = int(raw_cf_port) if isinstance(raw_cf_port, int) and not isinstance(raw_cf_port, bool) and 1024 <= raw_cf_port <= 65535 and raw_cf_port != 8080 else None
        cf_cmdline = ""
        if cf_alive and cf_pid:
            try:
                cf_cmdline = open(os.path.join(PROC_ROOT, str(cf_pid), "cmdline"), "rb").read().decode("utf-8", errors="ignore")
            except OSError:
                cf_cmdline = ""
        if cf_alive and cf_port is None and cf_cmdline:
            pm = re.search(r"http://127\\.0\\.0\\.1:(\\d{4,5})", cf_cmdline)
            if pm:
                cand_p = int(pm.group(1))
                if 1024 <= cand_p <= 65535 and cand_p != 8080:
                    cf_port = cand_p
        if cf_alive and cf_url is None and CF_LOG_FILE and os.path.isfile(CF_LOG_FILE):
            try:
                cf_url_re = re.compile(r"https://[A-Za-z0-9-]+\\.trycloudflare\\.com")
                cf_log_chunks = []
                cf_log_size = os.path.getsize(CF_LOG_FILE)
                with open(CF_LOG_FILE, "rb") as cf_fh:
                    if cf_log_size <= 524288:
                        cf_log_chunks.append(cf_fh.read(524288).decode("utf-8", errors="replace"))
                    else:
                        cf_log_chunks.append(cf_fh.read(262144).decode("utf-8", errors="replace"))
                        cf_fh.seek(max(0, cf_log_size - 262144))
                        cf_log_chunks.append(cf_fh.read(262144).decode("utf-8", errors="replace"))
                last_cf_url = None
                has_registered = False
                for cf_chunk in cf_log_chunks:
                    if "registered tunnel connection" in cf_chunk.lower():
                        has_registered = True
                    for cf_m in cf_url_re.findall(cf_chunk):
                        if cf_m.lower() != "https://api.trycloudflare.com":
                            last_cf_url = cf_m
                if not last_cf_url and has_registered and ("--url" not in cf_cmdline):
                    def _cf_valid_named_host(h):
                        lh = (h or "").strip().rstrip(".,;:)]}'\\"").lower()
                        if not lh or "*" in lh or "/" in lh or " " in lh or "." not in lh: return False
                        if lh in ("localhost", "127.0.0.1") or lh.endswith(".local"): return False
                        return not any(lh == d or lh.endswith("." + d) for d in ("cloudflare.com", "argotunnel.com", "github.com", "trycloudflare.com"))
                    for cf_chunk in cf_log_chunks:
                        for hm in re.finditer(r'(?:\\\\?"hostname\\\\?"\\s*:\\s*\\\\?"|\\bhostname=)([A-Za-z0-9.-]+\\.[A-Za-z]{2,})', cf_chunk):
                            cand_h = hm.group(1).strip().rstrip(".,;:)]}'\\"")
                            if _cf_valid_named_host(cand_h):
                                last_cf_url = "https://" + cand_h
                                cf_is_named = True
                if last_cf_url and has_registered:
                    cf_url = last_cf_url
                    cf_exp = None
                    if mode != "inspect_only" and not fenced_out and CF_STATE_FILE:
                        try:
                            state_payload = {
                                "pid": int(cf_pid),
                                "public_url": cf_url,
                                "updated_at": round(server_now, 3),
                                "expires_at_epoch": None,
                            }
                            if cf_is_named:
                                state_payload["is_named"] = True
                            if cf_port is not None:
                                state_payload["remote_port"] = cf_port
                            _atomic_write_json_0600(CF_STATE_FILE, state_payload)
                        except OSError:
                            pass
            except OSError:
                pass
        cf_not_expired = (cf_exp is None) or (cf_exp > server_now)
        cf_active = bool(cf_alive and cf_url and cf_not_expired)
        cloudflare_out = {
            "active": cf_active,
            "pid": cf_pid if cf_alive else None,
            "public_url": cf_url if cf_active else None,
            "expires_at_epoch": cf_exp if cf_active else None,
            "remote_port": cf_port if cf_active else None,
        }

        # 5. swapd liveness truth
        swapd_pid = _read_int(SWAPD_PID_FILE)
        swapd_alive = _is_alive(swapd_pid)
        if not swapd_alive and os.path.isfile(SWAP_LOCK_FILE):
            try:
                with open(SWAP_LOCK_FILE, "r+", encoding="utf-8") as sfh:
                    try:
                        fcntl.flock(sfh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                        fcntl.flock(sfh.fileno(), fcntl.LOCK_UN)
                    except BlockingIOError:
                        swapd_alive = True
            except OSError:
                pass
        swapd_out = {"pid": swapd_pid if swapd_alive else None, "is_alive": bool(swapd_alive)}

        # 6. Auth truth ($STATE_DIR/auth.json, 0o600)
        auth_cfg = _read_json(AUTH_FILE) or {}
        auth_token = auth_cfg.get("bearer_token") if isinstance(auth_cfg.get("bearer_token"), str) and auth_cfg.get("bearer_token").strip() else None
        auth_out = {
            "requires_api_key": bool(auth_cfg.get("requires_api_key", False)),
            "bearer_token": auth_token,
        }

        # 7. Boot & billing timestamps
        vm_boot = _read_vm_boot_epoch(server_now)
        if vm_boot is None and isinstance(workload_out, dict):
            raw_vb = workload_out.get("vm_boot_at_epoch")
            if isinstance(raw_vb, (int, float)) and not isinstance(raw_vb, bool) and math.isfinite(raw_vb) and raw_vb > 0:
                vm_boot = float(raw_vb)
        billing_doc = _read_json(BILLING_START_FILE) or {}
        billing_start = None
        for cand_b in (
            billing_doc.get("billing_started_at_epoch"),
            workload_out.get("billing_started_at_epoch") if isinstance(workload_out, dict) else None,
            wcfg.get("started"),
            vm_boot,
        ):
            if isinstance(cand_b, (int, float)) and not isinstance(cand_b, bool) and math.isfinite(cand_b) and cand_b > 0:
                billing_start = round(float(cand_b), 3)
                break

        truth = {
            "owner": owner_out,
            "workload": workload_out,
            "watchdog": watchdog_out,
            "drive": drive_out,
            "cloudflare": cloudflare_out,
            "swapd": swapd_out,
            "auth": auth_out,
            "vm_boot_at_epoch": vm_boot,
            "billing_started_at_epoch": billing_start,
            "claimed": claimed,
            "fenced_out": fenced_out,
        }
        print("HIMALAYA_SHUTTLE_TRUTH:" + json.dumps(truth, separators=(",", ":"), ensure_ascii=True), flush=True)
        """
    }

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

    // MARK: - 6. Persistent Warm Control-Plane Worker (`assign`, `reconcile`, `usage`, `sessions`, `account_sync`, `unassign_and_verify`)

    public static let colabAssignWorker: String = commonPrelude + "\n" + slotKeyringShimSnippet + "\n" + slotClientBuilderSnippet + "\n" + sealPruneSessionSnippet + "\n" + flockStateStoreSnippet + "\n" + #"""
import argparse, email.utils, math, re, uuid

_MARKERS = (
    ("QUOTA_EXCEEDED", ("quota_exceeded", "quota exceeded")),
    ("DENYLISTED", ("denylisted", "denylist")),
    ("INELIGIBLE_RUNTIME_SPEC", ("ineligible_runtime_spec", "suspected abusive", "abusive activity", "blocked from accessing colab")),
    ("PERMISSION_DENIED", ("permission_denied",)),
    ("TooManyAssignments", ("toomanyassignments", "too many assignments", "too_many_assignments")),
    ("PreconditionFailed", ("preconditionfailed", "failed_precondition", "precondition failed")),
    ("INVALID_ARGUMENT", ("invalid_argument", "backend rejected accelerator")),
    ("UNAUTHENTICATED", ("unauthenticated", "invalid_grant", "unauthorized")),
    ("RATE_LIMIT_EXCEEDED", ("rate_limit_exceeded", "resource_exhausted", "too many requests")),
)

_EXCERPT_TAG_RE = re.compile(r"<[^>]+>")
_EXCERPT_SECRET_RE = re.compile(r"(?i)(bearer\s+[a-z0-9._\-~+/=]+|(?:token|secret|password|passwd|api_key|authorization|cookie|key)\s*[:=]\s*[^\s\"',;\}&]+)")

def _redacted_excerpt(exc, limit=180):
    raw = next((r for r in (getattr(exc, "response_body", None), getattr(getattr(exc, "response", None), "text", None), str(exc)) if isinstance(r, str) and r.strip()), "")
    if not raw: return None
    txt = _EXCERPT_TAG_RE.sub(" ", raw)
    txt = " ".join(txt.split())
    txt = _EXCERPT_SECRET_RE.sub("[REDACTED]", txt)
    if len(txt) > limit: txt = txt[:limit - 1] + "…"
    return txt or None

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

def _err_pl(rid, cmd, exc, elapsed_ms=None):
    sc, bc, et, ec = _extract_http_status(exc), _body_codes(exc), type(exc).__name__, None
    net_refresh = (et == "RefreshError") and (sc is None) and _is_network_refresh_error(exc)
    if et == "TooManyAssignmentsError":
        sc = 412
        if "TooManyAssignments" not in bc: bc.append("TooManyAssignments")
    elif net_refresh:
        ec = "proxy_offline"
    elif et == "RefreshError" or sc == 401 or "UNAUTHENTICATED" in bc: ec, sc = "oauth_authorization_required", sc or 401
    elif et == "LookupError" or str(exc) == "slot_not_found": ec = "slot_not_found"
    elif isinstance(exc, TimeoutError) and str(exc) in ("", "keyring_timeout"): ec = "keyring_timeout"
    elif isinstance(exc, TimeoutError) and str(exc) == "oauth_refresh_timeout": ec = "proxy_offline"
    elif str(exc) in ("invalid_endpoint", "missing_endpoint"): ec = str(exc)
    is_rt = (("ReadTimeout" in {c.__name__ for c in type(exc).__mro__}) or isinstance(exc, TimeoutError)) and ec != "keyring_timeout"
    pl = {"id": rid, "ok": False, "cmd": cmd, "error_type": et, "status_code": sc, "retry_after_seconds": _retry_after(exc), "body_codes": bc, "is_read_timeout": is_rt, "is_proxy_error": net_refresh or ((not is_rt) and (sc is None) and _is_proxy_err(exc))}
    if ec is not None: pl["error_code"] = ec
    if isinstance(elapsed_ms, (int, float)) and math.isfinite(elapsed_ms) and elapsed_ms >= 0:
        pl["elapsed_ms"] = int(round(elapsed_ms))
    ex = _redacted_excerpt(exc)
    if ex is not None: pl["body_excerpt"] = ex
    return pl

def _rpi_fields(rpi):
    if rpi is None: return "", "", None
    tok = (getattr(rpi, "token", "") or "")
    url = (getattr(rpi, "url", "") or "")
    exp_iso = None
    exp_fn = getattr(rpi, "expires_at", None)
    if callable(exp_fn):
        try:
            dt = exp_fn()
            if dt is not None and callable(getattr(dt, "isoformat", None)): exp_iso = dt.isoformat()
        except Exception: pass
    if exp_iso is None:
        ttl = getattr(rpi, "token_expires_in_seconds", None)
        if isinstance(ttl, (int, float)) and math.isfinite(ttl) and ttl > 0:
            from datetime import datetime, timedelta, timezone
            exp_iso = (datetime.now(timezone.utc) + timedelta(seconds=float(ttl))).isoformat()
    return tok, url, exp_iso

def _ser_assign(a, Shape, include_token=False):
    ep = getattr(a, "endpoint", None)
    if not ep: return None
    rpi = getattr(a, "runtime_proxy_info", None)
    tok, url, exp_iso = _rpi_fields(rpi)
    out = {"endpoint": ep, "accelerator": (_enum_str(getattr(a, "accelerator", None)) or "NONE").upper(), "variant": (_enum_str(getattr(a, "variant", None), True) or "GPU").upper(), "machine_shape": (_enum_str(getattr(a, "machine_shape", None), True) or Shape.STANDARD.name), "runtime_proxy_url": url}
    if include_token:
        out["runtime_proxy_token"] = tok
        if exp_iso is not None: out["token_expires_at_iso"] = exp_iso
    return out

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
    _seal_prune_session()
    _install_flock_state_store_patch()
    try:
        if args.account_id: _install_slot_keyring_shim(args.account_id, timeout_sec=args.timeout)
        store = StateStore(args.config)
        client, creds = _build_slot_client_and_creds(args.account_id, args.timeout, args.config)
    except TimeoutError as exc:
        if str(exc) == "oauth_refresh_timeout":
            _emit({"event": "ready", "ok": False, "error_code": "proxy_offline", "error_type": "TimeoutError", "is_proxy_error": True}); return 1
        _emit({"event": "ready", "ok": False, "error_code": "keyring_timeout", "error_type": "TimeoutError"}); return 1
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
        t0 = time.monotonic()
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
                try:
                    for sn, so in (store.list() or {}).items():
                        sep = getattr(so, "endpoint", None)
                        if sep and sep not in lbe: lbe[sep] = sn
                except Exception: pass
                out = []
                for a in assigns:
                    it = _ser_assign(a, Shape, include_token=True)
                    if it is not None: it["name"] = lbe.get(it["endpoint"]); out.append(it)
                _emit({"id": rid, "ok": True, "cmd": "sessions", "sessions": out}); continue

            if cmd == "account_sync":
                bal = rate = cnt = sub_tier = None
                fn = getattr(client, "get_consumption_user_info", None)
                if callable(fn):
                    ccu = fn()
                    bal = getattr(ccu, "paid_compute_units_balance", None)
                    if bal is None: bal = getattr(ccu, "balance", None)
                    rate = getattr(ccu, "consumption_rate_hourly", None)
                    if rate is None: rate = getattr(ccu, "burn_rate", None)
                    cnt = getattr(ccu, "assignments_count", None)
                    sub_tier = _enum_str(getattr(ccu, "subscription_tier", None), True)
                assigns = client.list_assignments() or []; _sync_creds(args.account_id, creds, tok_box, args.timeout)
                lbe = {}
                try:
                    for sn, so in (store.list() or {}).items():
                        sep = getattr(so, "endpoint", None)
                        if sep and sep not in lbe: lbe[sep] = sn
                except Exception: pass
                out = []
                for a in assigns:
                    it = _ser_assign(a, Shape, include_token=True)
                    if it is not None: it["name"] = lbe.get(it["endpoint"]); out.append(it)
                _emit({
                    "id": rid, "ok": True, "cmd": "account_sync",
                    "balance_cu": float(bal) if isinstance(bal, (int, float)) and math.isfinite(bal) else None,
                    "burn_rate_cu_per_hour": float(rate) if isinstance(rate, (int, float)) and math.isfinite(rate) else None,
                    "assignments_count": int(cnt) if isinstance(cnt, int) else len(out),
                    "subscription_tier": sub_tier,
                    "sessions": out,
                }); continue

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
                _emit({"id": rid, "ok": True, "cmd": "assign", "endpoint": res.endpoint, "session_name": sn, "accelerator": ra, "variant": rv, "machine_shape": msh, "runtime_proxy_url": url, "runtime_proxy_token": tok, "token_expires_at_iso": exp.isoformat() if exp is not None else None, "state_persisted": persist, "elapsed_ms": int(round((time.monotonic() - t0) * 1000.0))})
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
                    if pep and pep not in keps: nbh_ep, nbh_rpi = pep, getattr(pr, "runtime_proxy_info", None)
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
                persist = bool(req.get("persist", True))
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
                        if ep == nbh_ep and ep not in keps: new_m.append((ep, it["accelerator"], it["variant"], it["machine_shape"], rpi or nbh_rpi)); matched_list = True
                    elif not nbh_none and not strict_nbh and ep not in keps:
                        if pending_prefix:
                            sname = local_name_by_ep.get(ep) or ""
                            if sname == pending_prefix:
                                new_m.append((ep, it["accelerator"], it["variant"], it["machine_shape"], rpi))
                        elif eacc is None or it["accelerator"] == eacc:
                            new_m.append((ep, it["accelerator"], it["variant"], it["machine_shape"], rpi))
                if nbh_ep is not None and not matched_list and nbh_ep not in keps: new_m.append((nbh_ep, eacc or "NONE", evar, Shape.HIGH_RAM.name if ehm else Shape.STANDARD.name, nbh_rpi))
                claimed = None
                if csn and new_m:
                    mep, aacc, avar, ash, rpi = new_m[0]
                    tok, u, exp_iso = _rpi_fields(rpi)
                    exp = None
                    if exp_iso:
                        try:
                            from datetime import datetime; exp = datetime.fromisoformat(exp_iso)
                        except Exception: pass
                    if persist: _persist_session(store, SessionState, Shape, csn, mep, tok, u, exp, avar, aacc, ash)
                    claimed = {"session_name": csn, "endpoint": mep, "accelerator": aacc, "variant": avar, "machine_shape": ash, "runtime_proxy_url": u, "runtime_proxy_token": tok, "token_expires_at_iso": exp_iso, "state_persisted": persist}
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
        except Exception as exc: _emit(_err_pl(rid, cmd, exc, elapsed_ms=(time.monotonic() - t0) * 1000.0))
    return 0

if __name__ == "__main__": sys.exit(main())
"""#
}
