import Foundation

/// Hardened embedded Python bridge scripts executed strictly by `colab`'s owning Python interpreter
/// (or on the Colab VM via `colab exec`).
///
/// Safety invariants enforced across every script:
/// - Zero Security.framework Keychain usage in Swift; keyring access stays inside the CLI's Python process with a hard thread timeout.
/// - Exception reporting emits ONLY `type(exc).__name__` and numeric `http_status` — NEVER `str(exc)`.
/// - `begin-add` and `switch-slot` fail closed if legacy `~/.config/colab-cli/token.json` exists.
/// - `proxy_guard.py` overrides `Client.assign` with `os._exit(3)` and exits `3` if the symbol is missing.
/// - Remote process teardown uses PID files + `os.kill(pid, signal.SIGTERM)` (zero indiscriminate process killers).
/// - Zero hardcoded non-loopback IPv4 literals.
public enum ColabPythonBridgeScripts {

    /// Keyring slot coordinator bridge supporting:
    /// `status`, `begin-add`, `commit-add <account_id>`, `rollback-add`, `switch-slot <account_id>`, `delete-slot <account_id>`.
    ///
    /// Enforces:
    /// - Thread-timeout wrapper around every keyring backend call (`--timeout`, default 10s).
    /// - Strict fail-closed detection of `~/.config/colab-cli/token.json` before mutating the active slot.
    /// - Atomic backup (`__himalaya_pending_add_backup__`) during `begin-add` with full `rollback-add` recovery.
    /// - Zero secret/token values or `str(exc)` ever printed to stdout/stderr.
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


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--timeout", type=float, default=10.0)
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
            _run_with_timeout(timeout_sec, keyring.set_password, SLOT_SERVICE, PENDING_BACKUP_USERNAME, backup_envelope)
            if current is not None:
                _delete_ignoring_missing(keyring, timeout_sec, ACTIVE_SERVICE, ACTIVE_USERNAME)
            _emit({"ok": True, "backed_up_previous": bool(current)}, exit_code=0)

