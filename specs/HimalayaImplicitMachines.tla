---------------------------- MODULE HimalayaImplicitMachines ----------------------------
EXTENDS Naturals, Sequences, FiniteSets

(*
  Leslie Lamport TLA+ Formal Specification of Himalaya's Newly Extracted
  Implicit State Machines + Usage Total Explicit UI State Machines:

    1. HTTPTransferPhaseMachine       (Sources/HimalayaInfra/Network/ProxyAwareHTTPClient.swift)
    2. NoProxyEditorMachine           (Sources/HimalayaApp/Features/Antigravity/LaunchArgumentsSheet.swift)
    3. SmartEndpointDraftMachine      (Sources/HimalayaApp/Features/Proxy/ProxyHubExternalCard.swift)
    4. CoyoteHoverActionMachine       (Sources/HimalayaApp/Features/Proxy/ProxyAIServicesCardView.swift)
    5. SentinelSweepSleepMachine      (Sources/HimalayaApp/Features/Proxy/ProxySentinelViewModel.swift)
    6. WidthHysteresisState           (AntigravityModuleView / AntigravityNetworkCheckCard / ProxyHubExternalCard)
    7. UsagePushNavigationAndExport   (Coupled UsageNavigationMachine x UsageExportMachine temporal contract)
    8. UsageNavigationExtended        (Sources/HimalayaCore/Usage/UsageUIMachines.swift)
    9. UsageExploreGridLayoutMachine  (Sources/HimalayaCore/Usage/UsageUIMachines.swift, 820pt +-7pt)
   10. UsageCustomDateDraftMachine    (Sources/HimalayaCore/Usage/UsageUIMachines.swift)
   11. UsageDebouncedSearchMachine    (Sources/HimalayaCore/Usage/UsageUIMachines.swift, 150ms)
   12. UsageHitstopConfirmationMachine(Sources/HimalayaCore/Usage/UsageUIMachines.swift, 900ms)

  Mirrored exhaustively in Swift (forward BFS + reverse-BFS Liveness + anti-vacuity witnesses)
  by Tests/HimalayaFormalTests/ImplicitStateTLAFormalTests.swift and UsageUIFSMFormalTests.swift.

  ===========================================================================
  MAPPING TO ALL 12 FIRST-PRINCIPLES PROPERTIES
  ===========================================================================
  1. Coyote Time:
     - CoyoteHoverActionMachine: 120ms leavingGrace window keeps quick actions interactive
       on pointer glide; re-entry cancels dismiss and advances generation.
     - SentinelSweepSleepMachine: 5s wakeGrace coalesces Wi-Fi/VPN reconnect storms while
       allowing manual user overrides to escape immediately.
     - WidthHysteresisState: +-7pt deadband prevents 1px resize boundary oscillation.
     - NoProxyEditorMachine / SmartEndpointDraftMachine: 150ms / 350ms typing debounce.
  2. Hitstop:
     - UsagePushNavigationAndExport & ProxySentinelViewModel: settled confirmation badges
       hold in-place without blocking follow-up actions or shifting layout.
  3. Impact Frame:
     - Deterministic sub-250ms state transitions with zero animation/hover thrashing:
       every transition emits minimal, exact effects (never redundant timers or double draws).
  4. Perceived Latency:
     - NoProxyEditorMachine: immediate dirty indicator + synchronous flush on Save (never
       arbitrarily locking Save during the 150ms debounce window).
     - SmartEndpointDraftMachine: immediate recovery to .clean when text matches committed
       valid endpoint (zero 350ms red-error lag).
  5. Optimistic UI (Bounded & Truth-Backed):
     - NoProxyEditorMachine & SmartEndpointDraftMachine: local text editing is immediate,
       while commit/save/mode-exit stay strictly fail-closed on validation failure.
  6. Graceful Degradation:
     - WidthHysteresisState: non-positive / non-finite widths are pure no-ops; measured tiers
       degrade deterministically to .compact without oscillation.
     - SentinelSweepSleepMachine: system sleep cleanly pauses background sweeps and clears
       in-flight probing indicators rather than hanging on dead sockets.
  7. Progressive Disclosure:
     - NoProxyEditorMachine: Chips primary surface vs Raw Text disclosure with guaranteed
       synchronous flush and lossless normalization on return.
     - UsagePushNavigationAndExport: mutually exclusive sheet inspection (.session vs .request)
       reconciled deterministically on snapshot refresh.
  8. Information Scent:
     - Fail-closed validation surfaces immediate inline error state (.invalid / rawSynced
       error) without silently dropping edits or applying invalid endpoints.
  9. Liveness (<>, ~>):
     - Every transient/in-flight state (pendingStart, cancelledBeforeStart, running,
       rawPendingSync, debouncing, leavingGrace, awakeSweeping, sleeping, wakeGrace,
       exportRunning) satisfies a finite bounded ~> path to a quiescent safe state.
  10. Deadlock Freedom:
     - Every non-terminal reachable state has >= 1 progress transition (Next /= UNCHANGED).
     - Absorbing terminal transfer states (.completed, .cancelled) preserve terminal
       idempotency (zero double-resume, zero post-completion deletion).
  11. Linearizability:
     - Monotonic generation counters across NoProxyEditorMachine, SmartEndpointDraftMachine,
       CoyoteHoverActionMachine, SentinelSweepSleepMachine, and UsageExportMachine prove
       every stale async completion/timer callback is a strict zero-effect no-op.
  12. Vacuously True (Anti-False-Green):
     - Every safety implication P => Q is paired with explicit non-zero reachability and
       transition witnesses in ImplicitStateTLAFormalTests.swift; fail-closed defaults forbid
       treating unvalidated or stale state as valid or committed.
*)

GenDomain == {1, 2, 3}
NextGen(g) == IF g >= 3 THEN 1 ELSE g + 1

(***************************************************************************)
(* 1. HTTPTransferPhaseMachine                                             *)
(***************************************************************************)
HTTPPhases == {
    "pendingStart",
    "running",
    "cancelledBeforeStart",
    "completed",
    "cancelled"
}
HTTPTerminalPhases == {"completed", "cancelled"}
HTTPResponseDecisions == {"allow", "shortCircuitSuccess", "reject"}

VARIABLES
    httpPhase,
    httpStarted,
    httpResumeCount,
    httpCleanupCount,
    httpFinalizeCount,
    httpDeletedAfterFinalize,
    httpLastEvent,
    httpLastEffect

HTTPVars == <<
    httpPhase,
    httpStarted,
    httpResumeCount,
    httpCleanupCount,
    httpFinalizeCount,
    httpDeletedAfterFinalize,
    httpLastEvent,
    httpLastEffect
>>

HTTPInit ==
    /\ httpPhase = "pendingStart"
    /\ httpStarted = FALSE
    /\ httpResumeCount = 0
    /\ httpCleanupCount = 0
    /\ httpFinalizeCount = 0
    /\ httpDeletedAfterFinalize = FALSE
    /\ httpLastEvent = "init"
    /\ httpLastEffect = "none"

HTTPStart ==
    IF httpPhase = "pendingStart" THEN
        /\ httpPhase' = "running"
        /\ httpStarted' = TRUE
        /\ UNCHANGED <<httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "start"
        /\ httpLastEffect' = "resumeTask"
    ELSE IF httpPhase = "cancelledBeforeStart" THEN
        /\ httpPhase' = "cancelled"
        /\ httpStarted' = TRUE
        /\ httpResumeCount' = httpResumeCount + 1
        (* Crucial: NO second cleanupResources because cancel already cleaned up handle & partial file! *)
        /\ UNCHANGED <<httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "start"
        /\ httpLastEffect' = "resumeCancelled"
    ELSE
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "start"
        /\ httpLastEffect' = "none"

HTTPCancel ==
    IF httpPhase = "pendingStart" THEN
        /\ httpPhase' = "cancelledBeforeStart"
        /\ httpCleanupCount' = httpCleanupCount + 1
        /\ UNCHANGED <<httpStarted, httpResumeCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "cancel"
        /\ httpLastEffect' = "cleanupResources"
    ELSE IF httpPhase = "running" THEN
        /\ httpPhase' = "cancelled"
        /\ httpResumeCount' = httpResumeCount + 1
        /\ httpCleanupCount' = httpCleanupCount + 1
        /\ UNCHANGED <<httpStarted, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "cancel"
        /\ httpLastEffect' = "cancelTask_cleanup_resumeCancelled"
    ELSE
        (* .cancelledBeforeStart, .completed, .cancelled: strict no-op; NEVER deletes finalized file! *)
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "cancel"
        /\ httpLastEffect' = "none"

HTTPRedirect(allowed) ==
    IF httpPhase = "running" /\ allowed THEN
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "redirect_allow"
        /\ httpLastEffect' = "allowRedirect"
    ELSE IF httpPhase = "running" /\ ~allowed THEN
        /\ httpPhase' = "cancelled"
        /\ httpResumeCount' = httpResumeCount + 1
        /\ httpCleanupCount' = httpCleanupCount + 1
        /\ UNCHANGED <<httpStarted, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "redirect_reject"
        /\ httpLastEffect' = "denyRedirect_cancelTask_cleanup_resumeFailure"
    ELSE
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = IF allowed THEN "redirect_allow" ELSE "redirect_reject"
        /\ httpLastEffect' = "denyRedirect"

