import Foundation

public enum SingBoxTemplateCompiler {
    public static let placeholderAllTags = "{{SUBSCRIPTION_TAGS}}"
    public static let placeholderTCPTags = "{{TCP_TAGS}}"
    public static let placeholderFirstTCPTag = "{{FIRST_TCP_TAG}}"
    public static let placeholderSubOutbounds = "{{SUBSCRIPTION_OUTBOUNDS}}"

    /// Returns the hardened default JSON template for the selected routing mode and listen port.
    /// - Disables `experimental.clash_api` and `cache_file`
    /// - Uses modern sing-box 1.13/1.14 rule actions (`sniff`, `hijack-dns`, reject DoT/STUN/QUIC/BT/SSRF/IPv6)
    /// - Routes default DNS over remote DoH (`dns-remote` via `proxy`) while keeping `route.default_domain_resolver = "dns-local"`
    ///   for outbound server bootstrap resolution without loops
    public static func defaultTemplateJSON(for profile: SingBoxProfileConfig) -> String {
        let port = (1...65535).contains(profile.listenPort) ? profile.listenPort : 2081
        let root = defaultTemplateAST(port: port, routingMode: profile.routingMode)
        return (try? root.prettyJSONString()) ?? "{}\n"
    }

    public static func defaultTemplateAST(port: Int, routingMode: SingBoxRoutingMode) -> JSONValue {
        let dnsServers: [JSONValue] = [
            .object([
                "type": .string("https"),
                "tag": .string("dns-remote"),
                "server": .string("1.1.1.1"),
                "server_port": .int(443),
                "path": .string("/dns-query"),
                "detour": .string("proxy")
            ]),
            .object([
                "type": .string("local"),
                "tag": .string("dns-local")
            ])
        ]

        let inbounds: [JSONValue] = [
            .object([
                "type": .string("mixed"),
                "tag": .string("mixed-in"),
                "listen": .string("127.0.0.1"),
                "listen_port": .int(port),
                "set_system_proxy": .bool(false)
            ])
        ]

        let outbounds: [JSONValue] = [
            .object([
                "type": .string("selector"),
                "tag": .string("proxy"),
                "outbounds": .array([
                    .string("auto-tcp"),
                    .string("auto-all"),
                    .string(placeholderAllTags)
                ]),
                "default": .string("auto-tcp")
            ]),
            .object([
                "type": .string("urltest"),
                "tag": .string("auto-tcp"),
                "outbounds": .array([
                    .string(placeholderTCPTags)
                ]),
                "url": .string("https://www.gstatic.com/generate_204"),
                "interval": .string("5m"),
                "tolerance": .int(80)
            ]),
            .object([
                "type": .string("urltest"),
                "tag": .string("auto-all"),
                "outbounds": .array([
                    .string(placeholderAllTags)
                ]),
                "url": .string("https://www.gstatic.com/generate_204"),
                "interval": .string("5m"),
                "tolerance": .int(80)
            ]),
            .string(placeholderSubOutbounds),
            .object([
                "type": .string("direct"),
                "tag": .string("direct")
            ])
        ]

        var rules: [JSONValue] = [
            .object(["action": .string("sniff")]),
            .object([
                "protocol": .string("dns"),
                "action": .string("hijack-dns")
            ]),
            // Block DoT (853), WebRTC STUN (3478, 19302), QUIC UDP 443, BitTorrent, SSRF/IPv6 leak
            .object([
                "port": .array([.int(853)]),
                "action": .string("reject")
            ]),
            .object([
                "network": .string("udp"),
                "port": .array([.int(443), .int(3478), .int(19302)]),
                "action": .string("reject")
            ]),
            .object([
                "protocol": .string("bittorrent"),
                "action": .string("reject")
            ]),
            .object([
                "ip_cidr": .array([
                    .string("169.254.0.0/16"),
                    .string("100.64.0.0/10"),
                    .string("::/0")
                ]),
                "action": .string("reject")
            ]),
            .object([
                "ip_is_private": .bool(true),
                "outbound": .string("direct")
            ])
        ]

        var routeObj: [String: JSONValue] = [
            "auto_detect_interface": .bool(true),
            "default_domain_resolver": .string("dns-local"),
            "final": .string("proxy")
        ]

        var dnsObj: [String: JSONValue] = [
            "servers": .array(dnsServers),
            "final": .string("dns-remote"),
            "strategy": .string("ipv4_only")
        ]

        if routingMode == .smartRouting2081 {
            dnsObj["rules"] = .array([
                .object([
                    "rule_set": .array([.string("geosite-cn")]),
                    "server": .string("dns-local")
                ])
            ])
            rules.append(
                .object([
                    "rule_set": .array([
                        .string("geosite-cn"),
                        .string("geoip-cn")
                    ]),
                    "outbound": .string("direct")
                ])
            )
            routeObj["rule_set"] = .array([
                .object([
                    "type": .string("remote"),
                    "tag": .string("geosite-cn"),
                    "format": .string("binary"),
                    "url": .string("https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/cn.srs"),
                    "download_detour": .string("proxy")
                ]),
                .object([
                    "type": .string("remote"),
                    "tag": .string("geoip-cn"),
                    "format": .string("binary"),
                    "url": .string("https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/cn.srs"),
                    "download_detour": .string("proxy")
                ])
            ])
        }

        routeObj["rules"] = .array(rules)

        return .object([
            "log": .object([
                "level": .string("warn"),
                "timestamp": .bool(true)
            ]),
            "dns": .object(dnsObj),
            "inbounds": .array(inbounds),
            "outbounds": .array(outbounds),
            "route": .object(routeObj)
        ])
    }

