import Foundation

/// Hardened embedded Python bridge scripts executed strictly by `colab`'s owning Python interpreter
/// (or on the Colab VM via `colab exec`).
///
/// Safety invariants enforced across every script:
/// - Zero Security.framework Keychain usage in Swift; keyring access stays inside the CLI's Python process with a hard thread timeout.
/// - Exception reporting emits ONLY `type(exc).__name__` and numeric `http_status` — NEVER `str(exc)`.
/// - `begin-add` and `switch-slot` fail closed if legacy `~/.config/colab-cli/token.json` exists, read-back verify every write/delete, preserve refreshed OAuth tokens, and refuse to overwrite unadopted active credentials.
/// - `proxy_guard.py` overrides `Client.assign` with `os._exit(3)` and exits `3` if the symbol is missing.
/// - `drive_mount.py` uses a `BaseException` cancel signal on EOF/cancel, reuses `session.kernel_id`, and sends an immediate error `colab_reply` to unblock the VM kernel on cancel or propagation failure.
/// - `verifyFuseDriveMount` requires both `fuse.drive` at the exact mount point AND a live `MyDrive`/`My Drive` directory.
/// - `unassignEndpointBridge` validates `endpoint` strictly, supports cross-account unassign via `--account-id` without switching the global active slot, and prunes local state even on HTTP 404.
/// - Remote process teardown uses PID files + `os.kill(pid, signal.SIGTERM)` (zero indiscriminate process killers).
/// - Zero hardcoded non-loopback IPv4 literals.
public enum ColabPythonBridgeScripts {

    /// Keyring slot coordinator bridge supporting:
    /// `status`, `begin-add`, `commit-add <account_id>`, `rollback-add`,
    /// `switch-slot <account_id> [--known <id> ...]`, `delete-slot <account_id> [--known <id> ...]`.
    public static let keyringSlotBridge: String = #"""
import argparse
import json
import os
import sys
import threading

ACTIVE_SERVICE = "google-colab-cli"
ACTIVE_USERNAME = "oauth_token"
SLOT_SERVICE = "dev.himalaya.colab.slot"
PENDING_BACKUP_USERNAME = "__himalaya_pending_add_backup__"


def _emit(payload, exit_code=0):
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    sys.exit(exit_code)


def _extract_http_status(exc):
    resp = getattr(exc, "response", None)
    status = getattr(resp, "status_code", None)
    if isinstance(status, int):
        return status
    code = getattr(exc, "status_code", None)
    if isinstance(code, int):
        return code
    return None


def _run_with_timeout(timeout_sec, fn, *args, **kwargs):
    result_box = {"done": False, "value": None, "exc": None}

    def _worker():
        try:
            result_box["value"] = fn(*args, **kwargs)
        except BaseException as exc:
            result_box["exc"] = exc
        finally:
            result_box["done"] = True

    t = threading.Thread(target=_worker, daemon=True)
    t.start()
    t.join(timeout=max(0.1, float(timeout_sec)))
    if not result_box["done"]:
        raise TimeoutError()
    if result_box["exc"] is not None:
        raise result_box["exc"]
    return result_box["value"]


def _legacy_token_path():
    home = os.path.expanduser("~")
    return os.path.join(home, ".config", "colab-cli", "token.json")


def _legacy_token_exists():
    return os.path.lexists(_legacy_token_path())


def _delete_ignoring_missing(keyring_mod, timeout_sec, service, username):
    try:
        _run_with_timeout(timeout_sec, keyring_mod.delete_password, service, username)
    except Exception as exc:
        if type(exc).__name__ == "PasswordDeleteError":
            return
        raise


def _set_and_verify(keyring_mod, timeout_sec, service, username, value):
    _run_with_timeout(timeout_sec, keyring_mod.set_password, service, username, value)
    readback = _run_with_timeout(timeout_sec, keyring_mod.get_password, service, username)
    if readback != value:
        raise RuntimeError("keyring_write_verification_failed")


def _delete_and_verify(keyring_mod, timeout_sec, service, username):
    _delete_ignoring_missing(keyring_mod, timeout_sec, service, username)
    remaining = _run_with_timeout(timeout_sec, keyring_mod.get_password, service, username)
    return remaining is None


def _same_credential(raw_a, raw_b):
    if not raw_a or not raw_b:
        return False
    if raw_a == raw_b:
        return True
    try:
        obj_a = json.loads(raw_a)
        obj_b = json.loads(raw_b)
    except Exception:
        return False
    if not isinstance(obj_a, dict) or not isinstance(obj_b, dict):
        return False
    rt_a = obj_a.get("refresh_token")
    rt_b = obj_b.get("refresh_token")
    cid_a = obj_a.get("client_id")
    cid_b = obj_b.get("client_id")
    return (
        isinstance(rt_a, str) and bool(rt_a)
        and isinstance(rt_b, str) and rt_a == rt_b
        and isinstance(cid_a, str) and bool(cid_a)
        and isinstance(cid_b, str) and cid_a == cid_b
    )


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--timeout", type=float, default=10.0)
    parser.add_argument("--known", action="append", default=[])
    parser.add_argument("action", choices=["status", "begin-add", "commit-add", "rollback-add", "switch-slot", "delete-slot"])
    parser.add_argument("account_id", nargs="?")
    try:
        args = parser.parse_args(sys.argv[1:])
    except SystemExit:
        _emit({"ok": False, "error_code": "invalid_arguments", "error_type": "ArgumentError"}, exit_code=2)

    try:
        import keyring
    except Exception as exc:
        _emit({
            "ok": False,
            "error_code": "keyring_unavailable",
            "error_type": type(exc).__name__,
            "http_status": _extract_http_status(exc),
        }, exit_code=1)

    timeout_sec = args.timeout
    legacy_present = _legacy_token_exists()

    try:
        if args.action == "status":
            active = _run_with_timeout(timeout_sec, keyring.get_password, ACTIVE_SERVICE, ACTIVE_USERNAME)
            backup = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({
                "ok": True,
                "has_active_token": bool(active),
                "has_pending_backup": bool(backup),
                "legacy_token_file_present": legacy_present,
            }, exit_code=0)

        if args.action == "begin-add":
            if legacy_present:
                _emit({
                    "ok": False,
                    "error_code": "legacy_token_file_present",
                    "legacy_token_file_present": True,
                }, exit_code=2)
            existing_backup = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            if existing_backup:
                _emit({
                    "ok": False,
                    "error_code": "pending_backup_exists",
                    "has_pending_backup": True,
                }, exit_code=2)
            current = _run_with_timeout(timeout_sec, keyring.get_password, ACTIVE_SERVICE, ACTIVE_USERNAME)
            backup_envelope = json.dumps(
                {"present": bool(current), "value": current if current else ""},
                separators=(",", ":"),
            )
            _set_and_verify(keyring, timeout_sec, SLOT_SERVICE, PENDING_BACKUP_USERNAME, backup_envelope)
            if current is not None:
                deleted = _delete_and_verify(keyring, timeout_sec, ACTIVE_SERVICE, ACTIVE_USERNAME)
                if not deleted:
                    _delete_ignoring_missing(keyring, timeout_sec, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
                    _emit({
                        "ok": False,
                        "error_code": "active_slot_delete_failed",
                        "error_type": "RuntimeError",
                    }, exit_code=1)
            _emit({"ok": True, "backed_up_previous": bool(current)}, exit_code=0)

        if args.action == "commit-add":
            if not args.account_id:
                _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, exit_code=2)
            new_token = _run_with_timeout(timeout_sec, keyring.get_password, ACTIVE_SERVICE, ACTIVE_USERNAME)
            if not new_token:
                _emit({"ok": False, "error_code": "active_token_missing", "error_type": "LookupError"}, exit_code=1)
            _set_and_verify(keyring, timeout_sec, SLOT_SERVICE, args.account_id, new_token)
            _delete_ignoring_missing(keyring, timeout_sec, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({"ok": True, "account_id": args.account_id}, exit_code=0)

        if args.action == "rollback-add":
            raw_backup = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            if not raw_backup:
                _emit({"ok": False, "error_code": "no_pending_backup", "error_type": "LookupError"}, exit_code=1)
            envelope = json.loads(raw_backup)
            if envelope.get("present") and envelope.get("value"):
                _set_and_verify(keyring, timeout_sec, ACTIVE_SERVICE, ACTIVE_USERNAME, envelope["value"])
            else:
                if not _delete_and_verify(keyring, timeout_sec, ACTIVE_SERVICE, ACTIVE_USERNAME):
                    _emit({
                        "ok": False,
                        "error_code": "active_slot_delete_failed",
                        "error_type": "RuntimeError",
                    }, exit_code=1)
            _delete_ignoring_missing(keyring, timeout_sec, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({"ok": True, "restored_previous": bool(envelope.get("present"))}, exit_code=0)

        if args.action == "switch-slot":
            if legacy_present:
                _emit({
                    "ok": False,
                    "error_code": "legacy_token_file_present",
                    "legacy_token_file_present": True,
                }, exit_code=2)
            existing_backup = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            if existing_backup:
                _emit({
                    "ok": False,
                    "error_code": "pending_backup_exists",
                    "has_pending_backup": True,
                }, exit_code=2)
            if not args.account_id:
                _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, exit_code=2)
            stored = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, args.account_id)
            if not stored:
                _emit({"ok": False, "error_code": "slot_not_found", "error_type": "LookupError"}, exit_code=1)