HTTPReceiveResponse(decision) ==
    IF httpPhase = "running" THEN
        IF decision = "allow" THEN
            /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
            /\ httpLastEvent' = "receiveResponse_allow"
            /\ httpLastEffect' = "allowResponseDisposition"
        ELSE IF decision = "shortCircuitSuccess" THEN
            /\ httpPhase' = "completed"
            /\ httpResumeCount' = httpResumeCount + 1
            /\ httpFinalizeCount' = httpFinalizeCount + 1
            /\ UNCHANGED <<httpStarted, httpCleanupCount, httpDeletedAfterFinalize>>
            /\ httpLastEvent' = "receiveResponse_shortCircuit"
            /\ httpLastEffect' = "cancelDisposition_finalize_resumeSuccess"
        ELSE
            /\ httpPhase' = "cancelled"
            /\ httpResumeCount' = httpResumeCount + 1
            /\ httpCleanupCount' = httpCleanupCount + 1
            /\ UNCHANGED <<httpStarted, httpFinalizeCount, httpDeletedAfterFinalize>>
            /\ httpLastEvent' = "receiveResponse_reject"
            /\ httpLastEffect' = "cancelDisposition_cleanup_resumeFailure"
    ELSE
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "receiveResponse_nonRunning"
        /\ httpLastEffect' = "cancelResponseDisposition"

HTTPReceiveData(accepted) ==
    IF httpPhase = "running" /\ ~accepted THEN
        /\ httpPhase' = "cancelled"
        /\ httpResumeCount' = httpResumeCount + 1
        /\ httpCleanupCount' = httpCleanupCount + 1
        /\ UNCHANGED <<httpStarted, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = "receiveData_reject"
        /\ httpLastEffect' = "cancelTask_cleanup_resumeFailure"
    ELSE
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = IF accepted THEN "receiveData_accept" ELSE "receiveData_reject"
        /\ httpLastEffect' = "none"

HTTPComplete(succeeded) ==
    IF httpPhase = "running" THEN
        IF succeeded THEN
            /\ httpPhase' = "completed"
            /\ httpResumeCount' = httpResumeCount + 1
            /\ httpFinalizeCount' = httpFinalizeCount + 1
            /\ UNCHANGED <<httpStarted, httpCleanupCount, httpDeletedAfterFinalize>>
            /\ httpLastEvent' = "complete_success"
            /\ httpLastEffect' = "finalize_resumeSuccess"
        ELSE
            /\ httpPhase' = "cancelled"
            /\ httpResumeCount' = httpResumeCount + 1
            /\ httpCleanupCount' = httpCleanupCount + 1
            /\ UNCHANGED <<httpStarted, httpFinalizeCount, httpDeletedAfterFinalize>>
            /\ httpLastEvent' = "complete_failure"
            /\ httpLastEffect' = "cleanup_resumeFailure"
    ELSE
        /\ UNCHANGED <<httpPhase, httpStarted, httpResumeCount, httpCleanupCount, httpFinalizeCount, httpDeletedAfterFinalize>>
        /\ httpLastEvent' = IF succeeded THEN "complete_success" ELSE "complete_failure"
        /\ httpLastEffect' = "none"

HTTPNext ==
    \/ HTTPStart
    \/ HTTPCancel
    \/ \E ok \in BOOLEAN : HTTPRedirect(ok)
    \/ \E d \in HTTPResponseDecisions : HTTPReceiveResponse(d)
    \/ \E ok \in BOOLEAN : HTTPReceiveData(ok)
    \/ \E ok \in BOOLEAN : HTTPComplete(ok)

HTTPSpec ==
    HTTPInit
    /\ [][HTTPNext]_HTTPVars
    /\ WF_HTTPVars(HTTPStart)
    /\ WF_HTTPVars(HTTPComplete(TRUE) \/ HTTPComplete(FALSE) \/ HTTPCancel)

HTTPTypeInvariant ==
    /\ httpPhase \in HTTPPhases
    /\ httpStarted \in BOOLEAN
    /\ httpResumeCount \in 0..1
    /\ httpCleanupCount \in 0..1
    /\ httpFinalizeCount \in 0..1
    /\ httpDeletedAfterFinalize \in BOOLEAN

HTTPSafetyInvariant ==
    /\ HTTPTypeInvariant
    (* 1. Exactly-once continuation resume: NEVER > 1; ALWAYS = 1 in terminal states; 0 before terminal *)
    /\ (httpPhase \in HTTPTerminalPhases <=> httpResumeCount = 1)
    /\ (httpPhase \notin HTTPTerminalPhases => httpResumeCount = 0)
    (* 2. Zero leaked FileHandle & zero double-cleanup: cleanup + finalize <= 1, and = 1 once cleaned/terminal *)
    /\ (httpCleanupCount + httpFinalizeCount <= 1)
    /\ (httpPhase = "completed" => (httpFinalizeCount = 1 /\ httpCleanupCount = 0))
    /\ (httpPhase \in {"cancelledBeforeStart", "cancelled"} => (httpCleanupCount = 1 /\ httpFinalizeCount = 0))
    (* 3. Zero post-completion file deletion *)
    /\ (~httpDeletedAfterFinalize)
    (* 4. Redirects NEVER allowed outside running *)
    /\ (httpLastEffect = "allowRedirect" => httpPhase = "running")

HTTPLiveness ==
    /\ (httpPhase = "pendingStart" ~> httpPhase \in HTTPTerminalPhases)
    /\ (httpPhase = "cancelledBeforeStart" ~> httpPhase = "cancelled")
    /\ (httpPhase = "running" ~> httpPhase \in HTTPTerminalPhases)

(***************************************************************************)
(* 2. NoProxyEditorMachine                                                 *)
(***************************************************************************)
NoProxyStates == {"chips", "rawSynced", "rawPendingSync"}

VARIABLES
    npState,
    npActiveGen,
    npNextGen,
    npUnsyncedEdit,
    npSavedWithUnsyncedEdit,
    npSavedWithBlockingError,
    npLastEffect,
    npPrevState,
    npPrevGen,
    npLastEvent

NoProxyVars == <<
    npState,
    npActiveGen,
    npNextGen,
    npUnsyncedEdit,
    npSavedWithUnsyncedEdit,
    npSavedWithBlockingError,
    npLastEffect,
    npPrevState,
    npPrevGen,
    npLastEvent
>>

NoProxyInit ==
    /\ npState = "chips"
    /\ npActiveGen = 0
    /\ npNextGen = 1
    /\ npUnsyncedEdit = FALSE
    /\ npSavedWithUnsyncedEdit = FALSE
    /\ npSavedWithBlockingError = FALSE
    /\ npLastEffect = "none"
    /\ npPrevState = "chips"
    /\ npPrevGen = 0
    /\ npLastEvent = "init"

RecordNPPrev ==
    /\ npPrevState' = npState
    /\ npPrevGen' = npActiveGen

NPEnterRaw ==
    /\ RecordNPPrev
    /\ IF npState = "chips" THEN
           /\ npState' = "rawSynced"
           /\ npActiveGen' = 0
           /\ npNextGen' = npNextGen
           /\ npUnsyncedEdit' = FALSE
           /\ npLastEffect' = "syncRawFromDraft"
       ELSE
           /\ UNCHANGED <<npState, npActiveGen, npNextGen, npUnsyncedEdit>>
           /\ npLastEffect' = "none"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>
    /\ npLastEvent' = "enterRawMode"

NPRawTextEdited ==
    /\ RecordNPPrev
    /\ IF npState \in {"rawSynced", "rawPendingSync"} THEN
           /\ npState' = "rawPendingSync"
           /\ npActiveGen' = npNextGen
           /\ npNextGen' = NextGen(npNextGen)
           /\ npUnsyncedEdit' = TRUE
           /\ npLastEffect' = "cancelAndScheduleDebounce"
       ELSE
           /\ UNCHANGED <<npState, npActiveGen, npNextGen, npUnsyncedEdit>>
           /\ npLastEffect' = "none"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>
    /\ npLastEvent' = "rawTextEdited"

NPDebounceFired(g) ==
    /\ RecordNPPrev
    /\ IF npState = "rawPendingSync" /\ g = npActiveGen THEN
           /\ npState' = "rawSynced"
           /\ npActiveGen' = 0
           /\ npNextGen' = npNextGen
           /\ npUnsyncedEdit' = FALSE
           /\ npLastEffect' = "flushRawToDraftAndCompile"
           /\ npLastEvent' = "debounceFired_current"
       ELSE
           /\ UNCHANGED <<npState, npActiveGen, npNextGen, npUnsyncedEdit>>
           /\ npLastEffect' = "none"
           /\ npLastEvent' = "debounceFired_stale"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>

NPFlushRequested ==
    /\ RecordNPPrev
    /\ IF npState = "rawPendingSync" THEN
           /\ npState' = "rawSynced"
           /\ npActiveGen' = 0
           /\ npNextGen' = npNextGen
           /\ npUnsyncedEdit' = FALSE
           /\ npLastEffect' = "cancelAndFlush"
       ELSE
           /\ UNCHANGED <<npState, npActiveGen, npNextGen, npUnsyncedEdit>>
           /\ npLastEffect' = "none"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>
    /\ npLastEvent' = "flushRequested"

NPExitRawMode(hasBlockingError) ==
    /\ RecordNPPrev
    /\ IF npState = "rawPendingSync" THEN
           IF ~hasBlockingError THEN
               /\ npState' = "chips"
               /\ npActiveGen' = 0
               /\ npNextGen' = npNextGen
               /\ npUnsyncedEdit' = FALSE
               /\ npLastEffect' = "cancelFlushAndNormalizeToChips"
           ELSE
               /\ npState' = "rawSynced"
               /\ npActiveGen' = 0
               /\ npNextGen' = npNextGen
               /\ npUnsyncedEdit' = FALSE
               /\ npLastEffect' = "cancelAndFlush"
       ELSE IF npState = "rawSynced" /\ ~hasBlockingError THEN
           /\ npState' = "chips"
           /\ npActiveGen' = 0
           /\ npNextGen' = npNextGen
           /\ npUnsyncedEdit' = FALSE
           /\ npLastEffect' = "cancelAndNormalizeToChips"
       ELSE
           /\ UNCHANGED <<npState, npActiveGen, npNextGen, npUnsyncedEdit>>
           /\ npLastEffect' = "none"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>
    /\ npLastEvent' = IF hasBlockingError THEN "exitRaw_blocked" ELSE "exitRaw_valid"

