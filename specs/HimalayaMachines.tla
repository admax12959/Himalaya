---------------------------- MODULE HimalayaMachines ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Formal specification of Himalaya's explicit finite state machines:
    1. LaunchGateMachine (v2 single-instance + diagnostics-delegated gate)
    2. SidebarMachine
    3. AppPresentationPolicyMachine
    4. UsageTelemetryMachine
    5. PricingCatalogMachine
    6. AppUpdateMachine
    7. NetworkDiagnosticsMachine (5-probe pure network diagnostics FSM)
    8. AntigravityTargetLifecycleMachine (dual-target App/CLI independent lifecycle FSM)
    9. CombinedColabSpec (ColabPipelineMachine + ColabTunnelMachine + ColabDriveConsentMachine + OrphanInstancesBannerMachine)
    10. ModelSwapSpec (Orthogonal ColabModelSwapMachine coupled with CombinedColabSpec)
    11. PreflightSpec (ComputePreflightCheckMachine parallel fan-out & anti-vacuous readiness FSM)
    12. DualNodeShuttleSpec (Node A x Node B x Remote VM Epoch Fencing)
    13. MultiSlotCoordinatorSpec (ComputeMultiSlotCoordinator multi-slot disjointness, port mutex, Coding Agent single-owner, stop isolation & PendingAllocationReservation anti-hijack)
    14. ComputeStageUXSpec (ComputeStageUXMachine unified popover mutex incl. account, balance hovercard mutex, width hysteresis & hitstop)

  Plus the Combined joint specification coupling LaunchGateMachine and
  NetworkDiagnosticsMachine to prove launch-readiness verdict consistency,
  and CombinedColabSpec proving Colab compute anti-double-open, zero-orphan
  billing, cancel-reattach non-destruction, attach/stop mutex, ready-hitstop
  preemption, deadlock freedom, and bounded liveness.

  Mirrored exhaustively in Swift by
  Tests/HimalayaFormalTests/ExhaustiveBFSModelCheckerTests.swift and
  Tests/HimalayaFormalTests/ColabFormalTests.swift.
*)

(***************************************************************************)
(* 1. LaunchGateMachine (v2)                                               *)
(***************************************************************************)
GateStates == {
    "idle",
    "checkingConflict",
    "runningDiagnostics",
    "readyToExecDirect",
    "readyToExecGated",
    "blocked"
}
GateReadyStates == {"readyToExecDirect", "readyToExecGated"}
BlockReasons == {
    "unreachable",
    "httpOnlyPort",
    "authRequired",
    "egressBlocked",
    "internetFailed",
    "policyViolation",
    "originalAppRunning",
    "targetUnavailable",
    "cancelled"
}
DiagRunIDs == {1, 2}
GateEffects == {
    "none",
    "checkSingleInstanceConflict",
    "triggerDiagnostics",
    "cancelDiagnostics_and_reportBlocked",
    "execTarget",
    "reportBlocked"
}

VARIABLES
    gateState,
    gateActiveRunID,
    gateExecEmitted,
    gateBlockReason,
    gateLastEffect,
    gatePrevState,
    gatePrevActiveRunID,
    gateLastEvent

GateVars == <<
    gateState,
    gateActiveRunID,
    gateExecEmitted,
    gateBlockReason,
    gateLastEffect,
    gatePrevState,
    gatePrevActiveRunID,
    gateLastEvent
>>

GateInit ==
    /\ gateState = "idle"
    /\ gateActiveRunID = 0
    /\ gateExecEmitted = FALSE
    /\ gateBlockReason = "none"
    /\ gateLastEffect = "none"
    /\ gatePrevState = "idle"
    /\ gatePrevActiveRunID = 0
    /\ gateLastEvent = "init"

RecordGatePrev ==
    /\ gatePrevState' = gateState
    /\ gatePrevActiveRunID' = gateActiveRunID

GateNoOp(ev) ==
    /\ RecordGatePrev
    /\ UNCHANGED <<gateState, gateActiveRunID, gateBlockReason>>
    /\ gateExecEmitted' = FALSE
    /\ gateLastEffect' = "none"
    /\ gateLastEvent' = ev

GateReset ==
    /\ RecordGatePrev
    /\ gateState' = "idle"
    /\ gateActiveRunID' = 0
    /\ gateExecEmitted' = FALSE
    /\ gateBlockReason' = "none"
    /\ gateLastEffect' = "none"
    /\ gateLastEvent' = "reset"

GateStartLaunch(requireDiagnostics) ==
    IF gateState \in {"idle", "blocked"} THEN
        /\ RecordGatePrev
        /\ gateState' = "checkingConflict"
        /\ gateActiveRunID' = 0
        /\ gateExecEmitted' = FALSE
        /\ gateBlockReason' = "none"
        /\ gateLastEffect' = "checkSingleInstanceConflict"
        /\ gateLastEvent' = "startLaunch"
    ELSE
        GateNoOp("startLaunch")

GateConflictDetected ==
    IF gateState = "checkingConflict" THEN
        /\ RecordGatePrev
        /\ gateState' = "blocked"
        /\ gateActiveRunID' = 0
        /\ gateExecEmitted' = FALSE
        /\ gateBlockReason' = "originalAppRunning"
        /\ gateLastEffect' = "reportBlocked"
        /\ gateLastEvent' = "conflictDetected"
    ELSE
        GateNoOp("conflictDetected")

GateConflictCleared(requireDiagnostics, runID) ==
    IF gateState = "checkingConflict" THEN
        IF requireDiagnostics THEN
            /\ RecordGatePrev
            /\ gateState' = "runningDiagnostics"
            /\ gateActiveRunID' = runID
            /\ gateExecEmitted' = FALSE
            /\ gateBlockReason' = "none"
            /\ gateLastEffect' = "triggerDiagnostics"
            /\ gateLastEvent' = "conflictCleared_diag"
        ELSE
            /\ RecordGatePrev
            /\ gateState' = "readyToExecDirect"
            /\ gateActiveRunID' = 0
            /\ gateExecEmitted' = TRUE
            /\ gateBlockReason' = "none"
            /\ gateLastEffect' = "execTarget"
            /\ gateLastEvent' = "conflictCleared_direct"
    ELSE
        GateNoOp(IF requireDiagnostics THEN "conflictCleared_diag" ELSE "conflictCleared_direct")

GateDiagnosticsPassed(runID) ==
    IF gateState = "runningDiagnostics" /\ runID = gateActiveRunID THEN
        /\ RecordGatePrev
        /\ gateState' = "readyToExecGated"
        /\ gateActiveRunID' = 0
        /\ gateExecEmitted' = TRUE
        /\ gateBlockReason' = "none"
        /\ gateLastEffect' = "execTarget"
        /\ gateLastEvent' = "diagnosticsPassed"
    ELSE
        GateNoOp(IF gateState = "runningDiagnostics" THEN "staleDiagnosticsCallback" ELSE "diagnosticsPassed")

GateDiagnosticsBlocked(runID, reason) ==
    IF gateState = "runningDiagnostics" /\ runID = gateActiveRunID THEN
        /\ RecordGatePrev
        /\ gateState' = "blocked"
        /\ gateActiveRunID' = 0
        /\ gateExecEmitted' = FALSE
        /\ gateBlockReason' = reason
        /\ gateLastEffect' = "reportBlocked"
        /\ gateLastEvent' = "diagnosticsBlocked"
    ELSE
        GateNoOp(IF gateState = "runningDiagnostics" THEN "staleDiagnosticsCallback" ELSE "diagnosticsBlocked")

GateCancel ==
    IF gateState = "checkingConflict" THEN
        /\ RecordGatePrev
        /\ gateState' = "blocked"
        /\ gateActiveRunID' = 0
        /\ gateExecEmitted' = FALSE
        /\ gateBlockReason' = "cancelled"
        /\ gateLastEffect' = "reportBlocked"
        /\ gateLastEvent' = "cancel"
    ELSE IF gateState = "runningDiagnostics" THEN
        /\ RecordGatePrev
        /\ gateState' = "blocked"
        /\ gateActiveRunID' = 0
        /\ gateExecEmitted' = FALSE
        /\ gateBlockReason' = "cancelled"
        /\ gateLastEffect' = "cancelDiagnostics_and_reportBlocked"
        /\ gateLastEvent' = "cancel"
    ELSE
        GateNoOp("cancel")

GateNext ==
    \/ GateReset
    \/ \E req \in BOOLEAN : GateStartLaunch(req)
    \/ GateConflictDetected
    \/ \E req \in BOOLEAN, id \in DiagRunIDs : GateConflictCleared(req, id)
    \/ \E id \in DiagRunIDs : GateDiagnosticsPassed(id)
    \/ \E id \in DiagRunIDs, r \in BlockReasons : GateDiagnosticsBlocked(id, r)
    \/ GateCancel

GateSpec == GateInit /\ [][GateNext]_GateVars

GateSafetyInvariant ==
    /\ gateState \in GateStates
    /\ gateActiveRunID \in ({0} \cup DiagRunIDs)
    /\ gateBlockReason \in (BlockReasons \cup {"none"})
    /\ gateLastEffect \in GateEffects
    (* 1. Structural runID & blockReason consistency *)
    /\ ((gateState = "runningDiagnostics") <=> (gateActiveRunID \in DiagRunIDs))
    /\ ((gateState = "blocked") <=> (gateBlockReason \in BlockReasons))
    (* 2. Single-instance conflict check is NEVER skipped *)
    /\ ((gatePrevState \in {"idle", "blocked"} /\ gateLastEvent = "startLaunch")
        => (gateState = "checkingConflict" /\ gateLastEffect = "checkSingleInstanceConflict"))
    /\ ((gateState = "readyToExecDirect" /\ gatePrevState /= "readyToExecDirect")
        => gatePrevState = "checkingConflict")
    /\ ((gateState = "readyToExecGated" /\ gatePrevState /= "readyToExecGated")
        => gatePrevState = "runningDiagnostics")
    (* 3. Fail-closed effect soundness *)
    /\ (gateExecEmitted => gateState \in GateReadyStates)
    /\ (gateState = "blocked" => ~gateExecEmitted)
    /\ (gateState \in GateReadyStates => gateBlockReason = "none")
    /\ (gateLastEffect = "triggerDiagnostics" => gateState = "runningDiagnostics")
    /\ (gateLastEffect = "reportBlocked" => gateState = "blocked")
    /\ (gateLastEffect = "cancelDiagnostics_and_reportBlocked"
        => (gateState = "blocked" /\ gateBlockReason = "cancelled"))
    (* 4. Stale runID isolation during diagnostics *)
    /\ ((gatePrevState = "runningDiagnostics" /\ gateLastEvent = "staleDiagnosticsCallback")
        => (gateState = gatePrevState /\ gateActiveRunID = gatePrevActiveRunID /\ gateLastEffect = "none"))

(***************************************************************************)
(* 2. SidebarMachine                                                       *)
(***************************************************************************)
SidebarZones == {"below728", "midBelow740", "midAbove740", "above752"}
SidebarStates == {
    "expanded_auto",
    "expanded_userOverride",
    "collapsed_auto",
    "collapsed_userOverride"
}

VARIABLES sidebarState, sidebarPrevState, sidebarAutoCollapseEnabled, sidebarZone, sidebarLastEvent

SidebarVars == <<sidebarState, sidebarPrevState, sidebarAutoCollapseEnabled, sidebarZone, sidebarLastEvent>>

SidebarInit ==
    /\ sidebarState = "expanded_auto"
    /\ sidebarPrevState = "expanded_auto"
    /\ sidebarAutoCollapseEnabled \in BOOLEAN
    /\ sidebarZone \in SidebarZones
    /\ sidebarLastEvent = "init"

SidebarReconcileForAutoCollapse(s, z) ==
    IF s \in {"expanded_auto", "expanded_userOverride"} /\ z = "below728" THEN "collapsed_auto"
    ELSE IF s = "collapsed_auto" /\ z = "above752" THEN "expanded_auto"
    ELSE IF s = "expanded_userOverride" /\ z = "above752" THEN "expanded_auto"
    ELSE s

SidebarToggleCommand ==
    /\ sidebarPrevState' = sidebarState
    /\ sidebarState' =
        IF sidebarState \in {"expanded_auto", "expanded_userOverride"}
        THEN "collapsed_userOverride"
        ELSE "expanded_userOverride"
    /\ sidebarAutoCollapseEnabled' = sidebarAutoCollapseEnabled
    /\ sidebarZone' = sidebarZone
    /\ sidebarLastEvent' = "toggleCommand"

SidebarWidthZoneChanged(z, autoEnabled) ==
    /\ sidebarPrevState' = sidebarState
    /\ sidebarAutoCollapseEnabled' = autoEnabled
    /\ sidebarZone' = z
    /\ sidebarState' =
        IF autoEnabled
        THEN SidebarReconcileForAutoCollapse(sidebarState, z)
        ELSE IF sidebarState = "collapsed_auto" THEN "expanded_auto" ELSE sidebarState
    /\ sidebarLastEvent' = "widthZoneChanged"

SidebarAutoCollapseSettingChanged(autoEnabled, currentZone) ==
    /\ sidebarPrevState' = sidebarState
    /\ sidebarAutoCollapseEnabled' = autoEnabled
    /\ sidebarZone' = currentZone
    /\ sidebarState' =
        IF autoEnabled
        THEN SidebarReconcileForAutoCollapse(sidebarState, currentZone)
        ELSE IF sidebarState = "collapsed_auto" THEN "expanded_auto" ELSE sidebarState
    /\ sidebarLastEvent' = "autoCollapseSettingChanged"

SidebarNext ==
    \/ SidebarToggleCommand
    \/ \E z \in SidebarZones : SidebarWidthZoneChanged(z, sidebarAutoCollapseEnabled)
    \/ \E en \in BOOLEAN, z \in SidebarZones : SidebarAutoCollapseSettingChanged(en, z)

SidebarSpec == SidebarInit /\ [][SidebarNext]_SidebarVars

SidebarSafetyInvariant ==
    (* 1. State remains within the 4 explicit states *)
    /\ sidebarState \in SidebarStates
    /\ sidebarPrevState \in SidebarStates
    (* 2. Disabling auto-collapse releases collapsed_auto so no zombie auto-collapsed state remains *)
    /\ (~sidebarAutoCollapseEnabled => sidebarState /= "collapsed_auto")
    (* 3. Hysteresis deadband width events never collapse or expand *)
    /\ ((sidebarLastEvent = "widthZoneChanged" /\ sidebarZone \in {"midBelow740", "midAbove740"})
        => sidebarState = sidebarPrevState)
    (* 4. Narrow auto-collapse (<728) from any expanded state transitions to collapsed_auto,
          guaranteeing widening (>752) restores expanded_auto; only collapsed_userOverride stays collapsed *)
    /\ ((sidebarLastEvent = "widthZoneChanged" /\ sidebarZone = "above752" /\ sidebarAutoCollapseEnabled)
        => (sidebarState /= "collapsed_auto"))

(***************************************************************************)
(* 3. AppPresentationPolicyMachine                                         *)
(***************************************************************************)
PresentationStates == {"dockAndMenuBar", "dockOnly", "menuBarAccessoryOnly"}

DockVisible(s) == s \in {"dockAndMenuBar", "dockOnly"}
MenuBarVisible(s) == s \in {"dockAndMenuBar", "menuBarAccessoryOnly"}

VARIABLES presentationState, presentationPolicyEffect, presentationMainWindowWoken

PresentationVars == <<presentationState, presentationPolicyEffect, presentationMainWindowWoken>>

PresentationInit ==
    /\ presentationState = "dockAndMenuBar"
    /\ presentationPolicyEffect = "regular"
    /\ presentationMainWindowWoken = FALSE

PresentationMainWindowVisibilityChanged(isVisible) ==
    IF isVisible THEN
        /\ presentationState' = IF presentationState = "menuBarAccessoryOnly" THEN "dockAndMenuBar" ELSE presentationState
        /\ presentationPolicyEffect' = "regular"
        /\ presentationMainWindowWoken' = FALSE
    ELSE
        IF presentationState = "dockAndMenuBar" THEN
            /\ presentationState' = "menuBarAccessoryOnly"
            /\ presentationPolicyEffect' = "accessory"
            /\ presentationMainWindowWoken' = FALSE
        ELSE IF presentationState = "dockOnly" THEN
            /\ presentationState' = "dockOnly"
            /\ presentationPolicyEffect' = "regular"
            /\ presentationMainWindowWoken' = FALSE
        ELSE
            /\ presentationState' = "menuBarAccessoryOnly"
            /\ presentationPolicyEffect' = "accessory"
            /\ presentationMainWindowWoken' = FALSE

PresentationMenuBarPreferenceChanged(enabled) ==
    IF enabled THEN
        /\ presentationState' = IF presentationState = "dockOnly" THEN "dockAndMenuBar" ELSE presentationState
        /\ presentationPolicyEffect' = IF presentationState = "menuBarAccessoryOnly" THEN "accessory" ELSE "regular"
        /\ presentationMainWindowWoken' = FALSE
    ELSE
        /\ presentationState' = "dockOnly"
        /\ presentationPolicyEffect' = "regular"
        /\ presentationMainWindowWoken' = (presentationState = "menuBarAccessoryOnly")

PresentationReopenRequested ==
    /\ presentationState' = IF presentationState = "menuBarAccessoryOnly" THEN "dockAndMenuBar" ELSE presentationState
    /\ presentationPolicyEffect' = "regular"
    /\ presentationMainWindowWoken' = TRUE

PresentationNext ==
    \/ \E vis \in BOOLEAN : PresentationMainWindowVisibilityChanged(vis)
    \/ \E en \in BOOLEAN : PresentationMenuBarPreferenceChanged(en)
    \/ PresentationReopenRequested

PresentationSpec == PresentationInit /\ [][PresentationNext]_PresentationVars

PresentationSafetyInvariant ==
    (* 1. Anti-ghost-process invariant: Dock and Menu Bar are NEVER simultaneously hidden *)
    /\ presentationState \in PresentationStates
    /\ (DockVisible(presentationState) \/ MenuBarVisible(presentationState))
    (* 2. Accessory activation policy is ONLY valid when Menu Bar is visible *)
    /\ (presentationPolicyEffect = "accessory"
        => (presentationState = "menuBarAccessoryOnly" /\ MenuBarVisible(presentationState)))
    (* 3. Disabling Menu Bar always enforces dockOnly with regular activation policy *)
    /\ (~MenuBarVisible(presentationState)
        => (presentationState = "dockOnly" /\ DockVisible(presentationState) /\ presentationPolicyEffect = "regular"))

(***************************************************************************)
(* 4. UsageTelemetryMachine                                                *)
(***************************************************************************)
UsageSnapshotPresences == {"none", "empty", "populated"}
UsageScanErrorKinds == {"directoryUnavailable", "storageCorrupted", "permissionDenied", "ioFailure"}
UsageTelemetryModes == {"idle", "scanning", "ready", "failed"}

VARIABLES
    usageMode,
    usagePresence,
    usagePendingRescan,
    usageErrorKind,
    usageLastEffect,
    usagePrevMode,
    usagePrevPresence,
    usageLastEvent

UsageTelemetryVars == <<
    usageMode,
    usagePresence,
    usagePendingRescan,
    usageErrorKind,
    usageLastEffect,
    usagePrevMode,
    usagePrevPresence,
    usageLastEvent
>>

UsageTelemetryInit ==
    /\ usageMode = "idle"
    /\ usagePresence = "none"
    /\ usagePendingRescan = FALSE
    /\ usageErrorKind = "none"
    /\ usageLastEffect = "none"
    /\ usagePrevMode = "idle"
    /\ usagePrevPresence = "none"
    /\ usageLastEvent = "init"

RecordUsagePrev ==
    /\ usagePrevMode' = usageMode
    /\ usagePrevPresence' = usagePresence

UsageReset ==
    /\ RecordUsagePrev
    /\ usageMode' = "idle"
    /\ usagePresence' = "none"
    /\ usagePendingRescan' = FALSE
    /\ usageErrorKind' = "none"
    /\ usageLastEffect' = "none"
    /\ usageLastEvent' = "reset"

UsageScanRequested ==
    /\ RecordUsagePrev
    /\ IF usageMode = "scanning" THEN
           /\ usageMode' = "scanning"
           /\ usagePresence' = usagePresence
           /\ usagePendingRescan' = TRUE
           /\ usageErrorKind' = "none"
           /\ usageLastEffect' = "none"
       ELSE
           /\ usageMode' = "scanning"
           /\ usagePresence' = usagePresence
           /\ usagePendingRescan' = FALSE
           /\ usageErrorKind' = "none"
           /\ usageLastEffect' = "startScan"
    /\ usageLastEvent' = "scanRequested"

UsageScanSucceeded(isEmpty) ==
    LET nextPresence == IF isEmpty THEN "empty" ELSE "populated" IN
    /\ RecordUsagePrev
    /\ IF usageMode = "scanning" THEN
           IF usagePendingRescan THEN
               /\ usageMode' = "scanning"
               /\ usagePresence' = nextPresence
               /\ usagePendingRescan' = FALSE
               /\ usageErrorKind' = "none"
               /\ usageLastEffect' = "startScan"
           ELSE
               /\ usageMode' = "ready"
               /\ usagePresence' = nextPresence
               /\ usagePendingRescan' = FALSE
               /\ usageErrorKind' = "none"
               /\ usageLastEffect' = "none"
       ELSE
           /\ usageMode' = usageMode
           /\ usagePresence' = usagePresence
           /\ usagePendingRescan' = usagePendingRescan
           /\ usageErrorKind' = usageErrorKind
           /\ usageLastEffect' = "none"
    /\ usageLastEvent' = "scanSucceeded"

UsageScanFailed(kind) ==
    /\ RecordUsagePrev
    /\ IF usageMode = "scanning" THEN
           IF usagePendingRescan THEN
               /\ usageMode' = "scanning"
               /\ usagePresence' = usagePresence
               /\ usagePendingRescan' = FALSE
               /\ usageErrorKind' = "none"
               /\ usageLastEffect' = "startScan"
           ELSE
               /\ usageMode' = "failed"
               /\ usagePresence' = usagePresence
               /\ usagePendingRescan' = FALSE
               /\ usageErrorKind' = kind
               /\ usageLastEffect' = "none"
       ELSE
           /\ usageMode' = usageMode
           /\ usagePresence' = usagePresence
           /\ usagePendingRescan' = usagePendingRescan
           /\ usageErrorKind' = usageErrorKind
           /\ usageLastEffect' = "none"
    /\ usageLastEvent' = "scanFailed"

UsageTelemetryNext ==
    \/ UsageReset
    \/ UsageScanRequested
    \/ \E empty \in BOOLEAN : UsageScanSucceeded(empty)
    \/ \E k \in UsageScanErrorKinds : UsageScanFailed(k)

UsageTelemetrySpec == UsageTelemetryInit /\ [][UsageTelemetryNext]_UsageTelemetryVars

UsageTelemetrySafetyInvariant ==
    (* 1. Finite non-recursive state domain *)
    /\ usageMode \in UsageTelemetryModes
    /\ usagePresence \in UsageSnapshotPresences
    /\ usagePendingRescan \in BOOLEAN
    (* 2. Ready state NEVER carries presence = "none" *)
    /\ (usageMode = "ready" => usagePresence \in {"empty", "populated"})
    (* 3. Single-flight scan exclusion: scanRequested while scanning NEVER emits startScan *)
    /\ ((usagePrevMode = "scanning" /\ usageLastEvent = "scanRequested")
        => (usageLastEffect = "none" /\ usageMode = "scanning" /\ usagePendingRescan = TRUE /\ usagePresence = usagePrevPresence))
    (* 4. Snapshot preservation on failure: scanFailed NEVER wipes a prior snapshot *)
    /\ (usageLastEvent = "scanFailed"
        => usagePresence = usagePrevPresence)
    (* 5. Effect soundness: startScan is ONLY emitted when entering scanning with pendingRescan = FALSE *)
    /\ (usageLastEffect = "startScan"
        => (usageMode = "scanning" /\ usagePendingRescan = FALSE))

(***************************************************************************)
(* 5. PricingCatalogMachine                                                *)
(***************************************************************************)
PricingRemoteSources == {"modelsDev", "liteLLM"}
PricingFailureKinds == {
    "proxyBlockedFailClosed",
    "networkError",
    "httpError",
    "responseTooLarge",
    "invalidPayload",
    "implausibleCatalog"
}
PricingBaselines == {
    "bundledOnly",
    "remoteCached_modelsDev_fresh",
    "remoteCached_modelsDev_stale",
    "remoteCached_liteLLM_fresh",
    "remoteCached_liteLLM_stale"
}
PricingCatalogModes == {"idle", "refreshing", "backoff"}

IsRemoteBaseline(b) == b /= "bundledOnly"
IsFreshRemoteBaseline(b) == b \in {"remoteCached_modelsDev_fresh", "remoteCached_liteLLM_fresh"}
MakeRemoteBaseline(src, isStale) ==
    IF src = "modelsDev" THEN
        IF isStale THEN "remoteCached_modelsDev_stale" ELSE "remoteCached_modelsDev_fresh"
    ELSE
        IF isStale THEN "remoteCached_liteLLM_stale" ELSE "remoteCached_liteLLM_fresh"
ExpireBaseline(b) ==
    IF b = "remoteCached_modelsDev_fresh" THEN "remoteCached_modelsDev_stale"
    ELSE IF b = "remoteCached_liteLLM_fresh" THEN "remoteCached_liteLLM_stale"
    ELSE b

VARIABLES
    pricingMode,
    pricingBaseline,
    pricingPendingForce,
    pricingBackoffReason,
    pricingLastEffect,
    pricingPrevMode,
    pricingPrevBaseline,
    pricingLastEvent

PricingCatalogVars == <<
    pricingMode,
    pricingBaseline,
    pricingPendingForce,
    pricingBackoffReason,
    pricingLastEffect,
    pricingPrevMode,
    pricingPrevBaseline,
    pricingLastEvent
>>

PricingCatalogInit ==
    /\ pricingMode = "idle"
    /\ pricingBaseline = "bundledOnly"
    /\ pricingPendingForce = FALSE
    /\ pricingBackoffReason = "none"
    /\ pricingLastEffect = "none"
    /\ pricingPrevMode = "idle"
    /\ pricingPrevBaseline = "bundledOnly"
    /\ pricingLastEvent = "init"

RecordPricingPrev ==
    /\ pricingPrevMode' = pricingMode
    /\ pricingPrevBaseline' = pricingBaseline

PricingHydratedFromDisk(src, isStale) ==
    /\ RecordPricingPrev
    /\ IF pricingMode = "idle" THEN
           /\ pricingMode' = "idle"
           /\ pricingBaseline' = MakeRemoteBaseline(src, isStale)
       ELSE
           /\ pricingMode' = pricingMode
           /\ pricingBaseline' = pricingBaseline
    /\ pricingPendingForce' = pricingPendingForce
    /\ pricingBackoffReason' = pricingBackoffReason
    /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "hydratedFromDisk"

PricingCacheExpired ==
    /\ RecordPricingPrev
    /\ pricingMode' = pricingMode
    /\ pricingBaseline' = ExpireBaseline(pricingBaseline)
    /\ pricingPendingForce' = pricingPendingForce
    /\ pricingBackoffReason' = pricingBackoffReason
    /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "cacheExpired"

PricingAutoRefreshRequested ==
    /\ RecordPricingPrev
    /\ IF pricingMode = "idle" /\ ~IsFreshRemoteBaseline(pricingBaseline) THEN
           /\ pricingMode' = "refreshing"
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = FALSE
           /\ pricingBackoffReason' = "none"
           /\ pricingLastEffect' = "fetchRemote_auto"
       ELSE
           /\ pricingMode' = pricingMode
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = pricingPendingForce
           /\ pricingBackoffReason' = pricingBackoffReason
           /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "autoRefreshRequested"

PricingForceRefreshRequested ==
    /\ RecordPricingPrev
    /\ IF pricingMode \in {"idle", "backoff"} THEN
           /\ pricingMode' = "refreshing"
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = FALSE
           /\ pricingBackoffReason' = "none"
           /\ pricingLastEffect' = "fetchRemote_force"
       ELSE
           /\ pricingMode' = "refreshing"
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = TRUE
           /\ pricingBackoffReason' = "none"
           /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "forceRefreshRequested"

PricingRefreshSucceeded(src) ==
    LET nextBase == MakeRemoteBaseline(src, FALSE) IN
    /\ RecordPricingPrev
    /\ IF pricingMode = "refreshing" THEN
           IF pricingPendingForce THEN
               /\ pricingMode' = "refreshing"
               /\ pricingBaseline' = nextBase
               /\ pricingPendingForce' = FALSE
               /\ pricingBackoffReason' = "none"
               /\ pricingLastEffect' = "fetchRemote_force"
           ELSE
               /\ pricingMode' = "idle"
               /\ pricingBaseline' = nextBase
               /\ pricingPendingForce' = FALSE
               /\ pricingBackoffReason' = "none"
               /\ pricingLastEffect' = "none"
       ELSE
           /\ pricingMode' = pricingMode
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = pricingPendingForce
           /\ pricingBackoffReason' = pricingBackoffReason
           /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "refreshSucceeded"

PricingRefreshNotModified(src) ==
    LET nextBase == IF pricingBaseline = "bundledOnly" THEN "bundledOnly" ELSE MakeRemoteBaseline(src, FALSE) IN
    /\ RecordPricingPrev
    /\ IF pricingMode = "refreshing" THEN
           IF pricingPendingForce THEN
               /\ pricingMode' = "refreshing"
               /\ pricingBaseline' = nextBase
               /\ pricingPendingForce' = FALSE
               /\ pricingBackoffReason' = "none"
               /\ pricingLastEffect' = "fetchRemote_force"
           ELSE
               /\ pricingMode' = "idle"
               /\ pricingBaseline' = nextBase
               /\ pricingPendingForce' = FALSE
               /\ pricingBackoffReason' = "none"
               /\ pricingLastEffect' = "none"
       ELSE
           /\ pricingMode' = pricingMode
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = pricingPendingForce
           /\ pricingBackoffReason' = pricingBackoffReason
           /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "refreshNotModified"

PricingRefreshFailed(reason) ==
    /\ RecordPricingPrev
    /\ IF pricingMode = "refreshing" THEN
           IF pricingPendingForce THEN
               /\ pricingMode' = "refreshing"
               /\ pricingBaseline' = pricingBaseline
               /\ pricingPendingForce' = FALSE
               /\ pricingBackoffReason' = "none"
               /\ pricingLastEffect' = "fetchRemote_force"
           ELSE
               /\ pricingMode' = "backoff"
               /\ pricingBaseline' = pricingBaseline
               /\ pricingPendingForce' = FALSE
               /\ pricingBackoffReason' = reason
               /\ pricingLastEffect' = "none"
       ELSE
           /\ pricingMode' = pricingMode
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = pricingPendingForce
           /\ pricingBackoffReason' = pricingBackoffReason
           /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "refreshFailed"

