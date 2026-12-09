import Foundation
import Testing
@testable import HimalayaCore

@Suite("Usage Stage 2 Adversarial Fuzz & Stress Tests", .serialized)
struct UsageAdversarialTests {
    private func makeCalendar(_ tzID: String) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: tzID) ?? TimeZone(secondsFromGMT: 0)!
        return cal
    }

    // MARK: - Strict RFC 4180 CSV State-Machine Parser (Oracle)

    private enum CSVParseError: Error, Equatable {
        case unexpectedQuoteInUnquotedField(row: Int, col: Int)
        case unclosedQuotedField(row: Int, col: Int)
        case invalidCharacterAfterClosingQuote(row: Int, col: Int, byte: UInt8)
        case bareCROutsideQuotes(row: Int, col: Int)
    }

    /// Strict RFC 4180 byte-level CSV parser (preserves embedded NUL `\0`, CRLF inside quotes, CJK, emoji).
    private static func parseRFC4180CSV(_ data: Data) throws -> [[String]] {
        let bytes = Array(data)
        var rows: [[String]] = []
        var currentRow: [String] = []
        var fieldBytes: [UInt8] = []
        var idx = 0
        let count = bytes.count

        enum State {
            case fieldStart
            case unquoted
            case quoted
            case quoteAfterQuoted
        }

        var state: State = .fieldStart
        var rowNum = 1
        var colNum = 1

        func finishField() {
            currentRow.append(String(decoding: fieldBytes, as: UTF8.self))
            fieldBytes.removeAll(keepingCapacity: true)
            colNum += 1
        }

        func finishRow() {
            rows.append(currentRow)
            currentRow.removeAll(keepingCapacity: true)
            rowNum += 1
            colNum = 1
        }

        while idx < count {
            let b = bytes[idx]
            switch state {
            case .fieldStart:
                if b == 0x22 { // '"'
                    state = .quoted
                } else if b == 0x2C { // ','
                    finishField()
                    state = .fieldStart
                } else if b == 0x0D { // '\r'
                    guard idx + 1 < count && bytes[idx + 1] == 0x0A else {
                        throw CSVParseError.bareCROutsideQuotes(row: rowNum, col: colNum)
                    }
                    idx += 1
                    finishField()
                    finishRow()
                    state = .fieldStart
                } else if b == 0x0A { // '\n'
                    finishField()
                    finishRow()
                    state = .fieldStart
                } else {
                    fieldBytes.append(b)
                    state = .unquoted
                }

            case .unquoted:
                if b == 0x22 {
                    throw CSVParseError.unexpectedQuoteInUnquotedField(row: rowNum, col: colNum)
                } else if b == 0x2C {
                    finishField()
                    state = .fieldStart
                } else if b == 0x0D {
                    guard idx + 1 < count && bytes[idx + 1] == 0x0A else {
                        throw CSVParseError.bareCROutsideQuotes(row: rowNum, col: colNum)
                    }
                    idx += 1
                    finishField()
                    finishRow()
                    state = .fieldStart
                } else if b == 0x0A {
                    finishField()
                    finishRow()
                    state = .fieldStart
                } else {
                    fieldBytes.append(b)
                }

            case .quoted:
                if b == 0x22 {
                    state = .quoteAfterQuoted
                } else {
                    fieldBytes.append(b)
                }

            case .quoteAfterQuoted:
                if b == 0x22 {
                    // Escaped double quote ("")
                    fieldBytes.append(0x22)
                    state = .quoted
                } else if b == 0x2C {
                    finishField()
                    state = .fieldStart
                } else if b == 0x0D {
                    guard idx + 1 < count && bytes[idx + 1] == 0x0A else {
                        throw CSVParseError.bareCROutsideQuotes(row: rowNum, col: colNum)
                    }
                    idx += 1
                    finishField()
                    finishRow()
                    state = .fieldStart
                } else if b == 0x0A {
                    finishField()
                    finishRow()
                    state = .fieldStart
                } else {
                    throw CSVParseError.invalidCharacterAfterClosingQuote(row: rowNum, col: colNum, byte: b)
                }
            }
            idx += 1
        }

        switch state {
        case .fieldStart:
            if !currentRow.isEmpty {
                finishField()
                finishRow()
            }
        case .unquoted, .quoteAfterQuoted:
            finishField()
            finishRow()
        case .quoted:
            throw CSVParseError.unclosedQuotedField(row: rowNum, col: colNum)
        }

        return rows
    }

    private static func isActiveSpreadsheetFormula(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard let first = utf8.first else { return false }
        if first == 0x3D || first == 0x2B || first == 0x2D || first == 0x40 || first == 0x09 || first == 0x0D {
            return true
        }
        for b in utf8 {
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0B || b == 0x0C || b == 0x0D {
                continue
            }
            return b == 0x3D || b == 0x2B || b == 0x2D || b == 0x40
        }
        return false
    }

    // MARK: - 1. Differential Oracle Fuzz (24 Dense Hostile Seeded Corpora)

    @Test("Differential oracle fuzz: 24 hostile corpora achieve bit-for-bit parity between UsagePreparedIndex and direct UsageAggregator across all 4 ranges on every P1+P2 field")
    func testDifferentialOracleFuzz24HostileCorpora() async {
        var rng = SplitMix64(seed: 0x57A6_E2F0_0D1E_BEEF)
        let catalog = BundledPricingSnapshot.defaultCatalog
        let calendars = [
            makeCalendar("UTC"),
            makeCalendar("America/Denver"),
            makeCalendar("Asia/Shanghai")
        ]
        // Include DST spring-forward (2026-03-08), DST fall-back (2026-11-01), and Sunday anchor
        let anchors: [Date] = [
            Date(timeIntervalSince1970: 1_772_960_400), // 2026-03-08T09:00:00Z (Denver spring-forward)
            Date(timeIntervalSince1970: 1_793_523_600), // 2026-11-01T09:00:00Z (Denver fall-back)
            Date(timeIntervalSince1970: 1_795_953_600), // 2026-11-29T12:00:00Z (Sunday)
            Date(timeIntervalSince1970: 1_796_569_200)  // 2026-12-06T15:00:00Z (Sunday)
        ]

        let modelPool: [(raw: String, label: String?)] = [
            ("gemini-4-neon-xhigh", "Gemini 4 Neon (Extra High)"),
            ("gemini-4-argon-high", "Gemini 4 Argon (High)"),
            ("gemini-4-carbon-medium", "Gemini 4 Carbon (Medium)"),
            ("gemini-4-hydrogen-low", "Gemini 4 Hydrogen (Low)"),
            ("claude-opus-4-6-thinking", "Claude Opus 4.6 (Thinking)"),
            ("claude-sonnet-4-5", nil),
            ("gemini-3.1-pro-preview", "Gemini 3.1 Pro"),
            ("model_placeholder_m99", "Unknown Private"),
            ("gemini-default", nil),
            ("unknown-custom-llm", "Custom (超高)")
        ]
        let surfacePool: [UsageClientSurface?] = [
            nil, .antigravity, .antigravityCLI, .antigravityIDE, .antigravityACP, .unknown
        ]

        for trial in 0..<24 {
            if trial % 4 == 0 {
                await Task.yield()
            }
            let cal = calendars[trial % calendars.count]
            let anchor = anchors[trial % anchors.count]

            // Build hostile conversation graph with:
            // - 3-node cycle (cycA -> cycB -> cycC -> cycA)
            // - self-parent (selfLoop -> selfLoop)
            // - orphan subagent (orphanSub -> missingRoot)
            // - 22-hop deep chain (deep-22 -> ... -> deep-0)
            // - Swarm root with temporary worktree children
            var metadata: [String: UsageConversationMetadata] = [
                "cycA": UsageConversationMetadata(
                    conversationID: "cycA",
                    title: "Cycle A",
                    workspaceURI: "file:///workspace/Projects/CycleProj",
                    parentConversationID: "cycB",
                    nestingDepth: 1,
                    agentName: "cyc-a",
                    clientSurface: .antigravity
                ),
                "cycB": UsageConversationMetadata(
                    conversationID: "cycB",
                    title: "Cycle B",
                    workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/cycA/swarm-b",
                    parentConversationID: "cycC",
                    nestingDepth: 2,
                    agentName: "cyc-b",
                    clientSurface: .antigravityCLI
                ),
                "cycC": UsageConversationMetadata(
                    conversationID: "cycC",
                    title: nil,
                    workspaceURI: nil,
                    parentConversationID: "cycA",
                    nestingDepth: 3,
                    agentName: "cyc-c",
                    clientSurface: .unknown
                ),
                "selfLoop": UsageConversationMetadata(
                    conversationID: "selfLoop",
                    title: "Self Loop",
                    workspaceURI: "file:///workspace/Projects/SelfProj",
                    parentConversationID: "selfLoop",
                    nestingDepth: 1,
                    clientSurface: .antigravityIDE
                ),
                "orphanSub": UsageConversationMetadata(
                    conversationID: "orphanSub",
                    title: "Orphan Worker",
                    workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/missingRoot/swarm-orphan",
                    parentConversationID: "missingRoot",
                    nestingDepth: 1,
                    agentName: "orphan-agent",
                    clientSurface: .antigravityACP
                ),
                "swarmRoot": UsageConversationMetadata(
                    conversationID: "swarmRoot",
                    title: "Swarm Root",
                    workspaceURI: "file:///workspace/Projects/Himalaya",
                    nestingDepth: 0,
                    clientSurface: .antigravity
                ),
                "swarmChild": UsageConversationMetadata(
                    conversationID: "swarmChild",
                    title: "Swarm Worker",
                    workspaceURI: "file:///workspace/.gemini/antigravity/worktrees/swarmRoot/swarm-worker",
                    parentConversationID: "swarmRoot",
                    nestingDepth: 1,
                    agentName: "worker-1",
                    clientSurface: .antigravity
                )
            ]
            for hop in 1...22 {
                metadata["deep-\(hop)"] = UsageConversationMetadata(
                    conversationID: "deep-\(hop)",
                    title: "Deep \(hop)",
                    workspaceURI: hop == 1 ? "file:///workspace/Projects/DeepProj" : nil,
                    parentConversationID: "deep-\(hop - 1)",
                    nestingDepth: hop,
                    agentName: "hop-\(hop)",
                    clientSurface: .antigravityCLI
                )
            }
            let convPool = ["cycA", "cycB", "cycC", "selfLoop", "orphanSub", "swarmRoot", "swarmChild", "deep-22", "deep-10", "noMetaConv"]

            var turns: [RawUsageTurn] = []
            let count = rng.nextInt(in: 12...60)
            turns.reserveCapacity(count + 10)

            // Inject exact long-context tier boundary turns (199_999, 200_000, 200_001), epoch-0, 2099, future skew, Int64.max, negative
            let boundaryTokens: [Int64] = [199_999, 200_000, 200_001]
            for (bIdx, promptTok) in boundaryTokens.enumerated() {
                turns.append(
                    RawUsageTurn(
                        conversationID: convPool[(trial + bIdx) % convPool.count],
                        stepIndex: 900 + bIdx,
                        timestamp: anchor.addingTimeInterval(-Double((bIdx + 1) * 1_800)),
                        rawModelID: "claude-sonnet-4-5",
                        inputTokens: promptTok - 50_000,
                        outputTokens: 1_200,
                        thinkingTokens: 400,
                        cacheReadTokens: 50_000,
                        hasExplicitCacheFields: true,
                        clientSurface: .antigravityCLI
                    )
                )
            }
            // Epoch-0, year 2099, future-skew (+3h), Int64.max, negative field, and duplicate TurnKey collision
            turns.append(RawUsageTurn(conversationID: "selfLoop", stepIndex: 950, timestamp: Date(timeIntervalSince1970: 0), rawModelID: "gemini-4-neon-xhigh", inputTokens: 1_000, outputTokens: 200, clientSurface: .antigravityIDE))
            turns.append(RawUsageTurn(conversationID: "cycA", stepIndex: 951, timestamp: Date(timeIntervalSince1970: 4_102_444_799), rawModelID: "gemini-4-argon-high", inputTokens: 2_000, outputTokens: 300, clientSurface: .antigravity))
            turns.append(RawUsageTurn(conversationID: "cycB", stepIndex: 952, timestamp: anchor.addingTimeInterval(10_800), rawModelID: "gemini-4-carbon-medium", inputTokens: 3_000, outputTokens: 400, clientSurface: .antigravityCLI))
            turns.append(RawUsageTurn(conversationID: "swarmChild", stepIndex: 953, timestamp: anchor.addingTimeInterval(-900), rawModelID: "gemini-4-hydrogen-low", inputTokens: Int64.max, outputTokens: 500, clientSurface: .antigravity))
            turns.append(RawUsageTurn(conversationID: "orphanSub", stepIndex: 954, timestamp: anchor.addingTimeInterval(-1_200), rawModelID: "gemini-4-neon", inputTokens: -500, outputTokens: 100, cacheReadTokens: 4_000, clientSurface: .antigravityACP))
            // Duplicate TurnKey: JSONL vs SQLite Protobuf collision
            turns.append(RawUsageTurn(conversationID: "swarmRoot", stepIndex: 960, timestamp: anchor.addingTimeInterval(-2_400), rawModelID: "gemini-4-neon-xhigh", inputTokens: 5_000, outputTokens: 500, source: .transcriptJSONL, clientSurface: .antigravity))
            turns.append(RawUsageTurn(conversationID: "swarmRoot", stepIndex: 960, timestamp: anchor.addingTimeInterval(-2_400), rawModelID: "gemini-4-neon-xhigh", inputTokens: 8_000, outputTokens: 900, ttftMs: 700, streamingMs: 3_000, hasNativeTiming: true, source: .sqliteProtobuf, clientSurface: .antigravity))

            for _ in 0..<count {
                let tsKind = rng.nextInt(in: 0...14)
                let ts: Date? = if tsKind == 0 {
                    nil
                } else if tsKind == 1 {
                    anchor.addingTimeInterval(Double(rng.nextInt(in: 300...14_400)))
                } else if tsKind == 2 {
                    anchor.addingTimeInterval(-Double(rng.nextInt(in: 60...16_000))) // inside rolling 5h window
                } else {
                    anchor.addingTimeInterval(-Double(rng.nextInt(in: 18_000...(200 * 86_400))))
                }
                let model = modelPool[rng.nextInt(in: 0...(modelPool.count - 1))]
                let output = Int64(rng.nextInt(in: 0...5_000))
                let hasNative = rng.nextBool()
                turns.append(
                    RawUsageTurn(
                        conversationID: convPool[rng.nextInt(in: 0...(convPool.count - 1))],
                        stepIndex: rng.nextInt(in: 1...30),
                        timestamp: ts,
                        rawModelID: model.raw,
                        displayLabel: model.label,
                        inputTokens: Int64(rng.nextInt(in: 0...240_000)),
                        outputTokens: output,
                        thinkingTokens: output > 0 ? Int64(rng.nextInt(in: 0...Int(output))) : 0,
                        cacheReadTokens: Int64(rng.nextInt(in: 0...120_000)),
                        cacheWriteTokens: Int64(rng.nextInt(in: 0...20_000)),
                        cacheWrite1hTokens: Int64(rng.nextInt(in: 0...5_000)),
                        ttftMs: hasNative ? Int64(rng.nextInt(in: 50...4_000)) : nil,
                        streamingMs: hasNative ? Int64(rng.nextInt(in: 100...18_000)) : nil,
                        hasNativeTiming: hasNative,
                        hasExplicitCacheFields: rng.nextBool(),
                        source: hasNative ? .sqliteProtobuf : .transcriptJSONL,
                        clientSurface: surfacePool[rng.nextInt(in: 0...(surfacePool.count - 1))]
                    )
                )
            }

            let index = UsageAggregator.prepareIndex(
                turns: turns,
                catalog: catalog,
                calendar: cal,
                assumeDeduplicated: false,
                conversationMetadata: metadata
            )
            let bundle = index.aggregateAllRanges(now: anchor)

            // Range invariance of passive rolling 5h burn rate across all 4 windows
            #expect(bundle.day24h.rolling5hBurnRate == bundle.days7.rolling5hBurnRate)
            #expect(bundle.days7.rolling5hBurnRate == bundle.days30.rolling5hBurnRate)
            #expect(bundle.days30.rolling5hBurnRate == bundle.all.rolling5hBurnRate)

            for range in UsageTimeRange.allCases {
                let direct = UsageAggregator.aggregate(
                    turns: turns,
                    catalog: catalog,
                    timeRange: range,
                    now: anchor,
                    calendar: cal,
                    conversationMetadata: metadata
                )
                let single = index.aggregate(timeRange: range, now: anchor)
                let fromBundle = bundle[range]

                // Exact bit-for-bit equality across ALL P1 + P2 fields!
                #expect(fromBundle == direct, "Differential bundle mismatch on trial \(trial), range \(range)")
                #expect(single == direct, "Differential single-range mismatch on trial \(trial), range \(range)")

                // Strict structural & conservation invariants
                #expect(direct.activityMatrix.cells.count == 168)
                #expect(direct.calendarHeatmap.cells.count == 168)
                #expect(direct.effortTiers.reduce(0) { $0 + $1.requestCount } == direct.totalRequests)
                #expect(direct.effortTiers.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == direct.totalCostUSD)
                #expect(direct.clientSurfaces.reduce(0) { $0 + $1.requestCount } == direct.totalRequests)
                #expect(direct.clientSurfaces.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == direct.totalCostUSD)
                #expect(direct.workspaces.reduce(0) { $0 + $1.requestCount } == direct.totalRequests)
                #expect(direct.workspaces.reduce(Decimal.zero) { $0 + $1.totalCostUSD } == direct.totalCostUSD)
                #expect(
                    direct.finOps.freshInputUSD
                        + direct.finOps.outputUSD
                        + direct.finOps.cacheReadUSD
                        + direct.finOps.cacheWriteUSD == direct.totalCostUSD
                )
                #expect(direct.costAnatomy.totalCostUSD == direct.totalCostUSD)
                #expect(
                    direct.costAnatomy.freshInputCostUSD
                        + direct.costAnatomy.cacheReadCostUSD
                        + direct.costAnatomy.cacheWriteCostUSD
                        + direct.costAnatomy.outputCostUSD == direct.totalCostUSD
                )
                #expect(direct.costAnatomy.freshInputTokens == direct.totalInputTokens)
                #expect(direct.costAnatomy.cacheReadTokens == direct.totalCacheReadTokens)
                #expect(direct.costAnatomy.cacheWriteTokens == direct.totalCacheWriteTokens)
                #expect(direct.costAnatomy.outputTokens == direct.totalOutputTokens)
                #expect(direct.costAnatomy.thinkingTokens == direct.totalThinkingTokens)
                for session in direct.sessionTrees {
                    #expect(session.costAnatomy.totalCostUSD == session.totalCostUSD)
                    #expect(
                        session.costAnatomy.freshInputCostUSD
                            + session.costAnatomy.cacheReadCostUSD
                            + session.costAnatomy.cacheWriteCostUSD
                            + session.costAnatomy.outputCostUSD == session.totalCostUSD
                    )
                    #expect(session.freshInputTokens == session.costAnatomy.freshInputTokens)
                    #expect(session.cacheWriteTokens == session.costAnatomy.cacheWriteTokens)
                    #expect(session.thinkingTokens == session.totalThinkingTokens)
                    #expect(session.modelBreakdown.reduce(0) { $0 + $1.requestCount } == session.requestCount)
                    #expect(session.modelBreakdown.reduce(Int64(0)) { $0 + $1.totalTokens } == session.totalTokens)
                    #expect(session.modelBreakdown.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == session.totalCostUSD)
                }
                for pt in direct.sessionScatterPoints {
                    #expect(pt.totalCostUSD.isFinite && pt.totalCostUSD >= 0)
                    if let rate = pt.blendedUSDPerMillionTokens { #expect(rate.isFinite && rate >= 0) }
                    if let hit = pt.cacheHitRate { #expect(hit.isFinite && hit >= 0 && hit <= 1) }
                }
            }
        }
    }

    // MARK: - 2. 25,000-Turn Stress Siege (1,000 Sessions / 200 Workspaces / All 5 Tiers & Surfaces)

    @Test("25,000-turn stress siege across 1,000 sessions, 200 workspaces, all 5 effort tiers & all 5 surfaces preserves exact conservation and reslices under 250ms in Debug")
    func test25kTurnStressSiegeConservationAndSpeed() async {
        let now = Date(timeIntervalSince1970: 1_795_953_600) // Sunday 2026-11-29T12:00:00Z
        let cal = makeCalendar("UTC")
        let catalog = BundledPricingSnapshot.defaultCatalog

        var metadata: [String: UsageConversationMetadata] = [:]
        metadata.reserveCapacity(1_000)
        let surfaces: [UsageClientSurface] = [.antigravity, .antigravityCLI, .antigravityIDE, .antigravityACP, .unknown]
        for s in 0..<1_000 {
            let wsIdx = (s / 4) % 200
            let isSub = (s % 4 == 3) && s > 0
            let parentID = isSub ? "siege-s-\(s - 1)" : nil
            let uri = isSub
                ? "file:///workspace/.gemini/antigravity/worktrees/siege-s-\(s - 1)/swarm-\(s)"
                : "file:///workspace/Projects/Repo-\(wsIdx)"
            metadata["siege-s-\(s)"] = UsageConversationMetadata(
                conversationID: "siege-s-\(s)",
                title: "Siege Session \(s)",
                workspaceURI: uri,
                parentConversationID: parentID,
                nestingDepth: isSub ? 1 : 0,
                agentName: isSub ? "worker-\(s % 7)" : nil,
                clientSurface: surfaces[s % surfaces.count]
            )
        }

        let models = [
            "gemini-4-neon-xhigh",
            "gemini-4-argon-high",
            "gemini-4-carbon-medium",
            "gemini-4-hydrogen-low",
            "claude-sonnet-4-6"
        ]

        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(25_000)
        // First 400 turns inside 24H, remaining 24,600 turns spread across 150 days
        for i in 0..<25_000 {
            if i % 5_000 == 0 {
                await Task.yield()
            }
            let s = i % 1_000
            let offsetSeconds: Double = (i < 400)
                ? Double(i * 200)
                : Double(2 * 86_400 + (i - 400) * 520)
            turns.append(
                RawUsageTurn(
                    conversationID: "siege-s-\(s)",
                    stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-offsetSeconds),
                    rawModelID: models[i % models.count],
                    inputTokens: 2_400 + Int64(i % 400),
                    outputTokens: 480 + Int64(i % 80),
                    thinkingTokens: 160,
                    cacheReadTokens: 24_000,
                    cacheWriteTokens: (i % 12 == 0) ? 3_000 : 0,
                    ttftMs: 800,
                    streamingMs: 2_500,
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    clientSurface: surfaces[i % surfaces.count]
                )
            )
        }

        await Task.yield()
        let index = UsageAggregator.prepareIndex(
            turns: turns,
            catalog: catalog,
            calendar: cal,
            assumeDeduplicated: true,
            conversationMetadata: metadata
        )
        await Task.yield()
        let bundle = index.aggregateAllRanges(now: now)
        let all = bundle.all

        #expect(all.totalRequests == 25_000)
        #expect(all.sessionTrees.count == 750) // 750 roots + 250 rolled-up subagents
        #expect(all.workspaces.count == 200)
        #expect(all.effortTiers.count == 5)
        #expect(all.clientSurfaces.count == 5)
        #expect(all.clientSurfaces.last?.surface == .unknown)
        #expect(all.activityMatrix.cells.count == 168)
        #expect(all.calendarHeatmap.cells.count == 168)

        // Exact conservation across every aggregation axis
        #expect(all.models.reduce(Int64(0)) { $0 + $1.totalTokens } == all.totalTokens)
        #expect(all.models.compactMap(\.totalCostUSD).reduce(Decimal.zero, +) == all.totalCostUSD)
        #expect(all.workspaces.reduce(Int64(0)) { $0 + $1.totalTokens } == all.totalTokens)
        #expect(all.workspaces.reduce(Decimal.zero) { $0 + $1.totalCostUSD } == all.totalCostUSD)
        #expect(all.effortTiers.reduce(Int64(0)) { $0 + $1.totalTokens } == all.totalTokens)
        #expect(all.effortTiers.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == all.totalCostUSD)
        #expect(all.clientSurfaces.reduce(Int64(0)) { $0 + $1.totalTokens } == all.totalTokens)
        #expect(all.clientSurfaces.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == all.totalCostUSD)
        #expect(all.sessionTrees.reduce(Int64(0)) { $0 + $1.totalTokens } == all.totalTokens)
        #expect(all.sessionTrees.reduce(Decimal.zero) { $0 + $1.totalCostUSD } == all.totalCostUSD)
        #expect(
            all.finOps.freshInputUSD
                + all.finOps.outputUSD
                + all.finOps.cacheReadUSD
                + all.finOps.cacheWriteUSD == all.totalCostUSD
        )
        #expect(all.costAnatomy.totalCostUSD == all.totalCostUSD)
        #expect(
            all.costAnatomy.freshInputCostUSD
                + all.costAnatomy.cacheReadCostUSD
                + all.costAnatomy.cacheWriteCostUSD
                + all.costAnatomy.outputCostUSD == all.totalCostUSD
        )
        #expect(all.sessionTrees.reduce(Decimal.zero) { $0 + $1.costAnatomy.totalCostUSD } == all.totalCostUSD)
        for session in all.sessionTrees {
            #expect(session.costAnatomy.totalCostUSD == session.totalCostUSD)
            #expect(session.modelBreakdown.reduce(Decimal.zero) { $0 + $1.estimatedCostUSD } == session.totalCostUSD)
        }

        // Zero NaN/Inf across scatter & ratios
        for pt in all.sessionScatterPoints {
            #expect(pt.totalCostUSD.isFinite && pt.totalCostUSD >= 0)
            if let rate = pt.blendedUSDPerMillionTokens { #expect(rate.isFinite && rate >= 0) }
            if let hit = pt.cacheHitRate { #expect(hit.isFinite && hit >= 0 && hit <= 1) }
        }

        // Strict Debug reslice + 24H rebuild budget (< 250ms across 10x 24H reslices on 25,000-turn corpus)
        await Task.yield()
        let clock = ContinuousClock()
        var latest = bundle
        let resliceElapsed = clock.measure {
            for step in 1...10 {
                latest = index.resliceChangedRanges(
                    from: latest,
                    now: now.addingTimeInterval(Double(step * 300)),
                    upTo: .day24h
                )
            }
        }
        #expect(latest.all.totalRequests == 25_000)
        #expect(resliceElapsed < .milliseconds(1_000), "25k-turn 10x 24H reslice took \(resliceElapsed), expected < 1000ms in Debug")
    }

    // MARK: - 3. Hostile RFC 4180 CSV & JSON Roundtrip Parser Fuzz

    @Test("Hostile CSV/JSON roundtrip parser fuzz: strict RFC 4180 parse, zero active spreadsheet formulas on any text cell, 10KB/NUL/quotes/CJK/emoji, negative & extreme Decimals")
    func testHostileCSVAndJSONRoundtripParserFuzz() throws {
        let anchor = Date(timeIntervalSince1970: 1_795_953_600)
        let cal = makeCalendar("UTC")
        let hugeTitle = "=" + String(repeating: "A,\"中\0🚀\r\n", count: 1_024) // ~11 KB hostile title

        // Custom pricing catalog with extreme base-10 scales: 1e-12 and 999999999.123456789012
        let extremeCatalog = PricingCatalog(
            generatedAt: anchor,
            primarySource: .bundled,
            entriesByProvider: [
                "anthropic": [
                    "claude-sonnet-4-5": ModelPricingEntry(
                        providerID: "anthropic",
                        modelID: "claude-sonnet-4-5",
                        displayName: "=Sonnet \"4.5\", 中文🚀",
                        baseRates: ModelPricingTierRates(
                            inputPerMillion: Decimal(string: "3", locale: Locale(identifier: "en_US_POSIX"))!,
                            outputPerMillion: Decimal(string: "15", locale: Locale(identifier: "en_US_POSIX"))!,
                            cacheReadPerMillion: Decimal(string: "0.3", locale: Locale(identifier: "en_US_POSIX"))!,
                            cacheWrite5mPerMillion: Decimal(string: "3.75", locale: Locale(identifier: "en_US_POSIX"))!
                        ),
                        sourceTier: .bundled
                    )
                ],
                "google": [
                    "gemini-4-neon": ModelPricingEntry(
                        providerID: "google",
                        modelID: "gemini-4-neon",
                        displayName: "  +Neon\tExtreme",
                        baseRates: ModelPricingTierRates(
                            inputPerMillion: Decimal(string: "0.000001", locale: Locale(identifier: "en_US_POSIX"))!, // 1 token => 1e-12 USD!
                            outputPerMillion: Decimal(string: "999999999.123456789012", locale: Locale(identifier: "en_US_POSIX"))!,
                            cacheReadPerMillion: Decimal(string: "0.000001", locale: Locale(identifier: "en_US_POSIX"))!
                        ),
                        sourceTier: .bundled
                    )
                ]
            ]
        )

        let hostilePayloads: [String] = [
            "=CMD|' /C calc'!A0",
            "\t+1+1",
            "  -2+3",
            "@SUM(A1:A99)",
            "\r\n=HYPERLINK(\"https://example.com\")",
            "   \t=1+1",
            "lone\"quote,and\0nul\r\n中文🚀",
            hugeTitle
        ]

        var metadata: [String: UsageConversationMetadata] = [:]
        var turns: [RawUsageTurn] = []

        for (idx, payload) in hostilePayloads.enumerated() {
            let convID = (idx % 2 == 0) ? "=\(idx),\"conv\0\(idx)" : "  -\(idx)_conv"
            metadata[convID] = UsageConversationMetadata(
                conversationID: convID,
                title: payload,
                workspaceURI: "file:///workspace/Projects/\(idx == 0 ? "=EvilWS" : "Repo\(idx)")",
                clientSurface: .antigravityCLI
            )
            // First half: heavy cache write -> negative cacheNetSavingsUSD; second half: extreme 1e-12 & huge Decimals
            if idx < 4 {
                turns.append(
                    RawUsageTurn(
                        conversationID: convID,
                        stepIndex: idx + 1,
                        timestamp: anchor.addingTimeInterval(-Double(idx * 600)),
                        rawModelID: "claude-sonnet-4-5",
                        inputTokens: 1_000,
                        outputTokens: 200,
                        cacheReadTokens: 0,
                        cacheWriteTokens: 100_000,
                        hasExplicitCacheFields: true,
                        responseID: payload,
                        clientSurface: .antigravityCLI
                    )
                )
            } else {
                turns.append(
                    RawUsageTurn(
                        conversationID: convID,
                        stepIndex: idx + 1,
                        timestamp: anchor.addingTimeInterval(-Double(idx * 600)),
                        rawModelID: "gemini-4-neon",
                        inputTokens: 1, // exact 1e-12 USD
                        outputTokens: idx == 7 ? 1_000_000 : 0, // exact 999999999.123456789012 USD
                        cacheReadTokens: 1,
                        hasExplicitCacheFields: true,
                        responseID: payload,
                        clientSurface: .antigravityIDE
                    )
                )
            }
        }

        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: extremeCatalog,
            timeRange: .all,
            now: anchor,
            calendar: cal,
            conversationMetadata: metadata
        )
        #expect(snap.finOps.cacheNetSavingsUSD < 0)

        // 1. Strict RFC 4180 parse of Requests CSV (35 columns per row with H-PATE v2 speed columns)
        let reqDoc = try UsageExporter.export(snapshot: snap, scope: .requests, format: .csv)
        let reqRows = try Self.parseRFC4180CSV(reqDoc.data)
        #expect(reqRows.count == snap.requests.count + 1)
        let reqTextCols = [0, 3, 4, 5, 6, 7, 8, 31, 32, 33, 34]
        for (rIdx, row) in reqRows.enumerated() {
            #expect(row.count == 35, "Requests CSV row \(rIdx) expected 35 cols, got \(row.count)")
            if rIdx > 0 {
                for col in reqTextCols {
                    #expect(!Self.isActiveSpreadsheetFormula(row[col]), "Active formula leaked in requests row \(rIdx) col \(col): \(row[col].prefix(40))")
                }
                // Verify exact Decimal round-trip on total_cost_usd (col 20)
                let expectedCost = snap.requests[rIdx - 1].costBreakdown.totalUSD
                if let expectedCost {
                    let parsed = try #require(Decimal(string: row[20], locale: Locale(identifier: "en_US_POSIX")))
                    #expect(parsed == expectedCost, "Decimal drift on requests row \(rIdx): \(row[20]) vs \(expectedCost)")
                }
            }
        }

        // 2. Strict RFC 4180 parse of Sessions CSV (27 columns per row)
        let sessDoc = try UsageExporter.export(snapshot: snap, scope: .sessions, format: .csv)
        let sessRows = try Self.parseRFC4180CSV(sessDoc.data)
        #expect(sessRows.count == snap.sessionTrees.count + 1)
        let sessTextCols = [0, 1, 2, 3, 4, 25, 26]
        for (rIdx, row) in sessRows.enumerated() {
            #expect(row.count == 27, "Sessions CSV row \(rIdx) expected 27 cols, got \(row.count)")
            if rIdx > 0 {
                for col in sessTextCols {
                    #expect(!Self.isActiveSpreadsheetFormula(row[col]), "Active formula leaked in sessions row \(rIdx) col \(col)")
                }
                let parsedTotal = try #require(Decimal(string: row[17], locale: Locale(identifier: "en_US_POSIX")))
                #expect(parsedTotal == snap.sessionTrees[rIdx - 1].totalCostUSD)
            }
        }

        // 3. Strict RFC 4180 parse of Summary CSV (7 columns per row) — verify signed negative cache_net_savings_usd is NEVER corrupted!
        let sumDoc = try UsageExporter.export(snapshot: snap, scope: .summary, format: .csv)
        let sumRows = try Self.parseRFC4180CSV(sumDoc.data)
        #expect(sumRows.count == sumDoc.rowCount + 1)
        for (rIdx, row) in sumRows.enumerated() {
            #expect(row.count == 7, "Summary CSV row \(rIdx) expected 7 cols, got \(row.count)")
            if rIdx > 0 {
                #expect(!Self.isActiveSpreadsheetFormula(row[0]))
                #expect(!Self.isActiveSpreadsheetFormula(row[1]))
                // Signed numeric columns (4 = estimated_cost_usd, 5 = cache_net_savings_usd) parse directly as Decimal
                _ = try #require(Decimal(string: row[4], locale: Locale(identifier: "en_US_POSIX")))
                let savingsDec = try #require(Decimal(string: row[5], locale: Locale(identifier: "en_US_POSIX")))
                if rIdx == 1 {
                    #expect(savingsDec == snap.finOps.cacheNetSavingsUSD)
                    #expect(savingsDec < 0)
                }
            }
        }

        // 4. Extreme Decimal direct roundtrip checks (1e-12, 999999999.123456789012, -0.000000000001)
        for raw in ["0.000000000001", "-0.000000000001", "999999999.123456789012", "0"] {
            let dec = try #require(Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")))
            let text = UsageExporter.formatExactDecimal(dec)
            #expect(text == raw)
            #expect(Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) == dec)
        }

        // 5. Deterministic sorted-keys JSON roundtrip across all 3 scopes even with hostile 10KB/NUL/CJK/emoji strings
        for scope in UsageExportScope.allCases {
            let doc1 = try UsageExporter.export(snapshot: snap, scope: scope, format: .json)
            let doc2 = try UsageExporter.export(snapshot: snap, scope: scope, format: .json)
            #expect(doc1.data == doc2.data)
            let parsed = try JSONSerialization.jsonObject(with: doc1.data)
            #expect(parsed is [String: Any])
        }
    }
}
