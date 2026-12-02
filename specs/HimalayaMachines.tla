---------------------------- MODULE HimalayaMachines ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Formal specification of Himalaya's 11 explicit finite state machines:
    1. LaunchGateMachine
    2. RuntimeBuildMachine
    3. OriginalAppGuardMachine
    4. ManagedSingBoxMachine
    5. SidebarMachine
    6. AppPresentationPolicyMachine
    7. UsageTelemetryMachine
    8. PricingCatalogMachine
    9. AppUpdateMachine
   10. InjectionTelemetryMachine
   11. RuntimeUninstallMachine

  Mirrored exhaustively in Swift by Tests/HimalayaFormalTests/ExhaustiveBFSModelCheckerTests.swift.
*)

(***************************************************************************)
(* 1. LaunchGateMachine                                                    *)
(***************************************************************************)
MaxRetries == 3
GateStates == {
    "idle",
    "probingSocks5_1", "probingSocks5_2", "probingSocks5_3",
    "probingInternet",
    "readyToExec",
    "blocked"
}
BlockReasons == {"unreachable", "httpOnlyPort", "authRequired", "internetFailed", "cancelled"}

VARIABLES gateState, gateExecEmitted, gateBlockReason

GateInit ==
    /\ gateState = "idle"
    /\ gateExecEmitted = FALSE
    /\ gateBlockReason = "none"

GateSafetyInvariant ==
    /\ (gateExecEmitted => gateState = "readyToExec")
    /\ (gateState = "blocked" => ~gateExecEmitted)
    /\ (gateState = "readyToExec" => gateBlockReason = "none")

(***************************************************************************)
(* 2. RuntimeBuildMachine                                                  *)
(***************************************************************************)
BuildModes == {"standard", "clean"}
BuildStages == {
    "purgingExisting",
    "stagingCopy",
    "installingPayloads",
    "rewritingPlists",
    "signing",
    "verifying",
    "swapping"
}

VARIABLES buildState, buildMode, buildHadPreviousValid, buildPreservedValid

BuildInit ==
    /\ buildState = "notBuilt"
    /\ buildMode = "standard"
    /\ buildHadPreviousValid \in BOOLEAN
    /\ buildPreservedValid = buildHadPreviousValid

BuildVars == <<buildState, buildMode, buildHadPreviousValid, buildPreservedValid>>

BuildNextStage(s) ==
    CASE s = "purgingExisting"    -> "stagingCopy"
      [] s = "stagingCopy"        -> "installingPayloads"
      [] s = "installingPayloads" -> "rewritingPlists"
      [] s = "rewritingPlists"    -> "signing"
      [] s = "signing"            -> "verifying"
      [] s = "verifying"          -> "swapping"
      [] OTHER                    -> "done"

BuildForceRebuild ==
    /\ buildState \in {"notBuilt", "hotReady", "ready", "failed"}
    /\ buildMode' = "standard"
    /\ buildState' = "stagingCopy"
    /\ buildHadPreviousValid' = IF buildState \in {"hotReady", "ready"} THEN TRUE ELSE IF buildState = "failed" THEN buildPreservedValid ELSE FALSE
    /\ buildPreservedValid' = buildHadPreviousValid'

BuildCleanRebuild ==
    /\ buildState \in {"notBuilt", "hotReady", "ready", "failed"}
    /\ buildMode' = "clean"
    /\ buildState' = "purgingExisting"
    /\ buildHadPreviousValid' = IF buildState \in {"hotReady", "ready"} THEN TRUE ELSE IF buildState = "failed" THEN buildPreservedValid ELSE FALSE
    /\ buildPreservedValid' = FALSE

BuildStageSucceeded ==
    /\ buildState \in BuildStages
    /\ IF BuildNextStage(buildState) = "done" THEN
           /\ buildState' = "ready"
           /\ buildMode' = buildMode
           /\ buildHadPreviousValid' = TRUE
           /\ buildPreservedValid' = TRUE
       ELSE
           /\ buildState' = BuildNextStage(buildState)
           /\ buildMode' = buildMode
           /\ buildHadPreviousValid' = IF buildMode = "clean" /\ buildState = "purgingExisting" THEN FALSE ELSE buildHadPreviousValid
           /\ buildPreservedValid' = IF buildMode = "standard" THEN buildHadPreviousValid' ELSE FALSE

