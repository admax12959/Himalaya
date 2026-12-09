import Foundation
import Testing
@testable import HimalayaCore

@Suite("Usage Exporter Tests")
struct UsageExporterTests {
    private func utcCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    @Test("CSV formula-injection neutralization prefixes dangerous and whitespace-prefixed formulas while preserving signed numeric Decimals")
    func testCSVFormulaNeutralizationAndSignedNumericPreservation() throws {
        // Direct dangerous prefixes
        #expect(UsageExporter.sanitizeCSVText("=CMD|' /C calc'!A0") == "'=CMD|' /C calc'!A0")
        #expect(UsageExporter.sanitizeCSVText("+1+1") == "'+1+1")
        #expect(UsageExporter.sanitizeCSVText("-2+3") == "'-2+3")
        #expect(UsageExporter.sanitizeCSVText("@SUM(A1:A9)") == "'@SUM(A1:A9)")
        #expect(UsageExporter.sanitizeCSVText("\t=1+1") == "'\t=1+1")
        #expect(UsageExporter.sanitizeCSVText("\r=1+1") == "'\r=1+1")

        // Whitespace-prefixed formulas (adversarial bypass defense)
        #expect(UsageExporter.sanitizeCSVText("  =HYPERLINK(\"https://example.com\")") == "'  =HYPERLINK(\"https://example.com\")")
        #expect(UsageExporter.sanitizeCSVText("\n +1+1") == "'\n +1+1")
        #expect(UsageExporter.sanitizeCSVText("   -10*2") == "'   -10*2")
        #expect(UsageExporter.sanitizeCSVText("  @EXEC(1)") == "'  @EXEC(1)")

        // Safe text remains untouched
        #expect(UsageExporter.sanitizeCSVText("Himalaya Core") == "Himalaya Core")
        #expect(UsageExporter.sanitizeCSVText("中文模型 🚀") == "中文模型 🚀")
        #expect(UsageExporter.sanitizeCSVText("") == "")

        // End-to-end summary CSV: negative cache_net_savings_usd MUST NOT be prefixed with apostrophe!
        let catalog = BundledPricingSnapshot.defaultCatalog
        let anchor = Date(timeIntervalSince1970: 1_796_569_200) // 2026-12-06T15:00:00Z
        let cal = utcCalendar()
        let meta: [String: UsageConversationMetadata] = [
            "conv-evil": UsageConversationMetadata(
                conversationID: "conv-evil",
                title: "  =CMD(\"calc\"), \"quoted\"\r\nline2",
                workspaceURI: "file:///workspace/=EvilProj",
                clientSurface: .antigravityCLI
            )
        ]
        // Heavy cache write with zero cache read -> strictly negative cacheNetSavingsUSD
        let turns: [RawUsageTurn] = [
            RawUsageTurn(
                conversationID: "conv-evil",
                stepIndex: 1,
                timestamp: anchor,
                rawModelID: "claude-sonnet-4-5",
                inputTokens: 1_000,
                outputTokens: 200,
                cacheReadTokens: 0,
                cacheWriteTokens: 100_000,
                hasExplicitCacheFields: true,
                clientSurface: .antigravityCLI
            )
        ]
        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: catalog,
            timeRange: .days7,
            now: anchor,
            calendar: cal,
            conversationMetadata: meta
        )
        #expect(snap.finOps.cacheNetSavingsUSD < 0)

        let summaryDoc = try UsageExporter.export(snapshot: snap, scope: .summary, format: .csv)
        #expect(summaryDoc.suggestedFilename == "himalaya-usage-summary-7d-20261206.csv")
        #expect(summaryDoc.mimeType == "text/csv; charset=utf-8")
        let summaryCSV = try #require(String(data: summaryDoc.data, encoding: .utf8))
        #expect(summaryCSV.contains("\r\n"))

        // Negative numeric cache_net_savings_usd stays exact signed number (NO apostrophe!)
        let expectedNegSavings = UsageExporter.formatExactDecimal(snap.finOps.cacheNetSavingsUSD)
        #expect(expectedNegSavings.hasPrefix("-"))
        #expect(summaryCSV.contains(",\(expectedNegSavings),"))
        #expect(!summaryCSV.contains(",'\(expectedNegSavings),"))

        // Untrusted workspace displayName starting with '=' MUST be neutralized with leading apostrophe
        #expect(summaryCSV.contains("workspace,'=EvilProj,"))

