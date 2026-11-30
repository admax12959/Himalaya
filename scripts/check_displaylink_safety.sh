#!/usr/bin/env bash
# Build-time DisplayLink formal safety gate:
# Disassembles the built Himalaya Mach-O binary via `otool -tV` + `swift demangle`
# and asserts 0 occurrences of `_swift_task_isCurrentExecutor` inside any
# `ForEach` element closure or `Canvas` render closure.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "${ROOT_DIR}/version.env" ]]; then
    # shellcheck disable=SC1091
    source "${ROOT_DIR}/version.env"
fi

APP_NAME="${APP_NAME:-Himalaya}"
BINARY_PATH="${1:-${ROOT_DIR}/build/${APP_NAME}.app/Contents/MacOS/${APP_NAME}}"

if [[ ! -x "${BINARY_PATH}" ]]; then
    echo "[displaylink-gate] ERROR: Executable not found: ${BINARY_PATH}" >&2
    exit 1
fi

echo "[displaylink-gate] Auditing ${BINARY_PATH} via otool -tV + swift demangle..."

python3 - "${BINARY_PATH}" <<'PY'
import re
import subprocess
import sys

binary_path = sys.argv[1]

disassembly = subprocess.check_output(
    ["otool", "-tV", binary_path],
    text=True,
    errors="replace",
)

# Parse disassembly per function across all architectures in thin or universal Mach-O binaries.
blocks = []  # list of (arch, raw_symbol, lines)
current_arch = "host"
current_sym = None
current_lines = []

arch_header_re = re.compile(r"\(architecture ([^)]+)\):$")
for line in disassembly.splitlines():
    if not line:
        continue
    if not line[0].isspace() and line.endswith(":"):
        m_arch = arch_header_re.search(line)
        if m_arch:
            if current_sym is not None:
                blocks.append((current_arch, current_sym, current_lines))
                current_sym = None
                current_lines = []
            current_arch = m_arch.group(1)
            continue
        # Skip plain binary path header lines like `build/Himalaya.app/Contents/MacOS/Himalaya:`
        if "/" in line and not line.startswith("_$s"):
            continue
        if current_sym is not None:
            blocks.append((current_arch, current_sym, current_lines))
        current_sym = line[:-1]
        current_lines = []
    elif current_sym is not None:
        current_lines.append(line)

if current_sym is not None:
    blocks.append((current_arch, current_sym, current_lines))

if not blocks:
    print("[displaylink-gate] ERROR: No disassembled functions found in binary.", file=sys.stderr)
    sys.exit(1)

# Collect symbols referenced by any function that constructs/uses SwiftUI.ForEach
foreach_referenced_syms = set()
sym_ref_re = re.compile(r"(_\$s[A-Za-z0-9_]+)")
for arch, caller_sym, lines in blocks:
    joined = "\n".join(lines)
    if "7SwiftUI7ForEachV" in caller_sym or "7SwiftUI7ForEachV" in joined:
        for match in sym_ref_re.finditer(joined):
            foreach_referenced_syms.add((arch, match.group(1)))

# Filter functions that invoke Swift 6 dynamic actor executor check
exec_hits = [
    (arch, sym)
    for arch, sym, lines in blocks
    if any("swift_task_isCurrentExecutor" in l for l in lines)
]

if not exec_hits:
    print("[displaylink-gate] PASS: 0 executor checks across binary.")
    sys.exit(0)

raw_syms = [sym for _, sym in exec_hits]
demangled_lines = subprocess.check_output(
    ["swift", "demangle"],
    input="\n".join(raw_syms),
    text=True,
).splitlines()

if len(demangled_lines) != len(exec_hits):
    print("[displaylink-gate] ERROR: swift demangle output count mismatch.", file=sys.stderr)
    sys.exit(1)

prefix_patterns = [
    re.compile(r"^merged\s+"),
    re.compile(r"^partial apply forwarder for\s+"),
    re.compile(r"^reabstraction thunk helper.*?from\s+"),
    re.compile(r"^function signature specialization <.*?> of\s+"),
    re.compile(r"^generic specialization <.*?> of\s+"),
]

def strip_opt_prefixes(name: str) -> str:
    prev = None
    cur = name.strip()
    while cur != prev:
        prev = cur
        for pat in prefix_patterns:
            cur = pat.sub("", cur)
    return cur

# Non-ForEach SwiftUI closures that take a single parameter and return a View
non_foreach_param_types = (
    "SwiftUI.GeometryProxy",
    "SwiftUI.ButtonStyleConfiguration",
    "SwiftUI.ToggleStyleConfiguration",
    "SwiftUI.LabelStyleConfiguration",
    "SwiftUI.MenuStyleConfiguration",
    "SwiftUI.ControlGroupStyleConfiguration",
    "SwiftUI.DragGesture",
)

violations = []
for (arch, raw_sym), dem in zip(exec_hits, demangled_lines):
    normalized = strip_opt_prefixes(dem)
    if not normalized.startswith("closure #"):
        continue

    head = normalized.split(" in ", 1)[0]

    # 1. Canvas renderer closure: (inout SwiftUI.GraphicsContext, __C.CGSize) -> ()
    if "SwiftUI.GraphicsContext" in head:
        violations.append((arch, "Canvas", dem))
        continue

    # 2. ForEach element closure: takes >=1 element parameter, returns non-Void View
    if "() ->" in head or head.endswith("-> ()"):
        continue
    if any(t in head for t in non_foreach_param_types):
        continue

    if "SwiftUI.ForEach<" in dem or (arch, raw_sym) in foreach_referenced_syms:
        violations.append((arch, "ForEach", dem))

if violations:
    print(
        f"[displaylink-gate] FAIL: Detected {len(violations)} DisplayLink-unsafe "
        f"_swift_task_isCurrentExecutor assertion(s) in ForEach/Canvas closures:",
        file=sys.stderr,
    )
    for arch, kind, dem in violations:
        print(f"  - [{arch}][{kind}] {dem}", file=sys.stderr)
    print(
        "[displaylink-gate] Fix: annotate ForEach element closures with `@Sendable` (capturing pure value snapshots) "
        "and replace Canvas marks with nonisolated `Shape` (or `@Sendable` Canvas).",
        file=sys.stderr,
    )
    sys.exit(1)

print(
    f"[displaylink-gate] PASS: Audited {len(blocks)} functions ({len(exec_hits)} executor checks total); "
    "0 _swift_task_isCurrentExecutor calls in ForEach/Canvas closures."
)
PY