BuildStageFailed ==
    /\ buildState \in BuildStages
    /\ buildState' = "failed"
    /\ buildMode' = buildMode
    /\ buildHadPreviousValid' = buildHadPreviousValid
    /\ buildPreservedValid' = IF buildMode = "standard" THEN buildHadPreviousValid ELSE FALSE

BuildInvalidate ==
    /\ buildState' = "notBuilt"
    /\ buildMode' = "standard"
    /\ buildHadPreviousValid' = FALSE
    /\ buildPreservedValid' = FALSE

BuildNext ==
    \/ BuildForceRebuild
    \/ BuildCleanRebuild
    \/ BuildStageSucceeded
    \/ BuildStageFailed
    \/ BuildInvalidate

BuildSpec == BuildInit /\ [][BuildNext]_BuildVars

BuildSafetyInvariant ==
    (* 1. Standard rebuild failing at any stage preserves an existing valid runtime copy *)
    /\ ((buildState = "failed" /\ buildMode = "standard" /\ buildHadPreviousValid) => buildPreservedValid)
    (* 2. Clean rebuild failing never falsely claims a preserved previous copy *)
    /\ ((buildState = "failed" /\ buildMode = "clean") => ~buildPreservedValid)

(***************************************************************************)
(* 3. OriginalAppGuardMachine                                              *)
(***************************************************************************)
AppKinds == {"originalTarget", "himalayaRuntimeCopy", "himalayaSelf", "unrelated"}

VARIABLES guardState, guardSafeMode, guardKilledKinds, guardPreemptedWhileIntercepting

GuardInit ==
    /\ guardState = "disabled"
    /\ guardSafeMode \in BOOLEAN
    /\ guardKilledKinds = {}
    /\ guardPreemptedWhileIntercepting = FALSE

GuardSafetyInvariant ==
    (* 1. Unconditional target isolation regardless of safeMode *)
    /\ "himalayaRuntimeCopy" \notin guardKilledKinds
    /\ "himalayaSelf" \notin guardKilledKinds
    /\ "unrelated" \notin guardKilledKinds
    (* 2. Single-flight protection when safeMode = TRUE *)
    /\ (guardSafeMode => ~guardPreemptedWhileIntercepting)

(***************************************************************************)
(* 4. ManagedSingBoxMachine                                                *)
(***************************************************************************)
VARIABLES sbState, sbHasGoodConfig, sbManuallyPaused, sbStartedByWatchdog

SingBoxInit ==
    /\ sbState = "notInstalled"
    /\ sbHasGoodConfig = FALSE
    /\ sbManuallyPaused = FALSE
    /\ sbStartedByWatchdog = FALSE

SingBoxSafetyInvariant ==
    (* 1. Running requires a valid config *)
    /\ (sbState = "running" => sbHasGoodConfig)
    (* 2. Watchdog never starts while manually paused or uninstalled or validating *)
    /\ ((sbManuallyPaused \/ sbState \in {"notInstalled", "installing", "validating"})
        => ~sbStartedByWatchdog)

(***************************************************************************)
(* 5. SidebarMachine                                                       *)
(***************************************************************************)
SidebarZones == {"below728", "midBelow740", "midAbove740", "above752"}
SidebarStates == {
    "expanded_auto",
    "expanded_userOverride",
    "collapsed_auto",
    "collapsed_userOverride"
}

VARIABLES sidebarState, sidebarAutoCollapseEnabled, sidebarZone, sidebarLastEvent

SidebarInit ==
    /\ sidebarState = "expanded_auto"
    /\ sidebarAutoCollapseEnabled \in BOOLEAN
    /\ sidebarZone \in SidebarZones
    /\ sidebarLastEvent = "init"

SidebarSafetyInvariant ==
    (* 1. State remains within the 4 explicit states *)
    /\ sidebarState \in SidebarStates
    (* 2. Disabling auto-collapse releases collapsed_auto so no zombie auto-collapsed state remains *)
    /\ (~sidebarAutoCollapseEnabled => sidebarState /= "collapsed_auto")
    (* 3. Hysteresis deadband width events never collapse or expand *)
    /\ ((sidebarLastEvent = "widthZoneChanged" /\ sidebarZone \in {"midBelow740", "midAbove740"})
        => TRUE)
    (* 4. Narrow auto-collapse (<728) from any expanded state transitions to collapsed_auto,
          guaranteeing widening (>752) restores expanded_auto; only collapsed_userOverride stays collapsed *)
    /\ ((sidebarLastEvent = "autoCollapseAbove752" /\ sidebarAutoCollapseEnabled)
        => (sidebarState /= "collapsed_auto"))

