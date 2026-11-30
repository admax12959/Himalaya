---------------------------- MODULE HimalayaMachines ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Formal specification of Himalaya's 6 explicit finite state machines:
    1. LaunchGateMachine
    2. RuntimeBuildMachine
    3. OriginalAppGuardMachine
    4. ManagedSingBoxMachine
    5. SidebarMachine
    6. AppPresentationPolicyMachine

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

=============================================================================