            current_active = _run_with_timeout(timeout_sec, keyring.get_password, ACTIVE_SERVICE, ACTIVE_USERNAME)
            synced_outgoing = None
            if current_active:
                candidate_ids = []
                for kid in list(args.known) + [args.account_id]:
                    if kid and kid not in candidate_ids:
                        candidate_ids.append(kid)
                matched_id = None
                matched_slot_val = None
                for cid in candidate_ids:
                    cval = stored if cid == args.account_id else _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, cid)
                    if cval and _same_credential(current_active, cval):
                        matched_id = cid
                        matched_slot_val = cval
                        break
                if matched_id is None:
                    _emit({
                        "ok": False,
                        "error_code": "active_account_not_adopted",
                        "error_type": "PermissionError",
                    }, exit_code=2)
                if matched_id == args.account_id:
                    if current_active != matched_slot_val:
                        _set_and_verify(keyring, timeout_sec, SLOT_SERVICE, matched_id, current_active)
                        synced_outgoing = matched_id
                    _emit({
                        "ok": True,
                        "account_id": args.account_id,
                        "synced_outgoing": synced_outgoing,
                    }, exit_code=0)
                if current_active != matched_slot_val:
                    _set_and_verify(keyring, timeout_sec, SLOT_SERVICE, matched_id, current_active)
                    synced_outgoing = matched_id

            try:
                _set_and_verify(keyring, timeout_sec, ACTIVE_SERVICE, ACTIVE_USERNAME, stored)
            except Exception as write_exc:
                if current_active:
                    try:
                        _run_with_timeout(timeout_sec, keyring.set_password, ACTIVE_SERVICE, ACTIVE_USERNAME, current_active)
                    except Exception:
                        pass
                raise write_exc

            _emit({
                "ok": True,
                "account_id": args.account_id,
                "synced_outgoing": synced_outgoing,
            }, exit_code=0)

        if args.action == "delete-slot":
            if not args.account_id:
                _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, exit_code=2)
            target_val = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, args.account_id)
            current_active = _run_with_timeout(timeout_sec, keyring.get_password, ACTIVE_SERVICE, ACTIVE_USERNAME)
            if target_val and current_active and _same_credential(current_active, target_val):
                held_elsewhere = False
                for kid in args.known:
                    if kid and kid != args.account_id:
                        other_val = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, kid)
                        if other_val and _same_credential(current_active, other_val):
                            held_elsewhere = True
                            break
                if not held_elsewhere:
                    _emit({
                        "ok": False,
                        "error_code": "cannot_delete_active_slot",
                        "error_type": "PermissionError",
                    }, exit_code=2)
            if not _delete_and_verify(keyring, timeout_sec, SLOT_SERVICE, args.account_id):
                _emit({
                    "ok": False,
                    "error_code": "slot_delete_failed",
                    "error_type": "RuntimeError",
                }, exit_code=1)
            _emit({"ok": True, "account_id": args.account_id}, exit_code=0)

    except TimeoutError:
        _emit({
            "ok": False,
            "error_code": "keyring_timeout",
            "error_type": "TimeoutError",
            "http_status": None,
        }, exit_code=1)
    except Exception as exc:
        err_code = "keyring_write_verification_failed" if (
            isinstance(exc, RuntimeError) and exc.args and exc.args[0] == "keyring_write_verification_failed"
        ) else "keyring_error"
        _emit({
            "ok": False,
            "error_code": err_code,
            "error_type": type(exc).__name__,
            "http_status": _extract_http_status(exc),
        }, exit_code=1)


if __name__ == "__main__":
    main()
"""#

    /// `proxy_guard.py`: Fail-closed OpenSSH `ProxyCommand` wrapper around `colab ssh --proxy-mode`.
    ///
    /// Overrides `colab_cli.client.Client.assign` with a hard `os._exit(3)` guard so that
    /// `colab ssh --proxy-mode` can NEVER silently provision a new billable VM on reconnect,
    /// even if top-level CLI exception handlers catch `Exception`. If `Client` or `Client.assign`
    /// is missing or non-callable, immediately exits `3` fail-closed.
    /// - Enforces `--himalaya-account-id <id>` isolation when specified by redirecting `(ACTIVE_SERVICE, ACTIVE_USERNAME)`
    ///   keyring lookups/refreshes to `(SLOT_SERVICE, account_id)` without mutating global active slot.
    public static let proxyGuard: String = #"""
import os
import sys

ACTIVE_SERVICE = "google-colab-cli"
ACTIVE_USERNAME = "oauth_token"
SLOT_SERVICE = "dev.himalaya.colab.slot"


def _blocked_assign(*_args, **_kwargs):
    sys.stderr.write("[himalaya-proxy-guard] Blocked forbidden Client.assign during SSH proxy reconnect\n")
    sys.stderr.flush()
    os._exit(3)


def _extract_himalaya_account_id(argv):
    filtered = []
    account_id = None
    idx = 0
    while idx < len(argv):
        arg = argv[idx]
        if arg == "--himalaya-account-id":
            if idx + 1 >= len(argv):
                sys.stderr.write("[himalaya-proxy-guard] Missing value for --himalaya-account-id\n")
                sys.stderr.flush()
                os._exit(2)
            account_id = argv[idx + 1]
            idx += 2
            continue
        if arg.startswith("--himalaya-account-id="):
            account_id = arg.split("=", 1)[1]
            idx += 1
            continue
        filtered.append(arg)
        idx += 1
    return account_id, filtered


def _install_slot_keyring_shim(account_id):
    if not account_id:
        return
    try:
        import keyring as _keyring_mod
    except BaseException as exc:
        sys.stderr.write(f"[himalaya-proxy-guard] Missing keyring module for slot ({type(exc).__name__})\n")
        sys.stderr.flush()
        os._exit(3)

    orig_get = getattr(_keyring_mod, "get_password", None)
    orig_set = getattr(_keyring_mod, "set_password", None)
    orig_del = getattr(_keyring_mod, "delete_password", None)
    if not callable(orig_get):
        sys.stderr.write("[himalaya-proxy-guard] Missing keyring.get_password; refusing fail-closed\n")
        sys.stderr.flush()
        os._exit(3)

    try:
        slot_secret = orig_get(SLOT_SERVICE, account_id)
    except BaseException as exc:
        sys.stderr.write(f"[himalaya-proxy-guard] Failed reading slot keyring ({type(exc).__name__})\n")
        sys.stderr.flush()
        os._exit(3)
    if not slot_secret:
        sys.stderr.write("[himalaya-proxy-guard] Slot token missing in keyring; refusing fallback to active slot\n")
        sys.stderr.flush()
        os._exit(3)

    def _remap(service, username):
        if service == ACTIVE_SERVICE and username == ACTIVE_USERNAME:
            return SLOT_SERVICE, account_id
        return service, username

    def _patched_get(service, username, *args, **kwargs):
        mapped_service, mapped_user = _remap(service, username)
        val = orig_get(mapped_service, mapped_user, *args, **kwargs)
        if val is None and (service, username) == (ACTIVE_SERVICE, ACTIVE_USERNAME):
            raise LookupError("slot_not_found")
        return val

    def _patched_set(service, username, password, *args, **kwargs):
        if not callable(orig_set):
            raise RuntimeError("keyring.set_password unavailable")
        mapped_service, mapped_user = _remap(service, username)
        return orig_set(mapped_service, mapped_user, password, *args, **kwargs)

    def _patched_del(service, username, *args, **kwargs):
        if not callable(orig_del):
            return None
        mapped_service, mapped_user = _remap(service, username)
        return orig_del(mapped_service, mapped_user, *args, **kwargs)

    _keyring_mod.get_password = _patched_get
    if callable(orig_set):
        _keyring_mod.set_password = _patched_set
    if callable(orig_del):
        _keyring_mod.delete_password = _patched_del


def _install_websocket_origin_shim():
    try:
        import websocket as _ws_mod
    except Exception:
        return
    ws_cls = getattr(_ws_mod, "WebSocket", None)
    orig_connect = getattr(ws_cls, "connect", None) if ws_cls is not None else None
    if ws_cls is None or not callable(orig_connect):
        return
    if getattr(orig_connect, "_himalaya_origin_shim", False):
        return

    def _patched_connect(self, url, **options):
        options.setdefault("suppress_origin", True)
        return orig_connect(self, url, **options)

    _patched_connect._himalaya_origin_shim = True
    ws_cls.connect = _patched_connect


def _install_guard():
    try:
        import colab_cli.client as _client_mod
    except BaseException as exc:
        sys.stderr.write(f"[himalaya-proxy-guard] Missing colab_cli.client ({type(exc).__name__})\n")
        sys.stderr.flush()
        os._exit(3)

    client_cls = getattr(_client_mod, "Client", None)
    orig_assign = getattr(client_cls, "assign", None) if client_cls is not None else None
    if client_cls is None or not callable(orig_assign):
        sys.stderr.write("[himalaya-proxy-guard] Missing Client.assign symbol; refusing to run fail-closed\n")
        sys.stderr.flush()
        os._exit(3)

    client_cls.assign = _blocked_assign
    _install_websocket_origin_shim()


def main():
    account_id, filtered_args = _extract_himalaya_account_id(sys.argv[1:])
    _install_slot_keyring_shim(account_id)
    _install_guard()
    try:
        from colab_cli.cli import main as colab_main
    except BaseException as exc:
        sys.stderr.write(f"[himalaya-proxy-guard] Missing colab_cli.cli.main ({type(exc).__name__})\n")
        sys.stderr.flush()
        os._exit(3)

    sys.argv = ["colab"] + filtered_args
    colab_main()


if __name__ == "__main__":
    main()
"""#

    /// `drive_mount.py`: Hardened non-TTY Google Drive mount bridge for `colab_cli.commands.automation`.
    ///
    /// - Validates `automation` exports (`show_drive_auth_url`, `ColabRuntime`, `run_automation`) and
    ///   `ColabRuntime.__init__` signature (`session_name`, `kernel_id`), exiting `3` fail-closed if missing.
    /// - Disables `/dev/tty` opens and wraps `sys.stdin` so ONLY explicit `"continue"` proceeds;
    ///   `"cancel"`, EOF `""`, or unexpected input raises `_DriveMountCancelled(BaseException)` which
    ///   cannot be swallowed by `automation.py`'s `except Exception:`.
    /// - Subclasses `auto.ColabRuntime` to reuse `session.kernel_id` (preventing orphan Jupyter kernels)
    ///   and wraps `colab_request_hook` so cancellation or failed propagation immediately sends an error
    ///   `colab_reply` over `wsclient.stdin_channel.send`, preventing a 120-second single-kernel deadlock.
    public static let driveMountBridge: String = #"""