    /// Compiles the template (custom or default) with parsed nodes, outboundPolicy resolution,
    /// version compatibility gating, `auto-tcp`/`auto-all` safety, and recursive `tls.insecure` stripping.
    public static func compile(
        profile: SingBoxProfileConfig,
        resolvedNodeHosts: [String: [String]] = [:],
        singBoxVersion: SingBoxVersion = .v1_14
    ) throws -> String {
        guard !profile.parsedNodes.isEmpty else {
            throw SingBoxConfigError.noNodesAvailable
        }

        // Defense-in-depth: guarantee no persisted or hand-constructed node collides with reserved template tags
        let normalizedNodes = SingBoxSubscriptionParser.deduplicateTags(profile.parsedNodes)

        let rawTemplate = (profile.customTemplateJSON?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? profile.customTemplateJSON!
            : defaultTemplateJSON(for: profile)

        let normalizedTemplate = normalizeSmartQuotes(rawTemplate)
        let templateAST: JSONValue
        do {
            templateAST = try JSONValue.parse(normalizedTemplate)
        } catch {
            throw SingBoxConfigError.invalidTemplateJSON(error.localizedDescription)
        }

        let allTags = normalizedNodes.map(\.tag)
        let tcpNodes = normalizedNodes.filter { !$0.isUDPOnly }
        let tcpTags = tcpNodes.map(\.tag)
        let preferredFirstTCP: String = {
            if let anytls = tcpNodes.first(where: { $0.protocolType == "anytls" }) {
                return anytls.tag
            }
            if let firstTCP = tcpNodes.first {
                return firstTCP.tag
            }
            return allTags[0]
        }()

        let outboundObjects: [JSONValue] = normalizedNodes.map { node in
            var obj = node.outboundJSON
            if node.protocolType == "hysteria2" && singBoxVersion < .v1_14 {
                obj.removeValue(forKey: "bbr_profile")
            }
            return JSONValue.object(obj).strippingTLSInsecure()
        }

        var compiled = substitutePlaceholders(
            in: templateAST,
            allTags: allTags,
            tcpTags: tcpTags,
            firstTCPTag: preferredFirstTCP,
            outboundObjects: outboundObjects
        )

        // Reconcile empty TCP urltest groups (`auto-tcp`) and apply `profile.outboundPolicy` / `selectedNodeTag`
        compiled = reconcileOutboundGroups(
            in: compiled,
            profile: profile,
            allTags: allTags,
            tcpTags: tcpTags,
            preferredFirstTCP: preferredFirstTCP
        )

        // Inject resolved public IPv4 node-hosts into dns.servers[tag == "node-hosts"].predefined
        if !resolvedNodeHosts.isEmpty {
            compiled = injectNodeHosts(in: compiled, hosts: resolvedNodeHosts)
        }

        // Security invariant: strip tls.insecure everywhere (including user custom templates)
        compiled = compiled.strippingTLSInsecure()

        // Strip bbr_profile for sing-box < 1.14 even if user manually placed hysteria2 in custom template
        if singBoxVersion < .v1_14 {
            compiled = stripHysteria2BBRProfile(in: compiled)
        }

        return try compiled.prettyJSONString()
    }

    public static func normalizeSmartQuotes(_ input: String) -> String {
        input
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
    }

    private static func substitutePlaceholders(
        in value: JSONValue,
        allTags: [String],
        tcpTags: [String],
        firstTCPTag: String,
        outboundObjects: [JSONValue]
    ) -> JSONValue {
        switch value {
        case .string(let s):
            if s == placeholderFirstTCPTag {
                return .string(firstTCPTag)
            }
            return value

        case .array(let elements):
            var expanded: [JSONValue] = []
            for element in elements {
                if case .string(let s) = element {
                    if s == placeholderAllTags {
                        expanded.append(contentsOf: allTags.map { .string($0) })
                        continue
                    }
                    if s == placeholderTCPTags {
                        expanded.append(contentsOf: tcpTags.map { .string($0) })
                        continue
                    }
                    if s == placeholderSubOutbounds {
                        expanded.append(contentsOf: outboundObjects)
                        continue
                    }
                }
                expanded.append(
                    substitutePlaceholders(
                        in: element,
                        allTags: allTags,
                        tcpTags: tcpTags,
                        firstTCPTag: firstTCPTag,
                        outboundObjects: outboundObjects
                    )
                )
            }
            return .array(expanded)

        case .object(var dict):
            for (k, v) in dict {
                dict[k] = substitutePlaceholders(
                    in: v,
                    allTags: allTags,
                    tcpTags: tcpTags,
                    firstTCPTag: firstTCPTag,
                    outboundObjects: outboundObjects
                )
            }
            return .object(dict)

        default:
            return value
        }
    }

    private static func reconcileOutboundGroups(
        in root: JSONValue,
        profile: SingBoxProfileConfig,
        allTags: [String],
        tcpTags: [String],
        preferredFirstTCP: String
    ) -> JSONValue {
        guard case .object(var rootDict) = root,
              case .array(var outbounds) = rootDict["outbounds"]
        else {
            return root
        }

        let hasTCPNodes = !tcpTags.isEmpty
        let hasAutoAll = outbounds.contains { item in
            if case .object(let obj) = item, case .string("auto-all") = obj["tag"] {
                return true
            }
            return false
        }

        var removedTags: Set<String> = []
        if !hasTCPNodes {
            if hasAutoAll {
                // Remove empty TCP-only urltest groups (e.g. "auto-tcp") when "auto-all" covers all UDP nodes
                outbounds = outbounds.filter { item in
                    guard case .object(let obj) = item,
                          case .string("urltest") = obj["type"],
                          case .array(let list) = obj["outbounds"],
                          list.isEmpty
                    else {
                        return true
                    }
                    if case .string(let tag) = obj["tag"] {
                        removedTags.insert(tag)
                    }
                    return false
                }
            } else {
                // Legacy custom template without "auto-all": degrade empty urltest -> selector with allTags
                outbounds = outbounds.map { item in
                    guard case .object(var obj) = item,
                          case .string("urltest") = obj["type"],
                          case .array(let list) = obj["outbounds"],
                          list.isEmpty
                    else {
                        return item
                    }
                    obj["type"] = .string("selector")
                    obj["outbounds"] = .array(allTags.map { .string($0) })
                    obj.removeValue(forKey: "url")
                    obj.removeValue(forKey: "interval")
                    obj.removeValue(forKey: "tolerance")
                    return .object(obj)
                }
            }
        }

        // Remove references to pruned empty urltest tags from selectors and apply `profile.outboundPolicy` to "proxy"
        let trimmedSelected = profile.selectedNodeTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validSelectedTag: String? = {
            guard let trimmedSelected, !trimmedSelected.isEmpty, allTags.contains(trimmedSelected) else {
                return nil
            }
            return trimmedSelected
        }()

        outbounds = outbounds.map { item in
            guard case .object(var obj) = item,
                  case .string("selector") = obj["type"],
                  case .array(let rawMembers) = obj["outbounds"]
            else {
                return item
            }

            let filteredMembers: [JSONValue]
            if removedTags.isEmpty {
                filteredMembers = rawMembers
            } else {
                filteredMembers = rawMembers.filter { member in
                    if case .string(let tag) = member {
                        return !removedTags.contains(tag)
                    }
                    return true
                }
                obj["outbounds"] = .array(filteredMembers)
            }

            let memberStrings: [String] = filteredMembers.compactMap { member in
                if case .string(let s) = member { return s }
                return nil
            }

            if case .string("proxy") = obj["tag"] {
                let resolvedDefault: String?
                switch profile.outboundPolicy {
                case .manualSelector:
                    if let validSelectedTag, memberStrings.contains(validSelectedTag) {
                        resolvedDefault = validSelectedTag
                    } else if memberStrings.contains(preferredFirstTCP) {
                        resolvedDefault = preferredFirstTCP
                    } else {
                        resolvedDefault = memberStrings.first
                    }
                case .autoTCPFirst:
                    if hasTCPNodes, memberStrings.contains("auto-tcp") {
                        resolvedDefault = "auto-tcp"
                    } else if memberStrings.contains("auto-all") {
                        resolvedDefault = "auto-all"
                    } else if memberStrings.contains("auto-tcp") {
                        resolvedDefault = "auto-tcp"
                    } else if memberStrings.contains(preferredFirstTCP) {
                        resolvedDefault = preferredFirstTCP
                    } else {
                        resolvedDefault = memberStrings.first
                    }
                }
                if let resolvedDefault {
                    obj["default"] = .string(resolvedDefault)
                }
            } else if case .string(let currentDefault) = obj["default"], removedTags.contains(currentDefault) {
                if let fallback = memberStrings.first {
                    obj["default"] = .string(fallback)
                } else {
                    obj.removeValue(forKey: "default")
                }
            }

            return .object(obj)
        }

        rootDict["outbounds"] = .array(outbounds)
        return .object(rootDict)
    }

    private static func injectNodeHosts(in root: JSONValue, hosts: [String: [String]]) -> JSONValue {
        guard case .object(var rootDict) = root,
              case .object(var dnsDict) = rootDict["dns"],
              case .array(var servers) = dnsDict["servers"]
        else {
            return root
        }

        var predefined: [String: JSONValue] = [:]
        for (domain, ips) in hosts where !ips.isEmpty {
            if ips.count == 1 {
                predefined[domain] = .string(ips[0])
            } else {
                predefined[domain] = .array(ips.map { .string($0) })
            }
        }

        var updated = false
        for i in servers.indices {
            if case .object(var srv) = servers[i],
               case .string("node-hosts") = srv["tag"] {
                srv["predefined"] = .object(predefined)
                servers[i] = .object(srv)
                updated = true
                break
            }
        }
        if !updated {
            servers.insert(
                .object([
                    "type": .string("hosts"),
                    "tag": .string("node-hosts"),
                    "predefined": .object(predefined)
                ]),
                at: 0
            )
        }
        dnsDict["servers"] = .array(servers)

        let mappedDomains = predefined.keys.sorted()
        if !mappedDomains.isEmpty {
            let hostsRule: JSONValue = .object([
                "domain": .array(mappedDomains.map { .string($0) }),
                "server": .string("node-hosts")
            ])
            var existingRules: [JSONValue]
            if case .array(let rules) = dnsDict["rules"] {
                existingRules = rules
            } else {
                existingRules = []
            }
            existingRules.insert(hostsRule, at: 0)
            dnsDict["rules"] = .array(existingRules)
        }

        rootDict["dns"] = .object(dnsDict)
        return .object(rootDict)
    }

    private static func stripHysteria2BBRProfile(in root: JSONValue) -> JSONValue {
        guard case .object(var rootDict) = root,
              case .array(let outbounds) = rootDict["outbounds"]
        else {
            return root
        }
        let updated: [JSONValue] = outbounds.map { item in
            guard case .object(var obj) = item,
                  case .string("hysteria2") = obj["type"]
            else {
                return item
            }
            obj.removeValue(forKey: "bbr_profile")
            return .object(obj)
        }
        rootDict["outbounds"] = .array(updated)
        return .object(rootDict)
    }
}