PricingBackoffElapsed ==
    /\ RecordPricingPrev
    /\ IF pricingMode = "backoff" THEN
           /\ pricingMode' = "idle"
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = FALSE
           /\ pricingBackoffReason' = "none"
           /\ pricingLastEffect' = "none"
       ELSE
           /\ pricingMode' = pricingMode
           /\ pricingBaseline' = pricingBaseline
           /\ pricingPendingForce' = pricingPendingForce
           /\ pricingBackoffReason' = pricingBackoffReason
           /\ pricingLastEffect' = "none"
    /\ pricingLastEvent' = "backoffElapsed"

PricingCatalogNext ==
    \/ \E s \in PricingRemoteSources, st \in BOOLEAN : PricingHydratedFromDisk(s, st)
    \/ PricingCacheExpired
    \/ PricingAutoRefreshRequested
    \/ PricingForceRefreshRequested
    \/ \E s \in PricingRemoteSources : PricingRefreshSucceeded(s)
    \/ \E s \in PricingRemoteSources : PricingRefreshNotModified(s)
    \/ \E r \in PricingFailureKinds : PricingRefreshFailed(r)
    \/ PricingBackoffElapsed

PricingCatalogSpec == PricingCatalogInit /\ [][PricingCatalogNext]_PricingCatalogVars

PricingCatalogSafetyInvariant ==
    (* 1. Finite non-recursive state domain (5 baselines x {idle, refreshing[2], backoff[6]} = 45 states) *)
    /\ pricingMode \in PricingCatalogModes
    /\ pricingBaseline \in PricingBaselines
    /\ pricingPendingForce \in BOOLEAN
    (* 2. Non-degradation: once remoteCached, NO event EVER downgrades baseline back to bundledOnly *)
    /\ (IsRemoteBaseline(pricingPrevBaseline) => IsRemoteBaseline(pricingBaseline))
    (* 3. Single-flight exclusion: refresh requests while already refreshing NEVER emit fetchRemote *)
    /\ ((pricingPrevMode = "refreshing" /\ pricingLastEvent \in {"autoRefreshRequested", "forceRefreshRequested"})
        => pricingLastEffect = "none")
    (* 4. Backoff compliance: autoRefreshRequested in backoff NEVER fetches *)
    /\ ((pricingPrevMode = "backoff" /\ pricingLastEvent = "autoRefreshRequested")
        => (pricingMode = "backoff" /\ pricingLastEffect = "none"))
    (* 5. Fresh cache short-circuit: autoRefreshRequested on fresh remote cache is a no-op *)
    /\ ((pricingPrevMode = "idle" /\ IsFreshRemoteBaseline(pricingPrevBaseline) /\ pricingLastEvent = "autoRefreshRequested")
        => (pricingMode = "idle" /\ pricingLastEffect = "none"))
    (* 6. 304 Not Modified honesty: bundledOnly baseline NEVER becomes remoteCached via 304 *)
    /\ ((pricingPrevMode = "refreshing" /\ pricingPrevBaseline = "bundledOnly" /\ pricingLastEvent = "refreshNotModified")
        => pricingBaseline = "bundledOnly")
    (* 7. Effect soundness: fetchRemote is ONLY emitted when entering refreshing with pendingForce = FALSE *)
    /\ (pricingLastEffect \in {"fetchRemote_auto", "fetchRemote_force"}
        => (pricingMode = "refreshing" /\ pricingPendingForce = FALSE))

(***************************************************************************)
(* 6. AppUpdateMachine                                                     *)
(***************************************************************************)
UpdateOrigins == {"automatic", "manual"}
UpdateBaselines == {
    "none",
    "available",
    "stagedReady",
    "stagedReadyWithNewerAvailable",
    "openedInstaller"
}
IsStagedReadyBaseline(b) == b \in {"stagedReady", "stagedReadyWithNewerAvailable"}

UpdateStages == {
    "downloading",
    "verifyingChecksum",
    "mountingDMG",
    "verifyingSignature",
    "stagingApp",
    "schedulingSwap"
}
StageIndex(s) ==
    CASE s = "downloading"        -> 0
      [] s = "verifyingChecksum"  -> 1
      [] s = "mountingDMG"        -> 2
      [] s = "verifyingSignature" -> 3
      [] s = "stagingApp"         -> 4
      [] s = "schedulingSwap"     -> 5

UpdateFailureKinds == {
    "proxyBlockedFailClosed",
    "networkError",
    "rateLimited",
    "checksumFailed",
    "signatureFailed",
    "installFailed"
}
UpdateModes == {
    "idle",
    "upToDate",
    "checking",
    "downloading",
    "backoff",
    "failed",
    "launchingRelaunchSwap",
    "relaunchScheduled",
    "installOnQuitCompleted"
}
IsTerminalSwapMode(m) == m \in {"relaunchScheduled", "installOnQuitCompleted"}

UpdateEffects == {
    "none",
    "performCheck_auto",
    "performCheck_manual",
    "performStageDownload_auto",
    "performStageDownload_manual",
    "launchRelaunchSwap",
    "performSyncSwapOnQuit"
}

VARIABLES
    updateMode,
    updateOrigin,
    updateBaseline,
    updateStage,
    updatePendingManual,
    updateFailureKind,
    updateLastEffect,
    updatePrevMode,
    updatePrevBaseline,
    updatePrevOrigin,
    updatePrevStage,
    updatePrevPendingManual,
    updateLastEvent

AppUpdateVars == <<
    updateMode,
    updateOrigin,
    updateBaseline,
    updateStage,
    updatePendingManual,
    updateFailureKind,
    updateLastEffect,
    updatePrevMode,
    updatePrevBaseline,
    updatePrevOrigin,
    updatePrevStage,
    updatePrevPendingManual,
    updateLastEvent
>>

AppUpdateInit ==
    /\ updateMode = "idle"
    /\ updateOrigin = "automatic"
    /\ updateBaseline = "none"
    /\ updateStage = "downloading"
    /\ updatePendingManual = FALSE
    /\ updateFailureKind = "none"
    /\ updateLastEffect = "none"
    /\ updatePrevMode = "idle"
    /\ updatePrevBaseline = "none"
    /\ updatePrevOrigin = "automatic"
    /\ updatePrevStage = "downloading"
    /\ updatePrevPendingManual = FALSE
    /\ updateLastEvent = "init"

RecordUpdatePrev ==
    /\ updatePrevMode' = updateMode
    /\ updatePrevBaseline' = updateBaseline
    /\ updatePrevOrigin' = updateOrigin
    /\ updatePrevStage' = updateStage
    /\ updatePrevPendingManual' = updatePendingManual

UpdateNoOp(ev) ==
    /\ RecordUpdatePrev
    /\ updateMode' = updateMode
    /\ updateOrigin' = updateOrigin
    /\ updateBaseline' = updateBaseline
    /\ updateStage' = updateStage
    /\ updatePendingManual' = updatePendingManual
    /\ updateFailureKind' = updateFailureKind
    /\ updateLastEffect' = "none"
    /\ updateLastEvent' = ev

UpdateReset ==
    /\ RecordUpdatePrev
    /\ updateMode' = "idle"
    /\ updateOrigin' = "automatic"
    /\ updateBaseline' = "none"
    /\ updateStage' = "downloading"
    /\ updatePendingManual' = FALSE
    /\ updateFailureKind' = "none"
    /\ updateLastEffect' = "none"
    /\ updateLastEvent' = "reset"

UpdateHydrateStagedReady ==
    IF ~IsTerminalSwapMode(updateMode) /\ updateMode \in {"idle", "upToDate"} /\ updateBaseline = "none" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "idle"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = "stagedReady"
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "hydrateStagedReady"
    ELSE IF updateMode = "checking" /\ updateBaseline = "none" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "checking"
        /\ updateOrigin' = updateOrigin
        /\ updateBaseline' = "stagedReady"
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = updatePendingManual
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "hydrateStagedReady"
    ELSE
        UpdateNoOp("hydrateStagedReady")

UpdateInvalidateStaged ==
    IF updateMode \in {"idle", "backoff", "failed"} /\ IsStagedReadyBaseline(updateBaseline) THEN
        /\ RecordUpdatePrev
        /\ updateMode' = updateMode
        /\ updateOrigin' = updateOrigin
        /\ updateBaseline' = "none"
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = updateFailureKind
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "invalidateStaged"
    ELSE
        UpdateNoOp("invalidateStaged")

UpdateAutoCheckRequested ==
    IF updateMode \in {"idle", "upToDate"} THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "checking"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = IF updateMode = "upToDate" THEN "none" ELSE updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "performCheck_auto"
        /\ updateLastEvent' = "autoCheckRequested"
    ELSE
        UpdateNoOp("autoCheckRequested")

UpdateManualCheckRequested ==
    IF updateMode \in {"idle", "backoff", "failed", "upToDate"} THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "checking"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = IF updateMode = "upToDate" THEN "none" ELSE updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "performCheck_manual"
        /\ updateLastEvent' = "manualCheckRequested"
    ELSE IF updateMode = "checking" /\ updateOrigin = "automatic" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "checking"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = TRUE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "manualCheckRequested"
    ELSE
        UpdateNoOp("manualCheckRequested")

UpdateCancelRequested(automaticOnly) ==
    LET ev == IF automaticOnly THEN "cancelRequested_autoOnly" ELSE "cancelRequested_all" IN
    IF automaticOnly /\ updateMode = "checking" /\ updateOrigin = "automatic" /\ updatePendingManual THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "checking"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "performCheck_manual"
        /\ updateLastEvent' = ev
    ELSE IF (automaticOnly /\ updateMode \in {"checking", "downloading"} /\ updateOrigin = "automatic")
         \/ (~automaticOnly /\ updateMode \in {"checking", "downloading"}) THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "idle"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = ev
    ELSE
        UpdateNoOp(ev)

UpdateCheckUpToDate ==
    IF updateMode = "checking" THEN
        IF updatePendingManual THEN
            /\ RecordUpdatePrev
            /\ updateMode' = "checking"
            /\ updateOrigin' = "manual"
            /\ updateBaseline' = updateBaseline
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "performCheck_manual"
            /\ updateLastEvent' = "checkUpToDate"
        ELSE IF IsStagedReadyBaseline(updateBaseline) THEN
            /\ RecordUpdatePrev
            /\ updateMode' = "idle"
            /\ updateOrigin' = "automatic"
            /\ updateBaseline' = "stagedReady"
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "none"
            /\ updateLastEvent' = "checkUpToDate"
        ELSE
            /\ RecordUpdatePrev
            /\ updateMode' = "upToDate"
            /\ updateOrigin' = "automatic"
            /\ updateBaseline' = "none"
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "none"
            /\ updateLastEvent' = "checkUpToDate"
    ELSE
        UpdateNoOp("checkUpToDate")

UpdateCheckFoundUpdate(autoDownload, supersedesStaged) ==
    IF updateMode = "checking" THEN
        LET nextBaseline ==
            IF IsStagedReadyBaseline(updateBaseline) THEN
                IF supersedesStaged THEN "stagedReadyWithNewerAvailable" ELSE updateBaseline
            ELSE
                "available"
        IN
        IF updatePendingManual THEN
            /\ RecordUpdatePrev
            /\ updateMode' = "checking"
            /\ updateOrigin' = "manual"
            /\ updateBaseline' = nextBaseline
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "performCheck_manual"
            /\ updateLastEvent' = "checkFoundUpdate"
        ELSE IF updateOrigin = "automatic" /\ autoDownload THEN
            /\ RecordUpdatePrev
            /\ updateMode' = "downloading"
            /\ updateOrigin' = "automatic"
            /\ updateBaseline' = nextBaseline
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "performStageDownload_auto"
            /\ updateLastEvent' = "checkFoundUpdate"
        ELSE
            /\ RecordUpdatePrev
            /\ updateMode' = "idle"
            /\ updateOrigin' = "automatic"
            /\ updateBaseline' = nextBaseline
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "none"
            /\ updateLastEvent' = "checkFoundUpdate"
    ELSE
        UpdateNoOp("checkFoundUpdate")

UpdateCheckFailed(reason) ==
    IF updateMode = "checking" THEN
        IF updatePendingManual THEN
            /\ RecordUpdatePrev
            /\ updateMode' = "checking"
            /\ updateOrigin' = "manual"
            /\ updateBaseline' = updateBaseline
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "performCheck_manual"
            /\ updateLastEvent' = "checkFailed"
        ELSE
            /\ RecordUpdatePrev
            /\ updateMode' = IF updateOrigin = "automatic" THEN "backoff" ELSE "failed"
            /\ updateOrigin' = updateOrigin
            /\ updateBaseline' = updateBaseline
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = reason
            /\ updateLastEffect' = "none"
            /\ updateLastEvent' = "checkFailed"
    ELSE
        UpdateNoOp("checkFailed")

UpdateManualInstallRequested ==
    IF updateMode \in {"idle", "backoff", "failed"} /\ updateBaseline \in {"available", "stagedReadyWithNewerAvailable"} THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "downloading"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "performStageDownload_manual"
        /\ updateLastEvent' = "manualInstallRequested"
    ELSE IF updateMode \in {"idle", "backoff", "failed"} /\ updateBaseline = "stagedReady" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "launchingRelaunchSwap"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = "stagedReady"
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "launchRelaunchSwap"
        /\ updateLastEvent' = "manualInstallRequested"
    ELSE
        UpdateNoOp("manualInstallRequested")

UpdateStageAdvanced(nextStage) ==
    IF updateMode = "downloading" /\ StageIndex(nextStage) >= StageIndex(updateStage) THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "downloading"
        /\ updateOrigin' = updateOrigin
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = nextStage
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "stageAdvanced"
    ELSE
        UpdateNoOp("stageAdvanced")

UpdateDownloadStagedReady(relaunchImmediately) ==
    IF updateMode = "downloading" THEN
        IF updateOrigin = "manual" /\ relaunchImmediately THEN
            /\ RecordUpdatePrev
            /\ updateMode' = "launchingRelaunchSwap"
            /\ updateOrigin' = "manual"
            /\ updateBaseline' = "stagedReady"
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "launchRelaunchSwap"
            /\ updateLastEvent' = "downloadStagedReady"
        ELSE
            /\ RecordUpdatePrev
            /\ updateMode' = "idle"
            /\ updateOrigin' = "automatic"
            /\ updateBaseline' = "stagedReady"
            /\ updateStage' = "downloading"
            /\ updatePendingManual' = FALSE
            /\ updateFailureKind' = "none"
            /\ updateLastEffect' = "none"
            /\ updateLastEvent' = "downloadStagedReady"
    ELSE
        UpdateNoOp("downloadStagedReady")

UpdateDownloadOpenedInstaller ==
    IF updateMode = "downloading" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "idle"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' =
            IF updateOrigin = "manual" /\ ~IsStagedReadyBaseline(updateBaseline)
            THEN "openedInstaller"
            ELSE updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "downloadOpenedInstaller"
    ELSE
        UpdateNoOp("downloadOpenedInstaller")

UpdateDownloadSkippedNonWritableTarget ==
    IF updateMode = "downloading" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "idle"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "downloadSkippedNonWritableTarget"
    ELSE
        UpdateNoOp("downloadSkippedNonWritableTarget")

UpdateDownloadFailed(reason) ==
    IF updateMode = "downloading" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = IF updateOrigin = "automatic" THEN "backoff" ELSE "failed"
        /\ updateOrigin' = updateOrigin
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = reason
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "downloadFailed"
    ELSE
        UpdateNoOp("downloadFailed")

UpdateRelaunchStagedRequested ==
    IF updateMode \in {"idle", "backoff", "failed"} /\ IsStagedReadyBaseline(updateBaseline) THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "launchingRelaunchSwap"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "launchRelaunchSwap"
        /\ updateLastEvent' = "relaunchStagedRequested"
    ELSE
        UpdateNoOp("relaunchStagedRequested")

UpdateRelaunchSwapScriptLaunched ==
    IF updateMode = "launchingRelaunchSwap" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "relaunchScheduled"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = "none"
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "relaunchSwapScriptLaunched"
    ELSE
        UpdateNoOp("relaunchSwapScriptLaunched")

UpdateRelaunchSwapFailed(reason) ==
    IF updateMode = "launchingRelaunchSwap" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "failed"
        /\ updateOrigin' = "manual"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = reason
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "relaunchSwapFailed"
    ELSE
        UpdateNoOp("relaunchSwapFailed")

UpdateAppWillTerminate(isPoweringOff) ==
    LET ev == IF isPoweringOff THEN "appWillTerminate_powerOff" ELSE "appWillTerminate_clean" IN
    IF ~isPoweringOff /\ updateMode \in {"idle", "backoff", "failed", "launchingRelaunchSwap"} /\ IsStagedReadyBaseline(updateBaseline) THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "installOnQuitCompleted"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = "none"
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "performSyncSwapOnQuit"
        /\ updateLastEvent' = ev
    ELSE
        UpdateNoOp(ev)

UpdateProxyRouteRecovered ==
    IF updateMode \in {"backoff", "failed"} /\ updateFailureKind = "proxyBlockedFailClosed" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "idle"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "proxyRouteRecovered"
    ELSE
        UpdateNoOp("proxyRouteRecovered")

UpdateBackoffElapsed ==
    IF updateMode = "backoff" THEN
        /\ RecordUpdatePrev
        /\ updateMode' = "idle"
        /\ updateOrigin' = "automatic"
        /\ updateBaseline' = updateBaseline
        /\ updateStage' = "downloading"
        /\ updatePendingManual' = FALSE
        /\ updateFailureKind' = "none"
        /\ updateLastEffect' = "none"
        /\ updateLastEvent' = "backoffElapsed"
    ELSE
        UpdateNoOp("backoffElapsed")

AppUpdateNext ==
    \/ UpdateReset
    \/ UpdateHydrateStagedReady
    \/ UpdateInvalidateStaged
    \/ UpdateAutoCheckRequested
    \/ UpdateManualCheckRequested
    \/ \E autoOnly \in BOOLEAN : UpdateCancelRequested(autoOnly)
    \/ UpdateCheckUpToDate
    \/ \E autoDownload \in BOOLEAN, supersedes \in BOOLEAN : UpdateCheckFoundUpdate(autoDownload, supersedes)
    \/ \E r \in UpdateFailureKinds : UpdateCheckFailed(r)
    \/ UpdateManualInstallRequested
    \/ \E st \in UpdateStages : UpdateStageAdvanced(st)
    \/ \E relaunchNow \in BOOLEAN : UpdateDownloadStagedReady(relaunchNow)
    \/ UpdateDownloadOpenedInstaller
    \/ UpdateDownloadSkippedNonWritableTarget
    \/ \E r \in UpdateFailureKinds : UpdateDownloadFailed(r)
    \/ UpdateRelaunchStagedRequested
    \/ UpdateRelaunchSwapScriptLaunched
    \/ \E r \in UpdateFailureKinds : UpdateRelaunchSwapFailed(r)
    \/ \E powerOff \in BOOLEAN : UpdateAppWillTerminate(powerOff)
    \/ UpdateProxyRouteRecovered
    \/ UpdateBackoffElapsed

AppUpdateSpec == AppUpdateInit /\ [][AppUpdateNext]_AppUpdateVars

AppUpdateSafetyInvariant ==
    (* 1. Strictly finite non-recursive control-plane domain across ALL declared variables *)
    /\ updateMode \in UpdateModes
    /\ updateOrigin \in UpdateOrigins
    /\ updateBaseline \in UpdateBaselines
    /\ updateStage \in UpdateStages
    /\ updatePendingManual \in BOOLEAN
    /\ updateFailureKind \in (UpdateFailureKinds \cup {"none"})
    /\ updateLastEffect \in UpdateEffects
    /\ updatePrevMode \in UpdateModes
    /\ updatePrevBaseline \in UpdateBaselines
    /\ updatePrevOrigin \in UpdateOrigins
    /\ updatePrevStage \in UpdateStages
    /\ updatePrevPendingManual \in BOOLEAN
    (* 2. Structural consistency across mode, origin, baseline, stage, pendingManual & failureKind *)
    /\ (updateMode \in {"upToDate", "relaunchScheduled", "installOnQuitCompleted"} => updateBaseline = "none")
    /\ (updateMode = "launchingRelaunchSwap" => IsStagedReadyBaseline(updateBaseline))
    /\ (updatePendingManual => (updateMode = "checking" /\ updateOrigin = "automatic"))
    /\ ((updateMode \in {"backoff", "failed"}) <=> (updateFailureKind \in UpdateFailureKinds))
    /\ (updateMode /= "downloading" => updateStage = "downloading")
    (* 3. Staged non-degradation: stagedReady / stagedReadyWithNewerAvailable is never lost by failures, backoff, cancel, or upToDate *)
    /\ ((IsStagedReadyBaseline(updatePrevBaseline)
            /\ updateLastEvent \notin {"reset", "invalidateStaged", "relaunchSwapScriptLaunched", "appWillTerminate_clean"})
        => (IsStagedReadyBaseline(updateBaseline) \/ IsTerminalSwapMode(updateMode)))
    (* 4. Coalesced manual check preservation across completion, check failure, and automatic-only cancel *)
    /\ ((updatePrevMode = "checking" /\ updatePrevOrigin = "automatic" /\ updatePrevPendingManual
            /\ updateLastEvent \in {"checkUpToDate", "checkFoundUpdate", "checkFailed", "cancelRequested_autoOnly"})
        => (updateMode = "checking" /\ updateOrigin = "manual" /\ ~updatePendingManual /\ updateLastEffect = "performCheck_manual"))
    (* 5. Automatic silence, backoff compliance & manual never enters backoff *)
    /\ ((updatePrevMode = "backoff" /\ updateLastEvent = "autoCheckRequested")
        => (updateMode = "backoff" /\ updateLastEffect = "none"))
    /\ ((updatePrevMode = "checking" /\ updatePrevOrigin = "automatic" /\ ~updatePrevPendingManual /\ updateLastEvent = "checkFailed")
        => (updateMode = "backoff" /\ updateFailureKind \in UpdateFailureKinds))
    /\ ((updatePrevMode = "downloading" /\ updatePrevOrigin = "automatic" /\ updateLastEvent = "downloadFailed")
        => (updateMode = "backoff" /\ updateFailureKind \in UpdateFailureKinds))
    /\ ((updatePrevMode = "checking" /\ updatePrevOrigin = "manual" /\ updateLastEvent = "checkFailed")
        => (updateMode = "failed" /\ updateFailureKind \in UpdateFailureKinds))
    /\ ((updatePrevMode = "downloading" /\ updatePrevOrigin = "manual" /\ updateLastEvent = "downloadFailed")
        => (updateMode = "failed" /\ updateFailureKind \in UpdateFailureKinds))
    (* 6. Two-phase relaunch non-lockout & zero double-swap terminal lock *)
    /\ ((updatePrevMode = "launchingRelaunchSwap" /\ updateLastEvent = "relaunchSwapFailed")
        => (updateMode = "failed" /\ updateBaseline = updatePrevBaseline /\ IsStagedReadyBaseline(updateBaseline) /\ updateFailureKind \in UpdateFailureKinds /\ updateLastEffect = "none"))
    /\ ((IsTerminalSwapMode(updatePrevMode) /\ updateLastEvent /= "reset")
        => (updateMode = updatePrevMode /\ updateLastEffect = "none"))
    (* 7. Power-off safety: system power-off NEVER triggers synchronous swap on quit *)
    /\ (updateLastEvent = "appWillTerminate_powerOff"
        => (updateLastEffect /= "performSyncSwapOnQuit"
            /\ (updatePrevMode = "installOnQuitCompleted" \/ updateMode /= "installOnQuitCompleted")))
    (* 8. Effect soundness & monotonic stage progression *)
    /\ (updateLastEffect = "performCheck_auto" => (updateMode = "checking" /\ updateOrigin = "automatic" /\ ~updatePendingManual))
    /\ (updateLastEffect = "performCheck_manual" => (updateMode = "checking" /\ updateOrigin = "manual" /\ ~updatePendingManual))
    /\ (updateLastEffect = "performStageDownload_auto" => (updateMode = "downloading" /\ updateOrigin = "automatic" /\ updateStage = "downloading"))
    /\ (updateLastEffect = "performStageDownload_manual" => (updateMode = "downloading" /\ updateOrigin = "manual" /\ updateStage = "downloading"))
    /\ (updateLastEffect = "launchRelaunchSwap" => (updateMode = "launchingRelaunchSwap" /\ IsStagedReadyBaseline(updateBaseline)))
    /\ (updateLastEffect = "performSyncSwapOnQuit" => updateMode = "installOnQuitCompleted")
    /\ ((updatePrevMode = "downloading" /\ updateMode = "downloading" /\ updateLastEvent = "stageAdvanced")
        => StageIndex(updateStage) >= StageIndex(updatePrevStage))

(***************************************************************************)
(* 7. NetworkDiagnosticsMachine (Bounded Equivalence Abstraction)          *)
(***************************************************************************)
DiagProbeIDs == 0..4
DiagStates == {"untested", "running", "canceling", "completed", "stale"}
DiagTriggers == {"manual", "preLaunchGate"}
DiagInvalidationReasons == {"proxyConfigChanged", "targetAppChanged", "launchPolicyChanged"}
DiagFailOutcomes == {
    "fail_unreachable",
    "fail_httpOnlyPort",
    "fail_authRequired",
    "fail_egressBlocked",
    "fail_internetFailed",
    "fail_policyViolation",
    "fail_originalAppRunning",
    "fail_targetUnavailable"
}
DiagFinishedOutcomes == {"pass", "warn", "skipped"} \cup DiagFailOutcomes
DiagRowPhases == {"idle", "queued", "running"} \cup DiagFinishedOutcomes
DiagVerdicts == {"none", "ready", "restricted", "blocked"}
DiagEffects == {"none", "beginExecution", "cancelExecution", "notifyVerdict", "notifyCancelled"}

DiagIsFinished(p) == p \in DiagFinishedOutcomes
DiagIsFail(p) == p \in DiagFailOutcomes
DiagAllFinished(rows) == \A i \in DiagProbeIDs : DiagIsFinished(rows[i])
DiagIdleRows == [i \in DiagProbeIDs |-> "idle"]
DiagInitialRunningRows == [i \in DiagProbeIDs |-> IF i = 0 THEN "running" ELSE "queued"]
DiagToggleRunID(id) == IF id = 1 THEN 2 ELSE 1

DiagFailPhaseForReason(br) ==
    CASE br = "unreachable"        -> "fail_unreachable"
      [] br = "httpOnlyPort"       -> "fail_httpOnlyPort"
      [] br = "authRequired"       -> "fail_authRequired"
      [] br = "egressBlocked"      -> "fail_egressBlocked"
      [] br = "policyViolation"    -> "fail_policyViolation"
      [] br = "originalAppRunning" -> "fail_originalAppRunning"
      [] br = "targetUnavailable"  -> "fail_targetUnavailable"
      [] OTHER                     -> "fail_internetFailed"

DiagCanonicalRowsForVerdict(v, br) ==
    IF v = "ready" THEN
        [i \in DiagProbeIDs |-> "pass"]
    ELSE IF v = "restricted" THEN
        [i \in DiagProbeIDs |-> IF i = 1 THEN "warn" ELSE "pass"]
    ELSE IF v = "blocked" THEN
        [i \in DiagProbeIDs |-> IF i = 0 THEN DiagFailPhaseForReason(br)
                                ELSE IF i \in {1, 2, 3} THEN "skipped"
                                ELSE "pass"]
    ELSE
        DiagIdleRows

DiagReduceVerdict(rows) ==
    IF \E i \in DiagProbeIDs : DiagIsFail(rows[i]) THEN "blocked"
    ELSE IF rows[4] /= "pass" \/ ~(\E i \in DiagProbeIDs : rows[i] = "pass") THEN "blocked"
    ELSE IF \E i \in DiagProbeIDs : rows[i] = "warn" THEN "restricted"
    ELSE "ready"

DiagFirstFailReason(rows) ==
    LET failIndices == {i \in DiagProbeIDs : DiagIsFail(rows[i])} IN
    IF failIndices = {} THEN
        IF rows[4] /= "pass" \/ ~(\E i \in DiagProbeIDs : rows[i] = "pass")
        THEN "internetFailed"
        ELSE "none"
    ELSE
        LET firstIdx == CHOOSE i \in failIndices : \A j \in failIndices : i <= j
            phase == rows[firstIdx]
        IN CASE phase = "fail_unreachable"        -> "unreachable"
             [] phase = "fail_httpOnlyPort"       -> "httpOnlyPort"
             [] phase = "fail_authRequired"       -> "authRequired"
             [] phase = "fail_egressBlocked"      -> "egressBlocked"
             [] phase = "fail_internetFailed"     -> "internetFailed"
             [] phase = "fail_policyViolation"    -> "policyViolation"
             [] phase = "fail_originalAppRunning" -> "originalAppRunning"
             [] phase = "fail_targetUnavailable"  -> "targetUnavailable"
             [] OTHER                             -> "internetFailed"

VARIABLES
    diagState,
    diagActiveRunID,
    diagNextRunID,
    diagTrigger,
    diagRows,
    diagInvalidatedDuringCancel,
    diagHasPrevious,
    diagPreviousVerdict,
    diagPreviousBlockReason,
    diagVerdict,
    diagBlockReason,
    diagLastEffect,
    diagPrevState,
    diagPrevActiveRunID,
    diagPrevInvalidatedDuringCancel,
    diagLastEvent,
    diagLastEventRunID

DiagVars == <<
    diagState,
    diagActiveRunID,
    diagNextRunID,
    diagTrigger,
    diagRows,
    diagInvalidatedDuringCancel,
    diagHasPrevious,
    diagPreviousVerdict,
    diagPreviousBlockReason,
    diagVerdict,
    diagBlockReason,
    diagLastEffect,
    diagPrevState,
    diagPrevActiveRunID,
    diagPrevInvalidatedDuringCancel,
    diagLastEvent,
    diagLastEventRunID
>>

DiagInit ==
    /\ diagState = "untested"
    /\ diagActiveRunID = 0
    /\ diagNextRunID = 1
    /\ diagTrigger = "manual"
    /\ diagRows = DiagIdleRows
    /\ diagInvalidatedDuringCancel = FALSE
    /\ diagHasPrevious = FALSE
    /\ diagPreviousVerdict = "none"
    /\ diagPreviousBlockReason = "none"
    /\ diagVerdict = "none"
    /\ diagBlockReason = "none"
    /\ diagLastEffect = "none"
    /\ diagPrevState = "untested"
    /\ diagPrevActiveRunID = 0
    /\ diagPrevInvalidatedDuringCancel = FALSE
    /\ diagLastEvent = "init"
    /\ diagLastEventRunID = 0

RecordDiagPrev ==
    /\ diagPrevState' = diagState
    /\ diagPrevActiveRunID' = diagActiveRunID
    /\ diagPrevInvalidatedDuringCancel' = diagInvalidatedDuringCancel

DiagNoOp(ev, evRunID) ==
    /\ RecordDiagPrev
    /\ UNCHANGED <<
           diagState,
           diagActiveRunID,
           diagNextRunID,
           diagTrigger,
           diagRows,
           diagInvalidatedDuringCancel,
           diagHasPrevious,
           diagPreviousVerdict,
           diagPreviousBlockReason,
           diagVerdict,
           diagBlockReason
       >>
    /\ diagLastEffect' = "none"
    /\ diagLastEvent' = ev
    /\ diagLastEventRunID' = evRunID

