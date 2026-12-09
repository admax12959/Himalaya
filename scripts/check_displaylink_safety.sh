#!/usr/bin/env bash
# Build-time DisplayLink formal safety gate:
# Disassembles the built Himalaya Mach-O binary via `otool -tV` + `swift demangle`
# and asserts:
#   1. Non-empty discovery of `ForEach`, `Shape.path(in:)`, and `onGeometryChange` symbols
#      (fail-closed anti-vacuous-truth guard — never silently pass on stripped/changed symbols).
#   2. Zero `_swift_task_isCurrentExecutor` assertions inside any:
#      - `ForEach` element closure (including 1-hop partial-apply/reabstraction thunks)
#      - `Canvas` render closure
#      - `Shape.path(in: CGRect) -> Path` implementation or protocol witness
#      - `.onGeometryChange` `of: (GeometryProxy) -> T` transform closure (tightened GeometryProxy scope)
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

expected_arches = set(
    subprocess.check_output(["lipo", "-archs", binary_path], text=True).split()
)
disassembly = subprocess.check_output(
    ["otool", "-arch", "all", "-tV", binary_path],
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

seen_arches = {arch for arch, _, _ in blocks}
if len(expected_arches) > 1 and not expected_arches.issubset(seen_arches):
    print(
        f"[displaylink-gate] ERROR: Missing Mach-O architecture slice(s): expected={sorted(expected_arches)}, audited={sorted(seen_arches)}",
        file=sys.stderr,
    )
    sys.exit(1)

sym_ref_re = re.compile(r"(_\$s[A-Za-z0-9_]+)")
block_refs = {}
for arch, caller_sym, lines in blocks:
    joined = "\n".join(lines)
    refs = {m.group(1) for m in sym_ref_re.finditer(joined)}
    block_refs[(arch, caller_sym)] = (joined, refs)

def expand_compiler_thunks(seed_pairs):
    """Follow 1-hop Swift partial-apply (TA) and reabstraction (TR) forwarder thunks."""
    expanded = set(seed_pairs)
    for arch, sym in list(seed_pairs):
        if sym.endswith("TA") or sym.endswith("TR"):
            entry = block_refs.get((arch, sym))
            if entry is not None:
                for target in entry[1]:
                    expanded.add((arch, target))
    return expanded

# 1. Collect ForEach-referenced symbols, Shape.path(in:) symbols, GeometryReader & onGeometryChange symbols.
foreach_referenced_syms = set()
shape_path_syms = set()
on_geometry_change_syms = set()
geometry_reader_syms = set()

for (arch, caller_sym), (joined, refs) in block_refs.items():
    if "7SwiftUI7ForEachV" in caller_sym or "7SwiftUI7ForEachV" in joined:
        for r in refs:
            foreach_referenced_syms.add((arch, r))
    if "4path2in" in caller_sym and "PathV" in caller_sym and "CGRectV" in caller_sym:
        shape_path_syms.add((arch, caller_sym))
    if "16onGeometryChange" in caller_sym or "16onGeometryChange" in joined:
        for r in refs:
            on_geometry_change_syms.add((arch, r))
    if "14GeometryReaderV" in caller_sym or "14GeometryReaderV" in joined:
        for r in refs:
            geometry_reader_syms.add((arch, r))

foreach_referenced_syms = expand_compiler_thunks(foreach_referenced_syms)
on_geometry_change_syms = expand_compiler_thunks(on_geometry_change_syms)
geometry_reader_syms = expand_compiler_thunks(geometry_reader_syms)

# Fail-closed anti-vacuous-truth guards: never silently pass if symbol discovery goes empty
# or if the HimalayaFeatures / HimalayaDesign library targets are missing from the linked binary.
features_syms = [sym for _, sym, _ in blocks if "16HimalayaFeatures" in sym]
design_syms = [sym for _, sym, _ in blocks if "14HimalayaDesign" in sym]
if len(features_syms) == 0:
    print(
        "[displaylink-gate] ERROR: Anti-vacuous-truth guard failed: len(features_syms) == 0 "
        "(no HimalayaFeatures symbols discovered in binary).",
        file=sys.stderr,
    )
    sys.exit(1)

if len(design_syms) == 0:
    print(
        "[displaylink-gate] ERROR: Anti-vacuous-truth guard failed: len(design_syms) == 0 "
        "(no HimalayaDesign symbols discovered in binary).",
        file=sys.stderr,
    )
    sys.exit(1)

if len(foreach_referenced_syms) == 0:
    print(
        "[displaylink-gate] ERROR: Anti-vacuous-truth guard failed: len(foreach_referenced_syms) == 0 "
        "(no SwiftUI.ForEach symbols discovered in binary).",
        file=sys.stderr,
    )
    sys.exit(1)

if len(shape_path_syms) == 0:
    print(
        "[displaylink-gate] ERROR: Anti-vacuous-truth guard failed: len(shape_path_syms) == 0 "
        "(no SwiftUI.Shape.path(in:) implementations discovered in binary).",
        file=sys.stderr,
    )
    sys.exit(1)

if len(on_geometry_change_syms) == 0:
    print(
        "[displaylink-gate] ERROR: Anti-vacuous-truth guard failed: len(on_geometry_change_syms) == 0 "
        "(no SwiftUI.View.onGeometryChange symbols discovered in binary).",
        file=sys.stderr,
    )
    sys.exit(1)

# Filter functions that invoke Swift 6 dynamic actor executor check
exec_hits = [
    (arch, sym)
    for arch, sym, lines in blocks
    if any("swift_task_isCurrentExecutor" in l for l in lines)
]

if not exec_hits:
    print(
        f"[displaylink-gate] PASS: Audited {len(blocks)} functions "
        f"(ForEach refs={len(foreach_referenced_syms)}, Shape.path={len(shape_path_syms)}, "
        f"onGeometryChange refs={len(on_geometry_change_syms)}); 0 executor checks across binary."
    )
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

def split_closure_signature(normalized: str):
    """Return (head, param_part, return_part) split at top-level ' in ' and top-level ' -> '."""
    angle = 0
    paren = 0
    n = len(normalized)
    head = normalized
    i = 0
    while i < n:
        ch = normalized[i]
        if ch == "<":
            angle += 1
        elif ch == ">":
            if angle > 0:
                angle -= 1
        elif ch == "(":
            paren += 1
        elif ch == ")":
            if paren > 0:
                paren -= 1
        elif angle == 0 and paren == 0 and normalized.startswith(" in ", i):
            head = normalized[:i]
            break
        i += 1

    angle = 0
    paren = 0
    m = len(head)
    j = 0
    while j < m:
        ch = head[j]
        if ch == "<":
            angle += 1
        elif ch == ">":
            if angle > 0:
                angle -= 1
        elif ch == "(":
            paren += 1
        elif ch == ")":
            if paren > 0:
                paren -= 1
        elif angle == 0 and paren == 0 and head.startswith(" -> ", j):
            return head, head[:j].strip(), head[j + 4 :].strip()
        j += 1
    return head, head, ""

# Non-ForEach MainActor style/gesture closures (GeometryProxy intentionally NOT blanket-exempted here).
non_foreach_style_param_types = (
    "SwiftUI.ButtonStyleConfiguration",
    "SwiftUI.ToggleStyleConfiguration",
    "SwiftUI.LabelStyleConfiguration",
    "SwiftUI.MenuStyleConfiguration",
    "SwiftUI.ControlGroupStyleConfiguration",
    "SwiftUI.DragGesture",
)

non_view_scalar_returns = (
    "()",
    "Swift.String",
    "Swift.Bool",
    "Swift.Int",
    "Swift.Double",
    "CoreGraphics.CGFloat",
)

violations = []
for (arch, raw_sym), dem in zip(exec_hits, demangled_lines):
    normalized = strip_opt_prefixes(dem)

    # 1. Shape.path(in: CGRect) -> Path implementations & protocol witnesses (non-closure symbols included!)
    if (arch, raw_sym) in shape_path_syms or ".path(in: __C.CGRect) -> SwiftUI.Path" in normalized:
        violations.append((arch, "Shape.path(in:)", dem))
        continue

    if not normalized.startswith("closure #"):
        continue

    head, param_part, ret_type = split_closure_signature(normalized)

    # Zero-argument closures `() -> ...` are ViewBuilder containers / Button actions, never ForEach/Canvas/GeometryProxy callbacks.
    if param_part.endswith("()"):
        continue

    # 2. Canvas renderer closure: (inout SwiftUI.GraphicsContext, __C.CGSize) -> ()
    if "SwiftUI.GraphicsContext" in param_part:
        violations.append((arch, "Canvas", dem))
        continue

    # 3. GeometryProxy closures:
    #    - `.onGeometryChange` `of: @Sendable (GeometryProxy) -> T` and `.visualEffect` `(EmptyVisualEffect, GeometryProxy) -> ...`
    #      run during layout/render pass off-MainActor -> MUST NOT assert _swift_task_isCurrentExecutor!
    #    - Only single-argument `GeometryReader` `@ViewBuilder` `(SwiftUI.GeometryProxy) -> some SwiftUI.View` closures
    #      (not referenced by onGeometryChange or ForEach) are MainActor-safe View.body builders.
    if "SwiftUI.GeometryProxy" in param_part:
        if (arch, raw_sym) in on_geometry_change_syms:
            violations.append((arch, "onGeometryChange", dem))
            continue
        is_single_geometry_proxy = param_part.endswith("(SwiftUI.GeometryProxy)")
        if is_single_geometry_proxy and (arch, raw_sym) not in foreach_referenced_syms:
            is_view_builder_return = (
                ("SwiftUI.View" in ret_type or ret_type.startswith("SwiftUI.") or (arch, raw_sym) in geometry_reader_syms)
                and "VisualEffect" not in ret_type
            )
            if is_view_builder_return:
                continue
        violations.append((arch, "GeometryProxy", dem))
        continue

    # 4. ForEach element closure: takes >=1 element parameter, returns non-Void View
    if ret_type in non_view_scalar_returns:
        continue
    if any(t in param_part for t in non_foreach_style_param_types):
        continue

    if "SwiftUI.ForEach<" in dem or (arch, raw_sym) in foreach_referenced_syms:
        violations.append((arch, "ForEach", dem))

if violations:
    print(
        f"[displaylink-gate] FAIL: Detected {len(violations)} DisplayLink-unsafe "
        f"_swift_task_isCurrentExecutor assertion(s) in ForEach/Canvas/Shape/onGeometryChange:",
        file=sys.stderr,
    )
    for arch, kind, dem in violations:
        print(f"  - [{arch}][{kind}] {dem}", file=sys.stderr)
    print(
        "[displaylink-gate] Fix: annotate ForEach/onGeometryChange closures with `@Sendable` (capturing pure value snapshots), "
        "keep `Shape.path(in:)` nonisolated, and never use `@MainActor` inside Canvas/Shape/onGeometryChange.",
        file=sys.stderr,
    )
    sys.exit(1)

print(
    f"[displaylink-gate] PASS: Audited {len(blocks)} functions "
    f"(HimalayaFeatures={len(features_syms)}, HimalayaDesign={len(design_syms)}; "
    f"{len(exec_hits)} executor checks total; "
    f"ForEach refs={len(foreach_referenced_syms)}, Shape.path={len(shape_path_syms)}, "
    f"onGeometryChange refs={len(on_geometry_change_syms)}); "
    "0 _swift_task_isCurrentExecutor calls in ForEach/Canvas/Shape.path/onGeometryChange."
)
PY