import argparse
import builtins
import inspect
import json
import os
import sys


class _DriveMountCancelled(BaseException):
    pass


def _emit_event(payload):
    sys.stdout.write("HIMALAYA_DRIVE_EVENT:" + json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def _extract_http_status(exc):
    resp = getattr(exc, "response", None)
    status = getattr(resp, "status_code", None)
    if isinstance(status, int):
        return status
    code = getattr(exc, "status_code", None)
    if isinstance(code, int):
        return code
    return None


class _CommandStdin:
    def __init__(self, inner):
        self._inner = inner

    def readline(self, *r_args, **r_kwargs):
        line = self._inner.readline(*r_args, **r_kwargs)
        if not line:
            raise _DriveMountCancelled("stdin_eof")
        cmd = line.strip().lower()
        if cmd == "continue":
            return "\n"
        if cmd == "cancel":
            raise _DriveMountCancelled("user_cancelled")
        raise _DriveMountCancelled("unexpected_stdin_command")

    def __getattr__(self, name):
        return getattr(self._inner, name)


def _validate_automation_symbols(auto_mod):
    for sym in ("show_drive_auth_url", "ColabRuntime", "run_automation"):
        obj = getattr(auto_mod, sym, None)
        if obj is None or not callable(obj):
            _emit_event({"event": "error", "error_code": "missing_automation_symbol", "error_type": "AttributeError"})
            os._exit(3)
    try:
        sig = inspect.signature(auto_mod.ColabRuntime.__init__)
    except Exception:
        _emit_event({"event": "error", "error_code": "invalid_runtime_signature", "error_type": "TypeError"})
        os._exit(3)
    params = sig.parameters
    has_varkw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
    if not has_varkw and ("session_name" not in params or "kernel_id" not in params):
        _emit_event({"event": "error", "error_code": "incompatible_runtime_signature", "error_type": "TypeError"})
        os._exit(3)


def _parse_drive_check_from_outputs(outputs):
    if not isinstance(outputs, list):
        return None
    for item in outputs:
        if not isinstance(item, dict):
            continue
        raw_chunks = []
        text = item.get("text")
        if isinstance(text, str):
            raw_chunks.append(text)
        elif isinstance(text, list):
            raw_chunks.extend(str(part) for part in text)
        data = item.get("data")
        if isinstance(data, dict):
            plain = data.get("text/plain")
            if isinstance(plain, str):
                raw_chunks.append(plain)
            elif isinstance(plain, list):
                raw_chunks.extend(str(part) for part in plain)
        joined = "".join(raw_chunks)
        for line in joined.splitlines():
            trimmed = line.strip()
            if trimmed.startswith("HIMALAYA_DRIVE_CHECK:"):
                raw_json = trimmed[len("HIMALAYA_DRIVE_CHECK:"):]
                try:
                    parsed = json.loads(raw_json)
                    if isinstance(parsed, dict) and "mounted" in parsed:
                        return parsed
                except Exception:
                    pass
    return None


def _install_slot_keyring_shim(account_id):
    if not account_id:
        return
    import keyring as _keyring_mod

    active_service = "google-colab-cli"
    active_username = "oauth_token"
    slot_service = "dev.himalaya.colab.slot"

    orig_get = getattr(_keyring_mod, "get_password", None)
    orig_set = getattr(_keyring_mod, "set_password", None)
    orig_del = getattr(_keyring_mod, "delete_password", None)
    if not callable(orig_get):
        raise RuntimeError("keyring_unavailable")

    slot_secret = orig_get(slot_service, account_id)
    if not slot_secret:
        raise LookupError("slot_not_found")

    def _remap(service, username):
        if service == active_service and username == active_username:
            return slot_service, account_id
        return service, username

    def _patched_get(service, username, *args, **kwargs):
        ms, mu = _remap(service, username)
        val = orig_get(ms, mu, *args, **kwargs)
        if val is None and (service, username) == (active_service, active_username):
            raise LookupError("slot_not_found")
        return val

    def _patched_set(service, username, password, *args, **kwargs):
        if not callable(orig_set):
            raise RuntimeError("keyring_unavailable")
        ms, mu = _remap(service, username)
        return orig_set(ms, mu, password, *args, **kwargs)

    def _patched_del(service, username, *args, **kwargs):
        if not callable(orig_del):
            return None
        ms, mu = _remap(service, username)
        return orig_del(ms, mu, *args, **kwargs)

    _keyring_mod.get_password = _patched_get
    if callable(orig_set):
        _keyring_mod.set_password = _patched_set
    if callable(orig_del):
        _keyring_mod.delete_password = _patched_del


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--config", required=True)
    parser.add_argument("-s", "--session", required=True)
    parser.add_argument("--mount-path", default="/content/drive")
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--account-id", default=None)
    try:
        args = parser.parse_args(sys.argv[1:])
    except SystemExit:
        _emit_event({"event": "error", "error_type": "ArgumentError", "http_status": None})
        sys.exit(2)

    orig_open = builtins.open
    orig_stdin = sys.stdin

    def _no_tty_open(file, *o_args, **o_kwargs):
        if isinstance(file, str) and file == "/dev/tty":
            raise OSError("tty disabled by himalaya")
        return orig_open(file, *o_args, **o_kwargs)

    builtins.open = _no_tty_open
    sys.stdin = _CommandStdin(orig_stdin)

    orig_runtime_cls = None
    auto = None
    common_mod_ref = None
    cancelled_emitted = False
    propagation_failed = False
    remote_error_ename = None
    inline_drive_check = None
    captured_ids = {"kernel_id": None, "session_id": None}

    try:
        if args.account_id:
            _install_slot_keyring_shim(args.account_id)
        import colab_cli.common as common
        import colab_cli.commands.automation as auto_mod

        common_mod_ref = common
        auto = auto_mod
        _validate_automation_symbols(auto)

        common.state.config_path = args.config
        auto.INTERACTIVE_AUTOMATION_TIMEOUT_SEC = max(5.0, float(args.timeout))

        orig_runtime_cls = auto.ColabRuntime
        orig_init_params = inspect.signature(orig_runtime_cls.__init__).parameters
        orig_has_varkw = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in orig_init_params.values())

        def _capture_runtime_ids(rt):
            kid = getattr(rt, "kernel_id", None)
            if kid:
                captured_ids["kernel_id"] = kid
            sid = getattr(rt, "session_id", None)
            if sid:
                captured_ids["session_id"] = sid

        class _GuardedColabRuntime(orig_runtime_cls):
            def __init__(self, *r_args, **r_kwargs):
                sess_name = r_kwargs.get("session_name") or args.session
                try:
                    stored_sess = common.state.store.get(sess_name)
                except Exception:
                    stored_sess = None
                if r_kwargs.get("kernel_id") is None and stored_sess is not None:
                    existing_kid = getattr(stored_sess, "kernel_id", None)
                    if existing_kid:
                        r_kwargs["kernel_id"] = existing_kid
                if (orig_has_varkw or "session_id" in orig_init_params) and r_kwargs.get("session_id") is None and stored_sess is not None:
                    existing_sid = getattr(stored_sess, "session_id", None)
                    if existing_sid:
                        r_kwargs["session_id"] = existing_sid
                if orig_has_varkw or "on_kernel_started" in orig_init_params:
                    prev_ok = r_kwargs.get("on_kernel_started")
                    def _on_k(kid):
                        if kid:
                            captured_ids["kernel_id"] = kid
                        if callable(prev_ok):
                            prev_ok(kid)
                    r_kwargs["on_kernel_started"] = _on_k
                if orig_has_varkw or "on_session_started" in orig_init_params:
                    prev_os = r_kwargs.get("on_session_started")
                    def _on_s(sid):
                        if sid:
                            captured_ids["session_id"] = sid
                        if callable(prev_os):
                            prev_os(sid)
                    r_kwargs["on_session_started"] = _on_s
                self._himalaya_wrapped_hook = None
                super().__init__(*r_args, **r_kwargs)
                _capture_runtime_ids(self)

            @property
            def colab_request_hook(self):
                return self._himalaya_wrapped_hook

            @colab_request_hook.setter
            def colab_request_hook(self, raw_hook):
                if raw_hook is None:
                    self._himalaya_wrapped_hook = None
                    return

                def _monitored_hook(deserialize_msg, wsclient):
                    nonlocal cancelled_emitted, propagation_failed
                    content = deserialize_msg.get("content", {}) if isinstance(deserialize_msg, dict) else {}
                    req_obj = content.get("request", {}) if isinstance(content, dict) else {}
                    is_drive_req = req_obj.get("authType") == "dfs_ephemeral"
                    meta = deserialize_msg.get("metadata", {}) if isinstance(deserialize_msg, dict) else {}
                    msg_id = meta.get("colab_msg_id") if isinstance(meta, dict) else None

                    reply_sent = False
                    stdin_channel = getattr(wsclient, "stdin_channel", None)
                    orig_send = getattr(stdin_channel, "send", None) if stdin_channel is not None else None

                    def _send_error_reply():
                        nonlocal reply_sent
                        if not is_drive_req or reply_sent or msg_id is None or orig_send is None:
                            return
                        session_obj = getattr(wsclient, "session", None)
                        if session_obj is None:
                            return
                        reply = session_obj.msg(
                            "input_reply",
                            {
                                "value": {
                                    "type": "colab_reply",
                                    "colab_msg_id": msg_id,
                                    "error": "Google Drive access was not given",
                                }
                            },
                        )
                        if isinstance(deserialize_msg, dict) and "header" in deserialize_msg:
                            reply["parent_header"] = deserialize_msg["header"]
                        orig_send(reply)
                        reply_sent = True

                    if stdin_channel is not None and callable(orig_send):
                        def _tracking_send(msg, *s_args, **s_kwargs):
                            nonlocal reply_sent
                            reply_sent = True
                            return orig_send(msg, *s_args, **s_kwargs)
                        stdin_channel.send = _tracking_send

                    try:
                        handled = raw_hook(deserialize_msg, wsclient)
                        if is_drive_req and handled and not reply_sent:
                            propagation_failed = True
                            _send_error_reply()
                        return handled
                    except _DriveMountCancelled:
                        _send_error_reply()
                        if not cancelled_emitted:
                            cancelled_emitted = True
                            _emit_event({"event": "cancelled"})
                        # Return True (never re-raise BaseException) so WebSocketApp connection_thread
                        # stays alive to deliver the kernel's execute_reply and unblock main thread immediately.
                        return True
                    except BaseException:
                        _send_error_reply()
                        raise
                    finally:
                        if stdin_channel is not None and callable(orig_send):
                            stdin_channel.send = orig_send

                self._himalaya_wrapped_hook = _monitored_hook

            def execute_code(self, *e_args, **e_kwargs):
                nonlocal remote_error_ename, inline_drive_check
                try:
                    outputs = super().execute_code(*e_args, **e_kwargs)
                finally:
                    _capture_runtime_ids(self)
                if not cancelled_emitted and isinstance(outputs, list):
                    parsed_check = _parse_drive_check_from_outputs(outputs)
                    if parsed_check is not None:
                        inline_drive_check = parsed_check
                    for item in outputs:
                        if isinstance(item, dict) and item.get("output_type") == "error":
                            ename = item.get("ename")
                            remote_error_ename = str(ename) if isinstance(ename, str) and ename else "RemoteMountError"
                            break
                return outputs

            def stop(self, *s_args, **s_kwargs):
                _capture_runtime_ids(self)
                return super().stop(*s_args, **s_kwargs)

        auto.ColabRuntime = _GuardedColabRuntime

        def _intercept_auth_url(uri):
            _emit_event({"event": "auth_url", "url": str(uri)})
            return False

        auto.open_url_in_browser = lambda _uri: False
        auto.show_drive_auth_url = _intercept_auth_url

        inline_verify = (
            "import json as _hj, os as _ho\n"
            f"_hm = _ho.path.normpath({args.mount_path!r})\n"
            "_hmp = _ho.environ.get('HIMALAYA_PROC_MOUNTS_PATH', '/proc/mounts')\n"
            "_hf = False\n"
            "_hmd = None\n"
            "try:\n"
            "    with open(_hmp, 'r', encoding='utf-8', errors='replace') as _fh:\n"
            "        for _ln in _fh:\n"
            "            _ps = _ln.split()\n"
            "            if len(_ps) >= 3 and _ho.path.normpath(_ps[1]) == _hm and _ps[2] == 'fuse.drive':\n"
            "                _hf = True\n"
            "                break\n"
            "    if _hf:\n"
            "        for _c in ('MyDrive', 'My Drive'):\n"
            "            _full = _ho.path.join(_hm, _c)\n"
            "            if _ho.path.isdir(_full):\n"
            "                _hmd = _full\n"
            "                break\n"
            "    _hout = {'mounted': bool(_hf and _hmd is not None), 'mount_point': _hm, 'fuse_present': _hf, 'my_drive_present': _hmd is not None, 'my_drive_path': _hmd}\n"
            "except Exception as _he:\n"
            "    _hout = {'mounted': False, 'mount_point': _hm, 'fuse_present': False, 'my_drive_present': False, 'error_type': type(_he).__name__}\n"
            "print('HIMALAYA_DRIVE_CHECK:' + _hj.dumps(_hout, separators=(',', ':')))\n"
        )
        code = f"from google.colab import drive\ndrive.mount({args.mount_path!r})\n" + inline_verify
        auto.run_automation(
            args.session,
            "drivemount",
            code,
            allow_stdin=True,
            path=args.mount_path,
            timeout=auto.INTERACTIVE_AUTOMATION_TIMEOUT_SEC,
        )
        if cancelled_emitted:
            sys.exit(4)
        if propagation_failed:
            _emit_event({"event": "error", "error_code": "drive_propagation_failed", "error_type": "RuntimeError", "http_status": None})
            sys.exit(1)
        if remote_error_ename:
            _emit_event({"event": "error", "error_code": "remote_mount_error", "error_type": remote_error_ename, "http_status": None})
            sys.exit(1)
        completed_payload = {"event": "completed", "mount_path": args.mount_path}
        if inline_drive_check is not None:
            completed_payload["drive_check"] = inline_drive_check
        _emit_event(completed_payload)
    except _DriveMountCancelled:
        if not cancelled_emitted:
            _emit_event({"event": "cancelled"})
        sys.exit(4)
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 1
        if code != 0 and not cancelled_emitted and not propagation_failed and not remote_error_ename:
            _emit_event({"event": "error", "error_type": "SystemExit", "http_status": None})
        sys.exit(code)
    except Exception as exc:
        err_msg = str(exc)
        err_payload = {
            "event": "error",
            "error_type": type(exc).__name__,
            "http_status": _extract_http_status(exc),
        }
        if err_msg in ("slot_not_found", "keyring_unavailable"):
            err_payload["error_code"] = err_msg
        _emit_event(err_payload)
        sys.exit(1)
    finally:
        if common_mod_ref is not None and (captured_ids["kernel_id"] or captured_ids["session_id"]):
            try:
                persisted = common_mod_ref.state.store.get(args.session)
                if persisted is not None:
                    updated = False
                    if captured_ids["kernel_id"] and not getattr(persisted, "kernel_id", None):
                        persisted.kernel_id = captured_ids["kernel_id"]
                        updated = True
                    if captured_ids["session_id"] and not getattr(persisted, "session_id", None):
                        persisted.session_id = captured_ids["session_id"]
                        updated = True
                    if updated:
                        common_mod_ref.state.store.add(persisted)
            except Exception:
                pass
        if auto is not None and orig_runtime_cls is not None:
            auto.ColabRuntime = orig_runtime_cls
        builtins.open = orig_open
        sys.stdin = orig_stdin