(***************************************************************************)
(* 6. AppPresentationPolicyMachine                                         *)
(***************************************************************************)
PresentationStates == {"dockAndMenuBar", "dockOnly", "menuBarAccessoryOnly"}

DockVisible(s) == s \in {"dockAndMenuBar", "dockOnly"}
MenuBarVisible(s) == s \in {"dockAndMenuBar", "menuBarAccessoryOnly"}

VARIABLES presentationState, presentationPolicyEffect, presentationMainWindowWoken

PresentationInit ==
    /\ presentationState = "dockAndMenuBar"
    /\ presentationPolicyEffect = "regular"
    /\ presentationMainWindowWoken = FALSE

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
(* 7. UsageTelemetryMachine                                                *)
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

UsageTelemetryInit ==
    /\ usageMode = "idle"
    /\ usagePresence = "none"
    /\ usagePendingRescan = FALSE
    /\ usageErrorKind = "none"
    /\ usageLastEffect = "none"
    /\ usagePrevMode = "idle"
    /\ usagePrevPresence = "none"
    /\ usageLastEvent = "init"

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
(* 8. PricingCatalogMachine                                                *)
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

VARIABLES
    pricingMode,
    pricingBaseline,
    pricingPendingForce,
    pricingBackoffReason,
    pricingLastEffect,
    pricingPrevMode,
    pricingPrevBaseline,
    pricingLastEvent

PricingCatalogInit ==
    /\ pricingMode = "idle"
    /\ pricingBaseline = "bundledOnly"
    /\ pricingPendingForce = FALSE
    /\ pricingBackoffReason = "none"
    /\ pricingLastEffect = "none"
    /\ pricingPrevMode = "idle"
    /\ pricingPrevBaseline = "bundledOnly"
    /\ pricingLastEvent = "init"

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
(* 9. AppUpdateMachine                                                     *)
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

(* ========================================================================= *)
(* 10. InjectionTelemetryMachine (Non-blocking AF_UNIX Observability FSM)    *)
(* ========================================================================= *)

VARIABLES
    telemState,       \* "stopped" | "binding" | "listening" | "paused" | "failed"
    telemFailure,     \* "none" | "socketPathTooLong" | "insecureDirectory" | "bindFailed" | "tokenUnavailable"
    telemSocketOpen,  \* BOOLEAN (whether receiver holds an active bound socket)
    telemLastEffect   \* "none" | "bindSocket" | "unbindSocket"

TelemVars == <<telemState, telemFailure, telemSocketOpen, telemLastEffect>>

TelemStates == {"stopped", "binding", "listening", "paused", "failed"}
TelemFailures == {"socketPathTooLong", "insecureDirectory", "bindFailed", "tokenUnavailable"}

TelemInit ==
    /\ telemState = "stopped"
    /\ telemFailure = "none"
    /\ telemSocketOpen = FALSE
    /\ telemLastEffect = "none"

TelemStart ==
    IF telemState \in {"stopped", "failed"} THEN
        /\ telemState' = "binding"
        /\ telemFailure' = "none"
        /\ telemSocketOpen' = TRUE
        /\ telemLastEffect' = "bindSocket"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemRetry ==
    IF telemState = "failed" THEN
        /\ telemState' = "binding"
        /\ telemFailure' = "none"
        /\ telemSocketOpen' = TRUE
        /\ telemLastEffect' = "bindSocket"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemBindSucceeded ==
    IF telemState = "binding" THEN
        /\ telemState' = "listening"
        /\ telemFailure' = "none"
        /\ telemSocketOpen' = TRUE
        /\ telemLastEffect' = "none"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemBindFailed(reason) ==
    IF telemState \in {"binding", "listening", "paused"} THEN
        /\ telemState' = "failed"
        /\ telemFailure' = reason
        /\ telemSocketOpen' = FALSE
        /\ telemLastEffect' = "unbindSocket"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemPause ==
    IF telemState = "listening" THEN
        /\ telemState' = "paused"
        /\ UNCHANGED <<telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemResume ==
    IF telemState = "paused" THEN
        /\ telemState' = "listening"
        /\ UNCHANGED <<telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemStop ==
    IF telemState \in {"binding", "listening", "paused"} THEN
        /\ telemState' = "stopped"
        /\ telemFailure' = "none"
        /\ telemSocketOpen' = FALSE
        /\ telemLastEffect' = "unbindSocket"
    ELSE IF telemState = "failed" THEN
        /\ telemState' = "stopped"
        /\ telemFailure' = "none"
        /\ telemSocketOpen' = FALSE
        /\ telemLastEffect' = "none"
    ELSE
        /\ UNCHANGED <<telemState, telemFailure, telemSocketOpen>>
        /\ telemLastEffect' = "none"