NPSaveRequested(hasBlockingError) ==
    /\ RecordNPPrev
    /\ IF npState = "rawPendingSync" THEN
           /\ npState' = "rawSynced"
           /\ npActiveGen' = 0
           /\ npNextGen' = npNextGen
           /\ npUnsyncedEdit' = FALSE
           /\ npLastEffect' = IF ~hasBlockingError THEN "cancelFlushAndProceedSave" ELSE "cancelAndFlush"
       ELSE
           /\ UNCHANGED <<npState, npActiveGen, npNextGen, npUnsyncedEdit>>
           /\ npLastEffect' = IF ~hasBlockingError THEN "proceedSave" ELSE "none"
    /\ npSavedWithUnsyncedEdit' = npSavedWithUnsyncedEdit
    /\ npSavedWithBlockingError' = npSavedWithBlockingError
    /\ npLastEvent' = IF hasBlockingError THEN "save_blocked" ELSE "save_valid"

NPResetToDefaults ==
    /\ RecordNPPrev
    /\ npState' = "chips"
    /\ npActiveGen' = 0
    /\ npNextGen' = npNextGen
    /\ npUnsyncedEdit' = FALSE
    /\ npLastEffect' = "cancelAndSyncRawFromDraft"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>
    /\ npLastEvent' = "resetToDefaults"

NPDisappear ==
    /\ RecordNPPrev
    /\ npState' = IF npState = "rawPendingSync" THEN "rawSynced" ELSE npState
    /\ npActiveGen' = 0
    /\ npNextGen' = npNextGen
    /\ npUnsyncedEdit' = FALSE
    /\ npLastEffect' = "cancelDebounce"
    /\ UNCHANGED <<npSavedWithUnsyncedEdit, npSavedWithBlockingError>>
    /\ npLastEvent' = "disappear"

NoProxyNext ==
    \/ NPEnterRaw
    \/ NPRawTextEdited
    \/ \E g \in GenDomain : NPDebounceFired(g)
    \/ NPFlushRequested
    \/ \E err \in BOOLEAN : NPExitRawMode(err)
    \/ \E err \in BOOLEAN : NPSaveRequested(err)
    \/ NPResetToDefaults
    \/ NPDisappear

NoProxySpec ==
    NoProxyInit
    /\ [][NoProxyNext]_NoProxyVars
    /\ WF_NoProxyVars(\E g \in GenDomain : NPDebounceFired(g))
    /\ WF_NoProxyVars(NPFlushRequested \/ NPDisappear)

NoProxyTypeInvariant ==
    /\ npState \in NoProxyStates
    /\ npActiveGen \in ({0} \cup GenDomain)
    /\ npNextGen \in GenDomain
    /\ npUnsyncedEdit \in BOOLEAN

NoProxySafetyInvariant ==
    /\ NoProxyTypeInvariant
    (* 1. Structural activeGen / pending-edit equivalence *)
    /\ ((npState = "rawPendingSync") <=> (npActiveGen \in GenDomain))
    /\ ((npState = "rawPendingSync") <=> npUnsyncedEdit)
    (* 2. Zero lost edits on Save or Mode-Switch: NEVER proceedSave or chips with unsynced edit *)
    /\ (npLastEffect \in {"proceedSave", "cancelFlushAndProceedSave"} => ~npUnsyncedEdit)
    /\ (npState = "chips" => ~npUnsyncedEdit)
    (* 3. Fail-closed save & mode-switch validation *)
    /\ (npLastEvent = "save_blocked" => npLastEffect \notin {"proceedSave", "cancelFlushAndProceedSave"})
    /\ (npLastEvent = "exitRaw_blocked" => npState /= "chips")
    (* 4. Monotonic generation immunity: stale debounce NEVER mutates state or emits effects *)
    /\ (npLastEvent = "debounceFired_stale"
        => (npState = npPrevState /\ npActiveGen = npPrevGen /\ npLastEffect = "none"))

NoProxyLiveness ==
    (npState = "rawPendingSync") ~> (npState \in {"rawSynced", "chips"})

(***************************************************************************)
(* 3. SmartEndpointDraftMachine                                            *)
(***************************************************************************)
SmartStates == {"clean", "debouncing", "invalid", "committed"}

VARIABLES
    seState,
    seActiveGen,
    seNextGen,
    seLastEffect,
    sePrevState,
    sePrevGen,
    seLastEvent

SmartVars == <<seState, seActiveGen, seNextGen, seLastEffect, sePrevState, sePrevGen, seLastEvent>>

SmartInit ==
    /\ seState = "clean"
    /\ seActiveGen = 0
    /\ seNextGen = 1
    /\ seLastEffect = "none"
    /\ sePrevState = "clean"
    /\ sePrevGen = 0
    /\ seLastEvent = "init"

RecordSEPrev ==
    /\ sePrevState' = seState
    /\ sePrevGen' = seActiveGen

SETextEdited(matchesCommitted) ==
    /\ RecordSEPrev
    /\ IF matchesCommitted THEN
           /\ seState' = "clean"
           /\ seActiveGen' = 0
           /\ seNextGen' = seNextGen
           /\ seLastEffect' = IF seState = "debouncing" THEN "cancelDebounce" ELSE "none"
           /\ seLastEvent' = "textEdited_matchesCommitted"
       ELSE
           /\ seState' = "debouncing"
           /\ seActiveGen' = seNextGen
           /\ seNextGen' = NextGen(seNextGen)
           /\ seLastEffect' = "cancelAndScheduleDebounce"
           /\ seLastEvent' = "textEdited_dirty"

SEDebounceFired(g, isValid) ==
    /\ RecordSEPrev
    /\ IF seState = "debouncing" /\ g = seActiveGen THEN
           IF isValid THEN
               /\ seState' = "committed"
               /\ seActiveGen' = 0
               /\ seNextGen' = seNextGen
               /\ seLastEffect' = "commitEndpoint_noProbe"
               /\ seLastEvent' = "debounceFired_valid"
           ELSE
               /\ seState' = "invalid"
               /\ seActiveGen' = 0
               /\ seNextGen' = seNextGen
               /\ seLastEffect' = "reportInvalid"
               /\ seLastEvent' = "debounceFired_invalid"
       ELSE
           /\ UNCHANGED <<seState, seActiveGen, seNextGen>>
           /\ seLastEffect' = "none"
           /\ seLastEvent' = "debounceFired_stale"

SESubmit(isValid) ==
    /\ RecordSEPrev
    /\ seState' = IF isValid THEN "committed" ELSE "invalid"
    /\ seActiveGen' = 0
    /\ seNextGen' = seNextGen
    /\ seLastEffect' = IF isValid THEN "cancelAndCommit_withProbe" ELSE "cancelAndReportInvalid"
    /\ seLastEvent' = IF isValid THEN "submit_valid" ELSE "submit_invalid"

SEValidationPulse(isExternal, isValid) ==
    /\ RecordSEPrev
    /\ IF ~isExternal THEN
           /\ seState' = "clean"
           /\ seActiveGen' = 0
           /\ seNextGen' = seNextGen
           /\ seLastEffect' = IF seState = "debouncing" THEN "cancelDebounce" ELSE "none"
           /\ seLastEvent' = "validationPulse_direct"
       ELSE IF isValid THEN
           /\ seState' = "committed"
           /\ seActiveGen' = 0
           /\ seNextGen' = seNextGen
           /\ seLastEffect' = "cancelAndCommit_noProbe"
           /\ seLastEvent' = "validationPulse_valid"
       ELSE
           /\ seState' = "invalid"
           /\ seActiveGen' = 0
           /\ seNextGen' = seNextGen
           /\ seLastEffect' = "cancelAndReportInvalid"
           /\ seLastEvent' = "validationPulse_invalid"

SEClearToClean(ev) ==
    /\ RecordSEPrev
    /\ seState' = "clean"
    /\ seActiveGen' = 0
    /\ seNextGen' = seNextGen
    /\ seLastEffect' = IF seState = "debouncing" THEN "cancelDebounce" ELSE "none"
    /\ seLastEvent' = ev

SmartNext ==
    \/ \E m \in BOOLEAN : SETextEdited(m)
    \/ \E g \in GenDomain, v \in BOOLEAN : SEDebounceFired(g, v)
    \/ \E v \in BOOLEAN : SESubmit(v)
    \/ \E ext \in BOOLEAN, v \in BOOLEAN : SEValidationPulse(ext, v)
    \/ SEClearToClean("channelSelected")
    \/ SEClearToClean("routingModeChanged")
    \/ SEClearToClean("disappear")

SmartSpec ==
    SmartInit
    /\ [][SmartNext]_SmartVars
    /\ WF_SmartVars(\E g \in GenDomain, v \in BOOLEAN : SEDebounceFired(g, v))
    /\ WF_SmartVars(SEClearToClean("disappear"))

SmartTypeInvariant ==
    /\ seState \in SmartStates
    /\ seActiveGen \in ({0} \cup GenDomain)
    /\ seNextGen \in GenDomain

SmartSafetyInvariant ==
    /\ SmartTypeInvariant
    (* 1. Structural activeGen consistency *)
    /\ ((seState = "debouncing") <=> (seActiveGen \in GenDomain))
    (* 2. Fail-closed validation: commitEndpoint ONLY when entering committed *)
    /\ (seLastEffect \in {"commitEndpoint_noProbe", "cancelAndCommit_noProbe", "cancelAndCommit_withProbe"}
        => seState = "committed")
    /\ (seState = "invalid"
        => seLastEffect \notin {"commitEndpoint_noProbe", "cancelAndCommit_noProbe", "cancelAndCommit_withProbe"})
    (* 3. Monotonic generation immunity: stale debounce NEVER mutates state or emits effects *)
    /\ (seLastEvent = "debounceFired_stale"
        => (seState = sePrevState /\ seActiveGen = sePrevGen /\ seLastEffect = "none"))
    (* 4. Zero stuck invalid state on channel select / routing switch / matching committed text *)
    /\ (seLastEvent \in {"channelSelected", "routingModeChanged", "disappear", "textEdited_matchesCommitted"}
        => seState = "clean")