DiagReset ==
    /\ RecordDiagPrev
    /\ diagState' = "untested"
    /\ diagActiveRunID' = 0
    /\ diagNextRunID' = diagNextRunID
    /\ diagTrigger' = "manual"
    /\ diagRows' = DiagIdleRows
    /\ diagInvalidatedDuringCancel' = FALSE
    /\ diagHasPrevious' = FALSE
    /\ diagPreviousVerdict' = "none"
    /\ diagPreviousBlockReason' = "none"
    /\ diagVerdict' = "none"
    /\ diagBlockReason' = "none"
    /\ diagLastEffect' = "none"
    /\ diagLastEvent' = "reset"
    /\ diagLastEventRunID' = 0

DiagStart(trigger) ==
    IF diagState \in {"untested", "completed", "stale"} THEN
        LET allocated == diagNextRunID
            keepPrev  == (diagState = "completed")
        IN
        /\ RecordDiagPrev
        /\ diagState' = "running"
        /\ diagActiveRunID' = allocated
        /\ diagNextRunID' = DiagToggleRunID(allocated)
        /\ diagTrigger' = trigger
        /\ diagRows' = DiagInitialRunningRows
        /\ diagInvalidatedDuringCancel' = FALSE
        /\ diagHasPrevious' = keepPrev
        /\ diagPreviousVerdict' = IF keepPrev THEN diagVerdict ELSE "none"
        /\ diagPreviousBlockReason' = IF keepPrev THEN diagBlockReason ELSE "none"
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "beginExecution"
        /\ diagLastEvent' = "start"
        /\ diagLastEventRunID' = allocated
    ELSE
        DiagNoOp("start", 0)

DiagProbeStarted(runID, probe) ==
    IF diagState = "running" /\ runID = diagActiveRunID /\ ~DiagIsFinished(diagRows[probe]) THEN
        /\ RecordDiagPrev
        /\ diagState' = "running"
        /\ diagActiveRunID' = diagActiveRunID
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = [diagRows EXCEPT ![probe] = "running"]
        /\ diagInvalidatedDuringCancel' = FALSE
        /\ diagHasPrevious' = diagHasPrevious
        /\ diagPreviousVerdict' = diagPreviousVerdict
        /\ diagPreviousBlockReason' = diagPreviousBlockReason
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "none"
        /\ diagLastEvent' = "probeStarted"
        /\ diagLastEventRunID' = runID
    ELSE
        DiagNoOp("probeStarted", runID)

DiagProbeCompleted(runID, probe, outcome) ==
    IF diagState = "running" /\ runID = diagActiveRunID /\ ~DiagIsFinished(diagRows[probe]) THEN
        /\ RecordDiagPrev
        /\ diagState' = "running"
        /\ diagActiveRunID' = diagActiveRunID
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = [diagRows EXCEPT ![probe] = outcome]
        /\ diagInvalidatedDuringCancel' = FALSE
        /\ diagHasPrevious' = diagHasPrevious
        /\ diagPreviousVerdict' = diagPreviousVerdict
        /\ diagPreviousBlockReason' = diagPreviousBlockReason
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "none"
        /\ diagLastEvent' = "probeCompleted"
        /\ diagLastEventRunID' = runID
    ELSE
        DiagNoOp("probeCompleted", runID)

DiagFinishRun(runID) ==
    IF diagState = "running" /\ runID = diagActiveRunID /\ DiagAllFinished(diagRows) THEN
        LET reduced == DiagReduceVerdict(diagRows)
            reason  == DiagFirstFailReason(diagRows)
        IN
        /\ RecordDiagPrev
        /\ diagState' = "completed"
        /\ diagActiveRunID' = 0
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = diagRows
        /\ diagInvalidatedDuringCancel' = FALSE
        /\ diagHasPrevious' = FALSE
        /\ diagPreviousVerdict' = "none"
        /\ diagPreviousBlockReason' = "none"
        /\ diagVerdict' = reduced
        /\ diagBlockReason' = reason
        /\ diagLastEffect' = "notifyVerdict"
        /\ diagLastEvent' = "finishRun"
        /\ diagLastEventRunID' = runID
    ELSE
        DiagNoOp("finishRun", runID)

DiagRequestCancel ==
    IF diagState = "running" THEN
        /\ RecordDiagPrev
        /\ diagState' = "canceling"
        /\ diagActiveRunID' = diagActiveRunID
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = DiagIdleRows
        /\ diagInvalidatedDuringCancel' = FALSE
        /\ diagHasPrevious' = diagHasPrevious
        /\ diagPreviousVerdict' = diagPreviousVerdict
        /\ diagPreviousBlockReason' = diagPreviousBlockReason
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "cancelExecution"
        /\ diagLastEvent' = "requestCancel"
        /\ diagLastEventRunID' = diagActiveRunID
    ELSE
        DiagNoOp("requestCancel", 0)

DiagCancelSettled(runID) ==
    IF diagState = "canceling" /\ runID = diagActiveRunID THEN
        IF ~diagInvalidatedDuringCancel /\ diagHasPrevious THEN
            /\ RecordDiagPrev
            /\ diagState' = "completed"
            /\ diagActiveRunID' = 0
            /\ diagNextRunID' = diagNextRunID
            /\ diagTrigger' = diagTrigger
            /\ diagRows' = DiagCanonicalRowsForVerdict(diagPreviousVerdict, diagPreviousBlockReason)
            /\ diagInvalidatedDuringCancel' = FALSE
            /\ diagHasPrevious' = FALSE
            /\ diagPreviousVerdict' = "none"
            /\ diagPreviousBlockReason' = "none"
            /\ diagVerdict' = diagPreviousVerdict
            /\ diagBlockReason' = diagPreviousBlockReason
            /\ diagLastEffect' = "notifyCancelled"
            /\ diagLastEvent' = "cancelSettled"
            /\ diagLastEventRunID' = runID
        ELSE
            /\ RecordDiagPrev
            /\ diagState' = "untested"
            /\ diagActiveRunID' = 0
            /\ diagNextRunID' = diagNextRunID
            /\ diagTrigger' = "manual"
            /\ diagRows' = DiagIdleRows
            /\ diagInvalidatedDuringCancel' = FALSE
            /\ diagHasPrevious' = FALSE
            /\ diagPreviousVerdict' = "none"
            /\ diagPreviousBlockReason' = "none"
            /\ diagVerdict' = "none"
            /\ diagBlockReason' = "none"
            /\ diagLastEffect' = "notifyCancelled"
            /\ diagLastEvent' = "cancelSettled"
            /\ diagLastEventRunID' = runID
    ELSE
        DiagNoOp("cancelSettled", runID)

DiagInvalidate(reason) ==
    IF diagState = "untested" THEN
        DiagNoOp("invalidate", 0)
    ELSE IF diagState = "completed" THEN
        /\ RecordDiagPrev
        /\ diagState' = "stale"
        /\ diagActiveRunID' = 0
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = diagRows
        /\ diagInvalidatedDuringCancel' = FALSE
        /\ diagHasPrevious' = TRUE
        /\ diagPreviousVerdict' = diagVerdict
        /\ diagPreviousBlockReason' = diagBlockReason
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "none"
        /\ diagLastEvent' = "invalidate"
        /\ diagLastEventRunID' = 0
    ELSE IF diagState = "stale" THEN
        /\ RecordDiagPrev
        /\ UNCHANGED <<
               diagState,
               diagActiveRunID,
               diagNextRunID,
               diagTrigger,
               diagRows,
               diagInvalidatedDuringCancel,
               diagHasPrevious,
               diagPreviousVerdict,
               diagPreviousBlockReason,
               diagVerdict,
               diagBlockReason
           >>
        /\ diagLastEffect' = "none"
        /\ diagLastEvent' = "invalidate"
        /\ diagLastEventRunID' = 0
    ELSE IF diagState = "running" THEN
        /\ RecordDiagPrev
        /\ diagState' = "canceling"
        /\ diagActiveRunID' = diagActiveRunID
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = DiagIdleRows
        /\ diagInvalidatedDuringCancel' = TRUE
        /\ diagHasPrevious' = FALSE
        /\ diagPreviousVerdict' = "none"
        /\ diagPreviousBlockReason' = "none"
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "cancelExecution"
        /\ diagLastEvent' = "invalidate"
        /\ diagLastEventRunID' = diagActiveRunID
    ELSE
        \* diagState = "canceling"
        /\ RecordDiagPrev
        /\ diagState' = "canceling"
        /\ diagActiveRunID' = diagActiveRunID
        /\ diagNextRunID' = diagNextRunID
        /\ diagTrigger' = diagTrigger
        /\ diagRows' = DiagIdleRows
        /\ diagInvalidatedDuringCancel' = TRUE
        /\ diagHasPrevious' = FALSE
        /\ diagPreviousVerdict' = "none"
        /\ diagPreviousBlockReason' = "none"
        /\ diagVerdict' = "none"
        /\ diagBlockReason' = "none"
        /\ diagLastEffect' = "none"
        /\ diagLastEvent' = "invalidate"
        /\ diagLastEventRunID' = diagActiveRunID

DiagNext ==
    \/ DiagReset
    \/ \E tr \in DiagTriggers : DiagStart(tr)
    \/ \E id \in DiagRunIDs, p \in DiagProbeIDs : DiagProbeStarted(id, p)
    \/ \E id \in DiagRunIDs, p \in DiagProbeIDs, o \in DiagFinishedOutcomes : DiagProbeCompleted(id, p, o)
    \/ \E id \in DiagRunIDs : DiagFinishRun(id)
    \/ DiagRequestCancel
    \/ \E id \in DiagRunIDs : DiagCancelSettled(id)
    \/ \E r \in DiagInvalidationReasons : DiagInvalidate(r)

DiagSpec == DiagInit /\ [][DiagNext]_DiagVars

(* The 6 mandatory safety / liveness invariants for NetworkDiagnosticsMachine *)

(* 1. Only .running and .canceling hold activeRunID /= 0; concurrent .start while busy is a no-op *)
DiagAtMostOneActiveRun ==
    /\ ((diagState \in {"running", "canceling"}) <=> (diagActiveRunID \in DiagRunIDs))
    /\ ((diagState \notin {"running", "canceling"}) <=> (diagActiveRunID = 0))
    /\ ((diagPrevState \in {"running", "canceling"} /\ diagLastEvent = "start")
        => (diagState = diagPrevState /\ diagActiveRunID = diagPrevActiveRunID /\ diagLastEffect = "none"))

(* 2. Any callback carrying runID /= prevActiveRunID leaves state unchanged and emits none *)
DiagStaleCallbackRejected ==
    ((diagLastEvent \in {"probeStarted", "probeCompleted", "finishRun", "cancelSettled"}
        /\ diagLastEventRunID /= diagPrevActiveRunID)
        => (diagState = diagPrevState /\ diagActiveRunID = diagPrevActiveRunID /\ diagLastEffect = "none"))

(* 3. .canceling always settles on matching cancelSettled(activeRunID) to an inactive state *)
DiagCancelAlwaysSettles ==
    /\ ((diagPrevState = "canceling" /\ diagLastEvent = "cancelSettled" /\ diagLastEventRunID = diagPrevActiveRunID)
        => (diagState \in {"untested", "completed"} /\ diagActiveRunID = 0 /\ diagLastEffect = "notifyCancelled"))
    /\ ((diagPrevState = "canceling" /\ diagPrevInvalidatedDuringCancel
            /\ diagLastEvent = "cancelSettled" /\ diagLastEventRunID = diagPrevActiveRunID)
        => (diagState = "untested" /\ diagVerdict = "none"))

(* 4. .canceling NEVER emits notifyVerdict or exposes a fresh verdict *)
DiagNoVerdictWhileCanceling ==
    /\ (diagPrevState = "canceling" => diagLastEffect /= "notifyVerdict")
    /\ (diagState = "canceling" => (diagLastEffect /= "notifyVerdict" /\ diagVerdict = "none"))

(* 5. After .invalidate, the machine is NEVER in a fresh .completed state *)
DiagInvalidationClearsFreshness ==
    /\ (diagLastEvent = "invalidate" => (diagState /= "completed" /\ diagVerdict = "none"))
    /\ (diagState = "completed" => diagVerdict \in {"ready", "restricted", "blocked"})
    /\ (diagState /= "completed" => diagVerdict = "none")

(* 6. Every .running and .completed state holds exactly 5 rows indexed by 0..4 *)
DiagFixedFiveRows ==
    /\ DOMAIN diagRows = DiagProbeIDs
    /\ Cardinality(DOMAIN diagRows) = 5
    /\ (\A i \in DiagProbeIDs : diagRows[i] \in DiagRowPhases)
    /\ (diagState = "completed" => DiagAllFinished(diagRows))
    /\ (diagLastEffect = "notifyVerdict" => (diagState = "completed" /\ DiagAllFinished(diagRows)))

DiagSafetyInvariant ==
    /\ diagState \in DiagStates
    /\ diagActiveRunID \in ({0} \cup DiagRunIDs)
    /\ diagNextRunID \in DiagRunIDs
    /\ diagTrigger \in DiagTriggers
    /\ diagInvalidatedDuringCancel \in BOOLEAN
    /\ diagHasPrevious \in BOOLEAN
    /\ diagVerdict \in DiagVerdicts
    /\ diagBlockReason \in (BlockReasons \cup {"none"})
    /\ diagLastEffect \in DiagEffects
    /\ DiagAtMostOneActiveRun
    /\ DiagStaleCallbackRejected
    /\ DiagCancelAlwaysSettles
    /\ DiagNoVerdictWhileCanceling
    /\ DiagInvalidationClearsFreshness
    /\ DiagFixedFiveRows

(* Liveness property under weak fairness on settlement *)
DiagCancelLiveness == (diagState = "canceling") ~> (diagState \in {"untested", "completed"})

(***************************************************************************)
(* Combined Joint Model (LaunchGateMachine x NetworkDiagnosticsMachine)    *)
(***************************************************************************)
CombinedVars == <<GateVars, DiagVars>>

CombinedInit ==
    /\ GateInit
    /\ DiagInit

CombinedStartLaunch(req) ==
    /\ diagState \notin {"running", "canceling"}
    /\ GateStartLaunch(req)
    /\ UNCHANGED DiagVars

CombinedConflictDetected ==
    /\ GateConflictDetected
    /\ UNCHANGED DiagVars

CombinedConflictClearedWithDiagnostics ==
    /\ gateState = "checkingConflict"
    /\ diagState \in {"untested", "completed", "stale"}
    /\ DiagStart("preLaunchGate")
    /\ GateConflictCleared(TRUE, diagNextRunID)

CombinedConflictClearedDirect ==
    /\ gateState = "checkingConflict"
    /\ GateConflictCleared(FALSE, 1)
    /\ UNCHANGED DiagVars

CombinedManualDiagStart ==
    /\ gateState \in {"idle", "blocked"}
    /\ diagState \in {"untested", "completed", "stale"}
    /\ DiagStart("manual")
    /\ IF gateState = "blocked" THEN GateReset ELSE UNCHANGED GateVars

CombinedDiagProbeStarted(id, p) ==
    /\ DiagProbeStarted(id, p)
    /\ UNCHANGED GateVars

CombinedDiagProbeCompleted(id, p, o) ==
    /\ DiagProbeCompleted(id, p, o)
    /\ UNCHANGED GateVars

CombinedDiagFinishRun(id) ==
    IF diagState = "running" /\ id = diagActiveRunID /\ DiagAllFinished(diagRows) THEN
        IF gateState = "runningDiagnostics" /\ gateActiveRunID = id THEN
            /\ DiagFinishRun(id)
            /\ IF DiagReduceVerdict(diagRows) \in {"ready", "restricted"} THEN
                   GateDiagnosticsPassed(id)
               ELSE
                   GateDiagnosticsBlocked(id, DiagFirstFailReason(diagRows))
        ELSE
            /\ DiagFinishRun(id)
            /\ UNCHANGED GateVars
    ELSE
        /\ DiagFinishRun(id)
        /\ UNCHANGED GateVars

CombinedGateCancel ==
    IF gateState = "runningDiagnostics" THEN
        /\ GateReset
        /\ IF diagState = "running" THEN DiagRequestCancel ELSE UNCHANGED DiagVars
    ELSE IF gateState = "checkingConflict" THEN
        /\ GateReset
        /\ UNCHANGED DiagVars
    ELSE
        /\ GateNoOp("cancel")
        /\ UNCHANGED DiagVars

CombinedDiagManualCancel ==
    /\ gateState /= "runningDiagnostics"
    /\ DiagRequestCancel
    /\ UNCHANGED GateVars

CombinedDiagCancelSettled(id) ==
    IF diagState = "canceling" /\ id = diagActiveRunID /\ gateState = "runningDiagnostics" /\ gateActiveRunID = id THEN
        /\ DiagCancelSettled(id)
        /\ GateReset
    ELSE
        /\ DiagCancelSettled(id)
        /\ UNCHANGED GateVars

CombinedInvalidate(reason) ==
    /\ DiagInvalidate(reason)
    /\ IF gateState \in {"blocked", "checkingConflict", "runningDiagnostics"} THEN
           GateReset
       ELSE
           UNCHANGED GateVars

CombinedGateReset ==
    /\ gateState /= "runningDiagnostics"
    /\ GateReset
    /\ UNCHANGED DiagVars

CombinedDiagReset ==
    /\ gateState /= "runningDiagnostics"
    /\ DiagReset
    /\ UNCHANGED GateVars

CombinedNext ==
    \/ \E req \in BOOLEAN : CombinedStartLaunch(req)
    \/ CombinedConflictDetected
    \/ CombinedConflictClearedWithDiagnostics
    \/ CombinedConflictClearedDirect
    \/ CombinedManualDiagStart
    \/ \E id \in DiagRunIDs, p \in DiagProbeIDs : CombinedDiagProbeStarted(id, p)
    \/ \E id \in DiagRunIDs, p \in DiagProbeIDs, o \in DiagFinishedOutcomes : CombinedDiagProbeCompleted(id, p, o)
    \/ \E id \in DiagRunIDs : CombinedDiagFinishRun(id)
    \/ CombinedGateCancel
    \/ CombinedDiagManualCancel
    \/ \E id \in DiagRunIDs : CombinedDiagCancelSettled(id)
    \/ \E r \in DiagInvalidationReasons : CombinedInvalidate(r)
    \/ CombinedGateReset
    \/ CombinedDiagReset

CombinedSpec == CombinedInit /\ [][CombinedNext]_CombinedVars