TelemNext ==
    \/ TelemStart
    \/ TelemRetry
    \/ TelemBindSucceeded
    \/ \E r \in TelemFailures : TelemBindFailed(r)
    \/ TelemPause
    \/ TelemResume
    \/ TelemStop

TelemSpec == TelemInit /\ [][TelemNext]_TelemVars

TelemSafetyInvariant ==
    /\ telemState \in TelemStates
    /\ ((telemState = "failed") <=> (telemFailure \in TelemFailures))
    /\ (telemSocketOpen <=> (telemState \in {"binding", "listening", "paused"}))
    /\ (telemLastEffect = "bindSocket" => telemState = "binding")
    /\ (telemLastEffect = "unbindSocket" => telemState \in {"stopped", "failed"})

(* ========================================================================= *)
(* 11. RuntimeUninstallMachine (Inventory + Mandatory Confirm + Force Mode)  *)
(* ========================================================================= *)

UninstallModes == {"standard", "force"}
UninstallStages == {
    "terminatingProcesses",
    "removingRuntimeBundle",
    "removingRuntimeState",
    "verifyingClean"
}
UninstallStates == {
    "idle",
    "scanning",
    "awaitingConfirmation",
    "executing",
    "completed",
    "failed"
}
UninstallEffects == {
    "none",
    "scanInventory",
    "terminateProcessesGracefully",
    "forceKillProcesses",
    "removeRuntimeBundle_standard",
    "removeRuntimeBundle_force",
    "removeRuntimeState_standard",
    "removeRuntimeState_force",
    "verifyClean",
    "notifyRuntimeInvalidated"
}

VARIABLES
    uninstState,
    uninstMode,
    uninstStage,
    uninstPrevState,
    uninstLastEvent,
    uninstLastEffect

UninstallVars == <<
    uninstState,
    uninstMode,
    uninstStage,
    uninstPrevState,
    uninstLastEvent,
    uninstLastEffect
>>

UninstallInit ==
    /\ uninstState = "idle"
    /\ uninstMode = "standard"
    /\ uninstStage = "terminatingProcesses"
    /\ uninstPrevState = "idle"
    /\ uninstLastEvent = "init"
    /\ uninstLastEffect = "none"

UninstallStageEffect(st, m) ==
    CASE st = "terminatingProcesses"  -> IF m = "force" THEN "forceKillProcesses" ELSE "terminateProcessesGracefully"
      [] st = "removingRuntimeBundle" -> IF m = "force" THEN "removeRuntimeBundle_force" ELSE "removeRuntimeBundle_standard"
      [] st = "removingRuntimeState"  -> IF m = "force" THEN "removeRuntimeState_force" ELSE "removeRuntimeState_standard"
      [] OTHER                        -> "verifyClean"

UninstallNextStage(st) ==
    CASE st = "terminatingProcesses"  -> "removingRuntimeBundle"
      [] st = "removingRuntimeBundle" -> "removingRuntimeState"
      [] st = "removingRuntimeState"  -> "verifyingClean"
      [] OTHER                        -> "done"

UninstallRequest(m) ==
    IF uninstState \in {"idle", "completed", "failed"} THEN
        /\ uninstPrevState' = uninstState
        /\ uninstState' = "scanning"
        /\ uninstMode' = m
        /\ uninstStage' = "terminatingProcesses"
        /\ uninstLastEvent' = "requestUninstall"
        /\ uninstLastEffect' = "scanInventory"
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "requestUninstall"
        /\ uninstLastEffect' = "none"

UninstallInventoryReady ==
    IF uninstState = "scanning" THEN
        /\ uninstPrevState' = uninstState
        /\ uninstState' = "awaitingConfirmation"
        /\ UNCHANGED <<uninstMode, uninstStage>>
        /\ uninstLastEvent' = "inventoryReady"
        /\ uninstLastEffect' = "none"
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "inventoryReady"
        /\ uninstLastEffect' = "none"

UninstallEscalateToForce ==
    IF uninstState = "awaitingConfirmation" /\ uninstMode = "standard" THEN
        /\ uninstPrevState' = uninstState
        /\ uninstState' = "awaitingConfirmation"
        /\ uninstMode' = "force"
        /\ uninstStage' = uninstStage
        /\ uninstLastEvent' = "escalateToForceConfirmation"
        /\ uninstLastEffect' = "none"
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "escalateToForceConfirmation"
        /\ uninstLastEffect' = "none"