        if args.action == "commit-add":
            if not args.account_id:
                _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, exit_code=2)
            new_token = _run_with_timeout(timeout_sec, keyring.get_password, ACTIVE_SERVICE, ACTIVE_USERNAME)
            if not new_token:
                _emit({"ok": False, "error_code": "active_token_missing", "error_type": "LookupError"}, exit_code=1)
            _run_with_timeout(timeout_sec, keyring.set_password, SLOT_SERVICE, args.account_id, new_token)
            _delete_ignoring_missing(keyring, timeout_sec, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({"ok": True, "account_id": args.account_id}, exit_code=0)

        if args.action == "rollback-add":
            raw_backup = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            if not raw_backup:
                _emit({"ok": False, "error_code": "no_pending_backup", "error_type": "LookupError"}, exit_code=1)
            envelope = json.loads(raw_backup)
            if envelope.get("present") and envelope.get("value"):
                _run_with_timeout(timeout_sec, keyring.set_password, ACTIVE_SERVICE, ACTIVE_USERNAME, envelope["value"])
            else:
                _delete_ignoring_missing(keyring, timeout_sec, ACTIVE_SERVICE, ACTIVE_USERNAME)
            _delete_ignoring_missing(keyring, timeout_sec, SLOT_SERVICE, PENDING_BACKUP_USERNAME)
            _emit({"ok": True, "restored_previous": bool(envelope.get("present"))}, exit_code=0)

        if args.action == "switch-slot":
            if legacy_present:
                _emit({
                    "ok": False,
                    "error_code": "legacy_token_file_present",
                    "legacy_token_file_present": True,
                }, exit_code=2)
            if not args.account_id:
                _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, exit_code=2)
            stored = _run_with_timeout(timeout_sec, keyring.get_password, SLOT_SERVICE, args.account_id)
            if not stored:
                _emit({"ok": False, "error_code": "slot_not_found", "error_type": "LookupError"}, exit_code=1)
            _run_with_timeout(timeout_sec, keyring.set_password, ACTIVE_SERVICE, ACTIVE_USERNAME, stored)
            _emit({"ok": True, "account_id": args.account_id}, exit_code=0)

        if args.action == "delete-slot":
            if not args.account_id:
                _emit({"ok": False, "error_code": "missing_account_id", "error_type": "ValueError"}, exit_code=2)
            _delete_ignoring_missing(keyring, timeout_sec, SLOT_SERVICE, args.account_id)
            _emit({"ok": True, "account_id": args.account_id}, exit_code=0)

    except TimeoutError:
        _emit({
            "ok": False,
            "error_code": "keyring_timeout",
            "error_type": "TimeoutError",
            "http_status": None,
        }, exit_code=1)
    except Exception as exc:
        _emit({
            "ok": False,
            "error_code": "keyring_error",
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
    public static let proxyGuard: String = #"""
import os
import sys


def _blocked_assign(*_args, **_kwargs):
    sys.stderr.write("[himalaya-proxy-guard] Blocked forbidden Client.assign during SSH proxy reconnect\n")
    sys.stderr.flush()
    os._exit(3)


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


def main():
    _install_guard()
    try:
        from colab_cli.cli import main as colab_main
    except BaseException as exc:
        sys.stderr.write(f"[himalaya-proxy-guard] Missing colab_cli.cli.main ({type(exc).__name__})\n")
        sys.stderr.flush()
        os._exit(3)

    sys.argv = ["colab"] + sys.argv[1:]
    colab_main()


if __name__ == "__main__":
    main()
"""#

    /// `drive_mount.py`: Non-TTY Google Drive mount bridge for `colab_cli.commands.automation`.
    ///
    /// - Disables `/dev/tty` opens so prompts read deterministically from Himalaya's `stdinPipe`.
    /// - Intercepts `show_drive_auth_url` and `open_url_in_browser`, emitting a structured
    ///   `HIMALAYA_DRIVE_EVENT:{"event":"auth_url","url":...}` JSON line to stdout.
    /// - Enforces bounded timeout (`--timeout`, default `120`s) and isolated `--config`.
    /// - Emits only exception class name (`type(exc).__name__`) and numeric HTTP status on error.
    public static let driveMountBridge: String = #"""
import argparse
import builtins
import json
import sys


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


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--config", required=True)
    parser.add_argument("-s", "--session", required=True)
    parser.add_argument("--mount-path", default="/content/drive")
    parser.add_argument("--timeout", type=float, default=120.0)
    try:
        args = parser.parse_args(sys.argv[1:])
    except SystemExit:
        _emit_event({"event": "error", "error_type": "ArgumentError", "http_status": None})
        sys.exit(2)

    orig_open = builtins.open

    def _no_tty_open(file, *o_args, **o_kwargs):
        if isinstance(file, str) and file == "/dev/tty":
            raise OSError("tty disabled by himalaya")
        return orig_open(file, *o_args, **o_kwargs)

    builtins.open = _no_tty_open

    try:
        import colab_cli.common as common
        import colab_cli.commands.automation as auto

        common.state.config_path = args.config
        auto.INTERACTIVE_AUTOMATION_TIMEOUT_SEC = max(5.0, float(args.timeout))

        def _intercept_auth_url(uri):
            _emit_event({"event": "auth_url", "url": str(uri)})
            return False

        auto.open_url_in_browser = lambda _uri: False
        auto.show_drive_auth_url = _intercept_auth_url

        code = f"from google.colab import drive\ndrive.mount({args.mount_path!r})"
        auto.run_automation(
            args.session,
            "drivemount",
            code,
            allow_stdin=True,
            path=args.mount_path,
            timeout=auto.INTERACTIVE_AUTOMATION_TIMEOUT_SEC,
        )
        _emit_event({"event": "completed", "mount_path": args.mount_path})
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 1
        if code != 0:
            _emit_event({"event": "error", "error_type": "SystemExit", "http_status": None})
        sys.exit(code)
    except Exception as exc:
        _emit_event({
            "event": "error",
            "error_type": type(exc).__name__,
            "http_status": _extract_http_status(exc),
        })
        sys.exit(1)
    finally:
        builtins.open = orig_open


if __name__ == "__main__":
    main()
"""#

    /// Remote VM verification snippet executed independently via `colab exec` after `drive_mount.py`
    /// to prove `/proc/mounts` actually contains a live `fuse.drive` mount (anti-vacuous-truth).
    public static let verifyFuseDriveMount: String = #"""
import json
import sys

mounted = False
mount_point = None
try:
    with open("/proc/mounts", "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) >= 3 and parts[2] == "fuse.drive":
                mounted = True
                mount_point = parts[1]
                break
except Exception as exc:
    sys.stdout.write(
        "HIMALAYA_DRIVE_CHECK:" + json.dumps({"mounted": False, "error_type": type(exc).__name__}, separators=(",", ":")) + "\n"
    )
    sys.stdout.flush()
    sys.exit(1)

sys.stdout.write(
    "HIMALAYA_DRIVE_CHECK:" + json.dumps({"mounted": mounted, "mount_point": mount_point}, separators=(",", ":")) + "\n"
)
sys.stdout.flush()
sys.exit(0 if mounted else 1)
"""#

    /// Direct `Client.unassign(endpoint)` bridge for unnamed `[?]` and cross-account Colab instances,
    /// followed by `list_assignments()` absence verification and pruning from the isolated `--config` state.
    public static let unassignEndpointBridge: String = #"""
import argparse
import json
import sys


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


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--config", required=True)
    parser.add_argument("--endpoint", required=True)
    parser.add_argument("--skip-verify", action="store_true")
    try:
        args = parser.parse_args(sys.argv[1:])
    except SystemExit:
        _emit({"ok": False, "error_type": "ArgumentError", "http_status": None}, exit_code=2)

    try:
        import colab_cli.common as common

        common.state.config_path = args.config
        client = common.state.client
        client.unassign(args.endpoint)

        # Remove any matching local session entry from the isolated --config StateStore.
        local_sessions = common.state.store.list() or {}
        for name, session in list(local_sessions.items()):
            if getattr(session, "endpoint", None) == args.endpoint:
                common.state.store.remove(name)

        verified_absent = False
        if not args.skip_verify:
            remaining = client.list_assignments() or []
            remaining_endpoints = {getattr(a, "endpoint", None) for a in remaining}
            verified_absent = args.endpoint not in remaining_endpoints

        _emit({
            "ok": True,
            "endpoint": args.endpoint,
            "verified_absent": verified_absent,
        }, exit_code=0)
    except Exception as exc:
        _emit({
            "ok": False,
            "endpoint": args.endpoint,
            "verified_absent": False,
            "error_type": type(exc).__name__,
            "http_status": _extract_http_status(exc),
        }, exit_code=1)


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
    /// from `os.environ` after capturing them into process-local bindings.
    public static func remotePopSensitiveEnvPrelude(keys: [String] = ["HF_TOKEN", "CF_TUNNEL_TOKEN"]) -> String {
        let lines = keys.map { key in
            let safeKey = key.replacingOccurrences(of: "\"", with: "")
            return "_himalaya_env[\"\(safeKey)\"] = os.environ.pop(\"\(safeKey)\", None)"
        }
        return (["import os", "_himalaya_env = {}"] + lines).joined(separator: "\n")
    }
}