SmartLiveness ==
    /\ (seState = "debouncing") ~> (seState \in {"committed", "invalid", "clean"})
    /\ (seState = "invalid") ~> (seState \in {"clean", "committed"})

(***************************************************************************)
(* 4. CoyoteHoverActionMachine                                             *)
(***************************************************************************)
CoyoteStates == {"hidden", "visibleHovered", "leavingGrace"}

VARIABLES
    chState,
    chActiveGen,
    chNextGen,
    chLastEffect,
    chPrevState,
    chPrevGen,
    chLastEvent

CoyoteVars == <<chState, chActiveGen, chNextGen, chLastEffect, chPrevState, chPrevGen, chLastEvent>>

CoyoteInit ==
    /\ chState = "hidden"
    /\ chActiveGen = 0
    /\ chNextGen = 1
    /\ chLastEffect = "none"
    /\ chPrevState = "hidden"
    /\ chPrevGen = 0
    /\ chLastEvent = "init"

RecordCHPrev ==
    /\ chPrevState' = chState
    /\ chPrevGen' = chActiveGen

CHHoverEntered ==
    /\ RecordCHPrev
    /\ IF chState = "hidden" THEN
           /\ chState' = "visibleHovered"
           /\ chActiveGen' = chNextGen
           /\ chNextGen' = NextGen(chNextGen)
           /\ chLastEffect' = "none"
       ELSE IF chState = "leavingGrace" THEN
           /\ chState' = "visibleHovered"
           /\ chActiveGen' = chNextGen
           /\ chNextGen' = NextGen(chNextGen)
           /\ chLastEffect' = "cancelGraceTimer"
       ELSE
           /\ UNCHANGED <<chState, chActiveGen, chNextGen>>
           /\ chLastEffect' = "none"
    /\ chLastEvent' = "hoverEntered"

CHHoverExited ==
    /\ RecordCHPrev
    /\ IF chState = "visibleHovered" THEN
           /\ chState' = "leavingGrace"
           /\ chActiveGen' = chActiveGen
           /\ chNextGen' = chNextGen
           /\ chLastEffect' = "scheduleGraceTimer_120ms"
       ELSE
           /\ UNCHANGED <<chState, chActiveGen, chNextGen>>
           /\ chLastEffect' = "none"
    /\ chLastEvent' = "hoverExited"

CHGraceExpired(g) ==
    /\ RecordCHPrev
    /\ IF chState = "leavingGrace" /\ g = chActiveGen THEN
           /\ chState' = "hidden"
           /\ chActiveGen' = 0
           /\ chNextGen' = chNextGen
           /\ chLastEffect' = "none"
           /\ chLastEvent' = "graceExpired_current"
       ELSE
           /\ UNCHANGED <<chState, chActiveGen, chNextGen>>
           /\ chLastEffect' = "none"
           /\ chLastEvent' = "graceExpired_stale"

CHDisappear ==
    /\ RecordCHPrev
    /\ chState' = "hidden"
    /\ chActiveGen' = 0
    /\ chNextGen' = chNextGen
    /\ chLastEffect' = IF chState = "hidden" THEN "none" ELSE "cancelGraceTimer"
    /\ chLastEvent' = "disappear"

CoyoteNext ==
    \/ CHHoverEntered
    \/ CHHoverExited
    \/ \E g \in GenDomain : CHGraceExpired(g)
    \/ CHDisappear

CoyoteSpec ==
    CoyoteInit
    /\ [][CoyoteNext]_CoyoteVars
    /\ WF_CoyoteVars(\E g \in GenDomain : CHGraceExpired(g))
    /\ WF_CoyoteVars(CHDisappear)

CoyoteTypeInvariant ==
    /\ chState \in CoyoteStates
    /\ chActiveGen \in ({0} \cup GenDomain)
    /\ chNextGen \in GenDomain

CoyoteSafetyInvariant ==
    /\ CoyoteTypeInvariant
    (* 1. Structural activeGen consistency *)
    /\ ((chState = "hidden") <=> (chActiveGen = 0))
    (* 2. Coyote Time: hoverExited from visibleHovered ALWAYS enters leavingGrace + 120ms timer *)
    /\ ((chPrevState = "visibleHovered" /\ chLastEvent = "hoverExited")
        => (chState = "leavingGrace" /\ chLastEffect = "scheduleGraceTimer_120ms"))
    (* 3. Zero spurious grace timer when already hidden *)
    /\ ((chPrevState = "hidden" /\ chLastEvent = "hoverExited")
        => (chState = "hidden" /\ chLastEffect = "none"))
    (* 4. Stale grace timer immunity *)
    /\ (chLastEvent = "graceExpired_stale"
        => (chState = chPrevState /\ chActiveGen = chPrevGen /\ chLastEffect = "none"))
    (* 5. Disappear ALWAYS guarantees hidden *)
    /\ (chLastEvent = "disappear" => chState = "hidden")

CoyoteLiveness ==
    /\ (chState = "leavingGrace") ~> (chState \in {"hidden", "visibleHovered"})
    /\ (chState \in {"visibleHovered", "leavingGrace"}) ~> (chState = "hidden")

(***************************************************************************)
(* 5. SentinelSweepSleepMachine                                            *)
(***************************************************************************)
SentinelStates == {"awakeIdle", "awakeSweeping", "sleeping", "wakeGrace"}
SweepTriggers == {"manual", "scheduled", "networkChange"}

VARIABLES
    ssState,
    ssActiveGen,
    ssNextGen,
    ssProbingActive,
    ssLastEffect,
    ssPrevState,
    ssPrevGen,
    ssLastEvent

SentinelVars == <<
    ssState,
    ssActiveGen,
    ssNextGen,
    ssProbingActive,
    ssLastEffect,
    ssPrevState,
    ssPrevGen,
    ssLastEvent
>>

SentinelInit ==
    /\ ssState = "awakeIdle"
    /\ ssActiveGen = 0
    /\ ssNextGen = 1
    /\ ssProbingActive = FALSE
    /\ ssLastEffect = "none"
    /\ ssPrevState = "awakeIdle"
    /\ ssPrevGen = 0
    /\ ssLastEvent = "init"

RecordSSPrev ==
    /\ ssPrevState' = ssState
    /\ ssPrevGen' = ssActiveGen

SSRequestSweep(trig) ==
    /\ RecordSSPrev
    /\ IF ssState = "awakeIdle" THEN
           /\ ssState' = "awakeSweeping"
           /\ ssActiveGen' = ssNextGen
           /\ ssNextGen' = NextGen(ssNextGen)
           /\ ssProbingActive' = TRUE
           /\ ssLastEffect' = "startSweep"
       ELSE IF ssState = "awakeSweeping" THEN
           /\ ssState' = "awakeSweeping"
           /\ ssActiveGen' = ssNextGen
           /\ ssNextGen' = NextGen(ssNextGen)
           /\ ssProbingActive' = TRUE
           /\ ssLastEffect' = "cancelAndStartSweep"
       ELSE IF ssState = "wakeGrace" /\ trig = "manual" THEN
           /\ ssState' = "awakeSweeping"
           /\ ssActiveGen' = ssNextGen
           /\ ssNextGen' = NextGen(ssNextGen)
           /\ ssProbingActive' = TRUE
           /\ ssLastEffect' = "cancelWakeGraceAndStartSweep"
       ELSE
           (* sleeping OR background trigger during wakeGrace: suppressed *)
           /\ UNCHANGED <<ssState, ssActiveGen, ssNextGen, ssProbingActive>>
           /\ ssLastEffect' = "none"
    /\ ssLastEvent' = IF trig = "manual" THEN "requestSweep_manual" ELSE "requestSweep_background"

SSSweepSettled(g, ok) ==
    /\ RecordSSPrev
    /\ IF ssState = "awakeSweeping" /\ g = ssActiveGen THEN
           /\ ssState' = "awakeIdle"
           /\ ssActiveGen' = 0
           /\ ssNextGen' = ssNextGen
           /\ ssProbingActive' = FALSE
           /\ ssLastEffect' = "none"
           /\ ssLastEvent' = IF ok THEN "sweepCompleted_current" ELSE "sweepFailed_current"
       ELSE
           /\ UNCHANGED <<ssState, ssActiveGen, ssNextGen, ssProbingActive>>
           /\ ssLastEffect' = "none"
           /\ ssLastEvent' = "sweepSettled_stale"

SSCancelSweep ==
    /\ RecordSSPrev
    /\ IF ssState = "awakeSweeping" THEN
           /\ ssState' = "awakeIdle"
           /\ ssActiveGen' = 0
           /\ ssNextGen' = ssNextGen
           /\ ssProbingActive' = FALSE
           /\ ssLastEffect' = "cancelActiveSweepAndProbes"
       ELSE IF ssState \in {"sleeping", "wakeGrace"} THEN
           /\ UNCHANGED <<ssState, ssActiveGen, ssNextGen>>
           /\ ssProbingActive' = FALSE
           /\ ssLastEffect' = "cancelActiveSweepAndProbes"
       ELSE
           /\ UNCHANGED <<ssState, ssActiveGen, ssNextGen, ssProbingActive>>
           /\ ssLastEffect' = "none"
    /\ ssLastEvent' = "cancelSweep"