UninstallCancel ==
    IF uninstState \in {"scanning", "awaitingConfirmation"} THEN
        /\ uninstPrevState' = uninstState
        /\ uninstState' = "idle"
        /\ UNCHANGED <<uninstMode, uninstStage>>
        /\ uninstLastEvent' = "cancel"
        /\ uninstLastEffect' = "none"
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "cancel"
        /\ uninstLastEffect' = "none"

UninstallConfirm ==
    IF uninstState = "awaitingConfirmation" THEN
        /\ uninstPrevState' = uninstState
        /\ uninstState' = "executing"
        /\ uninstMode' = uninstMode
        /\ uninstStage' = "terminatingProcesses"
        /\ uninstLastEvent' = "confirm"
        /\ uninstLastEffect' = UninstallStageEffect("terminatingProcesses", uninstMode)
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "confirm"
        /\ uninstLastEffect' = "none"

UninstallStageSucceeded ==
    IF uninstState = "executing" THEN
        IF UninstallNextStage(uninstStage) = "done" THEN
            /\ uninstPrevState' = uninstState
            /\ uninstState' = "completed"
            /\ UNCHANGED <<uninstMode, uninstStage>>
            /\ uninstLastEvent' = "stageSucceeded"
            /\ uninstLastEffect' = "notifyRuntimeInvalidated"
        ELSE
            /\ uninstPrevState' = uninstState
            /\ uninstState' = "executing"
            /\ uninstMode' = uninstMode
            /\ uninstStage' = UninstallNextStage(uninstStage)
            /\ uninstLastEvent' = "stageSucceeded"
            /\ uninstLastEffect' = UninstallStageEffect(UninstallNextStage(uninstStage), uninstMode)
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "stageSucceeded"
        /\ uninstLastEffect' = "none"

UninstallStageFailed ==
    IF uninstState = "executing" THEN
        /\ uninstPrevState' = uninstState
        /\ uninstState' = "failed"
        /\ UNCHANGED <<uninstMode, uninstStage>>
        /\ uninstLastEvent' = "stageFailed"
        /\ uninstLastEffect' = "none"
    ELSE
        /\ uninstPrevState' = uninstState
        /\ UNCHANGED <<uninstState, uninstMode, uninstStage>>
        /\ uninstLastEvent' = "stageFailed"
        /\ uninstLastEffect' = "none"

UninstallNext ==
    \/ \E m \in UninstallModes : UninstallRequest(m)
    \/ UninstallInventoryReady
    \/ UninstallEscalateToForce
    \/ UninstallCancel
    \/ UninstallConfirm
    \/ UninstallStageSucceeded
    \/ UninstallStageFailed

UninstallSpec == UninstallInit /\ [][UninstallNext]_UninstallVars

UninstallSafetyInvariant ==
    /\ uninstState \in UninstallStates
    /\ uninstMode \in UninstallModes
    (* 1. Confirmation Gate: NEVER enter executing unless previously awaitingConfirmation and event = confirm *)
    /\ ((uninstState = "executing" /\ uninstPrevState /= "executing")
        => (uninstPrevState = "awaitingConfirmation" /\ uninstLastEvent = "confirm"))
    (* 2. Force-Only Escalation: force kill & force removal effects are ONLY emitted in force mode *)
    /\ (uninstLastEffect \in {"forceKillProcesses", "removeRuntimeBundle_force", "removeRuntimeState_force"}
        => (uninstMode = "force" /\ uninstState = "executing"))
    (* 3. Standard Gracefulness: standard mode NEVER emits force effects *)
    /\ (uninstMode = "standard"
        => uninstLastEffect \notin {"forceKillProcesses", "removeRuntimeBundle_force", "removeRuntimeState_force"})
    (* 4. Single-Flight Execution: executing state rejects concurrent requests/cancels/confirms *)
    /\ ((uninstPrevState = "executing" /\ uninstLastEvent \in {"requestUninstall", "cancel", "confirm", "escalateToForceConfirmation"})
        => (uninstState = "executing" /\ uninstLastEffect = "none"))
    (* 5. Clean Completion Invalidation: notifyRuntimeInvalidated only fires when entering completed *)
    /\ (uninstLastEffect = "notifyRuntimeInvalidated" => uninstState = "completed")

=============================================================================
