---------------------------- MODULE HimalayaMachines ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Formal specification of Himalaya's 4 explicit finite state machines:
    1. LaunchGateMachine
    2. RuntimeBuildMachine
    3. OriginalAppGuardMachine
    4. ManagedSingBoxMachine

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

VARIABLES guardState, guardSafeMode, guardKilledKinds

GuardInit ==
    /\ guardState = "disabled"
    /\ guardSafeMode = TRUE
    /\ guardKilledKinds = {}

GuardSafetyInvariant ==
    guardSafeMode =>
        /\ "himalayaRuntimeCopy" \notin guardKilledKinds
        /\ "himalayaSelf" \notin guardKilledKinds
        /\ "unrelated" \notin guardKilledKinds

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

=============================================================================