SSSystemWillSleep ==
    /\ RecordSSPrev
    /\ IF ssState = "sleeping" THEN
           /\ UNCHANGED <<ssState, ssActiveGen, ssNextGen, ssProbingActive>>
           /\ ssLastEffect' = "none"
       ELSE
           /\ ssState' = "sleeping"
           /\ ssActiveGen' = 0
           /\ ssNextGen' = ssNextGen
           /\ ssProbingActive' = FALSE
           /\ ssLastEffect' = "cancelAllAndNotifySleep"
    /\ ssLastEvent' = "systemWillSleep"

SSSystemDidWake ==
    /\ RecordSSPrev
    /\ ssState' = "wakeGrace"
    /\ ssActiveGen' = ssNextGen
    /\ ssNextGen' = NextGen(ssNextGen)
    /\ ssProbingActive' = FALSE
    /\ ssLastEffect' = "scheduleWakeGraceAndNotifyWake"
    /\ ssLastEvent' = "systemDidWake"

SSWakeGraceExpired(g) ==
    /\ RecordSSPrev
    /\ IF ssState = "wakeGrace" /\ g = ssActiveGen THEN
           /\ ssState' = "awakeSweeping"
           /\ ssActiveGen' = ssNextGen
           /\ ssNextGen' = NextGen(ssNextGen)
           /\ ssProbingActive' = TRUE
           /\ ssLastEffect' = "notifyGraceExpiredAndStartSweep"
           /\ ssLastEvent' = "wakeGraceExpired_current"
       ELSE
           /\ UNCHANGED <<ssState, ssActiveGen, ssNextGen, ssProbingActive>>
           /\ ssLastEffect' = "none"
           /\ ssLastEvent' = "wakeGraceExpired_stale"

SSShutdown ==
    /\ RecordSSPrev
    /\ ssState' = "awakeIdle"
    /\ ssActiveGen' = 0
    /\ ssNextGen' = ssNextGen
    /\ ssProbingActive' = FALSE
    /\ ssLastEffect' = "cancelAll"
    /\ ssLastEvent' = "shutdown"

SentinelNext ==
    \/ \E t \in SweepTriggers : SSRequestSweep(t)
    \/ \E g \in GenDomain, ok \in BOOLEAN : SSSweepSettled(g, ok)
    \/ SSCancelSweep
    \/ SSSystemWillSleep
    \/ SSSystemDidWake
    \/ \E g \in GenDomain : SSWakeGraceExpired(g)
    \/ SSShutdown

SentinelSpec ==
    SentinelInit
    /\ [][SentinelNext]_SentinelVars
    /\ WF_SentinelVars(\E g \in GenDomain : SSSweepSettled(g, TRUE) \/ SSSweepSettled(g, FALSE))
    /\ WF_SentinelVars(\E g \in GenDomain : SSWakeGraceExpired(g))
    /\ WF_SentinelVars(SSSystemDidWake \/ SSShutdown)

SentinelTypeInvariant ==
    /\ ssState \in SentinelStates
    /\ ssActiveGen \in ({0} \cup GenDomain)
    /\ ssNextGen \in GenDomain
    /\ ssProbingActive \in BOOLEAN

SentinelSafetyInvariant ==
    /\ SentinelTypeInvariant
    (* 1. Structural activeGen consistency *)
    /\ ((ssState \in {"awakeSweeping", "wakeGrace"}) <=> (ssActiveGen \in GenDomain))
    (* 2. Sleep silence & probing cleanup: NEVER probing or starting sweeps while sleeping *)
    /\ (ssState = "sleeping" => (~ssProbingActive /\ ssLastEffect \notin {"startSweep", "cancelAndStartSweep", "cancelWakeGraceAndStartSweep", "notifyGraceExpiredAndStartSweep"}))
    (* 3. Wake-grace Coyote coalescing: background triggers in wakeGrace NEVER start overlapping sweeps *)
    /\ ((ssPrevState = "wakeGrace" /\ ssLastEvent = "requestSweep_background")
        => (ssState = "wakeGrace" /\ ssActiveGen = ssPrevGen /\ ssLastEffect = "none"))
    (* 4. Linearizability: stale sweep or wake-grace callbacks NEVER mutate state *)
    /\ (ssLastEvent \in {"sweepSettled_stale", "wakeGraceExpired_stale"}
        => (ssState = ssPrevState /\ ssActiveGen = ssPrevGen /\ ssLastEffect = "none"))
    (* 5. Every sweep start implies awakeSweeping with active probing *)
    /\ (ssLastEffect \in {"startSweep", "cancelAndStartSweep", "cancelWakeGraceAndStartSweep", "notifyGraceExpiredAndStartSweep"}
        => (ssState = "awakeSweeping" /\ ssProbingActive))

SentinelLiveness ==
    /\ (ssState = "awakeSweeping") ~> (ssState = "awakeIdle")
    /\ (ssState = "wakeGrace") ~> (ssState \in {"awakeSweeping", "sleeping", "awakeIdle"})
    /\ (ssState = "sleeping") ~> (ssState = "awakeIdle")

(***************************************************************************)
(* 6. WidthHysteresisState                                                 *)
(***************************************************************************)
WidthStates == {"unmeasured", "compact", "regular"}
WidthZones == {
    "invalid",
    "belowCompact",
    "deadbandBelow",
    "deadbandAtOrAbove",
    "atOrAboveRegular"
}

VARIABLES whState, whPrevState, whLastZone

WidthVars == <<whState, whPrevState, whLastZone>>

WidthInit ==
    /\ whState = "unmeasured"
    /\ whPrevState = "unmeasured"
    /\ whLastZone = "invalid"

WidthUpdate(z) ==
    /\ whPrevState' = whState
    /\ whLastZone' = z
    /\ whState' =
        IF z = "invalid" THEN whState
        ELSE IF whState = "unmeasured" THEN
            IF z \in {"belowCompact", "deadbandBelow"} THEN "compact" ELSE "regular"
        ELSE IF whState = "regular" THEN
            IF z = "belowCompact" THEN "compact" ELSE "regular"
        ELSE
            IF z = "atOrAboveRegular" THEN "regular" ELSE "compact"

WidthNext == \E z \in WidthZones : WidthUpdate(z)
WidthSpec == WidthInit /\ [][WidthNext]_WidthVars /\ WF_WidthVars(WidthUpdate("belowCompact") \/ WidthUpdate("atOrAboveRegular"))

WidthTypeInvariant ==
    /\ whState \in WidthStates
    /\ whPrevState \in WidthStates
    /\ whLastZone \in WidthZones

WidthSafetyInvariant ==
    /\ WidthTypeInvariant
    (* 1. Monotonic measurement: once measured, NEVER reverts to unmeasured *)
    /\ (whPrevState /= "unmeasured" => whState /= "unmeasured")
    (* 2. +-7pt Deadband immunity: once measured, deadband zones NEVER flip state *)
    /\ ((whPrevState /= "unmeasured" /\ whLastZone \in {"deadbandBelow", "deadbandAtOrAbove"})
        => whState = whPrevState)
    (* 3. Graceful degradation: invalid non-positive / non-finite widths are strict no-ops *)
    /\ (whLastZone = "invalid" => whState = whPrevState)

WidthLiveness ==
    (whState = "unmeasured") ~> (whState \in {"compact", "regular"})

(***************************************************************************)
(* 7. Coupled UsagePushNavigationAndExport Temporal Contract               *)
(***************************************************************************)
UsageTabs == {"overview", "sessions", "requests"}
UsageInspectionKinds == {"none", "session_s1", "request_r1"}
UsageExportModes == {"idle", "running"}

VARIABLES
    uTab,
    uFilterWorkspace,      \* "all" | "ws1"
    uInspection,           \* "none" | "session_s1" | "request_r1"
    uExportMode,           \* "idle" | "running"
    uExportGen,
    uNextExportGen,
    uLastExportEffect,
    uPrevExportMode,
    uPrevExportGen,
    uLastEvent

UsageCoupledVars == <<
    uTab,
    uFilterWorkspace,
    uInspection,
    uExportMode,
    uExportGen,
    uNextExportGen,
    uLastExportEffect,
    uPrevExportMode,
    uPrevExportGen,
    uLastEvent
>>

UsageCoupledInit ==
    /\ uTab = "overview"
    /\ uFilterWorkspace = "all"
    /\ uInspection = "none"
    /\ uExportMode = "idle"
    /\ uExportGen = 0
    /\ uNextExportGen = 1
    /\ uLastExportEffect = "none"
    /\ uPrevExportMode = "idle"
    /\ uPrevExportGen = 0
    /\ uLastEvent = "init"

RecordUsageExportPrev ==
    /\ uPrevExportMode' = uExportMode
    /\ uPrevExportGen' = uExportGen

USelectTab(t) ==
    /\ RecordUsageExportPrev
    /\ uTab' = t
    /\ UNCHANGED <<uFilterWorkspace, uInspection, uExportMode, uExportGen, uNextExportGen>>
    /\ uLastExportEffect' = "none"
    /\ uLastEvent' = "selectTab"

UDrillIntoWorkspace ==
    /\ RecordUsageExportPrev
    /\ uTab' = "sessions"
    /\ uFilterWorkspace' = "ws1"
    /\ UNCHANGED <<uInspection, uExportMode, uExportGen, uNextExportGen>>
    /\ uLastExportEffect' = "none"
    /\ uLastEvent' = "drillIntoWorkspace"

UOpenInspection(target) ==
    /\ RecordUsageExportPrev
    /\ uInspection' = target
    /\ UNCHANGED <<uTab, uFilterWorkspace, uExportMode, uExportGen, uNextExportGen>>
    /\ uLastExportEffect' = "none"
    /\ uLastEvent' = "openInspection"

UDismissInspection ==
    /\ RecordUsageExportPrev
    /\ uInspection' = "none"
    /\ UNCHANGED <<uTab, uFilterWorkspace, uExportMode, uExportGen, uNextExportGen>>
    /\ uLastExportEffect' = "none"
    /\ uLastEvent' = "dismissInspection"

