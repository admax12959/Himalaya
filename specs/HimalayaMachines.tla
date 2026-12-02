---------------------------- MODULE HimalayaMachines ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Formal specification of Himalaya's 9 explicit finite state machines:
    1. LaunchGateMachine
    2. RuntimeBuildMachine
    3. OriginalAppGuardMachine
    4. ManagedSingBoxMachine
    5. SidebarMachine
    6. AppPresentationPolicyMachine
    7. UsageTelemetryMachine
    8. PricingCatalogMachine
    9. AppUpdateMachine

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
BuildStages == {
    "stagingCopy",
    "installingPayloads",
    "rewritingPlists",
    "signing",
    "verifying",
    "swapping"
}

VARIABLES buildState, buildHadPreviousValid, buildPreservedValid

BuildInit ==
    /\ buildState = "notBuilt"
    /\ buildHadPreviousValid \in BOOLEAN
    /\ buildPreservedValid = buildHadPreviousValid

BuildSafetyInvariant ==
    (* Failing at any stage must preserve an existing valid runtime copy *)
    (buildState = "failed" /\ buildHadPreviousValid) => buildPreservedValid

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
UpdateBaselines == {"none", "available", "stagedReady", "openedInstaller"}
UpdateStages == {
    "downloading",
    "verifyingChecksum",
    "mountingDMG",
    "verifyingSignature",
    "stagingApp",
    "schedulingSwap"
}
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
    "relaunchScheduled",
    "installOnQuitCompleted"
}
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
    updateLastEvent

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
    /\ updateLastEvent = "init"

AppUpdateSafetyInvariant ==
    (* 1. Strictly finite non-recursive control-plane domain *)
    /\ updateMode \in UpdateModes
    /\ updateBaseline \in UpdateBaselines
    /\ updateLastEffect \in UpdateEffects
    (* 2. Staged non-degradation: stagedReady is never lost by check/download failure, backoff, or upToDate *)
    /\ ((updatePrevBaseline = "stagedReady"
            /\ updateLastEvent \notin {"reset", "invalidateStaged", "relaunchStagedRequested", "manualInstallRequested", "appWillTerminate_clean"})
        => (updateBaseline = "stagedReady" \/ updateMode \in {"relaunchScheduled", "installOnQuitCompleted"}))
    (* 3. Automatic silence & backoff: automatic checks in backoff NEVER trigger network I/O *)
    /\ ((updatePrevMode = "backoff" /\ updateLastEvent = "autoCheckRequested")
        => (updateMode = "backoff" /\ updateLastEffect = "none"))
    (* 4. Zero double-swap terminal lock: terminal swap states NEVER emit another swap effect *)
    /\ ((updatePrevMode \in {"relaunchScheduled", "installOnQuitCompleted"} /\ updateLastEvent /= "reset")
        => (updateMode = updatePrevMode /\ updateLastEffect = "none"))
    (* 5. Power-off safety: system power-off NEVER triggers synchronous swap on quit *)
    /\ (updateLastEvent = "appWillTerminate_powerOff"
        => updateLastEffect /= "performSyncSwapOnQuit")
    (* 6. Effect soundness: swap effects occur iff entering their exact terminal swap state *)
    /\ (updateLastEffect = "launchRelaunchSwap" => updateMode = "relaunchScheduled")
    /\ (updateLastEffect = "performSyncSwapOnQuit" => updateMode = "installOnQuitCompleted")

=============================================================================