if __name__ == "__main__":
    main()
"""#

    /// Remote VM verification snippet executed independently via `colab exec` after `drive_mount.py`
    /// to prove `/proc/mounts` contains a live `fuse.drive` mount at `mountPoint` AND that a real
    /// `MyDrive` or `My Drive` directory exists inside it (anti-vacuous-truth against Colab's 120s
    /// unauthorized empty `fuse.drive` fallback).
    public static func verifyFuseDriveMountScript(mountPoint: String = "/content/drive") -> String {
        let normalized = mountPoint
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        return """
        import json, os, sys

        expected_mount = os.path.normpath("\(normalized)")
        mounts_path = os.environ.get("HIMALAYA_PROC_MOUNTS_PATH", "/proc/mounts")
        fuse_present = False
        my_drive_path = None
        try:
            with open(mounts_path, "r", encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    parts = line.split()
                    if len(parts) >= 3 and os.path.normpath(parts[1]) == expected_mount and parts[2] == "fuse.drive":
                        fuse_present = True
                        break
            if fuse_present:
                for candidate in ("MyDrive", "My Drive"):
                    full = os.path.join(expected_mount, candidate)
                    if os.path.isdir(full):
                        my_drive_path = full
                        break
        except Exception as exc:
            sys.stdout.write(
                "HIMALAYA_DRIVE_CHECK:" + json.dumps({"mounted": False, "fuse_present": False, "my_drive_present": False, "error_type": type(exc).__name__}, separators=(",", ":")) + "\\n"
            )
            sys.stdout.flush()
            sys.exit(1)

        mounted = bool(fuse_present and my_drive_path is not None)
        sys.stdout.write(
            "HIMALAYA_DRIVE_CHECK:" + json.dumps({
                "mounted": mounted,
                "mount_point": expected_mount,
                "fuse_present": fuse_present,
                "my_drive_present": my_drive_path is not None,
                "my_drive_path": my_drive_path,
            }, separators=(",", ":")) + "\\n"
        )
        sys.stdout.flush()
        sys.exit(0 if mounted else 1)
        """
    }

    /// Default remote VM `fuse.drive` + `MyDrive` verification script targeting `/content/drive`.
    public static let verifyFuseDriveMount: String = verifyFuseDriveMountScript(mountPoint: "/content/drive")

    /// Direct `Client.unassign(endpoint)` bridge for unnamed `[?]` and cross-account Colab instances:
    /// - Strictly validates `endpoint` against `^[A-Za-z0-9._:-]{1,256}$` (rejecting `/`, `..`, `?`).
    /// - When `--account-id <id>` is provided, builds an isolated `AuthorizedSession` directly from
    ///   `SLOT_SERVICE` without switching the global active Keyring slot or triggering interactive OAuth.
    /// - Cleans matching `--config` local `StateStore` entries even when the backend returns HTTP 404.
    /// - Verifies absence via `Client.list_assignments()` unless `--skip-verify` is passed.
    public static let unassignEndpointBridge: String = #"""
import argparse
import json
import re
import sys
import threading
import time

SLOT_SERVICE = "dev.himalaya.colab.slot"
ENDPOINT_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{1,254}[A-Za-z0-9]$")


def _is_valid_endpoint(ep):
    if not ENDPOINT_RE.match(ep) or ".." in ep or ep.isdigit():
        return False
    return any(ch in "-_:" or ch.isdigit() for ch in ep)


def _emit(payload, exit_code=0):
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()
    sys.exit(exit_code)


def _extract_http_status(exc):
    resp = getattr(exc, "response", None)
    status = getattr(resp, "status_code", None)
    if isinstance(status, int):
        return status
    code = getattr(exc, "status_code", None)
    if isinstance(code, int):
        return code
    return None


def _run_with_timeout(timeout_sec, fn, *args, **kwargs):
    result_box = {"done": False, "value": None, "exc": None}

    def _worker():
        try:
            result_box["value"] = fn(*args, **kwargs)
        except BaseException as exc:
            result_box["exc"] = exc
        finally:
            result_box["done"] = True

    t = threading.Thread(target=_worker, daemon=True)
    t.start()
    t.join(timeout=max(0.1, float(timeout_sec)))
    if not result_box["done"]:
        raise TimeoutError()
    if result_box["exc"] is not None:
        raise result_box["exc"]
    return result_box["value"]


def _build_slot_client(account_id, timeout_sec):
    import keyring
    from colab_cli.client import Client, Prod

    raw_slot = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, account_id)
    if not raw_slot:
        raise LookupError("slot_not_found")
    info = json.loads(raw_slot)
    if not isinstance(info, dict):
        raise ValueError("invalid_slot_payload")

    try:
        from google.oauth2.credentials import Credentials
        from google.auth.transport.requests import AuthorizedSession, Request
    except ImportError:
        from colab_cli.auth import Credentials, Request
        from colab_cli.auth import requests as google_requests
        AuthorizedSession = google_requests.AuthorizedSession

    creds = Credentials.from_authorized_user_info(info)
    if getattr(creds, "expired", False) and getattr(creds, "refresh_token", None):
        creds.refresh(Request())
        to_json = getattr(creds, "to_json", None)
        if callable(to_json):
            try:
                _run_with_timeout(timeout_sec, keyring.set_password, SLOT_SERVICE, account_id, to_json())
            except Exception:
                pass
    session = AuthorizedSession(creds)
    return Client(Prod(), session)