UReconcileEmptySnapshot ==
    /\ RecordUsageExportPrev
    /\ uFilterWorkspace' = "all"
    /\ uInspection' = "none"
    /\ UNCHANGED <<uTab, uExportMode, uExportGen, uNextExportGen>>
    /\ uLastExportEffect' = "none"
    /\ uLastEvent' = "reconcileEmptySnapshot"

UStartExport ==
    /\ RecordUsageExportPrev
    /\ IF uExportMode = "idle" THEN
           /\ uExportMode' = "running"
           /\ uExportGen' = uNextExportGen
           /\ uNextExportGen' = NextGen(uNextExportGen)
           /\ uLastExportEffect' = "beginExport"
       ELSE
           /\ UNCHANGED <<uExportMode, uExportGen, uNextExportGen>>
           /\ uLastExportEffect' = "none"
    /\ UNCHANGED <<uTab, uFilterWorkspace, uInspection>>
    /\ uLastEvent' = "startExport"

UFinishOrFailExport(g) ==
    /\ RecordUsageExportPrev
    /\ IF uExportMode = "running" /\ g = uExportGen THEN
           /\ uExportMode' = "idle"
           /\ uExportGen' = 0
           /\ uNextExportGen' = uNextExportGen
           /\ uLastExportEffect' = "none"
           /\ uLastEvent' = "exportSettled_current"
       ELSE
           /\ UNCHANGED <<uExportMode, uExportGen, uNextExportGen>>
           /\ uLastExportEffect' = "none"
           /\ uLastEvent' = "exportSettled_stale"
    /\ UNCHANGED <<uTab, uFilterWorkspace, uInspection>>

UCancelExport(g) ==
    /\ RecordUsageExportPrev
    /\ IF uExportMode = "running" /\ g = uExportGen THEN
           /\ uExportMode' = "idle"
           /\ uExportGen' = 0
           /\ uNextExportGen' = uNextExportGen
           /\ uLastExportEffect' = "cancelActiveExport"
           /\ uLastEvent' = "exportCancel_current"
       ELSE
           /\ UNCHANGED <<uExportMode, uExportGen, uNextExportGen>>
           /\ uLastExportEffect' = "none"
           /\ uLastEvent' = "exportCancel_stale"
    /\ UNCHANGED <<uTab, uFilterWorkspace, uInspection>>

UsageCoupledNext ==
    \/ \E t \in UsageTabs : USelectTab(t)
    \/ UDrillIntoWorkspace
    \/ \E target \in {"session_s1", "request_r1"} : UOpenInspection(target)
    \/ UDismissInspection
    \/ UReconcileEmptySnapshot
    \/ UStartExport
    \/ \E g \in GenDomain : UFinishOrFailExport(g)
    \/ \E g \in GenDomain : UCancelExport(g)

UsageCoupledSpec ==
    UsageCoupledInit
    /\ [][UsageCoupledNext]_UsageCoupledVars
    /\ WF_UsageCoupledVars(\E g \in GenDomain : UFinishOrFailExport(g) \/ UCancelExport(g))
    /\ WF_UsageCoupledVars(UDismissInspection)

UsageCoupledTypeInvariant ==
    /\ uTab \in UsageTabs
    /\ uFilterWorkspace \in {"all", "ws1"}
    /\ uInspection \in UsageInspectionKinds
    /\ uExportMode \in UsageExportModes
    /\ uExportGen \in ({0} \cup GenDomain)
    /\ uNextExportGen \in GenDomain

UsageCoupledSafetyInvariant ==
    /\ UsageCoupledTypeInvariant
    (* 1. Single-flight export exclusion *)
    /\ ((uPrevExportMode = "running" /\ uLastEvent = "startExport")
        => (uLastExportEffect = "none" /\ uExportMode = "running" /\ uExportGen = uPrevExportGen))
    (* 2. Stale export completion/cancel immunity *)
    /\ (uLastEvent \in {"exportSettled_stale", "exportCancel_stale"}
        => (uExportMode = uPrevExportMode /\ uExportGen = uPrevExportGen /\ uLastExportEffect = "none"))
    (* 3. Navigation & push-sheet transitions NEVER corrupt or abort active export generation *)
    /\ (uLastEvent \in {"selectTab", "drillIntoWorkspace", "openInspection", "dismissInspection", "reconcileEmptySnapshot"}
        => (uExportMode = uPrevExportMode /\ uExportGen = uPrevExportGen))
    (* 4. Drill-into-workspace ALWAYS lands on sessions tab with active filter *)
    /\ (uLastEvent = "drillIntoWorkspace" => (uTab = "sessions" /\ uFilterWorkspace = "ws1"))
    (* 5. Reconcile against empty snapshot NEVER leaves dangling filter or sheet *)
    /\ (uLastEvent = "reconcileEmptySnapshot" => (uFilterWorkspace = "all" /\ uInspection = "none"))

UsageCoupledLiveness ==
    /\ (uExportMode = "running") ~> (uExportMode = "idle")
    /\ (uInspection /= "none") ~> (uInspection = "none")

(***************************************************************************)
(* 8. UsageNavigationExtended (Orthogonal Mutex, C3 Drill & Esc Unwind)    *)
(***************************************************************************)
UsageNavWindows == {"preset_days7", "preset_today", "preset_all", "custom_d1"}
UsageNavFocusBuckets == {"none", "b1"}
UsageNavHeatmapDrills == {"none", "day1", "wh1"}
UsageNavReturnTabs == {"none", "overview", "sessions", "requests"}
UsageNavDiagFilters == {"all", "longContext", "lowCache", "highThinking", "unpriced"}
UsageNavAttrFilters == {"none", "modelFamily", "effortTier", "clientSurface"}
UsageNavDetailRoutes == {"root", "session", "request"}

VARIABLES
    navTab,
    navWindow,
    navFocusedBucket,
    navHeatmapDrill,
    navHeatmapReturnTab,
    navDiagFilter,
    navAttrFilter,
    navWorkspaceFilter,
    navDetailRoute,
    navDetailReturnTab,
    navLastEvent

UsageNavExtVars == <<
    navTab,
    navWindow,
    navFocusedBucket,
    navHeatmapDrill,
    navHeatmapReturnTab,
    navDiagFilter,
    navAttrFilter,
    navWorkspaceFilter,
    navDetailRoute,
    navDetailReturnTab,
    navLastEvent
>>

UsageNavExtInit ==
    /\ navTab = "overview"
    /\ navWindow = "preset_days7"
    /\ navFocusedBucket = "none"
    /\ navHeatmapDrill = "none"
    /\ navHeatmapReturnTab = "none"
    /\ navDiagFilter = "all"
    /\ navAttrFilter = "none"
    /\ navWorkspaceFilter = "all"
    /\ navDetailRoute = "root"
    /\ navDetailReturnTab = "overview"
    /\ navLastEvent = "init"

UNavSelectWindow(w) ==
    /\ navWindow' = w
    /\ navFocusedBucket' = "none"
    /\ navHeatmapDrill' = "none"
    /\ navHeatmapReturnTab' = "none"
    /\ UNCHANGED <<navTab, navDiagFilter, navAttrFilter, navWorkspaceFilter, navDetailRoute, navDetailReturnTab>>
    /\ navLastEvent' = "selectTimeWindow"

UNavToggleFocusBucket(b) ==
    /\ IF navFocusedBucket = b THEN
           /\ navFocusedBucket' = "none"
           /\ UNCHANGED <<navHeatmapDrill, navHeatmapReturnTab>>
       ELSE
           /\ navFocusedBucket' = b
           /\ navHeatmapDrill' = "none"
           /\ navHeatmapReturnTab' = "none"
    /\ UNCHANGED <<navTab, navWindow, navDiagFilter, navAttrFilter, navWorkspaceFilter, navDetailRoute, navDetailReturnTab>>
    /\ navLastEvent' = "toggleFocusedBucket"

UNavDrillHeatmap(d, w) ==
    /\ navWindow' = w
    /\ navFocusedBucket' = "none"
    /\ navHeatmapDrill' = d
    /\ navHeatmapReturnTab' = IF navDetailRoute = "root" THEN navTab ELSE navDetailReturnTab
    /\ navTab' = "requests"
    /\ navDetailRoute' = "root"
    /\ UNCHANGED <<navDiagFilter, navAttrFilter, navWorkspaceFilter, navDetailReturnTab>>
    /\ navLastEvent' = "drillIntoHeatmapCell"

UNavReturnFromHeatmapDrill ==
    /\ IF navHeatmapDrill /= "none" THEN
           /\ navTab' = navHeatmapReturnTab
           /\ navHeatmapDrill' = "none"
           /\ navHeatmapReturnTab' = "none"
           /\ navDetailRoute' = "root"
       ELSE
           /\ UNCHANGED <<navTab, navHeatmapDrill, navHeatmapReturnTab, navDetailRoute>>
    /\ UNCHANGED <<navWindow, navFocusedBucket, navDiagFilter, navAttrFilter, navWorkspaceFilter, navDetailReturnTab>>
    /\ navLastEvent' = "returnFromHeatmapDrill"

UNavDrillAttribution(a) ==
    /\ navAttrFilter' = a
    /\ navTab' = "requests"
    /\ navDetailRoute' = "root"
    /\ UNCHANGED <<navWindow, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navDiagFilter, navWorkspaceFilter, navDetailReturnTab>>
    /\ navLastEvent' = "drillIntoAttributionRequests"

UNavResetAllFilters ==
    /\ navFocusedBucket' = "none"
    /\ navHeatmapDrill' = "none"
    /\ navHeatmapReturnTab' = "none"
    /\ navWorkspaceFilter' = "all"
    /\ navDiagFilter' = "all"
    /\ navAttrFilter' = "none"
    /\ UNCHANGED <<navTab, navWindow, navDetailRoute, navDetailReturnTab>>
    /\ navLastEvent' = "resetAllFilters"

