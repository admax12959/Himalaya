import Foundation
import HimalayaCore
import HimalayaInfra

/// Adapts all Himalaya Colab (Compute) operations to MCP tools while keeping
/// `ComputeViewModel` and its state machines / `UserReleaseToken` / `ComputeMultiSlotCoordinator`
/// as the single source of truth.
public final class ComputeMCPToolProvider: MCPToolProvider, @unchecked Sendable {
    public let namespace = "colab"

    @MainActor
    private weak var viewModel: ComputeViewModel?

    public init(viewModel: ComputeViewModel) {
        self.viewModel = viewModel
    }

    public func listTools() async -> [MCPToolDefinition] {
        Self.toolDefinitions
    }

    public func callTool(name: String, arguments: [String: MCPJSONValue]) async -> MCPToolCallResult? {
        guard Self.supportedToolNames.contains(name) else { return nil }
        return await dispatchOnMainActor(name: name, arguments: arguments)
    }

    // MARK: - Tool Dispatch (@MainActor)

    @MainActor
    private func dispatchOnMainActor(name: String, arguments: [String: MCPJSONValue]) async -> MCPToolCallResult {
        guard let vm = viewModel else {
            return .error("ComputeViewModel is no longer available")
        }

        switch name {
        case "colab_get_status":
            return handleGetStatus(vm: vm, args: arguments)
        case "colab_get_launch_gate":
            return handleGetLaunchGate(vm: vm, args: arguments)
        case "colab_list_models":
            return await handleListModels(vm: vm, args: arguments)
        case "colab_get_diagnostics":
            return handleGetDiagnostics(vm: vm, args: arguments)
        case "colab_refresh":
            return await handleRefresh(vm: vm, args: arguments)
        case "colab_manage_slot":
            return handleManageSlot(vm: vm, args: arguments)
        case "colab_configure_slot":
            return handleConfigureSlot(vm: vm, args: arguments)
        case "colab_manage_custom_models":
            return handleManageCustomModels(vm: vm, args: arguments)
        case "colab_start_run":
            return handleStartRun(vm: vm, args: arguments)
        case "colab_cancel_run":
            return handleCancelRun(vm: vm, args: arguments)
        case "colab_stop_run":
            return handleStopRun(vm: vm, args: arguments)
        case "colab_retry_or_reset":
            return handleRetryOrReset(vm: vm, args: arguments)
        case "colab_sniper_configure":
            return handleSniperConfigure(vm: vm, args: arguments)
        case "colab_sniper_control":
            return handleSniperControl(vm: vm, args: arguments)
        case "colab_hot_swap_model":
            return handleHotSwapModel(vm: vm, args: arguments)
        case "colab_manage_channels":
            return handleManageChannels(vm: vm, args: arguments)
        case "colab_drive_consent":
            return handleDriveConsent(vm: vm, args: arguments)
        case "colab_shuttle":
            return handleShuttle(vm: vm, args: arguments)
        case "colab_manage_external_sessions":
            return handleManageExternalSessions(vm: vm, args: arguments)
        case "colab_manage_accounts":
            return await handleManageAccounts(vm: vm, args: arguments)
        case "colab_manage_coding_agents":
            return await handleManageCodingAgents(vm: vm, args: arguments)
        case "colab_lark_webhook":
            return await handleLarkWebhook(vm: vm, args: arguments)
        default:
            return .error("Unhandled Colab MCP tool: \(name)")
        }
    }

    // MARK: - Helpers

    private enum SlotResolution {
        case resolved(ComputeSlotModel)
        case error(MCPToolCallResult)
    }