def _prune_local_store(common_mod, endpoint):
    local_sessions = common_mod.state.store.list() or {}
    pruned = 0
    for name, session in list(local_sessions.items()):
        if getattr(session, "endpoint", None) == endpoint:
            common_mod.state.store.remove(name)
            pruned += 1
    return pruned


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--config", required=True)
    parser.add_argument("--endpoint", required=True)
    parser.add_argument("--account-id", default=None)
    parser.add_argument("--timeout", type=float, default=10.0)
    parser.add_argument("--skip-verify", action="store_true")
    parser.add_argument("--skip-unassign", action="store_true")
    parser.add_argument("--verify-timeout", type=float, default=0.0)
    parser.add_argument("--verify-poll-interval", type=float, default=0.25)
    try:
        args = parser.parse_args(sys.argv[1:])
    except SystemExit:
        _emit({"ok": False, "error_code": "invalid_arguments", "error_type": "ArgumentError", "http_status": None}, exit_code=2)

    if not _is_valid_endpoint(args.endpoint):
        _emit({
            "ok": False,
            "error_code": "invalid_endpoint",
            "error_type": "ValueError",
            "http_status": None,
        }, exit_code=2)

    try:
        import colab_cli.common as common

        common.state.config_path = args.config
        client = _build_slot_client(args.account_id, args.timeout) if args.account_id else common.state.client

        already_gone = False
        if not args.skip_unassign:
            try:
                client.unassign(args.endpoint)
            except Exception as unassign_exc:
                if _extract_http_status(unassign_exc) == 404:
                    already_gone = True
                else:
                    raise

        pruned_local = _prune_local_store(common, args.endpoint)

        verified_absent = False
        attempts = 0
        if not args.skip_verify:
            verify_budget = max(0.0, float(args.verify_timeout))
            delay = max(0.05, float(args.verify_poll_interval))
            deadline = time.monotonic() + verify_budget
            while True:
                attempts += 1
                remaining = client.list_assignments() or []
                remaining_endpoints = {getattr(a, "endpoint", None) for a in remaining}
                if args.endpoint not in remaining_endpoints:
                    verified_absent = True
                    break
                now = time.monotonic()
                if verify_budget <= 0.0 or now >= deadline:
                    break
                sleep_for = min(delay, max(0.0, deadline - now))
                if sleep_for > 0:
                    time.sleep(sleep_for)
                delay = min(2.0, delay * 1.5)

        _emit({
            "ok": True,
            "endpoint": args.endpoint,
            "already_gone": already_gone,
            "pruned_local": pruned_local,
            "verified_absent": verified_absent,
            "attempts": attempts,
            "http_status": 404 if already_gone else None,
        }, exit_code=0)
    except TimeoutError:
        _emit({
            "ok": False,
            "endpoint": args.endpoint,
            "verified_absent": False,
            "error_code": "keyring_timeout",
            "error_type": "TimeoutError",
            "http_status": None,
        }, exit_code=1)
    except Exception as exc:
        err_code = str(exc) if str(exc) in ("slot_not_found", "invalid_slot_payload") else None
        payload = {
            "ok": False,
            "endpoint": args.endpoint,
            "verified_absent": False,
            "error_type": type(exc).__name__,
            "http_status": _extract_http_status(exc),
        }
        if err_code is not None:
            payload["error_code"] = err_code
        _emit(payload, exit_code=1)


if __name__ == "__main__":
    main()
"""#

    /// Builds a remote VM Python snippet that stops a managed workload (e.g. `llama-server` or
    /// `cloudflared`) strictly via its PID file and `os.kill(pid, signal.SIGTERM)` with bounded
    /// `SIGKILL` escalation. Never invokes indiscriminate process killers and embeds zero IPs.
    public static func remoteStopByPidFileScript(
        pidFilePath: String,
        graceSeconds: Double = 3.0
    ) -> String {
        let clampedGrace = min(max(graceSeconds, 0.2), 15.0)
        let escapedPath = pidFilePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        return """
        import json, os, signal, sys, time
        pid_path = "\(escapedPath)"
        if not os.path.isfile(pid_path):
            sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps({"stopped": True, "reason": "pid_file_absent"}) + "\\n")
            sys.stdout.flush()
            sys.exit(0)
        try:
            with open(pid_path, "r", encoding="utf-8") as fh:
                pid = int(fh.read().strip())
        except Exception as exc:
            sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps({"stopped": False, "error_type": type(exc).__name__}) + "\\n")
            sys.stdout.flush()
            sys.exit(1)
        if pid <= 1:
            sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps({"stopped": False, "error_type": "ValueError"}) + "\\n")
            sys.stdout.flush()
            sys.exit(1)
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            try:
                os.remove(pid_path)
            except OSError:
                pass
            sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps({"stopped": True, "reason": "already_exited"}) + "\\n")
            sys.stdout.flush()
            sys.exit(0)
        deadline = time.monotonic() + \(String(format: "%.2f", clampedGrace))
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.1)
        else:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        try:
            os.remove(pid_path)
        except OSError:
            pass
        sys.stdout.write("HIMALAYA_PID_STOP:" + json.dumps({"stopped": True, "pid": pid}) + "\\n")
        sys.stdout.flush()
        """
    }

    /// Builds a remote VM prelude snippet that immediately pops sensitive environment variables
    /// from `os.environ` into `_himalaya_env` and optionally injects Base64-encoded secrets via a
    /// short-lived local dictionary that is immediately `del`'d (never placed on `colab exec` argv
    /// or retained in remote `os.environ`).
    public static func remotePopSensitiveEnvPrelude(
        keys: [String] = ["HF_TOKEN", "CF_TUNNEL_TOKEN"],
        injectedEnv: [String: String] = [:]
    ) -> String {
        var sanitizedInjected: [String: String] = [:]
        for (rawKey, rawValue) in injectedEnv {
            let safeKey = rawKey
                .replacingOccurrences(of: "\\", with: "")
                .replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
            guard !safeKey.isEmpty, !rawValue.isEmpty else { continue }
            sanitizedInjected[safeKey] = rawValue
        }

        var orderedKeys: [String] = []
        var seenKeys = Set<String>()
        for rawKey in keys + sanitizedInjected.keys.sorted() {
            let safeKey = rawKey
                .replacingOccurrences(of: "\\", with: "")
                .replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
            guard !safeKey.isEmpty, seenKeys.insert(safeKey).inserted else { continue }
            orderedKeys.append(safeKey)
        }

        var lines: [String] = [
            "import base64",
            "import os",
            "_himalaya_env = {}"
        ]
        for safeKey in orderedKeys {
            lines.append("_himalaya_env[\"\(safeKey)\"] = os.environ.pop(\"\(safeKey)\", None)")
        }

        let encodedPairs: [(key: String, b64: String)] = orderedKeys.compactMap { safeKey in
            guard let rawValue = sanitizedInjected[safeKey], !rawValue.isEmpty else { return nil }
            return (safeKey, Data(rawValue.utf8).base64EncodedString())
        }
        if !encodedPairs.isEmpty {
            let entries = encodedPairs
                .map { "\"\($0.key)\": \"\($0.b64)\"" }
                .joined(separator: ", ")
            lines.append("_himalaya_b64 = {\(entries)}")
            lines.append("_himalaya_env.update({_k: base64.b64decode(_v).decode(\"utf-8\") for _k, _v in _himalaya_b64.items() if _v})")
            lines.append("del _himalaya_b64")
        }
        return lines.joined(separator: "\n")
    }

    /// Minimal Python heartbeat payload executed inside the Colab Jupyter kernel every ~8 minutes
    /// to prevent Colab from reclaiming active GPU sessions due to kernel inactivity.
    /// Intentionally does NOT touch `/tmp/himalaya-watchdog.heartbeat` so the remote idle-shutdown
    /// cost guard remains orthogonal and unaffected.
    public static let kernelHeartbeatPayload: String = "print('HIMALAYA_KERNEL_HEARTBEAT_OK')\n"

    /// Remote Python 3 stdlib incremental artifact streamer executed over `proxy_guard.py`-wrapped SSH.
    ///
    /// Reads a JSON sync specification from stdin:
    /// `{"root": str, "known": {relPath: [size, mtimeInt]}, "exclude_dirs": [str], "exclude_suffixes": [str], "max_file_bytes": int, "min_age_seconds": float}`
    /// Emits line-delimited protocol frames on stdout:
    /// - `HIMALAYA_SYNC_BEGIN:{...}`
    /// - `HIMALAYA_SYNC_CHUNK:<base64>`
    /// - `HIMALAYA_SYNC_END:{...}` or `HIMALAYA_SYNC_ABORT:{...}`
    /// - `HIMALAYA_SYNC_SUMMARY:{...}`
    /// Strictly skips symlinks, path-traversal segments, files younger than `min_age_seconds`, and oversize files.
    public static let remoteArtifactSyncScript: String = #"""