UNavHandleEscape ==
    /\ IF navDetailRoute /= "root" THEN
           /\ navTab' = navDetailReturnTab
           /\ navDetailRoute' = "root"
           /\ UNCHANGED <<navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navWorkspaceFilter, navAttrFilter, navDiagFilter>>
       ELSE IF navFocusedBucket /= "none" THEN
           /\ navFocusedBucket' = "none"
           /\ UNCHANGED <<navTab, navHeatmapDrill, navHeatmapReturnTab, navWorkspaceFilter, navAttrFilter, navDiagFilter, navDetailRoute>>
       ELSE IF navHeatmapDrill /= "none" THEN
           /\ navHeatmapDrill' = "none"
           /\ navHeatmapReturnTab' = "none"
           /\ UNCHANGED <<navTab, navFocusedBucket, navWorkspaceFilter, navAttrFilter, navDiagFilter, navDetailRoute>>
       ELSE IF navWorkspaceFilter /= "all" THEN
           /\ navWorkspaceFilter' = "all"
           /\ UNCHANGED <<navTab, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navAttrFilter, navDiagFilter, navDetailRoute>>
       ELSE IF navAttrFilter /= "none" THEN
           /\ navAttrFilter' = "none"
           /\ UNCHANGED <<navTab, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navWorkspaceFilter, navDiagFilter, navDetailRoute>>
       ELSE IF navDiagFilter /= "all" THEN
           /\ navDiagFilter' = "all"
           /\ UNCHANGED <<navTab, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navWorkspaceFilter, navAttrFilter, navDetailRoute>>
       ELSE
           /\ UNCHANGED <<navTab, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navWorkspaceFilter, navAttrFilter, navDiagFilter, navDetailRoute>>
    /\ UNCHANGED <<navWindow, navDetailReturnTab>>
    /\ navLastEvent' = "handleEscape"

UNavHandleTabShortcut(t) ==
    /\ IF navDetailRoute = "root" THEN
           /\ navTab' = t
       ELSE
           /\ navTab' = navTab
    /\ UNCHANGED <<navWindow, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navDiagFilter, navAttrFilter, navWorkspaceFilter, navDetailRoute, navDetailReturnTab>>
    /\ navLastEvent' = "handleTabShortcut"

UNavPushDetail(kind) ==
    /\ navDetailReturnTab' = IF navDetailRoute = "root" THEN navTab ELSE navDetailReturnTab
    /\ navDetailRoute' = kind
    /\ UNCHANGED <<navTab, navWindow, navFocusedBucket, navHeatmapDrill, navHeatmapReturnTab, navDiagFilter, navAttrFilter, navWorkspaceFilter>>
    /\ navLastEvent' = "pushDetail"

UNavReconcileEmpty ==
    /\ navFocusedBucket' = "none"
    /\ navHeatmapDrill' = "none"
    /\ navHeatmapReturnTab' = "none"
    /\ navWorkspaceFilter' = "all"
    /\ navAttrFilter' = "none"
    /\ IF navDetailRoute /= "root" THEN
           /\ navTab' = navDetailReturnTab
           /\ navDetailRoute' = "root"
       ELSE
           /\ UNCHANGED <<navTab, navDetailRoute>>
    /\ UNCHANGED <<navWindow, navDiagFilter, navDetailReturnTab>>
    /\ navLastEvent' = "reconcileEmpty"

UsageNavExtNext ==
    \/ \E w \in UsageNavWindows : UNavSelectWindow(w)
    \/ UNavToggleFocusBucket("b1")
    \/ \E d \in {"day1", "wh1"}, w \in UsageNavWindows : UNavDrillHeatmap(d, w)
    \/ UNavReturnFromHeatmapDrill
    \/ \E a \in {"modelFamily", "effortTier", "clientSurface"} : UNavDrillAttribution(a)
    \/ UNavResetAllFilters
    \/ UNavHandleEscape
    \/ \E t \in UsageTabs : UNavHandleTabShortcut(t)
    \/ \E k \in {"session", "request"} : UNavPushDetail(k)
    \/ UNavReconcileEmpty

UsageNavExtTypeInvariant ==
    /\ navTab \in UsageTabs
    /\ navWindow \in UsageNavWindows
    /\ navFocusedBucket \in UsageNavFocusBuckets
    /\ navHeatmapDrill \in UsageNavHeatmapDrills
    /\ navHeatmapReturnTab \in UsageNavReturnTabs
    /\ navDiagFilter \in UsageNavDiagFilters
    /\ navAttrFilter \in UsageNavAttrFilters
    /\ navWorkspaceFilter \in {"all", "ws1"}
    /\ navDetailRoute \in UsageNavDetailRoutes
    /\ navDetailReturnTab \in UsageTabs

UsageNavExtSafetyInvariant ==
    /\ UsageNavExtTypeInvariant
    (* 1. Orthogonal mutex: focusedBucket and heatmapDrill NEVER coexist *)
    /\ ~(navFocusedBucket /= "none" /\ navHeatmapDrill /= "none")
    (* 2. Coupled returnTab consistency for heatmap drill *)
    /\ ((navHeatmapDrill = "none") <=> (navHeatmapReturnTab = "none"))
    (* 3. Drill actions always land on root of requests tab *)
    /\ (navLastEvent \in {"drillIntoHeatmapCell", "drillIntoAttributionRequests"}
        => (navTab = "requests" /\ navDetailRoute = "root"))
    (* 4. ResetAllFilters leaves zero active scope filters *)
    /\ (navLastEvent = "resetAllFilters"
        => (navFocusedBucket = "none" /\ navHeatmapDrill = "none" /\ navWorkspaceFilter = "all" /\ navDiagFilter = "all" /\ navAttrFilter = "none"))
    (* 5. Reconcile empty snapshot leaves zero dangling references *)
    /\ (navLastEvent = "reconcileEmpty"
        => (navFocusedBucket = "none" /\ navHeatmapDrill = "none" /\ navWorkspaceFilter = "all" /\ navAttrFilter = "none" /\ navDetailRoute = "root"))

UsageNavExtLiveness ==
    /\ (navDetailRoute /= "root" \/ navFocusedBucket /= "none" \/ navHeatmapDrill /= "none")
       ~> (navDetailRoute = "root" /\ navFocusedBucket = "none" /\ navHeatmapDrill = "none")

(***************************************************************************)
(* 9. UsageExploreGridLayoutMachine (820pt +-7pt Hysteresis)               *)
(***************************************************************************)
ExploreGridStates == {"unmeasured", "singleColumn", "twoColumn"}
ExploreGridZones == {"invalid", "below813", "deadbandBelow", "deadbandAtOrAbove", "atOrAbove827"}

VARIABLES egState, egPrevState, egLastZone

ExploreGridVars == <<egState, egPrevState, egLastZone>>

ExploreGridInit ==
    /\ egState = "unmeasured"
    /\ egPrevState = "unmeasured"
    /\ egLastZone = "invalid"

ExploreGridUpdate(z) ==
    /\ egPrevState' = egState
    /\ egLastZone' = z
    /\ egState' =
        IF z = "invalid" THEN egState
        ELSE IF egState = "unmeasured" THEN
            IF z \in {"below813", "deadbandBelow"} THEN "singleColumn" ELSE "twoColumn"
        ELSE IF egState = "twoColumn" THEN
            IF z = "below813" THEN "singleColumn" ELSE "twoColumn"
        ELSE
            IF z = "atOrAbove827" THEN "twoColumn" ELSE "singleColumn"

ExploreGridNext == \E z \in ExploreGridZones : ExploreGridUpdate(z)

ExploreGridSafetyInvariant ==
    /\ egState \in ExploreGridStates
    /\ egPrevState \in ExploreGridStates
    /\ egLastZone \in ExploreGridZones
    /\ (egPrevState /= "unmeasured" => egState /= "unmeasured")
    /\ ((egPrevState /= "unmeasured" /\ egLastZone \in {"deadbandBelow", "deadbandAtOrAbove"}) => egState = egPrevState)
    /\ (egLastZone = "invalid" => egState = egPrevState)

ExploreGridLiveness ==
    (egState = "unmeasured") ~> (egState \in {"singleColumn", "twoColumn"})

(***************************************************************************)
(* 10. UsageCustomDateDraftMachine (Pessimistic Validation & Rollback)     *)
(***************************************************************************)
CustomDraftStates == {"closed", "editing"}
CustomDraftValidations == {"none", "valid", "invalidFormat", "invalidStartAfterEnd", "invalidFutureDate"}

VARIABLES cdState, cdValidation, cdCommitted, cdLastEvent

CustomDraftVars == <<cdState, cdValidation, cdCommitted, cdLastEvent>>

CustomDraftInit ==
    /\ cdState = "closed"
    /\ cdValidation = "none"
    /\ cdCommitted = FALSE
    /\ cdLastEvent = "init"

CDOpen(v) ==
    /\ cdState' = "editing"
    /\ cdValidation' = v
    /\ cdCommitted' = FALSE
    /\ cdLastEvent' = "open"

CDUpdate(v) ==
    /\ IF cdState = "editing" THEN
           /\ cdState' = "editing"
           /\ cdValidation' = v
       ELSE
           /\ UNCHANGED <<cdState, cdValidation>>
    /\ cdCommitted' = FALSE
    /\ cdLastEvent' = "update"

CDCommit(v) ==
    /\ IF cdState = "editing" THEN
           IF v = "valid" THEN
               /\ cdState' = "closed"
               /\ cdValidation' = "none"
               /\ cdCommitted' = TRUE
               /\ cdLastEvent' = "commit_valid"
           ELSE
               /\ cdState' = "editing"
               /\ cdValidation' = v
               /\ cdCommitted' = FALSE
               /\ cdLastEvent' = "commit_invalid"
       ELSE
           /\ UNCHANGED <<cdState, cdValidation>>
           /\ cdCommitted' = FALSE
           /\ cdLastEvent' = "commit_closed"