(* Joint coupling invariant:
   1. Diagnostics-gated launch approval (`readyToExecGated`) NEVER coexists with a blocked diagnostics verdict;
      direct launch (`readyToExecDirect`) intentionally bypasses diagnostics when pre-launch gate is off.
   2. Active gate diagnostics MUST match the diagnostics machine's active `runID`. *)
CombinedCouplingInvariant ==
    /\ (gateState = "readyToExecGated" => diagVerdict \notin {"blocked"})
    /\ (gateState = "runningDiagnostics"
        => (diagState \in {"running", "canceling"} /\ gateActiveRunID = diagActiveRunID))

CombinedSafetyInvariant ==
    /\ GateSafetyInvariant
    /\ DiagSafetyInvariant
    /\ CombinedCouplingInvariant

(***************************************************************************)
(* 8. AntigravityTargetLifecycleMachine (Per-Target App / CLI FSM)         *)
(***************************************************************************)
TargetStates == {
    "idle",
    "gating",
    "launching",
    "running",
    "stopping",
    "blocked",
    "failed"
}
TargetGenerations == {1, 2}
TargetValidPIDs == {100, 200}
TargetCandidatePIDs == {0, 100, 200}
TargetEffects == {
    "none",
    "beginDiagnosticsGate",
    "cancelDiagnosticsGate",
    "launchTarget",
    "cancelLaunch",
    "terminateManagedProcess"
}
TargetToggleGen(g) == IF g = 1 THEN 2 ELSE 1

VARIABLES
    targetState,
    targetActiveGen,
    targetNextGen,
    targetPID,
    targetBlockReason,
    targetLastEffect,
    targetPrevState,
    targetPrevActiveGen,
    targetPrevPID,
    targetLastEvent,
    targetLastEventGen,
    targetLastEventPID,
    targetLastCoyoteActive

TargetVars == <<
    targetState,
    targetActiveGen,
    targetNextGen,
    targetPID,
    targetBlockReason,
    targetLastEffect,
    targetPrevState,
    targetPrevActiveGen,
    targetPrevPID,
    targetLastEvent,
    targetLastEventGen,
    targetLastEventPID,
    targetLastCoyoteActive
>>

TargetInit ==
    /\ targetState = "idle"
    /\ targetActiveGen = 0
    /\ targetNextGen = 1
    /\ targetPID = 0
    /\ targetBlockReason = "none"
    /\ targetLastEffect = "none"
    /\ targetPrevState = "idle"
    /\ targetPrevActiveGen = 0
    /\ targetPrevPID = 0
    /\ targetLastEvent = "init"
    /\ targetLastEventGen = 0
    /\ targetLastEventPID = 0
    /\ targetLastCoyoteActive = FALSE

RecordTargetPrev ==
    /\ targetPrevState' = targetState
    /\ targetPrevActiveGen' = targetActiveGen
    /\ targetPrevPID' = targetPID

TargetNoOp(ev, evGen, evPID, coyote) ==
    /\ RecordTargetPrev
    /\ UNCHANGED <<targetState, targetActiveGen, targetNextGen, targetPID, targetBlockReason>>
    /\ targetLastEffect' = "none"
    /\ targetLastEvent' = ev
    /\ targetLastEventGen' = evGen
    /\ targetLastEventPID' = evPID
    /\ targetLastCoyoteActive' = coyote

TargetReset ==
    IF targetState \in {"running", "stopping"} THEN
        TargetNoOp("reset", 0, 0, FALSE)
    ELSE
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "reset"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE

TargetRequestLaunch ==
    IF targetState \in {"idle", "blocked", "failed"} THEN
        LET allocated == targetNextGen IN
        /\ RecordTargetPrev
        /\ targetState' = "gating"
        /\ targetActiveGen' = allocated
        /\ targetNextGen' = TargetToggleGen(allocated)
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "beginDiagnosticsGate"
        /\ targetLastEvent' = "requestLaunch"
        /\ targetLastEventGen' = allocated
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("requestLaunch", 0, 0, FALSE)

TargetGatePassed(gen) ==
    IF targetState = "gating" /\ gen = targetActiveGen THEN
        /\ RecordTargetPrev
        /\ targetState' = "launching"
        /\ targetActiveGen' = targetActiveGen
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "launchTarget"
        /\ targetLastEvent' = "gatePassed"
        /\ targetLastEventGen' = gen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("gatePassed", gen, 0, FALSE)

TargetGateBlocked(gen, reason) ==
    IF targetState = "gating" /\ gen = targetActiveGen THEN
        /\ RecordTargetPrev
        /\ targetState' = "blocked"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = reason
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "gateBlocked"
        /\ targetLastEventGen' = gen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("gateBlocked", gen, 0, FALSE)

TargetGateTimedOut(gen) ==
    IF targetState = "gating" /\ gen = targetActiveGen THEN
        /\ RecordTargetPrev
        /\ targetState' = "blocked"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "internetFailed"
        /\ targetLastEffect' = "cancelDiagnosticsGate"
        /\ targetLastEvent' = "gateTimedOut"
        /\ targetLastEventGen' = gen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("gateTimedOut", gen, 0, FALSE)

TargetLaunchSucceeded(gen, pid) ==
    IF targetState = "launching" /\ gen = targetActiveGen THEN
        IF pid \in TargetValidPIDs THEN
            /\ RecordTargetPrev
            /\ targetState' = "running"
            /\ targetActiveGen' = 0
            /\ targetNextGen' = targetNextGen
            /\ targetPID' = pid
            /\ targetBlockReason' = "none"
            /\ targetLastEffect' = "none"
            /\ targetLastEvent' = "launchSucceeded"
            /\ targetLastEventGen' = gen
            /\ targetLastEventPID' = pid
            /\ targetLastCoyoteActive' = FALSE
        ELSE
            \* Fail-closed anti-vacuous PID guard (pid <= 0 -> failed, never running)
            /\ RecordTargetPrev
            /\ targetState' = "failed"
            /\ targetActiveGen' = 0
            /\ targetNextGen' = targetNextGen
            /\ targetPID' = 0
            /\ targetBlockReason' = "none"
            /\ targetLastEffect' = "none"
            /\ targetLastEvent' = "launchSucceeded"
            /\ targetLastEventGen' = gen
            /\ targetLastEventPID' = pid
            /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("launchSucceeded", gen, pid, FALSE)

TargetLaunchFailed(gen) ==
    IF targetState = "launching" /\ gen = targetActiveGen THEN
        /\ RecordTargetPrev
        /\ targetState' = "failed"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "launchFailed"
        /\ targetLastEventGen' = gen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("launchFailed", gen, 0, FALSE)

TargetLaunchTimedOut(gen) ==
    IF targetState = "launching" /\ gen = targetActiveGen THEN
        /\ RecordTargetPrev
        /\ targetState' = "failed"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "cancelLaunch"
        /\ targetLastEvent' = "launchTimedOut"
        /\ targetLastEventGen' = gen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("launchTimedOut", gen, 0, FALSE)

TargetReattachManagedProcess(pid) ==
    IF targetState = "idle" /\ pid \in TargetValidPIDs THEN
        /\ RecordTargetPrev
        /\ targetState' = "running"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = pid
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "reattachManagedProcess"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = pid
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("reattachManagedProcess", 0, pid, FALSE)

TargetRequestStop(coyoteActive) ==
    IF targetState = "running" /\ ~coyoteActive /\ targetPID \in TargetValidPIDs THEN
        /\ RecordTargetPrev
        /\ targetState' = "stopping"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = targetPID
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "terminateManagedProcess"
        /\ targetLastEvent' = "requestStop"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = targetPID
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("requestStop", 0, 0, coyoteActive)

TargetStopCompleted(pid) ==
    IF targetState = "stopping" /\ pid = targetPID THEN
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "stopCompleted"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = pid
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("stopCompleted", 0, pid, FALSE)

TargetStopFailed(pid) ==
    IF targetState = "stopping" /\ pid = targetPID THEN
        /\ RecordTargetPrev
        /\ targetState' = "running"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = targetPID
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "stopFailed"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = pid
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("stopFailed", 0, pid, FALSE)

TargetStopTimedOut(pid) ==
    IF targetState = "stopping" /\ pid = targetPID THEN
        /\ RecordTargetPrev
        /\ targetState' = "running"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = targetPID
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "stopTimedOut"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = pid
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("stopTimedOut", 0, pid, FALSE)

TargetProcessExited(pid) ==
    IF targetState \in {"running", "stopping"} /\ pid = targetPID THEN
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "processExited"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = pid
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("processExited", 0, pid, FALSE)

TargetCancel ==
    IF targetState = "gating" THEN
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "cancelDiagnosticsGate"
        /\ targetLastEvent' = "cancel"
        /\ targetLastEventGen' = targetActiveGen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE IF targetState = "launching" THEN
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "cancelLaunch"
        /\ targetLastEvent' = "cancel"
        /\ targetLastEventGen' = targetActiveGen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("cancel", 0, 0, FALSE)

TargetInvalidate ==
    IF targetState = "gating" THEN
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "cancelDiagnosticsGate"
        /\ targetLastEvent' = "invalidate"
        /\ targetLastEventGen' = targetActiveGen
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE IF targetState = "blocked" THEN
        /\ RecordTargetPrev
        /\ targetState' = "idle"
        /\ targetActiveGen' = 0
        /\ targetNextGen' = targetNextGen
        /\ targetPID' = 0
        /\ targetBlockReason' = "none"
        /\ targetLastEffect' = "none"
        /\ targetLastEvent' = "invalidate"
        /\ targetLastEventGen' = 0
        /\ targetLastEventPID' = 0
        /\ targetLastCoyoteActive' = FALSE
    ELSE
        TargetNoOp("invalidate", 0, 0, FALSE)

TargetNext ==
    \/ TargetReset
    \/ TargetRequestLaunch
    \/ \E g \in TargetGenerations : TargetGatePassed(g)
    \/ \E g \in TargetGenerations, r \in BlockReasons : TargetGateBlocked(g, r)
    \/ \E g \in TargetGenerations : TargetGateTimedOut(g)
    \/ \E g \in TargetGenerations, p \in TargetCandidatePIDs : TargetLaunchSucceeded(g, p)
    \/ \E g \in TargetGenerations : TargetLaunchFailed(g)
    \/ \E g \in TargetGenerations : TargetLaunchTimedOut(g)
    \/ \E p \in TargetCandidatePIDs : TargetReattachManagedProcess(p)
    \/ \E c \in BOOLEAN : TargetRequestStop(c)
    \/ \E p \in TargetCandidatePIDs : TargetStopCompleted(p)
    \/ \E p \in TargetCandidatePIDs : TargetStopFailed(p)
    \/ \E p \in TargetCandidatePIDs : TargetStopTimedOut(p)
    \/ \E p \in TargetCandidatePIDs : TargetProcessExited(p)
    \/ TargetCancel
    \/ TargetInvalidate

TargetSpec == TargetInit /\ [][TargetNext]_TargetVars

TargetSafetyInvariant ==
    /\ targetState \in TargetStates
    /\ targetActiveGen \in ({0} \cup TargetGenerations)
    /\ targetNextGen \in TargetGenerations
    /\ targetPID \in ({0} \cup TargetValidPIDs)
    /\ targetBlockReason \in (BlockReasons \cup {"none"})
    /\ targetLastEffect \in TargetEffects
    (* 1. Structural generation / PID / blockReason invariants *)
    /\ ((targetState \in {"gating", "launching"}) <=> (targetActiveGen \in TargetGenerations))
    /\ ((targetState \in {"running", "stopping"}) <=> (targetPID \in TargetValidPIDs))
    /\ ((targetState = "blocked") <=> (targetBlockReason \in BlockReasons))
    (* 2. Mandatory pre-launch gate (anti-bypass) & live-PID continuity *)
    /\ ((targetState = "launching" /\ targetPrevState /= "launching")
        => (targetPrevState = "gating" /\ targetLastEvent = "gatePassed" /\ targetLastEffect = "launchTarget"))
    /\ ((targetState = "running" /\ targetPrevState /= "running")
        => (   (targetPrevState = "launching" /\ targetLastEvent = "launchSucceeded" /\ targetPID \in TargetValidPIDs)
            \/ (targetPrevState = "stopping" /\ targetLastEvent \in {"stopFailed", "stopTimedOut"} /\ targetPID = targetPrevPID /\ targetPID \in TargetValidPIDs)
            \/ (targetPrevState = "idle" /\ targetLastEvent = "reattachManagedProcess" /\ targetPID \in TargetValidPIDs /\ targetLastEffect = "none")))
    /\ ((targetLastEvent = "reattachManagedProcess" /\ (targetPrevState /= "idle" \/ targetLastEventPID = 0))
        => (targetState = targetPrevState /\ targetActiveGen = targetPrevActiveGen /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    /\ ((targetPrevState = "launching" /\ targetLastEvent = "launchSucceeded" /\ targetLastEventGen = targetPrevActiveGen /\ targetLastEventPID = 0)
        => (targetState = "failed" /\ targetPID = 0))
    (* 3. 800ms Coyote Time guard & managed-PID-only graceful termination *)
    /\ ((targetPrevState = "running" /\ targetLastEvent = "requestStop" /\ targetLastCoyoteActive)
        => (targetState = "running" /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    /\ (targetLastEffect = "terminateManagedProcess"
        => (targetPrevState = "running" /\ targetState = "stopping" /\ ~targetLastCoyoteActive /\ targetPID = targetPrevPID /\ targetPID \in TargetValidPIDs))
    (* 4. Single-flight exclusion & stale generation / stale PID isolation *)
    /\ ((targetPrevState \in {"gating", "launching", "running", "stopping"} /\ targetLastEvent = "requestLaunch")
        => (targetState = targetPrevState /\ targetActiveGen = targetPrevActiveGen /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    /\ ((targetLastEvent \in {"gatePassed", "gateBlocked", "gateTimedOut", "launchSucceeded", "launchFailed", "launchTimedOut"}
            /\ targetLastEventGen /= targetPrevActiveGen)
        => (targetState = targetPrevState /\ targetActiveGen = targetPrevActiveGen /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    /\ ((targetLastEvent \in {"stopCompleted", "stopFailed", "stopTimedOut", "processExited"}
            /\ targetLastEventPID /= targetPrevPID)
        => (targetState = targetPrevState /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    (* 5. Config invalidation safety: never drops launching/running/stopping *)
    /\ ((targetPrevState \in {"launching", "running", "stopping"} /\ targetLastEvent = "invalidate")
        => (targetState = targetPrevState /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    (* 6. Live-PID preservation: reset and stop failure/timeout never drop a live managed PID *)
    /\ ((targetPrevState \in {"running", "stopping"} /\ targetLastEvent = "reset")
        => (targetState = targetPrevState /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))
    /\ ((targetPrevState = "stopping" /\ targetLastEvent \in {"stopFailed", "stopTimedOut"} /\ targetLastEventPID = targetPrevPID)
        => (targetState = "running" /\ targetPID = targetPrevPID /\ targetLastEffect = "none"))

(***************************************************************************)
(* 9. CombinedColabSpec                                                    *)
(*    Joint specification of:                                              *)
(*      - ColabPipelineMachine (18-state stage FSM + Mode A shuttle)       *)
(*      - ColabTunnelMachine (Independent Dual-Channel SSH x CF + shuttle) *)
(*      - ColabDriveConsentMachine (120s countdown + /proc/mounts verify)  *)
(*      - OrphanInstancesBannerMachine (attach/stop mutex + fail-closed)   *)
(***************************************************************************)
ColabPipelineStates == {
    "idle",
    "preflight",
    "allocating",
    "mountingDrive",
    "bootstrapping",
    "workloadFailed",
    "exposing",
    "channelUnavailable",
    "ready",
    "recoveringTunnel",
    "reattaching",
    "parkedForShuttle",
    "handedOff",
    "windingDown",
    "canceling",
    "receipt",
    "sessionLost",
    "failed"
}
ColabCancelKinds == {"none", "newRunPreBilling", "inFlightAllocation", "newRunBilled", "reattachDetachment"}
ColabReattachOrigins == {"none", "externalTakeover", "appRestartRecovery"}
ColabRunIDs == {1, 2}

ColabTunnelStates == {
    "disconnected",
    "active",
    "lockedClosed",
    "sessionLost"
}
ColabTunnelSSHPhases == {"disabled", "connecting", "connected", "reconnecting", "failed"}
ColabTunnelCFPhases == {"disabled", "starting", "active", "failed", "expired"}

ColabDriveStates == {
    "idle",
    "waitingForAuthLink",
    "awaitingUserConsent",
    "linkExpired",
    "verifyingMount",
    "mounted",
    "skipped",
    "timedOut",
    "cancelled"
}

OrphanBannerPhases == {"hidden", "collapsed", "expanded", "settled", "scanFailed"}
OrphanRowPhases == {"absent", "idle", "confirmingStop", "verifyingStop", "stopped", "unverifiedStop", "attaching"}
OrphanBulkPhases == {"idle", "confirming"}

ColabIsBilling(pState, cKind) ==
    \/ pState \in {"mountingDrive", "bootstrapping", "workloadFailed", "exposing", "channelUnavailable", "ready", "recoveringTunnel", "reattaching", "windingDown"}
    \/ (pState = "canceling" /\ cKind = "newRunBilled")

ColabPipelineBusy(pState) ==
    pState \notin {"idle", "sessionLost", "failed"}

ColabAllowsAutoTunnelReconnect(pState) ==
    pState \in {"exposing", "channelUnavailable", "ready", "recoveringTunnel"}

ColabAllowsGuardShutdown(pState) ==
    pState \in {"workloadFailed", "exposing", "channelUnavailable", "ready", "recoveringTunnel"}

ColabTunnelAnyUsable(tState, sshPhase, cfPhase) ==
    tState = "active" /\ (sshPhase = "connected" \/ cfPhase = "active")

ColabTunnelAnyInFlight(tState, sshPhase, cfPhase) ==
    tState = "active" /\ (sshPhase \in {"connecting", "reconnecting"} \/ cfPhase = "starting")

VARIABLES
    colabState,
    colabPrevState,
    colabActiveRunID,
    colabNextRunID,
    colabAllocAttempt,
    colabReconnectAttempt,
    colabReadyConfirmActive,
    colabPendingDriveMount,
    colabDriveAfterBootstrap,
    colabReattachOrigin,
    colabCancelKind,
    colabLastEffect,
    colabLastEvent,
    colabTunnelState,
    colabTunnelAttempt,
    colabTunnelSSHPhase,
    colabTunnelCFPhase,
    colabDriveState,
    colabDriveRemaining,
    colabDriveFuseVerified,
    colabDriveMyDriveVerified,
    orphanBannerPhase,
    orphanRow1,
    orphanRow2,
    orphanRowRestart,
    orphanBulkStop

CombinedColabVars == <<
    colabState,
    colabPrevState,
    colabActiveRunID,
    colabNextRunID,
    colabAllocAttempt,
    colabReconnectAttempt,
    colabReadyConfirmActive,
    colabPendingDriveMount,
    colabDriveAfterBootstrap,
    colabReattachOrigin,
    colabCancelKind,
    colabLastEffect,
    colabLastEvent,
    colabTunnelState,
    colabTunnelAttempt,
    colabTunnelSSHPhase,
    colabTunnelCFPhase,
    colabDriveState,
    colabDriveRemaining,
    colabDriveFuseVerified,
    colabDriveMyDriveVerified,
    orphanBannerPhase,
    orphanRow1,
    orphanRow2,
    orphanRowRestart,
    orphanBulkStop
>>

NextColabRunID(id) == IF id = 1 THEN 2 ELSE 1

CombinedColabInit ==
    /\ colabState = "idle"
    /\ colabPrevState = "idle"
    /\ colabActiveRunID = 0
    /\ colabNextRunID = 1
    /\ colabAllocAttempt = 0
    /\ colabReconnectAttempt = 0
    /\ colabReadyConfirmActive = FALSE
    /\ colabPendingDriveMount = FALSE
    /\ colabDriveAfterBootstrap = FALSE
    /\ colabReattachOrigin = "none"
    /\ colabCancelKind = "none"
    /\ colabLastEffect = "none"
    /\ colabLastEvent = "init"
    /\ colabTunnelState = "disconnected"
    /\ colabTunnelAttempt = 0
    /\ colabTunnelSSHPhase = "disabled"
    /\ colabTunnelCFPhase = "disabled"
    /\ colabDriveState = "idle"
    /\ colabDriveRemaining = 0
    /\ colabDriveFuseVerified = FALSE
    /\ colabDriveMyDriveVerified = FALSE
    /\ orphanBannerPhase = "collapsed"
    /\ orphanRow1 = "idle"
    /\ orphanRow2 = "idle"
    /\ orphanRowRestart = "absent"
    /\ orphanBulkStop = "idle"

ColabKeepTunnelDriveOrphan ==
    /\ UNCHANGED <<
        colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase,
        colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified,
        orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop
       >>

ColabStartNewRun ==
    /\ colabState \in {"idle", "sessionLost", "failed"}
    /\ colabPrevState' = colabState
    /\ colabState' = "preflight"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabAllocAttempt' = 0
    /\ colabReconnectAttempt' = 0
    /\ colabReadyConfirmActive' = FALSE
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabReattachOrigin' = "none"
    /\ colabCancelKind' = "none"
    /\ colabLastEffect' = "runPreflight"
    /\ colabLastEvent' = "startNewRun"
    /\ colabTunnelState' = "disconnected"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabDriveState' = "idle"
    /\ colabDriveRemaining' = 0
    /\ colabDriveFuseVerified' = FALSE
    /\ colabDriveMyDriveVerified' = FALSE
    /\ UNCHANGED <<orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabPreflightPassed(rid) ==
    /\ colabState = "preflight"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "allocating"
    /\ colabAllocAttempt' = 1
    /\ colabLastEffect' = "allocateSession"
    /\ colabLastEvent' = "preflightPassed"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabPreflightFailed(rid) ==
    /\ colabState = "preflight"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "failed"
    /\ colabActiveRunID' = 0
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "preflightFailed"
    /\ UNCHANGED <<colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabAllocationRetryVRAM(rid) ==
    /\ colabState = "allocating"
    /\ rid = colabActiveRunID
    /\ colabAllocAttempt < 3
    /\ colabPrevState' = colabState
    /\ colabState' = "allocating"
    /\ colabAllocAttempt' = colabAllocAttempt + 1
    /\ colabLastEffect' = "releaseRejectedAndRetryAllocate"
    /\ colabLastEvent' = "allocationInsufficientVRAM"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabAllocationExhaustedVRAM(rid) ==
    /\ colabState = "allocating"
    /\ rid = colabActiveRunID
    /\ colabAllocAttempt = 3
    /\ colabPrevState' = colabState
    /\ colabState' = "canceling"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabAllocAttempt' = 0
    /\ colabCancelKind' = "newRunBilled"
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "lockTunnelAndStopBilled"
    /\ colabLastEvent' = "allocationExhaustedVRAM"
    /\ UNCHANGED <<colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabAllocationFailed(rid) ==
    /\ colabState = "allocating"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "failed"
    /\ colabActiveRunID' = 0
    /\ colabAllocAttempt' = 0
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "allocationFailed"
    /\ UNCHANGED <<colabNextRunID, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabAllocationSucceeded(rid, wantsDrive, deferDrive) ==
    /\ colabState = "allocating"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = IF wantsDrive /\ ~deferDrive THEN "mountingDrive" ELSE "bootstrapping"
    /\ colabAllocAttempt' = 0
    /\ colabPendingDriveMount' = (wantsDrive /\ deferDrive)
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabLastEffect' = IF wantsDrive /\ ~deferDrive THEN "startDriveMount" ELSE "startBootstrapWorkload"
    /\ colabLastEvent' = "allocationSucceeded"
    /\ colabDriveState' = IF wantsDrive /\ ~deferDrive THEN "waitingForAuthLink" ELSE "idle"
    /\ colabDriveRemaining' = IF wantsDrive /\ ~deferDrive THEN 120 ELSE 0
    /\ colabDriveFuseVerified' = FALSE
    /\ colabDriveMyDriveVerified' = FALSE
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabDriveReceiveLink ==
    /\ colabState = "mountingDrive"
    /\ colabDriveState = "waitingForAuthLink"
    /\ colabPrevState' = colabState
    /\ colabDriveState' = "awaitingUserConsent"
    /\ colabLastEvent' = "driveAuthLinkReceived"
    /\ colabLastEffect' = "none"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabDriveCompletedImmediately ==
    /\ colabState = "mountingDrive"
    /\ colabDriveState = "waitingForAuthLink"
    /\ colabPrevState' = colabState
    /\ colabDriveState' = "verifyingMount"
    /\ colabLastEvent' = "driveCompletedImmediately"
    /\ colabLastEffect' = "verifyProcMountsFuseDrive"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabDriveUserConfirm ==
    /\ colabState = "mountingDrive"
    /\ colabDriveState = "awaitingUserConsent"
    /\ colabPrevState' = colabState
    /\ colabDriveState' = "verifyingMount"
    /\ colabLastEvent' = "driveUserConfirmed"
    /\ colabLastEffect' = "verifyProcMountsFuseDrive"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabDriveVerifyResult(hasFuse, hasMyDrive) ==
    /\ colabState = "mountingDrive"
    /\ colabDriveState = "verifyingMount"
    /\ colabPrevState' = colabState
    /\ IF hasFuse /\ hasMyDrive THEN
           /\ colabState' = IF colabDriveAfterBootstrap THEN "exposing" ELSE "bootstrapping"
           /\ colabPendingDriveMount' = FALSE
           /\ colabDriveAfterBootstrap' = FALSE
           /\ colabDriveState' = "mounted"
           /\ colabDriveRemaining' = 0
           /\ colabDriveFuseVerified' = TRUE
           /\ colabDriveMyDriveVerified' = TRUE
           /\ colabTunnelState' = IF colabDriveAfterBootstrap THEN "active" ELSE colabTunnelState
           /\ colabTunnelAttempt' = IF colabDriveAfterBootstrap THEN 0 ELSE colabTunnelAttempt
           /\ colabTunnelSSHPhase' = IF colabDriveAfterBootstrap THEN "connecting" ELSE colabTunnelSSHPhase
           /\ colabTunnelCFPhase' = IF colabDriveAfterBootstrap THEN "starting" ELSE colabTunnelCFPhase
           /\ colabLastEffect' = IF colabDriveAfterBootstrap THEN "openTunnel" ELSE "startBootstrapWorkload"
           /\ colabLastEvent' = "driveMountVerified"
       ELSE
           /\ colabState' = "mountingDrive"
           /\ colabPendingDriveMount' = colabPendingDriveMount
           /\ colabDriveAfterBootstrap' = colabDriveAfterBootstrap
           /\ colabDriveState' = "linkExpired"
           /\ colabDriveRemaining' = colabDriveRemaining
           /\ colabDriveFuseVerified' = hasFuse
           /\ colabDriveMyDriveVerified' = FALSE
           /\ colabTunnelState' = colabTunnelState
           /\ colabTunnelAttempt' = colabTunnelAttempt
           /\ colabTunnelSSHPhase' = colabTunnelSSHPhase
           /\ colabTunnelCFPhase' = colabTunnelCFPhase
           /\ colabLastEffect' = "none"
           /\ colabLastEvent' = "driveMountUnverified"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabDriveSkipped ==
    /\ colabState = "mountingDrive"
    /\ colabDriveState \in {"waitingForAuthLink", "awaitingUserConsent", "linkExpired", "verifyingMount"}
    /\ colabPrevState' = colabState
    /\ colabState' = IF colabDriveAfterBootstrap THEN "exposing" ELSE "bootstrapping"
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabDriveState' = "skipped"
    /\ colabDriveRemaining' = 0
    /\ colabDriveFuseVerified' = FALSE
    /\ colabDriveMyDriveVerified' = FALSE
    /\ colabTunnelState' = IF colabDriveAfterBootstrap THEN "active" ELSE colabTunnelState
    /\ colabTunnelAttempt' = IF colabDriveAfterBootstrap THEN 0 ELSE colabTunnelAttempt
    /\ colabTunnelSSHPhase' = IF colabDriveAfterBootstrap THEN "connecting" ELSE colabTunnelSSHPhase
    /\ colabTunnelCFPhase' = IF colabDriveAfterBootstrap THEN "starting" ELSE colabTunnelCFPhase
    /\ colabLastEffect' = IF colabDriveAfterBootstrap THEN "openTunnel" ELSE "startBootstrapWorkload"
    /\ colabLastEvent' = "driveMountSkipped"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Preserve-GPU-First: Drive timeout enters workloadFailed keeping GPU & billing alive, preserving colabDriveAfterBootstrap, and never interrupting verifyingMount! *)
ColabDriveTimeout ==
    /\ colabState = "mountingDrive"
    /\ colabDriveState \in {"waitingForAuthLink", "awaitingUserConsent", "linkExpired"}
    /\ colabPrevState' = colabState
    /\ colabState' = "workloadFailed"
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = colabDriveAfterBootstrap
    /\ colabDriveState' = "timedOut"
    /\ colabDriveRemaining' = 0
    /\ colabDriveFuseVerified' = FALSE
    /\ colabDriveMyDriveVerified' = FALSE
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "driveMountTimedOut"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabBootstrapSucceeded(rid) ==
    /\ colabState = "bootstrapping"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ IF colabPendingDriveMount THEN
           /\ colabState' = "mountingDrive"
           /\ colabPendingDriveMount' = FALSE
           /\ colabDriveAfterBootstrap' = TRUE
           /\ colabDriveState' = "waitingForAuthLink"
           /\ colabDriveRemaining' = 120
           /\ colabDriveFuseVerified' = FALSE
           /\ colabDriveMyDriveVerified' = FALSE
           /\ colabTunnelState' = colabTunnelState
           /\ colabTunnelAttempt' = colabTunnelAttempt
           /\ colabTunnelSSHPhase' = colabTunnelSSHPhase
           /\ colabTunnelCFPhase' = colabTunnelCFPhase
           /\ colabLastEffect' = "startDriveMount"
           /\ colabLastEvent' = "bootstrapSucceededDeferredDrive"
       ELSE
           /\ colabState' = "exposing"
           /\ colabPendingDriveMount' = FALSE
           /\ colabDriveAfterBootstrap' = FALSE
           /\ colabDriveState' = colabDriveState
           /\ colabDriveRemaining' = colabDriveRemaining
           /\ colabDriveFuseVerified' = colabDriveFuseVerified
           /\ colabDriveMyDriveVerified' = colabDriveMyDriveVerified
           /\ colabTunnelState' = "active"
           /\ colabTunnelAttempt' = 0
           /\ colabTunnelSSHPhase' = "connecting"
           /\ colabTunnelCFPhase' = "starting"
           /\ colabLastEffect' = "openTunnel"
           /\ colabLastEvent' = "bootstrapSucceeded"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Preserve-GPU-First: bootstrap failure enters workloadFailed keeping GPU & billing alive! *)
ColabBootstrapFailed(rid) ==
    /\ colabState = "bootstrapping"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "workloadFailed"
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "bootstrapFailed"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabRetryBootstrap(rid) ==
    /\ colabState = "workloadFailed"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "bootstrapping"
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabLastEffect' = "startBootstrapWorkload"
    /\ colabLastEvent' = "retryBootstrap"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabRetryDriveMount(rid) ==
    /\ colabState = "workloadFailed"
    /\ rid = colabActiveRunID
    /\ colabDriveState = "timedOut"
    /\ colabPrevState' = colabState
    /\ colabState' = "mountingDrive"
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = colabDriveAfterBootstrap
    /\ colabDriveState' = "waitingForAuthLink"
    /\ colabDriveRemaining' = 120
    /\ colabDriveFuseVerified' = FALSE
    /\ colabDriveMyDriveVerified' = FALSE
    /\ colabLastEffect' = "startDriveMount"
    /\ colabLastEvent' = "retryDriveMount"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabSkipDriveAfterTimeout(rid) ==
    /\ colabState = "workloadFailed"
    /\ rid = colabActiveRunID
    /\ colabDriveState = "timedOut"
    /\ colabPrevState' = colabState
    /\ colabState' = IF colabDriveAfterBootstrap THEN "exposing" ELSE "bootstrapping"
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabDriveState' = "skipped"
    /\ colabDriveRemaining' = 0
    /\ colabDriveFuseVerified' = FALSE
    /\ colabDriveMyDriveVerified' = FALSE
    /\ colabTunnelState' = IF colabDriveAfterBootstrap THEN "active" ELSE colabTunnelState
    /\ colabTunnelAttempt' = IF colabDriveAfterBootstrap THEN 0 ELSE colabTunnelAttempt
    /\ colabTunnelSSHPhase' = IF colabDriveAfterBootstrap THEN "connecting" ELSE colabTunnelSSHPhase
    /\ colabTunnelCFPhase' = IF colabDriveAfterBootstrap THEN "starting" ELSE colabTunnelCFPhase
    /\ colabLastEffect' = IF colabDriveAfterBootstrap THEN "openTunnel" ELSE "startBootstrapWorkload"
    /\ colabLastEvent' = "driveMountSkippedAfterTimeout"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabWorkloadFailed404(rid) ==
    /\ colabState = "workloadFailed"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "sessionLost"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "lockTunnelAndRecordSessionLost"
    /\ colabLastEvent' = "workloadFailed404"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Dual-channel readiness: EITHER SSH connected OR Cloudflare active transitions exposing -> ready! *)
ColabExposeSucceeded(rid, sshWon) ==
    /\ colabState = "exposing"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "ready"
    /\ colabReadyConfirmActive' = TRUE
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = IF sshWon THEN "connected" ELSE colabTunnelSSHPhase
    /\ colabTunnelCFPhase' = IF ~sshWon THEN "active" ELSE colabTunnelCFPhase
    /\ colabLastEffect' = "scheduleReadyConfirmation"
    /\ colabLastEvent' = "exposeSucceeded"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Preserve-GPU-First: exposeFailed NEVER cancels or stops the GPU; enters channelUnavailable keeping billing alive! *)
ColabExposeFailed(rid) ==
    /\ colabState = "exposing"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "channelUnavailable"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "failed"
    /\ colabTunnelCFPhase' = "failed"
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "exposeFailed"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabExposeProxyGuardBlocked(rid) ==
    /\ colabState = "exposing"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "sessionLost"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRowRestart' = "idle"
    /\ orphanBannerPhase' = IF orphanBannerPhase /= "scanFailed" THEN "expanded" ELSE orphanBannerPhase
    /\ orphanBulkStop' = IF orphanRowRestart = "absent" THEN "idle" ELSE orphanBulkStop
    /\ colabLastEffect' = "lockTunnelRestoreAndRecordSessionLost"
    /\ colabLastEvent' = "exposeProxyGuardBlocked"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanRow1, orphanRow2>>

ColabExposeTunnelReconnectFailed(rid, is404) ==
    /\ colabState = "exposing"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ IF is404 THEN
           /\ colabState' = "sessionLost"
           /\ colabActiveRunID' = 0
           /\ colabNextRunID' = NextColabRunID(colabNextRunID)
           /\ colabTunnelState' = "lockedClosed"
           /\ colabTunnelAttempt' = 0
           /\ colabTunnelSSHPhase' = "disabled"
           /\ colabTunnelCFPhase' = "disabled"
           /\ colabLastEffect' = "lockTunnelAndRecordSessionLost"
           /\ colabLastEvent' = "exposeTunnel404"
       ELSE
           /\ colabState' = "channelUnavailable"
           /\ colabActiveRunID' = colabActiveRunID
           /\ colabNextRunID' = colabNextRunID
           /\ colabTunnelState' = "active"
           /\ colabTunnelAttempt' = 0
           /\ colabTunnelSSHPhase' = "failed"
           /\ colabTunnelCFPhase' = "failed"
           /\ colabLastEffect' = "none"
           /\ colabLastEvent' = "exposeFailed"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Channel Unavailable recovery paths: retryExpose, direct recovery via SSH/CF, or remote 404 *)
ColabRetryExpose(rid) ==
    /\ colabState = "channelUnavailable"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "exposing"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connecting"
    /\ colabTunnelCFPhase' = "starting"
    /\ colabLastEffect' = "openTunnel"
    /\ colabLastEvent' = "retryExpose"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabChannelUnavailableRecovered(rid, sshWon) ==
    /\ colabState = "channelUnavailable"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "ready"
    /\ colabReadyConfirmActive' = TRUE
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = IF sshWon THEN "connected" ELSE colabTunnelSSHPhase
    /\ colabTunnelCFPhase' = IF ~sshWon THEN "active" ELSE colabTunnelCFPhase
    /\ colabLastEffect' = "scheduleReadyConfirmation"
    /\ colabLastEvent' = "exposeSucceeded"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabChannelUnavailable404(rid) ==
    /\ colabState = "channelUnavailable"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "sessionLost"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "lockTunnelAndRecordSessionLost"
    /\ colabLastEvent' = "channelUnavailable404"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Dual-channel isolation while ready: losing one channel while the other is usable keeps pipeline in ready! *)
ColabDualChannelIsolateFault(dropSSH) ==
    /\ colabState = "ready"
    /\ colabTunnelState = "active"
    /\ IF dropSSH THEN colabTunnelCFPhase = "active" ELSE colabTunnelSSHPhase = "connected"
    /\ colabPrevState' = colabState
    /\ colabTunnelSSHPhase' = IF dropSSH THEN "failed" ELSE colabTunnelSSHPhase
    /\ colabTunnelCFPhase' = IF ~dropSSH THEN "failed" ELSE colabTunnelCFPhase
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "dualChannelIsolatedFault"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelAttempt>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Channel restart while ready: restarting SSH while CF is active, or enabling CF while SSH is connected, preserves ready => AnyUsable *)
ColabReadyChannelRestart(restartSSH) ==
    /\ colabState = "ready"
    /\ colabTunnelState = "active"
    /\ IF restartSSH
       THEN /\ colabTunnelCFPhase = "active"
            /\ colabTunnelSSHPhase' = IF colabTunnelSSHPhase \in {"disabled", "failed"} THEN "connecting" ELSE "reconnecting"
            /\ colabTunnelCFPhase' = colabTunnelCFPhase
            /\ colabTunnelAttempt' = IF colabTunnelSSHPhase \in {"disabled", "failed"} THEN 0 ELSE 1
       ELSE /\ colabTunnelSSHPhase = "connected"
            /\ colabTunnelCFPhase \in {"disabled", "failed", "expired"}
            /\ colabTunnelCFPhase' = "starting"
            /\ colabTunnelSSHPhase' = colabTunnelSSHPhase
            /\ colabTunnelAttempt' = colabTunnelAttempt
    /\ colabPrevState' = colabState
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "readyChannelRestart"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Dual-channel single-channel recovery while ready: the dropped/restarting channel reconnects while the sibling stays usable *)
ColabDualChannelSingleRecovery(recoverSSH) ==
    /\ colabState = "ready"
    /\ colabTunnelState = "active"
    /\ IF recoverSSH
       THEN /\ colabTunnelCFPhase = "active"
            /\ colabTunnelSSHPhase \in {"connecting", "reconnecting"}
            /\ colabTunnelSSHPhase' = "connected"
            /\ colabTunnelCFPhase' = colabTunnelCFPhase
            /\ colabTunnelAttempt' = 0
       ELSE /\ colabTunnelSSHPhase = "connected"
            /\ colabTunnelCFPhase = "starting"
            /\ colabTunnelCFPhase' = "active"
            /\ colabTunnelSSHPhase' = colabTunnelSSHPhase
            /\ colabTunnelAttempt' = colabTunnelAttempt
    /\ colabPrevState' = colabState
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "dualChannelSingleRecovery"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Network/Wake/Manual unified forceReconnectNow: resets backoff to attempt 1 and synchronizes Tunnel + Pipeline *)
ColabNetworkOrWakeForceReconnect(rid) ==
    /\ colabState \in {"channelUnavailable", "recoveringTunnel", "ready"}
    /\ rid = colabActiveRunID
    /\ colabTunnelState = "active"
    /\ colabPrevState' = colabState
    /\ colabState' = "recoveringTunnel"
    /\ colabReconnectAttempt' = 1
    /\ colabReadyConfirmActive' = FALSE
    /\ colabTunnelAttempt' = 1
    /\ colabTunnelSSHPhase' = "reconnecting"
    /\ colabLastEffect' = "reconnectTunnel"
    /\ colabLastEvent' = "forceReconnectNow"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelCFPhase>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Low-frequency background self-healing tick (30s -> 60s) from channelUnavailable *)
ColabBackgroundReconnectTick(rid) ==
    /\ colabState = "channelUnavailable"
    /\ rid = colabActiveRunID
    /\ colabTunnelState = "active"
    /\ colabTunnelSSHPhase = "failed"
    /\ colabPrevState' = colabState
    /\ colabState' = "recoveringTunnel"
    /\ colabReconnectAttempt' = 5
    /\ colabReadyConfirmActive' = FALSE
    /\ colabTunnelAttempt' = 5
    /\ colabTunnelSSHPhase' = "reconnecting"
    /\ colabLastEffect' = "reconnectTunnel"
    /\ colabLastEvent' = "backgroundReconnectTick"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelCFPhase>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Ready -> channelUnavailable when the sole remaining usable channel fails/expires/closes with no in-flight recovery *)
ColabReadySoleChannelUnavailable(rid) ==
    /\ colabState = "ready"
    /\ rid = colabActiveRunID
    /\ colabTunnelState = "active"
    /\ (   (colabTunnelSSHPhase = "connected" /\ colabTunnelCFPhase \in {"disabled", "failed", "expired"})
        \/ (colabTunnelCFPhase = "active" /\ colabTunnelSSHPhase \in {"disabled", "failed"}))
    /\ colabPrevState' = colabState
    /\ colabState' = "channelUnavailable"
    /\ colabReadyConfirmActive' = FALSE
    /\ colabTunnelSSHPhase' = IF colabTunnelSSHPhase = "connected" THEN "failed" ELSE colabTunnelSSHPhase
    /\ colabTunnelCFPhase' = IF colabTunnelCFPhase = "active" THEN "failed" ELSE colabTunnelCFPhase
    /\ colabLastEffect' = IF colabReadyConfirmActive THEN "clearReadyConfirmation" ELSE "none"
    /\ colabLastEvent' = "exposeFailed"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelAttempt>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabReadyConfirmElapsed(rid) ==
    /\ colabState = "ready"
    /\ rid = colabActiveRunID
    /\ colabReadyConfirmActive = TRUE
    /\ colabPrevState' = colabState
    /\ colabReadyConfirmActive' = FALSE
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "readyConfirmationElapsed"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabTunnelDropped(rid) ==
    /\ colabState = "ready"
    /\ rid = colabActiveRunID
    /\ colabTunnelCFPhase /= "active"
    /\ colabPrevState' = colabState
    /\ colabState' = "recoveringTunnel"
    /\ colabReconnectAttempt' = 1
    /\ colabReadyConfirmActive' = FALSE
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 1
    /\ colabTunnelSSHPhase' = "reconnecting"
    /\ colabLastEffect' = "clearReadyConfirmAndReconnect"
    /\ colabLastEvent' = "tunnelDropped"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabTunnelRecovered(rid) ==
    /\ colabState = "recoveringTunnel"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "ready"
    /\ colabReconnectAttempt' = 0
    /\ colabReadyConfirmActive' = FALSE
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connected"
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "tunnelRecovered"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabTunnelReconnectFailed(rid, is404) ==
    /\ colabState = "recoveringTunnel"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ IF is404 THEN
           /\ colabState' = "sessionLost"
           /\ colabActiveRunID' = 0
           /\ colabNextRunID' = NextColabRunID(colabNextRunID)
           /\ colabReconnectAttempt' = 0
           /\ colabTunnelState' = "sessionLost"
           /\ colabTunnelAttempt' = 0
           /\ colabTunnelSSHPhase' = "disabled"
           /\ colabTunnelCFPhase' = "disabled"
           /\ colabLastEffect' = "lockTunnelAndRecordSessionLost"
           /\ colabLastEvent' = "tunnel404"
       ELSE IF colabReconnectAttempt >= 5 THEN
           (* Preserve-GPU-First: 5th non-404 reconnect failure enters channelUnavailable, NEVER kills GPU! *)
           /\ colabState' = "channelUnavailable"
           /\ colabActiveRunID' = colabActiveRunID
           /\ colabNextRunID' = colabNextRunID
           /\ colabReconnectAttempt' = 0
           /\ colabTunnelState' = "active"
           /\ colabTunnelAttempt' = 0
           /\ colabTunnelSSHPhase' = "failed"
           /\ colabTunnelCFPhase' = IF colabTunnelCFPhase = "starting" THEN "failed" ELSE colabTunnelCFPhase
           /\ colabLastEffect' = "none"
           /\ colabLastEvent' = "exposeFailed"
       ELSE
           /\ colabState' = "recoveringTunnel"
           /\ colabActiveRunID' = colabActiveRunID
           /\ colabNextRunID' = colabNextRunID
           /\ colabReconnectAttempt' = colabReconnectAttempt + 1
           /\ colabTunnelState' = "active"
           /\ colabTunnelAttempt' = colabReconnectAttempt + 1
           /\ colabTunnelSSHPhase' = "reconnecting"
           /\ colabTunnelCFPhase' = colabTunnelCFPhase
           /\ colabLastEffect' = "reconnectTunnel"
           /\ colabLastEvent' = "tunnelReconnectFailed"
    /\ UNCHANGED <<colabAllocAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Explicit token-gated stop / wind-down across ALL billed states *)
ColabRequestWindDown ==
    /\ colabState \in {"mountingDrive", "bootstrapping", "workloadFailed", "exposing", "ready", "recoveringTunnel", "channelUnavailable"}
    /\ colabPrevState' = colabState
    /\ colabState' = "windingDown"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReconnectAttempt' = 0
    /\ colabReadyConfirmActive' = FALSE
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "lockTunnelAndStopAndVerify"
    /\ colabLastEvent' = "requestExplicitStop"
    /\ UNCHANGED <<colabAllocAttempt, colabReattachOrigin, colabCancelKind>>
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Safe app-termination local detach: NEVER emits stop/unassign or closes remote Cloudflare tunnel *)
ColabPrepareForAppTermination ==
    /\ colabState /= "idle"
    /\ colabPrevState' = colabState
    /\ colabState' = "idle"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabAllocAttempt' = 0
    /\ colabReconnectAttempt' = 0
    /\ colabReadyConfirmActive' = FALSE
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabReattachOrigin' = "none"
    /\ colabCancelKind' = "none"
    /\ colabTunnelState' = "disconnected"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRow1' = IF orphanRow1 = "attaching" THEN "idle" ELSE orphanRow1
    /\ colabLastEffect' = "detachLocalOnlyForTermination"
    /\ colabLastEvent' = "prepareForAppTermination"
    /\ UNCHANGED <<colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabWindDownVerified(rid) ==
    /\ colabState = "windingDown"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "receipt"
    /\ colabActiveRunID' = 0
    /\ colabLastEffect' = "scheduleReceiptHitstop"
    /\ colabLastEvent' = "windDownVerified"
    /\ UNCHANGED <<colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabWindDownUnverified(rid) ==
    /\ colabState = "windingDown"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "failed"
    /\ colabActiveRunID' = 0
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "windDownUnverified"
    /\ UNCHANGED <<colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabReceiptDismissed ==
    /\ colabState = "receipt"
    /\ colabPrevState' = colabState
    /\ colabState' = "idle"
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "receiptDismissed"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabStaleAllocationCleanup(rid) ==
    /\ (rid /= colabActiveRunID \/ colabState /= "allocating")
    /\ colabPrevState' = colabState
    /\ colabLastEffect' = "releaseRejectedEndpoint"
    /\ colabLastEvent' = "staleAllocationSucceeded"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

ColabRequestAttachRow1 ==
    /\ colabState \in {"idle", "sessionLost", "failed"}
    /\ orphanRow1 \in {"idle", "confirmingStop"}
    /\ orphanRow2 /= "attaching"
    /\ orphanRowRestart /= "attaching"
    /\ colabPrevState' = colabState
    /\ colabState' = "reattaching"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabReattachOrigin' = "externalTakeover"
    /\ colabCancelKind' = "none"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connecting"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRow1' = "attaching"
    /\ orphanRow2' = IF orphanRow2 = "confirmingStop" THEN "idle" ELSE orphanRow2
    /\ orphanRowRestart' = IF orphanRowRestart = "confirmingStop" THEN "idle" ELSE orphanRowRestart
    /\ orphanBulkStop' = "idle"
    /\ colabLastEffect' = "reattachTunnel"
    /\ colabLastEvent' = "startExternalTakeover"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase>>

ColabStartAppRestartRecovery ==
    /\ colabState \in {"idle", "sessionLost", "failed"}
    /\ orphanRowRestart = "absent"
    /\ colabPrevState' = colabState
    /\ colabState' = "reattaching"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabReattachOrigin' = "appRestartRecovery"
    /\ colabCancelKind' = "none"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connecting"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "reattachTunnel"
    /\ colabLastEvent' = "startAppRestartRecovery"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabReattachSucceeded(rid) ==
    /\ colabState = "reattaching"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "ready"
    /\ colabReadyConfirmActive' = TRUE
    /\ colabReattachOrigin' = "none"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connected"
    /\ orphanRow1' = IF colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "absent" ELSE orphanRow1
    /\ colabLastEffect' = "markExternalTakenOver"
    /\ colabLastEvent' = "reattachSucceeded"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabReattachFailed404(rid) ==
    /\ colabState = "reattaching"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "sessionLost"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReattachOrigin' = "none"
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRow1' = IF colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "absent" ELSE orphanRow1
    /\ colabLastEffect' = IF colabReattachOrigin = "externalTakeover" THEN "lockTunnelRemoveExternalAndRecordLost" ELSE "lockTunnelAndRecordSessionLost"
    /\ colabLastEvent' = "reattachFailed404"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow2, orphanRowRestart, orphanBulkStop>>

(* Preserve-GPU-First: transient reattach failure enters channelUnavailable self-healing without losing endpoint! *)
ColabReattachFailedTransient(rid) ==
    /\ colabState = "reattaching"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "channelUnavailable"
    /\ colabReattachOrigin' = "none"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "failed"
    /\ colabTunnelCFPhase' = "failed"
    /\ orphanRow1' = IF colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "absent" ELSE orphanRow1
    /\ colabLastEffect' = IF colabReattachOrigin = "externalTakeover" THEN "markExternalTakenOver" ELSE "none"
    /\ colabLastEvent' = "reattachFailedTransient"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabReattachProxyGuardBlocked(rid) ==
    /\ colabState = "reattaching"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "sessionLost"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReattachOrigin' = "none"
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRow1' = IF colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "idle" ELSE orphanRow1
    /\ orphanRowRestart' = IF colabReattachOrigin = "appRestartRecovery" THEN "idle" ELSE orphanRowRestart
    /\ orphanBannerPhase' = IF orphanBannerPhase /= "scanFailed" THEN "expanded" ELSE orphanBannerPhase
    /\ orphanBulkStop' = IF colabReattachOrigin = "appRestartRecovery" /\ orphanRowRestart = "absent" THEN "idle" ELSE orphanBulkStop
    /\ colabLastEffect' = "lockTunnelRestoreAndRecordSessionLost"
    /\ colabLastEvent' = "reattachProxyGuardBlocked"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanRow2>>

(* Preserve-GPU-First: plain requestCancel (without UserReleaseToken) ONLY cancels pre-billing, allocation, or non-destructive reattach *)
ColabCancelActive ==
    /\ colabState \in {"preflight", "allocating", "reattaching"}
    /\ colabPrevState' = colabState
    /\ colabState' = "canceling"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabAllocAttempt' = 0
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabCancelKind' =
        IF colabState = "preflight" THEN "newRunPreBilling"
        ELSE IF colabState = "allocating" THEN "inFlightAllocation"
        ELSE "reattachDetachment"
    /\ colabTunnelState' = IF colabState \in {"preflight", "allocating"} THEN colabTunnelState ELSE "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = IF colabState \in {"preflight", "allocating"} THEN colabTunnelSSHPhase ELSE "disabled"
    /\ colabTunnelCFPhase' = IF colabState \in {"preflight", "allocating"} THEN colabTunnelCFPhase ELSE "disabled"
    /\ colabLastEffect' =
        IF colabState = "preflight" THEN "abortPreBillingLaunch"
        ELSE IF colabState = "allocating" THEN "abortAllocationAndReconcile"
        ELSE "detachReattachWithoutUnassign"
    /\ colabLastEvent' = "requestCancel"
    /\ UNCHANGED <<colabReconnectAttempt, colabReadyConfirmActive, colabReattachOrigin, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabCancelVerified(rid) ==
    /\ colabState = "canceling"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = "idle"
    /\ colabActiveRunID' = 0
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabCancelKind' = "none"
    /\ colabReattachOrigin' = "none"
    /\ orphanRow1' = IF colabCancelKind = "reattachDetachment" /\ colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "idle" ELSE orphanRow1
    /\ orphanRowRestart' = IF colabCancelKind = "reattachDetachment" /\ colabReattachOrigin = "appRestartRecovery" THEN "idle" ELSE orphanRowRestart
    /\ orphanBannerPhase' = IF colabCancelKind = "reattachDetachment" /\ orphanBannerPhase /= "scanFailed" THEN "expanded" ELSE orphanBannerPhase
    /\ colabLastEffect' = IF colabCancelKind = "reattachDetachment" THEN "restoreExternalAfterDetachZeroCost" ELSE "none"
    /\ colabLastEvent' = "cancelVerified"
    /\ UNCHANGED <<colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanRow2, orphanBulkStop>>

ColabCancelUnverified(rid) ==
    /\ colabState = "canceling"
    /\ rid = colabActiveRunID
    /\ colabPrevState' = colabState
    /\ colabState' = IF colabCancelKind \in {"newRunBilled", "inFlightAllocation"} THEN "failed" ELSE "idle"
    /\ colabActiveRunID' = 0
    /\ colabPendingDriveMount' = FALSE
    /\ colabDriveAfterBootstrap' = FALSE
    /\ colabCancelKind' = "none"
    /\ colabReattachOrigin' = "none"
    /\ orphanRow1' = IF colabCancelKind = "reattachDetachment" /\ colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "idle" ELSE orphanRow1
    /\ orphanRowRestart' = IF colabCancelKind = "reattachDetachment" /\ colabReattachOrigin = "appRestartRecovery" THEN "idle" ELSE orphanRowRestart
    /\ orphanBannerPhase' = IF colabCancelKind = "reattachDetachment" /\ orphanBannerPhase /= "scanFailed" THEN "expanded" ELSE orphanBannerPhase
    /\ colabLastEffect' = IF colabCancelKind = "reattachDetachment" THEN "restoreExternalAfterDetachZeroCost" ELSE "none"
    /\ colabLastEvent' = "cancelUnverified"
    /\ UNCHANGED <<colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanRow2, orphanBulkStop>>

ColabParkForShuttle ==
    /\ colabState \in {"ready", "reattaching", "channelUnavailable", "recoveringTunnel"}
    /\ colabPrevState' = colabState
    /\ colabState' = "parkedForShuttle"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReconnectAttempt' = 0
    /\ colabReadyConfirmActive' = FALSE
    /\ colabReattachOrigin' = "none"
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRow1' = IF colabState = "reattaching" /\ colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "absent" ELSE orphanRow1
    /\ colabLastEffect' = "detachLocalTunnelForShuttle"
    /\ colabLastEvent' = "parkForShuttle"
    /\ UNCHANGED <<colabAllocAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabYieldToRemoteOwner ==
    /\ colabState \in {"ready", "reattaching", "channelUnavailable", "recoveringTunnel", "exposing", "parkedForShuttle"}
    /\ colabPrevState' = colabState
    /\ colabState' = "handedOff"
    /\ colabActiveRunID' = 0
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReconnectAttempt' = 0
    /\ colabReadyConfirmActive' = FALSE
    /\ colabReattachOrigin' = "none"
    /\ colabTunnelState' = "lockedClosed"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "disabled"
    /\ colabTunnelCFPhase' = "disabled"
    /\ orphanRow1' = IF colabState = "reattaching" /\ colabReattachOrigin = "externalTakeover" /\ orphanRow1 = "attaching" THEN "absent" ELSE orphanRow1
    /\ colabLastEffect' = "detachLocalTunnelForShuttle"
    /\ colabLastEvent' = "yieldToRemoteOwner"
    /\ UNCHANGED <<colabAllocAttempt, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabResumeFromShuttle ==
    /\ colabState = "parkedForShuttle"
    /\ colabPrevState' = colabState
    /\ colabState' = "reattaching"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReattachOrigin' = "appRestartRecovery"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connecting"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "reattachTunnel"
    /\ colabLastEvent' = "resumeFromShuttle"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabTakeoverFromShuttle ==
    /\ colabState = "handedOff"
    /\ colabPrevState' = colabState
    /\ colabState' = "reattaching"
    /\ colabActiveRunID' = colabNextRunID
    /\ colabNextRunID' = NextColabRunID(colabNextRunID)
    /\ colabReattachOrigin' = "appRestartRecovery"
    /\ colabTunnelState' = "active"
    /\ colabTunnelAttempt' = 0
    /\ colabTunnelSSHPhase' = "connecting"
    /\ colabTunnelCFPhase' = "disabled"
    /\ colabLastEffect' = "reattachTunnel"
    /\ colabLastEvent' = "takeoverFromShuttle"
    /\ UNCHANGED <<colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabCancelKind, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart, orphanBulkStop>>

ColabResetFromTerminal ==
    /\ colabState \in {"sessionLost", "failed", "handedOff"}
    /\ colabPrevState' = colabState
    /\ colabState' = "idle"
    /\ colabLastEffect' = "none"
    /\ colabLastEvent' = "resetToIdle"
    /\ UNCHANGED <<colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind>>
    /\ ColabKeepTunnelDriveOrphan

OrphanArmStopRow2 ==
    /\ orphanRow1 /= "attaching"
    /\ orphanRowRestart /= "attaching"
    /\ orphanRow2 = "idle"
    /\ colabPrevState' = colabState
    /\ orphanRow2' = "confirmingStop"
    /\ colabLastEvent' = "orphanArmStopRow2"
    /\ colabLastEffect' = "none"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRowRestart, orphanBulkStop>>

OrphanArmBulkStop ==
    /\ orphanRow1 \in {"idle", "confirmingStop"}
    /\ orphanRow2 \in {"idle", "confirmingStop"}
    /\ orphanRowRestart /= "attaching"
    /\ colabPrevState' = colabState
    /\ orphanBulkStop' = "confirming"
    /\ colabLastEvent' = "orphanArmBulkStop"
    /\ colabLastEffect' = "none"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanBannerPhase, orphanRow1, orphanRow2, orphanRowRestart>>

OrphanScanFailed ==
    /\ colabPrevState' = colabState
    /\ orphanBannerPhase' = "scanFailed"
    /\ orphanBulkStop' = "idle"
    /\ colabLastEvent' = "orphanScanFailed"
    /\ colabLastEffect' = "none"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanRow1, orphanRow2, orphanRowRestart>>

(* CE #1: sessionsRefreshed while an external row is `.attaching` MUST preserve `.attaching` row & clear bulkStop *)
OrphanSessionsRefreshedDuringReattach ==
    /\ orphanRow1 = "attaching"
    /\ colabPrevState' = colabState
    /\ orphanRow1' = "attaching"
    /\ orphanBulkStop' = "idle"
    /\ orphanBannerPhase' = IF orphanBannerPhase \in {"hidden", "settled", "scanFailed"} THEN "collapsed" ELSE orphanBannerPhase
    /\ colabLastEvent' = "orphanSessionsRefreshedDuringReattach"
    /\ colabLastEffect' = "none"
    /\ UNCHANGED <<colabState, colabActiveRunID, colabNextRunID, colabAllocAttempt, colabReconnectAttempt, colabReadyConfirmActive, colabPendingDriveMount, colabDriveAfterBootstrap, colabReattachOrigin, colabCancelKind, colabTunnelState, colabTunnelAttempt, colabTunnelSSHPhase, colabTunnelCFPhase, colabDriveState, colabDriveRemaining, colabDriveFuseVerified, colabDriveMyDriveVerified, orphanRow2, orphanRowRestart>>

CombinedColabNext ==
    \/ ColabStartNewRun
    \/ \E rid \in ColabRunIDs : ColabPreflightPassed(rid)
    \/ \E rid \in ColabRunIDs : ColabPreflightFailed(rid)
    \/ \E rid \in ColabRunIDs : ColabAllocationRetryVRAM(rid)
    \/ \E rid \in ColabRunIDs : ColabAllocationExhaustedVRAM(rid)
    \/ \E rid \in ColabRunIDs : ColabAllocationFailed(rid)
    \/ \E rid \in ColabRunIDs, wd \in BOOLEAN, dd \in BOOLEAN : ColabAllocationSucceeded(rid, wd, dd)
    \/ \E rid \in ColabRunIDs : ColabStaleAllocationCleanup(rid)
    \/ ColabDriveReceiveLink
    \/ ColabDriveCompletedImmediately
    \/ ColabDriveUserConfirm
    \/ \E hf \in BOOLEAN, hm \in BOOLEAN : ColabDriveVerifyResult(hf, hm)
    \/ ColabDriveSkipped
    \/ ColabDriveTimeout
    \/ \E rid \in ColabRunIDs : ColabBootstrapSucceeded(rid)
    \/ \E rid \in ColabRunIDs : ColabBootstrapFailed(rid)
    \/ \E rid \in ColabRunIDs : ColabRetryBootstrap(rid)
    \/ \E rid \in ColabRunIDs : ColabRetryDriveMount(rid)
    \/ \E rid \in ColabRunIDs : ColabSkipDriveAfterTimeout(rid)
    \/ \E rid \in ColabRunIDs : ColabWorkloadFailed404(rid)
    \/ \E rid \in ColabRunIDs, sshWon \in BOOLEAN : ColabExposeSucceeded(rid, sshWon)
    \/ \E rid \in ColabRunIDs : ColabExposeFailed(rid)
    \/ \E rid \in ColabRunIDs : ColabExposeProxyGuardBlocked(rid)
    \/ \E rid \in ColabRunIDs, is404 \in BOOLEAN : ColabExposeTunnelReconnectFailed(rid, is404)
    \/ \E rid \in ColabRunIDs : ColabRetryExpose(rid)
    \/ \E rid \in ColabRunIDs, sshWon \in BOOLEAN : ColabChannelUnavailableRecovered(rid, sshWon)
    \/ \E rid \in ColabRunIDs : ColabChannelUnavailable404(rid)
    \/ \E dropSSH \in BOOLEAN : ColabDualChannelIsolateFault(dropSSH)
    \/ \E restartSSH \in BOOLEAN : ColabReadyChannelRestart(restartSSH)
    \/ \E recoverSSH \in BOOLEAN : ColabDualChannelSingleRecovery(recoverSSH)
    \/ \E rid \in ColabRunIDs : ColabNetworkOrWakeForceReconnect(rid)
    \/ \E rid \in ColabRunIDs : ColabBackgroundReconnectTick(rid)
    \/ \E rid \in ColabRunIDs : ColabReadySoleChannelUnavailable(rid)
    \/ \E rid \in ColabRunIDs : ColabReadyConfirmElapsed(rid)
    \/ \E rid \in ColabRunIDs : ColabTunnelDropped(rid)
    \/ \E rid \in ColabRunIDs : ColabTunnelRecovered(rid)
    \/ \E rid \in ColabRunIDs, is404 \in BOOLEAN : ColabTunnelReconnectFailed(rid, is404)
    \/ ColabRequestWindDown
    \/ ColabPrepareForAppTermination
    \/ \E rid \in ColabRunIDs : ColabWindDownVerified(rid)
    \/ \E rid \in ColabRunIDs : ColabWindDownUnverified(rid)
    \/ ColabReceiptDismissed
    \/ ColabRequestAttachRow1
    \/ ColabStartAppRestartRecovery
    \/ \E rid \in ColabRunIDs : ColabReattachSucceeded(rid)
    \/ \E rid \in ColabRunIDs : ColabReattachFailed404(rid)
    \/ \E rid \in ColabRunIDs : ColabReattachFailedTransient(rid)
    \/ \E rid \in ColabRunIDs : ColabReattachProxyGuardBlocked(rid)
    \/ ColabCancelActive
    \/ \E rid \in ColabRunIDs : ColabCancelVerified(rid)
    \/ \E rid \in ColabRunIDs : ColabCancelUnverified(rid)
    \/ ColabParkForShuttle
    \/ ColabYieldToRemoteOwner
    \/ ColabResumeFromShuttle
    \/ ColabTakeoverFromShuttle
    \/ ColabResetFromTerminal
    \/ OrphanArmStopRow2
    \/ OrphanArmBulkStop
    \/ OrphanScanFailed
    \/ OrphanSessionsRefreshedDuringReattach

CombinedColabSpec == CombinedColabInit /\ [][CombinedColabNext]_CombinedColabVars

(* Weak-fairness recovery liveness: recoveringTunnel and channelUnavailable eventually recover or settle cleanly *)
CombinedColabFairSpec ==
    /\ CombinedColabSpec
    /\ WF_CombinedColabVars(\E rid \in ColabRunIDs : ColabTunnelRecovered(rid))
    /\ WF_CombinedColabVars(\E rid \in ColabRunIDs : ColabNetworkOrWakeForceReconnect(rid))
    /\ WF_CombinedColabVars(\E rid \in ColabRunIDs : ColabBackgroundReconnectTick(rid))
    /\ WF_CombinedColabVars(\E rid \in ColabRunIDs, sshWon \in BOOLEAN : ColabChannelUnavailableRecovered(rid, sshWon))

CombinedColabRecoveryLiveness ==
    (colabState \in {"recoveringTunnel", "channelUnavailable"})
        ~> (colabState \in {"ready", "sessionLost", "windingDown", "receipt"})

CombinedColabSafetyInvariant ==
    (* 1. Type & structural domain invariants *)
    /\ colabState \in ColabPipelineStates
    /\ colabTunnelState \in ColabTunnelStates
    /\ colabTunnelSSHPhase \in ColabTunnelSSHPhases
    /\ colabTunnelCFPhase \in ColabTunnelCFPhases
    /\ colabDriveState \in ColabDriveStates
    /\ orphanBannerPhase \in OrphanBannerPhases
    /\ orphanRow1 \in OrphanRowPhases
    /\ orphanRow2 \in OrphanRowPhases
    /\ orphanRowRestart \in OrphanRowPhases
    /\ orphanBulkStop \in OrphanBulkPhases
    /\ colabAllocAttempt \in 0..3
    /\ colabReconnectAttempt \in 0..5
    /\ colabTunnelAttempt \in 0..5
    /\ colabPendingDriveMount \in BOOLEAN
    /\ colabDriveAfterBootstrap \in BOOLEAN
    (* 1b. Deferred Drive mount structural consistency *)
    /\ (colabPendingDriveMount => colabState = "bootstrapping")
    /\ (colabDriveAfterBootstrap => colabState = "mountingDrive")
    /\ ((colabState = "mountingDrive" /\ colabDriveAfterBootstrap)
        => colabPrevState \in {"bootstrapping", "mountingDrive"})
    (* 2. Anti-double-open: allocateSession is ONLY emitted when transitioning preflight -> allocating *)
    /\ (colabLastEffect = "allocateSession" => (colabPrevState = "preflight" /\ colabState = "allocating"))
    (* 2b. Late stale allocation cleanup: stale allocation NEVER mutates state and ALWAYS emits releaseRejectedEndpoint *)
    /\ (colabLastEvent = "staleAllocationSucceeded"
        => (colabState = colabPrevState /\ colabLastEffect = "releaseRejectedEndpoint"))
    (* 2c. In-flight allocation cancel reconciles remote assignments rather than pure local abort *)
    /\ ((colabPrevState = "allocating" /\ colabLastEvent = "requestCancel")
        => (colabState = "canceling" /\ colabCancelKind = "inFlightAllocation" /\ colabLastEffect = "abortAllocationAndReconcile"))
    (* 3. Cancel-reattach NEVER unassigns: reattachDetachment never emits stop/unassign *)
    /\ ((colabState = "canceling" /\ colabCancelKind = "reattachDetachment")
        => colabLastEffect = "detachReattachWithoutUnassign")
    /\ ((colabPrevState = "reattaching" /\ colabLastEvent = "requestCancel")
        => (colabState = "canceling" /\ colabCancelKind = "reattachDetachment" /\ colabLastEffect = "detachReattachWithoutUnassign"))
    (* 3b. All 4 cancel kinds exit canceling cleanly on cancelUnverified (no infinite canceling deadlock) *)
    /\ ((colabPrevState = "canceling" /\ colabLastEvent = "cancelUnverified")
        => colabState \in {"idle", "failed"})
    (* 4. Pre-stop tunnel lock: windingDown and billed cancel ALWAYS hold tunnel lockedClosed *)
    /\ (colabState = "windingDown" => colabTunnelState = "lockedClosed")
    /\ ((colabState = "canceling" /\ colabCancelKind = "newRunBilled") => colabTunnelState = "lockedClosed")
    (* 5. Ready hitstop preemption: readyConfirmationActive is FALSE outside ready (including recoveringTunnel & channelUnavailable) *)
    /\ (colabReadyConfirmActive => colabState = "ready")
    /\ (colabState \in {"recoveringTunnel", "channelUnavailable"} => ~colabReadyConfirmActive)
    (* 6. Attach / Stop mutual exclusion & Deadlock A/B impossibility *)
    /\ ((orphanRow1 = "attaching" \/ orphanRow2 = "attaching" \/ orphanRowRestart = "attaching")
        => (orphanBulkStop = "idle" /\ orphanRow1 /= "confirmingStop" /\ orphanRow2 /= "confirmingStop" /\ orphanRowRestart /= "confirmingStop"))
    /\ (orphanRow1 = "attaching"
        => (   (colabState = "reattaching" /\ colabReattachOrigin = "externalTakeover")
            \/ (colabState = "canceling" /\ colabCancelKind = "reattachDetachment" /\ colabReattachOrigin = "externalTakeover")))
    (* 7. Anti-vacuous Drive mount: mounted requires BOTH verified /proc/mounts fuse.drive AND MyDrive presence *)
    /\ (colabDriveState = "mounted" => (colabDriveFuseVerified /\ colabDriveMyDriveVerified))
    (* 8. No-orphan billing: non-billing idle/receipt/failed never come directly from active billing without cancel/windDown/sessionLost *)
    /\ ((colabState = "receipt" /\ colabPrevState /= "receipt") => colabPrevState = "windingDown")
    /\ ((colabState = "failed" /\ colabPrevState /= "failed") => colabPrevState \in {"preflight", "allocating", "windingDown", "canceling"})
    (* 9. Bounded tunnel reconnect attempts *)
    /\ (colabState = "recoveringTunnel" => colabReconnectAttempt \in 1..5)
    (* 10. Preserve-GPU-First: exposeFailed NEVER cancels or stops a live billed GPU *)
    /\ (colabLastEvent = "exposeFailed"
        => (colabState = "channelUnavailable" /\ colabLastEffect /= "lockTunnelAndStopBilled" /\ colabLastEffect /= "lockTunnelAndStopAndVerify"))
    (* 11. Dual-Channel Independence: ready always holds >= 1 usable channel; channelUnavailable & workloadFailed remain billed & busy *)
    /\ (colabState = "ready" => ColabTunnelAnyUsable(colabTunnelState, colabTunnelSSHPhase, colabTunnelCFPhase))
    /\ (colabState = "channelUnavailable" => (ColabIsBilling(colabState, colabCancelKind) /\ ColabPipelineBusy(colabState)))
    /\ (colabState = "workloadFailed" => (ColabIsBilling(colabState, colabCancelKind) /\ ColabPipelineBusy(colabState)))
    (* 12. Phase 0 Anti-Accidental Release: bootstrap/drive failures, plain cancel, and app termination NEVER unassign a live GPU *)
    /\ (colabLastEvent \in {"bootstrapFailed", "driveMountTimedOut"}
        => (colabState = "workloadFailed" /\ colabLastEffect /= "lockTunnelAndStopBilled" /\ colabLastEffect /= "lockTunnelAndStopAndVerify"))
    /\ (colabLastEvent = "requestCancel"
        => (colabPrevState \in {"preflight", "allocating", "reattaching"} /\ colabCancelKind /= "newRunBilled"))
    /\ (colabLastEvent = "prepareForAppTermination"
        => (colabState = "idle" /\ colabLastEffect = "detachLocalOnlyForTermination"))
    (* 13. Mode A Cross-Machine Shuttle Fencing: parkedForShuttle & handedOff are non-billing, non-reconnecting, and guard-fenced *)
    /\ (colabState \in {"parkedForShuttle", "handedOff"}
        => (   ~ColabIsBilling(colabState, colabCancelKind)
            /\ ~ColabAllowsAutoTunnelReconnect(colabState)
            /\ ~ColabAllowsGuardShutdown(colabState)
            /\ colabTunnelState = "lockedClosed"
            /\ ~colabReadyConfirmActive))
    /\ (colabLastEvent \in {"parkForShuttle", "yieldToRemoteOwner"}
        => (colabLastEffect = "detachLocalTunnelForShuttle" /\ colabState \in {"parkedForShuttle", "handedOff"}))
    /\ (colabPrevState = "handedOff"
        => (   colabState \in {"handedOff", "reattaching", "idle", "sessionLost"}
            /\ colabLastEffect /= "lockTunnelAndStopAndVerify"
            /\ colabLastEffect /= "lockTunnelAndStopBilled"))

(***************************************************************************)
(* Coupled ComputeSniperMachine x ColabPipelineMachine Joint Specification *)
(***************************************************************************)
SniperStates == {"idle", "armed", "waiting", "probing", "stopped"}
SniperModes == {"immediate", "windowed"}
SniperRecurrences == {"once", "daily"}
SniperStopReasons == {"none", "acquired", "windowExpired", "exhausted", "hardBlocked", "cancelled"}
SniperEffects == {"none", "startTick", "cancelTick", "sniperLaunch"}
SniperGenIDs == {1, 2}

VARIABLES
    sniperState,
    sniperMode,
    sniperRecurrence,
    sniperGen,
    sniperNextGen,
    sniperAttempt,
    sniperConsecutive429,
    sniperConsecutive412,
    sniperConsecutiveThrottleOr412,
    sniperConsecutiveProxyErr,
    sniperConsecutive503,
    sniperCandidatesLeft,
    sniperWindowOpen,
    sniperWindowExpiredFlag,
    sniperHardBlocked,
    sniperStopReason,
    sniperLastEffect

SniperVars == <<
    sniperState,
    sniperMode,
    sniperRecurrence,
    sniperGen,
    sniperNextGen,
    sniperAttempt,
    sniperConsecutive429,
    sniperConsecutive412,
    sniperConsecutiveThrottleOr412,
    sniperConsecutiveProxyErr,
    sniperConsecutive503,
    sniperCandidatesLeft,
    sniperWindowOpen,
    sniperWindowExpiredFlag,
    sniperHardBlocked,
    sniperStopReason,
    sniperLastEffect
>>

CombinedSniperColabVars == <<CombinedColabVars, SniperVars>>

SniperInit ==
    /\ sniperState = "idle"
    /\ sniperMode = "immediate"
    /\ sniperRecurrence = "once"
    /\ sniperGen = 0
    /\ sniperNextGen = 1
    /\ sniperAttempt = 0
    /\ sniperConsecutive429 = 0
    /\ sniperConsecutive412 = 0
    /\ sniperConsecutiveThrottleOr412 = 0
    /\ sniperConsecutiveProxyErr = 0
    /\ sniperConsecutive503 = 0
    /\ sniperCandidatesLeft = 2
    /\ sniperWindowOpen = FALSE
    /\ sniperWindowExpiredFlag = FALSE
    /\ sniperHardBlocked = FALSE
    /\ sniperStopReason = "none"
    /\ sniperLastEffect = "none"

CombinedSniperColabInit ==
    /\ CombinedColabInit
    /\ SniperInit

SniperStartImmediate ==
    /\ sniperState \in {"idle", "stopped"}
    /\ ~ColabPipelineBusy(colabState)
    /\ sniperCandidatesLeft >= 1
    /\ sniperState' = "waiting"
    /\ sniperMode' = "immediate"
    /\ sniperRecurrence' = "once"
    /\ sniperGen' = sniperNextGen
    /\ sniperNextGen' = NextColabRunID(sniperNextGen)
    /\ sniperAttempt' = 1
    /\ sniperConsecutive429' = 0
    /\ sniperConsecutive412' = 0
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutiveProxyErr' = 0
    /\ sniperConsecutive503' = 0
    /\ sniperWindowExpiredFlag' = FALSE
    /\ sniperHardBlocked' = FALSE
    /\ sniperStopReason' = "none"
    /\ sniperLastEffect' = "startTick"
    /\ UNCHANGED <<sniperCandidatesLeft, sniperWindowOpen, CombinedColabVars>>

SniperStartWindowedArmed(recur) ==
    /\ recur \in SniperRecurrences
    /\ sniperState \in {"idle", "stopped"}
    /\ ~ColabPipelineBusy(colabState)
    /\ sniperCandidatesLeft >= 1
    /\ ~sniperWindowOpen
    /\ sniperState' = "armed"
    /\ sniperMode' = "windowed"
    /\ sniperRecurrence' = recur
    /\ sniperGen' = sniperNextGen
    /\ sniperNextGen' = NextColabRunID(sniperNextGen)
    /\ sniperAttempt' = 0
    /\ sniperConsecutive429' = 0
    /\ sniperConsecutive412' = 0
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutiveProxyErr' = 0
    /\ sniperConsecutive503' = 0
    /\ sniperWindowExpiredFlag' = FALSE
    /\ sniperHardBlocked' = FALSE
    /\ sniperStopReason' = "none"
    /\ sniperLastEffect' = "startTick"
    /\ UNCHANGED <<sniperCandidatesLeft, sniperWindowOpen, CombinedColabVars>>

SniperClockWindowOpened ==
    /\ sniperMode = "windowed"
    /\ ~sniperWindowOpen
    /\ sniperWindowOpen' = TRUE
    /\ sniperWindowExpiredFlag' = FALSE
    /\ UNCHANGED <<
        sniperState, sniperMode, sniperRecurrence, sniperGen, sniperNextGen, sniperAttempt,
        sniperConsecutive429, sniperConsecutive412, sniperConsecutiveThrottleOr412,
        sniperConsecutiveProxyErr, sniperConsecutive503, sniperCandidatesLeft, sniperHardBlocked,
        sniperStopReason, sniperLastEffect, CombinedColabVars
       >>

SniperClockWindowClosed ==
    /\ sniperMode = "windowed"
    /\ sniperWindowOpen
    /\ sniperWindowOpen' = FALSE
    /\ IF sniperState = "probing"
       THEN /\ sniperWindowExpiredFlag' = TRUE
            /\ UNCHANGED <<sniperState, sniperStopReason, sniperLastEffect, sniperConsecutiveThrottleOr412, sniperConsecutive503, sniperGen, sniperNextGen>>
       ELSE IF sniperState \in {"armed", "waiting"}
            THEN IF sniperRecurrence = "daily"
                 THEN /\ sniperState' = "armed"
                      /\ sniperConsecutiveThrottleOr412' = 0
                      /\ sniperConsecutive503' = 0
                      /\ sniperGen' = sniperNextGen
                      /\ sniperNextGen' = NextColabRunID(sniperNextGen)
                      /\ sniperLastEffect' = "startTick"
                      /\ UNCHANGED <<sniperWindowExpiredFlag, sniperStopReason>>
                 ELSE /\ sniperState' = "stopped"
                      /\ sniperConsecutiveThrottleOr412' = 0
                      /\ sniperConsecutive503' = 0
                      /\ sniperStopReason' = "windowExpired"
                      /\ sniperLastEffect' = "cancelTick"
                      /\ UNCHANGED <<sniperWindowExpiredFlag, sniperGen, sniperNextGen>>
            ELSE UNCHANGED <<sniperState, sniperWindowExpiredFlag, sniperStopReason, sniperLastEffect, sniperConsecutiveThrottleOr412, sniperConsecutive503, sniperGen, sniperNextGen>>
    /\ UNCHANGED <<
        sniperMode, sniperRecurrence, sniperAttempt,
        sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr,
        sniperCandidatesLeft, sniperHardBlocked, CombinedColabVars
       >>

(* CE #13: updateCadence past windowEndAt expires/rolls over cleanly instead of arming tick past windowEndAt *)
SniperUpdateCadenceExpired ==
    /\ sniperState = "waiting"
    /\ sniperMode = "windowed"
    /\ ~sniperWindowOpen
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutive503' = 0
    /\ IF sniperRecurrence = "daily"
       THEN /\ sniperState' = "armed"
            /\ sniperGen' = sniperNextGen
            /\ sniperNextGen' = NextColabRunID(sniperNextGen)
            /\ sniperLastEffect' = "startTick"
            /\ UNCHANGED sniperStopReason
       ELSE /\ sniperState' = "stopped"
            /\ sniperStopReason' = "windowExpired"
            /\ sniperLastEffect' = "cancelTick"
            /\ UNCHANGED <<sniperGen, sniperNextGen>>
    /\ UNCHANGED <<
        sniperMode, sniperRecurrence, sniperAttempt,
        sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr,
        sniperCandidatesLeft, sniperWindowOpen, sniperWindowExpiredFlag,
        sniperHardBlocked, CombinedColabVars
       >>

SniperLaunchProbe ==
    /\ (sniperState = "waiting" \/ (sniperState = "armed" /\ sniperMode = "windowed" /\ sniperWindowOpen))
    /\ (sniperMode = "immediate" \/ sniperWindowOpen)
    /\ ~ColabPipelineBusy(colabState)
    /\ ColabStartNewRun
    /\ sniperState' = "probing"
    /\ sniperGen' = sniperNextGen
    /\ sniperNextGen' = NextColabRunID(sniperNextGen)
    /\ sniperAttempt' = IF sniperAttempt = 0 THEN 1 ELSE sniperAttempt
    /\ sniperWindowExpiredFlag' = FALSE
    /\ sniperLastEffect' = "sniperLaunch"
    /\ UNCHANGED <<
        sniperMode, sniperRecurrence, sniperConsecutive429, sniperConsecutive412,
        sniperConsecutiveThrottleOr412, sniperConsecutiveProxyErr, sniperConsecutive503, sniperCandidatesLeft,
        sniperWindowOpen, sniperHardBlocked, sniperStopReason
       >>

SniperProbeSucceeded ==
    /\ sniperState = "probing"
    /\ colabState \in {"ready", "channelUnavailable"}
    /\ sniperState' = "stopped"
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutive503' = 0
    /\ sniperStopReason' = "acquired"
    /\ sniperLastEffect' = "cancelTick"
    /\ UNCHANGED <<
        sniperMode, sniperRecurrence, sniperGen, sniperNextGen, sniperAttempt,
        sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr,
        sniperCandidatesLeft, sniperWindowOpen, sniperWindowExpiredFlag,
        sniperHardBlocked, CombinedColabVars
       >>

SniperProbeFailedSettled(outcome) ==
    /\ sniperState = "probing"
    /\ colabState \in {"failed", "idle", "sessionLost"}
    /\ outcome \in {"hard401_403", "capacity503", "reject400", "limit429", "limit412", "proxyErr"}
    /\ IF outcome = "hard401_403" THEN
           /\ sniperState' = "stopped"
           /\ sniperConsecutiveThrottleOr412' = 0
           /\ sniperConsecutive503' = 0
           /\ sniperHardBlocked' = TRUE
           /\ sniperStopReason' = "hardBlocked"
           /\ sniperLastEffect' = "cancelTick"
           /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr, sniperCandidatesLeft, sniperGen, sniperNextGen, sniperAttempt>>
       ELSE IF (sniperMode = "windowed" /\ (sniperWindowExpiredFlag \/ ~sniperWindowOpen)) THEN
           /\ sniperConsecutiveThrottleOr412' = 0
           /\ sniperConsecutive503' = 0
           /\ IF sniperRecurrence = "daily" THEN
                  /\ sniperState' = "armed"
                  /\ sniperGen' = sniperNextGen
                  /\ sniperNextGen' = NextColabRunID(sniperNextGen)
                  /\ sniperLastEffect' = "startTick"
                  /\ UNCHANGED <<sniperStopReason, sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr, sniperCandidatesLeft, sniperHardBlocked, sniperAttempt>>
              ELSE
                  /\ sniperState' = "stopped"
                  /\ sniperStopReason' = "windowExpired"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr, sniperCandidatesLeft, sniperHardBlocked, sniperGen, sniperNextGen, sniperAttempt>>
       ELSE IF outcome = "limit429" THEN
           /\ sniperConsecutive503' = 0
           /\ IF sniperConsecutive429 + 1 >= 3 \/ sniperConsecutiveThrottleOr412 + 1 >= 4 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperConsecutive429' = IF sniperConsecutive429 + 1 >= 3 THEN 3 ELSE sniperConsecutive429 + 1
                  /\ sniperConsecutiveThrottleOr412' = 0
                  /\ sniperHardBlocked' = TRUE
                  /\ sniperStopReason' = "hardBlocked"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperGen, sniperNextGen, sniperAttempt>>
              ELSE IF sniperAttempt >= 3 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperConsecutiveThrottleOr412' = 0
                  /\ sniperStopReason' = "exhausted"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperConsecutive429, sniperHardBlocked, sniperGen, sniperNextGen, sniperAttempt>>
              ELSE
                  /\ sniperState' = "waiting"
                  /\ sniperConsecutive429' = sniperConsecutive429 + 1
                  /\ sniperConsecutiveThrottleOr412' = sniperConsecutiveThrottleOr412 + 1
                  /\ sniperAttempt' = sniperAttempt + 1
                  /\ sniperGen' = sniperNextGen
                  /\ sniperNextGen' = NextColabRunID(sniperNextGen)
                  /\ sniperLastEffect' = "startTick"
                  /\ UNCHANGED <<sniperHardBlocked, sniperStopReason>>
           /\ sniperConsecutive412' = 0
           /\ UNCHANGED <<sniperConsecutiveProxyErr, sniperCandidatesLeft>>
       ELSE IF outcome = "proxyErr" THEN
           /\ sniperConsecutive503' = 0
           /\ IF sniperConsecutiveProxyErr + 1 >= 5 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperConsecutiveProxyErr' = 5
                  /\ sniperConsecutiveThrottleOr412' = 0
                  /\ sniperHardBlocked' = TRUE
                  /\ sniperStopReason' = "hardBlocked"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperGen, sniperNextGen, sniperAttempt>>
              ELSE IF sniperAttempt >= 3 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperConsecutiveThrottleOr412' = 0
                  /\ sniperStopReason' = "exhausted"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperConsecutiveProxyErr, sniperHardBlocked, sniperGen, sniperNextGen, sniperAttempt>>
              ELSE
                  /\ sniperState' = "waiting"
                  /\ sniperConsecutiveProxyErr' = sniperConsecutiveProxyErr + 1
                  /\ sniperAttempt' = sniperAttempt + 1
                  /\ sniperGen' = sniperNextGen
                  /\ sniperNextGen' = NextColabRunID(sniperNextGen)
                  /\ sniperLastEffect' = "startTick"
                  /\ UNCHANGED <<sniperConsecutiveThrottleOr412, sniperHardBlocked, sniperStopReason>>
           /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperCandidatesLeft>>
       ELSE IF outcome = "reject400" THEN
           /\ sniperConsecutiveThrottleOr412' = 0
           /\ sniperConsecutive503' = 0
           /\ IF sniperCandidatesLeft <= 1 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperCandidatesLeft' = 0
                  /\ sniperHardBlocked' = TRUE
                  /\ sniperStopReason' = "hardBlocked"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperGen, sniperNextGen, sniperAttempt>>
              ELSE IF sniperAttempt >= 3 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperStopReason' = "exhausted"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperCandidatesLeft, sniperHardBlocked, sniperGen, sniperNextGen, sniperAttempt>>
              ELSE
                  /\ sniperState' = "waiting"
                  /\ sniperCandidatesLeft' = sniperCandidatesLeft - 1
                  /\ sniperAttempt' = sniperAttempt + 1
                  /\ sniperGen' = sniperNextGen
                  /\ sniperNextGen' = NextColabRunID(sniperNextGen)
                  /\ sniperLastEffect' = "startTick"
                  /\ UNCHANGED <<sniperHardBlocked, sniperStopReason>>
           /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr>>
       ELSE IF outcome = "limit412" THEN
           /\ sniperConsecutive503' = 0
           /\ IF sniperConsecutive412 + 1 >= 3 \/ sniperConsecutiveThrottleOr412 + 1 >= 4 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperConsecutive412' = IF sniperConsecutive412 + 1 >= 3 THEN 3 ELSE sniperConsecutive412 + 1
                  /\ sniperConsecutiveThrottleOr412' = 0
                  /\ sniperHardBlocked' = TRUE
                  /\ sniperStopReason' = "hardBlocked"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperGen, sniperNextGen, sniperAttempt>>
              ELSE IF sniperAttempt >= 3 THEN
                  /\ sniperState' = "stopped"
                  /\ sniperConsecutiveThrottleOr412' = 0
                  /\ sniperStopReason' = "exhausted"
                  /\ sniperLastEffect' = "cancelTick"
                  /\ UNCHANGED <<sniperConsecutive412, sniperHardBlocked, sniperGen, sniperNextGen, sniperAttempt>>
              ELSE
                  /\ sniperState' = "waiting"
                  /\ sniperConsecutive412' = sniperConsecutive412 + 1
                  /\ sniperConsecutiveThrottleOr412' = sniperConsecutiveThrottleOr412 + 1
                  /\ sniperAttempt' = sniperAttempt + 1
                  /\ sniperGen' = sniperNextGen
                  /\ sniperNextGen' = NextColabRunID(sniperNextGen)
                  /\ sniperLastEffect' = "startTick"
                  /\ UNCHANGED <<sniperHardBlocked, sniperStopReason>>
           /\ sniperConsecutive429' = 0
           /\ UNCHANGED <<sniperConsecutiveProxyErr, sniperCandidatesLeft>>
       ELSE IF sniperConsecutive503 + 1 >= 30 THEN
           /\ sniperState' = "stopped"
           /\ sniperConsecutive503' = 0
           /\ sniperConsecutiveThrottleOr412' = 0
           /\ sniperHardBlocked' = TRUE
           /\ sniperStopReason' = "hardBlocked"
           /\ sniperLastEffect' = "cancelTick"
           /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr, sniperCandidatesLeft, sniperGen, sniperNextGen, sniperAttempt>>
       ELSE IF sniperAttempt >= 3 THEN
           /\ sniperState' = "stopped"
           /\ sniperConsecutiveThrottleOr412' = 0
           /\ sniperConsecutive503' = 0
           /\ sniperStopReason' = "exhausted"
           /\ sniperLastEffect' = "cancelTick"
           /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr, sniperCandidatesLeft, sniperHardBlocked, sniperGen, sniperNextGen, sniperAttempt>>
       ELSE
           /\ sniperState' = "waiting"
           /\ sniperConsecutive503' = sniperConsecutive503 + 1
           /\ sniperConsecutiveProxyErr' = 0
           /\ sniperAttempt' = sniperAttempt + 1
           /\ sniperGen' = sniperNextGen
           /\ sniperNextGen' = NextColabRunID(sniperNextGen)
           /\ sniperLastEffect' = "startTick"
           /\ UNCHANGED <<sniperConsecutive429, sniperConsecutive412, sniperConsecutiveThrottleOr412, sniperCandidatesLeft, sniperHardBlocked, sniperStopReason>>
    /\ UNCHANGED <<sniperMode, sniperRecurrence, sniperWindowOpen, sniperWindowExpiredFlag, CombinedColabVars>>

SniperCancel ==
    /\ sniperState \in {"armed", "waiting", "probing"}
    /\ sniperState' = "stopped"
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutive503' = 0
    /\ sniperStopReason' = "cancelled"
    /\ sniperLastEffect' = "cancelTick"
    /\ UNCHANGED <<
        sniperMode, sniperRecurrence, sniperGen, sniperNextGen, sniperAttempt,
        sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr,
        sniperCandidatesLeft, sniperWindowOpen, sniperWindowExpiredFlag,
        sniperHardBlocked, CombinedColabVars
       >>

(* Manual pipeline launch while sniper is armed/waiting cancels sniper before starting pipeline *)
SniperManualPipelineInterference ==
    /\ sniperState \in {"armed", "waiting"}
    /\ ~ColabPipelineBusy(colabState)
    /\ ColabStartNewRun
    /\ sniperState' = "stopped"
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutive503' = 0
    /\ sniperStopReason' = "cancelled"
    /\ sniperLastEffect' = "cancelTick"
    /\ UNCHANGED <<
        sniperMode, sniperRecurrence, sniperGen, sniperNextGen, sniperAttempt,
        sniperConsecutive429, sniperConsecutive412, sniperConsecutiveProxyErr,
        sniperCandidatesLeft, sniperWindowOpen, sniperWindowExpiredFlag,
        sniperHardBlocked
       >>

SniperDismissToIdle ==
    /\ sniperState = "stopped"
    /\ sniperState' = "idle"
    /\ sniperAttempt' = 0
    /\ sniperConsecutive429' = 0
    /\ sniperConsecutive412' = 0
    /\ sniperConsecutiveThrottleOr412' = 0
    /\ sniperConsecutiveProxyErr' = 0
    /\ sniperConsecutive503' = 0
    /\ sniperCandidatesLeft' = 2
    /\ sniperWindowExpiredFlag' = FALSE
    /\ sniperHardBlocked' = FALSE
    /\ sniperStopReason' = "none"
    /\ sniperLastEffect' = "cancelTick"
    /\ UNCHANGED <<sniperMode, sniperRecurrence, sniperGen, sniperNextGen, sniperWindowOpen, CombinedColabVars>>

CombinedSniperColabNext ==
    \/ (sniperState \in {"idle", "stopped", "probing"} /\ CombinedColabNext /\ UNCHANGED SniperVars)
    \/ SniperStartImmediate
    \/ \E recur \in SniperRecurrences : SniperStartWindowedArmed(recur)
    \/ SniperClockWindowOpened
    \/ SniperClockWindowClosed
    \/ SniperUpdateCadenceExpired
    \/ SniperLaunchProbe
    \/ SniperProbeSucceeded
    \/ \E o \in {"hard401_403", "capacity503", "reject400", "limit429", "limit412", "proxyErr"} : SniperProbeFailedSettled(o)
    \/ SniperCancel
    \/ SniperManualPipelineInterference
    \/ SniperDismissToIdle

CombinedSniperColabSpec ==
    CombinedSniperColabInit /\ [][CombinedSniperColabNext]_CombinedSniperColabVars

SniperPipelineMutex ==
    /\ (sniperState \in {"armed", "waiting"} => ~ColabPipelineBusy(colabState))
    /\ (sniperLastEffect = "sniperLaunch" => (sniperState = "probing" /\ colabState = "preflight"))

SniperWindowGuard ==
    (sniperMode = "windowed" /\ ~sniperWindowOpen) =>
        (sniperState /= "waiting" /\ sniperLastEffect /= "sniperLaunch" /\ (sniperState = "probing" => sniperWindowExpiredFlag))

SniperCircuitBreaker ==
    (sniperConsecutive429 >= 3 \/ sniperConsecutive412 >= 3 \/ sniperConsecutiveThrottleOr412 >= 4 \/ sniperConsecutiveProxyErr >= 5 \/ sniperConsecutive503 >= 30 \/ sniperHardBlocked) =>
        sniperState = "stopped"

SniperLiveness ==
    (sniperState \in {"armed", "waiting", "probing"}) ~> (sniperState \in {"idle", "stopped"})

SniperSafetyInvariant ==
    /\ sniperState \in SniperStates
    /\ sniperMode \in SniperModes
    /\ sniperRecurrence \in SniperRecurrences
    /\ sniperStopReason \in SniperStopReasons
    /\ sniperLastEffect \in SniperEffects
    /\ sniperAttempt \in 0..3
    /\ sniperConsecutive429 \in 0..3
    /\ sniperConsecutive412 \in 0..3
    /\ sniperConsecutiveThrottleOr412 \in 0..4
    /\ sniperConsecutiveProxyErr \in 0..5
    /\ sniperConsecutive503 \in 0..30
    /\ sniperCandidatesLeft \in 0..2
    /\ SniperPipelineMutex
    /\ SniperWindowGuard
    /\ SniperCircuitBreaker

(***************************************************************************)
(* 10. Orthogonal ColabModelSwapMachine x ColabPipelineMachine Spec        *)
(***************************************************************************)
SwapStates == {"idle", "swapping", "canceling", "reconciling", "succeeded", "failed"}
SwapStages == {"none", "downloading", "restartingServer", "healthChecking"}
SwapStageOrder(st) ==
    CASE st = "downloading"      -> 0
      [] st = "restartingServer" -> 1
      [] st = "healthChecking"   -> 2
      [] OTHER                   -> 0

SwapFailureReasons == {
    "none",
    "missingHFToken",
    "vramOverflow",
    "downloadFailed",
    "serverStartOrOOMFailed",
    "healthCheckTimeout",
    "sessionLost404",
    "canceledAfterOldStopped",
    "backendError"
}

SwapReasonImpliesOldStopped(r) ==
    r \in {"serverStartOrOOMFailed", "healthCheckTimeout", "sessionLost404", "canceledAfterOldStopped"}

(* Hard Invariant by construction: SwapEffects contains ZERO GPU stop / unassign / tunnel close effects *)
SwapEffects == {
    "none",
    "executeModelSwap",
    "cancelSwapTask",
    "reconcileRemoteWorkload",
    "commitRebindAndScheduleHitstop"
}

SwapIDs == {1, 2}
NextSwapID(id) == IF id = 1 THEN 2 ELSE 1
ColabPipelineRunning(s) == s \in {"ready", "recoveringTunnel", "channelUnavailable"}

VARIABLES
    swapState,
    swapRunID,
    swapID,
    swapNextID,
    swapStage,
    swapOldModelStillServing,
    swapRolledBack,
    swapPrevState,
    swapPrevSwapID,
    swapPrevOldModelStillServing,
    swapFailureReason,
    swapLastEffect,
    swapLastEvent

ModelSwapVars == <<
    swapState,
    swapRunID,
    swapID,
    swapNextID,
    swapStage,
    swapOldModelStillServing,
    swapRolledBack,
    swapPrevState,
    swapPrevSwapID,
    swapPrevOldModelStillServing,
    swapFailureReason,
    swapLastEffect,
    swapLastEvent
>>

CombinedModelSwapVars == <<CombinedColabVars, ModelSwapVars>>

ModelSwapInit ==
    /\ swapState = "idle"
    /\ swapRunID = 0
    /\ swapID = 0
    /\ swapNextID = 1
    /\ swapStage = "none"
    /\ swapOldModelStillServing = FALSE
    /\ swapRolledBack = FALSE
    /\ swapPrevState = "idle"
    /\ swapPrevSwapID = 0
    /\ swapPrevOldModelStillServing = FALSE
    /\ swapFailureReason = "none"
    /\ swapLastEffect = "none"
    /\ swapLastEvent = "init"

CombinedModelSwapInit ==
    /\ CombinedColabInit
    /\ ModelSwapInit

RecordSwapPrev ==
    /\ swapPrevState' = swapState
    /\ swapPrevSwapID' = swapID
    /\ swapPrevOldModelStillServing' = swapOldModelStillServing

SwapStart(rid) ==
    /\ ColabPipelineRunning(colabState)
    /\ rid = colabActiveRunID
    /\ rid \in ColabRunIDs
    /\ swapState \in {"idle", "succeeded", "failed"}
    /\ RecordSwapPrev
    /\ swapState' = "swapping"
    /\ swapRunID' = rid
    /\ swapID' = swapNextID
    /\ swapNextID' = NextSwapID(swapNextID)
    /\ swapStage' = "downloading"
    /\ swapOldModelStillServing' =
        IF swapState = "failed" /\ swapRunID = rid THEN swapOldModelStillServing ELSE TRUE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "none"
    /\ swapLastEffect' = "executeModelSwap"
    /\ swapLastEvent' = "startSwap"
    /\ UNCHANGED CombinedColabVars

SwapProgressUpdated(rid, sid, st, oldStopped) ==
    /\ st \in {"downloading", "restartingServer", "healthChecking"}
    /\ oldStopped \in BOOLEAN
    /\ swapState = "swapping"
    /\ rid = swapRunID
    /\ sid = swapID
    /\ LET nextStage == IF SwapStageOrder(st) >= SwapStageOrder(swapStage) THEN st ELSE swapStage
           nextStill == swapOldModelStillServing /\ ~oldStopped /\ (nextStage = "downloading")
       IN
        /\ RecordSwapPrev
        /\ swapState' = "swapping"
        /\ swapStage' = nextStage
        /\ swapOldModelStillServing' = nextStill
        /\ swapLastEffect' = "none"
        /\ swapLastEvent' = "progressUpdated"
        /\ UNCHANGED <<swapRunID, swapID, swapNextID, swapRolledBack, swapFailureReason, CombinedColabVars>>

SwapProgressUpdatedCanceling(rid, sid, st, oldStopped) ==
    /\ st \in {"downloading", "restartingServer", "healthChecking"}
    /\ oldStopped \in BOOLEAN
    /\ swapState = "canceling"
    /\ rid = swapRunID
    /\ sid = swapID
    /\ RecordSwapPrev
    /\ swapState' = "canceling"
    /\ swapOldModelStillServing' = (swapOldModelStillServing /\ ~oldStopped /\ (st = "downloading"))
    /\ swapLastEffect' = "none"
    /\ swapLastEvent' = "progressUpdatedCanceling"
    /\ UNCHANGED <<swapRunID, swapID, swapNextID, swapStage, swapRolledBack, swapFailureReason, CombinedColabVars>>

SwapSucceeded(rid, sid) ==
    /\ swapState \in {"swapping", "canceling"}
    /\ rid = swapRunID
    /\ sid = swapID
    /\ RecordSwapPrev
    /\ swapState' = "succeeded"
    /\ swapStage' = "none"
    /\ swapOldModelStillServing' = FALSE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "none"
    /\ swapLastEffect' = "commitRebindAndScheduleHitstop"
    /\ swapLastEvent' = "swapSucceeded"
    /\ UNCHANGED <<swapRunID, swapID, swapNextID, CombinedColabVars>>

SwapFailed(rid, sid, reason, oldStopped, rolledBack) ==
    /\ reason \in (SwapFailureReasons \ {"none"})
    /\ oldStopped \in BOOLEAN
    /\ rolledBack \in BOOLEAN
    /\ swapState = "swapping"
    /\ rid = swapRunID
    /\ sid = swapID
    /\ RecordSwapPrev
    /\ swapState' = "failed"
    /\ swapStage' = "none"
    /\ swapRolledBack' = IF reason = "sessionLost404" THEN FALSE ELSE rolledBack
    /\ swapOldModelStillServing' =
        IF reason = "sessionLost404" THEN FALSE
        ELSE IF rolledBack THEN TRUE
        ELSE (swapOldModelStillServing /\ ~oldStopped /\ ~SwapReasonImpliesOldStopped(reason))
    /\ swapFailureReason' = reason
    /\ swapLastEffect' = "none"
    /\ swapLastEvent' = "swapFailed"
    /\ UNCHANGED <<swapRunID, swapID, swapNextID, CombinedColabVars>>

(* Never swallow 404 sessionLost during canceling or reconciling *)
SwapCancelingOrReconcilingSessionLost404(rid) ==
    /\ swapState \in {"swapping", "canceling", "reconciling"}
    /\ rid = swapRunID
    /\ RecordSwapPrev
    /\ swapState' = "failed"
    /\ swapStage' = "none"
    /\ swapOldModelStillServing' = FALSE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "sessionLost404"
    /\ swapLastEffect' = "none"
    /\ swapLastEvent' = "sessionLost404"
    /\ UNCHANGED <<swapRunID, swapID, swapNextID, CombinedColabVars>>

SwapRequestCancel ==
    /\ swapState = "swapping"
    /\ RecordSwapPrev
    /\ swapState' = "canceling"
    /\ swapStage' = "none"
    /\ swapOldModelStillServing' = swapOldModelStillServing
    /\ swapLastEffect' = "cancelSwapTask"
    /\ swapLastEvent' = "requestCancel"
    /\ UNCHANGED <<swapRunID, swapID, swapNextID, swapRolledBack, swapFailureReason, CombinedColabVars>>

(* Phase 2: cancel completion, cancel timeout, or network drop MUST enter reconciling against remote workload.json *)
SwapEnterReconciling(rid, sid) ==
    /\ swapState \in {"swapping", "canceling"}
    /\ rid = swapRunID
    /\ sid = swapID
    /\ RecordSwapPrev
    /\ swapState' = "reconciling"
    /\ swapStage' = "none"
    /\ swapOldModelStillServing' = FALSE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "none"
    /\ swapLastEffect' = "reconcileRemoteWorkload"
    /\ swapLastEvent' = "enterReconciling"
    /\ UNCHANGED <<swapRunID, swapID, swapNextID, CombinedColabVars>>

SwapReconcileCompleted(rid, sid, outcome) ==
    /\ outcome \in {"targetLive", "prevLiveUntouched", "prevLiveRolledBack", "noServerRunning", "sessionLost404"}
    /\ swapState = "reconciling"
    /\ rid = swapRunID
    /\ sid = swapID
    /\ RecordSwapPrev
    /\ IF outcome = "targetLive" THEN
           /\ swapState' = "succeeded"
           /\ swapRunID' = swapRunID
           /\ swapID' = swapID
           /\ swapStage' = "none"
           /\ swapOldModelStillServing' = FALSE
           /\ swapRolledBack' = FALSE
           /\ swapFailureReason' = "none"
           /\ swapLastEffect' = "commitRebindAndScheduleHitstop"
       ELSE IF outcome = "prevLiveUntouched" THEN
           /\ swapState' = "idle"
           /\ swapRunID' = 0
           /\ swapID' = 0
           /\ swapStage' = "none"
           /\ swapOldModelStillServing' = FALSE
           /\ swapRolledBack' = FALSE
           /\ swapFailureReason' = "none"
           /\ swapLastEffect' = "none"
       ELSE IF outcome = "prevLiveRolledBack" THEN
           /\ swapState' = "failed"
           /\ swapRunID' = swapRunID
           /\ swapID' = swapID
           /\ swapStage' = "none"
           /\ swapOldModelStillServing' = TRUE
           /\ swapRolledBack' = TRUE
           /\ swapFailureReason' = "serverStartOrOOMFailed"
           /\ swapLastEffect' = "none"
       ELSE IF outcome = "sessionLost404" THEN
           /\ swapState' = "failed"
           /\ swapRunID' = swapRunID
           /\ swapID' = swapID
           /\ swapStage' = "none"
           /\ swapOldModelStillServing' = FALSE
           /\ swapRolledBack' = FALSE
           /\ swapFailureReason' = "sessionLost404"
           /\ swapLastEffect' = "none"
       ELSE
           /\ swapState' = "failed"
           /\ swapRunID' = swapRunID
           /\ swapID' = swapID
           /\ swapStage' = "none"
           /\ swapOldModelStillServing' = FALSE
           /\ swapRolledBack' = FALSE
           /\ swapFailureReason' = "canceledAfterOldStopped"
           /\ swapLastEffect' = "none"
    /\ swapLastEvent' = "reconcileCompleted"
    /\ UNCHANGED <<swapNextID, CombinedColabVars>>

SwapRestorePreviousModel(rid) ==
    /\ ColabPipelineRunning(colabState)
    /\ swapState = "failed"
    /\ ~swapOldModelStillServing
    /\ swapFailureReason /= "sessionLost404"
    /\ rid = swapRunID
    /\ rid = colabActiveRunID
    /\ rid \in ColabRunIDs
    /\ RecordSwapPrev
    /\ swapState' = "swapping"
    /\ swapRunID' = rid
    /\ swapID' = swapNextID
    /\ swapNextID' = NextSwapID(swapNextID)
    /\ swapStage' = "downloading"
    /\ swapOldModelStillServing' = FALSE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "none"
    /\ swapLastEffect' = "executeModelSwap"
    /\ swapLastEvent' = "restorePreviousModel"
    /\ UNCHANGED CombinedColabVars

SwapSuccessHitstopElapsed(rid, sid) ==
    /\ swapState = "succeeded"
    /\ rid = swapRunID
    /\ sid = swapID
    /\ RecordSwapPrev
    /\ swapState' = "idle"
    /\ swapRunID' = 0
    /\ swapID' = 0
    /\ swapStage' = "none"
    /\ swapOldModelStillServing' = FALSE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "none"
    /\ swapLastEffect' = "none"
    /\ swapLastEvent' = "successHitstopElapsed"
    /\ UNCHANGED <<swapNextID, CombinedColabVars>>

SwapDismissFailure ==
    /\ swapState = "failed"
    /\ RecordSwapPrev
    /\ swapState' = "idle"
    /\ swapRunID' = 0
    /\ swapID' = 0
    /\ swapStage' = "none"
    /\ swapOldModelStillServing' = FALSE
    /\ swapRolledBack' = FALSE
    /\ swapFailureReason' = "none"
    /\ swapLastEffect' = "none"
    /\ swapLastEvent' = "dismissFailure"
    /\ UNCHANGED <<swapNextID, CombinedColabVars>>

SwapPipelineStep ==
    /\ CombinedColabNext
    /\ IF ~ColabPipelineRunning(colabState') /\ swapState /= "idle" THEN
           /\ RecordSwapPrev
           /\ swapState' = "idle"
           /\ swapRunID' = 0
           /\ swapID' = 0
           /\ swapStage' = "none"
           /\ swapOldModelStillServing' = FALSE
           /\ swapRolledBack' = FALSE
           /\ swapFailureReason' = "none"
           /\ swapLastEffect' = IF swapState \in {"swapping", "canceling"} THEN "cancelSwapTask" ELSE "none"
           /\ swapLastEvent' = "abortForPipelineExit"
           /\ UNCHANGED swapNextID
       ELSE
           UNCHANGED ModelSwapVars

ModelSwapNext ==
    \/ SwapPipelineStep
    \/ \E rid \in ColabRunIDs : SwapStart(rid)
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs, st \in {"downloading", "restartingServer", "healthChecking"}, stopped \in BOOLEAN :
           SwapProgressUpdated(rid, sid, st, stopped)
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs, st \in {"downloading", "restartingServer", "healthChecking"}, stopped \in BOOLEAN :
           SwapProgressUpdatedCanceling(rid, sid, st, stopped)
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs : SwapSucceeded(rid, sid)
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs, r \in (SwapFailureReasons \ {"none"}), stopped \in BOOLEAN, rb \in BOOLEAN :
           SwapFailed(rid, sid, r, stopped, rb)
    \/ \E rid \in ColabRunIDs : SwapCancelingOrReconcilingSessionLost404(rid)
    \/ SwapRequestCancel
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs : SwapEnterReconciling(rid, sid)
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs, oc \in {"targetLive", "prevLiveUntouched", "prevLiveRolledBack", "noServerRunning", "sessionLost404"} :
           SwapReconcileCompleted(rid, sid, oc)
    \/ \E rid \in ColabRunIDs : SwapRestorePreviousModel(rid)
    \/ \E rid \in ColabRunIDs, sid \in SwapIDs : SwapSuccessHitstopElapsed(rid, sid)
    \/ SwapDismissFailure

ModelSwapSpec ==
    CombinedModelSwapInit /\ [][ModelSwapNext]_CombinedModelSwapVars

(* 1. Preserve-GPU-First: Model swap transitions NEVER release GPU or close tunnels *)
SwapNeverStopsGPU ==
    /\ swapLastEffect \in SwapEffects
    /\ (swapLastEvent \in {"startSwap", "progressUpdated", "progressUpdatedCanceling", "swapSucceeded", "swapFailed", "sessionLost404", "requestCancel", "enterReconciling", "reconcileCompleted", "restorePreviousModel", "successHitstopElapsed", "dismissFailure"}
        => swapLastEffect \in SwapEffects)

(* 2. Monotonicity: once old model stops within a swap, oldModelStillServing NEVER flips back to TRUE unless remote rollback succeeded *)
OldModelServingMonotonic ==
    /\ ((swapID /= 0 /\ swapID = swapPrevSwapID
         /\ swapState \in {"swapping", "canceling", "failed"}
         /\ swapPrevState \in {"swapping", "canceling", "failed"}
         /\ ~swapPrevOldModelStillServing
         /\ ~swapRolledBack)
        => ~swapOldModelStillServing)
    /\ (swapStage \in {"restartingServer", "healthChecking"} => ~swapOldModelStillServing)
    /\ (swapRolledBack => (swapState = "failed" /\ swapOldModelStillServing /\ swapFailureReason /= "sessionLost404"))

(* 3. Orthogonality: active swaps & reconciliation exist ONLY while ColabPipelineMachine is in a running state *)
SwapOnlyWhenPipelineRunning ==
    /\ (swapState \in {"swapping", "canceling", "reconciling"} => (ColabPipelineRunning(colabState) /\ swapRunID = colabActiveRunID))
    /\ (swapLastEvent \in {"startSwap", "restorePreviousModel"} => ColabPipelineRunning(colabState))

(* 4. Bounded liveness: canceling and reconciling ALWAYS have an escape path to idle, succeeded, or failed *)
NoStuckCanceling ==
    (swapState \in {"canceling", "reconciling"}) ~> (swapState \in {"idle", "succeeded", "failed"})

ModelSwapSafetyInvariant ==
    /\ swapState \in SwapStates
    /\ swapStage \in SwapStages
    /\ swapFailureReason \in SwapFailureReasons
    /\ swapOldModelStillServing \in BOOLEAN
    /\ swapRolledBack \in BOOLEAN
    /\ ((swapState = "swapping") <=> (swapStage \in {"downloading", "restartingServer", "healthChecking"}))
    /\ ((swapState = "failed") <=> (swapFailureReason \in (SwapFailureReasons \ {"none"})))
    /\ ((swapState \in {"canceling", "reconciling"}) => (swapRunID \in ColabRunIDs /\ swapID \in SwapIDs))
    /\ SwapNeverStopsGPU
    /\ OldModelServingMonotonic
    /\ SwapOnlyWhenPipelineRunning

(***************************************************************************)
(* 11. ComputePreflightCheckMachine (Parallel Fan-Out & Anti-Vacuous Gate) *)
(***************************************************************************)
PreflightItems == {"account", "hfToken", "sshKey", "proxy", "cliToolchain", "keyring"}
PreflightStatuses == {"unchecked", "checking", "passed", "failed"}
PreflightEffects == {"none", "runCheckAll", "cancelAllCheckTasks"}

VARIABLES
    preflightStatuses,
    preflightGen,
    preflightInFlight,
    preflightLastEffect

PreflightVars == <<preflightStatuses, preflightGen, preflightInFlight, preflightLastEffect>>

PreflightInit ==
    /\ preflightStatuses = [i \in PreflightItems |-> "unchecked"]
    /\ preflightGen = 0
    /\ preflightInFlight = {}
    /\ preflightLastEffect = "none"

PreflightIsAllReady ==
    /\ preflightInFlight = {}
    /\ \A i \in PreflightItems : preflightStatuses[i] = "passed"

PreflightStartCheckAll ==
    /\ preflightInFlight = {}
    /\ preflightGen' = IF preflightGen = 2 THEN 1 ELSE preflightGen + 1
    /\ preflightInFlight' = PreflightItems
    /\ preflightStatuses' = [i \in PreflightItems |-> "checking"]
    /\ preflightLastEffect' = "runCheckAll"

PreflightItemCompleted(gen, item, result) ==
    /\ gen = preflightGen
    /\ item \in preflightInFlight
    /\ result \in {"passed", "failed"}
    /\ preflightStatuses' = [preflightStatuses EXCEPT ![item] = result]
    /\ preflightInFlight' = preflightInFlight \ {item}
    /\ preflightLastEffect' = "none"
    /\ UNCHANGED preflightGen

PreflightItemTimedOut(gen, item) ==
    /\ gen = preflightGen
    /\ item \in preflightInFlight
    /\ preflightStatuses' = [preflightStatuses EXCEPT ![item] = "failed"]
    /\ preflightInFlight' = preflightInFlight \ {item}
    /\ preflightLastEffect' = "none"
    /\ UNCHANGED preflightGen

PreflightInvalidate(item) ==
    /\ item \in PreflightItems
    /\ preflightStatuses' = [preflightStatuses EXCEPT ![item] = "unchecked"]
    /\ preflightInFlight' = preflightInFlight \ {item}
    /\ IF item \in preflightInFlight /\ (preflightInFlight \ {item}) = {}
       THEN /\ preflightGen' = IF preflightGen = 2 THEN 1 ELSE preflightGen + 1
            /\ preflightLastEffect' = "cancelAllCheckTasks"
       ELSE /\ UNCHANGED preflightGen
            /\ preflightLastEffect' = "none"

PreflightCancelCheckAll ==
    /\ preflightInFlight /= {}
    /\ preflightGen' = IF preflightGen = 2 THEN 1 ELSE preflightGen + 1
    /\ preflightStatuses' = [i \in PreflightItems |-> IF i \in preflightInFlight /\ preflightStatuses[i] = "checking" THEN "unchecked" ELSE preflightStatuses[i]]
    /\ preflightInFlight' = {}
    /\ preflightLastEffect' = "cancelAllCheckTasks"

PreflightReset ==
    /\ preflightGen' = IF preflightGen = 2 THEN 1 ELSE preflightGen + 1
    /\ preflightStatuses' = [i \in PreflightItems |-> "unchecked"]
    /\ preflightInFlight' = {}
    /\ preflightLastEffect' = IF preflightInFlight /= {} THEN "cancelAllCheckTasks" ELSE "none"

PreflightNext ==
    \/ PreflightStartCheckAll
    \/ \E g \in {1, 2}, i \in PreflightItems, r \in {"passed", "failed"} : PreflightItemCompleted(g, i, r)
    \/ \E g \in {1, 2}, i \in PreflightItems : PreflightItemTimedOut(g, i)
    \/ \E i \in PreflightItems : PreflightInvalidate(i)
    \/ PreflightCancelCheckAll
    \/ PreflightReset

PreflightSpec == PreflightInit /\ [][PreflightNext]_PreflightVars

PreflightSafetyInvariant ==
    /\ \A i \in PreflightItems : preflightStatuses[i] \in PreflightStatuses
    /\ preflightInFlight \subseteq PreflightItems
    /\ \A i \in preflightInFlight : preflightStatuses[i] = "checking"
    /\ (PreflightIsAllReady => (\A i \in PreflightItems : preflightStatuses[i] = "passed"))

PreflightLiveness ==
    (preflightInFlight /= {}) ~> (preflightInFlight = {})

(***************************************************************************)
(* 12. DualNodeShuttleSpec (Node A x Node B x Remote VM Epoch Fencing)     *)
(***************************************************************************)
ShuttleNodes == {"A", "B"}
ShuttleOther(n) == IF n = "A" THEN "B" ELSE "A"
ShuttleNodeStates == {"idle", "reattaching", "ready", "recoveringTunnel", "channelUnavailable", "parkedKeepalive", "parkedOffline", "handedOff"}
ShuttleOwnerLeaseStates == {"active", "parked_keepalive", "detached_offline"}
ShuttleWatchdogPhases == {"healthy", "handoffGrace", "staleLocalExpired"}
ShuttleEpochs == 0..3

VARIABLES
    shuttleState,
    shuttleEpoch,
    shuttleOnline,
    shuttleSshActive,
    remoteOwner,
    remoteOwnerState,
    remoteOwnerEpoch,
    remoteSshHolder,
    remoteVmAlive,
    remoteWatchdogPhase,
    remoteRateLimited429

DualNodeShuttleVars == <<
    shuttleState,
    shuttleEpoch,
    shuttleOnline,
    shuttleSshActive,
    remoteOwner,
    remoteOwnerState,
    remoteOwnerEpoch,
    remoteSshHolder,
    remoteVmAlive,
    remoteWatchdogPhase,
    remoteRateLimited429
>>

ShuttleCompressEpoch(e, eA, eB, eR) ==
    IF e = 0 THEN 0
    ELSE 1 + Cardinality({x \in {eA, eB, eR} : x > 0 /\ x < e})

DualNodeShuttleInit ==
    /\ shuttleState = [n \in ShuttleNodes |-> IF n = "A" THEN "ready" ELSE "idle"]
    /\ shuttleEpoch = [n \in ShuttleNodes |-> IF n = "A" THEN 1 ELSE 0]
    /\ shuttleOnline = [n \in ShuttleNodes |-> TRUE]
    /\ shuttleSshActive = [n \in ShuttleNodes |-> (n = "A")]
    /\ remoteOwner = "A"
    /\ remoteOwnerState = "active"
    /\ remoteOwnerEpoch = 1
    /\ remoteSshHolder = "A"
    /\ remoteVmAlive = TRUE
    /\ remoteWatchdogPhase = "healthy"
    /\ remoteRateLimited429 = FALSE

ShuttleParkKeepalive(n) ==
    /\ shuttleOnline[n]
    /\ shuttleState[n] \in {"ready", "channelUnavailable", "recoveringTunnel"}
    /\ remoteOwner = n
    /\ shuttleEpoch[n] = remoteOwnerEpoch
    /\ shuttleState' = [shuttleState EXCEPT ![n] = "parkedKeepalive"]
    /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
    /\ remoteOwnerState' = "parked_keepalive"
    /\ remoteSshHolder' = IF remoteSshHolder = n THEN "none" ELSE remoteSshHolder
    /\ UNCHANGED <<shuttleEpoch, shuttleOnline, remoteOwner, remoteOwnerEpoch, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

ShuttleParkOffline(n) ==
    /\ shuttleOnline[n]
    /\ shuttleState[n] \in {"ready", "channelUnavailable", "recoveringTunnel", "parkedKeepalive"}
    /\ remoteOwner = n
    /\ shuttleEpoch[n] = remoteOwnerEpoch
    /\ shuttleState' = [shuttleState EXCEPT ![n] = "parkedOffline"]
    /\ shuttleOnline' = [shuttleOnline EXCEPT ![n] = FALSE]
    /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
    /\ remoteOwnerState' = "detached_offline"
    /\ remoteSshHolder' = IF remoteSshHolder = n THEN "none" ELSE remoteSshHolder
    /\ remoteWatchdogPhase' = "handoffGrace"
    /\ UNCHANGED <<shuttleEpoch, remoteOwner, remoteOwnerEpoch, remoteVmAlive, remoteRateLimited429>>

ShuttleStartReattach(n) ==
    /\ shuttleOnline[n]
    /\ shuttleState[n] \in {"idle", "parkedKeepalive", "parkedOffline", "handedOff"}
    /\ shuttleState' = [shuttleState EXCEPT ![n] = "reattaching"]
    /\ UNCHANGED <<shuttleEpoch, shuttleOnline, shuttleSshActive, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

(* Passive cold-start recovery (.reattaching) observing own remote parked lease restores parked state without claimActive or SSH *)
ShuttlePassiveReattachRestoreParked(n) ==
    /\ shuttleOnline[n]
    /\ shuttleState[n] = "reattaching"
    /\ remoteOwner = n
    /\ remoteOwnerState \in {"parked_keepalive", "detached_offline"}
    /\ shuttleState' = [shuttleState EXCEPT ![n] = IF remoteOwnerState = "parked_keepalive" THEN "parkedKeepalive" ELSE "parkedOffline"]
    /\ shuttleEpoch' = [shuttleEpoch EXCEPT ![n] = remoteOwnerEpoch]
    /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
    /\ UNCHANGED <<shuttleOnline, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

ShuttleCompleteClaimAndAttach(n) ==
    /\ shuttleOnline[n]
    /\ shuttleState[n] = "reattaching"
    /\ LET other == ShuttleOther(n)
           rawNewEpoch == remoteOwnerEpoch + 1
           rawEA == IF n = "A" THEN rawNewEpoch ELSE shuttleEpoch["A"]
           rawEB == IF n = "B" THEN rawNewEpoch ELSE shuttleEpoch["B"]
           newEpoch == ShuttleCompressEpoch(rawNewEpoch, rawEA, rawEB, rawNewEpoch)
           newEA == ShuttleCompressEpoch(rawEA, rawEA, rawEB, rawNewEpoch)
           newEB == ShuttleCompressEpoch(rawEB, rawEA, rawEB, rawNewEpoch)
       IN
        IF remoteRateLimited429 THEN
            /\ shuttleState' = [shuttleState EXCEPT ![n] = "channelUnavailable"]
            /\ UNCHANGED <<shuttleEpoch, shuttleOnline, shuttleSshActive, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>
        ELSE
            /\ shuttleState' = [shuttleState EXCEPT ![n] = "ready"]
            /\ shuttleEpoch' = [x \in ShuttleNodes |-> IF x = "A" THEN newEA ELSE newEB]
            /\ shuttleSshActive' = [x \in ShuttleNodes |-> (x = n)]
            /\ remoteOwner' = n
            /\ remoteOwnerState' = "active"
            /\ remoteOwnerEpoch' = newEpoch
            /\ remoteSshHolder' = n
            /\ remoteWatchdogPhase' = "healthy"
            /\ UNCHANGED <<shuttleOnline, remoteVmAlive, remoteRateLimited429>>

ShuttleHeartbeatYield(n) ==
    /\ shuttleOnline[n]
    /\ remoteOwner /= n
    /\ shuttleState[n] \in {"ready", "reattaching", "channelUnavailable", "recoveringTunnel", "parkedKeepalive", "parkedOffline"}
    /\ shuttleState' = [shuttleState EXCEPT ![n] = "handedOff"]
    /\ shuttleEpoch' = [shuttleEpoch EXCEPT ![n] = remoteOwnerEpoch]
    /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
    /\ UNCHANGED <<shuttleOnline, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

ShuttleNetworkDrop(n) ==
    /\ shuttleOnline[n]
    /\ shuttleOnline' = [shuttleOnline EXCEPT ![n] = FALSE]
    /\ IF shuttleState[n] = "ready" THEN
        /\ shuttleState' = [shuttleState EXCEPT ![n] = "recoveringTunnel"]
        /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
        /\ remoteSshHolder' = IF remoteSshHolder = n THEN "none" ELSE remoteSshHolder
       ELSE
        /\ UNCHANGED <<shuttleState, shuttleSshActive, remoteSshHolder>>
    /\ UNCHANGED <<shuttleEpoch, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

(* DarkWake / network recovery: parked or handedOff nodes NEVER spawn SSH; fenced non-owners yield to handedOff *)
ShuttleDarkWakeOrNetworkRecover(n) ==
    /\ ~shuttleOnline[n]
    /\ shuttleOnline' = [shuttleOnline EXCEPT ![n] = TRUE]
    /\ IF shuttleState[n] \in {"parkedKeepalive", "parkedOffline", "handedOff", "idle"} THEN
        /\ UNCHANGED <<shuttleState, shuttleEpoch, shuttleSshActive, remoteSshHolder>>
       ELSE IF remoteOwner /= n THEN
        /\ shuttleState' = [shuttleState EXCEPT ![n] = "handedOff"]
        /\ shuttleEpoch' = [shuttleEpoch EXCEPT ![n] = remoteOwnerEpoch]
        /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
        /\ UNCHANGED remoteSshHolder
       ELSE IF ~remoteRateLimited429 THEN
        /\ shuttleState' = [shuttleState EXCEPT ![n] = "ready"]
        /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = TRUE]
        /\ remoteSshHolder' = n
        /\ UNCHANGED shuttleEpoch
       ELSE
        /\ shuttleState' = [shuttleState EXCEPT ![n] = "channelUnavailable"]
        /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
        /\ UNCHANGED <<shuttleEpoch, remoteSshHolder>>
    /\ UNCHANGED <<remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

(* 1Hz stale local deadline guard tick: strictly rejected for parked/handedOff/reattaching/non-owner, NEVER destroys VM *)
ShuttleStale1HzGuardTick(n) ==
    /\ IF shuttleState[n] \in {"parkedKeepalive", "parkedOffline", "handedOff", "reattaching", "idle"} THEN
        /\ UNCHANGED <<shuttleState, shuttleEpoch, shuttleSshActive, remoteVmAlive>>
       ELSE IF remoteOwner /= n THEN
        /\ shuttleState' = [shuttleState EXCEPT ![n] = "handedOff"]
        /\ shuttleEpoch' = [shuttleEpoch EXCEPT ![n] = remoteOwnerEpoch]
        /\ shuttleSshActive' = [shuttleSshActive EXCEPT ![n] = FALSE]
        /\ remoteVmAlive' = TRUE
       ELSE
        /\ UNCHANGED <<shuttleState, shuttleEpoch, shuttleSshActive, remoteVmAlive>>
    /\ UNCHANGED <<shuttleOnline, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteWatchdogPhase, remoteRateLimited429>>

ShuttleDismissHandedOff(n) ==
    /\ shuttleState[n] = "handedOff"
    /\ shuttleState' = [shuttleState EXCEPT ![n] = "idle"]
    /\ shuttleEpoch' = [shuttleEpoch EXCEPT ![n] = 0]
    /\ UNCHANGED <<shuttleOnline, shuttleSshActive, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteWatchdogPhase, remoteRateLimited429>>

ShuttleToggle429 ==
    /\ remoteRateLimited429' = ~remoteRateLimited429
    /\ UNCHANGED <<shuttleState, shuttleEpoch, shuttleOnline, shuttleSshActive, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteWatchdogPhase>>

ShuttleMarkStaleDeadline ==
    /\ remoteWatchdogPhase /= "staleLocalExpired"
    /\ remoteWatchdogPhase' = "staleLocalExpired"
    /\ UNCHANGED <<shuttleState, shuttleEpoch, shuttleOnline, shuttleSshActive, remoteOwner, remoteOwnerState, remoteOwnerEpoch, remoteSshHolder, remoteVmAlive, remoteRateLimited429>>

DualNodeShuttleNext ==
    \/ \E n \in ShuttleNodes : ShuttleParkKeepalive(n)
    \/ \E n \in ShuttleNodes : ShuttleParkOffline(n)
    \/ \E n \in ShuttleNodes : ShuttleStartReattach(n)
    \/ \E n \in ShuttleNodes : ShuttlePassiveReattachRestoreParked(n)
    \/ \E n \in ShuttleNodes : ShuttleCompleteClaimAndAttach(n)
    \/ \E n \in ShuttleNodes : ShuttleHeartbeatYield(n)
    \/ \E n \in ShuttleNodes : ShuttleNetworkDrop(n)
    \/ \E n \in ShuttleNodes : ShuttleDarkWakeOrNetworkRecover(n)
    \/ \E n \in ShuttleNodes : ShuttleStale1HzGuardTick(n)
    \/ \E n \in ShuttleNodes : ShuttleDismissHandedOff(n)
    \/ ShuttleToggle429
    \/ ShuttleMarkStaleDeadline

DualNodeShuttleSpec == DualNodeShuttleInit /\ [][DualNodeShuttleNext]_DualNodeShuttleVars

DualNodeShuttleSafetyInvariant ==
    /\ \A n \in ShuttleNodes : shuttleState[n] \in ShuttleNodeStates
    /\ \A n \in ShuttleNodes : shuttleEpoch[n] \in ShuttleEpochs
    /\ \A n \in ShuttleNodes : shuttleOnline[n] \in BOOLEAN
    /\ \A n \in ShuttleNodes : shuttleSshActive[n] \in BOOLEAN
    /\ remoteOwner \in ShuttleNodes
    /\ remoteOwnerState \in ShuttleOwnerLeaseStates
    /\ remoteOwnerEpoch \in 1..3
    /\ remoteSshHolder \in (ShuttleNodes \cup {"none"})
    /\ remoteWatchdogPhase \in ShuttleWatchdogPhases
    /\ remoteRateLimited429 \in BOOLEAN
    (* Iron Rule 1: Zero accidental VM release across all shuttle/guard/DarkWake/429 paths *)
    /\ remoteVmAlive = TRUE
    (* Iron Rule 2: Parked, handedOff, idle, and reattaching nodes NEVER hold active SSH *)
    /\ \A n \in ShuttleNodes : (shuttleState[n] \in {"idle", "reattaching", "parkedKeepalive", "parkedOffline", "handedOff"} => ~shuttleSshActive[n])
    (* Iron Rule 3: Single SSH holder exclusivity — at most one node ever holds SSH *)
    /\ ~(shuttleSshActive["A"] /\ shuttleSshActive["B"])
    /\ (remoteSshHolder \in ShuttleNodes => shuttleSshActive[remoteSshHolder])
    /\ (\A n \in ShuttleNodes : shuttleSshActive[n] => (remoteOwner = n /\ remoteSshHolder = n))

(***************************************************************************)
(* 13. MultiSlotCoordinatorSpec (ComputeMultiSlotCoordinator)              *)
(***************************************************************************)
MultiSlotIDs == {"s1", "s2", "s3"}
MultiSlotRecipe(s) == IF s = "s3" THEN "notebook" ELSE "llm"
MultiSlotAccount(s) == IF s = "s3" THEN "acct-b" ELSE "acct-a"
MultiSlotAccounts == {"acct-a", "acct-b"}
MultiSlotPhases == {"closed", "idle", "sniperActive", "starting", "running", "parkedForShuttle", "stopping"}
MultiSlotEndpoints == {"ep1", "ep2"}
MultiSlotPendingSessions == {"alloc1", "alloc2"}
MultiSlotRecoverSessions == {"alloc1", "alloc2", "other", "none"}
MultiSlotReservedPort == 8080
MultiSlotCandidatePorts == {8079, 8080, 8081, 8082}
MultiSlotValidPorts == {8079, 8081, 8082}
MultiSlotActions == {
    "init",
    "createSlot",
    "updateIdlePort",
    "armSniper",
    "beginStarting",
    "reservePendingAllocation",
    "clearPendingAllocation",
    "autoRecoverBlockedByPendingAllocation",
    "autoRecoverSession",
    "attachEndpoint",
    "parkForShuttle",
    "detachEndpoint",
    "claimCodingAgent",
    "releaseCodingAgent",
    "beginStop",
    "completeStop",
    "closeIdleSlot"
}

VARIABLES
    msPhase,
    msEndpoint,
    msPort,
    msCodingAgentOwner,
    msPendingSession,
    msPendingAccount,
    msLastAction,
    msLastTargetSlot,
    msLastClearGlobalCodingAgent,
    msPrevPhase,
    msPrevEndpoint,
    msPrevPort,
    msPrevCodingAgentOwner,
    msPrevPendingSession,
    msPrevPendingAccount

MultiSlotVars == <<
    msPhase,
    msEndpoint,
    msPort,
    msCodingAgentOwner,
    msPendingSession,
    msPendingAccount,
    msLastAction,
    msLastTargetSlot,
    msLastClearGlobalCodingAgent,
    msPrevPhase,
    msPrevEndpoint,
    msPrevPort,
    msPrevCodingAgentOwner,
    msPrevPendingSession,
    msPrevPendingAccount
>>

MultiSlotUsedPorts == {msPort[s] : s \in {x \in MultiSlotIDs : msPhase[x] /= "closed"}}
MultiSlotFreeValidPorts == MultiSlotValidPorts \ MultiSlotUsedPorts

MultiSlotNextFreePort(pref) ==
    LET up == {p \in MultiSlotFreeValidPorts : p >= pref}
    IN IF up /= {}
       THEN CHOOSE p \in up : \A q \in up : p <= q
       ELSE CHOOSE p \in MultiSlotFreeValidPorts : \A q \in MultiSlotFreeValidPorts : p <= q

CanAutoRecoverSession(sess, ep, acct) ==
    /\ ep \in MultiSlotEndpoints
    /\ acct \in MultiSlotAccounts
    /\ \A x \in MultiSlotIDs : msEndpoint[x] /= ep
    /\ (sess = "none" \/ \A x \in MultiSlotIDs : msPendingSession[x] /= sess)
    /\ \A x \in MultiSlotIDs : msPendingAccount[x] /= acct

RecordMultiSlotPrev ==
    /\ msPrevPhase' = msPhase
    /\ msPrevEndpoint' = msEndpoint
    /\ msPrevPort' = msPort
    /\ msPrevCodingAgentOwner' = msCodingAgentOwner
    /\ msPrevPendingSession' = msPendingSession
    /\ msPrevPendingAccount' = msPendingAccount

MultiSlotCoordinatorInit ==
    /\ msPhase = [s \in MultiSlotIDs |-> "closed"]
    /\ msEndpoint = [s \in MultiSlotIDs |-> "none"]
    /\ msPort = [s \in MultiSlotIDs |-> 0]
    /\ msCodingAgentOwner = "none"
    /\ msPendingSession = [s \in MultiSlotIDs |-> "none"]
    /\ msPendingAccount = [s \in MultiSlotIDs |-> "none"]
    /\ msLastAction = "init"
    /\ msLastTargetSlot = "none"
    /\ msLastClearGlobalCodingAgent = FALSE
    /\ msPrevPhase = [s \in MultiSlotIDs |-> "closed"]
    /\ msPrevEndpoint = [s \in MultiSlotIDs |-> "none"]
    /\ msPrevPort = [s \in MultiSlotIDs |-> 0]
    /\ msPrevCodingAgentOwner = "none"
    /\ msPrevPendingSession = [s \in MultiSlotIDs |-> "none"]
    /\ msPrevPendingAccount = [s \in MultiSlotIDs |-> "none"]

MultiSlotCreateSlot(s, prefPort) ==
    /\ s \in MultiSlotIDs
    /\ prefPort \in MultiSlotCandidatePorts
    /\ msPhase[s] = "closed"
    /\ MultiSlotFreeValidPorts /= {}
    /\ LET allocPort == MultiSlotNextFreePort(prefPort)
       IN /\ RecordMultiSlotPrev
          /\ msPhase' = [msPhase EXCEPT ![s] = "idle"]
          /\ msEndpoint' = [msEndpoint EXCEPT ![s] = "none"]
          /\ msPort' = [msPort EXCEPT ![s] = allocPort]
          /\ UNCHANGED <<msCodingAgentOwner, msPendingSession, msPendingAccount>>
          /\ msLastAction' = "createSlot"
          /\ msLastTargetSlot' = s
          /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotUpdateIdlePort(s, targetPort) ==
    /\ s \in MultiSlotIDs
    /\ targetPort \in MultiSlotValidPorts
    /\ targetPort /= MultiSlotReservedPort
    /\ msPhase[s] = "idle"
    /\ \A other \in MultiSlotIDs : (other /= s /\ msPhase[other] /= "closed") => msPort[other] /= targetPort
    /\ RecordMultiSlotPrev
    /\ msPort' = [msPort EXCEPT ![s] = targetPort]
    /\ UNCHANGED <<msPhase, msEndpoint, msCodingAgentOwner, msPendingSession, msPendingAccount>>
    /\ msLastAction' = "updateIdlePort"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotArmSniper(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] = "idle"
    /\ msEndpoint[s] = "none"
    /\ RecordMultiSlotPrev
    /\ msPhase' = [msPhase EXCEPT ![s] = "sniperActive"]
    /\ UNCHANGED <<msEndpoint, msPort, msCodingAgentOwner, msPendingSession, msPendingAccount>>
    /\ msLastAction' = "armSniper"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotBeginStarting(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] \in {"idle", "sniperActive"}
    /\ RecordMultiSlotPrev
    /\ msPhase' = [msPhase EXCEPT ![s] = "starting"]
    /\ UNCHANGED <<msEndpoint, msPort, msCodingAgentOwner, msPendingSession, msPendingAccount>>
    /\ msLastAction' = "beginStarting"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

ReservePendingAllocation(s, sess) ==
    /\ s \in MultiSlotIDs
    /\ sess \in MultiSlotPendingSessions
    /\ msPhase[s] = "starting"
    /\ msEndpoint[s] = "none"
    /\ \A other \in MultiSlotIDs : other /= s => msPendingSession[other] /= sess
    /\ RecordMultiSlotPrev
    /\ UNCHANGED <<msPhase, msEndpoint, msPort, msCodingAgentOwner>>
    /\ msPendingSession' = [msPendingSession EXCEPT ![s] = sess]
    /\ msPendingAccount' = [msPendingAccount EXCEPT ![s] = MultiSlotAccount(s)]
    /\ msLastAction' = "reservePendingAllocation"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

ClearPendingAllocation(s) ==
    /\ s \in MultiSlotIDs
    /\ msPendingSession[s] /= "none"
    /\ RecordMultiSlotPrev
    /\ UNCHANGED <<msPhase, msEndpoint, msPort, msCodingAgentOwner>>
    /\ msPendingSession' = [msPendingSession EXCEPT ![s] = "none"]
    /\ msPendingAccount' = [msPendingAccount EXCEPT ![s] = "none"]
    /\ msLastAction' = "clearPendingAllocation"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

AutoRecoverBlockedByPendingAllocation(s, ep, sess) ==
    /\ s \in MultiSlotIDs
    /\ ep \in MultiSlotEndpoints
    /\ sess \in MultiSlotRecoverSessions
    /\ msPhase[s] = "idle"
    /\ msEndpoint[s] = "none"
    /\ ~CanAutoRecoverSession(sess, ep, MultiSlotAccount(s))
    /\ RecordMultiSlotPrev
    /\ UNCHANGED <<msPhase, msEndpoint, msPort, msCodingAgentOwner, msPendingSession, msPendingAccount>>
    /\ msLastAction' = "autoRecoverBlockedByPendingAllocation"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotAutoRecoverSession(s, ep, sess) ==
    /\ s \in MultiSlotIDs
    /\ ep \in MultiSlotEndpoints
    /\ sess \in MultiSlotRecoverSessions
    /\ msPhase[s] = "idle"
    /\ msEndpoint[s] = "none"
    /\ CanAutoRecoverSession(sess, ep, MultiSlotAccount(s))
    /\ RecordMultiSlotPrev
    /\ msPhase' = [msPhase EXCEPT ![s] = "starting"]
    /\ msEndpoint' = [msEndpoint EXCEPT ![s] = ep]
    /\ msPort' = msPort
    /\ msCodingAgentOwner' = msCodingAgentOwner
    /\ msPendingSession' = [msPendingSession EXCEPT ![s] = "none"]
    /\ msPendingAccount' = [msPendingAccount EXCEPT ![s] = "none"]
    /\ msLastAction' = "autoRecoverSession"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotAttachEndpoint(s, ep, targetPhase) ==
    /\ s \in MultiSlotIDs
    /\ ep \in MultiSlotEndpoints
    /\ targetPhase \in {"starting", "running", "parkedForShuttle"}
    /\ msPhase[s] \notin {"closed", "stopping"}
    /\ (msEndpoint[s] = "none" \/ msEndpoint[s] = ep)
    /\ \A other \in MultiSlotIDs : other /= s => msEndpoint[other] /= ep
    /\ LET clearedOwner == (targetPhase /= "running" /\ msCodingAgentOwner = s)
       IN /\ RecordMultiSlotPrev
          /\ msPhase' = [msPhase EXCEPT ![s] = targetPhase]
          /\ msEndpoint' = [msEndpoint EXCEPT ![s] = ep]
          /\ msPort' = msPort
          /\ msCodingAgentOwner' = IF clearedOwner THEN "none" ELSE msCodingAgentOwner
          /\ msPendingSession' = [msPendingSession EXCEPT ![s] = "none"]
          /\ msPendingAccount' = [msPendingAccount EXCEPT ![s] = "none"]
          /\ msLastAction' = "attachEndpoint"
          /\ msLastTargetSlot' = s
          /\ msLastClearGlobalCodingAgent' = clearedOwner

MultiSlotParkForShuttle(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] \in {"starting", "running", "parkedForShuttle"}
    /\ msEndpoint[s] \in MultiSlotEndpoints
    /\ LET clearedOwner == (msCodingAgentOwner = s)
       IN /\ RecordMultiSlotPrev
          /\ msPhase' = [msPhase EXCEPT ![s] = "parkedForShuttle"]
          /\ UNCHANGED <<msEndpoint, msPort, msPendingSession, msPendingAccount>>
          /\ msCodingAgentOwner' = IF clearedOwner THEN "none" ELSE msCodingAgentOwner
          /\ msLastAction' = "parkForShuttle"
          /\ msLastTargetSlot' = s
          /\ msLastClearGlobalCodingAgent' = clearedOwner

MultiSlotDetachEndpoint(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] /= "closed"
    /\ msEndpoint[s] \in MultiSlotEndpoints
    /\ LET clearedOwner == (msCodingAgentOwner = s)
           nextPhase == IF msPhase[s] = "starting" THEN "starting" ELSE "idle"
       IN /\ RecordMultiSlotPrev
          /\ msPhase' = [msPhase EXCEPT ![s] = nextPhase]
          /\ msEndpoint' = [msEndpoint EXCEPT ![s] = "none"]
          /\ msPort' = msPort
          /\ msCodingAgentOwner' = IF clearedOwner THEN "none" ELSE msCodingAgentOwner
          /\ msPendingSession' = IF msPhase[s] = "starting" THEN msPendingSession ELSE [msPendingSession EXCEPT ![s] = "none"]
          /\ msPendingAccount' = IF msPhase[s] = "starting" THEN msPendingAccount ELSE [msPendingAccount EXCEPT ![s] = "none"]
          /\ msLastAction' = "detachEndpoint"
          /\ msLastTargetSlot' = s
          /\ msLastClearGlobalCodingAgent' = clearedOwner

MultiSlotClaimCodingAgent(s) ==
    /\ s \in MultiSlotIDs
    /\ MultiSlotRecipe(s) = "llm"
    /\ msPhase[s] = "running"
    /\ msEndpoint[s] \in MultiSlotEndpoints
    /\ RecordMultiSlotPrev
    /\ UNCHANGED <<msPhase, msEndpoint, msPort, msPendingSession, msPendingAccount>>
    /\ msCodingAgentOwner' = s
    /\ msLastAction' = "claimCodingAgent"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotReleaseCodingAgent(s) ==
    /\ s \in MultiSlotIDs
    /\ msCodingAgentOwner = s
    /\ RecordMultiSlotPrev
    /\ UNCHANGED <<msPhase, msEndpoint, msPort, msPendingSession, msPendingAccount>>
    /\ msCodingAgentOwner' = "none"
    /\ msLastAction' = "releaseCodingAgent"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = TRUE

MultiSlotBeginStop(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] /= "closed"
    /\ LET clearedOwner == (msCodingAgentOwner = s)
           nextPhase == IF msPhase[s] \in {"idle", "sniperActive"} THEN "idle" ELSE "stopping"
       IN /\ RecordMultiSlotPrev
          /\ msPhase' = [msPhase EXCEPT ![s] = nextPhase]
          /\ UNCHANGED <<msEndpoint, msPort, msPendingSession, msPendingAccount>>
          /\ msCodingAgentOwner' = IF clearedOwner THEN "none" ELSE msCodingAgentOwner
          /\ msLastAction' = "beginStop"
          /\ msLastTargetSlot' = s
          /\ msLastClearGlobalCodingAgent' = clearedOwner

MultiSlotCompleteStop(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] /= "closed"
    /\ LET clearedOwner == (msCodingAgentOwner = s)
       IN /\ RecordMultiSlotPrev
          /\ msPhase' = [msPhase EXCEPT ![s] = "idle"]
          /\ msEndpoint' = [msEndpoint EXCEPT ![s] = "none"]
          /\ msPort' = msPort
          /\ msCodingAgentOwner' = IF clearedOwner THEN "none" ELSE msCodingAgentOwner
          /\ msPendingSession' = [msPendingSession EXCEPT ![s] = "none"]
          /\ msPendingAccount' = [msPendingAccount EXCEPT ![s] = "none"]
          /\ msLastAction' = "completeStop"
          /\ msLastTargetSlot' = s
          /\ msLastClearGlobalCodingAgent' = clearedOwner

MultiSlotCloseIdleSlot(s) ==
    /\ s \in MultiSlotIDs
    /\ msPhase[s] = "idle"
    /\ msEndpoint[s] = "none"
    /\ msPendingSession[s] = "none"
    /\ RecordMultiSlotPrev
    /\ msPhase' = [msPhase EXCEPT ![s] = "closed"]
    /\ msEndpoint' = [msEndpoint EXCEPT ![s] = "none"]
    /\ msPort' = [msPort EXCEPT ![s] = 0]
    /\ msCodingAgentOwner' = msCodingAgentOwner
    /\ msPendingSession' = [msPendingSession EXCEPT ![s] = "none"]
    /\ msPendingAccount' = [msPendingAccount EXCEPT ![s] = "none"]
    /\ msLastAction' = "closeIdleSlot"
    /\ msLastTargetSlot' = s
    /\ msLastClearGlobalCodingAgent' = FALSE

MultiSlotCoordinatorNext ==
    \/ \E s \in MultiSlotIDs, p \in MultiSlotCandidatePorts : MultiSlotCreateSlot(s, p)
    \/ \E s \in MultiSlotIDs, p \in MultiSlotValidPorts : MultiSlotUpdateIdlePort(s, p)
    \/ \E s \in MultiSlotIDs : MultiSlotArmSniper(s)
    \/ \E s \in MultiSlotIDs : MultiSlotBeginStarting(s)
    \/ \E s \in MultiSlotIDs, sess \in MultiSlotPendingSessions : ReservePendingAllocation(s, sess)
    \/ \E s \in MultiSlotIDs : ClearPendingAllocation(s)
    \/ \E s \in MultiSlotIDs, ep \in MultiSlotEndpoints, sess \in MultiSlotRecoverSessions :
        AutoRecoverBlockedByPendingAllocation(s, ep, sess)
    \/ \E s \in MultiSlotIDs, ep \in MultiSlotEndpoints, sess \in MultiSlotRecoverSessions :
        MultiSlotAutoRecoverSession(s, ep, sess)
    \/ \E s \in MultiSlotIDs, ep \in MultiSlotEndpoints, ph \in {"starting", "running", "parkedForShuttle"} :
        MultiSlotAttachEndpoint(s, ep, ph)
    \/ \E s \in MultiSlotIDs : MultiSlotParkForShuttle(s)
    \/ \E s \in MultiSlotIDs : MultiSlotDetachEndpoint(s)
    \/ \E s \in MultiSlotIDs : MultiSlotClaimCodingAgent(s)
    \/ \E s \in MultiSlotIDs : MultiSlotReleaseCodingAgent(s)
    \/ \E s \in MultiSlotIDs : MultiSlotBeginStop(s)
    \/ \E s \in MultiSlotIDs : MultiSlotCompleteStop(s)
    \/ \E s \in MultiSlotIDs : MultiSlotCloseIdleSlot(s)

MultiSlotCoordinatorSpec ==
    MultiSlotCoordinatorInit /\ [][MultiSlotCoordinatorNext]_MultiSlotVars

EndpointDisjoint ==
    /\ \A s1, s2 \in MultiSlotIDs :
        (s1 /= s2 /\ msEndpoint[s1] /= "none" /\ msEndpoint[s2] /= "none")
        => (msEndpoint[s1] /= msEndpoint[s2])
    /\ \A s \in MultiSlotIDs :
        (msPhase[s] \in {"closed", "idle", "sniperActive"} => msEndpoint[s] = "none")
    /\ \A s \in MultiSlotIDs :
        (msPhase[s] \in {"running", "parkedForShuttle"} => msEndpoint[s] \in MultiSlotEndpoints)

LocalPortDisjoint ==
    /\ \A s \in MultiSlotIDs : (msPhase[s] = "closed") <=> (msPort[s] = 0)
    /\ \A s \in MultiSlotIDs :
        (msPhase[s] /= "closed") => (msPort[s] \in MultiSlotValidPorts /\ msPort[s] /= MultiSlotReservedPort)
    /\ \A s1, s2 \in MultiSlotIDs :
        (s1 /= s2 /\ msPhase[s1] /= "closed" /\ msPhase[s2] /= "closed")
        => (msPort[s1] /= msPort[s2])

CodingAgentSingleOwner ==
    /\ msCodingAgentOwner \in (MultiSlotIDs \cup {"none"})
    /\ (msCodingAgentOwner /= "none") =>
        (msPhase[msCodingAgentOwner] = "running"
         /\ MultiSlotRecipe(msCodingAgentOwner) = "llm"
         /\ msEndpoint[msCodingAgentOwner] \in MultiSlotEndpoints)
    /\ msCodingAgentOwner /= "s3"

ClosedSlotMustBeIdle ==
    /\ (msLastAction = "closeIdleSlot" /\ msLastTargetSlot \in MultiSlotIDs) =>
        (msPrevPhase[msLastTargetSlot] = "idle"
         /\ msPrevEndpoint[msLastTargetSlot] = "none"
         /\ msPhase[msLastTargetSlot] = "closed")
    /\ \A s \in MultiSlotIDs :
        (msPrevPhase[s] \in {"sniperActive", "starting", "running", "parkedForShuttle", "stopping"})
        => (msPhase[s] /= "closed")

StopIsolation ==
    (msLastAction \in {"beginStop", "completeStop"} /\ msLastTargetSlot \in MultiSlotIDs) =>
        (/\ \A y \in MultiSlotIDs :
            (y /= msLastTargetSlot) =>
                (msPhase[y] = msPrevPhase[y]
                 /\ msEndpoint[y] = msPrevEndpoint[y]
                 /\ msPort[y] = msPrevPort[y]
                 /\ msPendingSession[y] = msPrevPendingSession[y]
                 /\ msPendingAccount[y] = msPrevPendingAccount[y])
         /\ ((msPrevCodingAgentOwner /= "none" /\ msPrevCodingAgentOwner /= msLastTargetSlot) =>
                (msCodingAgentOwner = msPrevCodingAgentOwner /\ msLastClearGlobalCodingAgent = FALSE))
         /\ ((msPrevCodingAgentOwner = msLastTargetSlot) =>
                (msCodingAgentOwner = "none" /\ msLastClearGlobalCodingAgent = TRUE))
         /\ ((msPrevCodingAgentOwner = "none") =>
                (msCodingAgentOwner = "none" /\ msLastClearGlobalCodingAgent = FALSE)))

PendingAllocationDisjoint ==
    /\ \A s \in MultiSlotIDs :
        (msPendingSession[s] = "none") <=> (msPendingAccount[s] = "none")
    /\ \A s \in MultiSlotIDs :
        (msPendingSession[s] /= "none") =>
            (msPhase[s] \in {"starting", "stopping"}
             /\ msEndpoint[s] = "none"
             /\ msPendingAccount[s] = MultiSlotAccount(s))
    /\ \A s1, s2 \in MultiSlotIDs :
        (s1 /= s2 /\ msPendingSession[s1] /= "none" /\ msPendingSession[s2] /= "none")
        => (msPendingSession[s1] /= msPendingSession[s2])

PendingAllocationPreventsSiblingHijack ==
    /\ PendingAllocationDisjoint
    /\ (msLastAction = "autoRecoverBlockedByPendingAllocation" /\ msLastTargetSlot \in MultiSlotIDs) =>
        (msPhase = msPrevPhase
         /\ msEndpoint = msPrevEndpoint
         /\ msPort = msPrevPort
         /\ msCodingAgentOwner = msPrevCodingAgentOwner
         /\ msPendingSession = msPrevPendingSession
         /\ msPendingAccount = msPrevPendingAccount)
    /\ (msLastAction = "autoRecoverSession" /\ msLastTargetSlot \in MultiSlotIDs) =>
        (\A other \in MultiSlotIDs :
            msPrevPendingAccount[other] /= MultiSlotAccount(msLastTargetSlot))

MultiSlotCoordinatorSafetyInvariant ==
    /\ \A s \in MultiSlotIDs : msPhase[s] \in MultiSlotPhases
    /\ \A s \in MultiSlotIDs : msEndpoint[s] \in (MultiSlotEndpoints \cup {"none"})
    /\ \A s \in MultiSlotIDs : msPort[s] \in (MultiSlotValidPorts \cup {0})
    /\ \A s \in MultiSlotIDs : msPendingSession[s] \in (MultiSlotPendingSessions \cup {"none"})
    /\ \A s \in MultiSlotIDs : msPendingAccount[s] \in (MultiSlotAccounts \cup {"none"})
    /\ msLastAction \in MultiSlotActions
    /\ msLastTargetSlot \in (MultiSlotIDs \cup {"none"})
    /\ msLastClearGlobalCodingAgent \in BOOLEAN
    /\ EndpointDisjoint
    /\ LocalPortDisjoint
    /\ CodingAgentSingleOwner
    /\ ClosedSlotMustBeIdle
    /\ StopIsolation
    /\ PendingAllocationPreventsSiblingHijack

(***************************************************************************)
(* 14. ComputeStageUXSpec (ComputeStageUXMachine)                          *)
(***************************************************************************)
PopoverTokens == {
    "gpu",
    "model",
    "hotSwapModel",
    "drive",
    "port",
    "cloudflare",
    "idleTimeout",
    "shutdownAction",
    "connectionHealth",
    "codingAgents",
    "sniperSchedule",
    "account"
}
UXPopoverPhases == {"closed", "open", "lingering"}
UXBalanceHoverPhases == {"hidden", "pendingOpen", "visible", "lingering"}
UXHitstopPhases == {"none", "presetLoadedFlash", "receiptHold", "copiedConfirmation"}
UXWidthZones == {"below593", "hysteresisBand", "above607"}
UXGenerations == {1, 2}

UXNextGen(g) == IF g = 1 THEN 2 ELSE 1

VARIABLES
    uxIsCompact,
    uxPopoverPhase,
    uxPopoverToken,
    uxPopoverGen,
    uxBalancePhase,
    uxBalanceGen,
    uxHitstopPhase,
    uxHitstopGen,
    uxNextGen,
    uxLastZone,
    uxPrevIsCompact

ComputeStageUXVars == <<
    uxIsCompact,
    uxPopoverPhase,
    uxPopoverToken,
    uxPopoverGen,
    uxBalancePhase,
    uxBalanceGen,
    uxHitstopPhase,
    uxHitstopGen,
    uxNextGen,
    uxLastZone,
    uxPrevIsCompact
>>

ComputeStageUXInit ==
    /\ uxIsCompact = FALSE
    /\ uxPopoverPhase = "closed"
    /\ uxPopoverToken = "none"
    /\ uxPopoverGen = 0
    /\ uxBalancePhase = "hidden"
    /\ uxBalanceGen = 0
    /\ uxHitstopPhase = "none"
    /\ uxHitstopGen = 0
    /\ uxNextGen = 1
    /\ uxLastZone = "init"
    /\ uxPrevIsCompact = FALSE

UXWidthZoneChanged(z) ==
    /\ z \in UXWidthZones
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxIsCompact' = IF z = "below593" THEN TRUE ELSE IF z = "above607" THEN FALSE ELSE uxIsCompact
    /\ uxLastZone' = z
    /\ UNCHANGED <<uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxBalancePhase, uxBalanceGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXOpenPopover(tok) ==
    /\ tok \in PopoverTokens
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxBalancePhase' = "hidden"
    /\ uxBalanceGen' = 0
    /\ IF uxPopoverToken = tok
       THEN /\ uxPopoverPhase' = "closed"
            /\ uxPopoverToken' = "none"
            /\ uxPopoverGen' = 0
       ELSE /\ uxPopoverPhase' = "open"
            /\ uxPopoverToken' = tok
            /\ uxPopoverGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXPointerEnteredPopover(tok) ==
    /\ tok \in PopoverTokens
    /\ uxPopoverPhase = "lingering"
    /\ uxPopoverToken = tok
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxPopoverPhase' = "open"
    /\ uxPopoverGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxPopoverToken, uxBalancePhase, uxBalanceGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXPointerLeftPopover ==
    /\ uxPopoverPhase = "open"
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxPopoverPhase' = "lingering"
    /\ uxPopoverGen' = uxNextGen
    /\ uxNextGen' = UXNextGen(uxNextGen)
    /\ UNCHANGED <<uxIsCompact, uxPopoverToken, uxBalancePhase, uxBalanceGen, uxHitstopPhase, uxHitstopGen>>

UXPopoverLingerExpired(g) ==
    /\ g \in UXGenerations
    /\ uxPopoverPhase = "lingering"
    /\ uxPopoverGen = g
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxPopoverPhase' = "closed"
    /\ uxPopoverToken' = "none"
    /\ uxPopoverGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxBalancePhase, uxBalanceGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXClosePopover ==
    /\ uxPopoverPhase /= "closed"
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxPopoverPhase' = "closed"
    /\ uxPopoverToken' = "none"
    /\ uxPopoverGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxBalancePhase, uxBalanceGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXBalancePointerEntered ==
    /\ uxPopoverPhase = "closed"
    /\ uxBalancePhase \in {"hidden", "lingering"}
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ IF uxBalancePhase = "hidden"
       THEN /\ uxBalancePhase' = "pendingOpen"
            /\ uxBalanceGen' = uxNextGen
            /\ uxNextGen' = UXNextGen(uxNextGen)
       ELSE /\ uxBalancePhase' = "visible"
            /\ uxBalanceGen' = 0
            /\ uxNextGen' = uxNextGen
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxHitstopPhase, uxHitstopGen>>

UXBalanceHoverDelayExpired(g) ==
    /\ g \in UXGenerations
    /\ uxBalancePhase = "pendingOpen"
    /\ uxBalanceGen = g
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ IF uxPopoverPhase /= "closed"
       THEN /\ uxBalancePhase' = "hidden"
            /\ uxBalanceGen' = 0
       ELSE /\ uxBalancePhase' = "visible"
            /\ uxBalanceGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXBalancePointerLeft ==
    /\ uxBalancePhase \in {"pendingOpen", "visible"}
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ IF uxBalancePhase = "pendingOpen"
       THEN /\ uxBalancePhase' = "hidden"
            /\ uxBalanceGen' = 0
            /\ uxNextGen' = uxNextGen
       ELSE /\ uxBalancePhase' = "lingering"
            /\ uxBalanceGen' = uxNextGen
            /\ uxNextGen' = UXNextGen(uxNextGen)
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxHitstopPhase, uxHitstopGen>>

UXBalanceLeaveLingerExpired(g) ==
    /\ g \in UXGenerations
    /\ uxBalancePhase = "lingering"
    /\ uxBalanceGen = g
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxBalancePhase' = "hidden"
    /\ uxBalanceGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXDismissBalanceHover ==
    /\ uxBalancePhase /= "hidden"
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxBalancePhase' = "hidden"
    /\ uxBalanceGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxHitstopPhase, uxHitstopGen, uxNextGen>>

UXTriggerHitstop(kind) ==
    /\ kind \in {"presetLoadedFlash", "receiptHold", "copiedConfirmation"}
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxHitstopPhase' = kind
    /\ uxHitstopGen' = uxNextGen
    /\ uxNextGen' = UXNextGen(uxNextGen)
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxBalancePhase, uxBalanceGen>>

UXHitstopExpired(g) ==
    /\ g \in UXGenerations
    /\ uxHitstopPhase /= "none"
    /\ uxHitstopGen = g
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxHitstopPhase' = "none"
    /\ uxHitstopGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxBalancePhase, uxBalanceGen, uxNextGen>>

UXClearHitstop ==
    /\ uxHitstopPhase /= "none"
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxHitstopPhase' = "none"
    /\ uxHitstopGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxPopoverPhase, uxPopoverToken, uxPopoverGen, uxBalancePhase, uxBalanceGen, uxNextGen>>

UXDisappear ==
    /\ uxPrevIsCompact' = uxIsCompact
    /\ uxLastZone' = "init"
    /\ uxPopoverPhase' = "closed"
    /\ uxPopoverToken' = "none"
    /\ uxPopoverGen' = 0
    /\ uxBalancePhase' = "hidden"
    /\ uxBalanceGen' = 0
    /\ uxHitstopPhase' = "none"
    /\ uxHitstopGen' = 0
    /\ UNCHANGED <<uxIsCompact, uxNextGen>>

ComputeStageUXNext ==
    \/ \E z \in UXWidthZones : UXWidthZoneChanged(z)
    \/ \E tok \in PopoverTokens : UXOpenPopover(tok)
    \/ \E tok \in PopoverTokens : UXPointerEnteredPopover(tok)
    \/ UXPointerLeftPopover
    \/ \E g \in UXGenerations : UXPopoverLingerExpired(g)
    \/ UXClosePopover
    \/ UXBalancePointerEntered
    \/ \E g \in UXGenerations : UXBalanceHoverDelayExpired(g)
    \/ UXBalancePointerLeft
    \/ \E g \in UXGenerations : UXBalanceLeaveLingerExpired(g)
    \/ UXDismissBalanceHover
    \/ \E kind \in {"presetLoadedFlash", "receiptHold", "copiedConfirmation"} : UXTriggerHitstop(kind)
    \/ \E g \in UXGenerations : UXHitstopExpired(g)
    \/ UXClearHitstop
    \/ UXDisappear

ComputeStageUXSpec ==
    ComputeStageUXInit /\ [][ComputeStageUXNext]_ComputeStageUXVars

PopoverTokenCoupling ==
    /\ (uxPopoverPhase = "closed") <=> (uxPopoverToken = "none")
    /\ (uxPopoverPhase = "lingering") <=> (uxPopoverGen \in UXGenerations)

PopoverBalanceHoverMutex ==
    /\ (uxPopoverPhase /= "closed") => (uxBalancePhase = "hidden")
    /\ (uxPopoverToken = "account") => (uxPopoverPhase /= "closed" /\ uxBalancePhase = "hidden")

WidthHysteresisInvariant ==
    (uxLastZone = "hysteresisBand") => (uxIsCompact = uxPrevIsCompact)

ComputeStageUXSafetyInvariant ==
    /\ uxIsCompact \in BOOLEAN
    /\ uxPrevIsCompact \in BOOLEAN
    /\ uxPopoverPhase \in UXPopoverPhases
    /\ uxPopoverToken \in (PopoverTokens \cup {"none"})
    /\ uxPopoverGen \in (UXGenerations \cup {0})
    /\ uxBalancePhase \in UXBalanceHoverPhases
    /\ uxBalanceGen \in (UXGenerations \cup {0})
    /\ uxHitstopPhase \in UXHitstopPhases
    /\ uxHitstopGen \in (UXGenerations \cup {0})
    /\ uxNextGen \in UXGenerations
    /\ uxLastZone \in (UXWidthZones \cup {"init"})
    /\ PopoverTokenCoupling
    /\ PopoverBalanceHoverMutex
    /\ WidthHysteresisInvariant

AllMachinesSafetyInvariant ==
    /\ GateSafetyInvariant
    /\ SidebarSafetyInvariant
    /\ PresentationSafetyInvariant
    /\ UsageTelemetrySafetyInvariant
    /\ PricingCatalogSafetyInvariant
    /\ AppUpdateSafetyInvariant
    /\ DiagSafetyInvariant
    /\ CombinedCouplingInvariant
    /\ TargetSafetyInvariant
    /\ CombinedColabSafetyInvariant
    /\ SniperSafetyInvariant
    /\ ModelSwapSafetyInvariant
    /\ PreflightSafetyInvariant
    /\ DualNodeShuttleSafetyInvariant
    /\ MultiSlotCoordinatorSafetyInvariant
    /\ ComputeStageUXSafetyInvariant

=============================================================================