import base64
import hashlib
import json
import os
import stat
import sys
import time

CHUNK_SIZE = 49152
DEFAULT_EXCLUDE_SUFFIXES = (
    ".tmp",
    ".part",
    ".crdownload",
    ".swp",
    ".swo",
    ".lock",
    ".ds_store",
)


def _emit(prefix, payload):
    if isinstance(payload, str):
        sys.stdout.write(prefix + payload + "\n")
    else:
        sys.stdout.write(prefix + json.dumps(payload, separators=(",", ":"), ensure_ascii=True) + "\n")
    sys.stdout.flush()


def _is_safe_relpath(rel):
    if not rel or rel.startswith("/") or rel.startswith("\\"):
        return False
    parts = rel.split("/")
    for part in parts:
        if not part or part in (".", ".."):
            return False
        if any(ord(ch) < 32 or ord(ch) == 127 for ch in part):
            return False
    return True


def main():
    raw_in = sys.stdin.read()
    try:
        cfg = json.loads(raw_in or "{}")
    except Exception as exc:
        _emit("HIMALAYA_SYNC_SUMMARY:", {"ok": False, "error": f"invalid_manifest:{type(exc).__name__}"})
        return 2

    root = str(cfg.get("root") or "").strip()
    if not root or not os.path.isabs(root):
        _emit("HIMALAYA_SYNC_SUMMARY:", {"ok": False, "error": "invalid_root"})
        return 2

    if not os.path.isdir(root) or os.path.islink(root):
        _emit(
            "HIMALAYA_SYNC_SUMMARY:",
            {
                "ok": True,
                "missing_root": True,
                "scanned": 0,
                "sent": 0,
                "skipped": 0,
                "skipped_active": 0,
                "skipped_oversize": 0,
                "bytes": 0,
            },
        )
        return 0

    known = cfg.get("known")
    if not isinstance(known, dict):
        known = {}

    exclude_dirs = set(str(x) for x in (cfg.get("exclude_dirs") or []) if isinstance(x, str))
    raw_suffixes = cfg.get("exclude_suffixes")
    if isinstance(raw_suffixes, list) and raw_suffixes:
        exclude_suffixes = tuple(str(x).lower() for x in raw_suffixes if isinstance(x, str) and x)
    else:
        exclude_suffixes = DEFAULT_EXCLUDE_SUFFIXES

    max_file_bytes = int(cfg.get("max_file_bytes") or 2147483648)
    min_age_seconds = float(cfg.get("min_age_seconds") if cfg.get("min_age_seconds") is not None else 2.0)

    scanned = 0
    sent = 0
    skipped = 0
    skipped_active = 0
    skipped_oversize = 0
    total_bytes = 0
    now = time.time()

    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        kept_dirs = []
        for d in sorted(dirnames):
            if d in exclude_dirs or d.startswith(".himalaya-sync-"):
                continue
            full_dir = os.path.join(dirpath, d)
            try:
                if os.path.islink(full_dir):
                    continue
            except OSError:
                continue
            kept_dirs.append(d)
        dirnames[:] = kept_dirs

        for fname in sorted(filenames):
            lower_name = fname.lower()
            if fname.startswith(".himalaya-sync-") or lower_name.endswith(exclude_suffixes):
                continue
            full_path = os.path.join(dirpath, fname)
            try:
                st = os.lstat(full_path)
            except OSError:
                continue
            if not stat.S_ISREG(st.st_mode):
                continue

            rel_raw = os.path.relpath(full_path, root)
            rel = rel_raw.replace(os.sep, "/")
            if not _is_safe_relpath(rel):
                continue

            scanned += 1
            size = int(st.st_size)
            mtime_int = int(st.st_mtime)

            if min_age_seconds > 0.0 and (now - st.st_mtime) < min_age_seconds:
                skipped_active += 1
                continue
            if size > max_file_bytes:
                skipped_oversize += 1
                continue

            prev = known.get(rel)
            if isinstance(prev, list) and len(prev) == 2 and prev[0] == size and prev[1] == mtime_int:
                skipped += 1
                continue

            began = False
            try:
                with open(full_path, "rb") as fh:
                    _emit("HIMALAYA_SYNC_BEGIN:", {"path": rel, "size": size, "mtime": mtime_int})
                    began = True
                    hasher = hashlib.sha256()
                    sent_len = 0
                    while True:
                        chunk = fh.read(CHUNK_SIZE)
                        if not chunk:
                            break
                        hasher.update(chunk)
                        sent_len += len(chunk)
                        _emit("HIMALAYA_SYNC_CHUNK:", base64.b64encode(chunk).decode("ascii"))
                    _emit("HIMALAYA_SYNC_END:", {"path": rel, "bytes": sent_len, "sha256": hasher.hexdigest()})
                    sent += 1
                    total_bytes += sent_len
            except OSError as exc:
                if began:
                    _emit("HIMALAYA_SYNC_ABORT:", {"path": rel, "error": type(exc).__name__})
                continue

    _emit(
        "HIMALAYA_SYNC_SUMMARY:",
        {
            "ok": True,
            "missing_root": False,
            "scanned": scanned,
            "sent": sent,
            "skipped": skipped,
            "skipped_active": skipped_active,
            "skipped_oversize": skipped_oversize,
            "bytes": total_bytes,
        },
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
"""#

    /// Persistent line-delimited JSON stdin/stdout worker running inside `colab`'s owning Python venv (`cliPython`).
    ///
    /// Design & safety invariants:
    /// - Reuses in-memory `colab_cli.client.Client` and OAuth `AuthorizedSession` (Keep-Alive TLS/SOCKS5 pool).
    /// - Never imports `colab_cli.cli` or `colab_cli.auto_update` (zero daily PyPI checks).
    /// - Forces `COLAB_CLI_ASSIGN_RETRIES=0` single-shot semantics on every `assign` call.
    /// - Persists session state via `colab_cli.state.StateStore` & `SessionState` (`colab_cli/state.py`)
    ///   on both successful `assign` and ghost-session claim so `colab exec`/`stop`/`proxy_guard.py` stay synchronized.
    /// - Emits ONLY allowlisted error codes, numeric `status_code`, `retry_after_seconds`, and `type(exc).__name__` — NEVER raw `str(exc)` or response bodies.
    public static let colabAssignWorker: String = #"""
import argparse
import email.utils
import json
import math
import os
import sys
import threading
import time
import uuid

ACTIVE_SERVICE = "google-colab-cli"
ACTIVE_USERNAME = "oauth_token"
SLOT_SERVICE = "dev.himalaya.colab.slot"

_KNOWN_BODY_CODE_MARKERS = (
    ("QUOTA_EXCEEDED", ("quota_exceeded", "quota exceeded")),
    ("DENYLISTED", ("denylisted", "denylist")),
    ("TooManyAssignments", ("toomanyassignments", "too many assignments", "too_many_assignments")),
    ("PreconditionFailed", ("preconditionfailed", "failed_precondition", "precondition failed")),
    ("INVALID_ARGUMENT", ("invalid_argument", "backend rejected accelerator")),
    ("UNAUTHENTICATED", ("unauthenticated", "invalid_grant", "unauthorized")),
    ("RATE_LIMIT_EXCEEDED", ("rate_limit_exceeded", "resource_exhausted", "too many requests")),
)


def _emit(payload):
    sys.stdout.write(json.dumps(payload, separators=(",", ":"), ensure_ascii=True) + "\n")
    sys.stdout.flush()


def _run_with_timeout(timeout_sec, fn, *args, **kwargs):
    result_box = {"done": False, "value": None, "exc": None}

    def _worker():
        try:
            result_box["value"] = fn(*args, **kwargs)
        except BaseException as exc:
            result_box["exc"] = exc
        finally:
            result_box["done"] = True

    t = threading.Thread(target=_worker, daemon=True)
    t.start()
    t.join(timeout=max(0.1, float(timeout_sec)))
    if not result_box["done"]:
        raise TimeoutError()
    if result_box["exc"] is not None:
        raise result_box["exc"]
    return result_box["value"]


def _extract_http_status(exc):
    resp = getattr(exc, "response", None)
    status = getattr(resp, "status_code", None)
    if isinstance(status, int):
        return status
    code = getattr(exc, "status_code", None)
    if isinstance(code, int):
        return code
    return None


def _parse_retry_after(exc):
    resp = getattr(exc, "response", None)
    headers = getattr(resp, "headers", None) if resp is not None else None
    if not headers:
        return None
    raw = None
    if hasattr(headers, "get"):
        raw = headers.get("Retry-After") or headers.get("retry-after")
    if not raw:
        return None
    text = str(raw).strip()
    if not text:
        return None
    try:
        secs = float(text)
        if math.isfinite(secs) and secs >= 0:
            return int(math.ceil(secs))
    except ValueError:
        pass
    try:
        dt = email.utils.parsedate_to_datetime(text)
        if dt is not None:
            delta = dt.timestamp() - time.time()
            return max(0, int(math.ceil(delta)))
    except Exception:
        pass
    return None


def _extract_body_codes(exc):
    chunks = []
    body = getattr(exc, "response_body", None)
    if isinstance(body, str) and body:
        chunks.append(body)
    resp = getattr(exc, "response", None)
    resp_text = getattr(resp, "text", None) if resp is not None else None
    if isinstance(resp_text, str) and resp_text:
        chunks.append(resp_text)
    if not chunks and type(exc).__name__ == "TooManyAssignmentsError":
        return ["TooManyAssignments"]
    combined = "\n".join(chunks).lower()
    if not combined:
        return []
    found = []
    for canonical, needles in _KNOWN_BODY_CODE_MARKERS:
        if any(needle in combined for needle in needles):
            found.append(canonical)
    return found


def _is_proxy_or_network_error(exc):
    cls_names = {c.__name__ for c in type(exc).__mro__}
    markers = {
        "ProxyError",
        "ConnectionError",
        "ConnectTimeout",
        "SSLError",
        "NewConnectionError",
        "NameResolutionError",
        "MaxRetryError",
        "TransportError",
        "RequestException",
    }
    if "ReadTimeout" in cls_names:
        return False
    return bool(cls_names & markers)


def _is_read_timeout_error(exc):
    cls_names = {c.__name__ for c in type(exc).__mro__}
    return ("ReadTimeout" in cls_names) or isinstance(exc, TimeoutError)


def _install_slot_keyring_shim(account_id, timeout_sec):
    if not account_id:
        return None
    import keyring as _keyring_mod

    orig_get = getattr(_keyring_mod, "get_password", None)
    orig_set = getattr(_keyring_mod, "set_password", None)
    orig_del = getattr(_keyring_mod, "delete_password", None)
    if not callable(orig_get):
        raise RuntimeError("keyring_unavailable")

    slot_secret = _run_with_timeout(timeout_sec, orig_get, SLOT_SERVICE, account_id)
    if not slot_secret:
        raise LookupError("slot_not_found")

    def _remap(service, username):
        if service == ACTIVE_SERVICE and username == ACTIVE_USERNAME:
            return SLOT_SERVICE, account_id
        return service, username

    def _patched_get(service, username, *args, **kwargs):
        ms, mu = _remap(service, username)
        val = orig_get(ms, mu, *args, **kwargs)
        if val is None and (service, username) == (ACTIVE_SERVICE, ACTIVE_USERNAME):
            raise LookupError("slot_not_found")
        return val

    def _patched_set(service, username, password, *args, **kwargs):
        if not callable(orig_set):
            raise RuntimeError("keyring.set_password unavailable")
        ms, mu = _remap(service, username)
        return orig_set(ms, mu, password, *args, **kwargs)

    def _patched_del(service, username, *args, **kwargs):
        if not callable(orig_del):
            return None
        ms, mu = _remap(service, username)
        return orig_del(ms, mu, *args, **kwargs)

    _keyring_mod.get_password = _patched_get
    if callable(orig_set):
        _keyring_mod.set_password = _patched_set
    if callable(orig_del):
        _keyring_mod.delete_password = _patched_del
    return orig_set


def _build_client_and_creds(account_id, timeout_sec, config_path):
    from colab_cli.client import Client, Prod

    if account_id:
        import keyring

        raw_slot = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, account_id)
        if not raw_slot:
            raise LookupError("slot_not_found")
        info = json.loads(raw_slot)
        if not isinstance(info, dict):
            raise ValueError("invalid_slot_payload")

        try:
            from google.oauth2.credentials import Credentials
            from google.auth.transport.requests import AuthorizedSession, Request
        except ImportError:
            from colab_cli.auth import Credentials, Request
            from colab_cli.auth import requests as google_requests
            AuthorizedSession = google_requests.AuthorizedSession

        creds = Credentials.from_authorized_user_info(info)
        if getattr(creds, "expired", False) and getattr(creds, "refresh_token", None):
            creds.refresh(Request())
            to_json = getattr(creds, "to_json", None)
            if callable(to_json):
                try:
                    _run_with_timeout(timeout_sec, keyring.set_password, SLOT_SERVICE, account_id, to_json())
                except Exception:
                    pass
        session = AuthorizedSession(creds)
        return Client(Prod(), session), creds

    import colab_cli.common as common
    common.state.config_path = config_path
    client = common.state.client
    creds = getattr(getattr(client, "session", None), "credentials", None)
    return client, creds