CDQuickRange(v) ==
    /\ IF cdState = "editing" THEN
           IF v = "valid" THEN
               /\ cdState' = "closed"
               /\ cdValidation' = "none"
               /\ cdCommitted' = TRUE
               /\ cdLastEvent' = "quickRange_valid"
           ELSE
               /\ cdState' = "editing"
               /\ cdValidation' = v
               /\ cdCommitted' = FALSE
               /\ cdLastEvent' = "quickRange_invalid"
       ELSE
           /\ UNCHANGED <<cdState, cdValidation>>
           /\ cdCommitted' = FALSE
           /\ cdLastEvent' = "quickRange_closed"

CDCancel ==
    /\ cdState' = "closed"
    /\ cdValidation' = "none"
    /\ cdCommitted' = FALSE
    /\ cdLastEvent' = "cancel"

CustomDateDraftNext ==
    \/ \E v \in {"valid", "invalidFormat", "invalidStartAfterEnd", "invalidFutureDate"} : CDOpen(v)
    \/ \E v \in {"valid", "invalidFormat", "invalidStartAfterEnd", "invalidFutureDate"} : CDUpdate(v)
    \/ \E v \in {"valid", "invalidFormat", "invalidStartAfterEnd", "invalidFutureDate"} : CDCommit(v)
    \/ \E v \in {"valid", "invalidFormat", "invalidStartAfterEnd", "invalidFutureDate"} : CDQuickRange(v)
    \/ CDCancel

CustomDateDraftSafetyInvariant ==
    /\ cdState \in CustomDraftStates
    /\ cdValidation \in CustomDraftValidations
    /\ cdCommitted \in BOOLEAN
    /\ ((cdState = "closed") <=> (cdValidation = "none"))
    /\ (cdCommitted => (cdState = "closed" /\ cdLastEvent \in {"commit_valid", "quickRange_valid"}))
    /\ (cdLastEvent \in {"commit_invalid", "quickRange_invalid"} => (~cdCommitted /\ cdState = "editing"))
    /\ (cdLastEvent = "cancel" => (cdState = "closed" /\ ~cdCommitted))

CustomDateDraftLiveness ==
    (cdState = "editing") ~> (cdState = "closed")

(***************************************************************************)
(* 11. UsageDebouncedSearchMachine (150ms Linearized Search FSM)           *)
(***************************************************************************)
DebouncedSearchPhases == {"idle", "debouncing", "applying", "applied"}

VARIABLES dsPhase, dsActiveGen, dsNextGen, dsLastEffect, dsPrevPhase, dsPrevGen, dsLastEvent

DebouncedSearchVars == <<dsPhase, dsActiveGen, dsNextGen, dsLastEffect, dsPrevPhase, dsPrevGen, dsLastEvent>>

DebouncedSearchInit ==
    /\ dsPhase = "idle"
    /\ dsActiveGen = 0
    /\ dsNextGen = 1
    /\ dsLastEffect = "none"
    /\ dsPrevPhase = "idle"
    /\ dsPrevGen = 0
    /\ dsLastEvent = "init"

RecordDSPrev ==
    /\ dsPrevPhase' = dsPhase
    /\ dsPrevGen' = dsActiveGen

DSQueryEditedNonEmpty ==
    /\ RecordDSPrev
    /\ dsPhase' = "debouncing"
    /\ dsActiveGen' = dsNextGen
    /\ dsNextGen' = NextGen(dsNextGen)
    /\ dsLastEffect' = "scheduleDebounce_150ms"
    /\ dsLastEvent' = "queryEdited"

DSDebounceFired(g) ==
    /\ RecordDSPrev
    /\ IF dsPhase = "debouncing" /\ g = dsActiveGen THEN
           /\ dsPhase' = "applying"
           /\ dsActiveGen' = dsActiveGen
           /\ dsNextGen' = dsNextGen
           /\ dsLastEffect' = "beginApply"
           /\ dsLastEvent' = "debounceFired_current"
       ELSE
           /\ UNCHANGED <<dsPhase, dsActiveGen, dsNextGen>>
           /\ dsLastEffect' = "none"
           /\ dsLastEvent' = "debounceFired_stale"

DSApplyCompleted(g) ==
    /\ RecordDSPrev
    /\ IF dsPhase = "applying" /\ g = dsActiveGen THEN
           /\ dsPhase' = "applied"
           /\ dsActiveGen' = dsActiveGen
           /\ dsNextGen' = dsNextGen
           /\ dsLastEffect' = "none"
           /\ dsLastEvent' = "applyCompleted_current"
       ELSE
           /\ UNCHANGED <<dsPhase, dsActiveGen, dsNextGen>>
           /\ dsLastEffect' = "none"
           /\ dsLastEvent' = "applyCompleted_stale"

DSClearOrCancel ==
    /\ RecordDSPrev
    /\ dsPhase' = "idle"
    /\ dsActiveGen' = 0
    /\ dsNextGen' = dsNextGen
    /\ dsLastEffect' = IF dsPhase = "idle" THEN "none" ELSE "clearAppliedQuery"
    /\ dsLastEvent' = "clearOrCancel"

DebouncedSearchNext ==
    \/ DSQueryEditedNonEmpty
    \/ \E g \in GenDomain : DSDebounceFired(g)
    \/ \E g \in GenDomain : DSApplyCompleted(g)
    \/ DSClearOrCancel

DebouncedSearchSafetyInvariant ==
    /\ dsPhase \in DebouncedSearchPhases
    /\ dsActiveGen \in ({0} \cup GenDomain)
    /\ dsNextGen \in GenDomain
    /\ ((dsPhase = "idle") <=> (dsActiveGen = 0))
    /\ (dsLastEvent \in {"debounceFired_stale", "applyCompleted_stale"}
        => (dsPhase = dsPrevPhase /\ dsActiveGen = dsPrevGen /\ dsLastEffect = "none"))
    /\ (dsLastEffect = "scheduleDebounce_150ms" => dsPhase = "debouncing")
    /\ (dsLastEffect = "beginApply" => dsPhase = "applying")
    /\ (dsLastEvent = "clearOrCancel" => dsPhase = "idle")

DebouncedSearchLiveness ==
    (dsPhase \in {"debouncing", "applying", "applied"}) ~> (dsPhase = "idle")

(***************************************************************************)
(* 12. UsageHitstopConfirmationMachine (900ms In-Place Confirmation FSM)   *)
(***************************************************************************)
HitstopPhases == {"idle", "confirmed"}
HitstopTargets == {"rescan", "refreshPrices", "copySessionID", "copyStepSummary", "copyRequestJSON"}

VARIABLES hcPhase, hcTarget, hcActiveGen, hcNextGen, hcLastEffect, hcPrevPhase, hcPrevGen, hcLastEvent

HitstopVars == <<hcPhase, hcTarget, hcActiveGen, hcNextGen, hcLastEffect, hcPrevPhase, hcPrevGen, hcLastEvent>>

HitstopInit ==
    /\ hcPhase = "idle"
    /\ hcTarget = "none"
    /\ hcActiveGen = 0
    /\ hcNextGen = 1
    /\ hcLastEffect = "none"
    /\ hcPrevPhase = "idle"
    /\ hcPrevGen = 0
    /\ hcLastEvent = "init"

RecordHCPrev ==
    /\ hcPrevPhase' = hcPhase
    /\ hcPrevGen' = hcActiveGen

HCTrigger(t) ==
    /\ RecordHCPrev
    /\ hcPhase' = "confirmed"
    /\ hcTarget' = t
    /\ hcActiveGen' = hcNextGen
    /\ hcNextGen' = NextGen(hcNextGen)
    /\ hcLastEffect' = "scheduleTimer_900ms"
    /\ hcLastEvent' = "trigger"

HCTimerFired(g) ==
    /\ RecordHCPrev
    /\ IF hcPhase = "confirmed" /\ g = hcActiveGen THEN
           /\ hcPhase' = "idle"
           /\ hcTarget' = "none"
           /\ hcActiveGen' = 0
           /\ hcNextGen' = hcNextGen
           /\ hcLastEffect' = "none"
           /\ hcLastEvent' = "timerFired_current"
       ELSE
           /\ UNCHANGED <<hcPhase, hcTarget, hcActiveGen, hcNextGen>>
           /\ hcLastEffect' = "none"
           /\ hcLastEvent' = "timerFired_stale"

HCCancelOrReset ==
    /\ RecordHCPrev
    /\ hcPhase' = "idle"
    /\ hcTarget' = "none"
    /\ hcActiveGen' = 0
    /\ hcNextGen' = hcNextGen
    /\ hcLastEffect' = IF hcPhase = "confirmed" THEN "cancelTimer" ELSE "none"
    /\ hcLastEvent' = "cancelOrReset"

HitstopConfirmNext ==
    \/ \E t \in HitstopTargets : HCTrigger(t)
    \/ \E g \in GenDomain : HCTimerFired(g)
    \/ HCCancelOrReset

HitstopConfirmSafetyInvariant ==
    /\ hcPhase \in HitstopPhases
    /\ hcTarget \in (HitstopTargets \cup {"none"})
    /\ hcActiveGen \in ({0} \cup GenDomain)
    /\ hcNextGen \in GenDomain
    /\ ((hcPhase = "idle") <=> (hcActiveGen = 0 /\ hcTarget = "none"))
    /\ (hcLastEvent = "timerFired_stale"
        => (hcPhase = hcPrevPhase /\ hcActiveGen = hcPrevGen /\ hcLastEffect = "none"))
    /\ (hcLastEvent = "trigger" => (hcPhase = "confirmed" /\ hcActiveGen /= hcPrevGen))
    /\ (hcLastEvent = "cancelOrReset" => hcPhase = "idle")

HitstopConfirmLiveness ==
    (hcPhase = "confirmed") ~> (hcPhase = "idle")

=============================================================================