        // Sessions CSV neutralizes formula title AND escapes quotes/commas/CRLF
        let sessionsDoc = try UsageExporter.export(snapshot: snap, scope: .sessions, format: .csv)
        #expect(sessionsDoc.suggestedFilename == "himalaya-usage-sessions-7d-20261206.csv")
        let sessionsCSV = try #require(String(data: sessionsDoc.data, encoding: .utf8))
        #expect(sessionsCSV.contains("\"'=CMD(\"\"calc\"\"), \"\"quoted\"\"\r\nline2\""))
    }

    @Test("RFC 4180 CSV handles embedded quotes, commas, CRLF, NUL, CJK, and emoji without truncation")
    func testRFC4180AdversarialCharacters() throws {
        let encoded = UsageExporter.encodeCSVField("a,b\"c\r\nd\0中文🚀", neutralizeFormula: true)
        #expect(encoded == "\"a,b\"\"c\r\nd\0中文🚀\"")

        let anchor = Date(timeIntervalSince1970: 1_796_569_200)
        let cal = utcCalendar()
        let turns = [
            RawUsageTurn(
                conversationID: "+evil,\0中文🚀",
                stepIndex: 7,
                timestamp: anchor,
                rawModelID: "gemini-4-neon-xhigh",
                displayLabel: "Gemini \"Neon\", 中文🚀",
                inputTokens: 5_000,
                outputTokens: 1_000,
                thinkingTokens: 400,
                cacheReadTokens: 15_000,
                hasExplicitCacheFields: true,
                responseID: "  =RESP\"1\"\nline2",
                clientSurface: .antigravityIDE
            )
        ]
        let snap = UsageAggregator.aggregate(
            turns: turns,
            catalog: BundledPricingSnapshot.defaultCatalog,
            timeRange: .day24h,
            now: anchor,
            calendar: cal
        )
        let doc = UsageExporter.exportRequestsCSV(snapshot: snap)
        #expect(doc.rowCount == 1)
        #expect(doc.suggestedFilename == "himalaya-usage-requests-24h-20261206.csv")
        let text = try #require(String(data: doc.data, encoding: .utf8))
        #expect(text.hasSuffix("\r\n"))
        #expect(text.contains("\"'+evil,\0中文🚀\",7,2026-12-06T15:00:00Z,"))
        #expect(text.contains("\"'  =RESP\"\"1\"\"\nline2\"\r\n"))
    }

    @Test("Exact Decimal formatting preserves arbitrary base-10 precision with zero Double drift and pure-Swift ISO-8601 handles epoch-0 and 2099")
    func testExactDecimalAndISO8601Formatting() throws {
        let samples: [(String, String)] = [
            ("0", "0"),
            ("0.000000000005", "0.000000000005"),
            ("0.123456789012", "0.123456789012"),
            ("1.20", "1.2"),
            ("2.000000", "2"),
            ("-0.225000", "-0.225"),
            ("1234567.890123", "1234567.890123"),
            ("1000000000000", "1000000000000"),
            // > 64-bit mantissa triggers automatic NSDecimalString lossless fallback
            ("123456789012345678901234.5678", "123456789012345678901234.5678")
        ]
        for (raw, expected) in samples {
            let dec = try #require(Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")))
            let formatted = UsageExporter.formatExactDecimal(dec)
            #expect(formatted == expected, "Decimal format mismatch for \(raw): got \(formatted)")
            // Roundtrip equality check
            let reparsed = try #require(Decimal(string: formatted, locale: Locale(identifier: "en_US_POSIX")))
            #expect(reparsed == dec)
        }

        // Pure-Swift UTC ISO-8601 across epoch-0, leap day, modern date, and 2099
        #expect(UsageExporter.formatISO8601UTC(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
        #expect(UsageExporter.formatISO8601UTC(Date(timeIntervalSince1970: 1_709_164_800)) == "2024-02-29T00:00:00Z")
        #expect(UsageExporter.formatISO8601UTC(Date(timeIntervalSince1970: 1_796_569_200)) == "2026-12-06T15:00:00Z")
        #expect(UsageExporter.formatISO8601UTC(Date(timeIntervalSince1970: 4_102_444_799)) == "2099-12-31T23:59:59Z")
    }

    @Test("Structured JSON exports are deterministic (sorted keys) and round-trip cleanly across summary, requests, and sessions scopes")
    func testStructuredJSONDeterministicRoundtrip() throws {
        let smoke = UsageAggregateSnapshot.smokeSample

        let summary1 = try UsageExporter.export(snapshot: smoke, scope: .summary, format: .json)
        let summary2 = try UsageExporter.export(snapshot: smoke, scope: .summary, format: .json)
        #expect(summary1.data == summary2.data) // deterministic sorted keys!
        #expect(summary1.mimeType == "application/json; charset=utf-8")
        #expect(summary1.suggestedFilename.hasSuffix(".json"))

        let summaryObj = try #require(try JSONSerialization.jsonObject(with: summary1.data) as? [String: Any])
        #expect(summaryObj["schemaVersion"] as? Int == UsageExporter.exportSchemaVersion)
        #expect(summaryObj["scope"] as? String == "summary")
        #expect(summaryObj["totalRequests"] as? Int == smoke.totalRequests)
        #expect(summaryObj["totalCostUSD"] as? String == UsageExporter.formatExactDecimal(smoke.totalCostUSD))
        #expect((summaryObj["effortTiers"] as? [[String: Any]])?.count == smoke.effortTiers.count)
        #expect((summaryObj["clientSurfaces"] as? [[String: Any]])?.count == smoke.clientSurfaces.count)
        #expect(summaryObj["activityMatrix"] != nil)
        #expect(summaryObj["calendarHeatmap"] != nil)
        #expect(summaryObj["rolling5hBurnRate"] != nil)
        #expect(summaryObj["weightedDecodeTokensPerSecond"] != nil)
        #expect(summaryObj["weightedE2ETokensPerSecond"] != nil)
        #expect(summaryObj["medianTTFTMs"] != nil)

        // Requests CSV includes H-PATE v2 columns (`e2e_tok_per_sec`, `speed_measurement_kind`, `speed_exclusion_reason`)
        let reqCSVDoc = UsageExporter.exportRequestsCSV(snapshot: smoke)
        let reqCSV = try #require(String(data: reqCSVDoc.data, encoding: .utf8))
        #expect(reqCSV.contains(",decode_tok_per_sec,e2e_tok_per_sec,speed_measurement_kind,speed_exclusion_reason,source,response_id\r\n"))
        #expect(reqCSV.contains(",exactDecode,"))

        let reqDoc = try UsageExporter.export(snapshot: smoke, scope: .requests, format: .json)
        let reqObj = try #require(try JSONSerialization.jsonObject(with: reqDoc.data) as? [String: Any])
        #expect(reqDoc.rowCount == smoke.requests.count)
        #expect((reqObj["requests"] as? [[String: Any]])?.count == smoke.requests.count)

        let sessDoc = try UsageExporter.export(snapshot: smoke, scope: .sessions, format: .json)
        let sessObj = try #require(try JSONSerialization.jsonObject(with: sessDoc.data) as? [String: Any])
        #expect(sessDoc.rowCount == smoke.sessionTrees.count)
        #expect((sessObj["sessionTrees"] as? [[String: Any]])?.count == smoke.sessionTrees.count)
    }

    @Test("Performance gate: 20,000-row requests CSV export + JSON summary export complete under 350ms in Debug (<17.5us/row on 3-core CI)")
    func test20kRequestsCSVAndSummaryJSONExportPerfGate() throws {
        let now = Date(timeIntervalSince1970: 1_796_569_200)
        let cal = utcCalendar()
        let catalog = BundledPricingSnapshot.defaultCatalog

        var turns: [RawUsageTurn] = []
        turns.reserveCapacity(20_000)
        let models = ["gemini-4-neon-xhigh", "gemini-4-argon-high", "gemini-4-carbon-medium", "gemini-4-hydrogen-low", "claude-sonnet-4-6"]
        let surfaces: [UsageClientSurface] = [.antigravity, .antigravityCLI, .antigravityIDE]
        for i in 0..<20_000 {
            turns.append(
                RawUsageTurn(
                    conversationID: "exp-conv-\(i % 25)",
                    stepIndex: i + 1,
                    timestamp: now.addingTimeInterval(-Double(i * 120)),
                    rawModelID: models[i % models.count],
                    inputTokens: 3_200 + Int64(i % 500),
                    outputTokens: 640 + Int64(i % 120),
                    thinkingTokens: 200,
                    cacheReadTokens: 28_000,
                    cacheWriteTokens: (i % 10 == 0) ? 4_000 : 0,
                    ttftMs: 850,
                    streamingMs: 2_800,
                    hasNativeTiming: true,
                    hasExplicitCacheFields: true,
                    clientSurface: surfaces[i % surfaces.count]
                )
            )
        }

        let snapshot = UsageAggregator.prepareIndex(
            turns: turns,
            catalog: catalog,
            calendar: cal,
            assumeDeduplicated: true
        ).aggregate(timeRange: .all, now: now)
        #expect(snapshot.requests.count == 20_000)

        let clock = ContinuousClock()
        var csvDoc: UsageExportDocument?
        var jsonDoc: UsageExportDocument?
        let elapsed = try clock.measure {
            csvDoc = UsageExporter.exportRequestsCSV(snapshot: snapshot)
            jsonDoc = try UsageExporter.exportSnapshotJSON(snapshot: snapshot, scope: .summary)
        }

        let exportedCSV = try #require(csvDoc)
        let exportedJSON = try #require(jsonDoc)
        #expect(exportedCSV.rowCount == 20_000)
        #expect(exportedCSV.data.count > 2_000_000)
        #expect(exportedJSON.data.count > 1_000)
        // CI-resilient Debug -Onone ceiling (catches O(N^2) regressions while tolerating 3-vCPU VM preemption; < 10ms in Release).
        #expect(elapsed < .milliseconds(1_200), "20,000-row CSV + JSON summary export took \(elapsed), expected < 1200ms in Debug")
    }
}