def _sync_refreshed_creds_if_needed(account_id, creds, last_token_box, timeout_sec):
    if not account_id or creds is None:
        return
    cur_token = getattr(creds, "token", None)
    if not cur_token or cur_token == last_token_box[0]:
        return
    last_token_box[0] = cur_token
    to_json = getattr(creds, "to_json", None)
    if not callable(to_json):
        return
    try:
        import keyring
        _run_with_timeout(timeout_sec, keyring.set_password, SLOT_SERVICE, account_id, to_json())
    except Exception:
        pass


def _enum_name_or_value(val, prefer_name=False):
    if val is None:
        return None
    if prefer_name and hasattr(val, "name"):
        return str(val.name)
    if hasattr(val, "value"):
        return str(val.value)
    return str(val)


def _persist_session(store, SessionState, Shape, session_name, endpoint, token, url, expires_at, variant_str, accel_str, machine_shape_str):
    state_obj = SessionState(
        name=session_name,
        token=token or "",
        url=url or "",
        endpoint=endpoint,
        token_expires_at=expires_at,
        variant=variant_str or "GPU",
        accelerator=accel_str or "NONE",
        machine_shape=machine_shape_str or Shape.STANDARD.name,
    )
    store.add(state_obj)
    return state_obj


def _error_payload(req_id, cmd, exc):
    status_code = _extract_http_status(exc)
    retry_after = _parse_retry_after(exc)
    body_codes = _extract_body_codes(exc)
    err_type = type(exc).__name__
    err_code = None

    if err_type == "TooManyAssignmentsError":
        status_code = 412
        if "TooManyAssignments" not in body_codes:
            body_codes.append("TooManyAssignments")
    elif err_type == "RefreshError" or status_code == 401 or "UNAUTHENTICATED" in body_codes:
        err_code = "oauth_authorization_required"
        if status_code is None:
            status_code = 401
    elif err_type in ("LookupError",) or str(exc) == "slot_not_found":
        err_code = "slot_not_found"
    elif isinstance(exc, TimeoutError) and str(exc) == "":
        err_code = "keyring_timeout"

    is_read_timeout = _is_read_timeout_error(exc) and err_code != "keyring_timeout"
    is_proxy_error = (not is_read_timeout) and (status_code is None) and _is_proxy_or_network_error(exc)

    payload = {
        "id": req_id,
        "ok": False,
        "cmd": cmd,
        "error_type": err_type,
        "status_code": status_code,
        "retry_after_seconds": retry_after,
        "body_codes": body_codes,
        "is_read_timeout": is_read_timeout,
        "is_proxy_error": is_proxy_error,
    }
    if err_code is not None:
        payload["error_code"] = err_code
    return payload


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--config", required=True)
    parser.add_argument("--account-id", default=None)
    parser.add_argument("--timeout", type=float, default=10.0)
    try:
        args = parser.parse_args(sys.argv[1:])
    except SystemExit:
        _emit({"event": "ready", "ok": False, "error_code": "invalid_arguments", "error_type": "ArgumentError"})
        return 2

    os.environ["COLAB_CLI_ASSIGN_RETRIES"] = "0"
    if not os.environ.get("COLAB_CLI_REQUEST_TIMEOUT"):
        os.environ["COLAB_CLI_REQUEST_TIMEOUT"] = "50"

    try:
        from colab_cli.client import (
            Accelerator,
            PostAssignmentResponse,
            Shape,
            Variant,
            resolve_assign_shape,
        )
        from colab_cli.state import SessionState, StateStore
    except Exception as exc:
        _emit({
            "event": "ready",
            "ok": False,
            "error_code": "worker_import_error",
            "error_type": type(exc).__name__,
        })
        return 0

    try:
        if args.account_id:
            _install_slot_keyring_shim(args.account_id, args.timeout)
        store = StateStore(args.config)
        client, creds = _build_client_and_creds(args.account_id, args.timeout, args.config)
    except TimeoutError:
        _emit({"event": "ready", "ok": False, "error_code": "keyring_timeout", "error_type": "TimeoutError"})
        return 1
    except Exception as exc:
        err_type = type(exc).__name__
        err_code = None
        http_status = _extract_http_status(exc)
        if isinstance(exc, LookupError) or "slot_not_found" in str(exc):
            err_code = "slot_not_found"
        elif err_type == "RefreshError" or http_status == 401:
            err_code = "oauth_authorization_required"
        elif "keyring_unavailable" in str(exc):
            err_code = "keyring_unavailable"
        payload = {
            "event": "ready",
            "ok": False,
            "error_type": err_type,
            "status_code": http_status,
        }
        if err_code is not None:
            payload["error_code"] = err_code
        _emit(payload)
        return 1

    last_token_box = [getattr(creds, "token", None) if creds is not None else None]
    supports_nbh_reconcile = callable(getattr(client, "_get_assignment", None))
    _emit({"event": "ready", "ok": True, "supports_nbh_reconcile": supports_nbh_reconcile})

    while True:
        raw_line = sys.stdin.readline()
        if not raw_line:
            break
        line = raw_line.strip()
        if not line:
            continue
        req_id = None
        cmd = None
        try:
            req = json.loads(line)
            if not isinstance(req, dict):
                raise ValueError("invalid_request")
            req_id = req.get("id")
            cmd = req.get("cmd")

            if cmd == "ping":
                _emit({"id": req_id, "ok": True, "cmd": "ping"})
                continue

            if cmd == "quit":
                _emit({"id": req_id, "ok": True, "cmd": "quit"})
                break

            if cmd == "assign":
                os.environ["COLAB_CLI_ASSIGN_RETRIES"] = "0"
                req_timeout = req.get("request_timeout_sec")
                if isinstance(req_timeout, (int, float)) and req_timeout > 0:
                    os.environ["COLAB_CLI_REQUEST_TIMEOUT"] = str(float(req_timeout))

                session_name = str(req.get("session_name") or "").strip()
                if not session_name:
                    raise ValueError("missing_session_name")

                accel_raw = str(req.get("accelerator") or "T4").upper()
                variant_raw = str(req.get("variant") or "GPU").upper()
                high_mem = bool(req.get("high_mem", False))
                raw_nbh = req.get("notebook_hash")
                nbh_uuid = uuid.UUID(str(raw_nbh)) if raw_nbh else uuid.uuid4()

                accelerator = Accelerator(accel_raw)
                variant = Variant(variant_raw)
                shape = resolve_assign_shape(accelerator, high_mem=high_mem)

                res = client.assign(
                    nbh_uuid,
                    variant=variant,
                    accelerator=accelerator,
                    shape=shape,
                )
                _sync_refreshed_creds_if_needed(args.account_id, creds, last_token_box, args.timeout)

                rpi = getattr(res, "runtime_proxy_info", None)
                if isinstance(res, PostAssignmentResponse) or rpi is not None:
                    token = getattr(rpi, "token", "") if rpi is not None else ""
                    url = getattr(rpi, "url", "") if rpi is not None else ""
                    expires_at = rpi.expires_at() if (rpi is not None and callable(getattr(rpi, "expires_at", None))) else None
                    endpoint = res.endpoint
                    resp_variant = _enum_name_or_value(getattr(res, "variant", None), prefer_name=True) or variant.value
                    resp_accel = _enum_name_or_value(getattr(res, "accelerator", None)) or accelerator.value
                else:
                    token = getattr(res, "runtime_proxy_token", "") or ""
                    url = ""
                    expires_at = None
                    endpoint = res.endpoint
                    resp_variant = variant.value
                    resp_accel = accelerator.value

                machine_shape = Shape.HIGH_RAM.name if shape == Shape.HIGH_RAM else Shape.STANDARD.name
                should_persist = bool(req.get("persist", True))
                if should_persist:
                    _persist_session(
                        store,
                        SessionState,
                        Shape,
                        session_name=session_name,
                        endpoint=endpoint,
                        token=token,
                        url=url,
                        expires_at=expires_at,
                        variant_str=resp_variant,
                        accel_str=resp_accel,
                        machine_shape_str=machine_shape,
                    )
                _emit({
                    "id": req_id,
                    "ok": True,
                    "cmd": "assign",
                    "endpoint": endpoint,
                    "session_name": session_name,
                    "accelerator": resp_accel,
                    "variant": resp_variant,
                    "machine_shape": machine_shape,
                    "runtime_proxy_url": url,
                    "runtime_proxy_token": token,
                    "token_expires_at_iso": expires_at.isoformat() if expires_at is not None else None,
                    "state_persisted": should_persist,
                })
                continue

            if cmd == "persist_session":
                session_name = str(req.get("session_name") or "").strip()
                endpoint = str(req.get("endpoint") or "").strip()
                if not session_name or not endpoint:
                    raise ValueError("missing_session_or_endpoint")
                raw_exp = req.get("token_expires_at_iso")
                parsed_exp = None
                if isinstance(raw_exp, str) and raw_exp.strip():
                    from datetime import datetime
                    parsed_exp = datetime.fromisoformat(raw_exp.strip())
                _persist_session(
                    store,
                    SessionState,
                    Shape,
                    session_name=session_name,
                    endpoint=endpoint,
                    token=str(req.get("runtime_proxy_token") or ""),
                    url=str(req.get("runtime_proxy_url") or ""),
                    expires_at=parsed_exp,
                    variant_str=str(req.get("variant") or "GPU"),
                    accel_str=str(req.get("accelerator") or "NONE"),
                    machine_shape_str=str(req.get("machine_shape") or Shape.STANDARD.name),
                )
                _emit({
                    "id": req_id,
                    "ok": True,
                    "cmd": "persist_session",
                    "session_name": session_name,
                    "endpoint": endpoint,
                    "state_persisted": True,
                })
                continue

            if cmd == "reconcile":
                known_endpoints = set(str(x) for x in (req.get("known_endpoints") or []) if x)
                claim_session_name = req.get("claim_session_name")
                if isinstance(claim_session_name, str):
                    claim_session_name = claim_session_name.strip() or None
                else:
                    claim_session_name = None
                expected_accel = req.get("expected_accelerator")
                if isinstance(expected_accel, str):
                    expected_accel = expected_accel.strip().upper() or None
                else:
                    expected_accel = None
                expected_variant = str(req.get("expected_variant") or "GPU").strip().upper()
                expected_high_mem = bool(req.get("expected_high_mem", False))
                raw_nbh = req.get("notebook_hash")

                nbh_verified_no_assignment = False
                nbh_matched_endpoint = None
                nbh_probe_rpi = None
                get_assignment_fn = getattr(client, "_get_assignment", None)
                if raw_nbh and callable(get_assignment_fn):
                    nbh_uuid = uuid.UUID(str(raw_nbh))
                    probe_accel = Accelerator(expected_accel) if expected_accel else Accelerator.NONE
                    probe_variant = Variant(expected_variant)
                    probe_shape = resolve_assign_shape(probe_accel, high_mem=expected_high_mem)
                    probe_res = get_assignment_fn(
                        nbh_uuid,
                        variant=probe_variant,
                        accelerator=probe_accel,
                        shape=probe_shape,
                    )
                    probe_ep = getattr(probe_res, "endpoint", None)
                    if probe_ep:
                        nbh_matched_endpoint = probe_ep
                        nbh_probe_rpi = getattr(probe_res, "runtime_proxy_info", None)
                    else:
                        nbh_verified_no_assignment = True

                assignments = client.list_assignments() or []
                _sync_refreshed_creds_if_needed(args.account_id, creds, last_token_box, args.timeout)

                ccu_count = None
                if req.get("include_ccu", True) and callable(getattr(client, "get_consumption_user_info", None)):
                    try:
                        ccu = client.get_consumption_user_info()
                        cnt = getattr(ccu, "assignments_count", None)
                        if isinstance(cnt, int):
                            ccu_count = cnt
                    except Exception:
                        ccu_count = None

                assignments_payload = []
                new_matching = []
                matched_via_list = False
                for a in assignments:
                    ep = getattr(a, "endpoint", None)
                    if not ep:
                        continue
                    a_accel = (_enum_name_or_value(getattr(a, "accelerator", None)) or "NONE").upper()
                    a_variant = (_enum_name_or_value(getattr(a, "variant", None), prefer_name=True) or "GPU").upper()
                    a_shape = (_enum_name_or_value(getattr(a, "machine_shape", None), prefer_name=True) or Shape.STANDARD.name)
                    rpi = getattr(a, "runtime_proxy_info", None)
                    a_url = getattr(rpi, "url", "") if rpi is not None else ""
                    assignments_payload.append({
                        "endpoint": ep,
                        "accelerator": a_accel,
                        "variant": a_variant,
                        "machine_shape": a_shape,
                        "runtime_proxy_url": a_url,
                    })
                    if nbh_matched_endpoint is not None:
                        if ep == nbh_matched_endpoint:
                            new_matching.append((ep, a_accel, a_variant, a_shape, rpi or nbh_probe_rpi))
                            matched_via_list = True
                    elif not nbh_verified_no_assignment:
                        if ep not in known_endpoints:
                            if expected_accel is None or a_accel == expected_accel:
                                new_matching.append((ep, a_accel, a_variant, a_shape, rpi))

                if nbh_matched_endpoint is not None and not matched_via_list:
                    fallback_shape = Shape.HIGH_RAM.name if expected_high_mem else Shape.STANDARD.name
                    new_matching.append((
                        nbh_matched_endpoint,
                        expected_accel or "NONE",
                        expected_variant,
                        fallback_shape,
                        nbh_probe_rpi,
                    ))

                claimed_session = None
                if claim_session_name and new_matching:
                    m_ep, a_accel, a_variant, a_shape, rpi = new_matching[0]
                    token = getattr(rpi, "token", "") if rpi is not None else ""
                    url = getattr(rpi, "url", "") if rpi is not None else ""
                    expires_at = rpi.expires_at() if (rpi is not None and callable(getattr(rpi, "expires_at", None))) else None
                    _persist_session(
                        store,
                        SessionState,
                        Shape,
                        session_name=claim_session_name,
                        endpoint=m_ep,
                        token=token,
                        url=url,
                        expires_at=expires_at,
                        variant_str=a_variant,
                        accel_str=a_accel,
                        machine_shape_str=a_shape,
                    )
                    claimed_session = {
                        "session_name": claim_session_name,
                        "endpoint": m_ep,
                        "accelerator": a_accel,
                        "variant": a_variant,
                        "machine_shape": a_shape,
                        "runtime_proxy_url": url,
                        "state_persisted": True,
                    }

                _emit({
                    "id": req_id,
                    "ok": True,
                    "cmd": "reconcile",
                    "active_assignments": ccu_count if ccu_count is not None else len(assignments_payload),
                    "assignments": assignments_payload,
                    "new_matching_endpoints": [item[0] for item in new_matching],
                    "claimed_session": claimed_session,
                })
                continue

            if cmd == "unassign":
                ep = str(req.get("endpoint") or "").strip()
                if not ep:
                    raise ValueError("missing_endpoint")
                try:
                    client.unassign(ep)
                except Exception as u_exc:
                    if _extract_http_status(u_exc) != 404:
                        raise
                local_sessions = store.list() or {}
                for s_name, s_obj in list(local_sessions.items()):
                    if getattr(s_obj, "endpoint", None) == ep:
                        store.remove(s_name)
                _emit({"id": req_id, "ok": True, "cmd": "unassign", "endpoint": ep})
                continue

            _emit({
                "id": req_id,
                "ok": False,
                "cmd": cmd,
                "error_code": "unknown_command",
                "error_type": "ValueError",
            })
        except Exception as exc:
            _emit(_error_payload(req_id, cmd, exc))

    return 0


if __name__ == "__main__":
    sys.exit(main())
"""#
}