    @MainActor
    private func resolveSlot(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> SlotResolution {
        guard let rawSlotID = args["slot_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSlotID.isEmpty
        else {
            return .resolved(vm.selectedSlot)
        }
        guard let slotID = ComputeSlotID(rawSlotID), let slot = vm.slot(for: slotID) else {
            return .error(.error("Unknown slot_id '\(rawSlotID)'. Available slots: \(vm.slots.map(\.id.rawValue).joined(separator: ", "))"))
        }
        return .resolved(slot)
    }

    @MainActor
    private func serializeSlot(_ slot: ComputeSlotModel, vm: ComputeViewModel) -> MCPJSONValue {
        let exec = slot.effectiveExecutionConfig
        let account = vm.accountSummary(for: slot.id)
        let modelName = slot.activeRemoteDisplayName
            ?? vm.modelSpec(for: exec)?.displayName
            ?? exec.customModelRepoID
            ?? exec.modelID

        var obj: [String: MCPJSONValue] = [
            "slot_id": .string(slot.id.rawValue),
            "alias": .string(slot.displayAlias),
            "is_selected": .bool(slot.id == vm.selectedSlotID),
            "pipeline_state": .string(describePipelineState(slot.pipelineMachine.state)),
            "is_busy": .bool(slot.pipelineMachine.isBusy),
            "active_run_id": .int(Int64(slot.pipelineMachine.activeRunID)),
            "sniper_state": .string(describeSniperState(slot.sniperMachine.state)),
            "was_acquired_by_sniper": .bool(slot.wasAcquiredBySniper),
            "model_swap_state": .string(describeModelSwapState(slot.modelSwapMachine.state)),
            "drive_consent_state": .string(describeDriveConsentState(slot.driveConsentMachine.state)),
            "ssh_connected": .bool(slot.tunnelMachine.isSSHConnected),
            "cloudflare_phase": .string(slot.tunnelMachine.state.cloudflarePhase.rawValue),
            "recipe": .string(exec.recipe.rawValue),
            "accelerator": .string((slot.activeAllocationAccelerator ?? exec.accelerator).cliFlagValue),
            "require_80gb": .bool(exec.require80GB),
            "request_high_mem": .bool(exec.requestHighMem),
            "mount_drive": .bool(exec.mountDrive),
            "model_id": .string(exec.modelID),
            "model_display_name": .string(modelName),
            "quantization": .string(exec.quantization.rawValue),
            "context_length": .string(exec.contextLength.rawValue),
            "local_port": .int(Int64(exec.localPort)),
            "local_access_url": .string("http://127.0.0.1:\(exec.localPort)"),
            "cloudflare_enabled": .bool(exec.enableCloudflareTunnel),
            "cloudflare_exposure_minutes": .int(Int64(exec.cloudflareExposureMinutes)),
            "idle_shutdown_minutes": .int(Int64(exec.idleShutdownMinutes)),
            "save_before_shutdown": .bool(exec.saveBeforeShutdown),
            "rate_cu_per_hour": .double(vm.currentRateCUPerHour(for: slot.id)),
            "live_billed_cost_cu": .double(vm.liveBilledCostCU(for: slot.id))
        ]
        if let customRepo = exec.customModelRepoID {
            obj["custom_model_repo_id"] = .string(customRepo)
        }
        if let endpoint = slot.pipelineMachine.activeEndpoint {
            obj["endpoint"] = .string(endpoint)
        }
        if let vram = slot.activeMeasuredVRAMGB, vram > 0 {
            obj["measured_vram_gb"] = .double(vram)
        }
        if let region = slot.activeRuntimeRegion {
            obj["runtime_region"] = .string(region.code)
        }
        if let publicURL = slot.activePublicExposure?.publicURL.absoluteString {
            obj["public_access_url"] = .string(publicURL)
        }
        if let boundID = slot.boundAccountID {
            obj["bound_account_id"] = .string(boundID)
        }
        if let effID = vm.effectiveAccountID(for: slot.id) {
            obj["effective_account_id"] = .string(effID)
        }
        if let account {
            obj["account_email"] = .string(account.email)
        }
        if case .awaitingUserConsent = slot.driveConsentMachine.state,
           let authURL = slot.activeDriveChallenge?.authorizationURL?.absoluteString {
            obj["drive_authorization_url"] = .string(authURL)
        }
        if let errDetail = slot.lastErrorDetails, !errDetail.isEmpty {
            obj["last_error"] = .string(errDetail)
        }
        return .object(obj)
    }

    private func describePipelineState(_ state: ColabPipelineMachine.State) -> String {
        switch state {
        case .idle: return "idle"
        case .preflight: return "preflight"
        case .allocating(_, let attempt): return "allocating(attempt=\(attempt))"
        case .mountingDrive: return "mounting_drive"
        case .bootstrapping: return "bootstrapping"
        case .workloadFailed(_, _, let reason, let afterBootstrap): return "workload_failed(\(String(describing: reason)),afterBootstrap=\(afterBootstrap))"
        case .exposing: return "exposing"
        case .channelUnavailable: return "channel_unavailable"
        case .ready: return "ready"
        case .recoveringTunnel(_, _, let attempt): return "recovering_tunnel(attempt=\(attempt))"
        case .reattaching: return "reattaching"
        case .parkedForShuttle(_, let keepalive, _): return keepalive ? "parked_for_shuttle(keepalive)" : "parked_for_shuttle(offline)"
        case .handedOff: return "handed_off"
        case .canceling: return "canceling"
        case .windingDown(_, _, let saveToDrive): return saveToDrive ? "winding_down(save_to_drive)" : "winding_down"
        case .receipt: return "receipt"
        case .failed(let reason): return "failed(\(String(describing: reason)))"
        case .sessionLost: return "session_lost"
        }
    }

    private func describeSniperState(_ state: ComputeSniperMachine.State) -> String {
        switch state {
        case .idle: return "idle"
        case .armed(_, let schedule, let cadence, _, _, _, _, _, let rem):
            return "armed(cadence=\(cadence.rawValue),recurrence=\(schedule.recurrence.rawValue),starts_in_s=\(rem))"
        case .waiting(_, _, let cadence, _, _, let attempt, let maxA, _, _, _, _, _, _, let rem, let backoff):
            return "waiting(attempt=\(attempt)/\(maxA),next_in_s=\(rem),cadence=\(cadence.rawValue),backoff=\(backoff))"
        case .probing(_, _, _, _, _, let attempt, let maxA, _, _, _, _, _, _):
            return "probing(attempt=\(attempt)/\(maxA))"
        case .stopped(let reason):
            return "stopped(\(reason))"
        }
    }

    private func describeModelSwapState(_ state: ColabModelSwapMachine.State) -> String {
        switch state {
        case .idle: return "idle"
        case .swapping(_, _, _, let stage, _, _): return "swapping(\(stage.rawValue))"
        case .canceling: return "canceling"
        case .reconciling(_, _, _, _, let trigger): return "reconciling(\(trigger.rawValue))"
        case .succeeded: return "succeeded"
        case .failed(_, _, _, let reason, _, let rolledBack, _):
            return rolledBack ? "rolled_back(\(reason.rawValue))" : "failed(\(reason.rawValue))"
        }
    }

    private func describeDriveConsentState(_ state: ColabDriveConsentMachine.State) -> String {
        switch state {
        case .idle: return "idle"
        case .waitingForAuthLink: return "waiting_for_auth_link"
        case .awaitingUserConsent: return "awaiting_user_consent"
        case .linkExpired: return "link_expired"
        case .verifyingMount: return "verifying_mount"
        case .mounted: return "mounted"
        case .skipped: return "skipped"
        case .timedOut: return "timed_out"
        case .cancelled: return "cancelled"
        }
    }

    private func describeWebhookPhase(_ phase: ColabLarkWebhookDeliveryPhase) -> MCPJSONValue {
        switch phase {
        case .idle:
            return .object(["state": .string("idle")])
        case .sending:
            return .object(["state": .string("sending")])
        case .succeeded(let date):
            return .object([
                "state": .string("succeeded"),
                "timestamp": .string(ISO8601DateFormatter().string(from: date))
            ])
        case .failed(let date, let message):
            return .object([
                "state": .string("failed"),
                "timestamp": .string(ISO8601DateFormatter().string(from: date)),
                "error": .string(message)
            ])
        }
    }

    private func parseAccelerator(_ raw: String) -> ColabAccelerator? {
        ColabAccelerator.parseCLIHardware(raw) ?? ColabAccelerator(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    private func parseQuantization(_ raw: String) -> QuantizationPreset? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return QuantizationPreset.allCases.first {
            $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    private func parseContextLength(_ raw: String) -> ComputeContextLengthOption? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return ComputeContextLengthOption.allCases.first {
            $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    // MARK: - 1. Read-Only & Refresh Handlers

    @MainActor
    private func handleGetStatus(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let slotsPayload: [MCPJSONValue]
        if let rawSlotID = args["slot_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSlotID.isEmpty {
            switch resolveSlot(vm: vm, args: args) {
            case .resolved(let s): slotsPayload = [serializeSlot(s, vm: vm)]
            case .error(let err): return err
            }
        } else {
            slotsPayload = vm.slots.map { serializeSlot($0, vm: vm) }
        }

        let accountsPayload: [MCPJSONValue] = vm.accounts.map { acct in
            var obj: [String: MCPJSONValue] = [
                "account_id": .string(acct.id),
                "email": .string(acct.email),
                "is_active_default": .bool(acct.isActive),
                "active_slot_count": .int(Int64(vm.activeSlotCount(forAccount: acct.id))),
                "total_active_rate_cu_per_hour": .double(vm.totalActiveRateCUPerHour(forAccount: acct.id))
            ]
            if let usage = vm.usageSnapshot(for: acct.id) {
                obj["balance_cu"] = .double(usage.balanceCU)
                obj["usage_rate_cu_per_hour"] = .double(usage.usageRateCUPerHour)
                obj["active_assignments"] = .int(Int64(usage.activeAssignments))
            }
            return .object(obj)
        }

        let externalsPayload: [MCPJSONValue] = vm.externalSessionsByEndpoint.values
            .sorted { $0.endpoint < $1.endpoint }
            .map { sess in
                var obj: [String: MCPJSONValue] = [
                    "endpoint": .string(sess.endpoint),
                    "hardware": .string(sess.hardwareLabel),
                    "origin": .string(sess.origin.rawValue),
                    "estimated_cu_per_hour": .double(sess.estimatedCUPerHour),
                    "account_id": .string(sess.accountID)
                ]
                if let age = sess.ageMinutes { obj["age_minutes"] = .int(Int64(age)) }
                if let name = sess.sessionName { obj["session_name"] = .string(name) }
                if let region = sess.runtimeRegion { obj["runtime_region"] = .string(region.code) }
                return .object(obj)
            }

        let toolchainObj: MCPJSONValue = .object([
            "is_ready": .bool(vm.toolchainReport?.isColabCLIReady ?? false),
            "colab_version": vm.toolchainReport?.colabVersion.map { .string($0) } ?? .null,
            "has_pysocks": .bool(vm.toolchainReport?.hasPySocks ?? false),
            "route": .string(String(describing: vm.toolchainRoute))
        ])

        let payload: MCPJSONValue = .object([
            "selected_slot_id": .string(vm.selectedSlotID.rawValue),
            "slot_count": .int(Int64(vm.slots.count)),
            "slots": .array(slotsPayload),
            "accounts": .array(accountsPayload),
            "external_sessions": .array(externalsPayload),
            "toolchain": toolchainObj,
            "guards": .object([
                "max_run_minutes": .int(Int64(vm.guardsConfig.maxRunMinutes)),
                "balance_floor_cu": .double(vm.guardsConfig.balanceFloorCU),
                "default_idle_minutes": .int(Int64(vm.guardsConfig.defaultIdleMinutes)),
                "default_cloudflare_minutes": .int(Int64(vm.guardsConfig.defaultCloudflareMinutes))
            ]),
            "sniper_config": .object([
                "immediate_auto_retry": .bool(vm.immediateAutoRetryEnabled),
                "cadence": .string(vm.sniperScheduleConfig.cadence.rawValue),
                "window_start_minute": .int(Int64(vm.sniperScheduleConfig.schedule.startMinute)),
                "window_end_minute": .int(Int64(vm.sniperScheduleConfig.schedule.endMinute)),
                "recurrence": .string(vm.sniperScheduleConfig.schedule.recurrence.rawValue),
                "allow_fallback_tiers": .bool(vm.sniperScheduleConfig.allowFallbackTiers),
                "allow_relax_high_mem": .bool(vm.sniperScheduleConfig.allowRelaxHighMem),
                "keep_mac_awake": .bool(vm.sniperScheduleConfig.keepMacAwakeInWindow),
                "max_window_attempts": .int(Int64(vm.sniperScheduleConfig.maxWindowAttempts))
            ]),
            "lark_webhook": .object([
                "provider": .string(vm.larkWebhookConfig.provider.rawValue),
                "enabled": .bool(vm.larkWebhookConfig.enabled),
                "has_url": .bool(vm.hasLarkWebhookURL),
                "has_signing_secret": .bool(vm.hasLarkWebhookSecret),
                "notify_on_sniper_acquire": .bool(vm.larkWebhookConfig.notifyOnSniperAcquire),
                "notify_on_manual_acquire": .bool(vm.larkWebhookConfig.notifyOnManualAcquire),
                "notify_on_runtime_ready": .bool(vm.larkWebhookConfig.notifyOnRuntimeReady),
                "notify_on_reclaim": .bool(vm.larkWebhookConfig.notifyOnReclaim),
                "notify_on_error": .bool(vm.larkWebhookConfig.notifyOnError),
                "proxy_route": .string(vm.larkWebhookConfig.proxyRoute.rawValue),
                "last_delivery": describeWebhookPhase(vm.larkWebhookDeliveryPhase)
            ]),
            "secrets_present": .object([
                "hugging_face": .bool(vm.secretMetadata[.huggingFace]?.isPresent == true),
                "cloudflare_tunnel": .bool(vm.secretMetadata[.cloudflareTunnel]?.isPresent == true),
                "lark_webhook_url": .bool(vm.hasLarkWebhookURL),
                "lark_webhook_secret": .bool(vm.hasLarkWebhookSecret)
            ])
        ])
        return .json(payload)
    }

    @MainActor
    private func handleGetLaunchGate(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }

        let verdict = vm.launchGateVerdict(for: slot.id)
        let verdictStr: String
        var blockedReason: String?
        switch verdict {
        case .ready(let rate, _):
            verdictStr = "ready(rate_cu_per_hour=\(rate))"
        case .requiresUnknownVRAMConfirmation(let rate, _):
            verdictStr = "requires_unknown_vram_confirmation(rate_cu_per_hour=\(rate))"
        case .blocked(let reason):
            verdictStr = "blocked"
            blockedReason = String(describing: reason)
        }

        let ladder = vm.compatibleSniperLadder(for: slot.id).map { cand -> MCPJSONValue in
            .object([
                "accelerator": .string(cand.accelerator.cliFlagValue),
                "request_high_mem": .bool(cand.requestHighMem),
                "require_80gb": .bool(cand.require80GB)
            ])
        }

        var obj: [String: MCPJSONValue] = [
            "slot_id": .string(slot.id.rawValue),
            "verdict": .string(verdictStr),
            "sniper_ladder": .array(ladder)
        ]
        if let blockedReason { obj["blocked_reason"] = .string(blockedReason) }
        if let portErr = vm.slotPortValidationError(for: slot.id) {
            obj["port_error"] = .string(String(describing: portErr))
        }
        return .json(MCPJSONValue.object(obj))
    }

    @MainActor
    private func handleListModels(vm: ComputeViewModel, args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let recipeFilter: ComputeRecipe?
        if let rawRecipe = args["recipe"]?.stringValue {
            guard let parsed = ComputeRecipe(rawValue: rawRecipe.lowercased()) else {
                return .error("Invalid recipe '\(rawRecipe)'. Expected 'llm' or 'comfyui'.")
            }
            recipeFilter = parsed
        } else {
            recipeFilter = nil
        }

        let builtIn = ComputeModelCatalog.builtInModels
            .filter { recipeFilter == nil || $0.recipe == recipeFilter }
            .map { spec -> MCPJSONValue in
                .object([
                    "id": .string(spec.id),
                    "display_name": .string(spec.displayName),
                    "recipe": .string(spec.recipe.rawValue),
                    "hf_repo_id": spec.hfRepoID.map { .string($0) } ?? .null,
                    "requires_hf_token": .bool(spec.requiresHFToken),
                    "is_favorite": .bool(vm.isFavoriteBuiltInModel(spec.id))
                ])
            }

        let custom = vm.savedCustomModels
            .filter { recipeFilter == nil || $0.recipe == recipeFilter }
            .map { entry -> MCPJSONValue in
                .object([
                    "repo_id": .string(entry.repoID),
                    "display_name": .string(entry.displayName),
                    "recipe": .string(entry.recipe.rawValue),
                    "is_favorite": .bool(vm.isFavoriteCustomModel(repoID: entry.repoID, recipe: entry.recipe))
                ])
            }

        var obj: [String: MCPJSONValue] = [
            "built_in_models": .array(builtIn),
            "custom_models": .array(custom)
        ]

        if let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            let limit = min(max(args["limit"]?.intValue ?? 8, 1), 20)
            do {
                let results = try await vm.searchHFModelsDirectly(query: query, limit: limit)
                let mapped: [MCPJSONValue] = results.map { item in
                    .object([
                        "repo_id": .string(item.repoID),
                        "downloads": .int(Int64(item.downloads)),
                        "likes": .int(Int64(item.likes)),
                        "is_gated": .bool(item.isGated)
                    ])
                }
                obj["hf_search_results"] = .array(mapped)
            } catch {
                obj["hf_search_error"] = .string(error.localizedDescription)
            }
        }

        return .json(MCPJSONValue.object(obj))
    }

    @MainActor
    private func handleGetDiagnostics(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }

        let bundle = vm.buildDiagnosticBundle(for: slot.id)
        let recent = vm.recentRuns.prefix(10).map { entry -> MCPJSONValue in
            .object([
                "id": .string(entry.id.uuidString),
                "title": .string(entry.title),
                "recipe": .string(entry.recipe.rawValue),
                "accelerator": .string(entry.draftSnapshot.accelerator.cliFlagValue),
                "local_port": .int(Int64(entry.draftSnapshot.localPort)),
                "estimated_cost_cu": .double(entry.estimatedCostCU),
                "duration_seconds": .int(Int64(entry.durationSeconds)),
                "outcome": .string(entry.outcome.rawValue)
            ])
        }
        return .json(MCPJSONValue.object([
            "slot_id": .string(slot.id.rawValue),
            "diagnostic_bundle": .string(bundle),
            "recent_runs": .array(recent)
        ]))
    }

    @MainActor
    private func handleRefresh(vm: ComputeViewModel, args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let target = args["target"]?.stringValue?.lowercased() ?? "usage_and_sessions"
        switch target {
        case "usage_and_sessions":
            if let acctID = args["account_id"]?.stringValue, !acctID.isEmpty {
                await vm.refreshUsageAndSessions(for: acctID)
            } else {
                await vm.refreshAllAccountsUsageAndSessions()
            }
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "target": .string(target),
                "account_count": .int(Int64(vm.accounts.count)),
                "external_session_count": .int(Int64(vm.externalSessionsByEndpoint.count))
            ]))
        case "environment":
            await vm.refreshEnvironmentSnapshot()
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "target": .string(target),
                "toolchain_ready": .bool(vm.toolchainReport?.isColabCLIReady ?? false)
            ]))
        case "toolchain":
            vm.recheckToolchain(returnToOverview: false)
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "target": .string(target),
                "message": .string("Triggered toolchain recheck")
            ]))
        default:
            return .error("Unknown refresh target '\(target)'. Expected 'usage_and_sessions', 'environment', or 'toolchain'.")
        }
    }

    // MARK: - 2. Slot & Draft Config Handlers

    @MainActor
    private func handleManageSlot(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        switch action {
        case "create":
            let recipe: ComputeRecipe
            if let raw = args["recipe"]?.stringValue {
                guard let parsed = ComputeRecipe(rawValue: raw.lowercased()) else {
                    return .error("Invalid recipe '\(raw)'")
                }
                recipe = parsed
            } else {
                recipe = .llm
            }
            let gpu: ColabAccelerator?
            if let raw = args["accelerator"]?.stringValue {
                guard let parsed = parseAccelerator(raw) else {
                    return .error("Invalid accelerator '\(raw)'")
                }
                gpu = parsed
            } else {
                gpu = nil
            }
            let accountID = args["account_id"]?.stringValue
            let preferredPort = args["local_port"]?.intValue
            let select = args["select"]?.boolValue ?? true
            switch vm.createSlot(recipe: recipe, accelerator: gpu, accountID: accountID, preferredPort: preferredPort, select: select) {
            case .success(let slot):
                return .json(MCPJSONValue.object(["ok": .bool(true), "slot": serializeSlot(slot, vm: vm)]))
            case .failure(let err):
                return .error("Failed to create slot: \(String(describing: err))")
            }

        case "select":
            let slot: ComputeSlotModel
            switch resolveSlot(vm: vm, args: args) {
            case .resolved(let s): slot = s
            case .error(let err): return err
            }
            switch vm.selectSlot(slot.id) {
            case .success:
                return .json(MCPJSONValue.object(["ok": .bool(true), "selected_slot_id": .string(slot.id.rawValue)]))
            case .failure(let err):
                return .error("Failed to select slot: \(String(describing: err))")
            }

        case "close":
            let slot: ComputeSlotModel
            switch resolveSlot(vm: vm, args: args) {
            case .resolved(let s): slot = s
            case .error(let err): return err
            }
            switch vm.closeSlot(slot.id) {
            case .success:
                return .json(MCPJSONValue.object(["ok": .bool(true), "closed_slot_id": .string(slot.id.rawValue)]))
            case .failure(let err):
                return .error("Cannot close slot '\(slot.id.rawValue)': \(String(describing: err))")
            }

        case "set_account":
            let slot: ComputeSlotModel
            switch resolveSlot(vm: vm, args: args) {
            case .resolved(let s): slot = s
            case .error(let err): return err
            }
            let accountID = args["account_id"]?.stringValue
            switch vm.setSlotAccount(slot.id, accountID: accountID) {
            case .success:
                return .json(MCPJSONValue.object(["ok": .bool(true), "slot": serializeSlot(slot, vm: vm)]))
            case .failure(let err):
                return .error("Failed to bind account: \(String(describing: err))")
            }

        case "auto_pick_port":
            if args["slot_id"]?.stringValue != nil {
                switch resolveSlot(vm: vm, args: args) {
                case .resolved(let s): _ = vm.selectSlot(s.id)
                case .error(let err): return err
                }
            }
            vm.autoPickFreePortForSelectedSlot()
            return .json(MCPJSONValue.object(["ok": .bool(true), "slot": serializeSlot(vm.selectedSlot, vm: vm)]))

        default:
            return .error("Unknown slot action '\(action)'")
        }
    }

    @MainActor
    private func handleConfigureSlot(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }

        if let recentRunID = args["load_recent_run_id"]?.stringValue {
            guard let uuid = UUID(uuidString: recentRunID),
                  let entry = vm.recentRuns.first(where: { $0.id == uuid })
            else {
                return .error("Recent run '\(recentRunID)' not found")
            }
            vm.loadRecentRun(entry, for: slot.id)
        }

        if let rawRecipe = args["recipe"]?.stringValue {
            guard let recipe = ComputeRecipe(rawValue: rawRecipe.lowercased()) else {
                return .error("Invalid recipe '\(rawRecipe)'")
            }
            vm.selectRecipe(recipe, for: slot.id)
        }
        if let rawGPU = args["accelerator"]?.stringValue {
            guard let gpu = parseAccelerator(rawGPU) else {
                return .error("Invalid accelerator '\(rawGPU)'")
            }
            vm.selectAccelerator(gpu, for: slot.id)
        }
        if let req80 = args["require_80gb"]?.boolValue {
            vm.setRequire80GB(req80, for: slot.id)
        }
        if let highMem = args["request_high_mem"]?.boolValue {
            vm.setRequestHighMem(highMem, for: slot.id)
        }
        if let mountDrive = args["mount_drive"]?.boolValue {
            vm.setMountDrive(mountDrive, for: slot.id)
        }
        if let modelID = args["model_id"]?.stringValue {
            guard let spec = ComputeModelCatalog.model(id: modelID) else {
                return .error("Unknown built-in model_id '\(modelID)'")
            }
            vm.selectBuiltInModel(spec, for: slot.id)
        }
        if let customRepo = args["custom_model_repo_id"]?.stringValue {
            vm.selectCustomModelRepo(customRepo, for: slot.id)
        }
        if let rawQuant = args["quantization"]?.stringValue {
            guard let quant = parseQuantization(rawQuant) else {
                return .error("Invalid quantization '\(rawQuant)'")
            }
            vm.selectQuantization(quant, for: slot.id)
        }
        if let rawCtx = args["context_length"]?.stringValue {
            guard let ctx = parseContextLength(rawCtx) else {
                return .error("Invalid context_length '\(rawCtx)'")
            }
            vm.selectContextLength(ctx, for: slot.id)
        }
        if let port = args["local_port"]?.intValue {
            vm.updatePortInputDraft(String(port), for: slot.id)
            vm.commitPortDraft(for: slot.id)
        }
        if let cfEnabled = args["cloudflare_enabled"]?.boolValue {
            vm.setCloudflareEnabled(cfEnabled, for: slot.id)
        }
        if let cfMinutes = args["cloudflare_exposure_minutes"]?.intValue {
            vm.setCloudflareExposureMinutes(cfMinutes, for: slot.id)
        }
        if let idleMinutes = args["idle_shutdown_minutes"]?.intValue {
            vm.setIdleShutdownMinutes(idleMinutes, for: slot.id)
        }
        if let saveBeforeShutdown = args["save_before_shutdown"]?.boolValue {
            vm.setSaveBeforeShutdown(saveBeforeShutdown, for: slot.id)
        }
        if let maxRunMinutes = args["max_run_minutes"]?.intValue {
            vm.guardsConfig.maxRunMinutes = maxRunMinutes
        }
        if let balanceFloorCU = args["balance_floor_cu"]?.doubleValue {
            vm.guardsConfig.balanceFloorCU = max(0, balanceFloorCU)
        }

        return .json(MCPJSONValue.object([
            "ok": .bool(true),
            "slot": serializeSlot(slot, vm: vm)
        ]))
    }

    @MainActor
    private func handleManageCustomModels(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        let recipe: ComputeRecipe
        if let raw = args["recipe"]?.stringValue {
            guard let parsed = ComputeRecipe(rawValue: raw.lowercased()) else {
                return .error("Invalid recipe '\(raw)'")
            }
            recipe = parsed
        } else {
            recipe = vm.selectedSlot.draftConfig.recipe
        }

        switch action {
        case "add":
            guard let repoID = args["repo_id"]?.stringValue, !repoID.isEmpty else {
                return .error("Missing required parameter 'repo_id'")
            }
            let displayName = args["display_name"]?.stringValue
            let selectNow = args["select_immediately"]?.boolValue ?? true
            let markFav = args["mark_favorite"]?.boolValue ?? false
            guard let added = vm.addCustomModel(
                repoID: repoID,
                displayName: displayName,
                recipe: recipe,
                selectImmediately: selectNow,
                markFavorite: markFav
            ) else {
                return .error("Invalid Hugging Face repo_id '\(repoID)'")
            }
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "repo_id": .string(added.repoID),
                "display_name": .string(added.displayName),
                "recipe": .string(added.recipe.rawValue)
            ]))

        case "remove":
            guard let repoID = args["repo_id"]?.stringValue, !repoID.isEmpty else {
                return .error("Missing required parameter 'repo_id'")
            }
            vm.removeCustomModel(repoID: repoID, recipe: recipe)
            return .json(MCPJSONValue.object(["ok": .bool(true), "removed_repo_id": .string(repoID)]))

        case "toggle_favorite":
            if let modelID = args["model_id"]?.stringValue, !modelID.isEmpty {
                vm.toggleFavoriteBuiltInModel(modelID)
                return .json(MCPJSONValue.object(["ok": .bool(true), "model_id": .string(modelID), "is_favorite": .bool(vm.isFavoriteBuiltInModel(modelID))]))
            }
            if let repoID = args["repo_id"]?.stringValue, !repoID.isEmpty {
                vm.toggleFavoriteCustomModel(repoID: repoID, displayName: args["display_name"]?.stringValue, recipe: recipe)
                return .json(MCPJSONValue.object(["ok": .bool(true), "repo_id": .string(repoID), "is_favorite": .bool(vm.isFavoriteCustomModel(repoID: repoID, recipe: recipe))]))
            }
            return .error("Provide either 'model_id' or 'repo_id' for toggle_favorite")

        default:
            return .error("Unknown custom model action '\(action)'")
        }
    }

    // MARK: - 3. Lifecycle Handlers

    @MainActor
    private func handleStartRun(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }

        if let switchAccountID = args["switch_account_id"]?.stringValue, !switchAccountID.isEmpty {
            vm.switchSlotAccountAndRetryAfter412(slotID: slot.id, toAccountID: switchAccountID, startImmediately: true)
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "action": .string("switch_account_and_start"),
                "slot": serializeSlot(slot, vm: vm)
            ]))
        }

        let confirmUnknownVRAM = args["confirm_unknown_vram"]?.boolValue ?? false
        vm.requestStartRun(for: slot.id, confirmUnknownVRAM: confirmUnknownVRAM)
        return .json(MCPJSONValue.object([
            "ok": .bool(true),
            "slot": serializeSlot(slot, vm: vm)
        ]))
    }

    @MainActor
    private func handleCancelRun(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        vm.cancelSlot(slot.id)
        return .json(MCPJSONValue.object(["ok": .bool(true), "slot": serializeSlot(slot, vm: vm)]))
    }

    @MainActor
    private func handleStopRun(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard args["confirm"]?.boolValue == true else {
            return .error("Refused destructive GPU stop without explicit 'confirm: true'. Re-call with confirm=true to stop and release billing GPU.")
        }
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        guard let endpoint = slot.pipelineMachine.activeEndpoint else {
            return .error("Slot '\(slot.id.rawValue)' has no active GPU endpoint to stop (state=\(describePipelineState(slot.pipelineMachine.state)))")
        }
        let saveToDrive = args["save_to_drive"]?.boolValue
        let token = UserReleaseToken(source: .stopConfirmationSheet, endpoint: endpoint)
        vm.stopSlot(slot.id, token: token, reason: .manualStop, saveToDrive: saveToDrive)
        return .json(MCPJSONValue.object([
            "ok": .bool(true),
            "stopped_endpoint": .string(endpoint),
            "slot": serializeSlot(slot, vm: vm)
        ]))
    }

    @MainActor
    private func handleRetryOrReset(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        switch action {
        case "retry_workload":
            vm.retryFailedWorkload(for: slot.id)
        case "skip_drive":
            vm.skipDriveAndRetryBootstrap(for: slot.id)
        case "reset":
            vm.resetSlotFromTerminalState(slot.id)
        case "rerun_after_session_lost":
            vm.rerunAfterSessionLost(for: slot.id)
        case "scan_reattach":
            vm.scanAndReattachAfterSessionLost(for: slot.id)
        default:
            return .error("Unknown retry/reset action '\(action)'")
        }
        return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string(action), "slot": serializeSlot(slot, vm: vm)]))
    }

    // MARK: - 4. Sniper Handlers

    @MainActor
    private func handleSniperConfigure(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        if let autoRetry = args["immediate_auto_retry"]?.boolValue {
            vm.setImmediateAutoRetryEnabled(autoRetry)
        }
        var updated = vm.sniperScheduleConfig
        if let rawCadence = args["cadence"]?.stringValue {
            guard let cadence = SniperCadence.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(rawCadence) == .orderedSame }) else {
                return .error("Invalid sniper cadence '\(rawCadence)'. Expected one of: \(SniperCadence.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            updated.cadence = cadence
        }
        if args["window_start_minute"] != nil || args["window_end_minute"] != nil || args["recurrence"] != nil {
            let startMin = args["window_start_minute"]?.intValue ?? updated.schedule.startMinute
            let endMin = args["window_end_minute"]?.intValue ?? updated.schedule.endMinute
            let recurrence: SniperRecurrence
            if let rawRec = args["recurrence"]?.stringValue {
                guard let parsed = SniperRecurrence(rawValue: rawRec.lowercased()) else {
                    return .error("Invalid recurrence '\(rawRec)'. Expected 'once' or 'daily'.")
                }
                recurrence = parsed
            } else {
                recurrence = updated.schedule.recurrence
            }
            guard let newSchedule = SniperWindowSchedule(startMinute: startMin, endMinute: endMin, recurrence: recurrence) else {
                return .error("Invalid sniper window (\(startMin)..\(endMin)); start and end must be 0..1439 with duration >= 15 minutes.")
            }
            updated.schedule = newSchedule
        }
        if let val = args["allow_fallback_tiers"]?.boolValue { updated.allowFallbackTiers = val }
        if let val = args["allow_relax_high_mem"]?.boolValue { updated.allowRelaxHighMem = val }
        if let val = args["keep_mac_awake"]?.boolValue { updated.keepMacAwakeInWindow = val }
        if let val = args["extend_idle_guard_on_grab"]?.boolValue { updated.extendIdleGuardOnGrab = val }
        if let val = args["max_window_attempts"]?.intValue { updated.maxWindowAttempts = val }

        vm.updateSniperScheduleConfig(updated)
        return .json(MCPJSONValue.object([
            "ok": .bool(true),
            "immediate_auto_retry": .bool(vm.immediateAutoRetryEnabled),
            "cadence": .string(vm.sniperScheduleConfig.cadence.rawValue),
            "window_start_minute": .int(Int64(vm.sniperScheduleConfig.schedule.startMinute)),
            "window_end_minute": .int(Int64(vm.sniperScheduleConfig.schedule.endMinute)),
            "recurrence": .string(vm.sniperScheduleConfig.schedule.recurrence.rawValue),
            "max_window_attempts": .int(Int64(vm.sniperScheduleConfig.maxWindowAttempts))
        ]))
    }

    @MainActor
    private func handleSniperControl(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        let confirmUnknownVRAM = args["confirm_unknown_vram"]?.boolValue ?? false

        switch action {
        case "start_windowed":
            vm.startWindowedSniper(for: slot.id, confirmUnknownVRAM: confirmUnknownVRAM)
        case "start_immediate":
            vm.startImmediateSniper(for: slot.id, confirmUnknownVRAM: confirmUnknownVRAM)
        case "trigger_now":
            vm.triggerSniperNow(for: slot.id)
        case "cancel":
            vm.cancelSniper(for: slot.id)
        case "dismiss":
            vm.dismissStoppedSniperToIdle(for: slot.id)
        default:
            return .error("Unknown sniper action '\(action)'")
        }
        return .json(MCPJSONValue.object([
            "ok": .bool(true),
            "action": .string(action),
            "slot": serializeSlot(slot, vm: vm)
        ]))
    }

    // MARK: - 5. Hot-Swap, Channels, Drive & Shuttle Handlers

    @MainActor
    private func handleHotSwapModel(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        let confirmUnknownVRAM = args["confirm_unknown_vram"]?.boolValue ?? false

        switch action {
        case "cancel":
            vm.cancelModelHotSwap(for: slot.id)
            return .json(MCPJSONValue.object(["ok": .bool(true), "slot": serializeSlot(slot, vm: vm)]))

        case "retry":
            vm.retryFailedModelSwap(confirmUnknownVRAM: confirmUnknownVRAM, for: slot.id)
            return .json(MCPJSONValue.object(["ok": .bool(true), "slot": serializeSlot(slot, vm: vm)]))

        case "evaluate", "start":
            let exec = slot.effectiveExecutionConfig
            let recipe: ComputeRecipe
            if let raw = args["recipe"]?.stringValue {
                guard let parsed = ComputeRecipe(rawValue: raw.lowercased()) else {
                    return .error("Invalid recipe '\(raw)'")
                }
                recipe = parsed
            } else {
                recipe = exec.recipe
            }
            let quant: QuantizationPreset
            if let raw = args["quantization"]?.stringValue {
                guard let parsed = parseQuantization(raw) else { return .error("Invalid quantization '\(raw)'") }
                quant = parsed
            } else {
                quant = exec.quantization
            }
            let ctx: ComputeContextLengthOption
            if let raw = args["context_length"]?.stringValue {
                guard let parsed = parseContextLength(raw) else { return .error("Invalid context_length '\(raw)'") }
                ctx = parsed
            } else {
                ctx = exec.contextLength
            }

            let targetModelID: String
            let targetCustomRepo: String?
            let targetDisplayName: String
            if let customRepo = args["custom_model_repo_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !customRepo.isEmpty {
                guard let canonical = CanonicalHFRepoID(customRepo) else {
                    return .error("Invalid Hugging Face repo '\(customRepo)'")
                }
                targetModelID = exec.modelID
                targetCustomRepo = canonical.value
                targetDisplayName = canonical.value
            } else if let builtInID = args["model_id"]?.stringValue, !builtInID.isEmpty {
                guard let spec = ComputeModelCatalog.model(id: builtInID) else {
                    return .error("Unknown built-in model_id '\(builtInID)'")
                }
                targetModelID = spec.id
                targetCustomRepo = nil
                targetDisplayName = spec.displayName
            } else {
                return .error("Provide either 'model_id' or 'custom_model_repo_id' for model hot-swap")
            }

            let target = ComputeModelSwapTarget(
                recipe: recipe,
                modelID: targetModelID,
                customModelRepoID: targetCustomRepo,
                quantization: quant,
                contextLength: ctx,
                displayName: targetDisplayName
            )
            let allowReload = args["allow_reload_current"]?.boolValue ?? false
            let verdict = vm.evaluateModelSwap(
                target,
                confirmedUnknownVRAM: confirmUnknownVRAM,
                allowReloadCurrent: allowReload,
                for: slot.id
            )
            if action == "evaluate" {
                return .json(MCPJSONValue.object([
                    "ok": .bool(true),
                    "allowed": .bool(verdict.isAllowed),
                    "verdict": .string(String(describing: verdict))
                ]))
            }
            let started = vm.startModelHotSwap(
                target: target,
                confirmedUnknownVRAM: confirmUnknownVRAM,
                allowReloadCurrent: allowReload,
                for: slot.id
            )
            return .json(MCPJSONValue.object([
                "ok": .bool(started),
                "verdict": .string(String(describing: verdict)),
                "slot": serializeSlot(slot, vm: vm)
            ]))

        default:
            return .error("Unknown hot-swap action '\(action)'")
        }
    }

    @MainActor
    private func handleManageChannels(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }

        switch action {
        case "force_reconnect":
            vm.forceReconnectNow(for: slot.id)
        case "retry_ssh":
            vm.retrySSHChannel(for: slot.id)
        case "enable_or_retry_cloudflare":
            vm.retryOrEnableCloudflareChannel(for: slot.id)
        case "close_public_exposure":
            vm.closeActivePublicExposure(expired: false, for: slot.id)
        case "retry_all":
            vm.retryAllChannels(for: slot.id)
        case "extend_watchdog":
            vm.extendActiveSessionWatchdog(for: slot.id)
        default:
            return .error("Unknown channel action '\(action)'")
        }
        return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string(action), "slot": serializeSlot(slot, vm: vm)]))
    }

    @MainActor
    private func handleDriveConsent(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        let action = args["action"]?.stringValue?.lowercased() ?? "status"
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        if slot.id != vm.selectedSlotID {
            _ = vm.selectSlot(slot.id)
        }
        switch action {
        case "status":
            break
        case "confirm":
            vm.confirmDriveConsentAuthorized()
        case "renew":
            vm.renewDriveConsentLink()
        case "skip":
            vm.skipDriveConsentAndContinue()
        default:
            return .error("Unknown drive consent action '\(action)'")
        }
        var obj: [String: MCPJSONValue] = [
            "ok": .bool(true),
            "slot_id": .string(slot.id.rawValue),
            "drive_consent_state": .string(describeDriveConsentState(slot.driveConsentMachine.state))
        ]
        if case .awaitingUserConsent = slot.driveConsentMachine.state,
           let authURL = slot.activeDriveChallenge?.authorizationURL?.absoluteString {
            obj["authorization_url"] = .string(authURL)
        }
        return .json(MCPJSONValue.object(obj))
    }

    @MainActor
    private func handleShuttle(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        let slot: ComputeSlotModel
        switch resolveSlot(vm: vm, args: args) {
        case .resolved(let s): slot = s
        case .error(let err): return err
        }
        switch action {
        case "park_keepalive":
            vm.parkForShuttle(mode: .keepalive, for: slot.id)
        case "park_offline":
            vm.parkForShuttle(mode: .offline, for: slot.id)
        case "resume_or_takeover":
            vm.resumeOrTakeoverFromShuttle(for: slot.id)
        default:
            return .error("Unknown shuttle action '\(action)'")
        }
        return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string(action), "slot": serializeSlot(slot, vm: vm)]))
    }

    // MARK: - 6. External Sessions, Accounts, Coding Agents & Lark Webhook

    @MainActor
    private func handleManageExternalSessions(vm: ComputeViewModel, args: [String: MCPJSONValue]) -> MCPToolCallResult {
        guard let action = args["action"]?.stringValue?.lowercased() else {
            return .error("Missing required parameter 'action'")
        }
        switch action {
        case "scan":
            vm.retryExternalSessionScan()
            return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string("scan")]))

        case "takeover":
            guard let ep = args["endpoint"]?.stringValue, !ep.isEmpty else {
                return .error("Missing required parameter 'endpoint'")
            }
            vm.requestTakeoverExternalSession(endpoint: ep)
            return .json(MCPJSONValue.object(["ok": .bool(true), "endpoint": .string(ep), "slot": serializeSlot(vm.selectedSlot, vm: vm)]))

        case "takeover_as_new_slot":
            guard let ep = args["endpoint"]?.stringValue, !ep.isEmpty else {
                return .error("Missing required parameter 'endpoint'")
            }
            vm.takeoverExternalSessionAsNewSlot(endpoint: ep)
            return .json(MCPJSONValue.object(["ok": .bool(true), "endpoint": .string(ep), "selected_slot": serializeSlot(vm.selectedSlot, vm: vm)]))

        case "stop":
            guard args["confirm"]?.boolValue == true else {
                return .error("Refused destructive external session stop without 'confirm: true'")
            }
            guard let ep = args["endpoint"]?.stringValue, !ep.isEmpty else {
                return .error("Missing required parameter 'endpoint'")
            }
            // Two-tap guard in UI: first call enters confirming, second executes stop.
            vm.handleExternalStopButton(endpoint: ep)
            vm.handleExternalStopButton(endpoint: ep)
            return .json(MCPJSONValue.object(["ok": .bool(true), "stopping_endpoint": .string(ep)]))

        case "stop_all":
            guard args["confirm"]?.boolValue == true else {
                return .error("Refused destructive stop_all without 'confirm: true'")
            }
            vm.handleExternalStopAllButton()
            vm.handleExternalStopAllButton()
            return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string("stop_all")]))

        default:
            return .error("Unknown external session action '\(action)'")
        }
    }

    @MainActor
    private func handleManageAccounts(vm: ComputeViewModel, args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let action = args["action"]?.stringValue?.lowercased() ?? "list"
        switch action {
        case "list":
            let profiles = vm.accountLoadProfiles()
            let items: [MCPJSONValue] = vm.accounts.map { acct in
                let prof = profiles.first { $0.accountID == acct.id }
                var obj: [String: MCPJSONValue] = [
                    "account_id": .string(acct.id),
                    "email": .string(acct.email),
                    "is_active_default": .bool(acct.isActive),
                    "active_slot_count": .int(Int64(vm.activeSlotCount(forAccount: acct.id))),
                    "total_active_rate_cu_per_hour": .double(vm.totalActiveRateCUPerHour(forAccount: acct.id))
                ]
                if let usage = vm.usageSnapshot(for: acct.id) {
                    obj["balance_cu"] = .double(usage.balanceCU)
                }
                if let prof {
                    obj["funding_tier"] = .string(String(describing: prof.fundingTier))
                }
                return .object(obj)
            }
            return .json(MCPJSONValue.object(["accounts": .array(items)]))

        case "switch_default":
            guard let acctID = args["account_id"]?.stringValue, !acctID.isEmpty else {
                return .error("Missing required parameter 'account_id'")
            }
            vm.switchDefaultAccountInline(to: acctID)
            return .json(MCPJSONValue.object(["ok": .bool(true), "account_id": .string(acctID)]))

        case "adopt_keyring":
            vm.adoptExistingKeyringAccount()
            return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string("adopt_keyring")]))

        case "oauth_begin":
            let reauthID = args["account_id"]?.stringValue
            vm.beginOAuthAccountFlow(reauthorizingAccountID: reauthID)
            // Poll briefly for the OAuth URL to become available.
            for _ in 0..<25 {
                if case .awaitingCode(let url, _) = vm.oauthPhase {
                    return .json(MCPJSONValue.object([
                        "ok": .bool(true),
                        "authorization_url": .string(url.absoluteString)
                    ]))
                }
                if case .failed(let msg) = vm.oauthPhase {
                    return .error("OAuth initialization failed: \(msg)")
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return .json(MCPJSONValue.object(["ok": .bool(true), "phase": .string("requesting_url")]))

        case "oauth_submit_code":
            guard let code = args["code"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
                return .error("Missing required parameter 'code'")
            }
            vm.submitOAuthAuthorizationCode(code, reauthorizingAccountID: args["account_id"]?.stringValue)
            return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string("oauth_submit_code")]))

        case "oauth_cancel":
            vm.cancelOAuthFlow()
            return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string("oauth_cancel")]))

        default:
            return .error("Unknown account action '\(action)'. Note: account removal is intentionally disabled via MCP.")
        }
    }

    @MainActor
    private func handleManageCodingAgents(vm: ComputeViewModel, args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let action = args["action"]?.stringValue?.lowercased() ?? "status"
        switch action {
        case "status":
            await vm.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
            let items: [MCPJSONValue] = CodingAgentKind.allCases.map { agent in
                let st = vm.codingAgentStatuses[agent]
                return .object([
                    "agent": .string(agent.rawValue),
                    "display_name": .string(agent.displayName),
                    "installed": .bool(st?.isInstalled == true),
                    "enabled": .bool(vm.agentPreferences.enabledAgents.contains(agent))
                ])
            }
            return .json(MCPJSONValue.object([
                "agents": .array(items),
                "auto_import_on_ready": .bool(vm.agentPreferences.autoImportOnReady),
                "auto_cleanup_on_stop": .bool(vm.agentPreferences.autoCleanupOnStop),
                "owner_slot_id": vm.coordinator.codingAgentOwnerSlotID.map { .string($0.rawValue) } ?? .null
            ]))

        case "toggle_agent":
            guard let raw = args["agent"]?.stringValue,
                  let agent = CodingAgentKind.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame })
            else {
                return .error("Invalid or missing 'agent'. Expected one of: \(CodingAgentKind.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            vm.toggleCodingAgentEnabled(agent)
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "agent": .string(agent.rawValue),
                "enabled": .bool(vm.agentPreferences.enabledAgents.contains(agent))
            ]))

        case "set_auto_import":
            guard let enabled = args["enabled"]?.boolValue else { return .error("Missing boolean 'enabled'") }
            vm.agentPreferences.autoImportOnReady = enabled
            return .json(MCPJSONValue.object(["ok": .bool(true), "auto_import_on_ready": .bool(enabled)]))

        case "set_auto_cleanup":
            guard let enabled = args["enabled"]?.boolValue else { return .error("Missing boolean 'enabled'") }
            vm.setCodingAgentAutoCleanup(enabled)
            return .json(MCPJSONValue.object(["ok": .bool(true), "auto_cleanup_on_stop": .bool(enabled)]))

        case "claim_ownership", "transfer_ownership", "release_ownership", "import_selected":
            let slot: ComputeSlotModel
            switch resolveSlot(vm: vm, args: args) {
            case .resolved(let s): slot = s
            case .error(let err): return err
            }
            switch action {
            case "claim_ownership":
                switch vm.claimCodingAgentOwnership(for: slot.id) {
                case .success: return .json(MCPJSONValue.object(["ok": .bool(true), "owner_slot_id": .string(slot.id.rawValue)]))
                case .failure(let err): return .error("Failed claiming ownership: \(String(describing: err))")
                }
            case "transfer_ownership":
                switch vm.transferCodingAgentOwnership(to: slot.id) {
                case .success: return .json(MCPJSONValue.object(["ok": .bool(true), "owner_slot_id": .string(slot.id.rawValue)]))
                case .failure(let err): return .error("Failed transferring ownership: \(String(describing: err))")
                }
            case "release_ownership":
                _ = vm.releaseCodingAgentOwnership(for: slot.id)
                return .json(MCPJSONValue.object(["ok": .bool(true)]))
            default:
                vm.importSelectedCodingAgents(for: slot.id)
                return .json(MCPJSONValue.object(["ok": .bool(true), "slot_id": .string(slot.id.rawValue)]))
            }

        case "cleanup":
            vm.cleanupCodingAgents(agents: nil)
            return .json(MCPJSONValue.object(["ok": .bool(true), "action": .string("cleanup")]))

        default:
            return .error("Unknown coding agents action '\(action)'")
        }
    }

    @MainActor
    private func handleLarkWebhook(vm: ComputeViewModel, args: [String: MCPJSONValue]) async -> MCPToolCallResult {
        let action = args["action"]?.stringValue?.lowercased() ?? "status"
        switch action {
        case "status":
            return .json(MCPJSONValue.object([
                "provider": .string(vm.larkWebhookConfig.provider.rawValue),
                "enabled": .bool(vm.larkWebhookConfig.enabled),
                "has_url": .bool(vm.hasLarkWebhookURL),
                "url_preview": vm.secretMetadata[.larkWebhookURL]?.maskedPreview.map { .string($0) } ?? .null,
                "has_signing_secret": .bool(vm.hasLarkWebhookSecret),
                "notify_on_sniper_acquire": .bool(vm.larkWebhookConfig.notifyOnSniperAcquire),
                "notify_on_manual_acquire": .bool(vm.larkWebhookConfig.notifyOnManualAcquire),
                "notify_on_runtime_ready": .bool(vm.larkWebhookConfig.notifyOnRuntimeReady),
                "notify_on_reclaim": .bool(vm.larkWebhookConfig.notifyOnReclaim),
                "notify_on_error": .bool(vm.larkWebhookConfig.notifyOnError),
                "proxy_route": .string(vm.larkWebhookConfig.proxyRoute.rawValue),
                "last_delivery": describeWebhookPhase(vm.larkWebhookDeliveryPhase)
            ]))

        case "configure":
            var updated = vm.larkWebhookConfig
            if let rawProvider = args["provider"]?.stringValue {
                guard let parsed = ColabWebhookProvider(rawValue: rawProvider.lowercased()) else {
                    return .error("Invalid provider '\(rawProvider)'. Expected 'lark', 'discord', 'wecom', or 'dingtalk'.")
                }
                updated.provider = parsed
            }
            if let v = args["enabled"]?.boolValue { updated.enabled = v }
            if let v = args["notify_on_sniper_acquire"]?.boolValue { updated.notifyOnSniperAcquire = v }
            if let v = args["notify_on_manual_acquire"]?.boolValue { updated.notifyOnManualAcquire = v }
            if let v = args["notify_on_runtime_ready"]?.boolValue { updated.notifyOnRuntimeReady = v }
            if let v = args["notify_on_reclaim"]?.boolValue { updated.notifyOnReclaim = v }
            if let v = args["notify_on_error"]?.boolValue { updated.notifyOnError = v }
            if let rawRoute = args["proxy_route"]?.stringValue {
                guard let parsed = ColabLarkWebhookProxyRoute(rawValue: rawRoute) else {
                    return .error("Invalid proxy_route '\(rawRoute)'. Expected 'systemDirect' or 'followAppProxy'.")
                }
                updated.proxyRoute = parsed
            }
            vm.updateLarkWebhookConfig(updated)
            return .json(MCPJSONValue.object([
                "ok": .bool(true),
                "provider": .string(vm.larkWebhookConfig.provider.rawValue),
                "enabled": .bool(vm.larkWebhookConfig.enabled),
                "notify_on_sniper_acquire": .bool(vm.larkWebhookConfig.notifyOnSniperAcquire),
                "notify_on_manual_acquire": .bool(vm.larkWebhookConfig.notifyOnManualAcquire),
                "notify_on_runtime_ready": .bool(vm.larkWebhookConfig.notifyOnRuntimeReady),
                "notify_on_reclaim": .bool(vm.larkWebhookConfig.notifyOnReclaim),
                "notify_on_error": .bool(vm.larkWebhookConfig.notifyOnError),
                "proxy_route": .string(vm.larkWebhookConfig.proxyRoute.rawValue)
            ]))

        case "test":
            let result = await vm.sendLarkWebhookTest()
            switch result {
            case .success:
                return .json(MCPJSONValue.object([
                    "ok": .bool(true),
                    "delivered": .bool(true),
                    "last_delivery": describeWebhookPhase(vm.larkWebhookDeliveryPhase)
                ]))
            case .failure(let err):
                return .error("Lark webhook test failed: \(err.localizedDescription)")
            }

        default:
            return .error("Unknown lark webhook action '\(action)'. Expected 'status', 'configure', or 'test'.")
        }
    }

    // MARK: - Tool Schema Catalog

    public static let toolDefinitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "colab_get_status",
            description: "Get live Himalaya Colab status across all slots (or a specific slot_id), accounts, balances, external sessions, sniper state, toolchain, and Lark webhook status.",
            inputSchema: MCPSchema.object(properties: [
                "slot_id": MCPSchema.string("Optional slot ID filter (defaults to all slots)")
            ]),
            annotations: MCPToolAnnotations(title: "Get Colab Status", readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_get_launch_gate",
            description: "Evaluate launch gate readiness, port conflicts, and compatible sniper fallback ladder for a slot.",
            inputSchema: MCPSchema.object(properties: [
                "slot_id": MCPSchema.string("Target slot ID (defaults to currently selected slot)")
            ]),
            annotations: MCPToolAnnotations(title: "Check Launch Gate", readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_list_models",
            description: "List built-in Colab models, saved custom Hugging Face models, favorites, and optionally search Hugging Face Hub.",
            inputSchema: MCPSchema.object(properties: [
                "recipe": MCPSchema.string("Filter by recipe", enumValues: ["llm", "comfyui", "notebook"]),
                "query": MCPSchema.string("Optional live Hugging Face search query"),
                "limit": MCPSchema.integer("Max Hugging Face search results (1-20)", minimum: 1, maximum: 20)
            ]),
            annotations: MCPToolAnnotations(title: "List Colab Models", readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_get_diagnostics",
            description: "Build a redacted diagnostic bundle and recent run history for a Colab slot.",
            inputSchema: MCPSchema.object(properties: [
                "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)")
            ]),
            annotations: MCPToolAnnotations(title: "Get Colab Diagnostics", readOnlyHint: true, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_refresh",
            description: "Refresh Colab account balances/remote sessions, full environment snapshot, or toolchain detection.",
            inputSchema: MCPSchema.object(properties: [
                "target": MCPSchema.string("What to refresh", enumValues: ["usage_and_sessions", "environment", "toolchain"]),
                "account_id": MCPSchema.string("Optional specific account ID when refreshing usage_and_sessions")
            ]),
            annotations: MCPToolAnnotations(title: "Refresh Colab State", readOnlyHint: false, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_manage_slot",
            description: "Create, select, close an idle slot, bind/unbind a Google account, or auto-pick a collision-free local port.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Slot operation", enumValues: ["create", "select", "close", "set_account", "auto_pick_port"]),
                    "slot_id": MCPSchema.string("Target slot ID for select/close/set_account/auto_pick_port"),
                    "recipe": MCPSchema.string("Recipe when creating a slot", enumValues: ["llm", "comfyui", "notebook"]),
                    "accelerator": MCPSchema.string("GPU when creating a slot", enumValues: ["t4", "l4", "a100", "h100", "g4"]),
                    "account_id": MCPSchema.string("Account ID to bind (omit or null to unbind on set_account)"),
                    "local_port": MCPSchema.integer("Preferred local port when creating a slot", minimum: 1024, maximum: 65535),
                    "select": MCPSchema.boolean("Whether to select the newly created slot (default true)")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Manage Colab Slot", readOnlyHint: false, destructiveHint: false)
        ),
        MCPToolDefinition(
            name: "colab_configure_slot",
            description: "Update a slot's draft configuration (recipe, GPU, model, quantization, context length, local port, Cloudflare exposure, idle guard, cost guards, or load a recent run).",
            inputSchema: MCPSchema.object(properties: [
                "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)"),
                "load_recent_run_id": MCPSchema.string("Optional recent run UUID to preload before applying overrides"),
                "recipe": MCPSchema.string("Workload recipe", enumValues: ["llm", "comfyui", "notebook"]),
                "accelerator": MCPSchema.string("Target GPU", enumValues: ["t4", "l4", "a100", "h100", "g4"]),
                "require_80gb": MCPSchema.boolean("Require 80GB VRAM when requesting A100"),
                "request_high_mem": MCPSchema.boolean("Request High-RAM Colab runtime"),
                "mount_drive": MCPSchema.boolean("Mount Google Drive during bootstrap"),
                "model_id": MCPSchema.string("Built-in catalog model ID"),
                "custom_model_repo_id": MCPSchema.string("Custom Hugging Face repo ID (owner/repo)"),
                "quantization": MCPSchema.string("Quantization preset (e.g. auto, Q4_K_M, Q6_K, Q8_0)"),
                "context_length": MCPSchema.string("Context window preset (e.g. auto, 32K, 64K, 128K, 256K, 512K, 1M)"),
                "local_port": MCPSchema.integer("Local SSH forward port", minimum: 1024, maximum: 65535),
                "cloudflare_enabled": MCPSchema.boolean("Enable Cloudflare public tunnel"),
                "cloudflare_exposure_minutes": MCPSchema.integer("Public tunnel duration in minutes (0 = session lifetime)", minimum: 0),
                "idle_shutdown_minutes": MCPSchema.integer("Idle auto-shutdown minutes (0 = never)", minimum: 0),
                "save_before_shutdown": MCPSchema.boolean("Save artifacts to Drive before shutdown"),
                "max_run_minutes": MCPSchema.integer("Global cost guard max run minutes (0 = unlimited)", minimum: 0),
                "balance_floor_cu": MCPSchema.number("Global balance floor in CU (0 = disabled)")
            ]),
            annotations: MCPToolAnnotations(title: "Configure Colab Slot", readOnlyHint: false, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_manage_custom_models",
            description: "Add or remove custom Hugging Face models or toggle model favorites.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Action", enumValues: ["add", "remove", "toggle_favorite"]),
                    "recipe": MCPSchema.string("Recipe", enumValues: ["llm", "comfyui", "notebook"]),
                    "repo_id": MCPSchema.string("Hugging Face repo ID (owner/repo)"),
                    "model_id": MCPSchema.string("Built-in model ID (for toggle_favorite)"),
                    "display_name": MCPSchema.string("Optional custom display name"),
                    "select_immediately": MCPSchema.boolean("Select model immediately after adding (default true)"),
                    "mark_favorite": MCPSchema.boolean("Mark as favorite when adding")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Manage Custom Models", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_start_run",
            description: "Start a Colab GPU run on a slot (or switch account and retry after HTTP 412 concurrency limit).",
            inputSchema: MCPSchema.object(properties: [
                "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)"),
                "confirm_unknown_vram": MCPSchema.boolean("Explicitly proceed if custom model VRAM is unknown"),
                "switch_account_id": MCPSchema.string("Optional account ID to switch to and retry immediately after 412")
            ]),
            annotations: MCPToolAnnotations(title: "Start Colab Run", readOnlyHint: false, destructiveHint: false)
        ),
        MCPToolDefinition(
            name: "colab_cancel_run",
            description: "Cancel an in-flight preflight, allocation, or bootstrap on a slot.",
            inputSchema: MCPSchema.object(properties: [
                "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)")
            ]),
            annotations: MCPToolAnnotations(title: "Cancel Colab Run", readOnlyHint: false, destructiveHint: false)
        ),
        MCPToolDefinition(
            name: "colab_stop_run",
            description: "DESTRUCTIVE: Stop and verify release of a live billed Colab GPU on a slot. Requires confirm=true.",
            inputSchema: MCPSchema.object(
                properties: [
                    "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)"),
                    "confirm": MCPSchema.boolean("Must be true to authorize stopping the billed GPU"),
                    "save_to_drive": MCPSchema.boolean("Optional override for saving to Google Drive before shutdown")
                ],
                required: ["confirm"]
            ),
            annotations: MCPToolAnnotations(title: "Stop Colab GPU", readOnlyHint: false, destructiveHint: true)
        ),
        MCPToolDefinition(
            name: "colab_retry_or_reset",
            description: "Retry a failed workload, skip Drive mount and retry bootstrap, reset a terminal slot to idle, rerun after session lost, or scan and reattach.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Recovery action", enumValues: ["retry_workload", "skip_drive", "reset", "rerun_after_session_lost", "scan_reattach"]),
                    "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Recover or Reset Colab Slot", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_sniper_configure",
            description: "Configure GPU Sniper schedule window, cadence, fallback tiers, high-mem relaxation, keep-awake, max attempts, and immediate auto-retry.",
            inputSchema: MCPSchema.object(properties: [
                "cadence": MCPSchema.string("Probing cadence", enumValues: SniperCadence.allCases.map(\.rawValue)),
                "window_start_minute": MCPSchema.integer("Window start minute of day (0-1439)", minimum: 0, maximum: 1439),
                "window_end_minute": MCPSchema.integer("Window end minute of day (0-1439)", minimum: 0, maximum: 1439),
                "recurrence": MCPSchema.string("Schedule recurrence", enumValues: ["once", "daily"]),
                "allow_fallback_tiers": MCPSchema.boolean("Allow falling back to lower GPU tiers"),
                "allow_relax_high_mem": MCPSchema.boolean("Allow relaxing High-RAM requirement"),
                "keep_mac_awake": MCPSchema.boolean("Keep Mac awake during sniper window"),
                "extend_idle_guard_on_grab": MCPSchema.boolean("Extend idle guard when sniper grabs GPU"),
                "max_window_attempts": MCPSchema.integer("Max attempts per sniper window (1-360)", minimum: 1, maximum: 360),
                "immediate_auto_retry": MCPSchema.boolean("Auto-arm immediate sniper when manual start hits capacity exhaustion")
            ]),
            annotations: MCPToolAnnotations(title: "Configure GPU Sniper", readOnlyHint: false, idempotentHint: true)
        ),
        MCPToolDefinition(
            name: "colab_sniper_control",
            description: "Start windowed or immediate GPU Sniper, trigger an immediate probe now, cancel an active sniper, or dismiss a stopped sniper.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Sniper action", enumValues: ["start_windowed", "start_immediate", "trigger_now", "cancel", "dismiss"]),
                    "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)"),
                    "confirm_unknown_vram": MCPSchema.boolean("Confirm proceeding with unknown VRAM when arming sniper")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Control GPU Sniper", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_hot_swap_model",
            description: "Evaluate, start, cancel, or retry an in-place model hot-swap on a running Colab GPU without releasing the GPU.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Hot-swap action", enumValues: ["evaluate", "start", "cancel", "retry"]),
                    "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)"),
                    "recipe": MCPSchema.string("Target recipe", enumValues: ["llm", "comfyui", "notebook"]),
                    "model_id": MCPSchema.string("Built-in target model ID"),
                    "custom_model_repo_id": MCPSchema.string("Custom Hugging Face target repo ID"),
                    "quantization": MCPSchema.string("Target quantization preset"),
                    "context_length": MCPSchema.string("Target context length preset"),
                    "confirm_unknown_vram": MCPSchema.boolean("Proceed when target VRAM is unknown"),
                    "allow_reload_current": MCPSchema.boolean("Allow reloading the currently active model")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Hot-Swap Colab Model", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_manage_channels",
            description: "Manage SSH and Cloudflare exposure channels or extend the active session watchdog.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Channel operation", enumValues: ["force_reconnect", "retry_ssh", "enable_or_retry_cloudflare", "close_public_exposure", "retry_all", "extend_watchdog"]),
                    "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Manage Colab Channels", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_drive_consent",
            description: "Inspect Google Drive mount OAuth consent URL, confirm authorization, renew link, or skip Drive mount.",
            inputSchema: MCPSchema.object(properties: [
                "action": MCPSchema.string("Drive consent action", enumValues: ["status", "confirm", "renew", "skip"]),
                "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)")
            ]),
            annotations: MCPToolAnnotations(title: "Manage Drive Consent", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_shuttle",
            description: "Park a running Colab GPU for cross-machine shuttle (keepalive or offline) or resume/take over a parked session.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("Shuttle action", enumValues: ["park_keepalive", "park_offline", "resume_or_takeover"]),
                    "slot_id": MCPSchema.string("Target slot ID (defaults to selected slot)")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Colab Shuttle Park/Resume", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_manage_external_sessions",
            description: "Scan, take over (into current or new slot), or stop external/orphan Colab sessions. Stopping requires confirm=true.",
            inputSchema: MCPSchema.object(
                properties: [
                    "action": MCPSchema.string("External session action", enumValues: ["scan", "takeover", "takeover_as_new_slot", "stop", "stop_all"]),
                    "endpoint": MCPSchema.string("Target external endpoint ID (required for takeover/takeover_as_new_slot/stop)"),
                    "confirm": MCPSchema.boolean("Must be true for destructive stop/stop_all actions")
                ],
                required: ["action"]
            ),
            annotations: MCPToolAnnotations(title: "Manage External Colab Sessions", readOnlyHint: false, destructiveHint: true)
        ),
        MCPToolDefinition(
            name: "colab_manage_accounts",
            description: "List Colab accounts with load profiles, switch default account, adopt keyring account, or drive interactive OAuth login (account deletion is disabled via MCP).",
            inputSchema: MCPSchema.object(properties: [
                "action": MCPSchema.string("Account action", enumValues: ["list", "switch_default", "adopt_keyring", "oauth_begin", "oauth_submit_code", "oauth_cancel"]),
                "account_id": MCPSchema.string("Target account ID (for switch_default or OAuth reauthorization)"),
                "code": MCPSchema.string("OAuth authorization code (for oauth_submit_code)")
            ]),
            annotations: MCPToolAnnotations(title: "Manage Colab Accounts", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_manage_coding_agents",
            description: "Inspect or configure Coding Agent bindings (Claude Code, Codex, etc.), manage slot ownership, and import or clean up local agent configs.",
            inputSchema: MCPSchema.object(properties: [
                "action": MCPSchema.string("Action", enumValues: ["status", "toggle_agent", "set_auto_import", "set_auto_cleanup", "claim_ownership", "transfer_ownership", "release_ownership", "import_selected", "cleanup"]),
                "agent": MCPSchema.string("Coding agent identifier for toggle_agent"),
                "enabled": MCPSchema.boolean("Boolean flag for set_auto_import/set_auto_cleanup"),
                "slot_id": MCPSchema.string("Target slot ID for ownership/import actions")
            ]),
            annotations: MCPToolAnnotations(title: "Manage Coding Agent Bindings", readOnlyHint: false)
        ),
        MCPToolDefinition(
            name: "colab_lark_webhook",
            description: "Inspect multi-platform compute webhook status (Lark/Feishu, Discord, WeCom, DingTalk; redacted, never exposes plaintext URL/secret), configure provider/event triggers/proxy route, or send a live test push.",
            inputSchema: MCPSchema.object(properties: [
                "action": MCPSchema.string("Webhook action", enumValues: ["status", "configure", "test"]),
                "provider": MCPSchema.string("Target webhook platform", enumValues: ["lark", "discord", "wecom", "dingtalk"]),
                "enabled": MCPSchema.boolean("Enable or disable compute webhook notifications"),
                "notify_on_sniper_acquire": MCPSchema.boolean("Push immediately when GPU Sniper acquires a GPU"),
                "notify_on_manual_acquire": MCPSchema.boolean("Also push when manual Start acquires a GPU"),
                "notify_on_runtime_ready": MCPSchema.boolean("Push a follow-up message when runtime becomes ready with access URLs"),
                "notify_on_reclaim": MCPSchema.boolean("Push when Colab reclaims the instance (404), tunnel drops, or idle/balance/max-run protection auto-stops it"),
                "notify_on_error": MCPSchema.boolean("Push on workload/Drive failure, model hot-swap failure, channel loss, manual launch failure, or Sniper abnormal halt"),
                "proxy_route": MCPSchema.string("Network route for webhook push", enumValues: ["systemDirect", "followAppProxy"])
            ]),
            annotations: MCPToolAnnotations(title: "Colab Webhook Notifications", readOnlyHint: false)
        )
    ]

    public static let supportedToolNames: Set<String> = Set(toolDefinitions.map(\.name))
}
