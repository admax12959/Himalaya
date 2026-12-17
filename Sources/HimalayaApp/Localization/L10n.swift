import Foundation
import HimalayaCore
import HimalayaInfra
import SwiftUI

public enum ResolvedLanguage: String, Sendable, Equatable {
    case en
    case zhHans
    case zhHant
    case ja
    case de

    public static func resolve(_ pref: AppLanguage) -> ResolvedLanguage {
        switch pref {
        case .en: return .en
        case .zhHans: return .zhHans
        case .zhHant: return .zhHant
        case .ja: return .ja
        case .de: return .de
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            if preferred.hasPrefix("zh-hant") || preferred.hasPrefix("zh-tw") || preferred.hasPrefix("zh-hk") {
                return .zhHant
            }
            if preferred.hasPrefix("zh") {
                return .zhHans
            }
            if preferred.hasPrefix("ja") {
                return .ja
            }
            if preferred.hasPrefix("de") {
                return .de
            }
            return .en
        }
    }
}

public struct L10n: Sendable, Equatable {
    public let lang: ResolvedLanguage

    public init(_ language: AppLanguage) {
        self.lang = ResolvedLanguage.resolve(language)
    }

    public init(resolved: ResolvedLanguage) {
        self.lang = resolved
    }

    private func t(en: String, zhHans: String, zhHant: String, ja: String, de: String) -> String {
        switch lang {
        case .en: return en
        case .zhHans: return zhHans
        case .zhHant: return zhHant
        case .ja: return ja
        case .de: return de
        }
    }

    public var prefersChineseCities: Bool {
        lang == .zhHans || lang == .zhHant
    }

    // MARK: - Modules & Shell
    public var menuWorkspace: String { t(en: "Workspace", zhHans: "工作区", zhHant: "工作區", ja: "ワークスペース", de: "Arbeitsbereich") }
    public var moduleProxy: String { t(en: "Proxy", zhHans: "代理", zhHant: "代理", ja: "プロキシ", de: "Proxy") }
    public var moduleAntigravity: String { "Antigravity" }
    public var moduleUsage: String { t(en: "Usage", zhHans: "用量", zhHant: "用量", ja: "使用量", de: "Nutzung") }
    public var moduleLogs: String { t(en: "Logs", zhHans: "日志", zhHant: "日誌", ja: "ログ", de: "Protokolle") }
    public var moduleCompute: String { t(en: "Cloud Compute", zhHans: "云算力", zhHant: "雲算力", ja: "クラウド計算", de: "Cloud-Rechenleistung") }
    public var moduleSettings: String { t(en: "Settings", zhHans: "设置", zhHant: "設定", ja: "設定", de: "Einstellungen") }
    public var toggleSidebar: String { t(en: "Toggle Sidebar", zhHans: "展开 / 收起侧边栏", zhHant: "展開 / 收合側邊欄", ja: "サイドバーを切替", de: "Seitenleiste umschalten") }
    public var navigateBack: String { t(en: "Back", zhHans: "后退", zhHant: "返回", ja: "戻る", de: "Zurück") }
    public var navigateForward: String { t(en: "Forward", zhHans: "前进", zhHant: "前進", ja: "進む", de: "Vorwärts") }
    public var focusSearch: String { t(en: "Find", zhHans: "聚焦搜索", zhHant: "聚焦搜尋", ja: "検索にフォーカス", de: "Suchen") }
    public var moreActions: String { t(en: "More", zhHans: "更多", zhHant: "更多", ja: "その他", de: "Mehr") }

    // MARK: - Shared Actions & Error Cards
    public var cancel: String { t(en: "Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル", de: "Abbrechen") }
    public var save: String { t(en: "Save", zhHans: "保存", zhHant: "儲存", ja: "保存", de: "Sichern") }
    public var close: String { t(en: "Close", zhHans: "关闭", zhHant: "關閉", ja: "閉じる", de: "Schließen") }
    public var dismiss: String { t(en: "Dismiss", zhHans: "关闭", zhHant: "關閉", ja: "閉じる", de: "Schließen") }
    public var retry: String { t(en: "Retry", zhHans: "重试", zhHant: "重試", ja: "再試行", de: "Wiederholen") }
    public var retryAction: String { t(en: "Retry", zhHans: "重试", zhHant: "重試", ja: "再試行", de: "Erneut") }
    public var showDetails: String { t(en: "Show details", zhHans: "技术详情", zhHant: "技術詳情", ja: "技術詳細", de: "Details zeigen") }
    public var hideDetails: String { t(en: "Hide details", zhHans: "收起详情", zhHant: "收合詳情", ja: "詳細を閉じる", de: "Details ausblenden") }
    public var copyError: String { t(en: "Copy error", zhHans: "复制错误详情", zhHant: "複製錯誤詳情", ja: "エラーをコピー", de: "Fehler kopieren") }
    public var copyAction: String { t(en: "Copy", zhHans: "复制", zhHant: "複製", ja: "コピー", de: "Kopieren") }
    public var copiedToast: String { t(en: "Copied to clipboard", zhHans: "已复制到剪贴板", zhHant: "已複製到剪貼簿", ja: "クリップボードにコピーしました", de: "In Zwischenablage kopiert") }

    // MARK: - Menu Bar
    public var openHimalaya: String { t(en: "Open Himalaya", zhHans: "打开主窗口", zhHant: "開啟主視窗", ja: "メインウィンドウを開く", de: "Hauptfenster öffnen") }
    public var launchAntigravity: String { t(en: "Launch Antigravity", zhHans: "启动 Antigravity", zhHant: "啟動 Antigravity", ja: "Antigravity を起動", de: "Antigravity starten") }
    public var cancelLaunchAntigravity: String { t(en: "Cancel Launch", zhHans: "取消启动", zhHant: "取消啟動", ja: "起動をキャンセル", de: "Start abbrechen") }
    public var quitHimalaya: String { t(en: "Quit Himalaya", zhHans: "退出 Himalaya", zhHant: "結束 Himalaya", ja: "Himalaya を終了", de: "Himalaya beenden") }
    public var menuBarProxyTitle: String { t(en: "External Proxy", zhHans: "外部代理", zhHant: "外部代理", ja: "外部プロキシ", de: "Externer Proxy") }
    public var menuBarDiagnosticsTitle: String { t(en: "Network Check", zhHans: "环境体检", zhHant: "環境檢測", ja: "ネットワーク診断", de: "Netzwerkprüfung") }
    public var menuBarAntigravityTitle: String { t(en: "Direct Launch", zhHans: "原版直启", zhHant: "原版直啟", ja: "直接起動", de: "Direktstart") }
    public var menuBarDiagnosticsReady: String { t(en: "Ready", zhHans: "已就绪", zhHant: "已就緒", ja: "準備完了", de: "Bereit") }
    public var menuBarDiagnosticsRestricted: String { t(en: "Restricted", zhHans: "存在提醒", zhHant: "存在提醒", ja: "注意あり", de: "Eingeschränkt") }
    public var menuBarDiagnosticsBlocked: String { t(en: "Blocked", zhHans: "已阻断", zhHant: "已阻斷", ja: "ブロック", de: "Blockiert") }
    public var menuBarDiagnosticsUntested: String { t(en: "Untested", zhHans: "未检测", zhHant: "未檢測", ja: "未診断", de: "Ungeprüft") }
    public var menuBarDiagnosticsRunning: String { t(en: "Checking…", zhHans: "检测中…", zhHant: "檢測中…", ja: "診断中…", de: "Prüfe…") }
    public var menuBarAntigravityNotRunning: String { t(en: "Not running", zhHans: "未运行", zhHant: "未執行", ja: "未起動", de: "Nicht aktiv") }
    public var menuBarAntigravityLaunching: String { t(en: "Launching…", zhHans: "正在启动…", zhHant: "正在啟動…", ja: "起動中…", de: "Startet…") }
    public var menuBarAntigravityNotInstalled: String { t(en: "Not installed", zhHans: "未检测到安装", zhHant: "未偵測到安裝", ja: "未インストール", de: "Nicht installiert") }
    public var menuBarTestProxy: String { t(en: "Test", zhHans: "测速", zhHant: "測速", ja: "テスト", de: "Testen") }
    public var menuBarTestingProxy: String { t(en: "Testing…", zhHans: "测速中…", zhHant: "測速中…", ja: "確認中…", de: "Prüfe…") }
    public var menuBarTimezoneShortTitle: String { t(en: "Timezone", zhHans: "时区", zhHant: "時區", ja: "時差", de: "Zeitzone") }
    public var menuBarTimezoneAlignedShort: String { t(en: "Aligned", zhHans: "一致", zhHant: "一致", ja: "一致", de: "Gleich") }
    public var menuBarStatusHealthy: String { t(en: "Healthy", zhHans: "运行正常", zhHant: "運作正常", ja: "正常", de: "Bereit") }
    public var menuBarStatusWarning: String { t(en: "Attention", zhHans: "存在提醒", zhHant: "存在提醒", ja: "注意", de: "Hinweis") }
    public var menuBarStatusCritical: String { t(en: "Action needed", zhHans: "需要处理", zhHant: "需要處理", ja: "要対応", de: "Handlungsbedarf") }
    public var menuBarStatusStandby: String { t(en: "Standby", zhHans: "待检测", zhHant: "待檢測", ja: "待機中", de: "Standby") }
    public var menuBarUsageIdle: String { t(en: "No data", zhHans: "暂无记录", zhHant: "尚無記錄", ja: "記録なし", de: "Keine Daten") }
    public var menuBarLogsQuiet: String { t(en: "Quiet", zhHans: "无异常", zhHant: "無異常", ja: "異常なし", de: "Ruhig") }

    public func menuBarLogsErrors(count: Int) -> String {
        t(
            en: count == 1 ? "1 error" : "\(count) errors",
            zhHans: "\(count) 条错误",
            zhHant: "\(count) 筆錯誤",
            ja: "エラー \(count) 件",
            de: "\(count) Fehler"
        )
    }

    public func menuBarLogsWarnings(count: Int) -> String {
        t(
            en: count == 1 ? "1 warning" : "\(count) warnings",
            zhHans: "\(count) 条警告",
            zhHant: "\(count) 筆警告",
            ja: "警告 \(count) 件",
            de: count == 1 ? "1 Warnung" : "\(count) Warnungen"
        )
    }

    public func menuBarLogsEntries(count: Int) -> String {
        t(
            en: count == 1 ? "1 entry" : "\(count) entries",
            zhHans: "\(count) 条记录",
            zhHant: "\(count) 筆記錄",
            ja: "\(count) 件",
            de: count == 1 ? "1 Eintrag" : "\(count) Einträge"
        )
    }

    public func menuBarAntigravityRunning(pid: Int32) -> String {
        t(
            en: "Running · PID \(pid)",
            zhHans: "运行中 · PID \(pid)",
            zhHant: "執行中 · PID \(pid)",
            ja: "起動中 · PID \(pid)",
            de: "Aktiv · PID \(pid)"
        )
    }

    // MARK: - Proxy Hub (External Proxy Only)
    public var modeExternalProxy: String { t(en: "External Proxy", zhHans: "外部代理", zhHant: "外部代理", ja: "外部プロキシ", de: "Externer Proxy") }
    public var statusOffline: String { t(en: "Offline", zhHans: "未连通", zhHant: "未連線", ja: "オフライン", de: "Offline") }
    public var statusHTTPOnly: String { t(en: "HTTP Only", zhHans: "仅 HTTP", zhHant: "僅 HTTP", ja: "HTTP のみ", de: "Nur HTTP") }
    public var statusProbing: String { t(en: "Testing…", zhHans: "检测中…", zhHant: "檢測中…", ja: "確認中…", de: "Prüfe…") }
    public var statusPendingProbe: String { t(en: "Untested", zhHans: "待检测", zhHant: "待檢測", ja: "未確認", de: "Ungeprüft") }

    public var sectionProxyStatus: String { t(en: "Proxy Status", zhHans: "代理状态", zhHant: "代理狀態", ja: "プロキシ状態", de: "Proxy-Status") }
    public var sectionExternalProxy: String { t(en: "External Proxy", zhHans: "外部代理配置", zhHant: "外部代理設定", ja: "外部プロキシ設定", de: "Externer Proxy") }
    public var proxyLatencyLabel: String { t(en: "Latency", zhHans: "延迟", zhHant: "延遲", ja: "レイテンシ", de: "Latenz") }
    public var proxyUnreachableShort: String { t(en: "Offline", zhHans: "不可达", zhHant: "無法連線", ja: "到達不可", de: "Offline") }
    public var proxyLastCheckedHelp: String { t(en: "Last checked", zhHans: "上次检测", zhHant: "上次檢測", ja: "前回の確認", de: "Zuletzt geprüft") }
    public var proxyProtocolsLabel: String { t(en: "Protocols", zhHans: "协议", zhHant: "協定", ja: "プロトコル", de: "Protokolle") }
    public var proxyQuickFillLabel: String { t(en: "Quick Fill", zhHans: "快速填入", zhHant: "快速填入", ja: "クイック入力", de: "Schnellauswahl") }
    public var sectionProxyNode: String { t(en: "Proxy Endpoint", zhHans: "代理节点", zhHant: "代理節點", ja: "プロキシノード", de: "Proxy-Endpunkt") }
    public var systemProxy: String { t(en: "System Proxy", zhHans: "系统代理", zhHant: "系統代理", ja: "システムプロキシ", de: "System-Proxy") }
    public var autoScan: String { t(en: "Auto Scan", zhHans: "自动扫描", zhHant: "自動掃描", ja: "自動スキャン", de: "Auto-Scan") }
    public var presetLabel: String { t(en: "Preset", zhHans: "预设", zhHant: "預設", ja: "プリセット", de: "Vorlage") }
    public var presetCustom: String { t(en: "Custom", zhHans: "自定义", zhHant: "自訂", ja: "カスタム", de: "Benutzerdefiniert") }
    public var presetSingBoxExternal: String { t(en: "sing-box (External)", zhHans: "sing-box（外部）", zhHant: "sing-box（外部）", ja: "sing-box（外部）", de: "sing-box (Extern)") }
    public var proxyNoProxyHint: String { t(en: "Comma-separated · generates --proxy-bypass-list", zhHans: "逗号分隔 · 同时生成 --proxy-bypass-list", zhHant: "逗號分隔 · 同時產生 --proxy-bypass-list", ja: "カンマ区切り・--proxy-bypass-list を生成", de: "Kommagetrennt · erzeugt --proxy-bypass-list") }
    public var proxyHostHint: String { t(en: "IPv4 / IPv6 / Hostname", zhHans: "IPv4 / IPv6 / 主机名", zhHant: "IPv4 / IPv6 / 主機名稱", ja: "IPv4 / IPv6 / ホスト名", de: "IPv4 / IPv6 / Hostname") }
    public var proxyHostInvalidShort: String { t(en: "Invalid host address", zhHans: "主机格式无效", zhHant: "主機格式無效", ja: "ホスト形式が無効です", de: "Ungültige Host-Adresse") }
    public var proxyPortInvalidShort: String { t(en: "Port must be 1–65535", zhHans: "端口需为 1–65535 的整数", zhHant: "連接埠須為 1–65535 的整數", ja: "ポートは 1–65535 の整数", de: "Port muss 1–65535 sein") }
    public var proxyMixedPortHint: String { t(en: "Mixed port (SOCKS5 + HTTP)", zhHans: "客户端混合端口（SOCKS5 + HTTP）", zhHant: "用戶端混合連接埠（SOCKS5 + HTTP）", ja: "混合ポート（SOCKS5 + HTTP）", de: "Gemischter Port (SOCKS5 + HTTP)") }
    public var proxySocksPortHint: String { t(en: "Used by --proxy-server", zhHans: "原版直启 --proxy-server 使用此端口", zhHant: "原版直啟 --proxy-server 使用此連接埠", ja: "--proxy-server に使用", de: "Für --proxy-server verwendet") }
    public var proxyHttpPortHint: String { t(en: "Written to HTTP_PROXY", zhHans: "写入 HTTP_PROXY", zhHant: "寫入 HTTP_PROXY", ja: "HTTP_PROXY に設定", de: "Für HTTP_PROXY") }
    public var proxyHttpsPortHint: String { t(en: "Written to HTTPS_PROXY", zhHans: "写入 HTTPS_PROXY", zhHant: "寫入 HTTPS_PROXY", ja: "HTTPS_PROXY に設定", de: "Für HTTPS_PROXY") }
    public var proxyTestShort: String { t(en: "Test", zhHans: "测速", zhHant: "測速", ja: "テスト", de: "Testen") }
    public var proxyProbeCancelledToast: String { t(en: "Proxy test cancelled", zhHans: "已取消测速", zhHant: "已取消測速", ja: "接続テストをキャンセルしました", de: "Proxy-Test abgebrochen") }
    public var routingModeLabel: String { t(en: "Routing Mode", zhHans: "网络模式", zhHant: "網路模式", ja: "ルーティング方式", de: "Routing-Modus") }
    public var routingModeExternal: String { t(en: "External Proxy", zhHans: "外部代理", zhHant: "外部代理", ja: "外部プロキシ", de: "Externer Proxy") }
    public var routingModeDirect: String { t(en: "Direct / Gateway", zhHans: "旁路由 / 直连", zhHant: "旁路由 / 直連", ja: "直接 / ゲートウェイ", de: "Direkt / Gateway") }
    public var routingModeDirectShort: String { t(en: "Direct / Transparent Gateway", zhHans: "旁路由 / 直连模式", zhHant: "旁路由 / 直連模式", ja: "直接 / 透過ゲートウェイ", de: "Direkt / Transparenter Gateway") }
    public var routingModeDirectBadge: String { t(en: "Direct", zhHans: "直连", zhHant: "直連", ja: "直接", de: "Direkt") }
    public var routingModeDirectHint: String {
        t(
            en: "For bypass routers, TUN, VPNs, or direct networks. No local proxy port or proxy env vars will be injected.",
            zhHans: "适用于旁路由、TUN、系统 VPN 或直连网络；无需本地代理端口，启动时不注入代理环境变量。",
            zhHant: "適用於旁路由、TUN、系統 VPN 或直連環境；無須本機代理連接埠，啟動時不注入代理環境變數。",
            ja: "バイパスルーター・TUN・VPN・直接接続向け。ローカルポート不要でプロキシ環境変数を注入しません。",
            de: "Für Bypass-Router, TUN, VPN oder direkte Netze. Kein lokaler Proxy-Port und keine Proxy-Umgebungsvariablen."
        )
    }
    public var portModeLabel: String { t(en: "Port Mode", zhHans: "端口模式", zhHant: "連接埠模式", ja: "ポート方式", de: "Port-Modus") }
    public var portModeMixed: String { t(en: "Mixed Port", zhHans: "混合端口", zhHant: "混合連接埠", ja: "混合ポート", de: "Gemischter Port") }
    public var portModeSplit: String { t(en: "Split Ports", zhHans: "分协议", zhHant: "分協定", ja: "プロトコル別", de: "Getrennte Ports") }
    public var portModeSocks5Only: String { t(en: "SOCKS5 Only", zhHans: "纯 SOCKS5", zhHant: "純 SOCKS5", ja: "SOCKS5 専用", de: "Nur SOCKS5") }
    public var proxySocksOnlyPortHint: String { t(en: "SOCKS5h only · omits HTTP_PROXY / NODE_USE_ENV_PROXY", zhHans: "仅注入 SOCKS5h，不写入 HTTP_PROXY / NODE_USE_ENV_PROXY", zhHant: "僅注入 SOCKS5h，不寫入 HTTP_PROXY / NODE_USE_ENV_PROXY", ja: "SOCKS5h のみ設定（HTTP_PROXY を除外）", de: "Nur SOCKS5h · ohne HTTP_PROXY / NODE_USE_ENV_PROXY") }
    public var hostLabel: String { t(en: "Address", zhHans: "地址", zhHant: "位址", ja: "アドレス", de: "Adresse") }
    public var portLabel: String { t(en: "Port", zhHans: "端口", zhHant: "連接埠", ja: "ポート", de: "Port") }
    public var noSystemProxyFound: String { t(en: "No active macOS system proxy found", zhHans: "未检测到开启的 macOS 系统代理", zhHant: "未偵測到啟用的 macOS 系統代理", ja: "有効な macOS システムプロキシが見つかりません", de: "Kein aktiver macOS-Systemproxy gefunden") }
    public var noLocalProxyFound: String { t(en: "No local SOCKS5 proxy detected", zhHans: "未扫描到本机 SOCKS5 代理端口", zhHant: "未掃描到本機 SOCKS5 代理連接埠", ja: "ローカル SOCKS5 プロキシが見つかりません", de: "Kein lokaler SOCKS5-Proxy gefunden") }
    public var httpOnlyWarning: String { t(en: "Port is HTTP-only; configure a SOCKS5 or mixed port", zhHans: "当前端口为纯 HTTP，请使用 SOCKS5 或混合端口", zhHant: "目前連接埠為純 HTTP，請使用 SOCKS5 或混合連接埠", ja: "HTTP 専用ポートです。SOCKS5 または混合ポートを設定してください", de: "Nur-HTTP-Port erkannt; SOCKS5- oder gemischter Port erforderlich") }
    public var probeAuthRequired: String { t(en: "SOCKS5 proxy requires authentication, which is not supported", zhHans: "SOCKS5 代理要求鉴权，当前模式暂不支持", zhHant: "SOCKS5 代理要求驗證，目前模式暫不支援", ja: "SOCKS5 プロキシが認証を要求しています（未対応）", de: "SOCKS5-Proxy erfordert Authentifizierung (nicht unterstützt)") }
    public var chooseDetectedProxy: String { t(en: "Choose Proxy", zhHans: "选择代理", zhHant: "選擇代理", ja: "プロキシを選択", de: "Proxy wählen") }
    public var testConnection: String { t(en: "Test Connection", zhHans: "测试连接", zhHant: "測試連線", ja: "接続テスト", de: "Verbindung testen") }
    public var retestConnection: String { t(en: "Retest", zhHans: "重新测试", zhHant: "重新測試", ja: "再テスト", de: "Erneut testen") }
    public var probePendingHint: String { t(en: "Not tested · Click Test or press ↵", zhHans: "待检测 · 点击测试或按 ↵", zhHant: "待檢測 · 點擊測試或按 ↵", ja: "未確認 · テストまたは ↵ で確認", de: "Ungeprüft · Testen oder ↵ drücken") }
    public var probeFailedUnreachable: String { t(en: "Connection refused / unreachable", zhHans: "连接被拒绝 / 不可达", zhHant: "連線被拒絕 / 無法連線", ja: "接続拒否 / 到達不可", de: "Verbindung abgelehnt / nicht erreichbar") }
    public var probeFailedAuth: String { t(en: "Authentication required", zhHans: "需要鉴权", zhHant: "需要驗證", ja: "認証が必要", de: "Authentifizierung erforderlich") }
    public var probeFailedHttpOnly: String { t(en: "HTTP only, SOCKS5 required", zhHans: "仅支持 HTTP，需 SOCKS5", zhHant: "僅支援 HTTP，需 SOCKS5", ja: "HTTP 専用（SOCKS5 必須）", de: "Nur HTTP, SOCKS5 erforderlich") }
    public var probeFailedSplitHttp: String { t(en: "SOCKS5 OK, HTTP/HTTPS unreachable", zhHans: "SOCKS5 已通，HTTP/HTTPS 不可达", zhHant: "SOCKS5 已通，HTTP/HTTPS 無法連線", ja: "SOCKS5 可、HTTP/HTTPS 不可", de: "SOCKS5 OK, HTTP/HTTPS nicht erreichbar") }
    public var probeSplitConnected: String { t(en: "Split ports connected", zhHans: "分协议已连通", zhHant: "分協定已連線", ja: "プロトコル別接続済み", de: "Getrennte Ports verbunden") }
    public var probeSplitPending: String { t(en: "Split ports untested", zhHans: "分协议待检测", zhHant: "分協定待檢測", ja: "プロトコル別未確認", de: "Getrennte Ports ungeprüft") }
    public var probeInvalidHost: String { t(en: "Enter a valid proxy host address before testing.", zhHans: "请输入有效的代理主机地址后再测试。", zhHant: "請輸入有效的代理主機位址後再測試。", ja: "有効なプロキシホストを入力してからテストしてください。", de: "Bitte geben Sie vor dem Test eine gültige Proxy-Adresse ein.") }
    public var probeInvalidPort: String { t(en: "Enter a valid port number (1–65535) before testing.", zhHans: "请输入有效的端口号（1–65535）后再测试。", zhHant: "請輸入有效的連接埠號（1–65535）後再測試。", ja: "有効なポート番号（1–65535）を入力してからテストしてください。", de: "Bitte geben Sie vor dem Test einen gültigen Port (1–65535) ein.") }

    public func probingEndpoint(_ endpoint: String) -> String {
        t(
            en: "Testing \(endpoint)…",
            zhHans: "正在检测 \(endpoint)…",
            zhHant: "正在檢測 \(endpoint)…",
            ja: "\(endpoint) を確認中…",
            de: "Prüfe \(endpoint)…"
        )
    }

    public func probeConnected(latencyMs: Int?) -> String {
        if let latencyMs {
            return t(
                en: "Connected · \(latencyMs) ms",
                zhHans: "已连通 · \(latencyMs) ms",
                zhHant: "已連線 · \(latencyMs) ms",
                ja: "接続済み · \(latencyMs) ms",
                de: "Verbunden · \(latencyMs) ms"
            )
        }
        return t(
            en: "Connected",
            zhHans: "已连通",
            zhHant: "已連線",
            ja: "接続済み",
            de: "Verbunden"
        )
    }

    public func probeUnreachable(host: String, port: Int) -> String {
        t(
            en: "Proxy unreachable at \(host):\(port). Check that your proxy service is running.",
            zhHans: "无法连接代理 \(host):\(port)，请确认代理服务已启动。",
            zhHant: "無法連線代理 \(host):\(port)，請確認代理服務已啟動。",
            ja: "プロキシ \(host):\(port) に接続できません。プロキシが起動中か確認してください。",
            de: "Proxy unter \(host):\(port) nicht erreichbar. Prüfen Sie, ob der Dienst läuft."
        )
    }

    public func probeSplitHttpUnreachable(host: String, httpPort: Int, httpsPort: Int) -> String {
        t(
            en: "SOCKS5 reachable, but HTTP (\(httpPort)) / HTTPS (\(httpsPort)) port on \(host) is unreachable.",
            zhHans: "SOCKS5 已连通，但 \(host) 的 HTTP (\(httpPort)) / HTTPS (\(httpsPort)) 端口未连通。",
            zhHant: "SOCKS5 已連線，但 \(host) 的 HTTP (\(httpPort)) / HTTPS (\(httpsPort)) 連接埠未連線。",
            ja: "SOCKS5 は接続可能ですが、\(host) の HTTP (\(httpPort)) / HTTPS (\(httpsPort)) ポートに到達できません。",
            de: "SOCKS5 erreichbar, aber HTTP (\(httpPort)) / HTTPS (\(httpsPort)) auf \(host) ist nicht erreichbar."
        )
    }

    // MARK: - Antigravity (Direct Original Launch & Network Diagnostics)
    public var launch: String { t(en: "Launch", zhHans: "启动", zhHant: "啟動", ja: "起動", de: "Starten") }
    public var downloadAntigravity: String { t(en: "Download Antigravity", zhHans: "下载 Antigravity", zhHant: "下載 Antigravity", ja: "Antigravity をダウンロード", de: "Antigravity laden") }
    public var installViaHomebrew: String { t(en: "Install with Homebrew", zhHans: "Homebrew 安装", zhHant: "Homebrew 安裝", ja: "Homebrew でインストール", de: "Mit Homebrew installieren") }
    public var rescan: String { t(en: "Rescan", zhHans: "重新扫描", zhHant: "重新掃描", ja: "再スキャン", de: "Erneut suchen") }
    public var engineDirectOriginal: String { t(en: "Direct Original", zhHans: "原版直启", zhHant: "原版直啟", ja: "オリジナル直起動", de: "Direktstart") }
    public var sourceAppLabel: String { t(en: "Source App", zhHans: "源应用", zhHant: "來源應用", ja: "ソースアプリ", de: "Quell-App") }
    public var revealInFinder: String { t(en: "Reveal in Finder", zhHans: "在 Finder 中显示", zhHant: "在 Finder 中顯示", ja: "Finder で表示", de: "Im Finder zeigen") }
    public var viewLogs: String { t(en: "View Logs", zhHans: "查看日志", zhHant: "檢視日誌", ja: "ログを表示", de: "Protokolle") }
    public var sectionSecurity: String { t(en: "Launch Policy", zhHans: "启动策略", zhHant: "啟動策略", ja: "起動ポリシー", de: "Start-Richtlinie") }
    public var preLaunchGate: String { t(en: "Pre-Launch Gate", zhHans: "启动前门禁", zhHant: "啟動前門禁", ja: "起動前ゲート", de: "Start-Gate") }
    public var preLaunchGateDemo: String {
        t(
            en: "Runs the 5-probe network check before launching and stops on any blocker. Single-instance check always runs even when disabled.",
            zhHans: "启动前依次执行 5 项网络环境检测，存在阻塞即中止启动；单实例校验始终执行，即使关闭门禁也不会跳过。",
            zhHant: "啟動前依序執行 5 項網路環境檢測，存在阻塞即中止啟動；單實例校驗始終執行，即使關閉門禁也不會略過。",
            ja: "起動前に 5 項目ネットワーク診断を実行し、問題があれば起動を中止します。単一インスタンス確認は無効時も常に実行されます。",
            de: "Führt vor dem Start alle 5 Netzwerkprüfungen aus und blockiert bei Problemen. Die Einzelinstanzprüfung läuft auch deaktiviert immer."
        )
    }
    public var blockUDP: String { t(en: "Disable QUIC / Non-Proxied UDP", zhHans: "禁用 QUIC / 阻断非代理 UDP", zhHant: "停用 QUIC / 阻斷非代理 UDP", ja: "QUIC / 非プロキシ UDP を無効化", de: "QUIC / Nicht-Proxy-UDP deaktivieren") }
    public var blockUDPDemo: String {
        t(
            en: "Passes Chromium --disable-quic and --force-webrtc-ip-handling-policy=disable_non_proxied_udp flags to prevent non-proxied UDP leaks.",
            zhHans: "向原版进程传递 Chromium --disable-quic 与 --force-webrtc-ip-handling-policy=disable_non_proxied_udp，防止非代理 UDP 泄漏。",
            zhHant: "向原版行程傳遞 Chromium --disable-quic 與 --force-webrtc-ip-handling-policy=disable_non_proxied_udp，防止非代理 UDP 洩漏。",
            ja: "Chromium の --disable-quic と --force-webrtc-ip-handling-policy=disable_non_proxied_udp を渡し、非プロキシ UDP 漏洩を防止します。",
            de: "Übergibt --disable-quic und --force-webrtc-ip-handling-policy=disable_non_proxied_udp an Chromium, um unproxied UDP-Leaks zu verhindern."
        )
    }

    public var agDirectLaunchHeroTitle: String { t(en: "Compliant Direct Launch", zhHans: "原版合规直启", zhHant: "原版合規直啟", ja: "コンプライアンス準拠ダイレクト起動", de: "Regelkonformer Direktstart") }
    public var agZeroModifyBadge: String { t(en: "Zero-Modify", zhHans: "零修改直启", zhHant: "零修改直啟", ja: "無改変起動", de: "Unverändert") }
    public var agDirectLaunchDemo: String {
        t(
            en: "Launches original Antigravity directly with standard Chromium flags (--proxy-server, --proxy-bypass-list) and POSIX proxy env vars. Zero copy, modification, or re-signing.",
            zhHans: "直接执行原版二进制：不复制、不修改、不重签应用包。代理仅通过官方 Chromium 开关（--proxy-server、--proxy-bypass-list）与标准 POSIX 环境变量传递。",
            zhHant: "直接執行原版二進位檔：不複製、不修改、不重簽應用封裝。代理僅透過官方 Chromium 參數與標準 POSIX 環境變數傳遞。",
            ja: "原本のバイナリを複製・改変・再署名せずに直接起動します。標準の Chromium フラグと POSIX プロキシ環境変数のみを使用します。",
            de: "Startet das Original ohne Kopie, Änderung oder Neusignierung – ausschließlich über Standard-Chromium-Flags und POSIX-Proxy-Umgebungsvariablen."
        )
    }
    public var agTargetAppLabel: String { t(en: "Target App", zhHans: "目标应用", zhHant: "目標應用", ja: "対象アプリ", de: "Ziel-App") }
    public var agNotInstalledTitle: String { t(en: "Antigravity Not Found", zhHans: "未检测到 Antigravity", zhHant: "未偵測到 Antigravity", ja: "Antigravity が見つかりません", de: "Antigravity nicht gefunden") }
    public var agNotInstalledSubtitle: String { t(en: "Install the official app in /Applications or ~/Applications, then rescan.", zhHans: "请从官网或 Homebrew 安装原版应用至 /Applications 后重新扫描。", zhHant: "請從官網或 Homebrew 安裝原版應用至 /Applications 後重新掃描。", ja: "公式サイトまたは Homebrew でインストール後、再スキャンしてください。", de: "Installieren Sie die offizielle App über die Website oder Homebrew und suchen Sie erneut.") }
    public var agCancelLaunch: String { t(en: "Cancel Launch", zhHans: "取消启动", zhHant: "取消啟動", ja: "起動をキャンセル", de: "Start abbrechen") }
    public var agLaunching: String { t(en: "Launching…", zhHans: "正在启动…", zhHant: "正在啟動…", ja: "起動中…", de: "Wird gestartet…") }
    public var agRunning: String { t(en: "Running", zhHans: "运行中", zhHant: "執行中", ja: "実行中", de: "Läuft") }
    public var agInstallingHomebrew: String { t(en: "Installing via Homebrew…", zhHans: "Homebrew 安装中…", zhHant: "Homebrew 安裝中…", ja: "Homebrew インストール中…", de: "Homebrew-Installation…") }
    public var agGateCheckingConflict: String { t(en: "Checking single-instance status…", zhHans: "正在执行单实例校验…", zhHant: "正在執行單實例校驗…", ja: "単一インスタンスを確認中…", de: "Prüfe Einzelinstanz…") }
    public var agGateRunning: String { t(en: "Running Pre-Launch Gate & single-instance check…", zhHans: "正在执行 Pre-Launch Gate · 网络门禁 + 单实例校验…", zhHant: "正在執行 Pre-Launch Gate · 網路門禁 + 單實例校驗…", ja: "起動前ゲートと単一インスタンスを検証中…", de: "Führe Start-Gate & Einzelinstanzprüfung aus…") }
    public var agGateLaunching: String { t(en: "Gate passed · launching original Antigravity…", zhHans: "门禁通过 · 正在启动原版 Antigravity…", zhHant: "門禁通過 · 正在啟動原版 Antigravity…", ja: "ゲート通過・原本の Antigravity を起動中…", de: "Gate bestanden · starte Original-Antigravity…") }
    public var agGateDisabledHint: String { t(en: "Network gate off · single-instance check still runs", zhHans: "网络门禁已关闭 · 启动前仅执行单实例校验", zhHant: "網路門禁已關閉 · 啟動前僅執行單實例校驗", ja: "ネットワークゲート無効・単一インスタンス確認のみ実行", de: "Netzwerk-Gate aus · Einzelinstanz wird weiterhin geprüft") }
    public var agGateDefaultHint: String { t(en: "Runs 5-probe network gate & single-instance check before launch", zhHans: "启动前自动执行网络门禁（5 项）与单实例校验", zhHant: "啟動前自動執行網路門禁（5 項）與單實例校驗", ja: "起動前に 5 項目ネットワーク診断と単一インスタンス確認を実行", de: "Führt vor dem Start 5 Netzwerkprüfungen & Einzelinstanz-Check aus") }
    public var agGatePassedHint: String { t(en: "Pre-launch diagnostics passed · ready to launch", zhHans: "门禁预检通过 · 环境就绪", zhHant: "門禁預檢通過 · 環境就緒", ja: "事前診断に合格・起動準備完了", de: "Vorabprüfung bestanden · startbereit") }
    public var agGateRestrictedHint: String { t(en: "Egress region may be restricted · launch allowed, consider switching node", zhHans: "出口地域可能受限 · 仍可启动，建议先切换节点", zhHant: "出口地域可能受限 · 仍可啟動，建議先切換節點", ja: "出口地域が制限される可能性があります（起動は可能・ノード切替推奨）", de: "Ausgangsregion evtl. eingeschränkt · Start möglich, Knotenwechsel empfohlen") }
    public var agGateBlockedPrefix: String { t(en: "Launch Blocked", zhHans: "启动已阻断", zhHant: "啟動已阻斷", ja: "起動をブロック", de: "Start blockiert") }
    public var agGateStaleBlockedHint: String { t(en: "Last check found a blocker · launch will be blocked", zhHans: "最近检测存在阻塞 · 启动将被拦截", zhHant: "最近檢測存在阻塞 · 啟動將被攔截", ja: "直近の診断でブロック要因あり・起動は遮断されます", de: "Letzte Prüfung fand Blocker · Start wird blockiert") }
    public var agLaunchedToast: String { t(en: "Launched original Antigravity with proxy arguments", zhHans: "已以代理参数启动原版 Antigravity", zhHant: "已以代理參數啟動原版 Antigravity", ja: "プロキシ設定付きで原本 Antigravity を起動しました", de: "Original-Antigravity mit Proxy-Parametern gestartet") }
    public var agLaunchedRestrictedToast: String { t(en: "Launched Antigravity · egress region may be restricted, consider switching proxy node", zhHans: "已启动 Antigravity · 出口地域可能受限，建议切换节点", zhHant: "已啟動 Antigravity · 出口地域可能受限，建議切換節點", ja: "Antigravity を起動しました（出口地域が制限される可能性あり）", de: "Antigravity gestartet · Ausgangsregion evtl. eingeschränkt") }
    public var agGoToProxyHub: String { t(en: "Open Proxy", zhHans: "前往代理中心", zhHant: "前往代理中心", ja: "プロキシ設定へ", de: "Zum Proxy") }
    public var sectionLaunchPolicy: String { t(en: "Launch Policy", zhHans: "启动策略", zhHant: "啟動策略", ja: "起動ポリシー", de: "Startrichtlinie") }
    public var agEffectiveArgumentsLabel: String { t(en: "Effective Launch Arguments", zhHans: "生效启动参数", zhHant: "生效啟動參數", ja: "有効な起動引数", de: "Aktive Startparameter") }
    public var agEffectiveArgumentsHelp: String {
        t(
            en: "Inspect full Chromium flags and POSIX proxy environment variables",
            zhHans: "查看原版直启传递的完整 Chromium 参数与 POSIX 代理环境变量",
            zhHant: "檢視原版直啟傳遞的完整 Chromium 參數與 POSIX 代理環境變數",
            ja: "オリジナル直起動に渡す Chromium 引数と POSIX プロキシ環境変数を確認",
            de: "Vollständige Chromium-Flags und POSIX-Proxy-Umgebungsvariablen ansehen"
        )
    }
    public var agViewArgumentsButton: String { t(en: "Inspect…", zhHans: "查看…", zhHant: "檢視…", ja: "確認…", de: "Ansehen…") }
    public var sectionAgyCLI: String { t(en: "Antigravity CLI (agy)", zhHans: "Antigravity CLI (agy)", zhHant: "Antigravity CLI (agy)", ja: "Antigravity CLI (agy)", de: "Antigravity CLI (agy)") }
    public var agAgyTerminalLaunchLabel: String { t(en: "Terminal Login & Launch", zhHans: "终端登录启动", zhHant: "終端機登入啟動", ja: "ターミナルログイン起動", de: "Terminal-Login & Start") }
    public var agAgyTerminalLaunchHelp: String {
        t(
            en: "Opens macOS Terminal running agy with Himalaya's exact proxy environment for first-run Google OAuth login or CLI sessions",
            zhHans: "在 macOS 终端中携带 Himalaya 当前代理环境启动 agy，用于首次 Google OAuth 终端登录或日常 CLI 会话",
            zhHant: "在 macOS 終端機中攜帶 Himalaya 目前代理環境啟動 agy，用於首次 Google OAuth 終端登入或日常 CLI 工作階段",
            ja: "Himalaya のプロキシ環境で macOS ターミナルから agy を起動し、初回 Google OAuth ログインや CLI セッションを実行します",
            de: "Öffnet das macOS-Terminal mit agy und Himalayas aktiver Proxy-Umgebung für den Google-OAuth-Login oder CLI-Sitzungen"
        )
    }
    public var agAgyLaunchTerminalButton: String { t(en: "Open Terminal", zhHans: "终端启动", zhHant: "終端啟動", ja: "ターミナル起動", de: "Terminal öffnen") }
    public var agAgyCopyCommandHelp: String { t(en: "Copy agy terminal command", zhHans: "复制 agy 终端启动命令", zhHant: "複製 agy 終端啟動指令", ja: "agy 起動コマンドをコピー", de: "agy-Terminalbefehl kopieren") }
    public var agAgyNotDetected: String { t(en: "agy not detected", zhHans: "未检测到 agy", zhHant: "未偵測到 agy", ja: "agy 未検出", de: "agy nicht gefunden") }
    public var agAgyTerminalLaunchedToast: String { t(en: "Opened Terminal to launch & sign in with agy", zhHans: "已打开终端，可启动 agy 并登录", zhHant: "已開啟終端機，可啟動 agy 並登入", ja: "ターミナルを開きました（agy を起動してログインできます）", de: "Terminal für agy-Start und -Login geöffnet") }
    public var argsSectionAgyCLI: String { t(en: "Antigravity CLI (agy) Terminal Command", zhHans: "Antigravity CLI (agy) 终端启动命令", zhHant: "Antigravity CLI (agy) 終端啟動指令", ja: "Antigravity CLI (agy) ターミナルコマンド", de: "Antigravity CLI (agy) Terminalbefehl") }

    public func agRunningWithPID(_ pid: Int32) -> String {
        t(
            en: "Running · PID \(pid) · proxied launch",
            zhHans: "运行中 · PID \(pid) · 已携带代理参数启动",
            zhHant: "執行中 · PID \(pid) · 已攜帶代理參數啟動",
            ja: "稼働中 · PID \(pid) · プロキシ設定付き",
            de: "Läuft · PID \(pid) · mit Proxy-Parametern"
        )
    }

    public func agArgumentsSummary(extraArgCount: Int, envCount: Int) -> String {
        t(
            en: "+\(extraArgCount) flags · \(envCount) env vars",
            zhHans: "+\(extraArgCount) 项 · \(envCount) 个环境变量",
            zhHant: "+\(extraArgCount) 項 · \(envCount) 個環境變數",
            ja: "+\(extraArgCount) 項目 · 環境変数 \(envCount) 件",
            de: "+\(extraArgCount) Flags · \(envCount) Umgebungsvariablen"
        )
    }

    // MARK: - Network Diagnostics v2
    public var sectionNetworkDiagnostics: String { t(en: "Network Environment Check", zhHans: "网络环境检测", zhHant: "網路環境檢測", ja: "ネットワーク環境診断", de: "Netzwerkprüfung") }
    public var diagScopeDemo: String {
        t(
            en: "Tests only local proxy ports, public network endpoints (generate_204, public TLS handshake, public IP echo), and local process list. Zero Antigravity private API calls.",
            zhHans: "仅检测本机代理端口、经代理访问的公开端点（generate_204、公开 TLS 握手、公开 IP 回显服务）与本机进程状态。绝不调用任何 Antigravity 私有接口。",
            zhHant: "僅檢測本機代理連接埠、經代理存取的公開端點與本機行程狀態。絕不呼叫任何 Antigravity 私有介面。",
            ja: "ローカルプロキシ・公開エンドポイント（generate_204、公開 TLS、公開 IP 応答）・ローカルプロセスのみを検査します。非公開 API には一切アクセスしません。",
            de: "Prüft nur lokale Proxy-Ports, öffentliche Endpunkte (generate_204, öffentliches TLS, IP-Echo) und lokale Prozesse – keine privaten Antigravity-APIs."
        )
    }
    public var diagRunCheck: String { t(en: "Run Check", zhHans: "一键检测", zhHant: "一鍵檢測", ja: "診断を実行", de: "Prüfen") }
    public var diagRecheck: String { t(en: "Recheck", zhHans: "重新检测", zhHant: "重新檢測", ja: "再診断", de: "Neu prüfen") }
    public var diagCanceling: String { t(en: "Canceling…", zhHans: "正在中止…", zhHant: "正在中止…", ja: "中止中…", de: "Wird abgebrochen…") }
    public var diagVerdictUntested: String { t(en: "Untested", zhHans: "未检测", zhHant: "未檢測", ja: "未診断", de: "Ungeprüft") }
    public var diagVerdictRunning: String { t(en: "Checking", zhHans: "检测中", zhHant: "檢測中", ja: "診断中", de: "Prüfe") }
    public var diagVerdictCanceling: String { t(en: "Canceling", zhHans: "正在中止", zhHant: "正在中止", ja: "中止中", de: "Abbruch") }
    public var diagVerdictReady: String { t(en: "Ready", zhHans: "环境就绪", zhHant: "環境就緒", ja: "準備完了", de: "Bereit") }
    public var diagVerdictRestricted: String { t(en: "Region Restricted", zhHans: "区域受限", zhHant: "區域受限", ja: "地域制限の可能性", de: "Region eingeschränkt") }
    public var diagVerdictBlocked: String { t(en: "Blocked", zhHans: "检测到阻塞", zhHant: "偵測到阻塞", ja: "ブロック検出", de: "Blockiert") }
    public var diagVerdictStale: String { t(en: "Outdated", zhHans: "需重新检测", zhHant: "需重新檢測", ja: "再診断が必要", de: "Veraltet") }
    public var diagSubUntested: String { t(en: "Not checked yet · runs automatically on gated launch", zhHans: "尚未检测 · 启动时门禁会自动执行", zhHant: "尚未檢測 · 啟動時門禁會自動執行", ja: "未診断・ゲート起動時に自動実行されます", de: "Noch nicht geprüft · läuft automatisch beim Start-Gate") }
    public var diagSubRunningManual: String { t(en: "Running 5-probe diagnostics…", zhHans: "正在执行 5 项网络检测…", zhHant: "正在執行 5 項網路檢測…", ja: "5 項目ネットワーク診断を実行中…", de: "5 Netzwerkprüfungen laufen…") }
    public var diagSubRunningGate: String { t(en: "Pre-Launch Gate checking…", zhHans: "启动门禁正在检测…", zhHant: "啟動門禁正在檢測…", ja: "起動前ゲートが検証中…", de: "Start-Gate prüft…") }
    public var diagSubCanceling: String { t(en: "Aborting active probes and closing sockets…", zhHans: "正在中止探测，已发起的连接将被关闭", zhHant: "正在中止探測，已發起的連線將被關閉", ja: "診断を中止し接続を閉じています…", de: "Prüfungen werden abgebrochen und Verbindungen geschlossen…") }
    public var diagSubStale: String { t(en: "Configuration changed · recheck recommended", zhHans: "代理或策略已变更 · 建议重新检测", zhHant: "代理或策略已變更 · 建議重新檢測", ja: "設定が変更されました・再診断を推奨", de: "Konfiguration geändert · erneute Prüfung empfohlen") }
    public var diagCheckingShort: String { t(en: "Checking", zhHans: "检测中", zhHant: "檢測中", ja: "確認中", de: "Prüfe") }
    public var diagRowChecking: String { diagCheckingShort }
    public var diagRowSkipped: String { t(en: "Skipped", zhHans: "已跳过", zhHant: "已略過", ja: "スキップ", de: "Übersprungen") }
    public var diagCopySummary: String { t(en: "Copy Summary", zhHans: "复制诊断摘要", zhHant: "複製診斷摘要", ja: "診断サマリーをコピー", de: "Zusammenfassung kopieren") }
    public var diagRevealIPHelp: String { t(en: "Reveal full IP", zhHans: "显示完整 IP", zhHant: "顯示完整 IP", ja: "完全な IP を表示", de: "Vollständige IP zeigen") }
    public var diagMaskIPHelp: String { t(en: "Mask IP", zhHans: "脱敏显示 IP", zhHant: "脫敏顯示 IP", ja: "IP をマスク", de: "IP maskieren") }
    public var diagCopyIPHelp: String { t(en: "Copy egress IP", zhHans: "复制出口 IP", zhHant: "複製出口 IP", ja: "出口 IP をコピー", de: "Ausgangs-IP kopieren") }
    public var diagCopyDetailsHelp: String { t(en: "Copy technical details", zhHans: "复制技术详情", zhHant: "複製技術詳情", ja: "技術詳細をコピー", de: "Technische Details kopieren") }
    public var diagActivityPillHelp: String { t(en: "View check steps", zhHans: "查看检测步骤", zhHant: "檢視檢測步驟", ja: "診断ステップを表示", de: "Prüfschritte anzeigen") }
    public var diagActivityCancelHint: String { t(en: "Canceling restores previous result", zhHans: "取消后回退到上次结论", zhHant: "取消後回退至上次結論", ja: "キャンセルすると前回結果に戻ります", de: "Abbrechen stellt letztes Ergebnis wieder her") }
    public var diagActivityCancelingHint: String { t(en: "Closing active probe connections…", zhHans: "正在关闭探测连接…", zhHant: "正在關閉探測連線…", ja: "接続を閉じています…", de: "Verbindungen werden geschlossen…") }
    public var diagRegionRestrictedShort: String { t(en: "May be restricted", zhHans: "可能受限", zhHant: "可能受限", ja: "制限の可能性", de: "Evtl. eingeschränkt") }

    public func diagLastChecked(time: String, durationText: String, fromGate: Bool) -> String {
        if fromGate {
            return t(
                en: "Checked \(time) · \(durationText) · via Gate",
                zhHans: "上次检测 \(time) · 耗时 \(durationText) · 由启动门禁触发",
                zhHant: "上次檢測 \(time) · 耗時 \(durationText) · 由啟動門禁觸發",
                ja: "前回 \(time) · \(durationText) · ゲート経由",
                de: "Geprüft \(time) · \(durationText) · per Gate"
            )
        }
        return t(
            en: "Checked \(time) · \(durationText)",
            zhHans: "上次检测 \(time) · 耗时 \(durationText)",
            zhHant: "上次檢測 \(time) · 耗時 \(durationText)",
            ja: "前回 \(time) · \(durationText)",
            de: "Geprüft \(time) · \(durationText)"
        )
    }

    public func diagProbeTitle(_ probe: DiagnosticProbeID) -> String {
        switch probe {
        case .localProxyHandshake:
            return t(en: "Local Proxy Handshake", zhHans: "本地代理握手", zhHant: "本機代理交握", ja: "ローカルプロキシ接続", de: "Lokaler Proxy-Handshake")
        case .egressGeo:
            return t(en: "Egress IP & Region", zhHans: "出口 IP 与地域可用性", zhHant: "出口 IP 與地域可用性", ja: "出口 IP と地域可用性", de: "Ausgangs-IP & Region")
        case .upstreamTLS:
            return t(en: "Public HTTPS / TLS", zhHans: "上游公开 HTTPS / TLS 连通", zhHant: "上游公開 HTTPS / TLS 連通", ja: "公開 HTTPS / TLS 到達性", de: "Öffentliches HTTPS / TLS")
        case .dnsAndProtocolPolicy:
            return t(en: "DNS & UDP / QUIC Policy", zhHans: "DNS 与 UDP / QUIC 策略", zhHant: "DNS 與 UDP / QUIC 策略", ja: "DNS・UDP / QUIC ポリシー", de: "DNS- & UDP/QUIC-Richtlinie")
        case .singleInstance:
            return t(en: "Original Single-Instance", zhHans: "原版进程单实例状态", zhHant: "原版行程單實例狀態", ja: "原本単一インスタンス確認", de: "Original-Einzelinstanz")
        }
    }

    public func diagProbeShortTitle(_ probe: DiagnosticProbeID) -> String {
        switch probe {
        case .localProxyHandshake:
            return t(en: "Proxy", zhHans: "代理握手", zhHant: "代理交握", ja: "プロキシ", de: "Proxy")
        case .egressGeo:
            return t(en: "Egress", zhHans: "出口地域", zhHant: "出口地域", ja: "出口地域", de: "Region")
        case .upstreamTLS:
            return t(en: "TLS", zhHans: "公开 TLS", zhHant: "公開 TLS", ja: "公開 TLS", de: "TLS")
        case .dnsAndProtocolPolicy:
            return t(en: "DNS/UDP", zhHans: "DNS / UDP", zhHant: "DNS / UDP", ja: "DNS/UDP", de: "DNS/UDP")
        case .singleInstance:
            return t(en: "Instance", zhHans: "单实例", zhHant: "單實例", ja: "単一確認", de: "Instanz")
        }
    }

    public func diagProbeIdleHint(_ probe: DiagnosticProbeID, endpoint: String) -> String {
        switch probe {
        case .localProxyHandshake:
            return "SOCKS5 · \(endpoint)"
        case .egressGeo:
            return t(en: "Public IP echo through proxy", zhHans: "经代理访问公开 IP 回显服务", zhHant: "經代理存取公開 IP 回應服務", ja: "プロキシ経由で公開 IP 応答サービスを確認", de: "Öffentlicher IP-Echo-Dienst über Proxy")
        case .upstreamTLS:
            return t(en: "Public generate_204 & TLS handshake", zhHans: "公开端点 generate_204 · TLS 握手（仅网络层）", zhHant: "公開端點 generate_204 · TLS 交握（僅網路層）", ja: "公開 generate_204・TLS ハンドシェイク（ネットワーク層のみ）", de: "Öffentliches generate_204 & TLS-Handshake")
        case .dnsAndProtocolPolicy:
            return t(en: "socks5h DNS · QUIC · WebRTC · NO_PROXY", zhHans: "socks5h 远程解析 · QUIC · WebRTC · NO_PROXY", zhHant: "socks5h 遠端解析 · QUIC · WebRTC · NO_PROXY", ja: "socks5h リモート DNS・QUIC・WebRTC・NO_PROXY", de: "socks5h-DNS · QUIC · WebRTC · NO_PROXY")
        case .singleInstance:
            return t(en: "Checks whether Antigravity.app is already running", zhHans: "检查 Antigravity.app 是否已在运行", zhHant: "檢查 Antigravity.app 是否已在執行", ja: "Antigravity.app が起動済みか確認", de: "Prüft, ob Antigravity.app bereits läuft")
        }
    }

    // MARK: - Launch Arguments Sheet
    public var argsSheetTitle: String { t(en: "Effective Launch Arguments", zhHans: "生效启动参数", zhHant: "生效啟動參數", ja: "有効な起動引数", de: "Aktive Startparameter") }
    public var argsSectionArgv: String { t(en: "Command-Line Arguments (argv)", zhHans: "命令行参数（argv）", zhHant: "命令列參數（argv）", ja: "コマンドライン引数（argv）", de: "Kommandozeilen-Argumente (argv)") }
    public var argsSectionEnv: String { t(en: "Environment Variables (env)", zhHans: "环境变量（env）", zhHant: "環境變數（env）", ja: "環境変数（env）", de: "Umgebungsvariablen (env)") }
    public var argsCopyArgvHelp: String { t(en: "Copy command-line arguments", zhHans: "复制命令行参数", zhHant: "複製命令列參數", ja: "引数をコピー", de: "Argumente kopieren") }
    public var argsCopyEnvHelp: String { t(en: "Copy environment variables", zhHans: "复制环境变量", zhHant: "複製環境變數", ja: "環境変数をコピー", de: "Umgebungsvariablen kopieren") }
    public var argsCopyCommandButton: String { t(en: "Copy Launch Command", zhHans: "复制完整启动命令", zhHant: "複製完整啟動命令", ja: "起動コマンドをコピー", de: "Startbefehl kopieren") }

    public func argsComplianceNotice(_ appPath: String) -> String {
        t(
            en: "Passes only standard Chromium proxy flags and POSIX proxy env vars. Never copies, modifies, or re-signs \(appPath).",
            zhHans: "仅传递标准 Chromium 代理开关与 POSIX 代理环境变量；不复制、不修改、不重签 \(appPath)。",
            zhHant: "僅傳遞標準 Chromium 代理參數與 POSIX 代理環境變數；不複製、不修改、不重簽 \(appPath)。",
            ja: "標準の Chromium フラグと POSIX 環境変数のみを渡します。\(appPath) を複製・改変・再署名しません。",
            de: "Übergibt nur Standard-Chromium-Flags und POSIX-Umgebungsvariablen. Kopiert, ändert oder signiert \(appPath) niemals neu."
        )
    }

    public var originalAppRunningConflict: String {
        t(
            en: "Antigravity is already running. Chromium's single-instance lock will ignore proxy flags for a second launch. Quit Antigravity (⌘Q) first, then launch from Himalaya.",
            zhHans: "检测到原版 Antigravity 正在运行，Chromium 单实例锁会忽略新进程的代理参数。请先按 ⌘Q 退出原版应用，再从 Himalaya 启动。",
            zhHant: "偵測到原版 Antigravity 正在執行，Chromium 單實例鎖會忽略新行程的代理參數。請先按 ⌘Q 結束原版應用，再從 Himalaya 啟動。",
            ja: "Antigravity はすでに起動中です。Chromium の単一インスタンスロックにより代理フラグが無視されます。先に ⌘Q で終了してから Himalaya から起動してください。",
            de: "Antigravity läuft bereits. Die Chromium-Einzelinstanzsperre ignoriert Proxy-Flags beim Zweitstart. Bitte beenden Sie Antigravity (⌘Q) und starten Sie es dann aus Himalaya."
        )
    }

    public func gateBlockedReason(_ reason: LaunchBlockReason, host: String, port: Int) -> String {
        switch reason {
        case .unreachable:
            return t(
                en: "Pre-launch gate blocked: SOCKS5 proxy at \(host):\(port) is unreachable.",
                zhHans: "启动前门禁已拦截：无法连接 SOCKS5 代理 \(host):\(port)。",
                zhHant: "啟動前門禁已攔截：無法連線 SOCKS5 代理 \(host):\(port)。",
                ja: "起動前ゲートが遮断しました：SOCKS5 プロキシ \(host):\(port) に到達できません。",
                de: "Start-Gate blockiert: SOCKS5-Proxy unter \(host):\(port) nicht erreichbar."
            )
        case .httpOnlyPort:
            return t(
                en: "Pre-launch gate blocked: \(host):\(port) is HTTP-only; configure a SOCKS5 or mixed port.",
                zhHans: "启动前门禁已拦截：\(host):\(port) 为纯 HTTP 端口，请配置 SOCKS5 或混合端口。",
                zhHant: "啟動前門禁已攔截：\(host):\(port) 為純 HTTP 連接埠，請設定 SOCKS5 或混合連接埠。",
                ja: "起動前ゲートが遮断しました：\(host):\(port) は HTTP 専用ポートです。SOCKS5 または混合ポートを設定してください。",
                de: "Start-Gate blockiert: \(host):\(port) ist ein reiner HTTP-Port; SOCKS5- oder gemischter Port erforderlich."
            )
        case .authRequired:
            return t(
                en: "Pre-launch gate blocked: SOCKS5 proxy at \(host):\(port) requires authentication.",
                zhHans: "启动前门禁已拦截：SOCKS5 代理 \(host):\(port) 要求鉴权，当前模式不支持。",
                zhHant: "啟動前門禁已攔截：SOCKS5 代理 \(host):\(port) 要求驗證，目前模式不支援。",
                ja: "起動前ゲートが遮断しました：SOCKS5 プロキシ \(host):\(port) が認証を要求しています。",
                de: "Start-Gate blockiert: SOCKS5-Proxy unter \(host):\(port) erfordert Authentifizierung."
            )
        case .egressBlocked:
            return t(
                en: "Pre-launch gate blocked: proxy egress matched direct IP or resolved in blocked region (CN). Check proxy routing/node.",
                zhHans: "启动前门禁已拦截：出口 IP 与直连一致或出口位于受限地域（CN），疑似流量未走海外节点。",
                zhHant: "啟動前門禁已攔截：出口 IP 與直連一致或出口位於受限地域（CN），疑似流量未走海外節點。",
                ja: "起動前ゲートが遮断しました：出口 IP が直結と一致、または制限地域（CN）です。プロキシの経路を確認してください。",
                de: "Start-Gate blockiert: Ausgangs-IP entspricht Direktverbindung oder blockierter Region (CN). Proxy-Routing/Node prüfen."
            )
        case .internetFailed:
            return t(
                en: "Pre-launch gate blocked: public HTTPS/TLS connectivity check failed.",
                zhHans: "启动前门禁已拦截：公网 HTTPS/TLS 连通性检查未通过。",
                zhHant: "啟動前門禁已攔截：公網 HTTPS/TLS 連線檢查未通過。",
                ja: "起動前ゲートが遮断しました：HTTPS/TLS 接続確認に失敗しました。",
                de: "Start-Gate blockiert: Öffentliche HTTPS/TLS-Konnektivitätsprüfung fehlgeschlagen."
            )
        case .policyViolation:
            return t(
                en: "Pre-launch gate blocked: DNS / QUIC / NO_PROXY leak-prevention policy check failed.",
                zhHans: "启动前门禁已拦截：SOCKS5h DNS / QUIC / NO_PROXY 防泄漏策略未满足。",
                zhHant: "啟動前門禁已攔截：SOCKS5h DNS / QUIC / NO_PROXY 防洩漏策略未滿足。",
                ja: "起動前ゲートが遮断しました：SOCKS5h DNS・QUIC・NO_PROXY ポリシー要件を満たしていません。",
                de: "Start-Gate blockiert: SOCKS5h-DNS-/QUIC-/NO_PROXY-Schutzrichtlinie nicht erfüllt."
            )
        case .originalAppRunning:
            return originalAppRunningConflict
        case .targetUnavailable:
            return t(
                en: "Pre-launch gate blocked: target application, agy CLI binary, or selected terminal app is unavailable.",
                zhHans: "启动前门禁已拦截：目标应用、agy 可执行文件或所选终端不可用。",
                zhHant: "啟動前門禁已攔截：目標應用、agy 可執行檔或所選終端機無法使用。",
                ja: "起動前ゲートが遮断しました：対象アプリ、agy 実行ファイル、または選択したターミナルが見つかりません。",
                de: "Start-Gate blockiert: Ziel-App, agy-CLI-Binärdatei oder gewähltes Terminal nicht verfügbar."
            )
        case .cancelled:
            return t(
                en: "Launch cancelled during pre-launch gate check.",
                zhHans: "启动前门禁校验已取消。",
                zhHant: "啟動前門禁驗證已取消。",
                ja: "起動前ゲートの確認がキャンセルされました。",
                de: "Start während der Gate-Prüfung abgebrochen."
            )
        }
    }

    // MARK: - Antigravity v4 Cockpit, Diagnostics Details & Editable Parameters
    public var agTabApp: String { "App" }
    public var agTabCLI: String { "CLI" }
    public var agTargetSwitcherA11y: String { t(en: "Target Switcher", zhHans: "启动目标切换", zhHant: "啟動目標切換", ja: "起動ターゲット切替", de: "Zielauswahl") }
    public var agOneClickLaunchApp: String { t(en: "Launch App", zhHans: "一键启动 App", zhHant: "一鍵啟動 App", ja: "App を起動", de: "App starten") }
    public var agOneClickLaunchCLI: String { t(en: "Launch CLI", zhHans: "一键启动 CLI", zhHant: "一鍵啟動 CLI", ja: "CLI を起動", de: "CLI starten") }
    public var agStopApp: String { t(en: "Stop App", zhHans: "关闭 App", zhHant: "關閉 App", ja: "App を終了", de: "App beenden") }
    public var agStopCLI: String { t(en: "Stop CLI", zhHans: "关闭 CLI", zhHant: "關閉 CLI", ja: "CLI を終了", de: "CLI beenden") }
    public var agCancelCheck: String { t(en: "Cancel Check", zhHans: "取消检测", zhHant: "取消檢測", ja: "診断をキャンセル", de: "Prüfung abbrechen") }
    public var agStopping: String { t(en: "Stopping…", zhHans: "正在关闭…", zhHant: "正在關閉…", ja: "終了中…", de: "Wird beendet…") }
    public var agTargetReadyHitstop: String { t(en: "Ready", zhHans: "已就绪", zhHant: "已就緒", ja: "準備完了", de: "Bereit") }
    public var agTargetBlockedTapHint: String { t(en: "Inspect details below", zhHans: "点击底部查看检测细节", zhHant: "點擊底部檢視檢測細節", ja: "下部から診断詳細を確認", de: "Details unten prüfen") }
    public var agTargetFailedTitle: String { t(en: "Action Failed", zhHans: "操作失败", zhHant: "操作失敗", ja: "操作に失敗", de: "Aktion fehlgeschlagen") }

    public func agTargetLabel(_ target: AntigravityLaunchTarget) -> String {
        switch target {
        case .app: return agTabApp
        case .cli: return agTabCLI
        }
    }

    public func agOneClickLaunch(_ target: AntigravityLaunchTarget) -> String {
        switch target {
        case .app: return agOneClickLaunchApp
        case .cli: return agOneClickLaunchCLI
        }
    }

    public func agStopTarget(_ target: AntigravityLaunchTarget) -> String {
        switch target {
        case .app: return agStopApp
        case .cli: return agStopCLI
        }
    }

    public func agTargetCheckingTitle(completed: Int, total: Int) -> String {
        t(
            en: "Checking · \(completed)/\(total)",
            zhHans: "检测中 · \(completed)/\(total)",
            zhHant: "檢測中 · \(completed)/\(total)",
            ja: "診断中 · \(completed)/\(total)",
            de: "Prüfe · \(completed)/\(total)"
        )
    }

    public func agTargetLaunchingTitle(_ target: AntigravityLaunchTarget) -> String {
        let name = agTargetLabel(target)
        return t(
            en: "Launching \(name)…",
            zhHans: "正在启动 \(name)…",
            zhHant: "正在啟動 \(name)…",
            ja: "\(name) を起動中…",
            de: "\(name) wird gestartet…"
        )
    }

    public func agTargetLaunchedTitle(_ target: AntigravityLaunchTarget) -> String {
        let name = agTargetLabel(target)
        return t(
            en: "\(name) Launched",
            zhHans: "\(name) 已启动",
            zhHant: "\(name) 已啟動",
            ja: "\(name) を起動しました",
            de: "\(name) gestartet"
        )
    }

    public func agTargetRunningTitle(_ target: AntigravityLaunchTarget) -> String {
        let name = agTargetLabel(target)
        return t(
            en: "\(name) Running",
            zhHans: "\(name) 运行中",
            zhHant: "\(name) 執行中",
            ja: "\(name) 実行中",
            de: "\(name) aktiv"
        )
    }

    public func agTargetStoppingTitle(_ target: AntigravityLaunchTarget) -> String {
        let name = agTargetLabel(target)
        return t(
            en: "Stopping \(name)…",
            zhHans: "正在关闭 \(name)…",
            zhHant: "正在關閉 \(name)…",
            ja: "\(name) を終了中…",
            de: "\(name) wird beendet…"
        )
    }

    public func agTargetStoppedTitle(_ target: AntigravityLaunchTarget) -> String {
        let name = agTargetLabel(target)
        return t(
            en: "\(name) Stopped Safely",
            zhHans: "\(name) 已安全关闭",
            zhHant: "\(name) 已安全關閉",
            ja: "\(name) を安全に終了しました",
            de: "\(name) sicher beendet"
        )
    }

    public func agStoppedToast(_ target: AntigravityLaunchTarget) -> String {
        let name = agTargetLabel(target)
        return t(
            en: "Stopped \(name) safely",
            zhHans: "已安全关闭 \(name)",
            zhHant: "已安全關閉 \(name)",
            ja: "\(name) を安全に終了しました",
            de: "\(name) sicher beendet"
        )
    }

    public func agCLILaunchedRestrictedToast() -> String {
        t(
            en: "Launched CLI · egress region may be restricted, consider switching node",
            zhHans: "已启动 CLI · 出口地域可能受限，建议切换节点",
            zhHant: "已啟動 CLI · 出口地域可能受限，建議切換節點",
            ja: "CLI を起動しました（出口地域が制限される可能性あり）",
            de: "CLI gestartet · Ausgangsregion evtl. eingeschränkt"
        )
    }

    public func agBlockedReasonShort(_ reason: LaunchBlockReason) -> String {
        switch reason {
        case .unreachable:
            return t(en: "Proxy Unreachable", zhHans: "代理不可达", zhHant: "代理無法連線", ja: "プロキシ到達不可", de: "Proxy unerreichbar")
        case .httpOnlyPort:
            return t(en: "HTTP-Only Port", zhHans: "仅 HTTP 端口", zhHant: "僅 HTTP 連接埠", ja: "HTTP 専用ポート", de: "Nur-HTTP-Port")
        case .authRequired:
            return t(en: "Auth Required", zhHans: "需要代理鉴权", zhHant: "需要代理驗證", ja: "認証が必要", de: "Authentifizierung nötig")
        case .egressBlocked:
            return t(en: "CN Egress Blocked", zhHans: "CN 出口受限", zhHant: "CN 出口受限", ja: "CN 出口制限", de: "CN-Ausgang blockiert")
        case .internetFailed:
            return t(en: "Network Check Failed", zhHans: "网络探测失败", zhHant: "網路探測失敗", ja: "ネットワーク診断失敗", de: "Netzwerkprüfung fehlgeschlagen")
        case .policyViolation:
            return t(en: "Policy Conflict", zhHans: "防泄漏策略冲突", zhHant: "防洩漏策略衝突", ja: "ポリシー競合", de: "Richtlinienkonflikt")
        case .originalAppRunning:
            return t(en: "External App Running", zhHans: "外部 App 已运行", zhHant: "外部 App 已執行", ja: "外部 App 実行中", de: "Externe App aktiv")
        case .targetUnavailable:
            return t(en: "Target Unavailable", zhHans: "启动目标不可用", zhHant: "啟動目標不可用", ja: "対象が利用不可", de: "Ziel nicht verfügbar")
        case .cancelled:
            return t(en: "Cancelled", zhHans: "已取消", zhHant: "已取消", ja: "キャンセル済み", de: "Abgebrochen")
        }
    }

    public func agBlockedStageTitle(_ reason: LaunchBlockReason) -> String {
        t(
            en: "Blocked · \(agBlockedReasonShort(reason))",
            zhHans: "已拦截 · \(agBlockedReasonShort(reason))",
            zhHant: "已攔截 · \(agBlockedReasonShort(reason))",
            ja: "ブロック · \(agBlockedReasonShort(reason))",
            de: "Blockiert · \(agBlockedReasonShort(reason))"
        )
    }

    // Bottom Diagnostics Capsule & Subpage
    public var agCheckCapsuleUntested: String { t(en: "Pre-launch Check · Untested", zhHans: "启动前检测 · 未检测", zhHant: "啟動前檢測 · 未檢測", ja: "起動前診断 · 未実施", de: "Vorabprüfung · Ungeprüft") }
    public var agCheckCapsuleStale: String { t(en: "Pre-launch Check · Config Changed", zhHans: "启动前检测 · 参数已变更", zhHant: "啟動前檢測 · 參數已變更", ja: "起動前診断 · 設定変更あり", de: "Vorabprüfung · Geändert") }
    public var agCheckCapsuleInspect: String { t(en: "Details", zhHans: "查看细节", zhHant: "檢視細節", ja: "詳細", de: "Details") }
    public var agCheckCapsuleHelp: String { t(en: "Open full 5-probe launch diagnostics", zhHans: "查看完整 5 项启动检测细节", zhHant: "檢視完整 5 項啟動檢測細節", ja: "5 項目起動診断の詳細を開く", de: "Vollständige 5-Punkte-Startdiagnose öffnen") }
    public var agDetailsBackTitle: String { t(en: "Back", zhHans: "返回", zhHant: "返回", ja: "戻る", de: "Zurück") }
    public var agDetailsHeaderTitle: String { t(en: "Launch Check Details", zhHans: "启动检测细节", zhHant: "啟動檢測細節", ja: "起動診断の詳細", de: "Startprüfung-Details") }
    public var agDetailsParallelFooter: String { t(en: "Parallel live probes · Independent App & CLI readiness", zhHans: "并发真实探测 · App 与 CLI 独立就绪", zhHant: "並行真實探測 · App 與 CLI 獨立就緒", ja: "並列ライブ診断 · App / CLI 独立判定", de: "Parallele Live-Prüfungen · App & CLI unabhängig") }
    public var agDetailsRawShow: String { t(en: "Raw Details", zhHans: "原始报文", zhHant: "原始報文", ja: "生データ", de: "Rohdaten") }
    public var agDetailsRawHide: String { t(en: "Hide Raw", zhHans: "收起报文", zhHant: "收合報文", ja: "閉じる", de: "Ausblenden") }

    public func agCheckCapsuleChecking(completed: Int, total: Int) -> String {
        t(
            en: "Pre-launch Check · \(completed)/\(total)",
            zhHans: "启动前检测 · \(completed)/\(total)",
            zhHant: "啟動前檢測 · \(completed)/\(total)",
            ja: "起動前診断 · \(completed)/\(total)",
            de: "Vorabprüfung · \(completed)/\(total)"
        )
    }

    public func agCheckCapsuleReady(country: String?, duration: String) -> String {
        let geo = country.map { " · \($0)" } ?? ""
        return t(
            en: "Pre-launch Check · Passed\(geo) · \(duration)",
            zhHans: "启动前检测 · 通过\(geo) · \(duration)",
            zhHant: "啟動前檢測 · 通過\(geo) · \(duration)",
            ja: "起動前診断 · 合格\(geo) · \(duration)",
            de: "Vorabprüfung · OK\(geo) · \(duration)"
        )
    }

    public func agCheckCapsulePartial(duration: String) -> String {
        t(
            en: "Pre-launch Check · Attention · \(duration)",
            zhHans: "启动前检测 · 需注意 · \(duration)",
            zhHant: "啟動前檢測 · 需注意 · \(duration)",
            ja: "起動前診断 · 注意あり · \(duration)",
            de: "Vorabprüfung · Hinweis · \(duration)"
        )
    }

    public func agCheckCapsuleRestricted(country: String?, duration: String) -> String {
        let geo = country.map { " · \($0)" } ?? ""
        return t(
            en: "Pre-launch Check · Restricted\(geo) · \(duration)",
            zhHans: "启动前检测 · 需注意\(geo) · \(duration)",
            zhHant: "啟動前檢測 · 需注意\(geo) · \(duration)",
            ja: "起動前診断 · 制限注意\(geo) · \(duration)",
            de: "Vorabprüfung · Eingeschränkt\(geo) · \(duration)"
        )
    }

    public func agCheckCapsuleBlocked(reason: LaunchBlockReason) -> String {
        t(
            en: "Pre-launch Check · \(agBlockedReasonShort(reason))",
            zhHans: "启动前检测 · \(agBlockedReasonShort(reason))",
            zhHant: "啟動前檢測 · \(agBlockedReasonShort(reason))",
            ja: "起動前診断 · \(agBlockedReasonShort(reason))",
            de: "Vorabprüfung · \(agBlockedReasonShort(reason))"
        )
    }

    // Editable Launch Parameters Sheet
    public var agParamsButton: String { t(en: "Params", zhHans: "参数", zhHant: "參數", ja: "パラメータ", de: "Parameter") }
    public var agParamsButtonHelp: String { t(en: "Edit Antigravity App & CLI launch parameters", zhHans: "编辑 Antigravity App 与 CLI 启动参数", zhHant: "編輯 Antigravity App 與 CLI 啟動參數", ja: "Antigravity App・CLI の起動パラメータを編集", de: "Startparameter für Antigravity App & CLI bearbeiten") }
    public var agParamsSheetTitle: String { t(en: "Routing & Launch", zhHans: "分流与启动", zhHant: "分流與啟動", ja: "ルーティングと起動", de: "Routing & Start") }
    public var agParamsTabBasic: String { t(en: "Basic", zhHans: "基础", zhHant: "基礎", ja: "基本", de: "Basis") }
    public var agParamsTabFlags: String { t(en: "Flags & Env", zhHans: "标志与环境", zhHant: "旗標與環境", ja: "引数と環境", de: "Flags & Env") }
    public var agParamsTabPreview: String { t(en: "Effective Command", zhHans: "生效命令", zhHant: "生效指令", ja: "実行コマンド", de: "Befehlsvorschau") }
    public var agParamsTabRouting: String { t(en: "Routing", zhHans: "分流", zhHant: "分流", ja: "ルーティング", de: "Routing") }
    public var agParamsTabRuntime: String { t(en: "Launch", zhHans: "启动", zhHant: "啟動", ja: "起動", de: "Start") }
    public var agParamsTabCommand: String { t(en: "Commands", zhHans: "命令", zhHant: "指令", ja: "コマンド", de: "Befehle") }
    public var agParamsEndpointDirect: String { t(en: "Direct / Transparent Gateway", zhHans: "直连 / 透明网关", zhHant: "直連 / 透明閘道", ja: "直接接続 / 透過ゲートウェイ", de: "Direkt / Transparenter Gateway") }
    public var agParamsStrategyLanTitle: String { t(en: "LAN Direct", zhHans: "内网直连", zhHant: "內網直連", ja: "LAN 直接接続", de: "LAN direkt") }
    public var agParamsStrategyLanCaption: String { t(en: "Local LAN · public DNS stays proxied", zhHans: "局域网走本机 · 公网防 DNS 泄漏", zhHant: "區域網路走本機 · 公網防 DNS 洩漏", ja: "ローカルは直接・外部 DNS 漏洩を防止", de: "LAN lokal · öffentliches DNS über Proxy") }
    public var agParamsStrategyProxyTitle: String { t(en: "Proxy Routed", zhHans: "交代理分流", zhHant: "交代理分流", ja: "プロキシ制御", de: "Über Proxy") }
    public var agParamsStrategyProxyCaption: String { t(en: "Loopback only · proxy handles LAN rules", zhHans: "仅回环直连 · 内网由代理规则接管", zhHant: "僅迴環直連 · 內網由代理規則接管", ja: "ループバックのみ・LAN はプロキシ側で制御", de: "Nur Loopback · Proxy steuert LAN") }
    public var agParamsBypassListLabel: String { t(en: "Bypass Rules", zhHans: "直连名单", zhHant: "直連名單", ja: "直接接続リスト", de: "Direkt-Liste") }
    public var agParamsEditRawText: String { t(en: "Edit Text", zhHans: "文本编辑", zhHant: "文字編輯", ja: "テキスト編集", de: "Text bearbeiten") }
    public var agParamsViewChips: String { t(en: "Tag View", zhHans: "标签视图", zhHant: "標籤檢視", ja: "タグ表示", de: "Tag-Ansicht") }
    public var agParamsDoneEditing: String { t(en: "Done", zhHans: "完成编辑", zhHant: "完成編輯", ja: "編集完了", de: "Fertig") }
    public var agParamsAddRulePlaceholder: String { t(en: "Add CIDR or domain, e.g. 192.168.0.0/16, *.corp.local", zhHans: "输入网段或域名后回车，如 192.168.0.0/16、*.corp.local", zhHant: "輸入網段或網域後按 Enter，如 192.168.0.0/16、*.corp.local", ja: "CIDR・ドメインを入力（例: 192.168.0.0/16, *.corp.local）", de: "CIDR oder Domain, z. B. 192.168.0.0/16, *.corp.local") }
    public var agParamsEmptyRulesHint: String { t(en: "Empty list falls back to LAN defaults on save.", zhHans: "名单为空时，保存将自动回退至默认内网直连规则。", zhHant: "名單為空時，儲存將自動回退至預設內網直連規則。", ja: "空の場合、保存時に既定の LAN ルールへ戻ります。", de: "Bei leerer Liste wird beim Speichern der LAN-Standard verwendet.") }
    public var agParamsRestoreLanPreset: String { t(en: "Restore LAN defaults", zhHans: "恢复默认名单", zhHant: "恢復預設名單", ja: "既定リストを復元", de: "Standard wiederherstellen") }
    public var agParamsProbeInputLabel: String { t(en: "Route test host", zhHans: "验证目标地址", zhHant: "驗證目標位址", ja: "経路検証ホスト", de: "Zielhost testen") }
    public var agParamsProbeEmptyPrompt: String { t(en: "Enter host to verify route", zhHans: "输入地址即时验证", zhHant: "輸入位址即時驗證", ja: "ホストを入力して経路確認", de: "Host zur Prüfung eingeben") }
    public var agParamsProbeDirectMode: String { t(en: "Local direct · direct mode", zhHans: "本机直连 · 直连模式", zhHant: "本機直連 · 直連模式", ja: "ローカル直結 · 直接モード", de: "Lokal direkt · Direktmodus") }
    public var agParamsProbeDirectUnexcluded: String { t(en: "Local direct · DNS not excluded", zhHans: "本机直连 · 未放行解析", zhHant: "本機直連 · 未放行解析", ja: "ローカル直結 · DNS未除外", de: "Lokal direkt · DNS nicht ausgenommen") }
    public var agParamsSyncedExcludesHelp: String { t(en: "Inspect synchronized --host-resolver-rules in Commands", zhHans: "前往命令页查看自动联动的 --host-resolver-rules", zhHant: "前往指令頁檢視自動聯動的 --host-resolver-rules", ja: "コマンドタブで --host-resolver-rules を確認", de: "Synchronisierte --host-resolver-rules im Befehle-Tab ansehen") }
    public var agParamsAdvancedOverridesTitle: String { t(en: "Advanced Flags & Environment", zhHans: "高级参数与环境变量", zhHant: "進階參數與環境變數", ja: "詳細フラグと環境変数", de: "Erweiterte Flags & Umgebung") }
    public var agParamsResolverSyncNotice: String { t(en: "--proxy-bypass-list and --host-resolver-rules stay synchronized from the same bypass list; public domains resolve remotely via MAP * ~NOTFOUND while private CIDRs expand accurately.", zhHans: "--proxy-bypass-list 与 --host-resolver-rules 由同一份直连名单自动联动生成，公网默认走 MAP * ~NOTFOUND 远端解析，内网网段精确展开。", zhHant: "--proxy-bypass-list 與 --host-resolver-rules 由同一份直連名單自動聯動產生，公網預設走 MAP * ~NOTFOUND 遠端解析，內網網段精確展開。", ja: "--proxy-bypass-list と --host-resolver-rules は同一リストから自動連動され、外部ドメインは MAP * ~NOTFOUND でリモート解決されます。", de: "--proxy-bypass-list und --host-resolver-rules werden aus derselben Direkt-Liste erzeugt; öffentliche Domains nutzen MAP * ~NOTFOUND.") }
    public func agParamsRemoveRuleHelp(_ rule: String) -> String {
        t(en: "Remove \(rule)", zhHans: "移除 \(rule)", zhHant: "移除 \(rule)", ja: "\(rule) を削除", de: "\(rule) entfernen")
    }
    public func agParamsRuleInvalidChars(_ rule: String) -> String {
        t(en: "Invalid characters in rule: \(rule)", zhHans: "规则包含非法字符：\(rule)", zhHant: "規則包含非法字元：\(rule)", ja: "無効な文字が含まれています：\(rule)", de: "Ungültige Zeichen in Regel: \(rule)")
    }
    public func agParamsRuleWildcardBlocked(_ rule: String) -> String {
        t(en: "Protected policy: broad wildcard or protected domain blocked (\(rule))", zhHans: "受保护策略：禁止添加全网通配或受保护顶级域（\(rule)）", zhHant: "受保護策略：禁止新增全網萬用字元或受保護頂級域（\(rule)）", ja: "保護ポリシー：広域ワイルドカードは追加できません（\(rule)）", de: "Schutzrichtlinie: globaler Platzhalter blockiert (\(rule))")
    }
    public func agParamsProbeDirectExcluded(_ pattern: String) -> String {
        t(en: "Local direct · exclude \(pattern)", zhHans: "本机直连 · 放行 \(pattern)", zhHant: "本機直連 · 放行 \(pattern)", ja: "ローカル直結 · 除外 \(pattern)", de: "Lokal direkt · Ausnahme \(pattern)")
    }
    public func agParamsProbeProxied(_ port: Int) -> String {
        t(en: "SOCKS5 :\(port) · remote DNS", zhHans: "SOCKS5 :\(port) · 远端解析", zhHant: "SOCKS5 :\(port) · 遠端解析", ja: "SOCKS5 :\(port) · リモートDNS", de: "SOCKS5 :\(port) · Remote-DNS")
    }
    public func agParamsSyncedExcludesLink(_ count: Int) -> String {
        t(en: "\(count) DNS excludes", zhHans: "已联动 \(count) 项解析放行", zhHant: "已聯動 \(count) 項解析放行", ja: "DNS除外 \(count)件", de: "\(count) DNS-Ausnahmen")
    }
    public func agParamsAdvancedOverridesCount(_ count: Int) -> String {
        t(en: "\(count) active", zhHans: "已配置 \(count) 项", zhHant: "已設定 \(count) 項", ja: "\(count)件設定済み", de: "\(count) aktiv")
    }
    public func agParamsMoreRulesOverflow(_ count: Int) -> String {
        t(en: "+\(count) more · Edit Text", zhHans: "其余 \(count) 项 · 文本编辑", zhHant: "其餘 \(count) 項 · 文字編輯", ja: "他 \(count)件 · テキスト編集", de: "+\(count) weitere · Text")
    }
    public var agParamsModifiedBadge: String { t(en: "Modified", zhHans: "已修改", zhHant: "已修改", ja: "変更あり", de: "Geändert") }
    public var agParamsResetDefaults: String { t(en: "Reset Defaults", zhHans: "恢复默认", zhHant: "恢復預設", ja: "初期値に戻す", de: "Zurücksetzen") }
    public var agParamsResetToast: String { t(en: "Antigravity launch parameters reset to defaults", zhHans: "已恢复 Antigravity 默认启动参数", zhHant: "已恢復 Antigravity 預設啟動參數", ja: "起動パラメータを初期値に戻しました", de: "Startparameter auf Standard zurückgesetzt") }
    public var agParamsSavedToast: String { t(en: "Launch parameters saved", zhHans: "启动参数已保存", zhHant: "啟動參數已儲存", ja: "起動パラメータを保存しました", de: "Startparameter gespeichert") }
    public var agParamsAppPathLabel: String { t(en: "App Path", zhHans: "App 路径", zhHant: "App 路徑", ja: "App パス", de: "App-Pfad") }
    public var agParamsAutoDetect: String { t(en: "Auto Detect", zhHans: "自动检测", zhHant: "自動偵測", ja: "自動検出", de: "Automatisch") }
    public var agParamsCliPathLabel: String { t(en: "CLI Binary Path", zhHans: "CLI 路径", zhHant: "CLI 路徑", ja: "CLI パス", de: "CLI-Pfad") }
    public var agParamsCliPathPlaceholder: String { t(en: "Auto (~/.local/bin/agy)", zhHans: "留空自动检测（如 ~/.local/bin/agy）", zhHant: "留空自動偵測（如 ~/.local/bin/agy）", ja: "空欄で自動検出（例: ~/.local/bin/agy）", de: "Leer = automatisch (~/.local/bin/agy)") }
    public var agParamsCliTerminalLabel: String { t(en: "CLI Terminal", zhHans: "CLI 终端", zhHant: "CLI 終端機", ja: "CLI ターミナル", de: "CLI-Terminal") }
    public var agParamsNoProxyLabel: String { "NO_PROXY" }
    public var agParamsCustomAppArgsLabel: String { t(en: "Custom App Flags", zhHans: "App 附加标志", zhHant: "App 附加旗標", ja: "App 追加フラグ", de: "Eigene App-Flags") }
    public var agParamsCustomAppArgsPlaceholder: String { t(en: "e.g. --verbose", zhHans: "自定义标志，如 --verbose", zhHant: "自訂旗標，如 --verbose", ja: "例: --verbose", de: "z. B. --verbose") }
    public var agParamsCustomCliArgsLabel: String { t(en: "Custom CLI Arguments", zhHans: "CLI 附加参数", zhHant: "CLI 附加參數", ja: "CLI 追加引数", de: "Eigene CLI-Argumente") }
    public var agParamsCustomCliArgsPlaceholder: String { t(en: "e.g. --model gemini-3-pro", zhHans: "例如 --model gemini-3-pro", zhHant: "例如 --model gemini-3-pro", ja: "例: --model gemini-3-pro", de: "z. B. --model gemini-3-pro") }
    public var agParamsCustomEnvLabel: String { t(en: "Custom Environment (App & CLI)", zhHans: "附加环境变量（App 与 CLI 共享）", zhHant: "附加環境變數（App 與 CLI 共享）", ja: "追加環境変数（App・CLI 共通）", de: "Eigene Umgebungsvariablen (App & CLI)") }
    public var agParamsEnvKeyPlaceholder: String { "KEY" }
    public var agParamsEnvValuePlaceholder: String { "VALUE" }
    public var agParamsAddButton: String { t(en: "Add", zhHans: "添加", zhHant: "新增", ja: "追加", de: "Hinzufügen") }
    public var agParamsRemoveItemHelp: String { t(en: "Remove", zhHans: "移除", zhHant: "移除", ja: "削除", de: "Entfernen") }
    public var agParamsNoCustomFlags: String { t(en: "No custom App flags", zhHans: "无自定义 App 标志", zhHant: "無自訂 App 旗標", ja: "カスタム App フラグなし", de: "Keine eigenen App-Flags") }
    public var agParamsNoCustomEnv: String { t(en: "No custom environment variables", zhHans: "无自定义环境变量", zhHant: "無自訂環境變數", ja: "カスタム環境変数なし", de: "Keine eigenen Umgebungsvariablen") }
    public var agParamsEffectiveAppCmd: String { t(en: "Effective App Command", zhHans: "App 生效命令", zhHant: "App 生效指令", ja: "App 実行コマンド", de: "Effektiver App-Befehl") }
    public var agParamsEffectiveCliCmd: String { t(en: "Effective CLI Command", zhHans: "CLI 生效命令", zhHant: "CLI 生效指令", ja: "CLI 実行コマンド", de: "Effektiver CLI-Befehl") }
    public var agParamsCopyAppCmdHelp: String { t(en: "Copy App launch command", zhHans: "复制 App 启动命令", zhHant: "複製 App 啟動指令", ja: "App 起動コマンドをコピー", de: "App-Startbefehl kopieren") }

    public func agParamsTerminalName(_ preference: AgyTerminalPreference) -> String {
        switch preference {
        case .systemDefault:
            return t(en: "System Default (Terminal)", zhHans: "系统默认（Terminal）", zhHant: "系統預設（Terminal）", ja: "システム標準（Terminal）", de: "Systemstandard (Terminal)")
        case .terminal:
            return "Terminal.app"
        case .iTerm2:
            return "iTerm2"
        case .ghostty:
            return "Ghostty"
        case .warp:
            return "Warp"
        case .kitty:
            return "Kitty"
        case .alacritty:
            return "Alacritty"
        }
    }

    public func agParamsOverrideValidationMessage(_ error: AntigravityLaunchOverrideValidationError) -> String {
        switch error {
        case .protectedAppFlag(let flag):
            return t(
                en: "Protected proxy flag cannot be overridden: \(flag)",
                zhHans: "核心代理标志受保护不可覆写：\(flag)",
                zhHant: "核心代理旗標受保護不可覆寫：\(flag)",
                ja: "保護されたプロキシフラグは上書きできません：\(flag)",
                de: "Geschütztes Proxy-Flag darf nicht überschrieben werden: \(flag)"
            )
        case .invalidAppArgument(let arg):
            return t(
                en: "Invalid App argument: \(arg)",
                zhHans: "App 附加参数格式无效：\(arg)",
                zhHant: "App 附加參數格式無效：\(arg)",
                ja: "無効な App 引数：\(arg)",
                de: "Ungültiges App-Argument: \(arg)"
            )
        case .protectedEnvironmentKey(let key):
            return t(
                en: "Protected proxy environment variable cannot be overridden: \(key)",
                zhHans: "核心代理环境变量受保护不可覆写：\(key)",
                zhHant: "核心代理環境變數受保護不可覆寫：\(key)",
                ja: "保護されたプロキシ環境変数は上書きできません：\(key)",
                de: "Geschützte Proxy-Umgebungsvariable darf nicht überschrieben werden: \(key)"
            )
        case .invalidEnvironmentKey(let key):
            return t(
                en: "Invalid environment key (use [A-Za-z_][A-Za-z0-9_]*): \(key)",
                zhHans: "环境变量名无效（仅允许字母、数字与下划线）：\(key)",
                zhHant: "環境變數名無效（僅允許字母、數字與底線）：\(key)",
                ja: "無効な環境変数キー：\(key)",
                de: "Ungültiger Umgebungsvariablen-Name: \(key)"
            )
        case .invalidEnvironmentValue(let key):
            return t(
                en: "Invalid control character in environment value for \(key)",
                zhHans: "环境变量 \(key) 包含非法换行或控制字符",
                zhHant: "環境變數 \(key) 包含非法換行或控制字元",
                ja: "環境変数 \(key) の値に無効な制御文字が含まれています",
                de: "Ungültiges Steuerzeichen im Wert von \(key)"
            )
        case .invalidCustomAgyPath:
            return t(
                en: "Invalid custom CLI path",
                zhHans: "自定义 CLI 路径包含非法字符",
                zhHant: "自訂 CLI 路徑包含非法字元",
                ja: "カスタム CLI パスが無効です",
                de: "Ungültiger benutzerdefinierter CLI-Pfad"
            )
        case .invalidAgyArgument(let arg):
            return t(
                en: "Invalid CLI argument: \(arg)",
                zhHans: "CLI 附加参数格式无效：\(arg)",
                zhHant: "CLI 附加參數格式無效：\(arg)",
                ja: "無効な CLI 引数：\(arg)",
                de: "Ungültiges CLI-Argument: \(arg)"
            )
        case .protectedNoProxyHost(let host):
            return t(
                en: "NO_PROXY must not bypass protected host: \(host)",
                zhHans: "NO_PROXY 禁止旁路受保护域名：\(host)",
                zhHant: "NO_PROXY 禁止旁路受保護網域：\(host)",
                ja: "NO_PROXY で保護対象ホストをバイパスできません：\(host)",
                de: "NO_PROXY darf geschützten Host nicht umgehen: \(host)"
            )
        }
    }

    // MARK: - Settings
    public var sectionAppearance: String { t(en: "Appearance", zhHans: "外观", zhHant: "外觀", ja: "外観", de: "Erscheinungsbild") }
    public var themeLabel: String { t(en: "Theme", zhHans: "主题", zhHant: "主題", ja: "テーマ", de: "Design") }
    public var themeSystem: String { t(en: "System", zhHans: "跟随系统", zhHant: "跟隨系統", ja: "システム", de: "System") }
    public var themeLight: String { t(en: "Light", zhHans: "浅色", zhHant: "淺色", ja: "ライト", de: "Hell") }
    public var themeDark: String { t(en: "Dark", zhHans: "深色", zhHant: "深色", ja: "ダーク", de: "Dunkel") }
    public var accentLabel: String { t(en: "Accent", zhHans: "强调色", zhHant: "強調色", ja: "アクセント", de: "Akzentfarbe") }
    public var languageLabel: String { t(en: "Language", zhHans: "显示语言", zhHant: "顯示語言", ja: "表示言語", de: "Sprache") }
    public var languageSystem: String { t(en: "System Default", zhHans: "跟随系统", zhHant: "跟隨系統", ja: "システム設定", de: "Systemstandard") }
    public var sectionWorkspace: String { t(en: "Workspace", zhHans: "工作区", zhHant: "工作區", ja: "ワークスペース", de: "Arbeitsbereich") }
    public var autoCollapseSidebar: String { t(en: "Auto-Collapse Sidebar", zhHans: "自动收起侧边栏", zhHant: "自動收合側邊欄", ja: "サイドバーを自動収納", de: "Seitenleiste auto-einklappen") }
    public var menuBarIcon: String { t(en: "Menu Bar Icon", zhHans: "菜单栏图标", zhHant: "選單列圖示", ja: "メニューバーアイコン", de: "Menüleisten-Symbol") }
    public var launchAtLogin: String { t(en: "Launch at Login", zhHans: "登录时启动", zhHant: "登入時啟動", ja: "ログイン時に開く", de: "Bei Anmeldung öffnen") }
    public var launchAtLoginRevertedTitle: String { t(en: "Login Item Authorization Required", zhHans: "开机自启未能生效（已回退）", zhHant: "開機自啟未能生效（已回退）", ja: "ログイン項目の許可が必要です", de: "Anmeldeobjekt nicht autorisiert") }
    public var sectionDataAndLogs: String { t(en: "Data & Logs", zhHans: "数据与日志", zhHant: "資料與日誌", ja: "データとログ", de: "Daten & Protokolle") }
    public var settingsUsageRefreshInterval: String { t(en: "Usage Refresh", zhHans: "用量自动刷新", zhHant: "用量自動重新整理", ja: "使用量の更新", de: "Nutzungs-Intervall") }
    public var settingsLogLevel: String { t(en: "Log Level", zhHans: "日志级别", zhHant: "日誌層級", ja: "ログレベル", de: "Log-Stufe") }
    public var settingsLogLevelHelp: String {
        t(
            en: "Minimum severity captured into the runtime log stream and log file",
            zhHans: "写入实时日志流与本地日志文件的最低级别",
            zhHant: "寫入即時日誌流與本機日誌檔案的最低層級",
            ja: "リアルタイムログおよびログファイルに記録する最小レベル",
            de: "Minimale Schweregradstufe für Live-Stream und Protokolldatei"
        )
    }
    public var openSettings: String { t(en: "Open Settings", zhHans: "打开设置", zhHant: "開啟設定", ja: "設定を開く", de: "Einstellungen öffnen") }
    public var sectionUpdates: String { t(en: "Updates", zhHans: "应用更新", zhHant: "應用更新", ja: "アップデート", de: "Updates") }
    public var settingsVersionLabel: String { t(en: "Version", zhHans: "版本", zhHant: "版本", ja: "バージョン", de: "Version") }
    public var updateChannelLabel: String { t(en: "Update Channel", zhHans: "更新通道", zhHant: "更新通道", ja: "更新チャンネル", de: "Update-Kanal") }
    public func updateChannelTitle(_ channel: AppUpdateChannel) -> String {
        switch channel {
        case .stable:
            return t(en: "Stable", zhHans: "正式版", zhHant: "正式版", ja: "安定版", de: "Stabil")
        case .beta:
            return t(en: "Beta", zhHans: "测试版", zhHant: "測試版", ja: "ベータ版", de: "Beta")
        case .nightly:
            return t(en: "Nightly", zhHans: "抢先版", zhHant: "搶先版", ja: "先行版", de: "Nightly")
        }
    }
    public var updateChannelHelpTitle: String { t(en: "Release Channels", zhHans: "更新通道说明", zhHant: "更新通道說明", ja: "リリースチャンネル", de: "Release-Kanäle") }
    public var updateChannelHelpTooltip: String {
        t(
            en: "Choose which release stages Himalaya checks and downloads",
            zhHans: "选择 Himalaya 检查与自动下载的版本阶段范围",
            zhHant: "選擇 Himalaya 檢查與自動下載的版本階段範圍",
            ja: "Himalaya が確認・取得するリリースの段階を選択します",
            de: "Wählen Sie, welche Release-Stufen Himalaya prüft und lädt"
        )
    }
    public func updateChannelScopeDescription(_ channel: AppUpdateChannel) -> String {
        switch channel {
        case .stable:
            return t(en: "Stable releases only", zhHans: "仅接收稳定发行版", zhHant: "僅接收穩定發行版", ja: "安定版のみを受信", de: "Nur stabile Releases")
        case .beta:
            return t(en: "Beta / RC / Stable releases", zhHans: "Beta / RC / 正式版", zhHant: "Beta / RC / 正式版", ja: "Beta / RC / 安定版", de: "Beta- / RC- / stabile Releases")
        case .nightly:
            return t(en: "Nightly / Alpha / Beta / RC / Stable releases", zhHans: "Nightly / Alpha / Beta / RC / 正式版", zhHant: "Nightly / Alpha / Beta / RC / 正式版", ja: "Nightly / Alpha / Beta / RC / 安定版", de: "Nightly- / Alpha- / Beta- / RC- / stabile Releases")
        }
    }
    public func releaseStageBadge(_ stage: AppReleaseStage) -> String {
        switch stage {
        case .nightly:
            return t(en: "Nightly", zhHans: "Nightly", zhHant: "Nightly", ja: "Nightly", de: "Nightly")
        case .alpha:
            return t(en: "Alpha", zhHans: "Alpha", zhHant: "Alpha", ja: "Alpha", de: "Alpha")
        case .beta:
            return t(en: "Beta", zhHans: "Beta", zhHant: "Beta", ja: "Beta", de: "Beta")
        case .rc:
            return t(en: "RC", zhHans: "RC", zhHant: "RC", ja: "RC", de: "RC")
        case .stable:
            return updateChannelTitle(.stable)
        }
    }
    public func updatePrereleaseStricterChannelNotice(for channel: AppUpdateChannel) -> String {
        switch channel {
        case .stable:
            return t(
                en: "Running a prerelease build; will update automatically when a newer stable release is published.",
                zhHans: "当前为预发布版，将在下一更高正式版发布时自动更新。",
                zhHant: "目前為預發佈版，將在下一更高正式版發佈時自動更新。",
                ja: "現在はプレリリース版です。次の新しい安定版が公開され次第、自動更新されます。",
                de: "Sie nutzen eine Vorabversion; das Update erfolgt automatisch mit der nächsten stabilen Version."
            )
        case .beta, .nightly:
            return t(
                en: "Running an early prerelease build; will update automatically when a newer matching release is published.",
                zhHans: "当前为预发布版，将在下一更高合规版本发布时自动更新。",
                zhHant: "目前為預發佈版，將在下一更高合規版本發佈時自動更新。",
                ja: "現在はプレリリース版です。条件に合う新しいバージョンが公開され次第、自動更新されます。",
                de: "Sie nutzen eine Vorabversion; das Update erfolgt automatisch mit der nächsten passenden Version."
            )
        }
    }
    public func updateChannelSwitchFailed(_ detail: String) -> String {
        t(
            en: "Could not switch update channel: \(detail)",
            zhHans: "切换更新通道失败：\(detail)",
            zhHant: "切換更新通道失敗：\(detail)",
            ja: "更新チャンネルの切り替えに失敗しました：\(detail)",
            de: "Update-Kanal konnte nicht gewechselt werden: \(detail)"
        )
    }
    public var updateCheckingShort: String { t(en: "Checking…", zhHans: "检查中…", zhHant: "檢查中…", ja: "確認中…", de: "Prüfe…") }
    public var updateUpToDateShort: String { t(en: "Up to date", zhHans: "已是最新", zhHant: "已是最新", ja: "最新", de: "Aktuell") }
    public var updateNeverCheckedShort: String { t(en: "Not checked", zhHans: "未检查", zhHant: "未檢查", ja: "未確認", de: "Nicht geprüft") }
    public var updateStagedShort: String { t(en: "Ready", zhHans: "已就绪", zhHant: "已就緒", ja: "準備完了", de: "Bereit") }
    public func updateDownloadingPercent(_ percent: Int) -> String {
        t(
            en: "Downloading \(percent)%",
            zhHans: "下载中 \(percent)%",
            zhHant: "下載中 \(percent)%",
            ja: "ダウンロード中 \(percent)%",
            de: "Laden \(percent)%"
        )
    }
    public var checkForUpdates: String { t(en: "Check for Updates", zhHans: "检查更新", zhHant: "檢查更新", ja: "アップデートを確認", de: "Nach Updates suchen") }
    public var downloadAndUpdate: String { t(en: "Download & Update", zhHans: "下载并更新", zhHant: "下載並更新", ja: "ダウンロードして更新", de: "Laden & Aktualisieren") }
    public var restartToUpdate: String { t(en: "Restart to Update", zhHans: "重启以更新", zhHant: "重啟以更新", ja: "再起動して更新", de: "Neu starten") }
    public var updateAutoCheck: String { t(en: "Automatic Checks", zhHans: "自动检查更新", zhHant: "自動檢查更新", ja: "自動確認", de: "Automatisch prüfen") }
    public var updateAutoDownload: String { t(en: "Automatic Download", zhHans: "自动下载更新", zhHant: "自動下載更新", ja: "自動ダウンロード", de: "Automatisch laden") }
    public var updateNetworkRoute: String { t(en: "Update Network", zhHans: "更新网络", zhHant: "更新網路", ja: "更新ネットワーク", de: "Netzwerk") }
    public var updateRouteAutomatic: String { t(en: "Auto", zhHans: "自动", zhHant: "自動", ja: "自動", de: "Auto") }
    public var updateRouteProxyOnly: String { t(en: "Proxy", zhHans: "仅代理", zhHant: "僅代理", ja: "プロキシ", de: "Proxy") }
    public var updateRouteSystem: String { t(en: "System", zhHans: "跟随系统", zhHant: "跟隨系統", ja: "システム", de: "System") }
    public var updateChecking: String { t(en: "Checking for updates…", zhHans: "正在检查更新…", zhHant: "正在檢查更新…", ja: "アップデートを確認中…", de: "Suche nach Updates…") }
    public var updateUpToDate: String { t(en: "You're up to date", zhHans: "已是最新版本", zhHant: "已是最新版本", ja: "最新バージョンです", de: "Auf dem neuesten Stand") }
    public var updateLastCheckedNever: String { t(en: "Last checked: Never", zhHans: "上次检查：未检查", zhHant: "上次檢查：未檢查", ja: "前回の確認：未確認", de: "Zuletzt geprüft: Nie") }
    public var updateCheckFailedShort: String { t(en: "Update check failed", zhHans: "检查更新失败", zhHant: "檢查更新失敗", ja: "アップデートの確認に失敗", de: "Update-Prüfung fehlgeschlagen") }
    public var updateReadyToRelaunch: String { t(en: "Relaunching…", zhHans: "即将重启更新…", zhHant: "即將重啟更新…", ja: "再起動しています…", de: "Neustart…") }
    public var updateInstallerOpened: String { t(en: "Verified DMG revealed in Finder", zhHans: "已在 Finder 中定位校验后的安装包", zhHant: "已在 Finder 中定位驗證後的安裝包", ja: "検証済み DMG を Finder で表示しました", de: "Geprüfte DMG im Finder angezeigt") }
    public var openReleaseNotes: String { t(en: "Open GitHub Releases", zhHans: "打开 GitHub 发布页", zhHant: "開啟 GitHub 發佈頁", ja: "GitHub リリースを開く", de: "GitHub-Releases öffnen") }
    public var releaseNotesTitle: String { t(en: "Release Notes", zhHans: "发布日志", zhHant: "發佈日誌", ja: "リリースノート", de: "Versionshinweise") }
    public var releaseNotesLoading: String { t(en: "Loading release history…", zhHans: "正在加载发布日志…", zhHant: "正在載入發佈日誌…", ja: "リリース履歴を読み込み中…", de: "Versionshinweise werden geladen…") }
    public var releaseNotesEmpty: String { t(en: "No published releases found yet.", zhHans: "暂无已发布的版本记录。", zhHant: "尚無已發佈的版本記錄。", ja: "公開済みのリリースはまだありません。", de: "Noch keine veröffentlichten Versionen gefunden.") }
    public var releaseNotesCurrentBadge: String { t(en: "Current", zhHans: "当前版本", zhHant: "目前版本", ja: "現在", de: "Aktuell") }
    public var releaseNotesLatestBadge: String { t(en: "Latest", zhHans: "最新", zhHant: "最新", ja: "最新", de: "Neu") }
    public var releaseNotesPrereleaseBadge: String { t(en: "Prerelease", zhHans: "预发布", zhHant: "預發佈", ja: "プレリリース", de: "Vorabversion") }
    public var releaseNotesRefresh: String { t(en: "Refresh", zhHans: "刷新", zhHant: "重新整理", ja: "更新", de: "Aktualisieren") }
    public var releaseNotesOpenVersionHelp: String { t(en: "View this release on GitHub", zhHans: "在 GitHub 查看此版本", zhHant: "在 GitHub 檢視此版本", ja: "GitHub でこのリリースを見る", de: "Diese Version auf GitHub ansehen") }
    public var releaseNotesNoDetails: String { t(en: "View full details on GitHub Releases.", zhHans: "完整说明请前往 GitHub 发布页查看。", zhHant: "完整說明請前往 GitHub 發佈頁檢視。", ja: "詳細は GitHub リリースページをご確認ください。", de: "Vollständige Details finden Sie auf GitHub Releases.") }
    public func releaseNotesCountLabel(_ count: Int) -> String {
        t(
            en: "\(count) releases",
            zhHans: "共 \(count) 个版本",
            zhHant: "共 \(count) 個版本",
            ja: "\(count) 件のリリース",
            de: "\(count) Versionen"
        )
    }
    public var cancelUpdate: String { t(en: "Cancel Update", zhHans: "取消更新", zhHant: "取消更新", ja: "更新をキャンセル", de: "Update abbrechen") }
    public var updateProgressAccessibilityLabel: String { t(en: "Update progress", zhHans: "更新进度", zhHant: "更新進度", ja: "アップデート進捗", de: "Update-Fortschritt") }
    public var updateStagedArtifactMissing: String {
        t(
            en: "Staged update package is missing. Please check for updates again.",
            zhHans: "暂存更新包缺失，请重新检查更新。",
            zhHant: "暫存更新套件遺失，請重新檢查更新。",
            ja: "準備済みアップデートが見つかりません。再度確認してください。",
            de: "Vorbereitetes Update-Paket fehlt. Bitte erneut nach Updates suchen."
        )
    }
    public var updateProxyBlockedError: String {
        t(
            en: "External proxy is unreachable; check proxy settings or switch Update Network",
            zhHans: "外部代理不可达，请检查代理配置或切换「更新网络」",
            zhHant: "外部代理不可達，請檢查代理設定或切換「更新網路」",
            ja: "外部プロキシに接続できません。設定を確認するか更新ネットワークを変更してください",
            de: "Externer Proxy nicht erreichbar; Proxy prüfen oder Netzwerk umstellen"
        )
    }

    public func accentPaletteName(_ palette: AccentPalette) -> String {
        switch palette {
        case .alpenglow:
            return t(en: "Alpenglow", zhHans: "日照金山", zhHant: "日照金山", ja: "アルペングロー", de: "Alpenglühen")
        case .glacier:
            return t(en: "Glacier", zhHans: "冰川蓝", zhHant: "冰川藍", ja: "グレーシャー", de: "Gletscher")
        case .pine:
            return t(en: "Pine", zhHans: "冷杉绿", zhHant: "冷杉綠", ja: "パイン", de: "Kiefer")
        case .graphite:
            return t(en: "Graphite", zhHans: "石墨灰", zhHant: "石墨灰", ja: "グラファイト", de: "Graphit")
        }
    }

    public func updateLastCheckedAt(_ formattedTime: String) -> String {
        t(
            en: "Last checked: \(formattedTime)",
            zhHans: "上次检查：\(formattedTime)",
            zhHant: "上次檢查：\(formattedTime)",
            ja: "前回の確認：\(formattedTime)",
            de: "Zuletzt geprüft: \(formattedTime)"
        )
    }

    public func updateAvailable(_ tag: String) -> String {
        t(
            en: "Update available: \(tag)",
            zhHans: "发现新版本 \(tag)",
            zhHant: "發現新版本 \(tag)",
            ja: "新バージョン \(tag)",
            de: "Update verfügbar: \(tag)"
        )
    }

    public func updateNewerAvailable(stagedTag: String, latestTag: String) -> String {
        t(
            en: "Newer \(latestTag) available (\(stagedTag) ready)",
            zhHans: "发现更高版本 \(latestTag)（已就绪 \(stagedTag)）",
            zhHant: "發現更高版本 \(latestTag)（已就緒 \(stagedTag)）",
            ja: "新しいバージョン \(latestTag)（\(stagedTag) 準備完了）",
            de: "Neueres Update \(latestTag) (\(stagedTag) bereit)"
        )
    }

    public func updateStagedReady(_ tag: String) -> String {
        t(
            en: "Ready to install \(tag)",
            zhHans: "已就绪 \(tag)",
            zhHant: "已就緒 \(tag)",
            ja: "\(tag) の準備完了",
            de: "Bereit für \(tag)"
        )
    }

    public func updateReadyToRelaunchVersion(_ tag: String) -> String {
        t(
            en: "Relaunching to install \(tag)…",
            zhHans: "即将重启更新 \(tag)…",
            zhHant: "即將重啟更新 \(tag)…",
            ja: "\(tag) へ再起動しています…",
            de: "Neustart für \(tag)…"
        )
    }

    public func restartToUpdateVersion(_ tag: String) -> String {
        t(
            en: "Restart to install \(tag)",
            zhHans: "重启以安装 \(tag)",
            zhHant: "重啟以安裝 \(tag)",
            ja: "再起動して \(tag) を適用",
            de: "Neu starten für \(tag)"
        )
    }

    public func updatePreviousSwapFailed(_ detail: String) -> String {
        t(
            en: "Previous update could not be applied and was rolled back: \(detail)",
            zhHans: "上次更新替换失败并已自动回滚：\(detail)",
            zhHant: "上次更新替換失敗並已自動回滾：\(detail)",
            ja: "前回の更新適用に失敗しロールバックされました：\(detail)",
            de: "Letztes Update fehlgeschlagen und zurückgesetzt: \(detail)"
        )
    }

    public func updateErrorMessage(_ error: GitHubReleaseUpdaterError) -> String {
        switch error {
        case .invalidVersion(let raw):
            return t(
                en: "Invalid version format: \(raw)",
                zhHans: "版本号格式无效：\(raw)",
                zhHant: "版本號格式無效：\(raw)",
                ja: "バージョン形式が無効です：\(raw)",
                de: "Ungültiges Versionsformat: \(raw)"
            )
        case .invalidRepository(let repo):
            return t(
                en: "Invalid update repository: \(repo)",
                zhHans: "更新仓库配置无效：\(repo)",
                zhHant: "更新倉庫設定無效：\(repo)",
                ja: "更新リポジトリ設定が無効です：\(repo)",
                de: "Ungültiges Update-Repository: \(repo)"
            )
        case .invalidReleasePayload(let detail):
            return t(
                en: "Release metadata could not be parsed: \(detail)",
                zhHans: "发布信息解析失败：\(detail)",
                zhHant: "發佈資訊解析失敗：\(detail)",
                ja: "リリース情報の解析に失敗しました：\(detail)",
                de: "Release-Metadaten ungültig: \(detail)"
            )
        case .rateLimited(let retryAfterSeconds):
            if let retryAfterSeconds, retryAfterSeconds > 0 {
                let seconds = Int(retryAfterSeconds.rounded(.up))
                return t(
                    en: "GitHub API rate limit exceeded; retry in \(seconds)s",
                    zhHans: "GitHub 请求频率受限，请 \(seconds) 秒后重试",
                    zhHant: "GitHub 請求頻率受限，請 \(seconds) 秒後重試",
                    ja: "GitHub API のレート制限に達しました（\(seconds) 秒後に再試行）",
                    de: "GitHub-API-Ratenlimit erreicht; in \(seconds) s erneut versuchen"
                )
            }
            return t(
                en: "GitHub API rate limit exceeded; please retry later",
                zhHans: "GitHub 请求频率受限，请稍后重试",
                zhHant: "GitHub 請求頻率受限，請稍後重試",
                ja: "GitHub API のレート制限に達しました。しばらくしてから再試行してください",
                de: "GitHub-API-Ratenlimit erreicht; bitte später erneut versuchen"
            )
        case .networkFailed(let detail):
            return t(
                en: "Update network request failed: \(detail)",
                zhHans: "更新网络请求失败：\(detail)",
                zhHant: "更新網路請求失敗：\(detail)",
                ja: "更新の通信に失敗しました：\(detail)",
                de: "Update-Netzwerkanfrage fehlgeschlagen: \(detail)"
            )
        case .noMatchingAsset(let architecture):
            return t(
                en: "No compatible macOS package found for \(architecture)",
                zhHans: "未找到适用于 \(architecture) 的 macOS 安装包",
                zhHant: "找不到適用於 \(architecture) 的 macOS 安裝包",
                ja: "\(architecture) 向けの macOS パッケージが見つかりません",
                de: "Kein kompatibles macOS-Paket für \(architecture) gefunden"
            )
        case .insecureDownloadURL(let url):
            return t(
                en: "Blocked untrusted download URL: \(url)",
                zhHans: "已拦截不受信任的下载地址：\(url)",
                zhHant: "已攔截不受信任的下載位址：\(url)",
                ja: "信頼できないダウンロード URL を遮断しました：\(url)",
                de: "Nicht vertrauenswürdige Download-URL blockiert: \(url)"
            )
        case .downloadSizeExceeded(let limitBytes):
            let limitMB = max(1, Int((Double(limitBytes) / 1_048_576.0).rounded()))
            return t(
                en: "Update package exceeds the \(limitMB) MB safety limit",
                zhHans: "更新包超出 \(limitMB) MB 安全大小上限",
                zhHant: "更新套件超出 \(limitMB) MB 安全大小上限",
                ja: "更新パッケージが \(limitMB) MB の安全上限を超えています",
                de: "Update-Paket überschreitet das \(limitMB)-MB-Sicherheitslimit"
            )
        case .checksumVerificationFailed(let detail):
            return t(
                en: "SHA-256 verification failed: \(detail)",
                zhHans: "SHA-256 完整性校验失败：\(detail)",
                zhHant: "SHA-256 完整性驗證失敗：\(detail)",
                ja: "SHA-256 整合性検証に失敗しました：\(detail)",
                de: "SHA-256-Prüfung fehlgeschlagen: \(detail)"
            )
        case .dmgMountFailed(let detail):
            return t(
                en: "Could not mount update disk image: \(detail)",
                zhHans: "挂载更新镜像失败：\(detail)",
                zhHant: "掛載更新映像檔失敗：\(detail)",
                ja: "更新ディスクイメージのマウントに失敗しました：\(detail)",
                de: "Update-Image konnte nicht eingebunden werden: \(detail)"
            )
        case .appNotFoundInDMG(let detail):
            return t(
                en: "Himalaya.app not found inside update image: \(detail)",
                zhHans: "更新镜像中未找到 Himalaya.app：\(detail)",
                zhHant: "更新映像檔中找不到 Himalaya.app：\(detail)",
                ja: "更新イメージ内に Himalaya.app が見つかりません：\(detail)",
                de: "Himalaya.app im Update-Image nicht gefunden: \(detail)"
            )
        case .codeSignatureVerificationFailed(let detail):
            return t(
                en: "Code signature verification failed: \(detail)",
                zhHans: "应用代码签名校验未通过：\(detail)",
                zhHant: "應用程式碼簽章驗證未通過：\(detail)",
                ja: "コード署名検証に失敗しました：\(detail)",
                de: "Codesignatur-Prüfung fehlgeschlagen: \(detail)"
            )
        case .appStagingFailed(let detail):
            return t(
                en: "Could not prepare update bundle: \(detail)",
                zhHans: "准备更新应用包失败：\(detail)",
                zhHant: "準備更新應用包失敗：\(detail)",
                ja: "更新バンドルの準備に失敗しました：\(detail)",
                de: "Update-Paket konnte nicht vorbereitet werden: \(detail)"
            )
        case .swapScriptLaunchFailed(let detail):
            return t(
                en: "Could not launch update installer helper: \(detail)",
                zhHans: "启动更新替换助手失败：\(detail)",
                zhHant: "啟動更新替換助手失敗：\(detail)",
                ja: "更新置換ヘルパーの起動に失敗しました：\(detail)",
                de: "Update-Austauschhelfer konnte nicht gestartet werden: \(detail)"
            )
        }
    }

    public func updateStageTitle(_ stage: AppUpdateInstallStage) -> String {
        switch stage {
        case .downloading:
            return t(en: "Downloading", zhHans: "正在下载", zhHant: "正在下載", ja: "ダウンロード中", de: "Herunterladen")
        case .verifyingChecksum:
            return t(en: "Verifying SHA-256", zhHans: "校验 SHA-256", zhHant: "驗證 SHA-256", ja: "SHA-256 を検証中", de: "SHA-256 prüfen")
        case .mountingDMG:
            return t(en: "Mounting image", zhHans: "挂载镜像", zhHant: "掛載映像檔", ja: "イメージをマウント中", de: "Image einbinden")
        case .verifyingSignature:
            return t(en: "Verifying signature", zhHans: "校验签名", zhHant: "驗證簽章", ja: "署名を検証中", de: "Signatur prüfen")
        case .stagingApp:
            return t(en: "Preparing replacement", zhHans: "准备替换", zhHant: "準備替換", ja: "置換を準備中", de: "Austausch vorbereiten")
        case .schedulingSwap:
            return t(en: "Preparing relaunch", zhHans: "即将重启", zhHant: "即將重啟", ja: "再起動を準備中", de: "Neustart vorbereiten")
        }
    }

    // MARK: - Next-Launch Update Prompt
    public var updatePromptTitle: String { t(en: "Update Available", zhHans: "发现新版本", zhHant: "發現新版本", ja: "新しいバージョン", de: "Update verfügbar") }
    public var updatePromptTrustVerified: String { t(en: "Verified & Ready", zhHans: "已核验就绪", zhHant: "已驗證就緒", ja: "検証済み・準備完了", de: "Geprüft & bereit") }
    public var updatePromptTrustAvailable: String { t(en: "New Release", zhHans: "新正式版", zhHant: "新正式版", ja: "新しい正式版", de: "Neue Version") }
    public var updatePromptTrustPrereleaseAvailable: String { t(en: "New Prerelease", zhHans: "新预发布版", zhHant: "新預發佈版", ja: "新プレリリース", de: "Neue Vorabversion") }
    public var updatePromptTrustPopoverTitle: String { t(en: "SHA-256 & Signature", zhHans: "SHA-256 与签名校验", zhHant: "SHA-256 與簽章驗證", ja: "SHA-256・署名検証", de: "SHA-256 & Signatur") }
    public var updatePromptTrustPopoverVerifiedBody: String {
        t(
            en: "Downloaded in the background and verified against SHA-256 checksum and code signature. Relaunching swaps atomically and rolls back automatically on failure.",
            zhHans: "安装包已在后台完成下载，并核验 SHA-256 摘要与代码签名完整性；重启时采用原子替换，失败自动回滚。",
            zhHant: "安裝包已在背景完成下載，並驗證 SHA-256 摘要與程式碼簽章完整性；重啟時採用原子替換，失敗自動回滾。",
            ja: "バックグラウンドで取得され、SHA-256 ハッシュとコード署名を検証済みです。再起動時にアトミックに置換し、失敗時は自動ロールバックします。",
            de: "Im Hintergrund geladen und per SHA-256-Prüfsumme sowie Codesignatur verifiziert. Der Neustart ersetzt atomar mit automatischem Rollback bei Fehlern."
        )
    }
    public var updatePromptTrustPopoverAvailableBody: String {
        t(
            en: "Not pre-downloaded yet. Clicking Download & Update fetches the package in place, verifies SHA-256 and code signature, and can be cancelled anytime.",
            zhHans: "尚未在后台预下载此版本；点击「下载并更新」将在本窗口底部原地拉取并校验 SHA-256 与代码签名，随时可取消。",
            zhHant: "尚未在背景預先下載此版本；點擊「下載並更新」將在本視窗底部原地拉取並驗證 SHA-256 與程式碼簽章，隨時可取消。",
            ja: "まだ事前ダウンロードされていません。「ダウンロードして更新」でその場で取得・SHA-256 と署名を検証し、いつでもキャンセルできます。",
            de: "Noch nicht vorgeladen. „Laden & Aktualisieren“ lädt direkt hier, prüft SHA-256 sowie Codesignatur und lässt sich jederzeit abbrechen."
        )
    }
    public var updatePromptTrustHelp: String {
        t(
            en: "Inspect SHA-256 checksum and code signature verification details",
            zhHans: "查看 SHA-256 与代码签名校验详情",
            zhHant: "檢視 SHA-256 與程式碼簽章驗證詳情",
            ja: "SHA-256・コード署名検証の詳細を表示",
            de: "Details zur SHA-256- und Signaturprüfung anzeigen"
        )
    }
    public var updatePromptHighlightsHeading: String { t(en: "Highlights", zhHans: "本版核心更新", zhHant: "本版核心更新", ja: "主な変更点", de: "Highlights") }
    public var updatePromptFullChangelog: String { t(en: "Full Notes", zhHans: "完整日志", zhHant: "完整日誌", ja: "全文を見る", de: "Alle Hinweise") }
    public func updatePromptExpandMore(_ remainingCount: Int) -> String {
        t(
            en: "Show \(remainingCount) more",
            zhHans: "展开其余 \(remainingCount) 项更新",
            zhHant: "展開其餘 \(remainingCount) 項更新",
            ja: "ほか \(remainingCount) 件を表示",
            de: "\(remainingCount) weitere anzeigen"
        )
    }
    public var updatePromptCollapseMore: String { t(en: "Show less", zhHans: "收起更多更新", zhHant: "收合更多更新", ja: "表示を減らす", de: "Weniger anzeigen") }
    public var updatePromptFallbackTitle: String { t(en: "Stability improvements and refinements", zhHans: "包含稳定性修复与交互打磨", zhHant: "包含穩定性修復與互動打磨", ja: "安定性の向上と細部の改善", de: "Stabilitätsverbesserungen und Feinschliff") }
    public var updatePromptFallbackBody: String {
        t(
            en: "Release summary is unavailable offline. You can still install safely now or view the full changelog later in Settings.",
            zhHans: "当前处于离线状态或未附带变更摘要，仍可安全完成升级；联网后可在设置页随时查阅完整更新日志。",
            zhHant: "目前處於離線狀態或未附帶變更摘要，仍可安全完成升級；連線後可在設定頁隨時查閱完整更新日誌。",
            ja: "オフラインまたは変更要約が未添付ですが、このまま安全に更新できます。完全な変更履歴は設定からいつでも確認できます。",
            de: "Versionshinweise sind offline nicht verfügbar. Das Update lässt sich dennoch sicher installieren; das vollständige Protokoll ist später in den Einstellungen abrufbar."
        )
    }
    public var updatePromptSkipVersion: String { t(en: "Skip This Version", zhHans: "跳过此版本", zhHant: "略過此版本", ja: "このバージョンをスキップ", de: "Version überspringen") }
    public var updatePromptSkipVersionHelp: String {
        t(
            en: "Skip reminders for this release; newer releases will still notify on next launch",
            zhHans: "仅跳过此版本，未来更高版本发布时仍会在下次打开时提醒",
            zhHant: "僅略過此版本，未來更高版本發佈時仍會在下次開啟時提醒",
            ja: "このバージョンの通知のみスキップします。さらに新しいバージョンでは再度通知されます",
            de: "Nur diese Version überspringen; neuere Versionen werden beim nächsten Start wieder angezeigt"
        )
    }
    public func updatePromptConfirmSkip(_ tag: String) -> String {
        t(
            en: "Skip \(tag)?",
            zhHans: "确认跳过 \(tag)？",
            zhHant: "確認略過 \(tag)？",
            ja: "\(tag) をスキップしますか？",
            de: "\(tag) überspringen?"
        )
    }
    public var updatePromptPersistingSkip: String { t(en: "Saving…", zhHans: "正在写入偏好…", zhHant: "正在寫入偏好…", ja: "保存中…", de: "Speichern…") }
    public func updatePromptSkippedConfirmed(_ tag: String) -> String {
        t(
            en: "Skipped \(tag)",
            zhHans: "已跳过 \(tag)",
            zhHant: "已略過 \(tag)",
            ja: "\(tag) をスキップしました",
            de: "\(tag) übersprungen"
        )
    }
    public var updatePromptRemindLater: String { t(en: "Remind Later", zhHans: "稍后提醒", zhHant: "稍後提醒", ja: "あとで通知", de: "Später") }
    public var updatePromptRestartNow: String { t(en: "Restart & Update", zhHans: "立即重启并更新", zhHant: "立即重啟並更新", ja: "再起動して更新", de: "Neu starten & Aktualisieren") }
    public var updatePromptRelaunchScheduled: String { t(en: "Update Scheduled", zhHans: "已安排原子升级", zhHant: "已安排原子升級", ja: "更新を予約しました", de: "Update geplant") }
    public var updatePromptRestarting: String { t(en: "Restarting…", zhHans: "正在重启…", zhHant: "正在重啟…", ja: "再起動中…", de: "Wird neu gestartet…") }
    public var updatePromptSkipSaveFailed: String {
        t(
            en: "Could not save preference; this version was not skipped.",
            zhHans: "偏好文件写入失败，已回滚且未跳过此版本。",
            zhHant: "偏好檔案寫入失敗，已回滾且未略過此版本。",
            ja: "設定の保存に失敗したため、スキップは取り消されました。",
            de: "Einstellung konnte nicht gespeichert werden; Version wurde nicht übersprungen."
        )
    }
    public var updateSkippedShort: String { t(en: "Skipped", zhHans: "已跳过", zhHant: "已略過", ja: "スキップ済み", de: "Übersprungen") }
    public func updateSkippedHelp(_ tag: String) -> String {
        t(
            en: "Launch prompt skipped for \(tag). You can still install manually here anytime.",
            zhHans: "已跳过 \(tag) 的启动提醒，仍可随时在此手动安装。",
            zhHant: "已略過 \(tag) 的啟動提醒，仍可隨時在此手動安裝。",
            ja: "\(tag) の起動時通知をスキップしています。ここからいつでも手動インストールできます。",
            de: "Start-Hinweis für \(tag) übersprungen. Manuelle Installation ist jederzeit möglich."
        )
    }

    // MARK: - Logs
    public var logsCopy: String { t(en: "Copy", zhHans: "复制", zhHant: "複製", ja: "コピー", de: "Kopieren") }
    public var logsCopyAll: String { t(en: "Copy All Visible", zhHans: "复制全部可见", zhHant: "複製全部可見", ja: "表示中をすべてコピー", de: "Alle sichtbaren kopieren") }
    public func logsCopyAllHelp(_ count: Int) -> String {
        t(
            en: "Copy all \(count) visible filtered log entries",
            zhHans: "复制当前可见的全部 \(count) 条日志",
            zhHant: "複製目前可見的全部 \(count) 筆日誌",
            ja: "現在表示中の \(count) 件のログをすべてコピー",
            de: "Alle \(count) sichtbaren Protokolleinträge kopieren"
        )
    }
    public var logsCopySelected: String { t(en: "Copy Selected Row", zhHans: "复制选中行", zhHant: "複製選取行", ja: "選択行をコピー", de: "Ausgewählte Zeile kopieren") }
    public var logsExport: String { t(en: "Export", zhHans: "导出", zhHant: "匯出", ja: "書き出し", de: "Exportieren") }
    public var logsRevealInFinder: String { t(en: "Reveal Log File in Finder", zhHans: "在 Finder 中显示日志文件", zhHant: "在 Finder 中顯示日誌檔案", ja: "Finder でログファイルを表示", de: "Protokolldatei im Finder zeigen") }
    public var logsClear: String { t(en: "Clear Logs", zhHans: "清空日志", zhHant: "清除日誌", ja: "ログをクリア", de: "Protokolle löschen") }
    public var logsClearConfirmAccessibility: String { t(en: "Confirm clearing all logs", zhHans: "再次点击确认清空全部日志", zhHant: "再次點擊確認清除全部日誌", ja: "もう一度クリックしてログを削除", de: "Erneut klicken zum Löschen") }
    public var logsAllCategories: String { t(en: "All Modules", zhHans: "全部模块", zhHant: "全部模組", ja: "すべてのモジュール", de: "Alle Module") }
    public var logsAllLevels: String { t(en: "All Levels", zhHans: "全部级别", zhHant: "全部層級", ja: "すべてのレベル", de: "Alle Stufen") }
    public var logsSearchPlaceholder: String { t(en: "Search logs… (⌘F)", zhHans: "搜索日志关键词… (⌘F)", zhHant: "搜尋日誌關鍵字… (⌘F)", ja: "ログを検索… (⌘F)", de: "Protokolle durchsuchen… (⌘F)") }
    public var logsEmpty: String { t(en: "No matching log entries", zhHans: "暂无匹配的日志记录", zhHant: "尚無符合的日誌記錄", ja: "一致するログはありません", de: "Keine passenden Protokolleinträge") }
    public var logsEmptyInitialTitle: String { t(en: "No logs yet", zhHans: "暂无运行日志", zhHant: "尚無執行日誌", ja: "ログはまだありません", de: "Noch keine Protokolle") }
    public var logsEmptyInitialMessage: String { t(en: "Himalaya lifecycle, proxy, and network check events will appear here.", zhHans: "Himalaya 应用生命周期、代理探测与网络环境体检事件将实时记录在此。", zhHant: "Himalaya 應用生命週期、代理探測與網路環境檢測事件將即時記錄於此。", ja: "Himalaya の起動・プロキシ・ネットワーク診断イベントがここに記録されます。", de: "Ereignisse zu Lebenszyklus, Proxy und Netzwerkprüfung erscheinen hier.") }
    public var logsEmptyFilteredTitle: String { t(en: "No matching log entries", zhHans: "无匹配日志", zhHant: "無符合日誌", ja: "一致するログがありません", de: "Keine Treffer") }
    public var logsEmptyFilteredMessage: String { t(en: "Try clearing or relaxing the active level, module, or search filter.", zhHans: "当前筛选条件下未命中记录，可一键重置筛选查看全部日志。", zhHant: "目前篩選條件下未命中記錄，可一鍵重設篩選檢視全部日誌。", ja: "現在の検索・フィルタ条件に一致する行はありません。", de: "Keine Einträge für die aktiven Filter gefunden.") }
    public var logsResetFilters: String { t(en: "Reset Filters", zhHans: "重置筛选", zhHant: "重設篩選", ja: "フィルタをリセット", de: "Filter zurücksetzen") }
    public var logsCopyEntry: String { t(en: "Copy log entry", zhHans: "复制此条日志", zhHant: "複製此筆日誌", ja: "このログ行をコピー", de: "Protokolleintrag kopieren") }
    public var logsClearSearchHelp: String { t(en: "Clear search", zhHans: "清空搜索词", zhHant: "清空搜尋詞", ja: "検索をクリア", de: "Suche leeren") }
    public var logsResetCategoryFilterHelp: String { t(en: "Clear module filter", zhHans: "清除模块筛选", zhHant: "清除模組篩選", ja: "モジュールフィルタを解除", de: "Modulfilter zurücksetzen") }
    public var logsResetLevelFilterHelp: String { t(en: "Clear level filter", zhHans: "清除级别筛选", zhHant: "清除層級篩選", ja: "レベルフィルタを解除", de: "Stufenfilter zurücksetzen") }
    public var logsBackToTop: String { t(en: "Back to top", zhHans: "回到顶部", zhHant: "回到頂部", ja: "先頭へ戻る", de: "Nach oben") }
    public var logsSelectedEntryHeader: String { t(en: "Selected Entry", zhHans: "日志详情", zhHant: "日誌詳情", ja: "選択中のログ", de: "Ausgewählter Eintrag") }
    public var logsCloseDetailHelp: String { t(en: "Close detail (Esc)", zhHans: "收起详情 (Esc)", zhHant: "收合詳情 (Esc)", ja: "詳細を閉じる (Esc)", de: "Details schließen (Esc)") }
    public var logsCopiedToast: String { t(en: "Log copied to clipboard", zhHans: "已复制日志到剪贴板", zhHant: "已複製日誌至剪貼簿", ja: "ログをクリップボードにコピーしました", de: "Protokoll in Zwischenablage kopiert") }
    public func logsCopiedCountToast(_ count: Int) -> String {
        t(
            en: "Copied \(count) log entry(s)",
            zhHans: "已复制 \(count) 条日志",
            zhHant: "已複製 \(count) 筆日誌",
            ja: "\(count) 件のログをコピーしました",
            de: "\(count) Protokolleinträge kopiert"
        )
    }
    public var logsClearedToast: String { t(en: "Logs cleared", zhHans: "日志已清空", zhHant: "日誌已清除", ja: "ログをクリアしました", de: "Protokolle gelöscht") }

    public func logsClearConfirmCountdown(_ seconds: Int) -> String {
        t(
            en: "Click again · \(seconds)",
            zhHans: "再次点击清空 · \(seconds)",
            zhHant: "再次點擊清除 · \(seconds)",
            ja: "再クリックで削除 · \(seconds)",
            de: "Erneut klicken · \(seconds)"
        )
    }

    public func logsNewEntriesScrollToTop(_ count: Int) -> String {
        if count > 0 {
            return t(
                en: "\(count) new · Back to top",
                zhHans: "\(count) 条新日志 · 回到顶部",
                zhHant: "\(count) 筆新日誌 · 回到頂部",
                ja: "\(count) 件の新着 · 先頭へ",
                de: "\(count) neu · Nach oben"
            )
        }
        return logsBackToTop
    }

    public func logsOverwritten(_ count: UInt64) -> String {
        "↻ \(count)"
    }

    public func logsShowingLatest(_ shown: Int, total: Int) -> String {
        t(
            en: "Showing latest \(shown) of \(total) matching entries",
            zhHans: "仅展示最新 \(shown) 条（共匹配 \(total) 条）",
            zhHant: "僅顯示最新 \(shown) 筆（共符合 \(total) 筆）",
            ja: "最新 \(shown) 件を表示中（一致 \(total) 件）",
            de: "Neueste \(shown) von \(total) passenden Einträgen"
        )
    }

    public func logCategoryName(_ category: AppLogCategory) -> String {
        switch category {
        case .app:
            return t(en: "App", zhHans: "应用", zhHant: "應用", ja: "アプリ", de: "App")
        case .proxy:
            return t(en: "Proxy", zhHans: "代理", zhHant: "代理", ja: "プロキシ", de: "Proxy")
        case .diagnostics:
            return t(en: "Diagnostics", zhHans: "环境检测", zhHant: "環境檢測", ja: "診断", de: "Diagnose")
        case .antigravity:
            return "Antigravity"
        case .compute:
            return t(en: "Cloud Compute", zhHans: "云算力", zhHant: "雲算力", ja: "クラウド計算", de: "Cloud-Rechenleistung")
        case .storage:
            return t(en: "Storage", zhHans: "存储", zhHant: "儲存", ja: "ストレージ", de: "Speicher")
        case .system:
            return t(en: "System", zhHans: "系统", zhHant: "系統", ja: "システム", de: "System")
        }
    }

    // MARK: - Usage & Dynamic Pricing
    public var usageRange24H: String { "24H" }
    public var usageRange7D: String { "7D" }
    public var usageRange30D: String { "30D" }
    public var usageRangeAll: String { t(en: "All", zhHans: "全部", zhHant: "全部", ja: "全期間", de: "Alle") }
    public var usageRefreshPrices: String { t(en: "Refresh Prices", zhHans: "更新定价", zhHant: "更新定價", ja: "価格更新", de: "Preise laden") }
    public var usagePricingOffline: String { t(en: "Offline", zhHans: "离线基准", zhHant: "離線基準", ja: "オフライン", de: "Offline") }
    public var usagePricingFailClosed: String { "Fail-Closed" }
    public var usageAgeJustNow: String { "<1m" }
    public var usageOfflineSnapshotLabel: String { t(en: "Offline snapshot", zhHans: "离线快照", zhHant: "離線快照", ja: "オフラインスナップショット", de: "Offline-Schnappschuss") }
    public var usageOfflineSnapshotHelp: String {
        t(
            en: "Remote pricing or live scan unavailable; showing last valid snapshot.",
            zhHans: "远端定价或实时扫描不可用，当前保留展示上次有效快照。",
            zhHant: "遠端定價或即時掃描不可用，目前保留顯示上次有效快照。",
            ja: "最新データ取得不可のため、前回の有効スナップショットを表示しています。",
            de: "Live-Aktualisierung nicht verfügbar; letzter gültiger Schnappschuss wird angezeigt."
        )
    }

    public func usageOfflineSnapshotWithTime(_ time: String) -> String {
        t(
            en: "Offline · \(time)",
            zhHans: "离线 · \(time)",
            zhHant: "離線 · \(time)",
            ja: "オフライン · \(time)",
            de: "Offline · \(time)"
        )
    }

    public var usageFdaTitle: String { t(en: "Full Disk Access Required", zhHans: "需要「完全磁盘访问权限」", zhHant: "需要「完全磁碟取用權限」", ja: "フルディスクアクセスが必要です", de: "Festplattenvollzugriff erforderlich") }
    public var usageFdaSubtitle: String {
        t(
            en: "macOS blocked read-only access to local Antigravity usage logs. Grant Full Disk Access to scan locally — zero data is modified or uploaded.",
            zhHans: "macOS 拦截了对本地 Antigravity 用量日志的只读访问。授权后可自动恢复扫描，全程零写入、零上传。",
            zhHant: "macOS 攔截了對本機 Antigravity 用量日誌的唯讀存取。授權後將自動恢復掃描，全程零寫入、零上傳。",
            ja: "macOS により Antigravity のローカル使用ログへの読み取りアクセスが制限されています。許可後に自動で再スキャンします。",
            de: "macOS hat den Lesezugriff auf lokale Antigravity-Nutzungsdaten blockiert. Nach Freigabe wird automatisch erneut gescannt."
        )
    }
    public var usageFdaStep1: String { t(en: "Open Privacy & Security → Full Disk Access in System Settings.", zhHans: "点击下方按钮打开「系统设置 → 隐私与安全性 → 完全磁盘访问权限」。", zhHant: "點擊下方按鈕開啟「系統設定 → 隱私權與安全性 → 完全磁碟取用權限」。", ja: "システム設定の「プライバシーとセキュリティ → フルディスクアクセス」を開きます。", de: "Öffnen Sie Systemeinstellungen → Datenschutz & Sicherheit → Festplattenvollzugriff.") }
    public var usageFdaStep2: String { t(en: "Enable Himalaya or drag Himalaya.app from Finder into the list.", zhHans: "在列表中启用 Himalaya，或点击「在 Finder 中定位」将 Himalaya.app 拖入列表。", zhHant: "在列表中啟用 Himalaya，或點擊「在 Finder 中定位」將 Himalaya.app 拖入列表。", ja: "リストで Himalaya を有効にするか、Finder から Himalaya.app を追加します。", de: "Aktivieren Sie Himalaya oder ziehen Sie Himalaya.app aus dem Finder in die Liste.") }
    public var usageFdaStep3: String { t(en: "Return to Himalaya — access is rechecked automatically every second.", zhHans: "返回 Himalaya 窗口后，系统将自动重检权限并恢复本地用量统计。", zhHant: "返回 Himalaya 視窗後，系統將自動重檢權限並恢復本機用量統計。", ja: "Himalaya に戻ると自動的に権限を再確認し、スキャンを再開します。", de: "Nach der Rückkehr prüft Himalaya die Berechtigung automatisch erneut.") }
    public var usageFdaOpenSettings: String { t(en: "Open Full Disk Access", zhHans: "打开完全磁盘访问设置", zhHant: "開啟完全磁碟取用設定", ja: "フルディスクアクセスを開く", de: "Systemeinstellungen öffnen") }
    public var usageFdaRevealApp: String { t(en: "Reveal Himalaya.app", zhHans: "在 Finder 中定位", zhHant: "在 Finder 中定位", ja: "Finder で表示", de: "Im Finder zeigen") }
    public var usageFdaRecheck: String { t(en: "Recheck", zhHans: "重新检测", zhHant: "重新檢測", ja: "再確認", de: "Erneut prüfen") }

    public var usagePricingBundledTooltip: String {
        t(
            en: "Using bundled offline pricing snapshot",
            zhHans: "当前使用内置离线定价快照",
            zhHant: "目前使用內建離線定價快照",
            ja: "内蔵オフライン価格スナップショットを使用中",
            de: "Verwendet integrierten Offline-Preisschnappschuss"
        )
    }

    public func usagePricingLiveTooltip(source: String, modelCount: Int) -> String {
        t(
            en: "Live pricing from \(source) (\(modelCount) models)",
            zhHans: "实时定价来源：\(source)（\(modelCount) 个模型）",
            zhHant: "即時定價來源：\(source)（\(modelCount) 個模型）",
            ja: "ライブ価格ソース：\(source)（\(modelCount) モデル）",
            de: "Live-Preise von \(source) (\(modelCount) Modelle)"
        )
    }

    public func usagePricingStaleTooltip(source: String) -> String {
        t(
            en: "Cached pricing from \(source) (refresh due)",
            zhHans: "已缓存 \(source) 定价（待刷新）",
            zhHant: "已快取 \(source) 定價（待重新整理）",
            ja: "\(source) のキャッシュ価格を使用中（更新予定）",
            de: "Zwischengespeicherte Preise von \(source) (Aktualisierung fällig)"
        )
    }

    public var usageMethodologyTitle: String { t(en: "Telemetry & Pricing", zhHans: "本地遥测与计费口径", zhHant: "本機遙測與計費口徑", ja: "計測と価格算出", de: "Telemetrie & Preise") }
    public var usageMethodologyDecodeTitle: String { t(en: "Decode Speed", zhHans: "解码速率", zhHant: "解碼速率", ja: "デコード速度", de: "Decode-Tempo") }
    public var usageMethodologyDecodeDetail: String {
        t(
            en: "H-PATE v2 physics engine: Σ(Output − 1) / Σ(Streaming Time) on native streams (≥2 out, 150ms–1h) inside each model tier's rolling 200-sample MAD envelope. Server-buffered bursts & sleep stalls are isolated and shown as conserved E2E throughput.",
            zhHans: "H-PATE v2 物理测速引擎：按模型档位近 200 条长流锚点动态标定 MAD 物理上下包络，对纯净流式请求计算 Σ(输出 − 1) / Σ(流式耗时)（≥2 tok、150ms–1h）；服务端整包缓冲与休眠卡顿自动隔离，不污染解码均值，列表中以「含首字」展示守恒端到端速率。",
            zhHant: "H-PATE v2 物理測速引擎：按模型檔位近 200 條長流錨點動態標定 MAD 物理上下包絡，對純淨串流請求計算 Σ(輸出 − 1) / Σ(串流耗時)（≥2 tok、150ms–1h）；伺服器整包緩衝與休眠卡頓自動隔離，不污染解碼均值，列表中以「含首字」顯示守恆端到端速率。",
            ja: "H-PATE v2 物理計測：モデル別直近200件アンカーの MAD 上下包絡内で Σ(出力−1)/Σ(生成時間) を加重算出（≥2出力・150ms–1h）。緩衝バーストやスリープ停滞は隔離し、保存則を満たす初回込（E2E）速度を表示。",
            de: "H-PATE v2 Physikengine: Σ(Ausgabe − 1) / Σ(Streaming-Zeit) für native Streams (≥2 Tokens, 150ms–1h) innerhalb der rollenden 200-Sample-MAD-Hüllkurve. Bursts & Stalls werden isoliert und als E2E-Durchsatz angezeigt."
        )
    }
    public var usageMethodologyTTFTTitle: String { t(en: "Median TTFT", zhHans: "中位首字延迟", zhHant: "中位首字延遲", ja: "中央値 TTFT", de: "Median-TTFT") }
    public var usageMethodologyTTFTDetail: String {
        t(
            en: "Exact median time-to-first-token across native SQLite timing steps.",
            zhHans: "取全部原生计时步骤首字延迟的精确中位数，避免长尾极值干扰。",
            zhHant: "取全部原生計時步驟首字延遲的精確中位數，避免長尾極值干擾。",
            ja: "SQLite 原生計測ステップの初回トークン到達時間（TTFT）の厳密な中央値。",
            de: "Exakter Median der Zeit bis zum ersten Token über native SQLite-Schritte."
        )
    }
    public var usageMethodologyCacheTitle: String { t(en: "Cache Hit Rate", zhHans: "缓存命中率", zhHant: "快取命中率", ja: "キャッシュ率", de: "Cache-Treffer") }
    public var usageMethodologyCacheDetail: String {
        t(
            en: "Cache Read ÷ Total Prompt (Warm ≥70%, Partial 10–70%, Cold <10%).",
            zhHans: "缓存读取 ÷ 总提示 Token（高效 ≥70%、部分 10–70%、冷启动 <10%）。",
            zhHant: "快取讀取 ÷ 總提示 Token（高效 ≥70%、部分 10–70%、冷啟動 <10%）。",
            ja: "キャッシュ読込 ÷ 総プロンプト（高効率 ≥70%、一部 10–70%、低 <10%）。",
            de: "Cache-Lesen ÷ Gesamt-Prompt (Warm ≥70%, Teilweise 10–70%, Kalt <10%)."
        )
    }
    public var usageMethodologyPrivacyDetail: String {
        t(
            en: "Read-only local SQLite WAL & JSONL scan. Zero writes to Antigravity files.",
            zhHans: "纯只读扫描本机 Antigravity SQLite WAL 与 JSONL，对宿主目录零写入、零侵入。",
            zhHant: "純唯讀掃描本機 Antigravity SQLite WAL 與 JSONL，對宿主目錄零寫入、零侵入。",
            ja: "ローカルの Antigravity SQLite WAL と JSONL を読み取り専用で集計（書き込みゼロ）。",
            de: "Nur-Lese-Scan lokaler Antigravity-SQLite-WAL- & JSONL-Dateien ohne Schreibzugriff."
        )
    }

    public var usageMetricCost: String { t(en: "Est. Cost", zhHans: "预估费用", zhHant: "預估費用", ja: "推定コスト", de: "Gesch. Kosten") }
    public var usageMetricTokens: String { t(en: "Total Tokens", zhHans: "总 Token", zhHant: "總 Token", ja: "総トークン", de: "Gesamt-Tokens") }
    public var usageMetricCacheHit: String { t(en: "Cache Hit", zhHans: "缓存命中", zhHant: "快取命中", ja: "キャッシュ率", de: "Cache-Quote") }
    public var usageMetricSpeed: String { t(en: "Decode Speed", zhHans: "解码速率", zhHant: "解碼速率", ja: "デコード速度", de: "Decode-Tempo") }
    public var usageRequestsShort: String { t(en: "req", zhHans: "次", zhHant: "次", ja: "件", de: "Anfr.") }
    public var usageUnpricedShort: String { t(en: "unpriced", zhHans: "未计价", zhHant: "未計價", ja: "未計算", de: "ohne Preis") }
    public var usageCacheWarm: String { t(en: "Warm", zhHans: "高效", zhHant: "高效", ja: "高効率", de: "Warm") }
    public var usageCachePartial: String { t(en: "Partial", zhHans: "部分", zhHant: "部分", ja: "一部", de: "Teilw.") }
    public var usageCacheCold: String { t(en: "Cold", zhHans: "冷启动", zhHant: "冷啟動", ja: "低", de: "Kalt") }

    public var usageSectionModels: String { t(en: "Models", zhHans: "模型明细", zhHant: "模型明細", ja: "モデル別", de: "Modelle") }
    public var usageColModel: String { t(en: "Model", zhHans: "模型", zhHant: "模型", ja: "モデル", de: "Modell") }
    public var usageColRequests: String { t(en: "Requests", zhHans: "次数", zhHant: "次數", ja: "回数", de: "Anfr.") }
    public var usageColSpeed: String { t(en: "Speed", zhHans: "速率", zhHant: "速率", ja: "速度", de: "Tempo") }
    public var usageColCache: String { t(en: "Cache", zhHans: "缓存", zhHant: "快取", ja: "キャッシュ", de: "Cache") }
    public var usageColTokens: String { t(en: "Tokens", zhHans: "Tokens", zhHant: "Tokens", ja: "トークン", de: "Tokens") }
    public var usageColCost: String { t(en: "Cost", zhHans: "费用", zhHant: "費用", ja: "コスト", de: "Kosten") }

    public var usageDetailUnitRates: String { t(en: "Unit Rates ($/1M)", zhHans: "单价 ($/1M)", zhHant: "單價 ($/1M)", ja: "単価 ($/1M)", de: "Tarife ($/1M)") }
    public var usageDetailInput: String { t(en: "Input", zhHans: "输入", zhHant: "輸入", ja: "入力", de: "Eingabe") }
    public var usageDetailOutput: String { t(en: "Output", zhHans: "输出", zhHant: "輸出", ja: "出力", de: "Ausgabe") }
    public var usageDetailCacheRead: String { t(en: "Cache Read", zhHans: "缓存读取", zhHant: "快取讀取", ja: "キャッシュ読込", de: "Cache-Lesen") }
    public var usageDetailCacheWrite5m: String { t(en: "Cache Write 5m", zhHans: "缓存写入 5m", zhHant: "快取寫入 5m", ja: "キャッシュ書込 5m", de: "Cache-Schr. 5m") }
    public var usageDetailCacheWrite1h: String { t(en: "Cache Write 1h", zhHans: "缓存写入 1h", zhHant: "快取寫入 1h", ja: "キャッシュ書込 1h", de: "Cache-Schr. 1h") }
    public var usageDetailAboveTier: String { t(en: "Long-Context Tier", zhHans: "长上下文阶梯", zhHant: "長上下文階梯", ja: "長文コンテキスト枠", de: "Langkontext-Stufe") }
    public var usageDetailTelemetry: String { t(en: "Telemetry", zhHans: "遥测详情", zhHant: "遙測詳情", ja: "計測詳細", de: "Telemetrie") }
    public var usageDetailThinking: String { t(en: "Thinking", zhHans: "思考 Token", zhHant: "思考 Token", ja: "思考トークン", de: "Denken") }
    public var usageDetailE2ESpeed: String {
        t(en: "End-to-End (E2E)", zhHans: "端到端速率（含首字）", zhHant: "端到端速率（含首字）", ja: "E2E 速度（初回込）", de: "E2E-Tempo (inkl. TTFT)")
    }
    public var usageDetailSource: String { t(en: "Source", zhHans: "定价来源", zhHant: "定價來源", ja: "ソース", de: "Quelle") }
    public var usageDetailUnpricedHint: String {
        t(
            en: "No verified first-party rate matched this model.",
            zhHans: "暂未匹配到该模型的一方官方费率。",
            zhHant: "暫未符合到該模型的一方官方費率。",
            ja: "このモデルに一致する公式単価が見つかりません。",
            de: "Kein verifizierter Hersteller-Tarif für dieses Modell gefunden."
        )
    }

    public var usageScanning: String { t(en: "Scanning local telemetry…", zhHans: "正在扫描本机遥测…", zhHant: "正在掃描本機遙測…", ja: "ローカル計測をスキャン中…", de: "Lokale Telemetrie wird gescannt…") }
    public var usageEmptyWindow: String { t(en: "No usage records in this window", zhHans: "当前时间范围内暂无用量记录", zhHant: "目前時間範圍內尚無用量記錄", ja: "この期間の使用記録はありません", de: "Keine Nutzungsdaten in diesem Zeitraum") }
    public var usageEmptyInitialTitle: String { t(en: "No local usage records found", zhHans: "暂未发现本地用量记录", zhHant: "暫未發現本機用量記錄", ja: "ローカルの使用記録が見つかりません", de: "Keine lokalen Nutzungsdaten gefunden") }
    public var usageEmptyInitialMessage: String { t(en: "Use Antigravity locally and rescan to inspect token usage and estimated cost.", zhHans: "在本地使用 Antigravity 后点击重新扫描，即可只读统计 Token 与预估费用。", zhHant: "在本機使用 Antigravity 後點擊重新掃描，即可唯讀統計 Token 與預估費用。", ja: "Antigravity を利用した後に再スキャンするとトークン数と推定コストを集計します。", de: "Nutzen Sie Antigravity lokal und scannen Sie erneut, um Tokens und Kosten zu sehen.") }
    public var usageShowAllRange: String { t(en: "View All", zhHans: "查看全部", zhHant: "檢視全部", ja: "全期間を表示", de: "Alle anzeigen") }
    public var usageResetFilter: String { t(en: "Reset Filter", zhHans: "重置筛选", zhHant: "重設篩選", ja: "フィルタをリセット", de: "Filter zurücksetzen") }

    // MARK: - Usage Auto-Refresh Interval & Per-Request Telemetry

    public var usageRefreshIntervalHelp: String {
        t(en: "Auto-refresh interval", zhHans: "自动刷新频率", zhHant: "自動重新整理頻率", ja: "自動更新間隔", de: "Aktualisierungsintervall")
    }

    public func usageRefreshIntervalOptionLabel(_ interval: UsageRefreshInterval) -> String {
        switch interval {
        case .off:
            return t(en: "Manual only (Off)", zhHans: "关闭（仅手动）", zhHant: "關閉（僅手動）", ja: "手動のみ（オフ）", de: "Nur manuell (Aus)")
        case .seconds5:
            return t(en: "Every 5s", zhHans: "每 5 秒", zhHant: "每 5 秒", ja: "5秒ごと", de: "Alle 5 s")
        case .seconds10:
            return t(en: "Every 10s", zhHans: "每 10 秒", zhHant: "每 10 秒", ja: "10秒ごと", de: "Alle 10 s")
        case .seconds30:
            return t(en: "Every 30s", zhHans: "每 30 秒", zhHant: "每 30 秒", ja: "30秒ごと", de: "Alle 30 s")
        case .seconds60:
            return t(en: "Every 60s", zhHans: "每 60 秒", zhHant: "每 60 秒", ja: "60秒ごと", de: "Alle 60 s")
        }
    }

    public var usageTabModels: String { t(en: "Models", zhHans: "按模型", zhHant: "按模型", ja: "モデル別", de: "Modelle") }
    public var usageTabRequests: String { t(en: "Requests", zhHans: "请求明细", zhHant: "請求明細", ja: "リクエスト", de: "Anfragen") }
    public var usageFilterAllModels: String { t(en: "All Models", zhHans: "全部模型", zhHant: "全部模型", ja: "全モデル", de: "Alle Modelle") }
    public var usageFilterTimedOnly: String { t(en: "Timed", zhHans: "仅含速度", zhHant: "僅含速率", ja: "速度あり", de: "Mit Tempo") }
    public var usageFilterTimedOnlyHelp: String {
        t(
            en: "Show only requests with measurable native timing (tok/s)",
            zhHans: "仅显示具备原生计时（可计算速度）的请求",
            zhHant: "僅顯示具備原生計時（可計算速率）的請求",
            ja: "ネイティブ計測（tok/s）のあるリクエストのみ表示",
            de: "Nur Anfragen mit nativem Timing (tok/s) anzeigen"
        )
    }
    public var usageFilterResetModelHelp: String {
        t(en: "Clear model filter", zhHans: "清除模型筛选", zhHant: "清除模型篩選", ja: "モデルフィルタを解除", de: "Modellfilter zurücksetzen")
    }
    public var usageColTimeModel: String { t(en: "Time · Model", zhHans: "时间 · 模型", zhHant: "時間 · 模型", ja: "時刻・モデル", de: "Zeit · Modell") }
    public var usageColSpeedTPS: String { t(en: "Speed tok/s", zhHans: "速度 tok/s", zhHant: "速率 tok/s", ja: "速度 tok/s", de: "Tempo tok/s") }
    public var usageEmptyRequestsFiltered: String {
        t(
            en: "No matching requests for current filters",
            zhHans: "当前筛选条件下暂无匹配的请求记录",
            zhHant: "目前篩選條件下尚無符合的請求記錄",
            ja: "条件に一致するリクエストはありません",
            de: "Keine passenden Anfragen für aktuelle Filter"
        )
    }
    public var usageDrillDownRequestsHelp: String {
        t(en: "Inspect requests for this model", zhHans: "查看该模型的全部请求明细", zhHant: "檢視該模型的全部請求明細", ja: "このモデルのリクエスト明細を表示", de: "Anfragen für dieses Modell anzeigen")
    }

    public var usageSpeedBufferedSuffix: String {
        t(en: "E2E", zhHans: "含首字", zhHant: "含首字", ja: "初回込", de: "E2E")
    }

    public func usageModelSpeedTooltip(isFallback: Bool, sampleCount: Int, total: Int) -> String {
        if isFallback {
            return t(
                en: "All timed turns were server-buffered or stalled; displaying conserved E2E speed (incl. TTFT)",
                zhHans: "该模型在当前窗口内全部请求均被服务端缓冲或卡顿隔离，当前展示含首字的守恒端到端速率（E2E）",
                zhHant: "該模型在目前視窗內全部請求均被伺服器緩衝或卡頓隔離，目前顯示含首字的守恆端到端速率（E2E）",
                ja: "全リクエストが緩衝または停滞のため隔離済み。初回待ち込みの E2E 速度を表示",
                de: "Alle Anfragen wurden als Burst/Stall isoliert; zeige konserviertes E2E-Tempo inkl. TTFT"
            )
        }
        return t(
            en: "Pure weighted decode speed across \(sampleCount)/\(total) unbuffered streaming turns",
            zhHans: "纯净加权解码速率（基于 \(sampleCount)/\(total) 条无缓冲流式请求）",
            zhHant: "純淨加權解碼速率（基於 \(sampleCount)/\(total) 條無緩衝串流請求）",
            ja: "純粋加重デコード速度（\(sampleCount)/\(total) 件の非緩衝ストリームから算出）",
            de: "Reines gewichtetes Decode-Tempo aus \(sampleCount)/\(total) ungepufferten Streams"
        )
    }

    public func usageSpeedExclusionShort(_ reason: UsageSpeedExclusionReason) -> String {
        switch reason {
        case .noNativeTiming:
            return t(en: "No timing", zhHans: "无计时", zhHant: "無計時", ja: "計測なし", de: "Ohne Zeit")
        case .missingTimingComponent:
            return t(en: "Incomplete", zhHans: "计时不全", zhHant: "計時不全", ja: "計測不足", de: "Unvollst.")
        case .tooFewOutputTokens:
            return t(en: "<2 tok", zhHans: "输出<2", zhHant: "輸出<2", ja: "<2 tok", de: "<2 tok")
        case .tooShortStreamingDuration:
            return "<150ms"
        case .implausibleBurstSpike:
            return t(en: "Buffered", zhHans: "整包缓冲", zhHant: "整包緩衝", ja: "緩衝出力", de: "Gepuffert")
        case .stalledDuration:
            return t(en: "Stalled", zhHans: "卡顿/休眠", zhHant: "卡頓/休眠", ja: "停滞/休止", de: "Stockend")
        case .sharedGenerationTiming:
            return t(en: "Shared gen", zhHans: "共享计时", zhHant: "共享計時", ja: "共有計測", de: "Geteilt")
        }
    }

    public func usageSpeedExclusionDetail(_ reason: UsageSpeedExclusionReason, hasE2EFallback: Bool = false) -> String {
        let e2eNote = hasE2EFallback
            ? t(
                en: " — table shows conserved E2E speed",
                zhHans: "；列表展示含首字端到端速率",
                zhHant: "；列表顯示含首字端到端速率",
                ja: "；一覧は初回込 E2E 速度を表示",
                de: " — Tabelle zeigt E2E-Tempo"
            )
            : ""

        switch reason {
        case .noNativeTiming:
            return t(
                en: "— (No native streaming timing recorded)",
                zhHans: "—（该记录不含原生流式计时）",
                zhHant: "—（該記錄不含原生串流計時）",
                ja: "—（ネイティブ計測データなし）",
                de: "— (Kein natives Streaming-Timing vorhanden)"
            )
        case .missingTimingComponent:
            return t(
                en: "— (Incomplete or zero duration component)",
                zhHans: "—（首字或流式耗时字段缺失 / 为 0）",
                zhHant: "—（首字或串流耗時欄位缺失 / 為 0）",
                ja: "—（初回または生成時間が欠損・0ms）",
                de: "— (Unvollständige oder 0ms Zeitmessung)"
            )
        case .tooFewOutputTokens:
            return t(
                en: "Isolated (<2 output tokens; 0 decode intervals\(e2eNote))",
                zhHans: "已隔离（输出 < 2 tok，无解码间隔\(e2eNote)）",
                zhHant: "已隔離（輸出 < 2 tok，無解碼間隔\(e2eNote)）",
                ja: "隔離済み（出力 2 トークン未満\(e2eNote)）",
                de: "Isoliert (<2 Ausgabe-Tokens\(e2eNote))"
            )
        case .tooShortStreamingDuration:
            return t(
                en: "Isolated (Streaming < 150ms single-packet flush\(e2eNote))",
                zhHans: "已隔离（流式窗口 < 150ms 单包刷盘\(e2eNote)）",
                zhHant: "已隔離（串流視窗 < 150ms 單包刷盤\(e2eNote)）",
                ja: "隔離済み（ストリーム 150ms 未満の単一フラッシュ\(e2eNote)）",
                de: "Isoliert (Streaming < 150ms Einzelpaket\(e2eNote))"
            )
        case .implausibleBurstSpike:
            return t(
                en: "Isolated (Server-buffered burst exceeds model envelope\(e2eNote))",
                zhHans: "已隔离（服务端整包缓冲，解码耗时并入首字等待\(e2eNote)）",
                zhHant: "已隔離（伺服器整包緩衝，解碼耗時併入首字等待\(e2eNote)）",
                ja: "隔離済み（サーバー緩衝バースト検出\(e2eNote)）",
                de: "Isoliert (Server-gepufferter Burst über Modell-Hüllkurve\(e2eNote))"
            )
        case .stalledDuration:
            return t(
                en: "Isolated (Network stall or system sleep outlier\(e2eNote))",
                zhHans: "已隔离（网络卡顿或系统休眠异常低速\(e2eNote)）",
                zhHant: "已隔離（網路卡頓或系統休眠異常低速\(e2eNote)）",
                ja: "隔離済み（ネットワーク停滞またはスリープ異常\(e2eNote)）",
                de: "Isoliert (Netzwerk-Stall oder Ruhezustand-Ausreißer\(e2eNote))"
            )
        case .sharedGenerationTiming:
            return t(
                en: "— (Multiple steps share one generation timer; excluded to preserve conservation)",
                zhHans: "—（多步骤共享同一次生成计时，已隔离以防重复计入耗时）",
                zhHant: "—（多步驟共享同一次生成計時，已隔離以防重複計入耗時）",
                ja: "—（複数ステップが同一生成タイマーを共有するため除外）",
                de: "— (Mehrere Schritte teilen einen Timer; zur Konsistenz ausgeschlossen)"
            )
        }
    }

    public var usageSpeedTooltipExactDecode: String {
        t(
            en: "Pure streaming decode speed: (Output − 1) ÷ Streaming Duration",
            zhHans: "纯净流式解码速率：(输出 − 1) ÷ 纯生成耗时",
            zhHant: "純淨串流解碼速率：(輸出 − 1) ÷ 純生成耗時",
            ja: "純粋ストリームデコード速度：(出力 − 1) ÷ 純生成時間",
            de: "Reines Streaming-Decode-Tempo: (Ausgabe − 1) ÷ Streaming-Dauer"
        )
    }

    public func usageSpeedTooltipBufferedE2E(_ reason: UsageSpeedExclusionReason?) -> String {
        if let reason {
            return usageSpeedExclusionDetail(reason, hasE2EFallback: true)
        }
        return t(
            en: "Conserved end-to-end speed including TTFT: Output ÷ Total Duration",
            zhHans: "含首字等待的守恒端到端速率（E2E）：输出 ÷ 请求总耗时",
            zhHant: "含首字等待的守恆端到端速率（E2E）：輸出 ÷ 請求總耗時",
            ja: "初回待ち含む端到端（E2E）速度：出力 ÷ 合計時間",
            de: "Ende-zu-Ende-Tempo inkl. TTFT: Ausgabe ÷ Gesamtdauer"
        )
    }

    public var usageLongContextShort: String { t(en: ">200K tier", zhHans: ">200K 阶梯", zhHant: ">200K 階梯", ja: ">200K 枠", de: ">200K Stufe") }

    public func usageTotalDurationShort(_ duration: String) -> String {
        t(en: "Total \(duration)", zhHans: "总 \(duration)", zhHant: "總 \(duration)", ja: "計 \(duration)", de: "Ges. \(duration)")
    }

    public var usageContextInspectDetail: String { t(en: "Inspect Request Details", zhHans: "查看请求详情", zhHant: "檢視請求詳情", ja: "リクエスト詳細を表示", de: "Anfragedetails anzeigen") }
    public var usageContextCopySummary: String { t(en: "Copy Request Summary", zhHans: "复制请求摘要", zhHant: "複製請求摘要", ja: "リクエスト概要をコピー", de: "Zusammenfassung kopieren") }
    public var usageContextFilterModel: String { t(en: "Filter This Model", zhHans: "仅看此模型", zhHant: "僅看此模型", ja: "このモデルで絞り込む", de: "Nach diesem Modell filtern") }

    public var usageRequestSummaryCopied: String { t(en: "Request summary copied", zhHans: "已复制请求摘要", zhHant: "已複製請求摘要", ja: "リクエスト概要をコピーしました", de: "Anfragezusammenfassung kopiert") }
    public var usageRequestJSONCopied: String { t(en: "Request JSON copied", zhHans: "已复制请求 JSON 摘要", zhHant: "已複製請求 JSON 摘要", ja: "リクエスト JSON をコピーしました", de: "Anfrage-JSON kopiert") }
    public func usageRequestFieldCopied(_ label: String) -> String {
        t(en: "Copied \(label)", zhHans: "已复制\(label)", zhHant: "已複製\(label)", ja: "\(label)をコピーしました", de: "\(label) kopiert")
    }

    public var usageDetailSectionBasic: String { t(en: "Basic Info", zhHans: "基本信息", zhHant: "基本資訊", ja: "基本情報", de: "Basisdaten") }
    public var usageDetailSectionPerformance: String { t(en: "Performance & Throughput", zhHans: "性能与吞吐（Token 速度）", zhHant: "效能與吞吐（Token 速率）", ja: "パフォーマンス・速度", de: "Leistung & Durchsatz") }
    public var usageDetailSectionTokens: String { t(en: "Token Breakdown", zhHans: "Token 用量明细", zhHant: "Token 用量明細", ja: "トークン内訳", de: "Token-Aufschlüsselung") }
    public var usageDetailSectionCost: String { t(en: "Cost Breakdown (USD)", zhHans: "单次费用拆解 (USD)", zhHant: "單次費用拆解 (USD)", ja: "コスト内訳 (USD)", de: "Kostenaufschlüsselung (USD)") }

    public var usageDetailTimestamp: String { t(en: "Timestamp", zhHans: "请求时间", zhHant: "請求時間", ja: "時刻", de: "Zeitstempel") }
    public var usageDetailRawModelID: String { t(en: "Raw Model ID", zhHans: "原始模型 ID", zhHant: "原始模型 ID", ja: "生モデル ID", de: "Roh-Modell-ID") }
    public var usageDetailConversationStep: String { t(en: "Session / Step", zhHans: "会话 / 步骤", zhHant: "會話 / 步驟", ja: "セッション / ステップ", de: "Sitzung / Schritt") }
    public var usageDetailResponseID: String { "Response ID" }
    public var usageDetailTelemetrySource: String { t(en: "Data Source", zhHans: "采集来源", zhHant: "採集來源", ja: "データソース", de: "Datenquelle") }
    public var usageDetailSourceSQLite: String { t(en: "SQLite WAL · Native Timing", zhHans: "SQLite WAL · 原生流式计时", zhHant: "SQLite WAL · 原生串流計時", ja: "SQLite WAL・ネイティブ計測", de: "SQLite WAL · Natives Timing") }
    public var usageDetailSourceJSONL: String { t(en: "JSONL Transcript · No Timing", zhHans: "JSONL 会话日志 · 无流式计时", zhHant: "JSONL 會話日誌 · 無串流計時", ja: "JSONL ログ・計測なし", de: "JSONL-Protokoll · Kein Timing") }
    public var usageDetailStreamingDuration: String { t(en: "Streaming Duration", zhHans: "纯生成耗时", zhHant: "純生成耗時", ja: "生成時間", de: "Streaming-Dauer") }
    public var usageDetailTotalDuration: String { t(en: "Total Duration", zhHans: "请求总耗时", zhHant: "請求總耗時", ja: "合計時間", de: "Gesamtdauer") }
    public var usageDetailFreshInput: String { t(en: "Fresh Input", zhHans: "新增输入", zhHant: "新增輸入", ja: "新規入力", de: "Neue Eingabe") }
    public var usageDetailTotalTokens: String { t(en: "Total Tokens", zhHans: "总 Token 合计", zhHant: "總 Token 合計", ja: "合計トークン", de: "Tokens gesamt") }
    public var usageDetailPricingTier: String { t(en: "Pricing Tier", zhHans: "计费阶梯", zhHant: "計費階梯", ja: "価格帯", de: "Tarifstufe") }
    public var usageDetailTierStandard: String { t(en: "Standard (≤200K)", zhHans: "标准阶梯（≤200K）", zhHant: "標準階梯（≤200K）", ja: "標準（≤200K）", de: "Standard (≤200K)") }
    public var usageDetailTierLongContext: String { t(en: "Long Context (>200K)", zhHans: ">200K 长上下文阶梯", zhHant: ">200K 長上下文階梯", ja: "長文コンテキスト（>200K）", de: "Langkontext (>200K)") }
    public var usageDetailTotalCost: String { t(en: "Request Total", zhHans: "本次请求合计", zhHant: "本次請求合計", ja: "リクエスト合計", de: "Anfrage gesamt") }
    public var usageDetailCopyJSON: String { t(en: "Copy JSON", zhHans: "复制 JSON 摘要", zhHant: "複製 JSON 摘要", ja: "JSON をコピー", de: "JSON kopieren") }
    public func usageDetailCopyFieldHelp(_ label: String) -> String {
        t(en: "Copy \(label)", zhHans: "复制\(label)", zhHant: "複製\(label)", ja: "\(label)をコピー", de: "\(label) kopieren")
    }

    // MARK: - CC Switch-Aligned Usage Dashboard Strings

    public func usageRangePresetLabel(_ preset: UsageRangePreset) -> String {
        switch preset {
        case .today:
            return t(en: "Today", zhHans: "当天", zhHant: "當天", ja: "今日", de: "Heute")
        case .last24h:
            return "24H"
        case .days7:
            return t(en: "7D", zhHans: "7天", zhHant: "7天", ja: "7日", de: "7T")
        case .days14:
            return t(en: "14D", zhHans: "14天", zhHant: "14天", ja: "14日", de: "14T")
        case .days30:
            return t(en: "30D", zhHans: "30天", zhHant: "30天", ja: "30日", de: "30T")
        case .all:
            return t(en: "All", zhHans: "全部", zhHant: "全部", ja: "全期間", de: "Alle")
        }
    }

    public var usageHeroTotalCostTitle: String { t(en: "Total Cost", zhHans: "总成本", zhHant: "總成本", ja: "総コスト", de: "Gesamtkosten") }
    public var usageHeroTotalRequestsTitle: String { t(en: "Total Requests", zhHans: "总请求数", zhHant: "總請求數", ja: "総リクエスト", de: "Anfragen gesamt") }
    public var usageHeroRealTokensTitle: String { t(en: "Real Tokens", zhHans: "真实消耗 Tokens", zhHant: "真實消耗 Tokens", ja: "実質消費トークン", de: "Reale Tokens") }
    public var usageHeroCacheHitRateTitle: String { t(en: "Cache Hit Rate", zhHans: "缓存命中率", zhHant: "快取命中率", ja: "キャッシュ命中率", de: "Cache-Trefferrate") }

    public var usageHeroRealTokensTooltip: String {
        t(
            en: "Total tokens processed by the model = Fresh Input + Output + Cache Write + Cache Read.",
            zhHans: "模型实际处理的总 Token 数 = 新增输入 + 输出 + 缓存写入 + 缓存命中。",
            zhHant: "模型實際處理的總 Token 數 = 新增輸入 + 輸出 + 快取寫入 + 快取命中。",
            ja: "モデルが処理した合計トークン = 新規入力 + 出力 + キャッシュ書込 + キャッシュ読取。",
            de: "Vom Modell verarbeitete Tokens gesamt = Neue Eingabe + Ausgabe + Cache-Schreiben + Cache-Lesen."
        )
    }

    public var usageHeroCacheHitRateTooltip: String {
        t(
            en: "Cache Hit Rate = Cache Read / (Fresh Input + Cache Write + Cache Read).",
            zhHans: "缓存命中率 = 缓存命中 ÷（新增输入 + 缓存写入 + 缓存命中）。",
            zhHant: "快取命中率 = 快取命中 ÷（新增輸入 + 快取寫入 + 快取命中）。",
            ja: "キャッシュ命中率 = キャッシュ読取 ÷（新規入力 + キャッシュ書込 + キャッシュ読取）。",
            de: "Cache-Trefferrate = Cache-Lesen ÷ (Neue Eingabe + Cache-Schreiben + Cache-Lesen)."
        )
    }

    public var usageTokenBreakdownFreshInput: String { t(en: "Fresh Input", zhHans: "新增输入", zhHant: "新增輸入", ja: "新規入力", de: "Neue Eingabe") }
    public var usageTokenBreakdownOutput: String { t(en: "Output", zhHans: "输出", zhHant: "輸出", ja: "出力", de: "Ausgabe") }
    public var usageTokenBreakdownCacheWrite: String { t(en: "Cache Write", zhHans: "缓存写入", zhHant: "快取寫入", ja: "キャッシュ書込", de: "Cache-Schreiben") }
    public var usageTokenBreakdownCacheRead: String { t(en: "Cache Hit", zhHans: "缓存命中", zhHant: "快取命中", ja: "キャッシュ命中", de: "Cache-Treffer") }
    public var usageTokenBreakdownExpandHelp: String { t(en: "Toggle token breakdown", zhHans: "展开或收起 Token 拆解", zhHant: "展開或收合 Token 拆解", ja: "トークン内訳の切替", de: "Token-Aufschlüsselung umschalten") }

    public var usageTrendHourlyLabel: String { t(en: "Hourly", zhHans: "按小时", zhHant: "按小時", ja: "時間別", de: "Stündlich") }
    public var usageTrendDailyLabel: String { t(en: "Daily", zhHans: "按天", zhHant: "按天", ja: "日別", de: "Täglich") }
    public var usageTrendStyleBar: String { t(en: "Bar", zhHans: "柱状图", zhHant: "長條圖", ja: "棒グラフ", de: "Balken") }
    public var usageTrendStyleArea: String { t(en: "Area", zhHans: "面积图", zhHant: "面積圖", ja: "面グラフ", de: "Fläche") }
    public var usageTrendEmptyLabel: String { t(en: "No activity in this range", zhHans: "该时间范围内暂无趋势数据", zhHant: "該時間範圍內暫無趨勢資料", ja: "この期間のデータはありません", de: "Keine Aktivität in diesem Zeitraum") }

    public var usageTabRequestLogsTitle: String { t(en: "Request Logs", zhHans: "请求日志", zhHant: "請求日誌", ja: "リクエストログ", de: "Anfrageprotokoll") }
    public var usageTabModelsShortTitle: String { t(en: "Models", zhHans: "模型", zhHant: "模型", ja: "モデル", de: "Modelle") }
    public var usageColFirstTokenShort: String { t(en: "First Token", zhHans: "首字", zhHant: "首字", ja: "初回トークン", de: "Erstes Token") }
    public var usageColTotalDurationShort: String { t(en: "Total Time", zhHans: "总耗时", zhHant: "總耗時", ja: "合計時間", de: "Gesamtzeit") }
    public var usageColHitRateShort: String { t(en: "Hit Rate", zhHans: "命中率", zhHant: "命中率", ja: "命中率", de: "Trefferrate") }
    public var usageColSpeedShort: String { t(en: "Speed", zhHans: "速度", zhHant: "速度", ja: "速度", de: "Tempo") }
    public var usageCompactColInputOutput: String { t(en: "In / Out", zhHans: "输入 / 输出", zhHant: "輸入 / 輸出", ja: "入力 / 出力", de: "Ein / Aus") }
    public func usageCompactFirstTokenShort(_ duration: String) -> String {
        t(en: "TTFT \(duration)", zhHans: "首字 \(duration)", zhHant: "首字 \(duration)", ja: "初回 \(duration)", de: "TTFT \(duration)")
    }
    public func usageCompactTotalTokensShort(_ tokens: String) -> String {
        t(en: "Total \(tokens)", zhHans: "共 \(tokens)", zhHant: "共 \(tokens)", ja: "計 \(tokens)", de: "Ges. \(tokens)")
    }
    public var usageColumnsMenuLabel: String { t(en: "Columns", zhHans: "列", zhHant: "欄位", ja: "列", de: "Spalten") }
    public var usageColumnsMenuTitle: String { t(en: "Visible Columns", zhHans: "显示的列", zhHant: "顯示的欄位", ja: "表示する列", de: "Sichtbare Spalten") }
    public var usageColumnsResetLabel: String { t(en: "Reset Columns", zhHans: "恢复默认列", zhHant: "還原預設欄位", ja: "既定に戻す", de: "Standardspalten") }
    public var usageOverviewExpandTrend: String { t(en: "Trend Chart", zhHans: "展开趋势图", zhHant: "展開趨勢圖", ja: "トレンドを表示", de: "Trend anzeigen") }
    public var usageOverviewCollapseTrend: String { t(en: "Hide Trend", zhHans: "收起趋势图", zhHant: "收合趨勢圖", ja: "トレンドを隠す", de: "Trend ausblenden") }
    public var usageEstimatedSpeedLabel: String { t(en: "End-to-End Speed (E2E)", zhHans: "端到端速率（含首字 · E2E）", zhHant: "端到端速率（含首字 · E2E）", ja: "E2E 速度（初回込）", de: "E2E-Tempo (inkl. TTFT)") }

    public var usageSyncedJustNow: String { t(en: "Synced just now", zhHans: "刚刚同步", zhHant: "剛剛同步", ja: "たった今同期", de: "Gerade synchronisiert") }
    public func usageSyncedMinutesAgo(_ minutes: Int) -> String {
        t(en: "Synced \(minutes)m ago", zhHans: "\(minutes) 分钟前同步", zhHant: "\(minutes) 分鐘前同步", ja: "\(minutes)分前に同期", de: "Vor \(minutes) Min. synchronisiert")
    }
    public func usageSyncedHoursAgo(_ hours: Int) -> String {
        t(en: "Synced \(hours)h ago", zhHans: "\(hours) 小时前同步", zhHant: "\(hours) 小時前同步", ja: "\(hours)時間前に同期", de: "Vor \(hours) Std. synchronisiert")
    }
    public func usageSyncedDaysAgo(_ days: Int) -> String {
        t(en: "Synced \(days)d ago", zhHans: "\(days) 天前同步", zhHant: "\(days) 天前同步", ja: "\(days)日前に同期", de: "Vor \(days) T. synchronisiert")
    }

    public func usageRequestColumnLabel(_ column: UsageRequestColumnID) -> String {
        switch column {
        case .time:
            return t(en: "Time", zhHans: "时间", zhHant: "時間", ja: "時刻", de: "Zeit")
        case .model:
            return usageColModel
        case .cost:
            return t(en: "Cost", zhHans: "成本", zhHant: "成本", ja: "コスト", de: "Kosten")
        case .freshInput:
            return usageTokenBreakdownFreshInput
        case .output:
            return usageTokenBreakdownOutput
        case .cacheRead:
            return usageTokenBreakdownCacheRead
        case .cacheWrite:
            return usageTokenBreakdownCacheWrite
        case .hitRate:
            return usageColHitRateShort
        case .speed:
            return usageColSpeedShort
        case .firstToken:
            return usageColFirstTokenShort
        case .duration:
            return usageColTotalDurationShort
        }
    }

    public func usageRecordCountFooter(_ shown: Int, total: Int) -> String {
        if shown == total {
            return t(
                en: "\(shown) records",
                zhHans: "共 \(shown) 条记录",
                zhHant: "共 \(shown) 筆記錄",
                ja: "全 \(shown) 件",
                de: "\(shown) Einträge"
            )
        }
        return t(
            en: "Showing \(shown) of \(total) records",
            zhHans: "显示 \(shown) / 共 \(total) 条记录",
            zhHant: "顯示 \(shown) / 共 \(total) 筆記錄",
            ja: "\(shown) / \(total) 件を表示",
            de: "\(shown) von \(total) Einträgen"
        )
    }

    // MARK: - Usage P1 Spatial Analytics Strings (FinOps, Scatter, Sessions, Attribution)

    public var usageTabOverviewTitle: String {
        t(en: "Overview", zhHans: "概览", zhHant: "概覽", ja: "概要", de: "Übersicht")
    }
    public var usageTabSessionsTitle: String {
        t(en: "Sessions", zhHans: "会话", zhHant: "會話", ja: "セッション", de: "Sitzungen")
    }
    public var usageTabRequestsShortTitle: String {
        t(en: "Requests", zhHans: "请求", zhHant: "請求", ja: "リクエスト", de: "Anfragen")
    }

    public var usageFinOpsCacheNetSavings: String {
        t(en: "Cache Net Savings", zhHans: "缓存净省", zhHant: "快取淨省", ja: "キャッシュ純節約", de: "Cache-Nettoersparnis")
    }
    public var usageFinOpsCacheNetLoss: String {
        t(en: "Cache Net Loss", zhHans: "缓存净亏", zhHant: "快取淨虧", ja: "キャッシュ純損失", de: "Cache-Nettoverlust")
    }
    public var usageFinOpsLongContextSurcharge: String {
        t(en: "Long-Context Surcharge", zhHans: "长上下文附加", zhHant: "長上下文附加", ja: "長文追加コスト", de: "Langkontext-Aufschlag")
    }
    public func usageFinOpsLongContextShare(_ pct: String) -> String {
        t(en: "\(pct) reqs", zhHans: "\(pct) 请求", zhHant: "\(pct) 請求", ja: "\(pct) 件", de: "\(pct) Anfr.")
    }
    public var usageFinOpsThinkingShare: String {
        t(en: "Thinking / Output", zhHans: "思考占输出", zhHant: "思考佔輸出", ja: "思考比率", de: "Denkanteil")
    }
    public var usageFinOpsThinkingUnreportedHelp: String {
        t(
            en: "Models in this range did not report thinking tokens.",
            zhHans: "所选时段模型未上报思考 token",
            zhHant: "所選時段模型未上報思考 token",
            ja: "この期間のモデルは思考トークンを報告していません",
            de: "Modelle in diesem Zeitraum haben keine Thinking-Tokens gemeldet."
        )
    }
    public func usageFinOpsCacheBreakdownHelp(baseline: String, actual: String, fresh: String, read: String, write: String) -> String {
        t(
            en: "Uncached prompt baseline \(baseline) vs actual prompt \(actual) (Fresh \(fresh) + Read \(read) + Write \(write)).",
            zhHans: "无缓存基线输入 \(baseline) vs 实际输入 \(actual)（新增 \(fresh) + 命中 \(read) + 写入 \(write)）。",
            zhHant: "無快取基線輸入 \(baseline) vs 實際輸入 \(actual)（新增 \(fresh) + 命中 \(read) + 寫入 \(write)）。",
            ja: "基準入力 \(baseline) 対 実際入力 \(actual)（新規 \(fresh) + 読取 \(read) + 書込 \(write)）。",
            de: "Ungecachte Basis \(baseline) vs. tatsächlicher Prompt \(actual) (Neu \(fresh) + Lesen \(read) + Schreiben \(write))."
        )
    }
    public func usageFinOpsLongContextActionHelp(count: Int, surcharge: String) -> String {
        t(
            en: "\(count) requests exceeded 200K tiered pricing, adding \(surcharge) extra cost. Compacting context ≤200K avoids this surcharge.",
            zhHans: "共 \(count) 次请求触发 >200K 阶梯价，额外产生 \(surcharge) 附加费用；压缩单次上下文至 ≤200K 可避免加价。",
            zhHant: "共 \(count) 次請求觸發 >200K 階梯價，額外產生 \(surcharge) 附加費用；壓縮單次上下文至 ≤200K 可避免加價。",
            ja: "\(count) 件のリクエストが >200K 段階料金となり \(surcharge) の追加コストが発生しました。≤200K に圧縮すると回避できます。",
            de: "\(count) Anfragen über 200K verursachten \(surcharge) Aufschlag. Kontext ≤200K halten vermeidet diesen Zuschlag."
        )
    }
    public func usageFinOpsThinkingReportedHelp(thinking: String, output: String) -> String {
        t(
            en: "Thinking \(thinking) of \(output) total billed output tokens.",
            zhHans: "思考 \(thinking) / 总计费输出 \(output) tokens（已含在输出中，不重复计费）。",
            zhHant: "思考 \(thinking) / 總計費輸出 \(output) tokens（已含在輸出中，不重複計費）。",
            ja: "思考 \(thinking) / 課金出力合計 \(output) トークン。",
            de: "Thinking \(thinking) von \(output) abgerechneten Output-Tokens."
        )
    }
    public var usageFinOpsHelpTitle: String {
        t(en: "FinOps Ledger Formulas", zhHans: "FinOps 账本计算口径", zhHant: "FinOps 帳本計算口徑", ja: "FinOps 計算式", de: "FinOps-Berechnungsformeln")
    }
    public var usageFinOpsHelpCacheFormula: String {
        t(
            en: "Baseline uncached prompt cost minus actual prompt cost (including cache write surcharge). Can be negative when cold writes outweigh reads.",
            zhHans: "无缓存基线输入成本减去实际输入成本（含缓存写入溢价）；若冷写入多于命中读取，净省可能为负（缓存净亏）。",
            zhHant: "無快取基線輸入成本減去實際輸入成本（含快取寫入溢價）；若冷寫入多於命中讀取，淨省可能為負。",
            ja: "キャッシュ無し基準入力コスト − 実際入力コスト（書込割増含む）。書込超過時は負値になります。",
            de: "Ungecachte Prompt-Basiskosten minus tatsächliche Prompt-Kosten inkl. Cache-Schreibkosten (kann negativ sein)."
        )
    }
    public var usageFinOpsHelpLongContextFormula: String {
        t(
            en: "Extra USD incurred by >200K tiered rates above standard ≤200K rates across all long-context turns.",
            zhHans: "超过 200K 上下文阶梯费率相比标准 ≤200K 费率多产生的附加费用。",
            zhHant: "超過 200K 上下文階梯費率相比標準 ≤200K 費率多產生的附加費用。",
            ja: "200K 超の段階料金と標準 ≤200K 料金との差額合計。",
            de: "Zusatzkosten durch >200K-Tarifstufen gegenüber dem Standardtarif (≤200K)."
        )
    }
    public var usageFinOpsHelpThinkingFormula: String {
        t(
            en: "Thinking tokens divided by total billed output tokens (output already includes thinking tokens).",
            zhHans: "思考 token 占总计费输出 token 的比例（输出已包含思考 token，不重复计费）。",
            zhHant: "思考 token 佔總計費輸出 token 的比例（輸出已包含思考 token，不重複計費）。",
            ja: "思考トークン ÷ 課金出力トークン合計（出力に思考トークンを含みます）。",
            de: "Thinking-Tokens geteilt durch abgerechnete Output-Tokens (Output enthält Thinking bereits)."
        )
    }

    public var usageSectionUsageVsCost: String {
        t(en: "Usage × Cost", zhHans: "用量 × 成本", zhHant: "用量 × 成本", ja: "使用量 × コスト", de: "Nutzung × Kosten")
    }
    public var usageScatterIdlePrompt: String {
        t(en: "Hover to inspect · Click to open details", zhHans: "悬停查看 · 点击打开详情", zhHant: "懸停檢視 · 點擊開啟詳情", ja: "ホバーで確認・クリックで詳細を開く", de: "Zum Prüfen bewegen · Klick für Details")
    }
    public var usageScatterGranularitySessions: String {
        t(en: "Sessions", zhHans: "会话", zhHant: "會話", ja: "セッション", de: "Sitzungen")
    }
    public var usageScatterGranularityRequests: String {
        t(en: "Requests", zhHans: "请求", zhHant: "請求", ja: "リクエスト", de: "Anfragen")
    }
    public var usageScatterHelpTitle: String {
        t(en: "Scatter Encoding", zhHans: "散点编码说明", zhHant: "散點編碼說明", ja: "散布図の見方", de: "Streudiagramm-Codierung")
    }
    public var usageScatterHelpDetail: String {
        t(
            en: "Log–log axes (Total Tokens × USD). Session dot area scales with request count; diagonal iso-cost lines mark $/1M tokens (cheaper toward bottom-right, pricier toward top-left).",
            zhHans: "双对数坐标（总 Token × 成本 USD）。会话点面积编码请求数；斜对角参考线为等单价线（$/1M），右下更便宜、左上更贵。",
            zhHant: "雙對數座標（總 Token × 成本 USD）。會話點面積編碼請求數；斜對角參考線為等單價線（$/1M），右下更便宜、左上更貴。",
            ja: "両対数軸（総トークン × USD）。セッション点の面積はリクエスト数を表し、対角線は等単価線（$/1M）です。",
            de: "Log-Log-Achsen (Tokens × USD). Punktfläche entspricht Anfragen; Diagonalen markieren $/1M (günstiger unten rechts)."
        )
    }
    public var usageScatterLegendLongContext: String {
        t(en: ">200K tier", zhHans: ">200K 档位", zhHant: ">200K 檔位", ja: ">200K 枠", de: ">200K Stufe")
    }
    public var usageScatterLegendOtherOutlier: String {
        t(en: "Cache miss / low yield", zhHans: "缓存未命中 / 低产出", zhHant: "快取未命中 / 低產出", ja: "キャッシュ未命中 / 低効率", de: "Cache-Miss / Niedrigeffizienz")
    }
    public func usageScatterTruncatedFootnote(shown: String, total: String) -> String {
        t(
            en: "Showing \(shown) / \(total) requests · all outliers included",
            zhHans: "显示 \(shown) / \(total) 个请求 · 异常点已全部包含",
            zhHant: "顯示 \(shown) / \(total) 個請求 · 異常點已全部包含",
            ja: "\(shown) / \(total) 件を表示・異常値はすべて含む",
            de: "\(shown) / \(total) Anfragen gezeigt · alle Ausreißer enthalten"
        )
    }
    public func usageScatterUnpricedOmitted(_ count: Int) -> String {
        t(
            en: "\(count) unpriced omitted",
            zhHans: "\(count) 个未定价点未显示",
            zhHant: "\(count) 個未定價點未顯示",
            ja: "未価格 \(count) 件を除外",
            de: "\(count) ohne Preis ausgeblendet"
        )
    }
    public var usageScatterEmptyNoData: String {
        t(en: "No activity in this range", zhHans: "所选时段暂无用量数据", zhHant: "所選時段暫無用量資料", ja: "この期間のデータはありません", de: "Keine Aktivität in diesem Zeitraum")
    }
    public var usageScatterEmptyUnpriced: String {
        t(en: "No priced data to plot", zhHans: "所选时段暂无已定价数据", zhHant: "所選時段暫無已定價資料", ja: "価格付きの表示データがありません", de: "Keine bepreisten Daten für Diagramm")
    }
    public var usageScatterEmptyUnpricedMessage: String {
        t(
            en: "Pricing rates are unavailable for these turns, so cost coordinates cannot be plotted.",
            zhHans: "当前记录缺少模型定价，无法计算成本坐标。",
            zhHant: "目前記錄缺少模型定價，無法計算成本座標。",
            ja: "モデル単価が見つからないためコスト座標を描画できません。",
            de: "Für diese Einträge fehlen Modellpreise, daher fehlen Kostenkoordinaten."
        )
    }
    public func usageScatterCacheShort(_ pct: String) -> String {
        t(en: "Cache \(pct)", zhHans: "缓存 \(pct)", zhHant: "快取 \(pct)", ja: "キャッシュ \(pct)", de: "Cache \(pct)")
    }
    public func usageScatterOutlierReason(_ reason: UsageScatterOutlierReason) -> String {
        switch reason {
        case .longContextSurcharge:
            return t(en: ">200K long context", zhHans: ">200K 长上下文", zhHant: ">200K 長上下文", ja: ">200K 長文", de: ">200K Langkontext")
        case .lowCacheEfficiency:
            return t(en: "Low cache hit", zhHans: "缓存命中偏低", zhHant: "快取命中偏低", ja: "キャッシュ低命中", de: "Niedrige Cache-Rate")
        case .highBlendedRate:
            return t(en: "High $/1M rate", zhHans: "单价偏高", zhHant: "單價偏高", ja: "単価高騰", de: "Hoher $/1M-Preis")
        case .highAbsoluteCost:
            return t(en: "High total cost", zhHans: "高总成本", zhHant: "高總成本", ja: "高総コスト", de: "Hohe Gesamtkosten")
        }
    }
    public func usageScatterAccessibilitySummary(count: Int, outlierCount: Int) -> String {
        t(
            en: "Usage versus cost log-log scatter plot with \(count) points and \(outlierCount) outliers.",
            zhHans: "用量与成本双对数散点图，共 \(count) 个数据点，其中 \(outlierCount) 个异常点。",
            zhHant: "用量與成本雙對數散點圖，共 \(count) 個資料點，其中 \(outlierCount) 個異常點。",
            ja: "使用量とコストの両対数散布図（\(count) 点、異常値 \(outlierCount) 点）。",
            de: "Log-Log-Streudiagramm Nutzung gegen Kosten mit \(count) Punkten und \(outlierCount) Ausreißern."
        )
    }

    public var usageSectionAttribution: String {
        t(en: "Attribution", zhHans: "归属", zhHant: "歸屬", ja: "帰属", de: "Zuordnung")
    }
    public var usageAttributionLensWorkspaces: String {
        t(en: "Projects", zhHans: "项目", zhHant: "專案", ja: "プロジェクト", de: "Projekte")
    }
    public var usageAttributionLensModels: String {
        t(en: "Models", zhHans: "模型", zhHant: "模型", ja: "モデル", de: "Modelle")
    }
    public var usageColWorkspace: String {
        t(en: "Project", zhHans: "项目", zhHant: "專案", ja: "プロジェクト", de: "Projekt")
    }
    public var usageColSessions: String {
        t(en: "Sessions", zhHans: "会话", zhHant: "會話", ja: "セッション", de: "Sitzungen")
    }
    public var usageColShare: String {
        t(en: "Share", zhHans: "占比", zhHant: "佔比", ja: "構成比", de: "Anteil")
    }
    public var usageColCacheNetSavings: String {
        t(en: "Cache Net", zhHans: "缓存净省", zhHant: "快取淨省", ja: "キャッシュ純節約", de: "Cache-Netto")
    }
    public var usageWorkspaceUnassigned: String {
        t(en: "Unassigned", zhHans: "未归属", zhHant: "未歸屬", ja: "未割当", de: "Nicht zugeordnet")
    }
    public var usageWorkspaceDrillDownHelp: String {
        t(en: "Filter sessions by this project", zhHans: "切到会话并按此项目筛选", zhHant: "切到會話並按此專案篩選", ja: "このプロジェクトでセッションを絞り込む", de: "Sitzungen nach diesem Projekt filtern")
    }
    public var usageWorkspaceFilterClearHelp: String {
        t(en: "Clear project filter", zhHans: "清除项目筛选", zhHant: "清除專案篩選", ja: "プロジェクトフィルタを解除", de: "Projektfilter zurücksetzen")
    }
    public var usageEmptyWorkspaces: String {
        t(en: "No project attribution in this range", zhHans: "所选时段暂无项目归属数据", zhHant: "所選時段暫無專案歸屬資料", ja: "この期間のプロジェクト帰属はありません", de: "Keine Projektzuordnung in diesem Zeitraum")
    }

    public func usageSessionsSummary(sessions: String, subagentCostPct: String, medianAmp: String) -> String {
        t(
            en: "\(sessions) sessions · Subagents \(subagentCostPct) of cost · Median amp. \(medianAmp)",
            zhHans: "\(sessions) 个会话 · 子代理占成本 \(subagentCostPct) · 放大中位 \(medianAmp)",
            zhHant: "\(sessions) 個會話 · 子代理佔成本 \(subagentCostPct) · 放大中位 \(medianAmp)",
            ja: "\(sessions) セッション・サブエージェント比 \(subagentCostPct)・増幅中央値 \(medianAmp)",
            de: "\(sessions) Sitzungen · Subagenten \(subagentCostPct) Kosten · Median-Verst. \(medianAmp)"
        )
    }
    public func usageSessionsSummaryNoSubagents(sessions: String) -> String {
        t(
            en: "\(sessions) sessions · No subagent delegation",
            zhHans: "\(sessions) 个会话 · 暂无子代理归并",
            zhHant: "\(sessions) 個會話 · 暫無子代理歸併",
            ja: "\(sessions) セッション・サブエージェント委譲なし",
            de: "\(sessions) Sitzungen · Keine Subagenten"
        )
    }
    public var usageSessionsMetadataUnavailable: String {
        t(
            en: "Session metadata unavailable · Subagent rollup disabled",
            zhHans: "未读取到会话元数据 · 子代理归并不可用",
            zhHant: "未讀取到會話中繼資料 · 子代理歸併不可用",
            ja: "セッションメタデータ未取得・サブエージェント集約不可",
            de: "Sitzungsmetadaten nicht verfügbar · Subagenten-Rollup deaktiviert"
        )
    }
    public var usageSessionSortMenuLabel: String {
        t(en: "Sort", zhHans: "排序", zhHant: "排序", ja: "並び替え", de: "Sortieren")
    }
    public func usageSessionSortOption(_ key: UsageSessionSortKey) -> String {
        switch key {
        case .costDescending:
            return t(en: "By Cost", zhHans: "按成本", zhHant: "按成本", ja: "コスト順", de: "Nach Kosten")
        case .recentDescending:
            return t(en: "Most Recent", zhHans: "按最近活跃", zhHant: "按最近活躍", ja: "最新順", de: "Neueste")
        case .amplificationDescending:
            return t(en: "By Amplification", zhHans: "按放大倍数", zhHant: "按放大倍數", ja: "増幅率順", de: "Nach Verstärkung")
        case .tokensDescending:
            return t(en: "By Tokens", zhHans: "按 Tokens", zhHant: "按 Tokens", ja: "トークン順", de: "Nach Tokens")
        }
    }
    public var usageColAmplification: String {
        t(en: "Amp.", zhHans: "放大", zhHant: "放大", ja: "増幅", de: "Verst.")
    }
    public func usageSessionSubagentCount(_ count: Int) -> String {
        t(en: "\(count) subagents", zhHans: "\(count) 个子代理", zhHant: "\(count) 個子代理", ja: "サブエージェント \(count)", de: "\(count) Subagenten")
    }
    public func usageSessionLongContextHelp(_ count: Int) -> String {
        t(en: "Includes \(count) >200K requests", zhHans: "含 \(count) 次 >200K 请求", zhHant: "含 \(count) 次 >200K 請求", ja: ">200K リクエスト \(count) 件を含む", de: "Enthält \(count) >200K-Anfragen")
    }
    public var usageSessionExpandHelp: String {
        t(en: "Expand or collapse subagents", zhHans: "展开或收起子代理", zhHant: "展開或收合子代理", ja: "サブエージェントを展開/折畳", de: "Subagenten ein-/ausklappen")
    }
    public func usageSessionViewAllSubagents(_ count: Int) -> String {
        t(en: "View all \(count) subagents ›", zhHans: "查看全部 \(count) 个子代理 ›", zhHant: "檢視全部 \(count) 個子代理 ›", ja: "全 \(count) 件のサブエージェントを表示 ›", de: "Alle \(count) Subagenten anzeigen ›")
    }
    public var usageSessionsEmptyFiltered: String {
        t(en: "No sessions for this project in range", zhHans: "该项目在此时间范围内暂无会话", zhHant: "該專案在此時間範圍內暫無會話", ja: "この期間に該当プロジェクトのセッションはありません", de: "Keine Sitzungen für dieses Projekt im Zeitraum")
    }

    public var usageRelativeJustNow: String {
        t(en: "Just now", zhHans: "刚刚", zhHant: "剛剛", ja: "たった今", de: "Gerade eben")
    }
    public func usageRelativeMinutesAgo(_ minutes: Int) -> String {
        t(en: "\(minutes)m ago", zhHans: "\(minutes) 分钟前", zhHant: "\(minutes) 分鐘前", ja: "\(minutes) 分前", de: "vor \(minutes) Min.")
    }
    public func usageRelativeHoursAgo(_ hours: Int) -> String {
        t(en: "\(hours)h ago", zhHans: "\(hours) 小时前", zhHant: "\(hours) 小時前", ja: "\(hours) 時間前", de: "vor \(hours) Std.")
    }
    public func usageRelativeDaysAgo(_ days: Int) -> String {
        t(en: "\(days)d ago", zhHans: "\(days) 天前", zhHant: "\(days) 天前", ja: "\(days) 日前", de: "vor \(days) T.")
    }

    public var usageSessionSheetTotalCost: String {
        t(en: "Total Cost", zhHans: "总成本", zhHant: "總成本", ja: "総コスト", de: "Gesamtkosten")
    }
    public var usageSessionSheetRootCost: String {
        t(en: "Root Session", zhHans: "主会话", zhHant: "主會話", ja: "親セッション", de: "Hauptsitzung")
    }
    public var usageSessionSheetSubagentCost: String {
        t(en: "Subagents", zhHans: "子代理", zhHant: "子代理", ja: "サブエージェント", de: "Subagenten")
    }
    public var usageSessionSheetAmplification: String {
        t(en: "Amplification", zhHans: "放大", zhHant: "放大", ja: "増幅率", de: "Verstärkung")
    }
    public var usageSessionSheetRequests: String {
        t(en: "Requests", zhHans: "请求", zhHant: "請求", ja: "リクエスト", de: "Anfragen")
    }
    public var usageSessionSheetCacheHit: String {
        t(en: "Cache Hit", zhHans: "缓存命中", zhHant: "快取命中", ja: "キャッシュ命中", de: "Cache-Rate")
    }
    public var usageSessionSheetContextGrowthTitle: String {
        t(en: "Context Growth", zhHans: "上下文增长", zhHant: "上下文增長", ja: "コンテキスト推移", de: "Kontextwachstum")
    }
    public var usageSessionSheetContextReadoutIdle: String {
        t(en: "Hover step to inspect prompt context", zhHans: "悬停步序查看主会话与子代理上下文", zhHant: "懸停步序檢視主會話與子代理上下文", ja: "ステップにホバーしてコンテキストを確認", de: "Schritt für Prompt-Kontext anfahren")
    }
    public func usageSessionSheetLongContextFooter(count: Int, firstStep: Int) -> String {
        t(
            en: "\(count) long-context requests · first at step \(firstStep)",
            zhHans: "长上下文请求 \(count) 次 · 首次在第 \(firstStep) 步",
            zhHant: "長上下文請求 \(count) 次 · 首次在第 \(firstStep) 步",
            ja: "長文リクエスト \(count) 件・初回ステップ \(firstStep)",
            de: "\(count) Langkontext-Anfragen · zuerst bei Schritt \(firstStep)"
        )
    }
    public var usageSessionSheetNoLongContextFooter: String {
        t(
            en: "All steps within ≤200K standard context",
            zhHans: "全部请求均在 ≤200K 标准上下文内",
            zhHant: "全部請求均在 ≤200K 標準上下文內",
            ja: "全ステップが ≤200K 標準コンテキスト内",
            de: "Alle Schritte innerhalb ≤200K Standardkontext"
        )
    }
    public func usageSessionSheetAbove200KFlatRateFooter(peak: String) -> String {
        t(
            en: "Peak \(peak) · No >200K surcharge-tier requests",
            zhHans: "峰值 \(peak) · 无 >200K 超档加价请求",
            zhHant: "峰值 \(peak) · 無 >200K 超檔加價請求",
            ja: "ピーク \(peak) ・ >200K 追加課金リクエストなし",
            de: "Spitze \(peak) · Keine >200K-Aufschlagsanfragen"
        )
    }
    public func usageSessionSheetSubagentsSectionTitle(_ count: Int) -> String {
        t(en: "Subagents (\(count))", zhHans: "子代理列表 (\(count))", zhHant: "子代理列表 (\(count))", ja: "サブエージェント (\(count))", de: "Subagenten (\(count))")
    }
    public var usageSessionSheetCopyID: String {
        t(en: "Copy Session ID", zhHans: "复制会话 ID", zhHant: "複製會話 ID", ja: "セッション ID をコピー", de: "Sitzungs-ID kopieren")
    }
    public var usageSessionSheetIDCopied: String {
        t(en: "Session ID copied", zhHans: "已复制会话 ID", zhHant: "已複製會話 ID", ja: "セッション ID をコピーしました", de: "Sitzungs-ID kopiert")
    }
    public var usageSessionSheetCopySummary: String {
        t(en: "Copy Summary", zhHans: "复制摘要", zhHant: "複製摘要", ja: "概要をコピー", de: "Zusammenfassung kopieren")
    }
    public var usageSessionSheetSummaryCopied: String {
        t(en: "Session summary copied", zhHans: "已复制会话摘要", zhHant: "已複製會話摘要", ja: "セッション概要をコピーしました", de: "Sitzungszusammenfassung kopiert")
    }
    public var usageSessionSheetStepCopied: String {
        t(en: "Step summary copied", zhHans: "已复制步骤摘要", zhHant: "已複製步驟摘要", ja: "ステップ概要をコピーしました", de: "Schrittzusammenfassung kopiert")
    }
    public func usageSessionSheetOutputShort(_ tokens: String) -> String {
        t(en: "Out \(tokens)", zhHans: "输出 \(tokens)", zhHant: "輸出 \(tokens)", ja: "出力 \(tokens)", de: "Ausg. \(tokens)")
    }
    public var usageSessionSheetMainAgentLabel: String {
        t(en: "Main", zhHans: "主会话", zhHant: "主會話", ja: "メイン", de: "Haupt")
    }
    public func usageSessionStepPrefix(_ step: Int) -> String {
        t(en: "Step \(step)", zhHans: "第 \(step) 步", zhHant: "第 \(step) 步", ja: "ステップ \(step)", de: "Schritt \(step)")
    }
    public func usageClientSurfaceLabel(_ surface: UsageClientSurface) -> String {
        switch surface {
        case .antigravity: return "Antigravity"
        case .antigravityCLI: return "Antigravity CLI"
        case .antigravityIDE: return "Antigravity IDE"
        case .antigravityACP: return "Antigravity ACP"
        case .unknown: return t(en: "Unknown Client", zhHans: "未知客户端", zhHant: "未知用戶端", ja: "不明クライアント", de: "Unbekannter Client")
        }
    }

    // MARK: - Usage P2 Strings (Effort/Client Lenses, Activity Rhythm, 5h Burn Rate, Structured Export)

    public var usageAttributionLensEffortTiers: String {
        t(en: "Effort", zhHans: "档位", zhHant: "檔位", ja: "推論強度", de: "Stufe")
    }
    public var usageAttributionLensClientSurfaces: String {
        t(en: "Clients", zhHans: "客户端", zhHant: "用戶端", ja: "クライアント", de: "Clients")
    }
    public var usageColEffortTier: String {
        t(en: "Effort Tier", zhHans: "推理档位", zhHant: "推理檔位", ja: "推論強度", de: "Denkstufe")
    }
    public var usageColClientSurface: String {
        t(en: "Client", zhHans: "客户端", zhHant: "用戶端", ja: "クライアント", de: "Client")
    }
    public var usageColThinkingShare: String {
        t(en: "Thinking", zhHans: "思考占比", zhHant: "思考佔比", ja: "思考比", de: "Denkanteil")
    }
    public var usageEmptyEffortTiers: String {
        t(en: "No effort tier data in this range", zhHans: "所选时段暂无推理档位数据", zhHant: "所選時段暫無推理檔位資料", ja: "この期間の推論強度データはありません", de: "Keine Stufendaten in diesem Zeitraum")
    }
    public var usageEmptyClientSurfaces: String {
        t(en: "No client surface data in this range", zhHans: "所选时段暂无客户端归属数据", zhHant: "所選時段暫無用戶端歸屬資料", ja: "この期間のクライアントデータはありません", de: "Keine Client-Daten in diesem Zeitraum")
    }

    public var usageSectionActivityRhythm: String {
        t(en: "Activity Rhythm", zhHans: "活跃节奏", zhHant: "活躍節奏", ja: "稼働リズム", de: "Aktivitätsrhythmus")
    }
    public var usageActivityModeWeekdayHour: String {
        t(en: "Weekday × Hour", zhHans: "星期×小时", zhHant: "星期×小時", ja: "曜日×時刻", de: "Wochentag × Std.")
    }
    public var usageActivityModeCalendar24Weeks: String {
        t(en: "24w Calendar", zhHans: "24 周日历", zhHant: "24 週日曆", ja: "24週カレンダー", de: "24-Wochen-Kalender")
    }
    public var usageActivityHelpTitle: String {
        t(en: "Activity Rhythm & 5h Local Baseline", zhHans: "活跃节奏与近 5h 本地基线", zhHant: "活躍節奏與近 5h 本機基線", ja: "稼働リズムと5時間ローカル基準", de: "Aktivitätsrhythmus & 5h-Lokalbasis")
    }
    public var usageActivityHelpDetail: String {
        t(
            en: "Color intensity encodes token volume across 4 relative buckets. The 5-hour rolling pace compares your local 5h consumption against your own historical P90 active 5h windows (strictly local telemetry; never guesses server quota caps).",
            zhHans: "色深分 4 档编码各时段 Token 消耗强度。近 5h 速率仅基于本地历史统计，将当前 5 小时滚动消耗与你自己的历史活跃 5 小时 P90 基线对比，绝不猜测服务端额度上限。",
            zhHant: "色深分 4 檔編碼各時段 Token 消耗強度。近 5h 速率僅基於本機歷史統計，與自身歷史活躍 5 小時 P90 基線對比，絕不猜測服務端額度上限。",
            ja: "色の濃さはトークン量の4段階を表します。5時間ペースはローカル履歴のP90基準との比較のみで、サーバー枠を推測しません。",
            de: "Farbintensität zeigt Token-Volumen in 4 Stufen. Die 5h-Rate vergleicht nur lokal gegen Ihr historisches P90 (keine geschätzten Server-Quoten)."
        )
    }
    public var usageActivityIdlePrompt: String {
        t(en: "Hover any cell to inspect tokens & cost", zhHans: "悬停格子查看该时段消耗 · 点击锁定", zhHant: "懸停格子檢視該時段消耗 · 點擊鎖定", ja: "セルにホバーして詳細確認・クリックで固定", de: "Zelle anfahren für Details · Klick zum Fixieren")
    }
    public func usageActivityWeekdayShort(_ weekdayIndex: Int) -> String {
        switch weekdayIndex {
        case 0: return t(en: "Mon", zhHans: "一", zhHant: "一", ja: "月", de: "Mo")
        case 1: return t(en: "Tue", zhHans: "二", zhHant: "二", ja: "火", de: "Di")
        case 2: return t(en: "Wed", zhHans: "三", zhHant: "三", ja: "水", de: "Mi")
        case 3: return t(en: "Thu", zhHans: "四", zhHant: "四", ja: "木", de: "Do")
        case 4: return t(en: "Fri", zhHans: "五", zhHant: "五", ja: "金", de: "Fr")
        case 5: return t(en: "Sat", zhHans: "六", zhHant: "六", ja: "土", de: "Sa")
        default: return t(en: "Sun", zhHans: "日", zhHant: "日", ja: "日", de: "So")
        }
    }
    public func usageActivityWeekdayFull(_ weekdayIndex: Int) -> String {
        switch weekdayIndex {
        case 0: return t(en: "Monday", zhHans: "周一", zhHant: "週一", ja: "月曜", de: "Montag")
        case 1: return t(en: "Tuesday", zhHans: "周二", zhHant: "週二", ja: "火曜", de: "Dienstag")
        case 2: return t(en: "Wednesday", zhHans: "周三", zhHant: "週三", ja: "水曜", de: "Mittwoch")
        case 3: return t(en: "Thursday", zhHans: "周四", zhHant: "週四", ja: "木曜", de: "Donnerstag")
        case 4: return t(en: "Friday", zhHans: "周五", zhHant: "週五", ja: "金曜", de: "Freitag")
        case 5: return t(en: "Saturday", zhHans: "周六", zhHant: "週六", ja: "土曜", de: "Samstag")
        default: return t(en: "Sunday", zhHans: "周日", zhHant: "週日", ja: "日曜", de: "Sonntag")
        }
    }
    public var usageActivityEmptyNoData: String {
        t(en: "No timestamped activity in this range", zhHans: "所选时段暂无带时间戳的活跃记录", zhHant: "所選時段暫無帶時間戳的活躍記錄", ja: "この期間のタイムスタンプ付き履歴はありません", de: "Keine zeitgestempelte Aktivität in diesem Zeitraum")
    }
    public var usageActivityLegendLess: String {
        t(en: "Less", zhHans: "少", zhHant: "少", ja: "少", de: "Weniger")
    }
    public var usageActivityLegendMore: String {
        t(en: "More", zhHans: "多", zhHant: "多", ja: "多", de: "Mehr")
    }
    public func usageActivityCalendarSummary(activeDays: Int, streak: Int, longest: Int) -> String {
        t(
            en: "\(activeDays) active days · \(streak)d streak · \(longest)d best",
            zhHans: "活跃 \(activeDays) 天 · 当前连续 \(streak) 天 · 最长 \(longest) 天",
            zhHant: "活躍 \(activeDays) 天 · 目前連續 \(streak) 天 · 最長 \(longest) 天",
            ja: "稼働 \(activeDays) 日・連続 \(streak) 日・最長 \(longest) 日",
            de: "\(activeDays) aktive Tage · Serie \(streak) T. · Rekord \(longest) T."
        )
    }
    public func usageActivityMatrixSummary(activeCells: Int, peakLabel: String) -> String {
        t(
            en: "\(activeCells) active slots · Peak \(peakLabel)",
            zhHans: "活跃 \(activeCells) 个时段 · 峰值 \(peakLabel)",
            zhHant: "活躍 \(activeCells) 個時段 · 峰值 \(peakLabel)",
            ja: "稼働 \(activeCells) 枠・ピーク \(peakLabel)",
            de: "\(activeCells) aktive Slots · Spitze \(peakLabel)"
        )
    }
    public var usageActivityOutsideWindowNote: String {
        t(en: "Outside selected range", zhHans: "超出所选时间范围", zhHant: "超出所選時間範圍", ja: "選択期間外", de: "Außerhalb des Zeitraums")
    }
    public var usageActivityNoRequestsInSlot: String {
        t(en: "No requests", zhHans: "无请求", zhHant: "無請求", ja: "リクエストなし", de: "Keine Anfragen")
    }

    public var usageBurnRateLabel: String {
        t(en: "5h Pace", zhHans: "近 5h 速率", zhHant: "近 5h 速率", ja: "直近5hペース", de: "5h-Tempo")
    }
    public func usageBurnRatePerHour(tokens: String, cost: String) -> String {
        "\(tokens)/h · \(cost)/h"
    }
    public func usageBurnRateRatioToP90(_ ratio: String) -> String {
        "\(ratio)× P90"
    }
    public func usageBurnRateInsufficientHistory(_ observed: Int) -> String {
        t(
            en: "Calibrating P90 (\(observed)/3 active 5h windows)",
            zhHans: "历史窗口不足（\(observed)/3），P90 基线校准中",
            zhHant: "歷史視窗不足（\(observed)/3），P90 基線校準中",
            ja: "P90 基準校正中（\(observed)/3 窓）",
            de: "P90-Kalibrierung (\(observed)/3 aktive 5h-Fenster)"
        )
    }
    public func usageBurnRateQuiet(p90Tokens: String?) -> String {
        if let p90Tokens {
            return t(
                en: "Quiet in last 5h · Local P90 \(p90Tokens) / 5h",
                zhHans: "近 5h 无活动 · 本地历史 P90 \(p90Tokens) / 5h",
                zhHant: "近 5h 無活動 · 本機歷史 P90 \(p90Tokens) / 5h",
                ja: "直近5h活動なし・ローカルP90 \(p90Tokens) / 5h",
                de: "Keine Aktivität in 5h · Lokales P90 \(p90Tokens) / 5h"
            )
        }
        return t(
            en: "Quiet in last 5h",
            zhHans: "近 5h 暂无活动",
            zhHant: "近 5h 暫無活動",
            ja: "直近5hの活動なし",
            de: "Keine Aktivität in den letzten 5h"
        )
    }
    public var usageBurnRateUnavailable: String {
        t(en: "No local activity history", zhHans: "暂无本地历史节奏数据", zhHant: "暫無本機歷史節奏資料", ja: "ローカル稼働履歴なし", de: "Keine lokale Aktivitätshistorie")
    }
    public var usageBurnPaceCalm: String {
        t(en: "Calm", zhHans: "平稳", zhHant: "平穩", ja: "安定", de: "Ruhig")
    }
    public var usageBurnPaceElevated: String {
        t(en: "Elevated", zhHans: "偏高", zhHant: "偏高", ja: "高め", de: "Erhöht")
    }
    public var usageBurnPaceSurge: String {
        t(en: "Surge", zhHans: "高峰", zhHant: "高峰", ja: "急増", de: "Spitze")
    }
    public func usageBurnPaceLabel(_ tier: UsageBurnPaceTier) -> String {
        switch tier {
        case .calm: return usageBurnPaceCalm
        case .elevated: return usageBurnPaceElevated
        case .surge: return usageBurnPaceSurge
        }
    }
    public func usageEffortTierLabel(_ tier: UsageEffortTier) -> String {
        switch tier {
        case .xhigh: return t(en: "XHigh", zhHans: "极高 (XHigh)", zhHant: "極高 (XHigh)", ja: "最高 (XHigh)", de: "Sehr hoch (XHigh)")
        case .high: return t(en: "High", zhHans: "高 (High)", zhHant: "高 (High)", ja: "高 (High)", de: "Hoch (High)")
        case .medium: return t(en: "Medium", zhHans: "中 (Medium)", zhHant: "中 (Medium)", ja: "中 (Medium)", de: "Mittel (Medium)")
        case .low: return t(en: "Low", zhHans: "低 (Low)", zhHant: "低 (Low)", ja: "低 (Low)", de: "Niedrig (Low)")
        case .standard: return t(en: "Standard / Unspecified", zhHans: "标准 / 未指定", zhHant: "標準 / 未指定", ja: "標準 / 未指定", de: "Standard / Unspezifiziert")
        }
    }

    public var usageExportRequestsCSV: String {
        t(en: "Export Requests (CSV)...", zhHans: "导出请求明细 (CSV)...", zhHant: "匯出請求明細 (CSV)...", ja: "リクエスト明細を書き出す (CSV)...", de: "Anfragen exportieren (CSV)...")
    }
    public func usageExportRequestsCSVWithCount(_ count: String) -> String {
        t(en: "Export Requests CSV (\(count))...", zhHans: "导出请求明细 CSV (\(count))...", zhHant: "匯出請求明細 CSV (\(count))...", ja: "リクエスト CSV を書き出す (\(count))...", de: "Anfragen als CSV (\(count))...")
    }
    public var usageExportSessionsCSV: String {
        t(en: "Export Sessions (CSV)...", zhHans: "导出会话树汇总 (CSV)...", zhHant: "匯出會話樹彙總 (CSV)...", ja: "セッション一覧を書き出す (CSV)...", de: "Sitzungen exportieren (CSV)...")
    }
    public func usageExportSessionsCSVWithCount(_ count: String) -> String {
        t(en: "Export Sessions CSV (\(count))...", zhHans: "导出会话树 CSV (\(count))...", zhHant: "匯出會話樹 CSV (\(count))...", ja: "セッション CSV を書き出す (\(count))...", de: "Sitzungen als CSV (\(count))...")
    }
    public var usageExportSnapshotJSON: String {
        t(en: "Export Analytics Snapshot (JSON)...", zhHans: "导出分析快照 (JSON)...", zhHant: "匯出分析快照 (JSON)...", ja: "分析スナップショットを書き出す (JSON)...", de: "Analyse-Snapshot exportieren (JSON)...")
    }
    public var usageExportMenuHelp: String {
        t(en: "Export Usage Data (CSV / JSON)", zhHans: "导出用量数据（CSV / JSON）", zhHant: "匯出用量資料（CSV / JSON）", ja: "使用量データを書き出す（CSV / JSON）", de: "Nutzungsdaten exportieren (CSV / JSON)")
    }
    public var usageActivityCellCopied: String {
        t(en: "Activity cell summary copied", zhHans: "已复制时段活动摘要", zhHant: "已複製時段活動摘要", ja: "時間帯サマリーをコピーしました", de: "Aktivitätszusammenfassung kopiert")
    }
    public var usageActivityCopyCellHelp: String {
        t(en: "Copy selected cell summary", zhHans: "复制当前选中时段摘要", zhHant: "複製目前選取時段摘要", ja: "選択セルの概要をコピー", de: "Ausgewählte Zelle kopieren")
    }
    public func usageActivityShareOfPeak(_ pct: String) -> String {
        t(en: "\(pct) of peak", zhHans: "峰值占比 \(pct)", zhHant: "峰值佔比 \(pct)", ja: "ピーク比 \(pct)", de: "\(pct) vom Peak")
    }
    public func usageEffortRowHelp(requests: String, avgTokens: String, thinkingPct: String) -> String {
        t(
            en: "\(requests) requests · Avg \(avgTokens) tok/req · Thinking \(thinkingPct) of output",
            zhHans: "共 \(requests) 次请求 · 均值 \(avgTokens) tok/次 · 思考占输出 \(thinkingPct)",
            zhHant: "共 \(requests) 次請求 · 均值 \(avgTokens) tok/次 · 思考佔輸出 \(thinkingPct)",
            ja: "\(requests) 件・平均 \(avgTokens) tok/件・思考比 \(thinkingPct)",
            de: "\(requests) Anfragen · Ø \(avgTokens) Tok/Anfr. · Denken \(thinkingPct)"
        )
    }
    public func usageClientRowHelp(requests: String, tokenShare: String, costShare: String) -> String {
        t(
            en: "\(requests) requests · \(tokenShare) of tokens · \(costShare) of cost",
            zhHans: "共 \(requests) 次请求 · 占总 Token \(tokenShare) · 占总成本 \(costShare)",
            zhHant: "共 \(requests) 次請求 · 佔總 Token \(tokenShare) · 佔總成本 \(costShare)",
            ja: "\(requests) 件・トークン比 \(tokenShare)・コスト比 \(costShare)",
            de: "\(requests) Anfragen · \(tokenShare) Tokens · \(costShare) Kosten"
        )
    }
    public func usageBurnRateCalibratedHelp(p90Tokens: String, peakTokens: String) -> String {
        t(
            en: "Strictly local rolling 5h window compared against your historical local P90 (\(p90Tokens) tokens; historical 5h peak \(peakTokens) tokens). Never fabricates a server quota cap.",
            zhHans: "纯本地滚动 5 小时窗口统计，与你本地历史活跃 5 小时窗口的 P90（\(p90Tokens) tokens，历史 5h 峰值 \(peakTokens) tokens）对比，绝不虚构服务端配额上限。",
            zhHant: "純本機滾動 5 小時視窗統計，與本機歷史活躍 5 小時視窗的 P90（\(p90Tokens) tokens，歷史 5h 峰值 \(peakTokens) tokens）對比，絕不虛構服務端配額上限。",
            ja: "直近5時間のローカル実績をローカル履歴の P90（\(p90Tokens) tokens・5hピーク \(peakTokens) tokens）と比較しています（サーバー上限は推測しません）。",
            de: "Rein lokales 5h-Fenster im Vergleich zum historischen P90 (\(p90Tokens) Tokens; historisches 5h-Maximum \(peakTokens) Tokens). Keine geschätzte Server-Quote."
        )
    }
    public func usageBurnRateWindowHelp(observedWindows: Int, p90Tokens: String?) -> String {
        if let p90Tokens {
            return t(
                en: "Strictly local rolling 5h window compared against your historical P90 (\(p90Tokens) tokens across \(observedWindows) active 5h windows). Never fabricates a server quota cap.",
                zhHans: "纯本地滚动 5 小时窗口统计，与你历史 \(observedWindows) 个活跃 5 小时窗口的 P90（\(p90Tokens) tokens）对比，绝不虚构服务端配额上限。",
                zhHant: "純本機滾動 5 小時視窗統計，與歷史 \(observedWindows) 個活躍 5 小時視窗的 P90（\(p90Tokens) tokens）對比，絕不虛構服務端配額上限。",
                ja: "直近5時間のローカル実績を過去 \(observedWindows) 窓の P90（\(p90Tokens) tokens）と比較しています（サーバー上限は推測しません）。",
                de: "Rein lokales 5h-Fenster im Vergleich zum historischen P90 (\(p90Tokens) Tokens aus \(observedWindows) aktiven 5h-Fenstern). Keine geschätzte Server-Quote."
            )
        }
        return t(
            en: "Strictly local rolling 5h window (\(observedWindows) historical active 5h windows observed; P90 calibrates once ≥3 windows exist). Never fabricates a server quota cap.",
            zhHans: "纯本地滚动 5 小时窗口统计（当前已观测 \(observedWindows) 个历史活跃 5 小时窗口，满 3 个后启用 P90 基线），绝不虚构服务端配额上限。",
            zhHant: "純本機滾動 5 小時視窗統計（已觀測 \(observedWindows) 個歷史活躍 5 小時視窗，滿 3 個後啟用 P90 基線），絕不虛構服務端配額上限。",
            ja: "純ローカル5時間統計（現在 \(observedWindows) 窓観測済み、3窓以上で P90 基準を有効化）。",
            de: "Rein lokales 5h-Fenster (\(observedWindows) historische 5h-Fenster beobachtet; P90 ab ≥3 Fenstern)."
        )
    }
    public var usageExportingStatus: String {
        t(en: "Exporting...", zhHans: "正在导出...", zhHant: "正在匯出...", ja: "書き出し中...", de: "Exportiere...")
    }
    public func usageExportSuccessToast(filename: String, rows: Int) -> String {
        t(
            en: "Exported \(filename) (\(rows) rows)",
            zhHans: "已导出 \(filename)（\(rows) 条）",
            zhHant: "已匯出 \(filename)（\(rows) 筆）",
            ja: "\(filename) を書き出しました（\(rows) 件）",
            de: "\(filename) exportiert (\(rows) Zeilen)"
        )
    }

    // MARK: - Usage Cost Anatomy, Top Driver & Full-Width In-Page Detail Strings

    public var usageCostAnatomyTitle: String {
        t(en: "Cost Breakdown", zhHans: "消耗去向", zhHant: "消耗去向", ja: "コスト内訳", de: "Kostenverteilung")
    }
    public var usageCostAnatomyOutputThinking: String {
        t(en: "Output & Thinking", zhHans: "输出与思考", zhHant: "輸出與思考", ja: "出力・思考", de: "Output & Thinking")
    }
    public var usageCostAnatomyCacheWrite: String {
        t(en: "Cache Write", zhHans: "缓存写入", zhHant: "快取寫入", ja: "キャッシュ書込", de: "Cache-Schreiben")
    }
    public var usageCostAnatomyFreshInput: String {
        t(en: "Fresh Input", zhHans: "新增输入", zhHant: "新增輸入", ja: "新規入力", de: "Frischer Input")
    }
    public var usageCostAnatomyCacheRead: String {
        t(en: "Cache Read", zhHans: "缓存读取", zhHant: "快取讀取", ja: "キャッシュ読取", de: "Cache-Lesen")
    }
    public func usageCostAnatomyBucketHelp(label: String, exactTokens: String, thinkingTokens: String?) -> String {
        if let thinkingTokens {
            return t(
                en: "\(label): \(exactTokens) tokens (incl. \(thinkingTokens) thinking)",
                zhHans: "\(label)：\(exactTokens) tokens（含思考 \(thinkingTokens)）",
                zhHant: "\(label)：\(exactTokens) tokens（含思考 \(thinkingTokens)）",
                ja: "\(label)：\(exactTokens) tokens（うち思考 \(thinkingTokens)）",
                de: "\(label): \(exactTokens) Tokens (inkl. \(thinkingTokens) Thinking)"
            )
        }
        return t(
            en: "\(label): \(exactTokens) tokens",
            zhHans: "\(label)：\(exactTokens) tokens",
            zhHant: "\(label)：\(exactTokens) tokens",
            ja: "\(label)：\(exactTokens) tokens",
            de: "\(label): \(exactTokens) Tokens"
        )
    }

    public var usageAttributionTopDriverPrefix: String {
        t(en: "Top Session", zhHans: "最贵会话", zhHant: "最貴會話", ja: "最高コストセッション", de: "Teuerste Sitzung")
    }
    public func usageAttributionTopDriverSubagentShare(_ pct: String) -> String {
        t(en: "Subagents \(pct)", zhHans: "子代理 \(pct)", zhHant: "子代理 \(pct)", ja: "サブエージェント \(pct)", de: "Subagenten \(pct)")
    }
    public var usageAttributionTopDriverHelp: String {
        t(en: "Open session detail view", zhHans: "打开此会话详情页", zhHant: "開啟此會話詳情頁", ja: "このセッション詳細を開く", de: "Sitzungsdetails öffnen")
    }

    public func usageBreadcrumbBackLabel(_ tab: UsageViewTab) -> String {
        switch tab {
        case .overview:
            return t(en: "Overview", zhHans: "概览", zhHant: "概覽", ja: "概要", de: "Übersicht")
        case .sessions:
            return t(en: "Sessions", zhHans: "会话列表", zhHant: "會話列表", ja: "セッション一覧", de: "Sitzungen")
        case .requests:
            return t(en: "Requests", zhHans: "请求列表", zhHant: "請求列表", ja: "リクエスト一覧", de: "Anfragen")
        }
    }
    public var usageBreadcrumbBackHelp: String {
        t(en: "Back (⌘[ or Esc)", zhHans: "返回上一页（⌘[ 或 Esc）", zhHant: "返回上一頁（⌘[ 或 Esc）", ja: "戻る（⌘[ または Esc）", de: "Zurück (⌘[ oder Esc)")
    }

    public var usageSessionDetailKPIMainSub: String {
        t(en: "Main / Subagents", zhHans: "主会话 / 子代理", zhHant: "主會話 / 子代理", ja: "メイン / サブ", de: "Haupt / Subagenten")
    }
    public var usageSessionDetailKPITotalTokens: String {
        t(en: "Total Tokens", zhHans: "总 Tokens", zhHant: "總 Tokens", ja: "総トークン", de: "Tokens gesamt")
    }
    public var usageSessionDetailKPIPeakContext: String {
        t(en: "Peak Context & Cache", zhHans: "峰值上下文 & 缓存", zhHant: "峰值上下文 & 快取", ja: "最大コンテキスト & キャッシュ", de: "Max. Kontext & Cache")
    }
    public var usageSessionDetailCardCostAndModels: String {
        t(en: "Cost Breakdown & Models", zhHans: "成本构成 & 模型分布", zhHant: "成本構成 & 模型分佈", ja: "コスト構成・モデル別", de: "Kostenverteilung & Modelle")
    }
    public var usageSessionDetailModelsSubheader: String {
        t(en: "Model × Effort Breakdown", zhHans: "模型 × 档位分布", zhHant: "模型 × 檔位分佈", ja: "モデル × 推論強度", de: "Modell × Denkstufe")
    }
    public var usageSessionDetailColEffort: String {
        t(en: "Effort", zhHans: "档位", zhHant: "檔位", ja: "強度", de: "Stufe")
    }
    public var usageSessionDetailColPeakCtx: String {
        t(en: "Peak Ctx", zhHans: "峰值 ctx", zhHant: "峰值 ctx", ja: "最大 ctx", de: "Max. Ctx")
    }
    public var usageSessionDetailFilterAll: String {
        t(en: "All", zhHans: "全部", zhHant: "全部", ja: "すべて", de: "Alle")
    }
    public func usageSessionDetailMoreActors(_ count: Int) -> String {
        t(
            en: "More +\(count)",
            zhHans: "更多 +\(count)",
            zhHant: "更多 +\(count)",
            ja: "その他 +\(count)",
            de: "Mehr +\(count)"
        )
    }
    public var usageSessionDetailClearActorFilter: String {
        t(en: "Clear Filter", zhHans: "清除筛选", zhHant: "清除篩選", ja: "フィルタ解除", de: "Filter löschen")
    }
    public func usageSessionDetailSubagentsCardTitle(_ count: Int) -> String {
        t(
            en: "Subagent / Swarm Breakdown (\(count))",
            zhHans: "子代理 / Swarm 消耗拆解 (\(count))",
            zhHant: "子代理 / Swarm 消耗拆解 (\(count))",
            ja: "サブエージェント / Swarm 内訳 (\(count))",
            de: "Subagenten / Swarm-Aufschlüsselung (\(count))"
        )
    }
    public var usageSessionDetailSubagentFilterHelp: String {
        t(
            en: "Click to filter context chart and top steps by this subagent",
            zhHans: "点击按此子代理筛选上下文图与高消耗请求",
            zhHant: "點擊依此子代理篩選上下文圖與高消耗請求",
            ja: "クリックしてこのサブエージェントで絞り込む",
            de: "Klicken, um Diagramm und Top-Schritte nach diesem Subagenten zu filtern"
        )
    }
    public var usageSessionDetailTopStepsCardTitle: String {
        t(en: "Top High-Cost Steps", zhHans: "高消耗请求排行", zhHant: "高消耗請求排行", ja: "高コストステップ上位", de: "Teuerste Schritte")
    }
    public var usageSessionDetailTopStepsSortCost: String {
        t(en: "Highest Cost", zhHans: "最贵", zhHant: "最貴", ja: "コスト順", de: "Teuerste")
    }
    public var usageSessionDetailTopStepsSortPrompt: String {
        t(en: "Largest Context", zhHans: "最高上下文", zhHant: "最高上下文", ja: "最大コンテキスト", de: "Größter Kontext")
    }
    public var usageSessionDetailCopyStepButton: String {
        t(en: "Copy Step Summary", zhHans: "复制此步摘要", zhHant: "複製此步摘要", ja: "ステップ概要をコピー", de: "Schritt kopieren")
    }
    public var usageSessionDetailEmptyTopSteps: String {
        t(en: "No steps match the active filter", zhHans: "当前筛选条件下暂无请求步骤", zhHant: "目前篩選條件下暫無請求步驟", ja: "該当するステップがありません", de: "Keine Schritte für aktiven Filter")
    }
    public func usageSessionDetailFooterLongContext(_ count: Int) -> String {
        t(en: ">200K Tier: \(count)", zhHans: ">200K 超档 \(count) 次", zhHant: ">200K 超檔 \(count) 次", ja: ">200K 枠 \(count) 件", de: ">200K-Stufe: \(count)")
    }
    public func usageSessionDetailFooterThinking(_ pct: String) -> String {
        t(en: "Thinking / Output \(pct)", zhHans: "思考占输出 \(pct)", zhHant: "思考佔輸出 \(pct)", ja: "思考比 \(pct)", de: "Denkanteil \(pct)")
    }
    public var usageSessionDetailExpandStepHelp: String {
        t(en: "Expand step breakdown", zhHans: "展开单步成本与 Token 拆解", zhHant: "展開單步成本與 Token 拆解", ja: "ステップ内訳を展開", de: "Schrittdetails ausklappen")
    }
    public var usageRequestDetailKPISpeedDuration: String {
        t(en: "Throughput / Duration", zhHans: "吞吐 / 总耗时", zhHant: "吞吐 / 總耗時", ja: "速度 / 合計時間", de: "Durchsatz / Dauer")
    }
    public var usageRequestDetailCardAnatomy: String {
        t(en: "Token & Cost Anatomy", zhHans: "成本与 Token 构成", zhHant: "成本與 Token 構成", ja: "コスト・トークン構成", de: "Token- & Kostenverteilung")
    }
    public func usageExportFailureToast(_ detail: String) -> String {
        t(
            en: "Export failed: \(detail)",
            zhHans: "导出失败：\(detail)",
            zhHant: "匯出失敗：\(detail)",
            ja: "書き出しに失敗しました：\(detail)",
            de: "Export fehlgeschlagen: \(detail)"
        )
    }
    public func usageActivityAccessibilitySummary(modeLabel: String, activeCount: Int) -> String {
        t(
            en: "\(modeLabel) activity heatmap with \(activeCount) active cells.",
            zhHans: "\(modeLabel) 活跃度热力图，共 \(activeCount) 个活跃格子。",
            zhHant: "\(modeLabel) 活躍度熱力圖，共 \(activeCount) 個活躍格子。",
            ja: "\(modeLabel) アクティビティヒートマップ（稼働 \(activeCount) セル）。",
            de: "\(modeLabel)-Aktivitäts-Heatmap mit \(activeCount) aktiven Zellen."
        )
    }

    public func usageSourceTierLabel(_ tier: PricingSourceTier) -> String {
        switch tier {
        case .modelsDev:
            return "models.dev"
        case .liteLLM:
            return "LiteLLM"
        case .bundled:
            return t(en: "Offline Snapshot", zhHans: "离线快照", zhHant: "離線快照", ja: "オフライン基準", de: "Offline-Snapshot")
        case .rateSchedule:
            return t(en: "Effective-Date Rate", zhHans: "生效期费率", zhHant: "生效期費率", ja: "期間別レート", de: "Stichtagstarif")
        }
    }

    public func usageSourceTierShort(_ tier: PricingSourceTier) -> String {
        switch tier {
        case .modelsDev:
            return "models.dev"
        case .liteLLM:
            return "LiteLLM"
        case .bundled:
            return t(en: "Offline", zhHans: "离线", zhHant: "離線", ja: "オフライン", de: "Offline")
        case .rateSchedule:
            return t(en: "Schedule", zhHans: "历史价", zhHant: "歷史價", ja: "期間別", de: "Stichtag")
        }
    }

    public func usageScanErrorTitle(_ kind: UsageScanErrorKind) -> String {
        switch kind {
        case .directoryUnavailable:
            return t(en: "Antigravity data directory unavailable", zhHans: "未找到 Antigravity 本地数据目录", zhHant: "找不到 Antigravity 本機資料目錄", ja: "Antigravity データディレクトリが見つかりません", de: "Antigravity-Datenverzeichnis nicht verfügbar")
        case .permissionDenied:
            return t(en: "Permission denied reading telemetry", zhHans: "无权读取本地遥测文件", zhHant: "無權讀取本機遙測檔案", ja: "計測ファイルの読み取り権限がありません", de: "Zugriff auf Telemetriedaten verweigert")
        case .storageCorrupted:
            return t(en: "Local telemetry validation error", zhHans: "本地遥测数据校验异常", zhHant: "本機遙測資料驗證異常", ja: "ローカル計測データの検証エラー", de: "Lokale Telemetrie-Validierung fehlgeschlagen")
        case .ioFailure:
            return t(en: "Local telemetry scan failed", zhHans: "本地遥测扫描失败", zhHant: "本機遙測掃描失敗", ja: "ローカル計測のスキャンに失敗しました", de: "Lokaler Telemetrie-Scan fehlgeschlagen")
        }
    }

    public func usagePricingFailureReason(_ reason: PricingRefreshFailureKind) -> String {
        switch reason {
        case .proxyBlockedFailClosed:
            return t(en: "Proxy unavailable (using offline rates)", zhHans: "代理不可用，已保持离线定价", zhHant: "代理不可用，已保持離線定價", ja: "プロキシ未接続のためオフライン価格を維持中", de: "Proxy nicht verfügbar (Offline-Preise aktiv)")
        case .networkError:
            return t(en: "Pricing refresh network error (retrying after backoff)", zhHans: "拉取远端定价网络异常（稍后重试）", zhHant: "拉取遠端定價網路異常（稍後重試）", ja: "価格取得のネットワークエラー（後で再試行）", de: "Netzwerkfehler beim Preisabruf (erneuter Versuch später)")
        case .httpError:
            return t(en: "Pricing feed returned an HTTP error", zhHans: "远端定价源返回 HTTP 异常", zhHant: "遠端定價來源回傳 HTTP 異常", ja: "価格フィードが HTTP エラーを返しました", de: "Preis-Feed meldete einen HTTP-Fehler")
        case .responseTooLarge:
            return t(en: "Pricing response exceeded 16 MiB safety limit", zhHans: "远端定价响应超出 16 MiB 安全上限", zhHant: "遠端定價回應超出 16 MiB 安全上限", ja: "価格レスポンスが 16 MiB 上限を超過しました", de: "Preisantwort überschritt das 16-MiB-Limit")
        case .invalidPayload:
            return t(en: "Pricing feed payload could not be decoded", zhHans: "远端定价数据格式无效", zhHant: "遠端定價資料格式無效", ja: "価格フィードの形式が無効です", de: "Preis-Feed konnte nicht dekodiert werden")
        case .implausibleCatalog:
            return t(en: "Pricing feed failed sanity validation (kept previous cache)", zhHans: "远端定价完整性校验未通过（已保留旧缓存）", zhHant: "遠端定價完整性驗證未通過（已保留舊快取）", ja: "価格データの妥当性検証に失敗（前回キャッシュを維持）", de: "Plausibilitätsprüfung fehlgeschlagen (alter Cache behalten)")
        }
    }

    // MARK: - Usage Atelier Redesign Strings (5-Language Zero-Emoji Honest Telemetry)

    // 1. Root Header & Quiet Time-Range Strip
    public var usageHeaderTabOverview: String {
        t(en: "Overview", zhHans: "总览", zhHant: "總覽", ja: "概要", de: "Übersicht")
    }
    public func usageHeaderTabSessions(_ count: String) -> String {
        t(en: "Sessions \(count)", zhHans: "会话 \(count)", zhHant: "會話 \(count)", ja: "セッション \(count)", de: "Sitzungen \(count)")
    }
    public func usageHeaderTabRequests(_ count: String) -> String {
        t(en: "Requests \(count)", zhHans: "请求 \(count)", zhHant: "請求 \(count)", ja: "リクエスト \(count)", de: "Anfragen \(count)")
    }
    public var usageScanAction: String {
        t(en: "Scan", zhHans: "扫描", zhHant: "掃描", ja: "スキャン", de: "Scannen")
    }
    public var usageCancelScan: String {
        t(en: "Cancel Scan", zhHans: "取消扫描", zhHant: "取消掃描", ja: "スキャン中止", de: "Scan abbrechen")
    }
    public var usageCancelScanShort: String {
        t(en: "Cancel", zhHans: "取消", zhHant: "取消", ja: "中止", de: "Abbrechen")
    }
    public var usageScanHelp: String {
        t(
            en: "Scan local Antigravity usage telemetry",
            zhHans: "扫描本机 Antigravity 用量记录",
            zhHant: "掃描本機 Antigravity 用量記錄",
            ja: "ローカルの Antigravity 使用状況をスキャン",
            de: "Lokale Antigravity-Nutzungsdaten scannen"
        )
    }
    public var usageScanConfirmedShort: String {
        t(en: "Synced", zhHans: "已同步", zhHant: "已同步", ja: "同期済み", de: "Synchronisiert")
    }
    public var usageRefreshPricing: String {
        t(en: "Update Pricing", zhHans: "更新定价", zhHant: "更新定價", ja: "価格を更新", de: "Preise aktualisieren")
    }
    public var usageCancelPricingRefresh: String {
        t(en: "Cancel Update", zhHans: "取消更新", zhHant: "取消更新", ja: "更新を中止", de: "Update abbrechen")
    }
    public var usagePricingConfirmedShort: String {
        t(en: "Updated", zhHans: "已更新", zhHant: "已更新", ja: "更新済み", de: "Aktualisiert")
    }
    public var usageMethodologyButtonHelp: String {
        t(
            en: "View telemetry and FinOps calculation rules",
            zhHans: "查看统计与计费口径",
            zhHant: "檢視統計與計費口徑",
            ja: "集計・課金基準を表示",
            de: "Berechnungsmethodik anzeigen"
        )
    }
    public var usagePricingStatusPillHelp: String {
        t(
            en: "Inspect pricing catalog chain and model coverage",
            zhHans: "查看定价链状态与模型覆盖率",
            zhHant: "檢視定價鏈狀態與模型覆蓋率",
            ja: "価格チェーンの状態とカバー率を確認",
            de: "Preiskette und Modellabdeckung prüfen"
        )
    }
    public func usagePricingStatusAccessibility(badge: String, coverage: String) -> String {
        t(
            en: "Pricing status: \(badge), coverage \(coverage)",
            zhHans: "定价状态：\(badge)，覆盖率 \(coverage)",
            zhHant: "定價狀態：\(badge)，覆蓋率 \(coverage)",
            ja: "価格ステータス：\(badge)、カバー率 \(coverage)",
            de: "Preisstatus: \(badge), Abdeckung \(coverage)"
        )
    }

    public var usageRangeCustom: String {
        t(en: "Custom", zhHans: "自定义", zhHant: "自訂", ja: "カスタム", de: "Zeitraum")
    }
    public var usageCustomDatePopoverTitle: String {
        t(en: "Custom Date Range", zhHans: "自定义时间段", zhHant: "自訂時間段", ja: "カスタム期間", de: "Eigener Zeitraum")
    }
    public var usageCustomDateStartLabel: String {
        t(en: "Start Date", zhHans: "开始日期", zhHant: "開始日期", ja: "開始日", de: "Startdatum")
    }
    public var usageCustomDateEndLabel: String {
        t(en: "End Date", zhHans: "结束日期", zhHant: "結束日期", ja: "終了日", de: "Enddatum")
    }
    public var usageCustomDateFormatPlaceholder: String { "YYYY-MM-DD" }
    public var usageCustomDateQuickYesterday: String {
        t(en: "Yesterday", zhHans: "昨日", zhHant: "昨日", ja: "昨日", de: "Gestern")
    }
    public var usageCustomDateQuickLast3Days: String {
        t(en: "Last 3D", zhHans: "近 3 天", zhHant: "近 3 天", ja: "直近3日", de: "Letzte 3T")
    }
    public var usageCustomDateQuickLastWeek: String {
        t(en: "Last Week", zhHans: "上周", zhHant: "上週", ja: "先週", de: "Letzte Woche")
    }
    public var usageCustomDateQuickThisMonth: String {
        t(en: "This Month", zhHans: "本月", zhHant: "本月", ja: "今月", de: "Dieser Monat")
    }
    public var usageCustomDateQuickLastMonth: String {
        t(en: "Last Month", zhHans: "上月", zhHant: "上月", ja: "先月", de: "Letzter Monat")
    }
    public var usageCustomDateApply: String {
        t(en: "Apply", zhHans: "应用", zhHant: "套用", ja: "適用", de: "Anwenden")
    }
    public var usageCustomDateCancel: String {
        t(en: "Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル", de: "Abbrechen")
    }
    public var usageCustomDatePrevMonthHelp: String {
        t(en: "Previous Month", zhHans: "上个月", zhHant: "上個月", ja: "前月", de: "Vorheriger Monat")
    }
    public var usageCustomDateNextMonthHelp: String {
        t(en: "Next Month", zhHans: "下个月", zhHant: "下個月", ja: "翌月", de: "Nächster Monat")
    }
    public var usageCustomDateJumpCurrentMonth: String {
        t(en: "Today", zhHans: "本月", zhHant: "本月", ja: "今月", de: "Heute")
    }
    public var usageCustomDateJumpCurrentMonthHelp: String {
        t(en: "Jump to current month", zhHans: "回到本月", zhHant: "回到本月", ja: "今月に戻る", de: "Zum aktuellen Monat springen")
    }
    public func usageCustomDateSpanDays(_ count: Int) -> String {
        if count == 1 {
            return t(en: "1 day", zhHans: "1 天", zhHant: "1 天", ja: "1 日", de: "1 Tag")
        }
        return t(en: "\(count) days", zhHans: "\(count) 天", zhHant: "\(count) 天", ja: "\(count) 日", de: "\(count) Tage")
    }
    public func usageCustomDateMonthYear(year: Int, month: Int) -> String {
        let clamped = max(1, min(12, month))
        let enMonths = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        let deMonths = ["Jan.", "Feb.", "März", "Apr.", "Mai", "Juni", "Juli", "Aug.", "Sep.", "Okt.", "Nov.", "Dez."]
        return t(
            en: "\(enMonths[clamped - 1]) \(year)",
            zhHans: "\(year) 年 \(clamped) 月",
            zhHant: "\(year) 年 \(clamped) 月",
            ja: "\(year)年\(clamped)月",
            de: "\(deMonths[clamped - 1]) \(year)"
        )
    }
    public var usageCustomDateWeekdayHeaders: [String] {
        switch lang {
        case .en:
            ["Su", "Mo", "Tu", "We", "Th", "Fr", "Sa"]
        case .zhHans, .zhHant, .ja:
            ["日", "一", "二", "三", "四", "五", "六"]
        case .de:
            ["So", "Mo", "Di", "Mi", "Do", "Fr", "Sa"]
        }
    }
    public var usageCustomDateErrorStartAfterEnd: String {
        t(
            en: "Start date cannot be after end date",
            zhHans: "开始日期晚于结束日期",
            zhHant: "開始日期晚於結束日期",
            ja: "開始日が終了日より後になっています",
            de: "Startdatum liegt nach dem Enddatum"
        )
    }
    public var usageCustomDateErrorFutureDate: String {
        t(
            en: "Future dates cannot be selected",
            zhHans: "不可选未来日期",
            zhHant: "不可選未來日期",
            ja: "未来の日付は選択できません",
            de: "Zukünftige Daten sind nicht wählbar"
        )
    }
    public var usageCustomDateErrorInvalidFormat: String {
        t(
            en: "Invalid date format (YYYY-MM-DD)",
            zhHans: "日期格式无效（需为 YYYY-MM-DD）",
            zhHant: "日期格式無效（須為 YYYY-MM-DD）",
            ja: "日付形式が無効です（YYYY-MM-DD）",
            de: "Ungültiges Datumsformat (JJJJ-MM-TT)"
        )
    }
    public func usageCustomDateValidationMessage(_ validation: UsageCustomDateDraftMachine.Validation) -> String? {
        switch validation {
        case .valid:
            return nil
        case .invalidStartAfterEnd:
            return usageCustomDateErrorStartAfterEnd
        case .invalidFutureDate:
            return usageCustomDateErrorFutureDate
        case .invalidFormat:
            return usageCustomDateErrorInvalidFormat
        }
    }

    public var usageScopeChipPrefixFocus: String {
        t(en: "Slot", zhHans: "时段", zhHant: "時段", ja: "時間帯", de: "Zeitfenster")
    }
    public var usageScopeChipPrefixRhythm: String {
        t(en: "Rhythm", zhHans: "节律", zhHant: "節律", ja: "リズム", de: "Rhythmus")
    }
    public var usageScopeChipPrefixProject: String {
        t(en: "Project", zhHans: "项目", zhHant: "專案", ja: "プロジェクト", de: "Projekt")
    }
    public var usageScopeChipPrefixModel: String {
        t(en: "Model", zhHans: "模型", zhHant: "模型", ja: "モデル", de: "Modell")
    }
    public var usageScopeChipPrefixEffort: String {
        t(en: "Effort", zhHans: "档位", zhHant: "檔位", ja: "強度", de: "Stufe")
    }
    public var usageScopeChipPrefixClient: String {
        t(en: "Client", zhHans: "客户端", zhHant: "用戶端", ja: "クライアント", de: "Client")
    }
    public func usageScopeChipFormatted(prefix: String, value: String) -> String {
        t(
            en: "\(prefix): \(value)",
            zhHans: "\(prefix)：\(value)",
            zhHant: "\(prefix)：\(value)",
            ja: "\(prefix)：\(value)",
            de: "\(prefix): \(value)"
        )
    }
    public func usageScopeChipRemoveHelp(_ label: String) -> String {
        t(
            en: "Remove filter: \(label)",
            zhHans: "移除筛选：\(label)",
            zhHant: "移除篩選：\(label)",
            ja: "フィルタを解除：\(label)",
            de: "Filter entfernen: \(label)"
        )
    }
    public var usageClearAllFilters: String {
        t(en: "Clear All", zhHans: "全部清除", zhHant: "全部清除", ja: "すべて解除", de: "Alle löschen")
    }
    public var usageClearAllFiltersHelp: String {
        t(
            en: "Clear all active scope and diagnostic filters (Esc)",
            zhHans: "清除全部生效筛选条件（Esc）",
            zhHant: "清除全部生效篩選條件（Esc）",
            ja: "有効なフィルタをすべて解除（Esc）",
            de: "Alle aktiven Filter zurücksetzen (Esc)"
        )
    }

    // 2. Pricing Chain Popover (C1/C2 Honest Non-Degradation & Busy WAL Semantics)
    public var usagePricingPopoverTitle: String {
        t(en: "Pricing Chain", zhHans: "定价来源", zhHant: "定價來源", ja: "価格ソース", de: "Preiskette")
    }
    public var usagePricingTierModelsDev: String { "models.dev" }
    public var usagePricingTierLiteLLM: String { "LiteLLM" }
    public var usagePricingTierBundledSnapshot: String {
        t(en: "Bundled Snapshot", zhHans: "内置快照", zhHant: "內建快照", ja: "内蔵スナップショット", de: "Integrierter Snapshot")
    }
    public var usagePricingStatusActive: String {
        t(en: "Active", zhHans: "当前生效", zhHant: "目前生效", ja: "有効", de: "Aktiv")
    }
    public var usagePricingStatusStandby: String {
        t(en: "Standby", zhHans: "待命", zhHant: "待命", ja: "待機", de: "Bereit")
    }
    public var usagePricingStatusFailed: String {
        t(en: "Fetch Failed", zhHans: "拉取失败", zhHant: "拉取失敗", ja: "取得失敗", de: "Abruf fehlgeschlagen")
    }
    public var usagePricingStatusRetainedStaleCache: String {
        t(
            en: "Retained Stale Remote Cache",
            zhHans: "保留过期远端缓存",
            zhHant: "保留過期遠端快取",
            ja: "期限切れリモートキャッシュを維持",
            de: "Veralteten Remote-Cache behalten"
        )
    }
    public var usagePricingStatusBundledTakeover: String {
        t(
            en: "Bundled Snapshot Active",
            zhHans: "内置快照接管",
            zhHant: "內建快照接管",
            ja: "内蔵スナップショットで代替",
            de: "Integrierter Snapshot aktiv"
        )
    }
    public func usagePricingFailureShort(_ kind: PricingRefreshFailureKind) -> String {
        switch kind {
        case .proxyBlockedFailClosed:
            return t(en: "Proxy Gate", zhHans: "代理门禁阻断", zhHant: "代理門禁阻斷", ja: "プロキシ遮断", de: "Proxy-Sperre")
        case .networkError:
            return t(en: "Network Error", zhHans: "网络异常", zhHant: "網路異常", ja: "通信エラー", de: "Netzwerkfehler")
        case .httpError:
            return t(en: "HTTP Error", zhHans: "HTTP 异常", zhHant: "HTTP 異常", ja: "HTTP エラー", de: "HTTP-Fehler")
        case .responseTooLarge:
            return t(en: "Payload >16 MiB", zhHans: "响应超限", zhHant: "回應超限", ja: "サイズ超過", de: "Antwort zu groß")
        case .invalidPayload:
            return t(en: "Invalid Format", zhHans: "格式无效", zhHant: "格式無效", ja: "形式無効", de: "Ungültiges Format")
        case .implausibleCatalog:
            return t(en: "Validation Failed", zhHans: "校验未过", zhHant: "驗證未過", ja: "検証失敗", de: "Prüfung fehlgeschlagen")
        }
    }
    public func usagePricingTierStatusText(
        status: PricingTierAttemptStatus,
        isBundledTier: Bool = false,
        retainedStaleRemoteCache: Bool = false
    ) -> String {
        switch status {
        case .active:
            if isBundledTier {
                return usagePricingStatusBundledTakeover
            }
            if retainedStaleRemoteCache {
                return usagePricingStatusRetainedStaleCache
            }
            return usagePricingStatusActive
        case .standby:
            return usagePricingStatusStandby
        case .failed(let kind):
            return "\(usagePricingStatusFailed) · \(usagePricingFailureShort(kind))"
        }
    }
    public var usagePricingCoverageLabel: String {
        t(en: "Coverage", zhHans: "覆盖率", zhHant: "覆蓋率", ja: "カバー率", de: "Abdeckung")
    }
    public var usagePricingCoverageEmpty: String {
        t(en: "No turns", zhHans: "无样本", zhHant: "無樣本", ja: "対象なし", de: "Keine Daten")
    }
    public func usagePricingCoverageSummary(priced: String, total: String, unpricedCount: Int, pct: String) -> String {
        if unpricedCount <= 0 {
            return "\(priced) / \(total) (\(pct))"
        }
        return t(
            en: "\(priced) / \(total) (\(unpricedCount) unpriced)",
            zhHans: "\(priced) / \(total)（\(unpricedCount) 未定价）",
            zhHant: "\(priced) / \(total)（\(unpricedCount) 未定價）",
            ja: "\(priced) / \(total)（未価格 \(unpricedCount)）",
            de: "\(priced) / \(total) (\(unpricedCount) ohne Preis)"
        )
    }
    public var usagePricingLastUpdatedLabel: String {
        t(en: "Last Updated", zhHans: "上次更新", zhHant: "上次更新", ja: "最終更新", de: "Zuletzt aktualisiert")
    }
    public func usagePricingLastUpdatedValue(_ ageOrTime: String) -> String {
        t(
            en: "Updated \(ageOrTime)",
            zhHans: "上次更新 \(ageOrTime)",
            zhHant: "上次更新 \(ageOrTime)",
            ja: "最終更新 \(ageOrTime)",
            de: "Aktualisiert \(ageOrTime)"
        )
    }
    public var usagePricingNeverUpdated: String {
        t(
            en: "Bundled baseline (not yet refreshed)",
            zhHans: "尚未拉取远端（内置快照）",
            zhHant: "尚未拉取遠端（內建快照）",
            ja: "未取得（内蔵スナップショット）",
            de: "Noch nicht aktualisiert (Snapshot)"
        )
    }
    public func usageWalSkippedSessionDBs(_ count: Int) -> String {
        t(
            en: count == 1
                ? "1 busy session DB skipped (kept cache / JSONL fallback)"
                : "\(count) busy session DBs skipped (kept cache / JSONL fallback)",
            zhHans: "\(count) 个会话库繁忙跳过（保留缓存 / JSONL 兜底）",
            zhHant: "\(count) 個會話庫繁忙略過（保留快取 / JSONL 兜底）",
            ja: "ビジー状態のセッションDB \(count) 個をスキップ（キャッシュ維持 / JSONL 補完）",
            de: count == 1
                ? "1 ausgelastete Sitzungs-DB übersprungen (Cache / JSONL)"
                : "\(count) ausgelastete Sitzungs-DBs übersprungen (Cache / JSONL)"
        )
    }
    public func usageWalSkippedSummaryDBs(_ count: Int) -> String {
        t(
            en: count == 1 ? "1 busy summary DB skipped" : "\(count) busy summary DBs skipped",
            zhHans: "\(count) 个摘要库繁忙跳过",
            zhHant: "\(count) 個摘要庫繁忙略過",
            ja: "ビジー状態のサマリーDB \(count) 個をスキップ",
            de: count == 1 ? "1 ausgelastete Übersichts-DB übersprungen" : "\(count) ausgelastete Übersichts-DBs übersprungen"
        )
    }

    // 3. Hero, 4-Bucket Spectrum & 4-Habit Swiss Rail (C5/C6/C7/C8 Honest Boundaries)
    public func usageHeroUnpricedIsolatedBadge(_ count: Int) -> String {
        t(
            en: count == 1 ? "1 unpriced isolated" : "\(count) unpriced isolated",
            zhHans: "\(count) 条未定价隔离",
            zhHant: "\(count) 筆未定價隔離",
            ja: "未価格 \(count) 件を隔離",
            de: "\(count) ohne Preis isoliert"
        )
    }
    public func usageHeroPricedSubsetOnlyNote(_ pricedCount: Int) -> String {
        t(
            en: "Priced \(pricedCount) only",
            zhHans: "仅已定价 \(pricedCount) 条",
            zhHant: "僅已定價 \(pricedCount) 筆",
            ja: "価格付き \(pricedCount) 件のみ",
            de: "Nur \(pricedCount) mit Preis"
        )
    }
    public var usageHeroWindowAggregateNote: String {
        t(en: "Window total", zhHans: "窗口汇总", zhHant: "視窗彙總", ja: "期間合計", de: "Zeitraum gesamt")
    }
    public var usageHeroUnpricedLabel: String {
        t(en: "Unpriced", zhHans: "未定价", zhHant: "未定價", ja: "未価格", de: "Ohne Preis")
    }
    public var usageHeroFocusedInspectRequests: String {
        t(en: "Inspect Requests", zhHans: "请求明细", zhHant: "請求明細", ja: "リクエスト明細", de: "Anfragen prüfen")
    }
    public var usageHeroFocusedActiveSessions: String {
        t(en: "Active Sessions", zhHans: "活跃会话", zhHant: "活躍會話", ja: "稼働セッション", de: "Aktive Sitzungen")
    }
    public var usageHeroRequestsShortLabel: String {
        t(en: "Requests", zhHans: "请求", zhHant: "請求", ja: "リクエスト", de: "Anfragen")
    }
    public var usageHeroTokensShortLabel: String { "Tokens" }
    public var usageHeroCacheHitShortLabel: String {
        t(en: "Cache Hit", zhHans: "缓存命中", zhHant: "快取命中", ja: "キャッシュ命中", de: "Cache-Treffer")
    }
    public func usageEmptyWindowForSelection(_ rangeLabel: String) -> String {
        t(
            en: "No usage records in \(rangeLabel)",
            zhHans: "\(rangeLabel)暂无记录",
            zhHant: "\(rangeLabel)暫無記錄",
            ja: "\(rangeLabel)の記録はありません",
            de: "Keine Einträge in \(rangeLabel)"
        )
    }

    public var usageSpectrumRegularInput: String {
        t(en: "Regular Input", zhHans: "常规输入", zhHant: "常規輸入", ja: "通常入力", de: "Regulärer Input")
    }
    public var usageSpectrumCacheRead: String {
        t(en: "Cache Read", zhHans: "缓存读取", zhHant: "快取讀取", ja: "キャッシュ読取", de: "Cache-Lesen")
    }
    public var usageSpectrumCacheWrite: String {
        t(en: "Cache Write", zhHans: "缓存写入", zhHant: "快取寫入", ja: "キャッシュ書込", de: "Cache-Schreiben")
    }
    public var usageSpectrumOutputThinking: String {
        t(en: "Output & Thinking", zhHans: "输出与思考", zhHant: "輸出與思考", ja: "出力・思考", de: "Output & Thinking")
    }

    public var usageHabitCacheNetSavings: String {
        t(en: "Cache Net Savings", zhHans: "缓存净省", zhHant: "快取淨省", ja: "キャッシュ純節約", de: "Cache-Ersparnis")
    }
    public var usageHabitCacheNetLoss: String {
        t(en: "Cache Net Loss", zhHans: "缓存净损", zhHant: "快取淨損", ja: "キャッシュ純損失", de: "Cache-Mehrkosten")
    }
    public var usageHabitLongContextSurcharge: String {
        t(en: ">200K Surcharge", zhHans: ">200K 附加", zhHant: ">200K 附加", ja: ">200K 追加分", de: ">200K-Aufschlag")
    }
    public var usageHabitSubagentAmplification: String {
        t(en: "Subagent Amp.", zhHans: "子 Agent 放大", zhHant: "子 Agent 放大", ja: "サブエージェント増幅", de: "Subagenten-Faktor")
    }
    public var usageHabitThinkingShare: String {
        t(en: "Thinking Share", zhHans: "思考占比", zhHant: "思考佔比", ja: "思考比率", de: "Denkanteil")
    }
    public var usageHabitPeakPrompt: String {
        t(en: "Peak Prompt", zhHans: "峰值 Prompt", zhHant: "峰值 Prompt", ja: "最大 Prompt", de: "Spitzen-Prompt")
    }
    public func usageHabitPeakPromptMeta(peak: String, longContextCount: Int) -> String {
        t(
            en: "Peak \(peak) · \(longContextCount) >200K",
            zhHans: "峰值 \(peak) · \(longContextCount) 次",
            zhHant: "峰值 \(peak) · \(longContextCount) 次",
            ja: "最大 \(peak)・\(longContextCount) 件",
            de: "Spitze \(peak) · \(longContextCount)×"
        )
    }
    public func usageHabitSubagentMeta(subagentCount: Int, costSharePct: String) -> String {
        if subagentCount <= 0 {
            return t(en: "No subagents", zhHans: "无子 Agent", zhHant: "無子 Agent", ja: "サブエージェントなし", de: "Keine Subagenten")
        }
        return t(
            en: "\(subagentCount) subagents · \(costSharePct) cost",
            zhHans: "\(subagentCount) 子 Agent · 占 \(costSharePct)",
            zhHant: "\(subagentCount) 子 Agent · 佔 \(costSharePct)",
            ja: "サブ \(subagentCount) 件・\(costSharePct)",
            de: "\(subagentCount) Subagenten · \(costSharePct)"
        )
    }
    public func usageHabitCacheHitMeta(_ pct: String) -> String {
        t(en: "Hit \(pct)", zhHans: "命中 \(pct)", zhHant: "命中 \(pct)", ja: "命中 \(pct)", de: "Treffer \(pct)")
    }
    public func usageHabitCacheWriteHitMeta(writeCost: String, hitPct: String) -> String {
        t(
            en: "Write \(writeCost) · Hit \(hitPct)",
            zhHans: "写入 \(writeCost) · 命中 \(hitPct)",
            zhHant: "寫入 \(writeCost) · 命中 \(hitPct)",
            ja: "書込 \(writeCost)・命中 \(hitPct)",
            de: "Schr. \(writeCost) · Treffer \(hitPct)"
        )
    }
    public var usageUnreportedFieldValue: String {
        t(en: "— (Unreported)", zhHans: "—（未上报字段）", zhHant: "—（未上報欄位）", ja: "—（未報告フィールド）", de: "— (Nicht gemeldet)")
    }
    public var usageUnreportedFieldShort: String {
        t(en: "Unreported field", zhHans: "未上报字段", zhHant: "未上報欄位", ja: "未報告フィールド", de: "Nicht gemeldet")
    }
    public var usageHabitMetadataOfflineMeta: String {
        t(en: "Metadata offline", zhHans: "元信息离线", zhHant: "中繼資料離線", ja: "メタデータ未取得", de: "Metadaten offline")
    }
    public var usageHabitPricingIncompleteMeta: String {
        t(en: "Incomplete pricing", zhHans: "定价未覆盖", zhHant: "定價未覆蓋", ja: "価格未カバー", de: "Preise unvollständig")
    }
    public func usageHabitUnpricedCountMeta(_ count: Int) -> String {
        t(
            en: "\(count) unpriced",
            zhHans: "\(count) 条未定价",
            zhHant: "\(count) 筆未定價",
            ja: "未価格 \(count) 件",
            de: "\(count) ohne Preis"
        )
    }

    // 4. Pulse Trend Chart
    public var usageTrendMetricCost: String {
        t(en: "Cost", zhHans: "成本", zhHant: "成本", ja: "コスト", de: "Kosten")
    }
    public var usageTrendMetricRequests: String {
        t(en: "Requests", zhHans: "请求", zhHant: "請求", ja: "リクエスト", de: "Anfragen")
    }
    public var usageTrendMetricTokens: String { "Tokens" }
    public var usageTrendMetricHitRate: String {
        t(en: "Hit", zhHans: "命中", zhHant: "命中", ja: "命中率", de: "Treffer")
    }
    public var usageTrendChartStyleBar: String {
        t(en: "Bar", zhHans: "柱状", zhHant: "柱狀", ja: "棒", de: "Balken")
    }
    public var usageTrendChartStyleCurve: String {
        t(en: "Curve", zhHans: "曲线", zhHant: "曲線", ja: "曲線", de: "Kurve")
    }
    public var usageTrendFocusBucketHint: String {
        t(
            en: "Click bucket to focus · Click again or Esc to clear",
            zhHans: "点击柱/点聚焦该时段 · 再次点击或按 Esc 清除",
            zhHant: "點擊柱/點聚焦該時段 · 再次點擊或按 Esc 清除",
            ja: "クリックで時間帯を絞り込み・再クリックまたは Esc で解除",
            de: "Klick fokussiert Zeitfenster · Erneut klicken oder Esc zum Lösen"
        )
    }
    public var usageTrendUnpricedDashedHint: String {
        t(
            en: "Amber dashed bar indicates unpriced requests in this slot (cost Fail-Closed)",
            zhHans: "琥珀虚线柱表示该时段含未定价请求（金额按 Fail-Closed 隔离）",
            zhHant: "琥珀虛線柱表示該時段含未定價請求（金額按 Fail-Closed 隔離）",
            ja: "琥珀色の破線バーは未価格リクエストを含む時間帯です（Fail-Closed 隔離）",
            de: "Gestrichelter Balken zeigt unbepreiste Anfragen (Fail-Closed)"
        )
    }
    public var usageTrendAlertBucketHint: String {
        t(
            en: "Alert: >200K long-context tier or cache hit rate <60%",
            zhHans: "异常时段：含 >200K 超档请求或缓存命中率 <60%",
            zhHant: "異常時段：含 >200K 超檔請求或快取命中率 <60%",
            ja: "警告：>200K 長文またはキャッシュ命中率 60% 未満",
            de: "Warnung: >200K-Langkontext oder Cache-Trefferrate <60 %"
        )
    }
    public var usageTrendEmptyBucketNote: String {
        t(
            en: "0 requests in this slot",
            zhHans: "该时段无请求",
            zhHant: "該時段無請求",
            ja: "この時間帯のリクエストなし",
            de: "Keine Anfragen in diesem Zeitfenster"
        )
    }

    // 5. Exploration Section (Outlier Distribution + Activity Rhythm, C3/C4/C8)
    public var usageExploreOutlierDistribution: String {
        t(en: "Outliers", zhHans: "离群分布", zhHant: "離群分佈", ja: "外れ値分布", de: "Ausreißer")
    }
    public var usageExploreActivityRhythm: String {
        t(en: "Activity Rhythm", zhHans: "活跃节奏", zhHant: "活躍節奏", ja: "稼働リズム", de: "Aktivitätsrhythmus")
    }
    public func usageExploreLensLabel(_ lens: UsageExploreLens) -> String {
        switch lens {
        case .scatter:
            return usageExploreOutlierDistribution
        case .activity:
            return usageExploreActivityRhythm
        }
    }
    public var usageScatterBySession: String {
        t(en: "By Session", zhHans: "按会话", zhHant: "按會話", ja: "セッション別", de: "Pro Sitzung")
    }
    public var usageScatterByRequest: String {
        t(en: "By Request", zhHans: "按单次", zhHant: "按單次", ja: "リクエスト別", de: "Pro Anfrage")
    }
    public var usageScatterMetadataOfflineLockedHint: String {
        t(
            en: "Session metadata offline · Locked to per-request view",
            zhHans: "会话元信息离线 · 已锁定按单次请求视图",
            zhHant: "會話中繼資料離線 · 已鎖定按單次請求檢視",
            ja: "セッションメタデータ未取得のためリクエスト別に固定",
            de: "Sitzungsmetadaten offline · Auf Einzelanfragen fixiert"
        )
    }
    public var usageScatterClickInspectHint: String {
        t(en: "Click to inspect details", zhHans: "点击查看详情", zhHant: "點擊檢視詳情", ja: "クリックで詳細を表示", de: "Klicken für Details")
    }

    public var usageHeatmapByCost: String {
        t(en: "By Cost", zhHans: "按成本", zhHant: "按成本", ja: "コスト別", de: "Nach Kosten")
    }
    public var usageHeatmapByTokens: String {
        t(en: "By Tokens", zhHans: "按 Tokens", zhHant: "按 Tokens", ja: "Tokens 別", de: "Nach Tokens")
    }
    public func usageHeatmapMetricLabel(_ metric: UsageHeatmapMetric) -> String {
        switch metric {
        case .cost:
            return usageHeatmapByCost
        case .tokens:
            return usageHeatmapByTokens
        }
    }
    public func usageHeatmapMetricShortLabel(_ metric: UsageHeatmapMetric) -> String {
        switch metric {
        case .cost:
            return usageTrendMetricCost
        case .tokens:
            return "Tokens"
        }
    }
    public var usageHeatmapByHour: String {
        t(en: "By Hour", zhHans: "按小时", zhHant: "按小時", ja: "時間別", de: "Stündlich")
    }
    public var usageHeatmapByDay: String {
        t(en: "By Day", zhHans: "按日", zhHant: "按日", ja: "日別", de: "Täglich")
    }
    public func usageHeatmapModeShortLabel(_ mode: UsageActivityViewMode) -> String {
        switch mode {
        case .weekdayHour:
            return usageHeatmapByHour
        case .calendar24Weeks:
            return usageHeatmapByDay
        }
    }
    public var usageHeatmapHistoricalRhythmBadge: String {
        t(en: "Historical Rhythm", zhHans: "历史节律", zhHant: "歷史節律", ja: "履歴リズム", de: "Historischer Rhythmus")
    }
    public var usageHeatmapHistoricalRhythmHelp: String {
        t(
            en: "Displays 12-week and 7×12 historical activity rhythm across all local telemetry. Clicking an active cell outside the current range switches the time window automatically.",
            zhHans: "展示全量本地历史的 7×12 时段矩阵与 12 周日历节律；点击当前时间窗外的活跃格将自动切换顶部时间段并下钻请求明细。",
            zhHant: "顯示全量本機歷史的 7×12 時段矩陣與 12 週日曆節律；點擊目前時間視窗外的活躍格將自動切換頂部時間段並下鑽請求明細。",
            ja: "全ローカル履歴の 7×12 時間帯と 12 週リズムを表示します。期間外セルをクリックすると期間を自動切替して明細を開きます。",
            de: "Zeigt den historischen 7×12- und 12-Wochen-Rhythmus. Ein Klick außerhalb des Zeitfensters wechselt automatisch den Zeitraum."
        )
    }
    public var usageBurnRateLive5hPrefix: String {
        t(en: "Live 5h", zhHans: "实时 5h", zhHant: "即時 5h", ja: "直近 5h", de: "Live 5h")
    }
    public var usageBurnRateAboveP90Badge: String { ">P90" }
    public func usageBurnRateLive5hSummary(
        requests: String,
        costOrDash: String,
        isLivePrefix: Bool,
        isAboveP90: Bool
    ) -> String {
        let prefix = isLivePrefix ? usageBurnRateLive5hPrefix : "5h"
        let base = t(
            en: "\(prefix) · \(requests) req · \(costOrDash)",
            zhHans: "\(prefix) · \(requests) 次 · \(costOrDash)",
            zhHant: "\(prefix) · \(requests) 次 · \(costOrDash)",
            ja: "\(prefix) · \(requests) 件 · \(costOrDash)",
            de: "\(prefix) · \(requests) Anfr. · \(costOrDash)"
        )
        guard isAboveP90 else { return base }
        return t(
            en: "\(base) (>P90)",
            zhHans: "\(base)（>P90）",
            zhHant: "\(base)（>P90）",
            ja: "\(base)（>P90）",
            de: "\(base) (>P90)"
        )
    }
    public var usageHeatmapUnpricedCellValue: String {
        t(en: "— (Unpriced)", zhHans: "—（未定价）", zhHant: "—（未定價）", ja: "—（未価格）", de: "— (Ohne Preis)")
    }
    public var usageHeatmapUnpricedAmberHint: String {
        t(
            en: "Amber cell contains only unpriced requests (cost Fail-Closed)",
            zhHans: "琥珀色格仅含未定价请求（成本按 Fail-Closed 隔离）",
            zhHant: "琥珀色格僅含未定價請求（成本按 Fail-Closed 隔離）",
            ja: "琥珀色セルは未価格リクエストのみを含みます（Fail-Closed 隔離）",
            de: "Bernsteinfarbene Zelle enthält nur unbepreiste Anfragen (Fail-Closed)"
        )
    }
    public var usageHeatmapClickDrillHint: String {
        t(en: "Click to inspect requests", zhHans: "点击下钻请求明细", zhHant: "點擊下鑽請求明細", ja: "クリックでリクエスト明細へ", de: "Klicken für Anfragedetails")
    }
    public func usageHeatmapDrillChipLabel(_ filter: UsageHeatmapDrillFilter) -> String {
        switch filter {
        case .calendarDay(let dayKey):
            return t(
                en: "Date \(dayKey)",
                zhHans: "日期 \(dayKey)",
                zhHant: "日期 \(dayKey)",
                ja: "日付 \(dayKey)",
                de: "Datum \(dayKey)"
            )
        case .weekdayHourPair(let weekday, let hourPairStart):
            let clampedStart = min(max(0, hourPairStart), 22)
            let clampedEnd = min(24, clampedStart + 2)
            let startStr = clampedStart < 10 ? "0\(clampedStart):00" : "\(clampedStart):00"
            let endStr = clampedEnd < 10 ? "0\(clampedEnd):00" : "\(clampedEnd):00"
            return "\(usageActivityWeekdayFull(weekday)) \(startStr)–\(endStr)"
        }
    }

    // 6. Attribution Section
    public var usageAttributionTitle: String {
        t(en: "Attribution", zhHans: "归因", zhHant: "歸因", ja: "要因内訳", de: "Zuordnung")
    }
    public func usageAttributionLensTitle(_ lens: UsageAttributionLens) -> String {
        switch lens {
        case .workspaces:
            return usageAttributionLensWorkspaces
        case .models:
            return usageAttributionLensModels
        case .effortTiers:
            return usageAttributionLensEffortTiers
        case .clientSurfaces:
            return usageAttributionLensClientSurfaces
        }
    }
    public var usageEffortStandardUnspecified: String {
        usageEffortTierLabel(.standard)
    }
    public var usageWorkspaceOfflineUnassigned: String {
        t(
            en: "Unassigned (Metadata Offline)",
            zhHans: "未归属（元信息离线）",
            zhHant: "未歸屬（中繼資料離線）",
            ja: "未割当（メタデータ未取得）",
            de: "Nicht zugeordnet (Metadaten offline)"
        )
    }
    public func usageAttributionWorkspaceSubtitle(
        sessions: Int,
        requests: String,
        longContextCount: Int,
        unpricedCount: Int,
        hasMetadata: Bool
    ) -> String {
        if !hasMetadata {
            if unpricedCount > 0 {
                return t(
                    en: "\(requests) req · \(unpricedCount) unpriced",
                    zhHans: "\(requests) 请求 · \(unpricedCount) 未定价",
                    zhHant: "\(requests) 請求 · \(unpricedCount) 未定價",
                    ja: "\(requests) 件・未価格 \(unpricedCount)",
                    de: "\(requests) Anfr. · \(unpricedCount) ohne Preis"
                )
            }
            return t(
                en: "\(requests) req",
                zhHans: "\(requests) 请求",
                zhHant: "\(requests) 請求",
                ja: "\(requests) 件",
                de: "\(requests) Anfr."
            )
        }
        if longContextCount > 0 {
            return t(
                en: "\(sessions) sess · \(longContextCount) >200K",
                zhHans: "\(sessions) 会话 · \(longContextCount) 次超限",
                zhHant: "\(sessions) 會話 · \(longContextCount) 次超限",
                ja: "\(sessions) セッション・>200K \(longContextCount) 件",
                de: "\(sessions) Sitz. · \(longContextCount)× >200K"
            )
        }
        return t(
            en: "\(sessions) sess · \(requests) req",
            zhHans: "\(sessions) 会话 · \(requests) 请求",
            zhHant: "\(sessions) 會話 · \(requests) 請求",
            ja: "\(sessions) セッション・\(requests) 件",
            de: "\(sessions) Sitz. · \(requests) Anfr."
        )
    }
    public func usageAttributionModelSubtitle(
        requests: String,
        speedText: String?,
        hitPctText: String?,
        isUnpriced: Bool
    ) -> String {
        let reqPart = t(
            en: "\(requests) req",
            zhHans: "\(requests) 请求",
            zhHant: "\(requests) 請求",
            ja: "\(requests) 件",
            de: "\(requests) Anfr."
        )
        if isUnpriced {
            return "\(reqPart) · \(usageHeroUnpricedLabel)"
        }
        var parts = [reqPart]
        if let speedText, !speedText.isEmpty, speedText != "—" {
            parts.append(speedText)
        }
        if let hitPctText, !hitPctText.isEmpty, hitPctText != "—" {
            parts.append(usageHabitCacheHitMeta(hitPctText))
        }
        return parts.joined(separator: " · ")
    }
    public func usageAttributionEffortSubtitle(requests: String, thinkingPctText: String?) -> String {
        if let thinkingPctText {
            return t(
                en: "\(requests) req · Thinking \(thinkingPctText)",
                zhHans: "\(requests) 请求 · 思考 \(thinkingPctText)",
                zhHant: "\(requests) 請求 · 思考 \(thinkingPctText)",
                ja: "\(requests) 件・思考 \(thinkingPctText)",
                de: "\(requests) Anfr. · Denken \(thinkingPctText)"
            )
        }
        return t(
            en: "\(requests) req · Unreported field",
            zhHans: "\(requests) 请求 · 未上报字段",
            zhHant: "\(requests) 請求 · 未上報欄位",
            ja: "\(requests) 件・未報告フィールド",
            de: "\(requests) Anfr. · Nicht gemeldet"
        )
    }
    public func usageAttributionClientSubtitle(
        requests: String,
        sessions: Int,
        subagents: Int,
        hasMetadata: Bool
    ) -> String {
        if !hasMetadata {
            return t(
                en: "\(requests) req",
                zhHans: "\(requests) 请求",
                zhHant: "\(requests) 請求",
                ja: "\(requests) 件",
                de: "\(requests) Anfr."
            )
        }
        if subagents > 0 {
            return t(
                en: "\(requests) req · \(subagents) subagents",
                zhHans: "\(requests) 请求 · \(subagents) 子 Agent",
                zhHant: "\(requests) 請求 · \(subagents) 子 Agent",
                ja: "\(requests) 件・サブ \(subagents) 件",
                de: "\(requests) Anfr. · \(subagents) Subagenten"
            )
        }
        return t(
            en: "\(requests) req · \(sessions) sess",
            zhHans: "\(requests) 请求 · \(sessions) 会话",
            zhHant: "\(requests) 請求 · \(sessions) 會話",
            ja: "\(requests) 件・\(sessions) セッション",
            de: "\(requests) Anfr. · \(sessions) Sitz."
        )
    }
    public var usageAttributionDrillRequestsHelp: String {
        t(
            en: "Filter requests by this attribute",
            zhHans: "切到请求明细并按此项筛选",
            zhHant: "切到請求明細並按此項篩選",
            ja: "この項目でリクエストを絞り込む",
            de: "Anfragen nach diesem Merkmal filtern"
        )
    }

    // 7. Sessions List, Requests List & Detail Views (C6/C8/B8/B9 + 900ms Hitstop)
    public var usageSessionsBucketActiveWholeSessionNote: String {
        t(
            en: "Active in focused slot · Full-session totals",
            zhHans: "时段活跃会话 · 整会话累计",
            zhHant: "時段活躍會話 · 整會話累計",
            ja: "選択時間帯に稼働・セッション全体累計",
            de: "Im Zeitfenster aktiv · Gesamtsitzung"
        )
    }
    public func usageSessionsCountSummary(_ count: Int) -> String {
        t(
            en: count == 1 ? "1 session" : "\(count) sessions",
            zhHans: "\(count) 个会话",
            zhHant: "\(count) 個會話",
            ja: "\(count) セッション",
            de: count == 1 ? "1 Sitzung" : "\(count) Sitzungen"
        )
    }
    public var usageSessionsMetadataOfflineTitle: String {
        t(
            en: "Session Metadata Offline",
            zhHans: "会话元信息离线",
            zhHant: "會話中繼資料離線",
            ja: "セッションメタデータ未取得",
            de: "Sitzungsmetadaten offline"
        )
    }
    public var usageSessionsMetadataOfflineMessage: String {
        t(
            en: "Session titles, project attribution, and subagent trees are unavailable without the summary database. Per-request telemetry remains available.",
            zhHans: "当前未读取到会话摘要库，无法还原会话树、项目归属与子 Agent 关系；单次请求明细仍可正常查看。",
            zhHant: "目前未讀取到會話摘要庫，無法還原會話樹、專案歸屬與子 Agent 關係；單次請求明細仍可正常檢視。",
            ja: "サマリーDBを取得できないためセッションツリーとプロジェクト帰属を表示できません。リクエスト明細は利用可能です。",
            de: "Sitzungsbäume und Projektzuordnung sind ohne Übersichts-DB nicht verfügbar. Einzelanfragen bleiben einsehbar."
        )
    }
    public var usageSessionsMetadataOfflineInspectRequests: String {
        t(en: "View Requests", zhHans: "查看请求", zhHant: "檢視請求", ja: "リクエストを表示", de: "Anfragen anzeigen")
    }
    public var usageSessionsEmptyMatchedTitle: String {
        t(en: "No Matching Sessions", zhHans: "无匹配会话", zhHant: "無符合會話", ja: "一致するセッションなし", de: "Keine passenden Sitzungen")
    }

    public func usageRequestDiagnosticFilterLabel(_ filter: UsageRequestDiagnosticFilter) -> String {
        switch filter {
        case .all:
            return t(en: "All", zhHans: "全部", zhHant: "全部", ja: "すべて", de: "Alle")
        case .longContext:
            return ">200K"
        case .lowCache:
            return t(en: "Low Cache", zhHans: "缓存低效", zhHant: "快取低效", ja: "低キャッシュ効率", de: "Niedriger Cache")
        case .highThinking:
            return t(en: "High Thinking", zhHans: "高思考", zhHant: "高思考", ja: "高思考比率", de: "Hoher Denkanteil")
        case .unpriced:
            return usageHeroUnpricedLabel
        }
    }
    public func usageRequestDiagnosticFilterHelp(_ filter: UsageRequestDiagnosticFilter) -> String {
        switch filter {
        case .all:
            return t(
                en: "Show all requests in scope",
                zhHans: "显示当前范围内的全部请求",
                zhHant: "顯示目前範圍內的全部請求",
                ja: "対象範囲の全リクエストを表示",
                de: "Alle Anfragen im Bereich anzeigen"
            )
        case .longContext:
            return t(
                en: "Prompt exceeds 200K tokens",
                zhHans: "单次上下文超过 200K tokens",
                zhHant: "單次上下文超過 200K tokens",
                ja: "プロンプト 200K トークン超",
                de: "Prompt >200K Tokens"
            )
        case .lowCache:
            return t(
                en: "Cache hit rate below 60%",
                zhHans: "缓存命中率低于 60%",
                zhHant: "快取命中率低於 60%",
                ja: "キャッシュ命中率 60% 未満",
                de: "Cache-Trefferrate <60 %"
            )
        case .highThinking:
            return t(
                en: "Thinking share >=50% of output",
                zhHans: "思考 Token 占输出 ≥50%",
                zhHant: "思考 Token 佔輸出 ≥50%",
                ja: "思考トークン比率 50% 以上",
                de: "Denkanteil ≥50 % der Ausgabe"
            )
        case .unpriced:
            return t(
                en: "Model rate unavailable (Fail-Closed)",
                zhHans: "未匹配模型费率（Fail-Closed）",
                zhHant: "未符合模型費率（Fail-Closed）",
                ja: "モデル単価未登録（Fail-Closed）",
                de: "Kein Modelltarif (Fail-Closed)"
            )
        }
    }
    public var usageRequestSearchPlaceholder: String {
        t(
            en: "Filter model, session ID, or #step…",
            zhHans: "筛选模型、会话 ID 或 #步序…",
            zhHant: "篩選模型、會話 ID 或 #步序…",
            ja: "モデル・セッションID・#ステップで検索…",
            de: "Modell, Sitzungs-ID oder #Schritt filtern…"
        )
    }
    public var usageRequestSearchClearHelp: String {
        t(en: "Clear search query", zhHans: "清空搜索条件", zhHant: "清空搜尋條件", ja: "検索語句をクリア", de: "Suchbegriff löschen")
    }
    public var usageRequestColInputCacheRead: String {
        t(en: "Fresh / Cache Read", zhHans: "新输入 / 缓存读", zhHant: "新輸入 / 快取讀", ja: "新規 / キャッシュ読", de: "Neu / Cache-Lesen")
    }
    public var usageRequestColSpeedTTFT: String {
        t(en: "Speed · TTFT", zhHans: "速度 · TTFT", zhHant: "速率 · TTFT", ja: "速度・TTFT", de: "Tempo · TTFT")
    }

    public var usageSessionDetailStepSpeedFirstTokenLabel: String {
        t(en: "Speed · TTFT", zhHans: "速度 · 首字", zhHant: "速率 · 首字", ja: "速度・初回", de: "Tempo · TTFT")
    }
    public func usageSessionDetailStepSpeedFirstTokenValue(speed: String?, ttft: String?) -> String {
        let s = speed?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tVal = ttft?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanSpeed = (s.isEmpty || s == "—") ? nil : s
        let cleanTTFT = (tVal.isEmpty || tVal == "—") ? nil : tVal
        if cleanSpeed == nil && cleanTTFT == nil {
            return "—"
        }
        return "\(cleanSpeed ?? "—") · \(cleanTTFT ?? "—")"
    }
    public var usageSessionDetailPeakContextShort: String {
        t(en: "Peak Context", zhHans: "峰值上下文", zhHant: "峰值上下文", ja: "最大コンテキスト", de: "Max. Kontext")
    }
    public var usageSessionDetailContextThreshold200K: String {
        t(en: "200K Tier", zhHans: "200K 阶梯线", zhHant: "200K 階梯線", ja: "200K 境界線", de: "200K-Schwelle")
    }
    public var usageSessionDetailActorFilteredBadge: String {
        t(en: "Filtered", zhHans: "已筛选", zhHant: "已篩選", ja: "絞込中", de: "Gefiltert")
    }

    public var usageHitstopCopiedShort: String {
        t(en: "Copied", zhHans: "已复制", zhHant: "已複製", ja: "コピー済み", de: "Kopiert")
    }
    public func usageHitstopConfirmedLabel(_ target: UsageHitstopTarget) -> String {
        switch target {
        case .rescan:
            return usageScanConfirmedShort
        case .refreshPrices:
            return usagePricingConfirmedShort
        case .copySessionID:
            return t(en: "ID Copied", zhHans: "已复制 ID", zhHant: "已複製 ID", ja: "ID コピー済み", de: "ID kopiert")
        case .copySessionSummary:
            return t(en: "Summary Copied", zhHans: "已复制摘要", zhHant: "已複製摘要", ja: "概要コピー済み", de: "Kopiert")
        case .copyStepSummary:
            return t(en: "Step Copied", zhHans: "已复制此步", zhHant: "已複製此步", ja: "ステップコピー済み", de: "Schritt kopiert")
        case .copyRequestJSON:
            return t(en: "JSON Copied", zhHans: "已复制 JSON", zhHant: "已複製 JSON", ja: "JSON コピー済み", de: "JSON kopiert")
        case .copyRequestField, .copyActivityCell:
            return usageHitstopCopiedShort
        }
    }
    public func usageDetailBackButtonLabel(_ tab: UsageViewTab) -> String {
        switch tab {
        case .overview:
            return usageHeaderTabOverview
        case .sessions:
            return usageTabSessionsTitle
        case .requests:
            return usageTabRequestsShortTitle
        }
    }
    public var usageDetailBackGenericLabel: String {
        t(en: "Back", zhHans: "返回", zhHant: "返回", ja: "戻る", de: "Zurück")
    }

    // MARK: - Proxy Sentinel Monitor & Leak Guard

    public var sentinelConfigureProxy: String { t(en: "Configure", zhHans: "配置代理", zhHant: "設定代理", ja: "プロキシ設定", de: "Konfigurieren") }
    public var sentinelConfigureProxyHelp: String { t(en: "Open proxy connection settings", zhHans: "打开代理连接配置", zhHant: "開啟代理連線設定", ja: "プロキシ接続設定を開く", de: "Proxy-Verbindungseinstellungen öffnen") }
    public var sentinelConfigSheetTitle: String { t(en: "Proxy Configuration", zhHans: "代理连接配置", zhHant: "代理連線設定", ja: "プロキシ設定", de: "Proxy-Konfiguration") }
    public var sentinelSaveAndProbe: String { t(en: "Done & Probe", zhHans: "完成并探测", zhHant: "完成並探測", ja: "完了して計測", de: "Fertig & Prüfen") }
    public var sentinelRunSweep: String { t(en: "Probe All", zhHans: "全部探测", zhHant: "全部探測", ja: "一括計測", de: "Alle prüfen") }
    public var sentinelRunSweepHelp: String { t(en: "Stagger-probe each enabled endpoint sequentially to avoid proxy tunnel contention", zhHans: "错峰逐项探测各已启用节点与出口状态，避免同时探测互相干扰延迟", zhHant: "錯峰逐項探測各已啟用節點與出口狀態，避免同時探測互相干擾延遲", ja: "各エンドポイントを順番にずらして計測し、プロキシ競合による遅延の偏りを防ぎます", de: "Prüft aktivierte Endpunkte nacheinander mit Pause, um Proxy-Konkurrenz zu vermeiden") }
    public var sentinelSweepingShort: String { t(en: "Probing…", zhHans: "探测中…", zhHant: "探測中…", ja: "計測中…", de: "Prüfe…") }
    public var sentinelSectionAIServices: String { t(en: "AI Services Latency & History", zhHans: "AI 服务连通与延迟记录", zhHant: "AI 服務連通與延遲記錄", ja: "AIサービス遅延・履歴", de: "KI-Dienste Latenz & Verlauf") }
    public var sentinelSectionLeakGuard: String { t(en: "Egress Identity & Leak Sentinel", zhHans: "出口身份与泄漏哨兵", zhHant: "出口身分與洩漏哨兵", ja: "出口ID・リーク監視", de: "Exit-Identität & Leak-Wächter") }
    public var sentinelReprobeServiceHelp: String { t(en: "Re-probe this service only", zhHans: "仅重测当前服务", zhHant: "僅重測目前服務", ja: "このサービスのみ再計測", de: "Nur diesen Dienst neu prüfen") }
    public var sentinelStatusUntested: String { t(en: "Untested", zhHans: "未测", zhHant: "未測", ja: "未計測", de: "Ungeprüft") }
    public var sentinelStatusRestricted: String { t(en: "403 Blocked", zhHans: "403 受限", zhHant: "403 受限", ja: "403 制限", de: "403 Gesperrt") }
    public var sentinelStatusUnreachable: String { t(en: "Offline", zhHans: "不可达", zhHant: "不可達", ja: "到達不可", de: "Offline") }
    public var sentinelZeroKeyHint: String { t(en: "Zero API keys · Public endpoints", zhHans: "零 Key / 零 Token 消耗", zhHant: "零 Key / 零 Token 消耗", ja: "APIキー不要・公開エンドポイント", de: "Ohne API-Key · Öffentliche Endpunkte") }
    public var sentinelChartEmpty: String { t(en: "Run a probe to record latency history", zhHans: "点击「全部探测」后开始记录延迟曲线", zhHant: "點擊「全部探測」後開始記錄延遲曲線", ja: "計測を実行すると遅延履歴が記録されます", de: "Prüfung starten, um Latenzverlauf aufzuzeichnen") }
    public var sentinelClearHistory: String { t(en: "Clear History", zhHans: "清空记录", zhHant: "清空記錄", ja: "履歴を消去", de: "Verlauf löschen") }
    public var sentinelRangeRecent: String { t(en: "Recent", zhHans: "近期", zhHant: "近期", ja: "直近", de: "Aktuell") }
    public var sentinelRange1h: String { "1h" }
    public var sentinelRange24h: String { "24h" }
    public var sentinelRange7d: String { "7d" }

    public func sentinelRangeLabel(_ range: ProxyMonitorTimeRange) -> String {
        switch range {
        case .recent: return sentinelRangeRecent
        case .hour1: return sentinelRange1h
        case .hours24: return sentinelRange24h
        case .days7: return sentinelRange7d
        }
    }

    public var sentinelMonitorSection: String { t(en: "Sentinel Schedule", zhHans: "哨兵自动巡检", zhHant: "哨兵自動巡檢", ja: "自動巡回スケジュール", de: "Automatische Prüfung") }
    public var sentinelMonitorIntervalLabel: String { t(en: "Auto Probe Cadence", zhHans: "后台巡检频率", zhHant: "背景巡檢頻率", ja: "自動巡回間隔", de: "Prüfintervall") }
    public var sentinelMonitorIntervalHelp: String { t(en: "Periodically checks AI services & proxy health; pauses automatically during sleep", zhHans: "后台定期检测连通性与出口状态，系统休眠自动暂停，网卡变化自动复检", zhHant: "背景定期檢測連通性與出口狀態，系統休眠自動暫停，網卡變化自動複檢", ja: "定期的に接続状態を確認します（スリープ中は自動停止）", de: "Prüft regelmäßig die Verbindung; pausiert im Ruhezustand automatisch") }

    public func sentinelMonitorIntervalTitle(_ interval: ProxyMonitorInterval) -> String {
        switch interval {
        case .off: return t(en: "Manual", zhHans: "仅手动", zhHant: "僅手動", ja: "手動のみ", de: "Manuell")
        case .minutes1: return t(en: "1 min", zhHans: "1 分钟", zhHant: "1 分鐘", ja: "1 分", de: "1 Min")
        case .minutes5: return t(en: "5 min", zhHans: "5 分钟", zhHant: "5 分鐘", ja: "5 分", de: "5 Min")
        case .minutes15: return t(en: "15 min", zhHans: "15 分钟", zhHant: "15 分鐘", ja: "15 分", de: "15 Min")
        case .minutes30: return t(en: "30 min", zhHans: "30 分钟", zhHant: "30 分鐘", ja: "30 分", de: "30 Min")
        }
    }

    // MARK: - Separated Sentinel Sections, Categorized Targets & Route Path

    public var sentinelTabConnectivity: String { t(en: "Connectivity", zhHans: "连通探测", zhHant: "連通探測", ja: "接続計測", de: "Verbindung") }
    public var sentinelTabRoutePath: String { t(en: "Route Path", zhHans: "链路追踪", zhHant: "鏈路追蹤", ja: "経路解析", de: "Routenpfad") }
    public var sentinelTabLeakAudit: String { t(en: "Leak Security", zhHans: "泄漏安全", zhHant: "洩漏安全", ja: "リーク診断", de: "Leak-Schutz") }
    public var sentinelNodesLedgerTitle: String { t(en: "Monitored Endpoints", zhHans: "监测节点", zhHant: "監測節點", ja: "監視エンドポイント", de: "Überwachte Endpunkte") }
    public var sentinelPostureSmooth: String { t(en: "Connection steady · low latency", zhHans: "连通顺畅 · 延迟稳定", zhHant: "連通順暢 · 延遲穩定", ja: "接続良好・低遅延", de: "Verbindung stabil · geringe Latenz") }
    public var sentinelPostureUntested: String { t(en: "Awaiting first connectivity sample", zhHans: "尚未采集首轮连通样本", zhHant: "尚未採集首輪連通樣本", ja: "初回計測待機中", de: "Wartet auf erste Messung") }
    public var sentinelMetricsHelpLabel: String { t(en: "Latency methodology", zhHans: "指标与错峰探测说明", zhHant: "指標與錯峰探測說明", ja: "計測方式と指標の説明", de: "Messmethodik & Kennzahlen") }
    public var sentinelMetricsHelpTitle: String { t(en: "Paced Probing & Metrics", zhHans: "错峰探测与统计口径", zhHant: "錯峰探測與統計口徑", ja: "分散計測と統計基準", de: "Gestaffelte Messung & Kennzahlen") }
    public var sentinelMetricsHelpBody: String { t(en: "Endpoints are probed sequentially with a cool-down gap so proxy queues never contend. P50/P95 reflect valid handshakes in the selected window; jitter is the median delta between adjacent samples.", zhHans: "全量探测时各节点按 120ms 间隔错峰依次执行，避免同时抢占代理通道导致延迟虚高。P50/P95 统计当前窗口内有效响应，抖动为相邻样本绝对差中位数。", zhHant: "全量探測時各節點按 120ms 間隔錯峰依序執行，避免同時搶占代理通道導致延遲虛高。P50/P95 統計目前視窗內有效回應，抖動為相鄰樣本絕對差中位數。", ja: "一括計測は各エンドポイントを120ms間隔で順番に実行し、プロキシ競合による遅延誤差を防ぎます。P50/P95は選択期間内の有効応答から算出します。", de: "Endpunkte werden nacheinander mit 120ms Pause geprüft, um Proxy-Konkurrenz zu vermeiden. P50/P95 basieren auf gültigen Antworten im gewählten Zeitraum.") }
    public var sentinelRowReprobeShort: String { t(en: "Probe", zhHans: "重测", zhHant: "重測", ja: "再計測", de: "Prüfen") }
    public var sentinelRowTraceShort: String { t(en: "Trace", zhHans: "追踪", zhHant: "追蹤", ja: "経路", de: "Route") }
    public func sentinelOpenRouteForTargetHelp(_ name: String) -> String {
        t(
            en: "Open Route Path targeting \(name)",
            zhHans: "在链路追踪中打开 \(name)",
            zhHant: "在鏈路追蹤中開啟 \(name)",
            ja: "経路解析で \(name) を開く",
            de: "Routenpfad für \(name) öffnen"
        )
    }
    public func sentinelLastSettledLabel(_ time: String) -> String {
        t(
            en: "Last checked \(time)",
            zhHans: "上次探测 \(time)",
            zhHant: "上次探測 \(time)",
            ja: "最終計測 \(time)",
            de: "Zuletzt \(time)"
        )
    }

    public func sentinelCategoryFilterTitle(_ filter: ProbeCategoryFilter) -> String {
        switch filter {
        case .all: return t(en: "All", zhHans: "全部", zhHant: "全部", ja: "すべて", de: "Alle")
        case .ai: return "AI"
        case .dev: return t(en: "Dev", zhHans: "开发", zhHant: "開發", ja: "開発", de: "Entwicklung")
        case .general: return t(en: "General", zhHans: "通用", zhHant: "通用", ja: "一般", de: "Allgemein")
        case .custom: return t(en: "Custom", zhHans: "自定义", zhHant: "自訂", ja: "カスタム", de: "Eigene")
        }
    }

    public func sentinelCategoryTitle(_ category: ProbeCategory) -> String {
        switch category {
        case .ai: return "AI"
        case .dev: return t(en: "Dev", zhHans: "开发", zhHant: "開發", ja: "開発", de: "Entwicklung")
        case .general: return t(en: "General", zhHans: "通用", zhHant: "通用", ja: "一般", de: "Allgemein")
        case .custom: return t(en: "Custom", zhHans: "自定义", zhHant: "自訂", ja: "カスタム", de: "Eigene")
        }
    }

    public var sentinelManageTargets: String { t(en: "Targets", zhHans: "管理探测点", zhHant: "管理探測點", ja: "計測先管理", de: "Ziele verwalten") }
    public var sentinelManageTargetsHelp: String { t(en: "Enable presets or add custom HTTPS endpoints", zhHans: "勾选内置预设或添加自定义 HTTPS 探测地址", zhHant: "勾選內建預設或新增自訂 HTTPS 探測位址", ja: "プリセット選択やカスタムHTTPS先を追加", de: "Vorlagen aktivieren oder eigene HTTPS-Ziele hinzufügen") }
    public var sentinelTargetSheetTitle: String { t(en: "Probe Targets & Presets", zhHans: "探测点预设与自定义", zhHant: "探測點預設與自訂", ja: "計測先プリセット・カスタム", de: "Prüfziele & Vorlagen") }
    public var sentinelAddCustomSection: String { t(en: "Add Custom HTTPS Target", zhHans: "添加自定义 HTTPS 探测点", zhHant: "新增自訂 HTTPS 探測點", ja: "カスタムHTTPS計測先を追加", de: "Eigenes HTTPS-Ziel hinzufügen") }
    public var sentinelTargetNameLabel: String { t(en: "Name", zhHans: "名称", zhHant: "名稱", ja: "名前", de: "Name") }
    public var sentinelTargetURLLabel: String { t(en: "HTTPS URL", zhHans: "HTTPS 地址", zhHant: "HTTPS 位址", ja: "HTTPS URL", de: "HTTPS-URL") }
    public var sentinelTargetCategoryLabel: String { t(en: "Category", zhHans: "分类", zhHant: "分類", ja: "カテゴリ", de: "Kategorie") }
    public var sentinelTargetAddButton: String { t(en: "Add Target", zhHans: "添加探测点", zhHant: "新增探測點", ja: "追加", de: "Hinzufügen") }
    public var sentinelTargetResetPresets: String { t(en: "Reset Defaults", zhHans: "恢复默认", zhHant: "恢復預設", ja: "初期値に戻す", de: "Zurücksetzen") }
    public var sentinelTargetCatalogSection: String { t(en: "Built-in Presets & Custom Endpoints", zhHans: "内置预设与已添加探测点", zhHant: "內建預設與已新增探測點", ja: "プリセット・登録済み計測先", de: "Vorlagen & Eigene Ziele") }
    public var sentinelTargetInvalidURL: String { t(en: "Enter a valid https:// host", zhHans: "请输入有效的 https:// 域名或地址", zhHant: "請輸入有效的 https:// 網域或位址", ja: "有効な https:// アドレスを入力してください", de: "Gültige https://-Adresse eingeben") }
    public var sentinelNoTargetsInCategory: String { t(en: "No enabled probe targets in this category. Click “Targets” to add or enable.", zhHans: "当前分类下暂无已启用的探测点，可点击右上角「管理探测点」开启预设或自定义添加。", zhHant: "目前分類下暫無已啟用的探測點，可點擊右上角「管理探測點」開啟預設或自訂新增。", ja: "このカテゴリに有効な計測先がありません。「計測先管理」から追加できます。", de: "Keine aktiven Ziele in dieser Kategorie.") }
    public var sentinelDeleteTargetHelp: String { t(en: "Remove custom target", zhHans: "删除自定义探测点", zhHant: "刪除自訂探測點", ja: "カスタム計測先を削除", de: "Eigenes Ziel löschen") }

    public var sentinelRouteSectionTitle: String { t(en: "Traffic Path to VPN / Proxy Server", zhHans: "本机到 VPN / 代理服务器的链路拓扑", zhHant: "本機到 VPN / 代理伺服器的鏈路拓撲", ja: "VPN / プロキシサーバーへの通信経路", de: "Verkehrspfad zum VPN-/Proxy-Server") }
    public var sentinelRouteRefreshButton: String { t(en: "Trace Path", zhHans: "刷新链路", zhHant: "重新追蹤", ja: "経路を再解析", de: "Pfad prüfen") }
    public var sentinelRouteUntested: String { t(en: "Click “Trace Path” or “Probe All” to inspect your active NIC, TUN/VPN interface, proxy handoff, egress ASN, and edge POP.", zhHans: "点击「刷新链路」或「并发全检」，查看本机网卡、TUN/VPN 虚拟接口、代理交接、VPN 出口 ASN 与边缘机房完整链路。", zhHant: "點擊「重新追蹤」或「並發全檢」，查看本機網卡、TUN/VPN 虛擬介面、代理交接、VPN 出口 ASN 與邊緣機房完整鏈路。", ja: "「経路を再解析」でNIC・TUN/VPN・プロキシ・出口ASN・エッジPOPを確認できます。", de: "Pfad prüfen zeigt NIC, TUN/VPN, Proxy-Übergabe, Exit-ASN und Edge-POP.") }

    public func sentinelTopologyTitle(_ topology: ProxyLinkTopologyKind) -> String {
        switch topology {
        case .localLoopbackProxy:
            return t(en: "Local Proxy Tunnel (Loopback)", zhHans: "本机代理客户端接管（回环隧道）", zhHant: "本機代理用戶端接管（回環隧道）", ja: "ローカルプロキシ経由", de: "Lokaler Proxy-Tunnel")
        case .remoteProxyServer:
            return t(en: "Remote / LAN Proxy Server", zhHans: "旁路由 / 远端代理服务器", zhHant: "旁路由 / 遠端代理伺服器", ja: "リモート / LAN プロキシ", de: "Remote-/LAN-Proxy")
        case .transparentTUNOrVPN:
            return t(en: "OS-Level TUN / VPN Interface", zhHans: "系统级 TUN / VPN 虚拟网卡接管", zhHant: "系統級 TUN / VPN 虛擬網卡接管", ja: "OSレベル TUN / VPN 経路", de: "OS-TUN-/VPN-Schnittstelle")
        case .systemProxyTransparent:
            return t(en: "macOS System Proxy", zhHans: "macOS 系统代理接管", zhHant: "macOS 系統代理接管", ja: "macOS システムプロキシ", de: "macOS-Systemproxy")
        case .directPhysicalNetwork:
            return t(en: "Direct Physical Network", zhHans: "物理网卡直连（未检测到代理或 TUN）", zhHant: "實體網卡直連（未偵測到代理或 TUN）", ja: "物理NIC直接接続", de: "Direkte physische Verbindung")
        }
    }

    public var sentinelLeakTileTitle: String { t(en: "IP / DNS Leak & Dual-Path", zhHans: "IP / DNS 泄漏与双路比对", zhHant: "IP / DNS 洩漏與雙路比對", ja: "IP / DNS リーク & 二経路比較", de: "IP-/DNS-Leak & Dual-Path") }
    public var sentinelActiveLeakButton: String { t(en: "Run Dual-Path Leak Audit", zhHans: "主动双路泄漏体检", zhHant: "主動雙路洩漏體檢", ja: "二経路リーク検査を実行", de: "Dual-Path-Leak prüfen") }
    public var sentinelActiveLeakHelp: String { t(en: "Sends one direct IPv4 + IPv6 baseline request to compare against proxy egress", zhHans: "显式发起一次直连 IPv4 + IPv6 基线探测，与代理出口精确比对是否存在泄漏", zhHant: "顯式發起一次直連 IPv4 + IPv6 基線探測，與代理出口精確比對是否存在洩漏", ja: "直接IPv4/IPv6経路とプロキシ出口を比較します", de: "Vergleicht direkten IPv4/IPv6-Ausgang mit dem Proxy-Ausgang") }
    public var sentinelActiveLeakAuditing: String { t(en: "Auditing…", zhHans: "双路比对中…", zhHant: "雙路比對中…", ja: "検査中…", de: "Prüfe…") }

    public var sentinelIPv6TileTitle: String { t(en: "IPv6 Bypass Guard", zhHans: "IPv6 绕过泄漏检测", zhHant: "IPv6 繞過洩漏檢測", ja: "IPv6 バイパス監視", de: "IPv6-Bypass-Schutz") }
    public var sentinelIPv6Untested: String { t(en: "Untested", zhHans: "未检测", zhHant: "未檢測", ja: "未検査", de: "Ungeprüft") }
    public var sentinelIPv6Clean: String { t(en: "Protected", zhHans: "无泄漏", zhHant: "無洩漏", ja: "保護済み", de: "Geschützt") }
    public var sentinelIPv6LocalExposed: String { t(en: "Global IPv6 Active", zhHans: "本机含公网 IPv6", zhHant: "本機含公網 IPv6", ja: "グローバルIPv6あり", de: "Globales IPv6 aktiv") }
    public var sentinelIPv6Leaked: String { t(en: "IPv6 Leak Detected", zhHans: "IPv6 直连泄漏", zhHant: "IPv6 直連洩漏", ja: "IPv6リーク検出", de: "IPv6-Leak erkannt") }
    public var sentinelIPv6Unavailable: String { t(en: "Proxy Offline", zhHans: "通道中断", zhHant: "通道中斷", ja: "プロキシ未接続", de: "Proxy offline") }

    public var sentinelIPv6CleanDetail: String { t(en: "No unproxied direct IPv6 egress detected.", zhHans: "未发现绕过代理的直连 IPv6 出口。", zhHant: "未發現繞過代理的直連 IPv6 出口。", ja: "プロキシを迂回するIPv6出口は検出されませんでした。", de: "Kein direkter IPv6-Ausgang erkannt.") }
    public var sentinelIPv6LocalExposedDetail: String { t(en: "Active global IPv6 interface found. Run Dual-Path Audit to verify proxy captures IPv6.", zhHans: "检测到本机网卡分配了公网 IPv6，建议点击「主动双路泄漏体检」验证是否被代理接管。", zhHant: "偵測到本機網卡分配了公網 IPv6，建議點擊「主動雙路洩漏體檢」驗證是否被代理接管。", ja: "グローバルIPv6を検出。二経路検査でプロキシ経由を確認できます。", de: "Globales IPv6 gefunden. Dual-Path-Prüfung empfohlen.") }
    public var sentinelIPv6UnavailableDetail: String { t(en: "Local proxy is unreachable; remote checks paused (fail-closed).", zhHans: "本地代理端口不可达，已按 fail-closed 暂停远端探测。", zhHant: "本機代理連接埠不可達，已按 fail-closed 暫停遠端探測。", ja: "ローカルプロキシ未接続のため遠隔検査を一時停止中。", de: "Lokaler Proxy nicht erreichbar; Fernprüfung pausiert.") }

    public var sentinelDualPathIsolated: String { t(en: "Isolated", zhHans: "已隔离", zhHant: "已隔離", ja: "隔離済み", de: "Isoliert") }
    public var sentinelDualPathLeaked: String { t(en: "IP Leak!", zhHans: "检测到泄漏", zhHant: "偵測到洩漏", ja: "IPリーク検出", de: "IP-Leak!") }
    public var sentinelDualPathTransparent: String { t(en: "Transparent Exit", zhHans: "透明同出口", zhHant: "透明同出口", ja: "透過ゲートウェイ", de: "Transparenter Exit") }

    public var sentinelTimezoneTileTitle: String { t(en: "Timezone Alignment", zhHans: "时区一致性", zhHant: "時區一致性", ja: "タイムゾーン一致", de: "Zeitzonen-Abgleich") }
    public var sentinelTimezoneAligned: String { t(en: "Aligned", zhHans: "时区一致", zhHant: "時區一致", ja: "一致", de: "Übereinstimmend") }
    public var sentinelTimezoneUntested: String { t(en: "Untested", zhHans: "未检测", zhHant: "未檢測", ja: "未計測", de: "Ungeprüft") }
    public var sentinelTimezoneUnavailable: String { t(en: "Unavailable", zhHans: "出口无时区", zhHant: "出口無時區", ja: "取得不可", de: "Nicht verfügbar") }
    public var sentinelTimezoneMutedBadge: String { t(en: "Muted", zhHans: "已静音", zhHant: "已靜音", ja: "ミュート中", de: "Stumm") }
    public var sentinelTimezoneMuteAction: String { t(en: "Mute", zhHans: "静音", zhHant: "靜音", ja: "ミュート", de: "Stumm") }
    public var sentinelTimezoneUnmuteAction: String { t(en: "Unmute", zhHans: "恢复", zhHant: "恢復", ja: "解除", de: "Aktiv") }
    public var sentinelTimezoneLocalLabel: String { t(en: "Local", zhHans: "本机", zhHant: "本機", ja: "ローカル", de: "Lokal") }
    public var sentinelTimezoneEgressLabel: String { t(en: "Egress", zhHans: "出口", zhHant: "出口", ja: "出口", de: "Ausgang") }

    public func sentinelTimezoneDeltaBadge(hours: Int) -> String {
        t(en: "Δ \(hours)h", zhHans: "偏差 \(hours)h", zhHant: "偏差 \(hours)h", ja: "差 \(hours)h", de: "Δ \(hours)h")
    }

    public var sentinelEventsTileTitle: String { t(en: "Recent Changes & Alerts", zhHans: "近期状态变更与告警", zhHant: "近期狀態變更與告警", ja: "最近の変動・アラート", de: "Letzte Ereignisse") }
    public var sentinelEventsEmpty: String { t(en: "No anomalies or node drifts recorded yet.", zhHans: "暂无异常断连或节点漂移记录。", zhHant: "暫無異常斷連或節點漂移記錄。", ja: "異常やノード変動はまだありません。", de: "Keine Ausfälle oder Drift-Ereignisse.") }

    public var menuBarShortOffline: String { t(en: "Offline", zhHans: "离线", zhHant: "離線", ja: "切断", de: "Offline") }
    public var menuBarShortLeak: String { t(en: "Leak", zhHans: "泄漏", zhHant: "洩漏", ja: "リーク", de: "Leak") }
    public var menuBarSentinelTitle: String { t(en: "AI Services", zhHans: "AI 服务连通", zhHant: "AI 服務連通", ja: "AIサービス", de: "KI-Dienste") }

    public func sentinelAlertBannerTitle(for cause: ProxyAlertCause) -> String {
        switch cause {
        case .proxyUnreachable:
            return t(en: "Local proxy unreachable", zhHans: "本地代理端口不可达", zhHant: "本機代理連接埠不可達", ja: "ローカルプロキシ未接続", de: "Lokaler Proxy nicht erreichbar")
        case .proxyHTTPOnly:
            return t(en: "HTTP-only port detected", zhHans: "检测到纯 HTTP 端口（需 SOCKS5）", zhHant: "偵測到純 HTTP 連接埠（需 SOCKS5）", ja: "HTTP専用ポートを検出", de: "Nur HTTP-Port erkannt")
        case .ipv6Leak:
            return t(en: "IPv6 bypass leak detected", zhHans: "警告：检测到 IPv6 绕过代理泄漏", zhHant: "警告：偵測到 IPv6 繞過代理洩漏", ja: "警告：IPv6バイパスリーク検出", de: "Warnung: IPv6-Bypass-Leak erkannt")
        case .dualPathLeak:
            return t(en: "Proxy IP leak detected", zhHans: "警告：代理出口与本机直连 IP 一致", zhHant: "警告：代理出口與本機直連 IP 一致", ja: "警告：プロキシ出口が直接IPと一致", de: "Warnung: Proxy-IP entspricht direkter IP")
        case .egressBlockedRegion:
            return t(en: "Egress region blocked (CN)", zhHans: "警告：出口落入受限国内地区", zhHant: "警告：出口落入受限地區", ja: "警告：制限地域からの出口を検出", de: "Warnung: Blockierte Exit-Region")
        case .egressRestrictedRegion:
            return t(en: "Egress region restricted", zhHans: "出口地区可能受部分 AI 限制", zhHant: "出口地區可能受部分 AI 限制", ja: "出口地域が制限対象の可能性", de: "Exit-Region ggf. eingeschränkt")
        case .serviceOutage:
            return t(en: "AI service connectivity degraded", zhHans: "部分或全部 AI 服务不可达", zhHant: "部分或全部 AI 服務不可達", ja: "AIサービスへの接続が低下", de: "KI-Dienste nicht erreichbar")
        case .serviceRestricted:
            return t(en: "AI service returned 403 block", zhHans: "检测到 AI 服务区域/风控拦截 (403)", zhHant: "偵測到 AI 服務區域/風控攔截 (403)", ja: "AIサービスが403制限を返却", de: "KI-Dienst meldet 403-Sperre")
        case .highLatency:
            return t(en: "High latency detected", zhHans: "检测到代理节点延迟偏高", zhHant: "偵測到代理節點延遲偏高", ja: "高レイテンシを検出", de: "Hohe Latenz erkannt")
        case .timezoneMismatch:
            return t(en: "Local & egress timezone mismatch", zhHans: "本机与出口时区存在偏差", zhHant: "本機與出口時區存在偏差", ja: "ローカルと出口のタイムゾーン不一致", de: "Zeitzonen-Abweichung erkannt")
        }
    }

    // MARK: - Proxy Sentinel A3 (Lock-Width CTA, Split Workbench, Route Traceroute, Leak Ledger & Dual-Tab Sheet)

    public var sentinelSweepCompletedShort: String { t(en: "Done", zhHans: "已完成", zhHant: "已完成", ja: "完了", de: "Fertig") }
    public var sentinelCancelAction: String { t(en: "Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル", de: "Abbrechen") }
    public var sentinelCancelingShort: String { t(en: "Canceling…", zhHans: "取消中…", zhHant: "取消中…", ja: "キャンセル中…", de: "Breche ab…") }
    public var sentinelRouteTracingShort: String { t(en: "Tracing…", zhHans: "追踪中…", zhHant: "追蹤中…", ja: "解析中…", de: "Prüfe…") }
    public var sentinelRouteCompletedShort: String { t(en: "Updated", zhHans: "已更新", zhHant: "已更新", ja: "更新済み", de: "Aktualisiert") }
    public var sentinelLeakAuditCompletedShort: String { t(en: "Audit Done", zhHans: "体检完成", zhHant: "體檢完成", ja: "診断完了", de: "Prüfung fertig") }
    public var sentinelReprobeSingleShort: String { t(en: "Re-probe", zhHans: "重测当前", zhHant: "重測目前", ja: "再計測", de: "Neu prüfen") }
    public var sentinelReprobeCompletedShort: String { t(en: "Refreshed", zhHans: "已刷新", zhHant: "已刷新", ja: "更新済み", de: "Aktualisiert") }

    public var sentinelStatusReachable: String { t(en: "Reachable", zhHans: "可达", zhHant: "可達", ja: "到達可能", de: "Erreichbar") }
    public var sentinelMetricCurrent: String { t(en: "Current", zhHans: "当前", zhHant: "目前", ja: "現在", de: "Aktuell") }
    public var sentinelMetricP50: String { "P50" }
    public var sentinelMetricP95: String { "P95" }
    public var sentinelMetricJitter: String { t(en: "Jitter", zhHans: "抖动", zhHant: "抖動", ja: "ジッター", de: "Jitter") }
    public var sentinelMetricUptime: String { t(en: "Uptime", zhHans: "可用率", zhHant: "可用率", ja: "稼働率", de: "Verfügbarkeit") }

    public var sentinelChartSinglePointHint: String {
        t(
            en: "1 sample recorded · run more probes or wait for auto cadence to form a trend curve",
            zhHans: "已采集 1 个基准点 · 继续探测或等待后台巡检后将连成趋势曲线",
            zhHant: "已採集 1 個基準點 · 繼續探測或等待背景巡檢後將連成趨勢曲線",
            ja: "1 件の基準点を記録済み・追加計測で推移曲線を表示します",
            de: "1 Messpunkt erfasst · weitere Prüfungen bilden die Verlaufskurve"
        )
    }

    public func sentinelChartCoverageLabel(samples: Int, coverageText: String) -> String {
        t(
            en: "\(samples) samples · \(coverageText)",
            zhHans: "\(samples) 次采样 · 覆盖 \(coverageText)",
            zhHant: "\(samples) 次採樣 · 涵蓋 \(coverageText)",
            ja: "\(samples) 件・期間 \(coverageText)",
            de: "\(samples) Messungen · \(coverageText)"
        )
    }

    public var sentinelChartOutageBand: String { t(en: "Outage", zhHans: "故障中断", zhHant: "故障中斷", ja: "障害帯", de: "Ausfall") }

    public func sentinelChartDeltaFromP50(deltaMs: Int) -> String {
        let sign = deltaMs >= 0 ? "+" : ""
        return t(
            en: "\(sign)\(deltaMs) ms vs P50",
            zhHans: "较 P50 \(sign)\(deltaMs) ms",
            zhHant: "較 P50 \(sign)\(deltaMs) ms",
            ja: "P50 比 \(sign)\(deltaMs) ms",
            de: "\(sign)\(deltaMs) ms ggü. P50"
        )
    }

    public var sentinelBackToTargetList: String { t(en: "All Targets", zhHans: "返回探测列表", zhHant: "返回探測列表", ja: "計測先一覧へ", de: "Zur Zielliste") }
    public var sentinelAnomalyBannerTitle: String { t(en: "Connectivity Anomaly", zhHans: "连通性异常诊断", zhHant: "連通性異常診斷", ja: "接続異常の診断", de: "Verbindungsstörung") }
    public var sentinelAnomalyHintRestricted: String {
        t(
            en: "Endpoint returned HTTP 403. Your current egress IP or region may be rate-limited or blocked by this service.",
            zhHans: "目标返回 HTTP 403，当前出口 IP 或地区可能被该服务风控或区域限制，建议切换出口节点后重试。",
            zhHant: "目標回傳 HTTP 403，目前出口 IP 或地區可能受該服務風控或區域限制，建議切換出口節點後重試。",
            ja: "HTTP 403 を検出しました。現在の出口 IP または地域が制限されている可能性があります。",
            de: "Endpunkt meldete HTTP 403. Die aktuelle Exit-IP oder Region ist ggf. eingeschränkt."
        )
    }
    public var sentinelAnomalyHintUnreachable: String {
        t(
            en: "Connection timed out or refused through the active proxy route. Verify local proxy port and upstream node availability.",
            zhHans: "经当前代理链路连接超时或被拒绝，请检查本地代理端口状态及上游节点可用性。",
            zhHant: "經目前代理鏈路連線逾時或被拒絕，請檢查本機代理連接埠狀態及上游節點可用性。",
            ja: "プロキシ経由の接続がタイムアウトまたは拒否されました。プロキシとノードを確認してください。",
            de: "Verbindung über den Proxy fehlgeschlagen oder Zeitüberschreitung. Proxy und Knoten prüfen."
        )
    }

    // MARK: - Route Traceroute (Targets, Verdicts, Waterfall Table & TUN Early-Stop)

    public var sentinelRouteTargetLabel: String { t(en: "Trace Target", zhHans: "追踪目标", zhHant: "追蹤目標", ja: "追跡対象", de: "Ziel") }
    public var sentinelRouteTargetVPNEgress: String { t(en: "VPN Egress", zhHans: "VPN 出口", zhHant: "VPN 出口", ja: "VPN 出口", de: "VPN-Ausgang") }
    public var sentinelRouteTargetProxyHost: String { t(en: "Proxy Host (Direct ISP)", zhHans: "指定代理主机（直连底层 ISP）", zhHant: "指定代理主機（直連底層 ISP）", ja: "プロキシホスト（直結ISP経路）", de: "Proxy-Host (Direkt-ISP)") }
    public var sentinelRouteTargetProbeEndpoint: String { t(en: "AI Endpoint", zhHans: "AI 端点", zhHant: "AI 端點", ja: "AI エンドポイント", de: "KI-Endpunkt") }
    public var sentinelRouteProxyHostPlaceholder: String { t(en: "Enter proxy server IP or domain", zhHans: "输入代理服务器 IP 或域名", zhHant: "輸入代理伺服器 IP 或網域", ja: "プロキシサーバーの IP またはドメイン", de: "Proxy-Server-IP oder Domain eingeben") }
    public var sentinelRouteStartTrace: String { t(en: "Start Trace", zhHans: "开始追踪", zhHant: "開始追蹤", ja: "追跡開始", de: "Verfolgen") }
    public var sentinelRoutePhaseAnchor: String {
        t(
            en: "Egress anchor resolved · streaming hop-by-hop trace…",
            zhHans: "出口锚点已就绪 · 正在逐跳流式追踪…",
            zhHant: "出口錨點已就緒 · 正在逐跳串流追蹤…",
            ja: "出口アンカー確定済み・ホップを逐次取得中…",
            de: "Exit-Anker ermittelt · Hops werden gestreamt…"
        )
    }

    public func sentinelRouteVerdictTitle(_ status: RouteDetourStatus) -> String {
        switch status {
        case .directOptimal:
            return t(en: "Direct Optimal Route", zhHans: "直连优质线路", zhHant: "直連優質線路", ja: "最適ダイレクト経路", de: "Optimaler Direktpfad")
        case .directStandard:
            return t(en: "Direct Standard Route", zhHans: "常规直连线路", zhHant: "常規直連線路", ja: "標準ダイレクト経路", de: "Standard-Direktpfad")
        case .detourDetected:
            return t(en: "Route Detour Detected", zhHans: "检测到跨区绕路", zhHant: "偵測到跨區繞路", ja: "迂回経路を検出", de: "Umweg erkannt")
        case .egressRestricted:
            return t(en: "Egress Region Restricted", zhHans: "出口地区受限", zhHant: "出口地區受限", ja: "出口地域が制限対象", de: "Exit-Region eingeschränkt")
        case .tunEncapsulated:
            return t(en: "TUN / Fake-IP Encapsulated", zhHans: "已由 TUN / Fake-IP 虚拟网卡封装", zhHant: "已由 TUN / Fake-IP 虛擬網卡封裝", ja: "TUN / Fake-IP でカプセル化", de: "Per TUN / Fake-IP gekapselt")
        case .blocked:
            return t(en: "Target Blocked (Fail-Closed)", zhHans: "目标被安全策略拦截", zhHant: "目標被安全策略攔截", ja: "安全ポリシーによりブロック", de: "Ziel blockiert (Fail-Closed)")
        case .inconclusive:
            return t(en: "Route Inconclusive", zhHans: "链路样本不足", zhHant: "鏈路樣本不足", ja: "経路判定保留", de: "Pfad unbestimmt")
        case .failed:
            return t(en: "Trace Failed", zhHans: "路由追踪失败", zhHant: "路由追蹤失敗", ja: "経路追跡に失敗", de: "Pfadprüfung fehlgeschlagen")
        }
    }

    public func sentinelRouteEarlyStopTitle(_ reason: RouteTraceEarlyStopReason) -> String {
        switch reason {
        case .fakeIPHop:
            return t(en: "Stopped early at TUN / Fake-IP hop (198.18/15)", zhHans: "首跳落入 TUN / Fake-IP（198.18/15），已自动早停", zhHant: "首跳落入 TUN / Fake-IP（198.18/15），已自動早停", ja: "TUN / Fake-IP (198.18/15) 検出により早期終了", de: "Bei TUN / Fake-IP-Hop (198.18/15) gestoppt")
        case .consecutiveSilentHops:
            return t(en: "Stopped early after 4 consecutive silent hops (* * *)", zhHans: "连续 4 跳无响应（* * *），已自动早停", zhHant: "連續 4 跳無回應（* * *），已自動早停", ja: "4 ホップ連続無応答 (* * *) により早期終了", de: "Nach 4 stummen Hops (* * *) gestoppt")
        case .targetReached:
            return t(en: "Target reached", zhHans: "已抵达目标节点", zhHant: "已抵達目標節點", ja: "目標ノードに到達", de: "Ziel erreicht")
        case .timeBudgetExceeded:
            return t(en: "Stopped at 8s safety time budget", zhHans: "达到 8 秒安全时间上限，已返回已采集跳数", zhHant: "達到 8 秒安全時間上限，已返回已採集跳數", ja: "8 秒の上限に達したため取得済みホップを表示", de: "8-Sekunden-Zeitlimit erreicht")
        case .cancelled:
            return t(en: "Trace cancelled", zhHans: "已取消追踪", zhHant: "已取消追蹤", ja: "追跡をキャンセルしました", de: "Prüfung abgebrochen")
        }
    }

    public var sentinelRoutePhysicsGuardedNote: String {
        t(
            en: "GeoIP coordinate anomaly filtered by fiber speed-of-light guardrail (100 km/ms)",
            zhHans: "已按光纤光速物理护栏（100 km/ms）自动剔除异常 GeoIP 坐标漂移",
            zhHant: "已按光纖光速物理護欄（100 km/ms）自動剔除異常 GeoIP 座標漂移",
            ja: "光速ガードレール (100 km/ms) により異常な GeoIP 座標を除外しました",
            de: "Unplausible GeoIP-Koordinaten per Lichtgeschwindigkeits-Guardrail (100 km/ms) gefiltert"
        )
    }

    public var sentinelRouteMapToggleShow: String { t(en: "Show Geo Arc", zhHans: "展开地理弧线", zhHant: "展開地理弧線", ja: "地理アークを表示", de: "Geo-Bogen anzeigen") }
    public var sentinelRouteMapToggleHide: String { t(en: "Hide Geo Arc", zhHans: "收起地理弧线", zhHant: "收起地理弧線", ja: "地理アークを隠す", de: "Geo-Bogen ausblenden") }

    public var sentinelRouteTableColHop: String { t(en: "Hop", zhHans: "跳", zhHant: "跳", ja: "Hop", de: "Hop") }
    public var sentinelRouteTableColIP: String { t(en: "Router / ASN", zhHans: "路由节点 / ASN", zhHant: "路由節點 / ASN", ja: "ルーター / ASN", de: "Router / ASN") }
    public var sentinelRouteTableColCarrier: String { t(en: "Carrier", zhHans: "运营商线路", zhHant: "電信線路", ja: "キャリア", de: "Carrier") }
    public var sentinelRouteTableColRTT: String { t(en: "RTT", zhHans: "累计延迟", zhHant: "累計延遲", ja: "累計RTT", de: "RTT") }
    public var sentinelRouteTableColDelta: String { t(en: "ΔRTT", zhHans: "本跳增量", zhHant: "本跳增量", ja: "増分", de: "ΔRTT") }
    public var sentinelRouteTableColLoss: String { t(en: "Loss", zhHans: "丢包", zhHant: "丟包", ja: "損失", de: "Verlust") }

    public func sentinelRouteSilentHopsCollapsed(count: Int) -> String {
        t(
            en: "\(count) silent hops (* * *) collapsed",
            zhHans: "已折叠 \(count) 个静音跳（* * *）",
            zhHant: "已摺疊 \(count) 個靜音跳（* * *）",
            ja: "無応答 \(count) ホップ (* * *) を折りたたみ中",
            de: "\(count) stumme Hops (* * *) eingeklappt"
        )
    }

    public var sentinelRouteCopyIPHelp: String { t(en: "Copy hop IP address", zhHans: "复制该跳 IP 地址", zhHant: "複製該跳 IP 位址", ja: "このホップの IP をコピー", de: "Hop-IP kopieren") }
    public var sentinelRouteCopiedIPToast: String { t(en: "Copied IP address", zhHans: "已复制 IP 地址", zhHant: "已複製 IP 位址", ja: "IP アドレスをコピーしました", de: "IP-Adresse kopiert") }
    public var sentinelRouteExpandRDNSHelp: String { t(en: "Toggle reverse DNS details", zhHans: "展开或收起反向域名 (rDNS)", zhHant: "展開或收起反向網域 (rDNS)", ja: "逆引きドメイン (rDNS) を切替", de: "Reverse-DNS ein-/ausblenden") }

    public var sentinelRouteTUNTitle: String {
        t(
            en: "Underlying ISP path is encapsulated by system TUN / Fake-IP",
            zhHans: "底层运营商路由已被系统 TUN / Fake-IP 虚拟网卡封装",
            zhHant: "底層電信路由已被系統 TUN / Fake-IP 虛擬網卡封裝",
            ja: "システム TUN / Fake-IP により実経路がカプセル化されています",
            de: "Physischer ISP-Pfad wird durch System-TUN / Fake-IP gekapselt"
        )
    }
    public var sentinelRouteTUNBody: String {
        t(
            en: "When TUN mode intercepts traffic at hop 1, tracing an external domain only sees the virtual adapter. Enter your proxy server's public IP or domain below to trace the real ISP route directly to your node.",
            zhHans: "TUN 模式下第 1 跳即进入虚拟网卡，直接追踪公网域名无法穿透隧道查看物理 ISP 跃点。可在下方输入代理服务器公网 IP 或域名，绕过隧道实测本机到代理节点的真实运营商路径。",
            zhHant: "TUN 模式下第 1 跳即進入虛擬網卡，直接追蹤公網網域無法穿透隧道查看實體 ISP 躍點。可在下方輸入代理伺服器公網 IP 或網域，實測本機到代理節點的真實電信路徑。",
            ja: "TUN モードでは最初のホップで仮想 NIC に吸収されます。下にプロキシサーバーの実 IP またはドメインを入力すると、底層の ISP 経路を直接追跡できます。",
            de: "Im TUN-Modus endet Hop 1 im virtuellen Adapter. Geben Sie unten die öffentliche IP oder Domain Ihres Proxy-Servers ein, um den echten ISP-Pfad zu prüfen."
        )
    }
    public var sentinelRouteTUNAction: String { t(en: "Trace Proxy Host", zhHans: "追踪指定代理主机", zhHant: "追蹤指定代理主機", ja: "プロキシホストを追跡", de: "Proxy-Host verfolgen") }

    // MARK: - Leak Security Ledger, Egress Identity & Timezone

    public var sentinelEgressRevealIPHelp: String { t(en: "Show full egress IP", zhHans: "显示完整出口 IP", zhHant: "顯示完整出口 IP", ja: "出口 IP を表示", de: "Vollständige Exit-IP anzeigen") }
    public var sentinelEgressHideIPHelp: String { t(en: "Mask egress IP", zhHans: "隐藏出口 IP", zhHant: "隱藏出口 IP", ja: "出口 IP をマスク", de: "Exit-IP maskieren") }
    public var sentinelEgressCopyIPHelp: String { t(en: "Copy egress IP", zhHans: "复制出口 IP", zhHant: "複製出口 IP", ja: "出口 IP をコピー", de: "Exit-IP kopieren") }
    public var sentinelEgressCopiedIPToast: String { t(en: "Copied egress IP", zhHans: "已复制出口 IP", zhHant: "已複製出口 IP", ja: "出口 IP をコピーしました", de: "Exit-IP kopiert") }

    public var sentinelLeakLedgerDualPath: String { t(en: "Dual-Path IP Isolation", zhHans: "双路 IP 隔离核验", zhHant: "雙路 IP 隔離核驗", ja: "二経路 IP 隔離検証", de: "Dual-Path-IP-Isolation") }
    public var sentinelLeakLedgerIPv6: String { t(en: "IPv6 Bypass Guard", zhHans: "IPv6 绕过防泄漏", zhHant: "IPv6 繞過防洩漏", ja: "IPv6 バイパス防御", de: "IPv6-Bypass-Schutz") }
    public var sentinelLeakLedgerPolicy: String { t(en: "DNS / QUIC / WebRTC Policy", zhHans: "DNS / QUIC / WebRTC 防漏策略", zhHant: "DNS / QUIC / WebRTC 防漏策略", ja: "DNS / QUIC / WebRTC ポリシー", de: "DNS-/QUIC-/WebRTC-Richtlinie") }

    public func sentinelLeakDualPathStatusTitle(_ status: DualPathLeakStatus) -> String {
        switch status {
        case .untested:
            return t(en: "Untested", zhHans: "未实测", zhHant: "未實測", ja: "未検査", de: "Ungeprüft")
        case .isolated:
            return sentinelDualPathIsolated
        case .leaked:
            return sentinelDualPathLeaked
        case .gatewayManaged:
            return t(en: "Gateway / TUN Managed", zhHans: "旁路由 / TUN 托管", zhHant: "旁路由 / TUN 託管", ja: "ゲートウェイ / TUN 管理", de: "Gateway / TUN verwaltet")
        case .inconclusive:
            return t(en: "Inconclusive", zhHans: "无法判定", zhHant: "無法判定", ja: "判定不可", de: "Unbestimmt")
        }
    }

    public func sentinelLeakIPv6StatusTitle(_ status: IPv6LeakStatus) -> String {
        switch status {
        case .untested:
            return sentinelIPv6Untested
        case .passiveNoLocalIPv6:
            return t(en: "No Local Global IPv6", zhHans: "本机无公网 IPv6（被动）", zhHant: "本機無公網 IPv6（被動）", ja: "ローカル IPv6 なし（受動）", de: "Kein lokales IPv6 (passiv)")
        case .verifiedClean:
            return t(en: "Verified Clean", zhHans: "实测无泄漏", zhHant: "實測無洩漏", ja: "リークなし確認済み", de: "Geprüft sicher")
        case .localInterfaceExposed:
            return sentinelIPv6LocalExposed
        case .leaked:
            return sentinelIPv6Leaked
        case .inconclusive:
            return t(en: "Inconclusive", zhHans: "无法判定", zhHant: "無法判定", ja: "判定不可", de: "Unbestimmt")
        case .unavailable:
            return sentinelIPv6Unavailable
        }
    }

    public var sentinelLeakRunNowInline: String { t(en: "Test Now", zhHans: "立即实测", zhHant: "立即實測", ja: "今すぐ検査", de: "Jetzt prüfen") }
    public var sentinelLeakEvidenceProxyIP: String { t(en: "Proxy Egress IP", zhHans: "代理出口 IP", zhHant: "代理出口 IP", ja: "プロキシ出口 IP", de: "Proxy-Exit-IP") }
    public var sentinelLeakEvidenceDirectIP: String { t(en: "Direct Baseline IP", zhHans: "直连基线 IP", zhHant: "直連基線 IP", ja: "直結ベースライン IP", de: "Direkte Basis-IP") }
    public var sentinelLeakEvidenceRemediation: String { t(en: "Remediation", zhHans: "修复建议", zhHant: "修復建議", ja: "対処方法", de: "Abhilfe") }

    public var sentinelLeakDualPathRemediation: String {
        t(
            en: "Proxy egress matches your direct ISP IP. Check proxy rules (avoid DIRECT fallback for AI domains) and verify the local proxy port is routing to an overseas node.",
            zhHans: "代理出口与本机直连 IP 一致。请检查代理分流规则（避免目标域名命中 DIRECT 直连），并确认当前节点已切换至海外出口。",
            zhHant: "代理出口與本機直連 IP 一致。請檢查代理分流規則（避免目標網域命中 DIRECT 直連），並確認目前節點已切換至海外出口。",
            ja: "プロキシ出口が直接 IP と一致しています。分流ルールと選択中の海外ノードを確認してください。",
            de: "Proxy-Exit stimmt mit der direkten IP überein. Prüfen Sie Routing-Regeln und den gewählten Knoten."
        )
    }

    public var sentinelLeakIPv6Remediation: String {
        t(
            en: "Direct IPv6 traffic bypassed the proxy. Enable IPv6 handling in your proxy client or disable IPv6 on the active macOS network interface.",
            zhHans: "检测到 IPv6 流量绕过代理直接出网。建议在代理客户端中开启 IPv6 接管，或在 macOS 网络设置中将 IPv6 设为仅链路本地。",
            zhHant: "偵測到 IPv6 流量繞過代理直接出網。建議在代理用戶端中開啟 IPv6 接管，或在 macOS 網路設定中將 IPv6 設為僅鏈路本機。",
            ja: "IPv6 通信がプロキシを迂回しています。プロキシ側で IPv6 を有効化するか、macOS の IPv6 をリンクローカルのみにしてください。",
            de: "IPv6-Verkehr umgeht den Proxy. Aktivieren Sie IPv6 im Proxy-Client oder deaktivieren Sie IPv6 lokal."
        )
    }

    public var sentinelLeakPolicyRemediation: String {
        t(
            en: "Enable SOCKS5h remote DNS, disable QUIC, and block non-proxied WebRTC UDP in Proxy Configuration to enforce full leak protection.",
            zhHans: "请在「配置代理」中开启禁用 QUIC 与阻断非代理 WebRTC UDP，并使用 SOCKS5h 远端域名解析，确保零本地 DNS/UDP 泄漏。",
            zhHant: "請在「設定代理」中開啟停用 QUIC 與阻斷非代理 WebRTC UDP，並使用 SOCKS5h 遠端網域解析，確保零本機 DNS/UDP 洩漏。",
            ja: "プロキシ設定で QUIC 無効化・非プロキシ UDP 遮断・SOCKS5h 遠隔 DNS を有効にしてください。",
            de: "Aktivieren Sie in der Proxy-Konfiguration SOCKS5h, QUIC-Sperre und WebRTC-UDP-Schutz."
        )
    }

    public var sentinelLeakGatewayManagedNote: String {
        t(
            en: "Direct / gateway routing mode delegates traffic to your router or TUN adapter; Himalaya does not inject local SOCKS5h proxy flags.",
            zhHans: "当前为旁路由 / TUN 透明模式，流量由网关或虚拟网卡统一接管，Himalaya 不注入本地 SOCKS5h 代理参数。",
            zhHant: "目前為旁路由 / TUN 透明模式，流量由閘道或虛擬網卡統一接管，Himalaya 不注入本機 SOCKS5h 代理參數。",
            ja: "透過ゲートウェイ / TUN モードのため、ローカル SOCKS5h フラグは注入されません。",
            de: "Im Gateway-/TUN-Modus verwaltet der Router bzw. Adapter den Verkehr ohne lokale SOCKS5h-Flags."
        )
    }

    public var sentinelLeakInconclusiveNote: String {
        t(
            en: "Baseline probe timed out or could not be verified. No assumption of isolation is made (fail-closed).",
            zhHans: "基线探测超时或未取得完整对比数据，按 fail-closed 原则不视为已隔离，请稍后重试实测。",
            zhHant: "基線探測逾時或未取得完整比對資料，按 fail-closed 原則不視為已隔離，請稍後重試實測。",
            ja: "ベースライン計測がタイムアウトまたは未完了のため、隔離済みとは判定しません。",
            de: "Basisprüfung fehlgeschlagen oder Zeitüberschreitung; Fail-Closed ohne Isolationsannahme."
        )
    }

    public var sentinelTimezoneAlertToggle: String { t(en: "Alert on mismatch", zhHans: "偏差时告警", zhHant: "偏差時告警", ja: "不一致時に警告", de: "Bei Abweichung warnen") }
    public var sentinelTimezoneInfoOnlyHint: String {
        t(
            en: "Informational by default; enable alerts only if strict timezone matching is required.",
            zhHans: "默认仅作为参考信息展示，不触发告警红灯；如需严格校验可开启提醒。",
            zhHant: "預設僅作為參考資訊顯示，不觸發告警紅燈；如需嚴格校驗可開啟提醒。",
            ja: "既定では情報表示のみ（警告なし）。厳格一致が必要な場合のみ有効化してください。",
            de: "Standardmäßig nur informativ; Warnung bei Bedarf aktivieren."
        )
    }

    // MARK: - Structured Sentinel Event Localization

    public func sentinelEventMessage(for kind: ProxySentinelEventKind) -> String {
        switch kind {
        case .sweepCompleted(let reachableCount, let totalCount, let elapsedMs, let medianMs):
            if let medianMs {
                return t(
                    en: "Sweep completed: \(reachableCount)/\(totalCount) reachable · \(elapsedMs) ms (P50 \(medianMs) ms)",
                    zhHans: "并发全检完成：\(reachableCount)/\(totalCount) 可达 · 耗时 \(elapsedMs) ms（中位 \(medianMs) ms）",
                    zhHant: "並發全檢完成：\(reachableCount)/\(totalCount) 可達 · 耗時 \(elapsedMs) ms（中位 \(medianMs) ms）",
                    ja: "一括計測完了：\(reachableCount)/\(totalCount) 到達・\(elapsedMs) ms（中央値 \(medianMs) ms）",
                    de: "Prüfung fertig: \(reachableCount)/\(totalCount) erreichbar · \(elapsedMs) ms (P50 \(medianMs) ms)"
                )
            }
            return t(
                en: "Sweep completed: \(reachableCount)/\(totalCount) reachable · \(elapsedMs) ms",
                zhHans: "并发全检完成：\(reachableCount)/\(totalCount) 可达 · 耗时 \(elapsedMs) ms",
                zhHant: "並發全檢完成：\(reachableCount)/\(totalCount) 可達 · 耗時 \(elapsedMs) ms",
                ja: "一括計測完了：\(reachableCount)/\(totalCount) 到達・\(elapsedMs) ms",
                de: "Prüfung fertig: \(reachableCount)/\(totalCount) erreichbar · \(elapsedMs) ms"
            )
        case .localProxyUnreachable(let endpoint):
            return t(
                en: "Local proxy unreachable at \(endpoint) (fail-closed)",
                zhHans: "本地代理端口 \(endpoint) 不可达（已按 fail-closed 阻断）",
                zhHant: "本機代理連接埠 \(endpoint) 不可達（已按 fail-closed 阻斷）",
                ja: "ローカルプロキシ \(endpoint) に到達不可（fail-closed）",
                de: "Lokaler Proxy unter \(endpoint) nicht erreichbar (Fail-Closed)"
            )
        case .allTargetsUnreachable:
            return t(
                en: "All enabled probe targets are unreachable",
                zhHans: "全部已启用探测点均不可达",
                zhHant: "全部已啟用探測點均不可達",
                ja: "有効な計測先すべてに到達できません",
                de: "Alle aktiven Prüfziele sind nicht erreichbar"
            )
        case .targetsRestricted(let targetNames):
            let list = targetNames.joined(separator: ", ")
            return t(
                en: "403 restriction detected on: \(list)",
                zhHans: "以下服务返回 403 访问受限：\(list)",
                zhHant: "以下服務回傳 403 存取受限：\(list)",
                ja: "次のサービスで 403 制限を検出：\(list)",
                de: "403-Sperre erkannt bei: \(list)"
            )
        case .connectivityRecovered(let elapsedMs):
            return t(
                en: "Proxy connectivity recovered (\(elapsedMs) ms)",
                zhHans: "代理连通性已恢复（\(elapsedMs) ms）",
                zhHant: "代理連通性已恢復（\(elapsedMs) ms）",
                ja: "プロキシ接続が復旧しました（\(elapsedMs) ms）",
                de: "Proxy-Verbindung wiederhergestellt (\(elapsedMs) ms)"
            )
        case .egressNodeDrifted(let fromCountry, let toCountry, let maskedIP):
            return t(
                en: "Egress node changed: \(fromCountry) -> \(toCountry) (\(maskedIP))",
                zhHans: "出口节点发生漂移：\(fromCountry) -> \(toCountry)（\(maskedIP)）",
                zhHant: "出口節點發生漂移：\(fromCountry) -> \(toCountry)（\(maskedIP)）",
                ja: "出口ノード変動：\(fromCountry) -> \(toCountry)（\(maskedIP)）",
                de: "Exit-Knoten gewechselt: \(fromCountry) -> \(toCountry) (\(maskedIP))"
            )
        case .ipv6LeakDetected(let maskedIPv6):
            return t(
                en: "Direct IPv6 bypass leak detected (\(maskedIPv6))",
                zhHans: "检测到 IPv6 直连绕过泄漏（\(maskedIPv6)）",
                zhHant: "偵測到 IPv6 直連繞過洩漏（\(maskedIPv6)）",
                ja: "IPv6 バイパスリークを検出（\(maskedIPv6)）",
                de: "Direktes IPv6-Bypass-Leak erkannt (\(maskedIPv6))"
            )
        case .dualPathLeakDetected(let sharedMaskedIP):
            return t(
                en: "Dual-path IP leak: proxy and direct exit share \(sharedMaskedIP)",
                zhHans: "双路比对异常：代理与直连共享出口 \(sharedMaskedIP)",
                zhHant: "雙路比對異常：代理與直連共享出口 \(sharedMaskedIP)",
                ja: "二経路リーク：プロキシと直結が \(sharedMaskedIP) で一致",
                de: "Dual-Path-Leak: Proxy und Direkt nutzen \(sharedMaskedIP)"
            )
        case .activeLeakAuditPassed:
            return t(
                en: "Active dual-path & IPv6 leak audit passed",
                zhHans: "主动双路与 IPv6 防泄漏体检通过",
                zhHant: "主動雙路與 IPv6 防洩漏體檢通過",
                ja: "二経路・IPv6 リーク診断に合格しました",
                de: "Aktive Dual-Path- & IPv6-Prüfung bestanden"
            )
        case .activeLeakAuditInconclusive(let reason):
            return t(
                en: "Leak audit inconclusive: \(reason)",
                zhHans: "主动防漏体检未能得出确定结论：\(reason)",
                zhHant: "主動防漏體檢未能得出確定結論：\(reason)",
                ja: "リーク診断が判定保留となりました：\(reason)",
                de: "Leak-Prüfung unbestimmt: \(reason)"
            )
        case .transparentModeDetected:
            return t(
                en: "Gateway / TUN transparent routing active",
                zhHans: "检测到旁路由 / TUN 透明代理模式",
                zhHant: "偵測到旁路由 / TUN 透明代理模式",
                ja: "ゲートウェイ / TUN 透過ルーティングを検出",
                de: "Gateway-/TUN-Transparentmodus aktiv"
            )
        case .routeDetourDetected(let corridor, let ratio):
            let ratioText = String(format: "%.2fx", ratio)
            return t(
                en: "Route detour detected via \(corridor) (\(ratioText))",
                zhHans: "链路追踪检出绕路：经由 \(corridor)（绕路比 \(ratioText)）",
                zhHant: "鏈路追蹤檢出繞路：經由 \(corridor)（繞路比 \(ratioText)）",
                ja: "迂回経路を検出：\(corridor) 経由（倍率 \(ratioText)）",
                de: "Routenumweg erkannt über \(corridor) (\(ratioText))"
            )
        case .sweepFailed(let reason):
            return t(
                en: "Concurrent sweep failed: \(reason)",
                zhHans: "并发全检执行失败：\(reason)",
                zhHant: "並發全檢執行失敗：\(reason)",
                ja: "一括計測に失敗しました：\(reason)",
                de: "Prüfung fehlgeschlagen: \(reason)"
            )
        case .routeTraceFailed(let reason):
            return t(
                en: "Route trace failed: \(reason)",
                zhHans: "路由追踪失败：\(reason)",
                zhHant: "路由追蹤失敗：\(reason)",
                ja: "経路追跡に失敗しました：\(reason)",
                de: "Pfadprüfung fehlgeschlagen: \(reason)"
            )
        case .leakAuditFailed(let reason):
            return t(
                en: "Leak audit failed: \(reason)",
                zhHans: "防泄漏体检失败：\(reason)",
                zhHant: "防洩漏體檢失敗：\(reason)",
                ja: "リーク診断に失敗しました：\(reason)",
                de: "Leak-Prüfung fehlgeschlagen: \(reason)"
            )
        case .legacyMessage(let text):
            return text
        }
    }

    // MARK: - Leak Security Open Sanctuary, Quiet Ledger & Diagnostics Sheet

    public var sentinelSanctuaryKicker: String {
        t(en: "Egress Security Posture", zhHans: "出口安全态势", zhHant: "出口安全態勢", ja: "出口セキュリティ態勢", de: "Exit-Sicherheitsstatus")
    }

    public func sentinelSanctuaryVerdictTitle(_ kind: LeakPostureKind) -> String {
        switch kind {
        case .dualPathLeaked:
            return t(en: "Dual-Path IP Leak Detected", zhHans: "检测到双路同源泄漏", zhHant: "偵測到雙路同源洩漏", ja: "二経路同一 IP リークを検出", de: "Dual-Path-IP-Leak erkannt")
        case .ipv6Leaked:
            return t(en: "IPv6 Bypass Escape Detected", zhHans: "检测到 IPv6 绕过逃逸", zhHant: "偵測到 IPv6 繞過逃逸", ja: "IPv6 バイパス逸脱を検出", de: "IPv6-Bypass-Leak erkannt")
        case .proxyOffline:
            return t(en: "Local Proxy Unreachable", zhHans: "本地代理暂不可达", zhHant: "本機代理暫不可達", ja: "ローカルプロキシ未接続", de: "Lokaler Proxy nicht erreichbar")
        case .allGreen:
            return t(en: "Full Leak Protection Verified", zhHans: "全链路防漏已验证", zhHant: "全鏈路防漏已驗證", ja: "全経路のリーク防御を確認済み", de: "Vollständiger Leak-Schutz geprüft")
        case .inconclusive:
            return t(en: "Audit Inconclusive", zhHans: "本次体检未能得出确定结论", zhHant: "本次體檢未能得出確定結論", ja: "今回の診断は判定保留です", de: "Prüfung ohne eindeutiges Ergebnis")
        case .policyIssues(let failedCount):
            return t(
                en: "\(failedCount) Leak Policy Gate(s) Failed",
                zhHans: "防漏策略存在 \(failedCount) 项未通过",
                zhHant: "防漏策略存在 \(failedCount) 項未通過",
                ja: "防漏ポリシーに \(failedCount) 件の未通過項目",
                de: "\(failedCount) Schutzrichtlinie(n) nicht erfüllt"
            )
        case .ipv6LocalExposed:
            return t(en: "Global IPv6 Interface Exposed", zhHans: "本机存在公网 IPv6 暴露面", zhHant: "本機存在公網 IPv6 暴露面", ja: "グローバル IPv6 インターフェースを検出", de: "Globale IPv6-Schnittstelle aktiv")
        case .transparentGatewayManaged(let country):
            if let country, !country.isEmpty {
                return t(
                    en: "TUN / Transparent Exit (\(country))",
                    zhHans: "TUN / 透明网关接管（\(country)）",
                    zhHant: "TUN / 透明閘道接管（\(country)）",
                    ja: "TUN / 透過ゲートウェイ制御（\(country)）",
                    de: "TUN / Transparenter Exit (\(country))"
                )
            }
            return t(
                en: "TUN / Transparent Exit",
                zhHans: "TUN / 透明网关接管",
                zhHant: "TUN / 透明閘道接管",
                ja: "TUN / 透過ゲートウェイ制御",
                de: "TUN / Transparenter Exit"
            )
        case .awaitingFirstAudit:
            return t(en: "Awaiting Active Leak Audit", zhHans: "等待首次防漏体检", zhHant: "等待首次防漏體檢", ja: "初回の能動リーク診断待ち", de: "Warte auf aktive Leak-Prüfung")
        case .basicIsolationReady:
            return t(en: "Baseline Isolation Ready", zhHans: "基础隔离已就绪", zhHant: "基礎隔離已就緒", ja: "基本隔離は準備完了", de: "Basisisolation bereit")
        }
    }

    public func sentinelSanctuaryVerdictSubtitle(_ kind: LeakPostureKind) -> String {
        switch kind {
        case .dualPathLeaked, .ipv6Leaked:
            return t(
                en: "Affected rows are expanded below with remediation steps. Re-run the audit after fixing.",
                zhHans: "已自动展开下方异常项并附带修复建议，请处理后重新实测。",
                zhHant: "已自動展開下方異常項並附帶修復建議，請處理後重新實測。",
                ja: "該当項目と対処手順を下に展開しました。修正後に再診断してください。",
                de: "Betroffene Zeilen sind unten mit Abhilfehinweisen geöffnet. Nach Behebung erneut prüfen."
            )
        case .proxyOffline:
            return t(
                en: "Last-known-good egress snapshot is retained. Re-run once proxy connectivity recovers.",
                zhHans: "已保留最近一次有效出口快照，连接恢复后即可重新实测。",
                zhHant: "已保留最近一次有效出口快照，連線恢復後即可重新實測。",
                ja: "直前の有効な出口スナップショットを保持しています。復旧後に再診断できます。",
                de: "Letzter gültiger Exit-Snapshot bleibt erhalten. Nach Wiederherstellung erneut prüfen."
            )
        case .allGreen:
            return t(
                en: "Dual-path isolation, active IPv6 blocking, and local protocol policies all passed real verification.",
                zhHans: "双路隔离、主动 IPv6 阻断与本地协议策略均已通过真实验证。",
                zhHant: "雙路隔離、主動 IPv6 阻斷與本機協定策略均已通過真實驗證。",
                ja: "二経路隔離・能動 IPv6 遮断・ローカルポリシーの全項目が実測で合格しました。",
                de: "Dual-Path-Isolation, aktive IPv6-Sperre und lokale Richtlinien wurden verifiziert."
            )
        case .inconclusive:
            return t(
                en: "Some probes timed out or failed; fail-closed rules refuse to mark this posture green.",
                zhHans: "部分探测超时或不可达，系统按 Fail-Closed 原则拒绝标绿。",
                zhHant: "部分探測逾時或不可達，系統按 Fail-Closed 原則拒絕標綠。",
                ja: "一部プローブが失敗またはタイムアウトしたため、Fail-Closed 原則により緑判定しません。",
                de: "Einige Prüfungen schlugen fehl; Fail-Closed verweigert eine grüne Freigabe."
            )
        case .policyIssues:
            return t(
                en: "Review the expanded protocol policy gates below and re-verify after adjustment.",
                zhHans: "建议按展开项修复协议策略后再次核验。",
                zhHant: "建議按展開項修復協定策略後再次核驗。",
                ja: "展開されたポリシー項目を修正したうえで再検証してください。",
                de: "Prüfen Sie die geöffneten Richtlinien und verifizieren Sie danach erneut."
            )
        case .ipv6LocalExposed:
            return t(
                en: "A global IPv6 address is active locally. Run an active audit to confirm proxy containment.",
                zhHans: "本机网卡存在公网 IPv6 地址，请发起主动实测确认未绕过代理。",
                zhHant: "本機網卡存在公網 IPv6 位址，請發起主動實測確認未繞過代理。",
                ja: "ローカル NIC にグローバル IPv6 があります。能動診断で迂回の有無を確認してください。",
                de: "Lokales globales IPv6 erkannt. Aktive Prüfung zur Bestätigung der Abschirmung starten."
            )
        case .transparentGatewayManaged:
            return t(
                en: "Both probes exited via the same overseas TUN or transparent gateway, so an unproxied ISP baseline cannot be measured; held neutral under fail-closed rules.",
                zhHans: "双路探测均经由海外 TUN 或透明网关同出口出网，无法独立测得物理直连基线；无同源泄漏风险，按 Fail-Closed 原则保持中立。",
                zhHant: "雙路探測均經由海外 TUN 或透明閘道同出口出網，無法獨立測得實體直連基線；無同源洩漏風險，按 Fail-Closed 原則保持中立。",
                ja: "両経路とも海外 TUN または透過ゲートウェイ経由のため独立した直結基準 IP を計測できません。リークではないため Fail-Closed 原則により中立表示です。",
                de: "Beide Prüfpfade liefen über denselben Auslands-TUN/Gateway-Exit; eine unabhängige ISP-Basis-IP ist nicht messbar (kein Leak, Fail-Closed neutral)."
            )
        case .awaitingFirstAudit:
            return t(
                en: "Prior verdicts were cleared or untested; run an active dual-path audit to verify.",
                zhHans: "当前尚未完成主动实测（或代理配置已变更清空旧结论），请发起主动实测。",
                zhHant: "目前尚未完成主動實測（或代理設定已變更清空舊結論），請發起主動實測。",
                ja: "能動実測が未実施、または設定変更によりリセット済みです。下のボタンで開始してください。",
                de: "Noch keine aktive Prüfung vorhanden oder nach Konfigurationswechsel zurückgesetzt."
            )
        case .basicIsolationReady:
            return t(
                en: "IPv6 has not been actively probed yet; held neutral under strict fail-closed rules.",
                zhHans: "IPv6 尚未主动实测，遵循防空洞原则暂不标绿。",
                zhHant: "IPv6 尚未主動實測，遵循防空洞原則暫不標綠。",
                ja: "IPv6 はまだ能動実測されていないため、Fail-Closed 原則により中立表示を維持します。",
                de: "IPv6 wurde noch nicht aktiv geprüft; bleibt nach Fail-Closed-Regel neutral."
            )
        }
    }

    public var sentinelSanctuaryHelpTitle: String {
        t(en: "Strict Fail-Closed Verification", zhHans: "严格防空洞判定 (Fail-Closed)", zhHant: "嚴格防空洞判定 (Fail-Closed)", ja: "厳格な Fail-Closed 判定", de: "Strikte Fail-Closed-Prüfung")
    }

    public var sentinelSanctuaryHelpBody: String {
        t(
            en: "Green status is granted only when Dual-Path IP Isolation, active IPv6 blocking, and local protocol policies all pass real verification. Passive absence of IPv6 or probe timeouts never fabricate a pass.",
            zhHans: "只有当「双路 IP 隔离」「主动 IPv6 阻断实测」与「本地防漏策略」三项均通过真实验证时，系统才允许标绿。被动无 IPv6 或请求超时永不伪造通过。",
            zhHant: "只有當「雙路 IP 隔離」「主動 IPv6 阻斷實測」與「本機防漏策略」三項均通過真實驗證時，系統才允許標綠。被動無 IPv6 或請求逾時永不偽造通過。",
            ja: "「二経路 IP 隔離」「能動 IPv6 遮断実測」「ローカルポリシー」の 3 項目すべてが実測通過した場合のみ緑表示となります。受動観測やタイムアウトで合格を偽装しません。",
            de: "Grün wird nur vergeben, wenn Dual-Path-Isolation, aktive IPv6-Sperre und lokale Richtlinien real verifiziert sind. Passive Beobachtungen oder Timeouts erzeugen niemals ein falsches Grün."
        )
    }

    public var sentinelSanctuaryHelpAccessibilityLabel: String {
        t(en: "Learn about fail-closed verification rules", zhHans: "了解防空洞判定原则", zhHant: "了解防空洞判定原則", ja: "Fail-Closed 判定原則を表示", de: "Infos zur Fail-Closed-Regel")
    }

    public var sentinelOfflineChipLabel: String {
        t(en: "Proxy offline · Snapshot retained", zhHans: "代理离线 · 保留快照", zhHant: "代理離線 · 保留快照", ja: "プロキシ未接続 · スナップショット保持", de: "Proxy offline · Snapshot erhalten")
    }

    public var sentinelOfflineChipRetry: String {
        t(en: "Recover", zhHans: "恢复", zhHant: "恢復", ja: "復旧", de: "Prüfen")
    }

    public var sentinelAuditCancelAction: String {
        t(en: "Cancel Audit", zhHans: "取消体检", zhHant: "取消體檢", ja: "診断をキャンセル", de: "Prüfung abbrechen")
    }

    public var sentinelAuditCancelingAction: String {
        t(en: "Canceling…", zhHans: "正在取消…", zhHant: "正在取消…", ja: "キャンセル中…", de: "Breche ab…")
    }

    public func sentinelAuditFreshness(timeText: String, generation: UInt64) -> String {
        if generation > 0 {
            return t(
                en: "Last verified \(timeText) · gen #\(generation)",
                zhHans: "上次核验 \(timeText) · gen #\(generation)",
                zhHant: "上次核驗 \(timeText) · gen #\(generation)",
                ja: "最終確認 \(timeText) · gen #\(generation)",
                de: "Zuletzt geprüft \(timeText) · gen #\(generation)"
            )
        }
        return t(
            en: "Last verified \(timeText)",
            zhHans: "上次核验 \(timeText)",
            zhHant: "上次核驗 \(timeText)",
            ja: "最終確認 \(timeText)",
            de: "Zuletzt geprüft \(timeText)"
        )
    }

    public func sentinelAuditProbingGen(generation: UInt64) -> String {
        t(
            en: "gen #\(generation) probing…",
            zhHans: "gen #\(generation) 探测中…",
            zhHant: "gen #\(generation) 探測中…",
            ja: "gen #\(generation) 実測中…",
            de: "gen #\(generation) prüft…"
        )
    }

    public var sentinelAuditNeverChecked: String {
        t(en: "Not yet verified", zhHans: "尚未核验", zhHant: "尚未核驗", ja: "未確認", de: "Noch nicht geprüft")
    }

    // 4 Quiet Ledger Rows & Evidence Copy

    public var sentinelLeakRowDualPathTitle: String {
        t(en: "Dual-Path IP Isolation", zhHans: "双路 IP 隔离", zhHant: "雙路 IP 隔離", ja: "二経路 IP 隔離", de: "Dual-Path-IP-Isolation")
    }

    public var sentinelLeakRowIPv6Title: String {
        t(en: "IPv6 Bypass Guard", zhHans: "IPv6 绕过防护", zhHant: "IPv6 繞過防護", ja: "IPv6 バイパス防御", de: "IPv6-Bypass-Schutz")
    }

    public var sentinelLeakRowPolicyTitle: String {
        t(en: "DNS / QUIC / WebRTC Policy", zhHans: "DNS / QUIC / WebRTC 策略", zhHant: "DNS / QUIC / WebRTC 策略", ja: "DNS / QUIC / WebRTC ポリシー", de: "DNS-/QUIC-/WebRTC-Richtlinie")
    }

    public var sentinelLeakRowTimezoneTitle: String {
        t(en: "Timezone Fingerprint", zhHans: "时区指纹一致性", zhHant: "時區指紋一致性", ja: "タイムゾーン指紋整合性", de: "Zeitzonen-Fingerabdruck")
    }

    public var sentinelLeakRowProbing: String {
        t(en: "Probing…", zhHans: "实测中…", zhHant: "實測中…", ja: "実測中…", de: "Prüfe…")
    }

    public func sentinelLeakDualPathReadout(_ status: DualPathLeakStatus) -> String {
        switch status {
        case .untested:
            return t(en: "Untested", zhHans: "未实测", zhHant: "未實測", ja: "未実測", de: "Ungeprüft")
        case .gatewayManaged(let country):
            if let country, !country.isEmpty {
                return t(
                    en: "TUN Managed · \(country)",
                    zhHans: "TUN 透明接管 · \(country)",
                    zhHant: "TUN 透明接管 · \(country)",
                    ja: "TUN 透過接管 · \(country)",
                    de: "TUN verwaltet · \(country)"
                )
            }
            return t(
                en: "TUN Managed",
                zhHans: "TUN 透明接管",
                zhHant: "TUN 透明接管",
                ja: "TUN 透過接管",
                de: "TUN verwaltet"
            )
        case .isolated(let proxyCountry, let directCountry):
            let p = proxyCountry ?? "—"
            let d = directCountry ?? "—"
            return "\(p) ↔ \(d)"
        case .leaked(let sharedMaskedIP):
            return t(
                en: "Shared IP · \(sharedMaskedIP)",
                zhHans: "同源泄漏 · \(sharedMaskedIP)",
                zhHant: "同源洩漏 · \(sharedMaskedIP)",
                ja: "同一出口リーク · \(sharedMaskedIP)",
                de: "Gleiche IP · \(sharedMaskedIP)"
            )
        case .inconclusive:
            return t(en: "Inconclusive", zhHans: "未定论", zhHant: "未定論", ja: "判定保留", de: "Unbestimmt")
        }
    }

    public func sentinelLeakIPv6Readout(_ status: IPv6LeakStatus) -> String {
        switch status {
        case .untested:
            return t(en: "Untested", zhHans: "未实测", zhHant: "未實測", ja: "未実測", de: "Ungeprüft")
        case .passiveNoLocalIPv6:
            return t(en: "Passive only", zhHans: "仅被动观测", zhHant: "僅被動觀測", ja: "受動観測のみ", de: "Nur passiv")
        case .verifiedClean:
            return t(en: "Blocked", zhHans: "已阻断", zhHant: "已阻斷", ja: "遮断確認済み", de: "Blockiert")
        case .localInterfaceExposed:
            return t(en: "Global IPv6 active", zhHans: "本机含公网 IPv6", zhHant: "本機含公網 IPv6", ja: "グローバル IPv6 あり", de: "Globales IPv6 aktiv")
        case .leaked(let maskedIPv6):
            return t(
                en: "Escaped · \(maskedIPv6)",
                zhHans: "逃逸 · \(maskedIPv6)",
                zhHant: "逃逸 · \(maskedIPv6)",
                ja: "逸脱 · \(maskedIPv6)",
                de: "Umgehung · \(maskedIPv6)"
            )
        case .inconclusive:
            return t(en: "Inconclusive", zhHans: "探测未定论", zhHant: "探測未定論", ja: "判定保留", de: "Unbestimmt")
        case .unavailable:
            return t(en: "Unavailable", zhHans: "暂不可用", zhHant: "暫不可用", ja: "一時利用不可", de: "Nicht verfügbar")
        }
    }

    public func sentinelLeakPolicyReadout(_ policy: ProxyPolicyCheckSnapshot?) -> String {
        guard let policy, policy.totalCount > 0 else {
            return t(en: "Pending", zhHans: "待检测", zhHant: "待檢測", ja: "計測待ち", de: "Ausstehend")
        }
        return t(
            en: "\(policy.passedCount)/\(policy.totalCount) blocked",
            zhHans: "\(policy.passedCount)/\(policy.totalCount) 拦截",
            zhHant: "\(policy.passedCount)/\(policy.totalCount) 攔截",
            ja: "\(policy.passedCount)/\(policy.totalCount) 遮断",
            de: "\(policy.passedCount)/\(policy.totalCount) aktiv"
        )
    }

    public func sentinelLeakTimezoneReadout(status: TimezoneAlignmentStatus, egressClock: String) -> String {
        switch status {
        case .untested:
            return sentinelTimezoneUntested
        case .unavailable:
            return sentinelTimezoneUnavailable
        case .aligned:
            return t(
                en: "\(egressClock) · Aligned",
                zhHans: "\(egressClock) · 一致",
                zhHant: "\(egressClock) · 一致",
                ja: "\(egressClock) · 一致",
                de: "\(egressClock) · Gleich"
            )
        case .mismatched(let deltaHours):
            return sentinelTimezoneDeltaBadge(hours: deltaHours)
        }
    }

    public var sentinelLeakDualPathEvidenceNotAcquired: String {
        t(en: "Not yet acquired", zhHans: "尚未获取", zhHant: "尚未取得", ja: "未取得", de: "Noch nicht ermittelt")
    }

    public var sentinelLeakDualPathEvidenceSameAsProxy: String {
        t(en: "Same as proxy", zhHans: "与代理相同", zhHant: "與代理相同", ja: "プロキシと同一", de: "Identisch mit Proxy")
    }

    public var sentinelLeakDualPathEvidenceTUNManaged: String {
        t(en: "Captured by TUN", zhHans: "经 TUN 接管", zhHant: "經 TUN 接管", ja: "TUN 経由", de: "Über TUN erfasst")
    }

    public var sentinelLeakDualPathGatewayNote: String {
        t(
            en: "An active TUN interface or transparent gateway captured the direct baseline probe and routed both paths through the same overseas exit. This is expected under TUN mode rather than a leak; under fail-closed rules it stays neutral instead of green.",
            zhHans: "检测到活跃 TUN 虚拟网卡或透明网关，直连基线探针同样经海外节点出网，两路出口一致属正常现象而非泄漏；因无法独立测得物理直连基线，按 Fail-Closed 原则暂不标绿。",
            zhHant: "偵測到活躍 TUN 虛擬網卡或透明閘道，直連基線探針同樣經海外節點出網，兩路出口一致屬正常現象而非洩漏；因無法獨立測得實體直連基線，按 Fail-Closed 原則暫不標綠。",
            ja: "アクティブな TUN または透過ゲートウェイにより直結基準プローブも同一の海外出口を経由しました。TUN モードでは正常でありリークではありませんが、Fail-Closed 原則により中立表示を維持します。",
            de: "Ein aktives TUN-Interface oder transparentes Gateway hat auch den Direkt-Probe über denselben Auslands-Exit geleitet. Dies ist im TUN-Modus normal (kein Leak) und bleibt nach Fail-Closed neutral."
        )
    }

    public var sentinelLeakIPv6PassiveEvidence: String {
        t(
            en: "No global IPv6 address was found on local network interfaces. Under fail-closed rules, passive inspection is not treated as verified clean; run the active Dual-Path Leak Audit above to confirm transport-layer blocking.",
            zhHans: "本机网卡当前未检测到公网 IPv6 地址。遵循 Fail-Closed 原则，被动结果不视作已验证安全，需点击上方「主动双路泄漏体检」实测传输层阻断。",
            zhHant: "本機網卡目前未偵測到公網 IPv6 位址。遵循 Fail-Closed 原則，被動結果不視作已驗證安全，需點擊上方「主動雙路洩漏體檢」實測傳輸層阻斷。",
            ja: "ローカル NIC にグローバル IPv6 は検出されませんでした。Fail-Closed 原則により受動観測のみでは合格扱いとならないため、上のボタンから能動実測を実行してください。",
            de: "Auf lokalen Schnittstellen wurde kein globales IPv6 gefunden. Nach Fail-Closed gilt passive Prüfung nicht als sicher; starten Sie oben die aktive Prüfung."
        )
    }

    public var sentinelLeakIPv6EscapedPrefix: String {
        t(en: "Escaped egress:", zhHans: "检测到逃逸出口：", zhHant: "偵測到逃逸出口：", ja: "逸脱出口を検出：", de: "Ausgetretener Exit:")
    }

    public var sentinelLeakPolicyPendingEvidence: String {
        t(
            en: "Configuration changed recently; local protocol policy gates will update automatically after the next probe.",
            zhHans: "配置刚切换，将在下一次探活后自动更新本地策略门禁。",
            zhHant: "設定剛切換，將在下一次探活後自動更新本機策略門禁。",
            ja: "設定が変更されました。次回の計測後にローカルポリシー状態が自動更新されます。",
            de: "Konfiguration wurde geändert; Richtlinien werden nach der nächsten Prüfung aktualisiert."
        )
    }

    public var sentinelTimezoneLocalClockLabel: String {
        t(en: "Local Clock", zhHans: "本机时钟", zhHant: "本機時鐘", ja: "ローカル時刻", de: "Lokale Zeit")
    }

    public var sentinelTimezoneEgressClockLabel: String {
        t(en: "Egress Clock", zhHans: "出口时钟", zhHant: "出口時鐘", ja: "出口時刻", de: "Exit-Zeit")
    }

    public func sentinelTimezoneSyncHint(_ status: LeakTimezoneAlertOptimisticMachine.SyncStatus) -> String {
        switch status {
        case .idle:
            return t(
                en: "Local notification only · responds immediately",
                zhHans: "仅影响本地提示 · 立即响应",
                zhHant: "僅影響本機提示 · 立即回應",
                ja: "ローカル通知のみ・即時反映",
                de: "Nur lokaler Hinweis · sofort aktiv"
            )
        case .saving:
            return t(
                en: "Updated locally · saving preference…",
                zhHans: "已立即切换 · 正在写入偏好设置…",
                zhHant: "已立即切換 · 正在寫入偏好設定…",
                ja: "即時反映済み・設定を保存中…",
                de: "Lokal aktualisiert · speichere…"
            )
        case .saved:
            return t(
                en: "Local notification only · saved",
                zhHans: "仅影响本地提示 · 已保存",
                zhHant: "僅影響本機提示 · 已儲存",
                ja: "ローカル通知のみ・保存済み",
                de: "Nur lokaler Hinweis · gespeichert"
            )
        case .rolledBack(let reason):
            return t(
                en: "Save failed (\(reason)) · reverted automatically",
                zhHans: "写入失败（\(reason)）· 已自动回滚",
                zhHant: "寫入失敗（\(reason)）· 已自動回滾",
                ja: "保存に失敗（\(reason)）· 自動ロールバック済み",
                de: "Speichern fehlgeschlagen (\(reason)) · zurückgesetzt"
            )
        }
    }

    // Whisper Footer & Diagnostics Sheet

    public var sentinelWhisperEmpty: String {
        t(en: "No recent changes or alerts", zhHans: "暂无近期变更与告警", zhHant: "暫無近期變更與告警", ja: "最近の変動やアラートはありません", de: "Keine aktuellen Ereignisse")
    }

    public func sentinelWhisperViewRecords(count: Int) -> String {
        guard count > 0 else {
            return t(en: "Records", zhHans: "记录", zhHant: "記錄", ja: "記録", de: "Verlauf")
        }
        if count == 1 {
            return t(
                en: "View 1 record",
                zhHans: "查看 1 条记录",
                zhHant: "查看 1 條記錄",
                ja: "1 件の記録を表示",
                de: "1 Eintrag anzeigen"
            )
        }
        return t(
            en: "View \(count) records",
            zhHans: "查看 \(count) 条记录",
            zhHant: "查看 \(count) 條記錄",
            ja: "\(count) 件の記録を表示",
            de: "\(count) Einträge anzeigen"
        )
    }

    public var sentinelDiagnosticsSheetTitle: String {
        t(en: "Changes & Diagnostics", zhHans: "变更与诊断记录", zhHant: "變更與診斷記錄", ja: "変更と診断の記録", de: "Änderungen & Diagnose")
    }

    public var sentinelDiagnosticsSheetEmpty: String {
        t(en: "No records yet", zhHans: "暂无记录", zhHant: "暫無記錄", ja: "記録はありません", de: "Keine Einträge")
    }

    public var sentinelDiagnosticsCloseHelp: String {
        t(en: "Close diagnostics sheet", zhHans: "关闭记录窗口", zhHant: "關閉記錄視窗", ja: "診断ウィンドウを閉じる", de: "Diagnosefenster schließen")
    }

    public var sentinelClearHistoryArmAction: String {
        t(en: "Clear Records", zhHans: "清空记录", zhHant: "清空記錄", ja: "記録を消去", de: "Verlauf leeren")
    }

    public var sentinelClearHistoryConfirmAction: String {
        t(en: "Confirm Clear", zhHans: "确认清空", zhHant: "確認清空", ja: "消去を確定", de: "Löschen bestätigen")
    }

    public var sentinelClearHistoryClearing: String {
        t(en: "Clearing…", zhHans: "清空中…", zhHant: "清空中…", ja: "消去中…", de: "Leere…")
    }

    public var sentinelCopyEventDetailAction: String {
        t(en: "Copy", zhHans: "复制", zhHant: "複製", ja: "コピー", de: "Kopieren")
    }

    public var sentinelCopiedShort: String {
        t(en: "Copied", zhHans: "已复制", zhHant: "已複製", ja: "コピー済み", de: "Kopiert")
    }

    public func sentinelEventTitle(for kind: ProxySentinelEventKind) -> String {
        switch kind {
        case .activeLeakAuditInconclusive:
            return t(
                en: "Active leak audit was inconclusive",
                zhHans: "主动防漏体检未能得出确定结论",
                zhHant: "主動防漏體檢未能得出確定結論",
                ja: "能動リーク診断は判定保留となりました",
                de: "Aktive Leak-Prüfung ohne eindeutiges Ergebnis"
            )
        case .leakAuditFailed:
            return t(
                en: "Active leak audit failed",
                zhHans: "主动防漏体检执行失败",
                zhHant: "主動防漏體檢執行失敗",
                ja: "能動リーク診断に失敗しました",
                de: "Aktive Leak-Prüfung fehlgeschlagen"
            )
        case .sweepFailed:
            return t(
                en: "Concurrent sweep failed",
                zhHans: "并发全检执行失败",
                zhHant: "並發全檢執行失敗",
                ja: "一括計測に失敗しました",
                de: "Prüfung fehlgeschlagen"
            )
        case .routeTraceFailed:
            return t(
                en: "Route trace failed",
                zhHans: "路由追踪失败",
                zhHant: "路由追蹤失敗",
                ja: "経路追跡に失敗しました",
                de: "Pfadprüfung fehlgeschlagen"
            )
        case .localProxyUnreachable:
            return t(
                en: "Local proxy unreachable (fail-closed)",
                zhHans: "本地代理不可达（已按 fail-closed 降级）",
                zhHant: "本機代理不可達（已按 fail-closed 降級）",
                ja: "ローカルプロキシ未接続（fail-closed）",
                de: "Lokaler Proxy nicht erreichbar (Fail-Closed)"
            )
        default:
            return sentinelEventMessage(for: kind)
        }
    }

    public func sentinelEventDetail(for kind: ProxySentinelEventKind) -> String? {
        switch kind {
        case .activeLeakAuditInconclusive(let reason),
             .leakAuditFailed(let reason),
             .sweepFailed(let reason),
             .routeTraceFailed(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .localProxyUnreachable(let endpoint):
            let trimmed = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .ipv6LeakDetected:
            return sentinelLeakIPv6Remediation
        case .dualPathLeakDetected:
            return sentinelLeakDualPathRemediation
        case .sweepCompleted, .allTargetsUnreachable, .targetsRestricted,
             .connectivityRecovered, .egressNodeDrifted, .activeLeakAuditPassed,
             .transparentModeDetected, .routeDetourDetected, .legacyMessage:
            return nil
        }
    }

    // MARK: - Probe Target Dual-Tab Sheet

    public var sentinelTargetSheetTabPresets: String { t(en: "Preset Catalog", zhHans: "预置库", zhHant: "預設庫", ja: "プリセット", de: "Vorlagen") }
    public var sentinelTargetSheetTabCustom: String { t(en: "New / Edit Custom", zhHans: "新建 / 编辑自定义", zhHant: "新增 / 編輯自訂", ja: "カスタム作成・編集", de: "Eigenes Ziel") }
    public var sentinelTargetSearchPlaceholder: String { t(en: "Search presets or domains…", zhHans: "搜索预置服务或域名…", zhHant: "搜尋預設服務或網域…", ja: "プリセットやドメインを検索…", de: "Vorlagen oder Domains suchen…") }
    public var sentinelTargetEnableAllInCategory: String { t(en: "Enable All", zhHans: "本类全选", zhHant: "本類全選", ja: "すべて有効化", de: "Alle aktivieren") }
    public var sentinelTargetEditTitle: String { t(en: "Edit Custom Target", zhHans: "编辑自定义探测点", zhHant: "編輯自訂探測點", ja: "カスタム計測先を編集", de: "Eigenes Ziel bearbeiten") }
    public var sentinelTargetSaveChanges: String { t(en: "Save Changes", zhHans: "保存修改", zhHant: "儲存變更", ja: "変更を保存", de: "Änderungen speichern") }
    public var sentinelTargetPreflightButton: String { t(en: "Test Now", zhHans: "即时试测", zhHant: "即時試測", ja: "接続テスト", de: "Sofort testen") }
    public var sentinelTargetPreflightTesting: String { t(en: "Testing…", zhHans: "试测中…", zhHant: "試測中…", ja: "テスト中…", de: "Prüfe…") }

    public func sentinelTargetPreflightSuccess(statusCode: Int, latencyMs: Int) -> String {
        t(
            en: "Reachable · HTTP \(statusCode) · \(latencyMs) ms",
            zhHans: "连通正常 · HTTP \(statusCode) · \(latencyMs) ms",
            zhHant: "連通正常 · HTTP \(statusCode) · \(latencyMs) ms",
            ja: "到達可能・HTTP \(statusCode)・\(latencyMs) ms",
            de: "Erreichbar · HTTP \(statusCode) · \(latencyMs) ms"
        )
    }

    public func sentinelTargetPreflightFailed(detail: String) -> String {
        t(
            en: "Preflight failed: \(detail)",
            zhHans: "试测未通过：\(detail)",
            zhHant: "試測未通過：\(detail)",
            ja: "接続テスト失敗：\(detail)",
            de: "Test fehlgeschlagen: \(detail)"
        )
    }

    public func sentinelTargetDuplicatePresetHint(name: String) -> String {
        t(
            en: "Matches built-in preset “\(name)”",
            zhHans: "已匹配内置预置「\(name)」，可直接一键启用",
            zhHant: "已符合內建預設「\(name)」，可直接一鍵啟用",
            ja: "内蔵プリセット「\(name)」と一致します",
            de: "Entspricht der Vorlage „\(name)“"
        )
    }

    public var sentinelTargetEnableExistingPreset: String { t(en: "Enable Preset", zhHans: "一键启用预置", zhHant: "一鍵啟用預設", ja: "プリセットを有効化", de: "Vorlage aktivieren") }
    public var sentinelTargetEditHelp: String { t(en: "Edit custom target", zhHans: "编辑自定义探测点", zhHant: "編輯自訂探測點", ja: "カスタム計測先を編集", de: "Eigenes Ziel bearbeiten") }

    // MARK: - 2D Vector Route Map & Minimalist Proxy Config

    public var globeReplayAction: String { t(en: "Replay", zhHans: "重放", zhHant: "重放", ja: "再生", de: "Abspielen") }
    public var globeReplayHelp: String { t(en: "Replay route path animation", zhHans: "重放链路轨迹动画", zhHant: "重放鏈路軌跡動畫", ja: "経路軌跡アニメーションを再生", de: "Routenverlauf erneut abspielen") }
    public var globeIdealArcAction: String { t(en: "Ideal", zhHans: "理想路径", zhHant: "理想路徑", ja: "最短経路", de: "Ideal") }
    public var globeIdealArcHelp: String { t(en: "Toggle shortest great-circle reference path", zhHans: "切换起点到终点最短大圆路径对比", zhHant: "切換起點到終點最短大圓路徑對比", ja: "最短大圏ルートの比較表示を切替", de: "Kürzeste Großkreis-Referenzroute umschalten") }
    public var globeCenterAction: String { t(en: "Center", zhHans: "居中", zhHant: "置中", ja: "中央", de: "Zentrieren") }
    public var globeCenterHelp: String { t(en: "Reset map view to fit route", zhHans: "居中回到当前链路地图视角", zhHant: "置中回到目前鏈路地圖視角", ja: "経路全体が収まる地図視点に戻す", de: "Kartenansicht auf Route zentrieren") }
    public var routeZoomInHelp: String { t(en: "Zoom in map", zhHans: "放大地图视图", zhHant: "放大地圖檢視", ja: "地図を拡大", de: "Karte vergrößern") }
    public var routeZoomOutHelp: String { t(en: "Zoom out map", zhHans: "缩小地图视图", zhHant: "縮小地圖檢視", ja: "地図を縮小", de: "Karte verkleinern") }
    public var routeScrollZoomHint: String { t(en: "Hold ⌘ and scroll to zoom", zhHans: "按住 ⌘ 滚动以缩放", zhHant: "按住 ⌘ 捲動以縮放", ja: "⌘ を押しながらスクロールで拡大・縮小", de: "⌘ gedrückt halten zum Zoomen") }
    public var routeMapAccessibilityTitle: String { t(en: "Route Map", zhHans: "链路地图", zhHant: "鏈路地圖", ja: "ルートマップ", de: "Routenkarte") }

    public var routeTableColIPShort: String { "IP" }
    public var routeTableColLocation: String { t(en: "Location / ASN", zhHans: "地点 / ASN", zhHant: "地點 / ASN", ja: "場所 / ASN", de: "Ort / ASN") }
    public var routeTableColLineShort: String { t(en: "Line", zhHans: "线路", zhHant: "線路", ja: "回線", de: "Leitung") }
    public var routeFakeIPTag: String { "Fake-IP" }
    public var routeDirectTraceAction: String { t(en: "Direct Trace", zhHans: "直连追踪", zhHant: "直連追蹤", ja: "直接追跡", de: "Direkt prüfen") }

    public func routePrivateGroupSummary(count: Int, rttMs: Int?) -> String {
        if let rttMs {
            return t(
                en: "Local Access · \(count) hops · \(rttMs) ms",
                zhHans: "本地接入 · \(count) 跳 · \(rttMs) ms",
                zhHant: "本機接入 · \(count) 跳 · \(rttMs) ms",
                ja: "ローカル接続 · \(count) ホップ · \(rttMs) ms",
                de: "Lokaler Zugang · \(count) Hops · \(rttMs) ms"
            )
        }
        return t(
            en: "Local Access · \(count) hops",
            zhHans: "本地接入 · \(count) 跳",
            zhHant: "本機接入 · \(count) 跳",
            ja: "ローカル接続 · \(count) ホップ",
            de: "Lokaler Zugang · \(count) Hops"
        )
    }

    public var routePrivateGroupToggleHelp: String {
        t(
            en: "Expand or collapse local access hops",
            zhHans: "展开或收起本地接入跳",
            zhHant: "展開或收合本機接入跳",
            ja: "ローカル接続ホップを展開または折りたたみ",
            de: "Lokale Zugangs-Hops ein- oder ausklappen"
        )
    }

    public var routeMilestoneExit: String { t(en: "Exit", zhHans: "出海", zhHant: "出海", ja: "出国", de: "Exit") }
    public var routeMilestoneBottleneck: String { t(en: "Slow", zhHans: "瓶颈", zhHant: "瓶頸", ja: "遅延", de: "Engpass") }
    public var routeMilestoneDetour: String { t(en: "Detour", zhHans: "绕路", zhHant: "繞路", ja: "迂回", de: "Umweg") }
    public var routeMilestoneDest: String { t(en: "Dest", zhHans: "终点", zhHant: "終點", ja: "終点", de: "Ziel") }
    public var routeDrawerCoordLabel: String { t(en: "Coord", zhHans: "坐标", zhHant: "座標", ja: "座標", de: "Koord.") }
    public var routeDrawerSpanLabel: String { t(en: "Span", zhHans: "跨距", zhHant: "跨距", ja: "距離", de: "Distanz") }

    public var proxyDiscoveredSection: String { t(en: "Discovered", zhHans: "自动发现", zhHant: "自動發現", ja: "自動検出", de: "Erkannt") }
    public var proxyScanShort: String { t(en: "Scan", zhHans: "扫描", zhHant: "掃描", ja: "スキャン", de: "Scannen") }
    public var proxyScanHelp: String { t(en: "Scan local proxies, TUN adapters, and gateways", zhHans: "扫描本机代理端口、TUN 网卡与旁路由通道", zhHant: "掃描本機代理連接埠、TUN 網卡與旁路由通道", ja: "ローカルプロキシ・TUN・ゲートウェイをスキャン", de: "Lokale Proxys, TUN und Gateways scannen") }
    public var proxyNoChannelsFound: String { t(en: "No active channels detected", zhHans: "未发现活跃通道", zhHant: "未發現活躍通道", ja: "アクティブな経路なし", de: "Keine aktiven Kanäle erkannt") }
    public var proxyModeLabel: String { t(en: "Mode", zhHans: "模式", zhHant: "模式", ja: "モード", de: "Modus") }
    public var proxyModePort: String { t(en: "Proxy Port", zhHans: "代理端口", zhHant: "代理連接埠", ja: "プロキシポート", de: "Proxy-Port") }
    public var proxyModeTransparent: String { t(en: "Gateway / TUN", zhHans: "旁路由 / TUN", zhHant: "旁路由 / TUN", ja: "ゲートウェイ / TUN", de: "Gateway / TUN") }
    public var proxyEndpointLabel: String { t(en: "Endpoint", zhHans: "地址", zhHant: "位址", ja: "接続先", de: "Endpunkt") }
    public var proxyTransparentActiveBadge: String { t(en: "Transparent TUN / Gateway active", zhHans: "透明接管已启用", zhHant: "透明接管已啟用", ja: "透過ルーティング有効", de: "Transparenter Modus aktiv") }
    public var proxyAdvancedSection: String { t(en: "Advanced", zhHans: "高级", zhHant: "進階", ja: "詳細設定", de: "Erweitert") }
    public var proxyBlockUDPLabel: String { t(en: "Block QUIC / WebRTC UDP", zhHans: "阻断 QUIC / WebRTC UDP", zhHant: "阻斷 QUIC / WebRTC UDP", ja: "QUIC / WebRTC UDP を遮断", de: "QUIC / WebRTC UDP blockieren") }
    public var proxyEndpointStatusMixed: String { "Mixed" }
    public var proxyEndpointStatusSocks5Only: String { t(en: "SOCKS5 Only", zhHans: "仅 SOCKS5", zhHant: "僅 SOCKS5", ja: "SOCKS5 専用", de: "Nur SOCKS5") }
    public var proxyEndpointStatusSplit: String { t(en: "Split", zhHans: "分协议", zhHant: "分協定", ja: "プロトコル別", de: "Getrennt") }
    public var proxySetupBadgeUnconfigured: String { t(en: "Not Configured", zhHans: "未配置", zhHant: "未設定", ja: "未設定", de: "Nicht konfiguriert") }
    public var proxySetupCardTitle: String { t(en: "Select Proxy Channel", zhHans: "选择代理通道", zhHant: "選擇代理通道", ja: "プロキシ経路を選択", de: "Proxy-Kanal wählen") }
    public var proxySetupManualAction: String { t(en: "Manual Setup", zhHans: "手动配置", zhHant: "手動設定", ja: "手動設定", de: "Manuell") }
    public var proxyOfflineBannerTitle: String { t(en: "Proxy Unreachable", zhHans: "代理端口不可达", zhHant: "代理連接埠無法連線", ja: "プロキシ到達不可", de: "Proxy nicht erreichbar") }
    public var proxyHTTPOnlyBannerTitle: String { t(en: "HTTP-Only Port", zhHans: "端口仅支持 HTTP", zhHant: "連接埠僅支援 HTTP", ja: "HTTP 専用ポート", de: "Nur HTTP-Port") }
    public var proxyChannelGatewayTitle: String { t(en: "Bypass / Gateway", zhHans: "旁路由 / 网关", zhHant: "旁路由 / 閘道", ja: "ゲートウェイ", de: "Gateway / Router") }
    public var proxyChannelGatewayTag: String { t(en: "Transparent", zhHans: "透明接管", zhHant: "透明接管", ja: "透過", de: "Transparent") }
    public var proxyChannelInterfacePrefix: String { t(en: "Interface", zhHans: "本机网卡", zhHant: "本機網卡", ja: "インターフェース", de: "Schnittstelle") }
    public var proxyChannelTUNTitle: String { t(en: "TUN Virtual NIC", zhHans: "TUN 虚拟网卡", zhHant: "TUN 虛擬網卡", ja: "TUN 仮想 NIC", de: "TUN-Netzwerk") }
    public var proxyChannelSystemProxyTitle: String { t(en: "System Proxy", zhHans: "系统代理", zhHant: "系統代理", ja: "システムプロキシ", de: "System-Proxy") }

    // MARK: - Compute (V9 One Sentence, One Machine)
    public var computeHeaderConfigButton: String { t(en: "Configure", zhHans: "配置", zhHant: "設定", ja: "設定", de: "Konfigurieren") }
    public var computeHeaderConfigHelp: String { t(en: "Open Compute Configuration & Credentials (G)", zhHans: "打开配置与凭证中心（快捷键 G）", zhHant: "開啟設定與憑證中心（快速鍵 G）", ja: "設定と認証情報センターを開く（G）", de: "Konfiguration & Zugangsdaten öffnen (G)") }
    public var computeViewLogsAction: String { t(en: "View Run Logs (⌘4)", zhHans: "查看运行日志", zhHant: "檢視執行日誌", ja: "実行ログを表示", de: "Laufzeitprotokolle anzeigen") }
    public var computeCopySummaryAction: String { t(en: "Copy Config Summary", zhHans: "复制配置摘要", zhHant: "複製設定摘要", ja: "設定サマリーをコピー", de: "Konfigurationsübersicht kopieren") }
    public var computeSummaryCopiedToast: String { t(en: "Config summary copied", zhHans: "已复制配置摘要", zhHant: "已複製設定摘要", ja: "設定サマリーをコピーしました", de: "Konfigurationsübersicht kopiert") }
    public var computeBalanceUnavailable: String { t(en: "Not Signed In", zhHans: "未登录", zhHant: "未登入", ja: "未サインイン", de: "Nicht angemeldet") }
    public var computeBalanceExpired: String { t(en: "Expired", zhHans: "已过期", zhHant: "已過期", ja: "期限切れ", de: "Abgelaufen") }
    public var computeBalanceTooltip: String { t(en: "Account & compute unit balance", zhHans: "账号与算力余额", zhHant: "帳號與算力餘額", ja: "アカウントと残高", de: "Konto & Guthaben") }
    public var computeBalanceFloorLabel: String { t(en: "Protection floor", zhHans: "余额保护底线", zhHant: "餘額保護底線", ja: "残高保護ライン", de: "Schutzgrenze") }
    public var computeBalanceLastSynced: String { t(en: "Last synced", zhHans: "上次同步", zhHant: "上次同步", ja: "最終同期", de: "Zuletzt synchronisiert") }
    public var computeBalanceManageLink: String { t(en: "Manage accounts", zhHans: "管理账号", zhHant: "管理帳號", ja: "アカウントを管理", de: "Konten verwalten") }

    // Recipes
    public var computeRecipeLLM: String { t(en: "LLM Inference", zhHans: "LLM 推理", zhHant: "LLM 推理", ja: "LLM 推論", de: "LLM-Inferenz") }
    public var computeRecipeComfyUI: String { "ComfyUI" }
    public var computeRecipeNotebook: String { "Notebook" }

    // Billing Truth Slot
    public var computeTruthNotBilling: String { t(en: "Not billing", zhHans: "未在计费", zhHant: "未在計費", ja: "課金なし", de: "Keine Abrechnung") }
    public var computeTruthPreparing: String { t(en: "Preparing · not billing yet", zhHans: "准备中 · 尚未计费", zhHant: "準備中 · 尚未計費", ja: "準備中 · 未課金", de: "Vorbereitung · noch keine Kosten") }
    public var computeTruthBillingApproxPrefix: String { t(en: "Billing · approx", zhHans: "计费中 · 约", zhHant: "計費中 · 約", ja: "課金中 · 約", de: "Abrechnung · ca.") }
    public var computeTruthBillingLivePrefix: String { t(en: "Billing", zhHans: "计费中", zhHant: "計費中", ja: "課金中", de: "Abrechnung") }
    public var computeTruthStopped: String { t(en: "Billing stopped", zhHans: "已停止计费", zhHant: "已停止計費", ja: "課金停止済み", de: "Abrechnung gestoppt") }
    public var computeTruthReconnecting: String { t(en: "Billing · reconnecting tunnel", zhHans: "计费中 · 通道恢复中", zhHant: "計費中 · 通道恢復中", ja: "課金中 · 再接続中", de: "Abrechnung · Verbindung wird wiederhergestellt") }
    public var computeTruthChannelUnavailable: String { t(en: "Billing · GPU preserved (channel down)", zhHans: "计费中 · 显卡已保留（通道暂不可用）", zhHant: "計費中 · 顯示卡已保留（通道暫不可用）", ja: "課金中 · GPU 保持中（チャネル停止）", de: "Abrechnung · GPU aktiv (Kanal getrennt)") }
    public var computeCUPerHourUnit: String { t(en: "CU/hr", zhHans: "CU/小时", zhHant: "CU/小時", ja: "CU/時", de: "CU/Std.") }

    // Sentence Connectors & Tokens
    public var computeSentenceUse: String { t(en: "Use", zhHans: "用", zhHant: "用", ja: "使用", de: "Mit") }
    public var computeSentenceNo40GB: String { t(en: ", reject 40 GB pool", zhHans: "，不接受 40 GB 版本", zhHant: "，不接受 40 GB 版本", ja: "、40 GB 版は除外", de: ", ohne 40-GB-Variante") }
    public var computeSentenceComma: String { t(en: ", ", zhHans: "，", zhHant: "，", ja: "、", de: ", ") }
    public var computeSentenceRunLLM: String { t(en: "run", zhHans: "运行", zhHant: "執行", ja: "実行", de: "starte") }
    public var computeSentenceOpenComfy: String { t(en: "open ComfyUI with", zhHans: "打开 ComfyUI 并预载", zhHant: "開啟 ComfyUI 並預載", ja: "ComfyUI で事前読込", de: "öffne ComfyUI mit") }
    public var computeSentenceOpenNotebook: String { t(en: "open", zhHans: "打开", zhHant: "開啟", ja: "開く", de: "öffne") }
    public var computeSentenceViaPortPrefix: String { t(en: "via", zhHans: "通过", zhHant: "透過", ja: "経由", de: "über") }
    public var computeSentenceViaPortSuffix: String { t(en: ".", zhHans: "访问。", zhHant: "存取。", ja: "でアクセス。", de: ".") }
    public var computeSentenceIdlePrefix: String { t(en: "After", zhHans: "闲置", zhHant: "閒置", ja: "アイドル", de: "Nach") }
    public var computeSentenceIdleMid: String { t(en: "idle,", zhHans: "后", zhHant: "後", ja: "後に", de: "Leerlauf") }
    public var computeSentencePeriod: String { t(en: ".", zhHans: "。", zhHant: "。", ja: "。", de: ".") }
    public var computeTokenMountDrive: String { t(en: "mount Google Drive", zhHans: "挂载 Google Drive", zhHant: "掛載 Google Drive", ja: "Google Drive をマウント", de: "Google Drive einbinden") }
    public var computeTokenNoDrive: String { t(en: "skip Google Drive", zhHans: "不挂载云盘", zhHant: "不掛載雲端硬碟", ja: "Drive をマウントしない", de: "ohne Google Drive") }
    public func computeTokenLocalPort(_ port: Int) -> String {
        t(en: "local port \(port)", zhHans: "本机 \(port) 端口", zhHant: "本機 \(port) 連接埠", ja: "ローカルポート \(port)", de: "lokalen Port \(port)")
    }
    public func computeTokenPublicLinkAddon(_ minutes: Int) -> String {
        if minutes <= 0 {
            return t(
                en: "+ Cloudflare tunnel (session)",
                zhHans: "及 Cloudflare 常驻通道",
                zhHant: "及 Cloudflare 常駐通道",
                ja: "・Cloudflare 常駐トンネル",
                de: "+ Cloudflare-Tunnel (Sitzung)"
            )
        }
        return t(
            en: "+ \(minutes)m Cloudflare link",
            zhHans: "及 \(minutes) 分钟 Cloudflare 通道",
            zhHant: "及 \(minutes) 分鐘 Cloudflare 通道",
            ja: "・\(minutes)分 Cloudflare トンネル",
            de: "+ \(minutes) Min. Cloudflare-Link"
        )
    }
    public func computeTokenIdleMinutes(_ minutes: Int) -> String {
        t(en: "\(minutes) min", zhHans: "\(minutes) 分钟", zhHant: "\(minutes) 分鐘", ja: "\(minutes) 分", de: "\(minutes) Min.")
    }
    public var computeTokenSaveAndStop: String { t(en: "save and shut down", zhHans: "保存并关机", zhHant: "儲存並關機", ja: "保存して終了", de: "sichern und beenden") }
    public var computeTokenSaveWorksAndStop: String { t(en: "save outputs and shut down", zhHans: "保存作品并关机", zhHant: "儲存作品並關機", ja: "作品を保存して終了", de: "Ergebnisse sichern und beenden") }
    public var computeTokenStopDirect: String { t(en: "shut down directly", zhHans: "直接关机", zhHant: "直接關機", ja: "そのまま終了", de: "direkt beenden") }
    public var computeBlankNotebookName: String { t(en: "Blank Notebook", zhHans: "空白 Notebook", zhHant: "空白 Notebook", ja: "空白 Notebook", de: "Leeres Notebook") }

    // Token Help Texts
    public var computeHelpGPU: String { t(en: "Change GPU accelerator", zhHans: "更换显卡", zhHant: "更換顯示卡", ja: "GPU を変更", de: "GPU wechseln") }
    public var computeHelpDrive: String { t(en: "Choose whether to mount Google Drive", zhHans: "选择是否挂载 Google Drive", zhHant: "選擇是否掛載 Google Drive", ja: "Google Drive マウント設定", de: "Google-Drive-Einbindung wählen") }
    public var computeHelpModel: String { t(en: "Change model and quantization", zhHans: "更换模型与精度", zhHant: "更換模型與精度", ja: "モデルと量子化を変更", de: "Modell und Quantisierung ändern") }
    public var computeHelpPort: String { t(en: "Change local port and public link", zhHans: "更改本机端口与公网链接", zhHant: "變更本機連接埠與公網連結", ja: "ローカルポートと公開リンクを変更", de: "Lokalen Port & öffentlichen Link ändern") }
    public var computeHelpIdle: String { t(en: "Change idle auto-shutdown delay", zhHans: "更改闲置自动关机时长", zhHant: "變更閒置自動關機時長", ja: "アイドル自動終了時間を変更", de: "Leerlauf-Abschaltzeit ändern") }
    public var computeHelpShutdown: String { t(en: "Change action before shutdown", zhHans: "更改关机前保存方式", zhHant: "變更關機前儲存方式", ja: "終了前の動作を変更", de: "Aktion vor dem Beenden ändern") }

    // Popover Titles & Controls
    public var computePopGPUTitle: String { t(en: "Select GPU", zhHans: "选择显卡", zhHant: "選擇顯示卡", ja: "GPU を選択", de: "GPU auswählen") }
    public var computePopA100StrictToggle: String { t(en: "Reject 40 GB pool (80 GB only)", zhHans: "不接受 40 GB 版本", zhHant: "不接受 40 GB 版本", ja: "40 GB 版を除外（80 GB 限定）", de: "Nur 80-GB-Pool akzeptieren") }
    public var computePopHighMemToggle: String { t(en: "Request High-RAM host", zhHans: "申请高内存主机", zhHant: "申請高記憶體主機", ja: "大容量 RAM を要求", de: "High-RAM-Host anfordern") }
    public var computePopGPUTip: String { t(en: "A100 may allocate 40 GB or 80 GB. Turning on strict 80 GB automatically releases 40 GB instances and retries up to 3 times.", zhHans: "A100 可能分配到 40 GB 或 80 GB。开启后若拿到 40 GB 会自动释放并重新申请，最多重试 3 次。", zhHant: "A100 可能分配到 40 GB 或 80 GB。開啟後若拿到 40 GB 會自動釋放並重新申請，最多重試 3 次。", ja: "A100 は 40 GB または 80 GB が割り当てられます。有効にすると 40 GB を自動解放し最大 3 回再試行します。", de: "A100 kann 40 GB oder 80 GB zuweisen. Bei aktivierter Option werden 40-GB-Instanzen automatisch freigegeben (max. 3 Versuche).") }
    public var computePopDriveTitle: String { t(en: "Google Drive", zhHans: "Google Drive 云盘", zhHant: "Google Drive 雲端硬碟", ja: "Google Drive", de: "Google Drive") }
    public var computePopDriveMountSub: String { computePopDriveMountSub(for: .comfyui) }
    public func computePopDriveMountSub(for recipe: ComputeRecipe) -> String {
        switch recipe {
        case .comfyui:
            return t(en: "Authorize once per new machine; caches checkpoints and saves outputs", zhHans: "每台新机器启动时授权一次，可在云盘缓存模型并保存出图产物", zhHant: "每台新機器啟動時授權一次，可在雲端硬碟快取模型並儲存產物", ja: "新規マシン起動時に一度認可し、モデルキャッシュと成果物を保存", de: "Einmal pro Maschine autorisieren; speichert Checkpoints und Ergebnisse")
        case .notebook:
            return t(en: "Authorize once per new machine; mounts /content/drive/MyDrive for notebooks & files", zhHans: "每台新机器启动时授权一次，挂载至 /content/drive/MyDrive 方便读写文件与保存产物", zhHant: "每台新機器啟動時授權一次，掛載至 /content/drive/MyDrive 方便讀寫檔案與儲存產物", ja: "新規マシン起動時に一度認可し、/content/drive/MyDrive をマウント", de: "Einmal pro Maschine autorisieren; bindet /content/drive/MyDrive ein")
        case .llm:
            return t(en: "LLM inference does not use Drive (recommended off); enable only if you need Drive via SSH", zhHans: "LLM 推理服务本身不读写云盘（推荐不挂载）；仅需通过 SSH 访问云盘文件时才开启，每台新机器需重新授权", zhHant: "LLM 推論服務本身不讀寫雲端硬碟（建議不掛載）；僅需透過 SSH 存取雲端檔案時開啟，每台新機器需重新授權", ja: "LLM 推論自体は Drive を使用しません（オフ推奨）。SSH で Drive を使う場合のみ有効化", de: "LLM-Inferenz nutzt kein Drive (Aus empfohlen); nur aktivieren, falls Drive per SSH benötigt wird")
        }
    }
    public var computePopDriveSkipSub: String { computePopDriveSkipSub(for: .comfyui) }
    public func computePopDriveSkipSub(for recipe: ComputeRecipe) -> String {
        switch recipe {
        case .llm:
            return t(en: "Recommended for LLM: skip Drive authorization and connect directly once the model loads", zhHans: "LLM 推荐：跳过授权步骤，模型就绪后直接连通服务，不阻塞启动", zhHant: "LLM 建議：略過授權步驟，模型就緒後直接連通服務，不阻塞啟動", ja: "LLM 推奨：認可を省略し、モデル準備完了後すぐに接続", de: "Empfohlen für LLM: Autorisierung überspringen und direkt verbinden")
        case .comfyui, .notebook:
            return t(en: "Skip authorization; outputs are discarded when machine stops", zhHans: "跳过授权步骤，关机后机器内文件不会保留", zhHant: "略過授權步驟，關機後機器內檔案不會保留", ja: "認可を省略、終了時にファイルは破棄されます", de: "Autorisierung überspringen; Daten gehen beim Stopp verloren")
        }
    }
    public var computePopModelTitle: String { t(en: "Model & Precision", zhHans: "模型与精度", zhHant: "模型與精度", ja: "モデルと量子化", de: "Modell & Präzision") }
    public var computePopModelSearchPlaceholder: String { t(en: "Search models or enter org/repo", zhHans: "搜索模型或输入 org/repo", zhHant: "搜尋模型或輸入 org/repo", ja: "モデル検索または org/repo を入力", de: "Modelle suchen oder org/repo eingeben") }
    public var computePopModelCustomGuide: String { t(en: "No built-in match. Enter org/repo (e.g. Qwen/Qwen3-32B-GGUF) and press Enter to save and use any Hugging Face model.", zhHans: "未匹配到模型。直接输入“组织/仓库名”（如 Qwen/Qwen3-32B-GGUF）并回车，将自动保存并使用。", zhHant: "未匹配到模型。直接輸入「組織/儲存庫名」（如 Qwen/Qwen3-32B-GGUF）並按 Enter，將自動儲存並使用。", ja: "一致するモデルがありません。「組織/リポジトリ名」を入力して Enter で保存・適用できます。", de: "Kein Treffer. Geben Sie org/repo ein und drücken Sie Enter zum Speichern und Verwenden.") }
    public var computePopModelSearchOnHF: String { t(en: "Browse GGUF Models on Hugging Face", zhHans: "去 Hugging Face 搜索 GGUF 模型", zhHant: "前往 Hugging Face 搜尋 GGUF 模型", ja: "Hugging Face で GGUF モデルを探す", de: "GGUF-Modelle auf Hugging Face suchen") }
    public var computePopModelSearchOnHFGeneral: String { t(en: "Browse Models on Hugging Face", zhHans: "去 Hugging Face 搜索模型", zhHant: "前往 Hugging Face 搜尋模型", ja: "Hugging Face でモデルを探す", de: "Modelle auf Hugging Face suchen") }
    public var computePopModelCurrentCustom: String { t(en: "Custom Repo", zhHans: "自定义仓库", zhHant: "自訂儲存庫", ja: "カスタムリポジトリ", de: "Eigenes Repo") }
    public var computePopModelLiveHFSectionTitle: String { t(en: "Hugging Face GGUF", zhHans: "Hugging Face 实时搜索", zhHant: "Hugging Face 即時搜尋", ja: "Hugging Face GGUF 検索", de: "Hugging Face GGUF") }
    public var computePopModelSearchingHF: String { t(en: "Searching Hugging Face…", zhHans: "正在搜索 Hugging Face…", zhHant: "正在搜尋 Hugging Face…", ja: "Hugging Face を検索中…", de: "Durchsuche Hugging Face…") }
    public var computePopModelHFSearchNoResults: String { t(en: "No matching GGUF repos found", zhHans: "未找到匹配的 GGUF 仓库", zhHant: "找不到符合的 GGUF 儲存庫", ja: "一致する GGUF リポジトリが見つかりません", de: "Keine passenden GGUF-Repos gefunden") }
    public var computePopModelAddCustomAction: String { t(en: "Add Custom", zhHans: "自定义添加", zhHant: "自訂新增", ja: "カスタム追加", de: "Hinzufügen") }
    public var computePopModelRepoPlaceholder: String { t(en: "Hugging Face repo (e.g. Qwen/Qwen3-32B-GGUF)", zhHans: "输入 HF 仓库（如 Qwen/Qwen3-32B-GGUF）", zhHant: "輸入 HF 儲存庫（如 Qwen/Qwen3-32B-GGUF）", ja: "HF リポジトリ（例: Qwen/Qwen3-32B-GGUF）", de: "HF-Repo (z. B. Qwen/Qwen3-32B-GGUF)") }
    public var computePopModelAliasPlaceholder: String { t(en: "Display name (optional)", zhHans: "显示名称（可选，默认取仓库名）", zhHant: "顯示名稱（選填，預設取儲存庫名）", ja: "表示名（任意）", de: "Anzeigename (optional)") }
    public var computePopModelAddAndUse: String { t(en: "Add & Select", zhHans: "添加并使用", zhHant: "新增並使用", ja: "追加して選択", de: "Hinzufügen & wählen") }
    public var computePopModelInvalidRepoHint: String { t(en: "Use owner/repo format without spaces", zhHans: "请输入“组织/仓库名”格式且不含空格", zhHant: "請輸入「組織/儲存庫名」格式且不含空格", ja: "スペースなしの owner/repo 形式で入力してください", de: "Format owner/repo ohne Leerzeichen verwenden") }
    public var computePopModelSectionFavorites: String { t(en: "Favorites", zhHans: "已收藏", zhHant: "已收藏", ja: "お気に入り", de: "Favoriten") }
    public var computePopModelSectionCustom: String { t(en: "My Custom Models", zhHans: "我的自定义模型", zhHant: "我的自訂模型", ja: "カスタムモデル", de: "Eigene Modelle") }
    public var computePopModelSectionRecommended: String { t(en: "Built-in Presets", zhHans: "内置预设", zhHant: "內建預設", ja: "組み込みプリセット", de: "Integrierte Vorlagen") }
    public var computePopModelFavoriteHelp: String { t(en: "Favorite model", zhHans: "收藏模型", zhHant: "收藏模型", ja: "お気に入りに追加", de: "Modell favorisieren") }
    public var computePopModelUnfavoriteHelp: String { t(en: "Remove from favorites", zhHans: "取消收藏", zhHant: "取消收藏", ja: "お気に入りから削除", de: "Aus Favoriten entfernen") }
    public var computePopModelDeleteCustomHelp: String { t(en: "Remove custom model", zhHans: "删除该自定义模型", zhHant: "移除此自訂模型", ja: "カスタムモデルを削除", de: "Eigenes Modell entfernen") }
    public var computePopModelSaveFavoriteHelp: String { t(en: "Save & favorite this model", zhHans: "保存并收藏此模型", zhHant: "儲存並收藏此模型", ja: "保存してお気に入りに追加", de: "Speichern & favorisieren") }
    public var computePopQuantAuto: String { t(en: "Auto", zhHans: "自动", zhHant: "自動", ja: "自動", de: "Auto") }
    public var computePopRequiresTokenBadge: String { t(en: "Needs Token", zhHans: "需令牌", zhHant: "需權杖", ja: "要トークン", de: "Token nötig") }
    public var computePopCustomRepoApply: String { t(en: "Use Custom Repo", zhHans: "使用自定义仓库", zhHant: "使用自訂儲存庫", ja: "カスタムリポジトリを使用", de: "Benutzerdefiniertes Repo nutzen") }
    public var computePopPortTitle: String { t(en: "Local Access & Public Link", zhHans: "本机访问与公网链接", zhHant: "本機存取與公網連結", ja: "ローカルアクセスと公開リンク", de: "Lokaler Zugriff & Öffentlicher Link") }
    public var computePopPortPlaceholder: String { t(en: "1024-65535 (not 8080)", zhHans: "1024-65535（不可用 8080）", zhHant: "1024-65535（不可用 8080）", ja: "1024-65535（8080 不可）", de: "1024-65535 (nicht 8080)") }
    public var computePopPortExplain: String { t(en: "Traffic is forwarded locally over SSH without exposing your machine. Port 8080 is reserved by the cloud runtime.", zhHans: "服务通过本机加密通道映射到本地端口，无需暴露公网。8080 端口被云端运行环境占用，不可使用。", zhHant: "服務透過本機加密通道對應到本地連接埠，無需暴露公網。8080 連接埠被雲端環境佔用，不可使用。", ja: "ローカルポートへ安全に転送されます。8080 はクラウド環境で予約済みのため使用できません。", de: "Der Dienst wird sicher lokal weitergeleitet. Port 8080 ist von der Cloud-Laufzeit reserviert.") }
    public var computePopPublicToggle: String { t(en: "Also enable Cloudflare tunnel (recommended)", zhHans: "同时开启 Cloudflare 通道（推荐）", zhHant: "同時開啟 Cloudflare 通道（推薦）", ja: "Cloudflare トンネルも有効化（推奨）", de: "Cloudflare-Tunnel ebenfalls aktivieren (empfohlen)") }
    public var computePopPublicDuration: String { t(en: "Cloudflare tunnel lifetime", zhHans: "Cloudflare 通道有效时长", zhHant: "Cloudflare 通道有效時長", ja: "Cloudflare トンネル有効期間", de: "Cloudflare-Tunnel-Laufzeit") }
    public var computeCloudflareDurationSessionLifetimeShort: String { t(en: "Session", zhHans: "常驻", zhHant: "常駐", ja: "常駐", de: "Sitzung") }
    public var computeCloudflareDurationSessionLifetimeNote: String { t(en: "Stays open for the entire GPU session until you close it or stop the machine.", zhHans: "随本次运行常驻（仅主动断开或停机时关闭），不会中途自动断线。", zhHant: "隨本次執行常駐（僅主動中斷或停機時關閉），不會中途自動斷線。", ja: "セッション終了または手動切断まで常駐し、自動で切れません。", de: "Bleibt für die gesamte GPU-Sitzung aktiv, bis Sie ihn schließen oder die Maschine stoppen.") }
    public var computeCloudflareDurationTimedNote: String { t(en: "Auto-closes Cloudflare after the timer expires without affecting your GPU or SSH.", zhHans: "到达设定时长后自动关闭 Cloudflare 通道，不影响云端显卡与本机 SSH。", zhHant: "到達設定時長後自動關閉 Cloudflare 通道，不影響雲端顯示卡與本機 SSH。", ja: "期限後に Cloudflare のみ自動終了します（GPU・SSH には影響しません）。", de: "Schließt Cloudflare nach Ablauf automatisch ohne GPU oder SSH zu stoppen.") }
    public var computePopIdleTitle: String { t(en: "Idle Auto-Shutdown", zhHans: "闲置自动关机", zhHant: "閒置自動關機", ja: "アイドル自動終了", de: "Automatische Abschaltung bei Leerlauf") }
    public var computePopShutdownTitle: String { t(en: "Before Shutdown", zhHans: "关机前动作", zhHant: "關機前動作", ja: "終了前の動作", de: "Vor dem Beenden") }
    public var computePopShutdownNeedsDrive: String { t(en: "Mount Google Drive first to enable saving before shutdown.", zhHans: "未挂载 Google Drive 时，仅支持直接关机。", zhHant: "未掛載 Google Drive 時，僅支援直接關機。", ja: "Google Drive 未マウント時は直接終了のみ選択できます。", de: "Ohne Google Drive ist nur direktes Beenden möglich.") }

    // VRAM Fit Bar
    public var computeVRAMWeights: String { t(en: "Model", zhHans: "模型", zhHant: "模型", ja: "モデル", de: "Modell") }
    public var computeVRAMContext: String { t(en: "Context", zhHans: "上下文", zhHant: "上下文", ja: "コンテキスト", de: "Kontext") }
    public var computeVRAMSystem: String { t(en: "System", zhHans: "系统", zhHant: "系統", ja: "システム", de: "System") }
    public var computeVRAMFree: String { t(en: "Free", zhHans: "剩余", zhHant: "剩餘", ja: "空き", de: "Frei") }
    public var computeVRAMOverflow: String { t(en: "Exceeds by", zhHans: "超出", zhHant: "超出", ja: "超過", de: "Überschritten um") }
    public var computeVRAMConservativeNote: String { t(en: "Estimated for 40 GB pool", zhHans: "按 40 GB 版本估算", zhHant: "按 40 GB 版本估算", ja: "40 GB 版で保守的に見積もり", de: "Für 40-GB-Pool geschätzt") }
    public var computeVRAMUnknownLegend: String { t(en: "Model VRAM metadata unavailable · confirm before launching", zhHans: "缺少模型显存元数据 · 启动前需二次确认", zhHant: "缺少模型顯存中繼資料 · 啟動前需二次確認", ja: "VRAM メタデータ不足 · 起動前に確認が必要", de: "VRAM-Metadaten fehlen · Bestätigung vor Start nötig") }

    // Reason Slot & Blockers
    public func computeEstimateReadyText(rate: Double, runnableDuration: String?) -> String {
        let rateText = String(format: "%.1f", rate)
        if let runnableDuration {
            return t(
                en: "Approx \(rateText) CU/hr · balance covers ~\(runnableDuration)",
                zhHans: "约 \(rateText) CU/小时 · 余额够跑约 \(runnableDuration)",
                zhHant: "約 \(rateText) CU/小時 · 餘額夠跑約 \(runnableDuration)",
                ja: "約 \(rateText) CU/時 · 残高で約 \(runnableDuration) 稼働可能",
                de: "Ca. \(rateText) CU/Std. · Guthaben reicht für ~\(runnableDuration)"
            )
        }
        return t(
            en: "Approx \(rateText) CU/hr",
            zhHans: "约 \(rateText) CU/小时",
            zhHant: "約 \(rateText) CU/小時",
            ja: "約 \(rateText) CU/時",
            de: "Ca. \(rateText) CU/Std."
        )
    }
    public var computeBlockOffline: String { t(en: "Network or proxy unavailable", zhHans: "网络或代理不可用", zhHant: "網路或代理無法使用", ja: "ネットワークまたはプロキシが利用不可", de: "Netzwerk oder Proxy nicht erreichbar") }
    public var computeBlockPySocks: String { t(en: "Colab tools need a quick repair to use your SOCKS5 proxy", zhHans: "Colab 工具需要修复一下才能通过 SOCKS5 代理使用", zhHant: "Colab 工具需要修復一下才能透過 SOCKS5 代理使用", ja: "SOCKS5 プロキシを使うには Colab ツールの修復が必要です", de: "Die Colab-Tools brauchen eine kurze Reparatur für Ihren SOCKS5-Proxy") }
    public var computeBlockCLIMissing: String { t(en: "Colab command-line tool not found", zhHans: "未检测到 Colab 命令行工具", zhHant: "未偵測到 Colab 命令列工具", ja: "Colab コマンドラインツールが見つかりません", de: "Colab-Befehlszeilentool nicht gefunden") }
    public var computeBlockKeyringLocked: String { t(en: "System Keychain is locked", zhHans: "系统钥匙串已锁定，请先解锁", zhHant: "系統鑰匙圈已鎖定，請先解鎖", ja: "キーチェーンがロックされています", de: "Schlüsselbund ist gesperrt") }
    public var computeBlockNoAccount: String { t(en: "Sign in to a Google Colab account first", zhHans: "请先登录 Google 账号", zhHant: "請先登入 Google 帳號", ja: "先に Google アカウントへサインインしてください", de: "Bitte zuerst mit einem Google-Konto anmelden") }
    public var computeBlockAccountExpired: String { t(en: "Account authorization expired; re-authorize to continue", zhHans: "账号授权已过期，请重新授权", zhHant: "帳號授權已過期，請重新授權", ja: "アカウントの認可期限が切れています", de: "Kontoautorisierung abgelaufen, bitte neu anmelden") }
    public var computeBlockSSHKey: String { t(en: "Local Ed25519 SSH key is required (RSA keys are rejected)", zhHans: "本机缺少可用的 Ed25519 密钥（仅 RSA 密钥无法连接）", zhHant: "本機缺少可用的 Ed25519 金鑰（僅 RSA 金鑰無法連線）", ja: "Ed25519 SSH 鍵が必要です（RSA のみは不可）", de: "Lokaler Ed25519-SSH-Schlüssel erforderlich (RSA nicht unterstützt)") }
    public func computeBlockMissingHFToken(_ modelName: String) -> String {
        t(en: "\(modelName) requires a Hugging Face token", zhHans: "\(modelName) 需要配置 Hugging Face 令牌", zhHant: "\(modelName) 需要設定 Hugging Face 權杖", ja: "\(modelName) には Hugging Face トークンが必要です", de: "\(modelName) benötigt ein Hugging-Face-Token")
    }
    public var computeBlockPort8080: String { t(en: "Port 8080 is reserved by Colab; choose another port", zhHans: "8080 端口被云端环境占用，请换一个端口", zhHant: "8080 連接埠被雲端環境佔用，請換一個連接埠", ja: "ポート 8080 は予約済みです。別のポートを指定してください", de: "Port 8080 ist reserviert; bitte anderen Port wählen") }
    public var computeBlockPortRange: String { t(en: "Port must be between 1024 and 65535", zhHans: "端口需在 1024 到 65535 之间", zhHant: "連接埠需在 1024 到 65535 之間", ja: "ポートは 1024〜65535 の範囲で指定してください", de: "Port muss zwischen 1024 und 65535 liegen") }
    public func computeBlockBalanceUnknown(floor: Double) -> String {
        let f = String(format: "%.1f", floor)
        return t(
            en: "Compute balance not synced yet; refresh balance before running (floor \(f) CU)",
            zhHans: "尚未同步算力余额，为防止超支请先刷新余额（保护底线 \(f) CU）",
            zhHant: "尚未同步算力餘額，為防止超支請先重新整理餘額（保護底線 \(f) CU）",
            ja: "計算残高が未同期です。超過利用を防ぐため先に残高を更新してください（下限 \(f) CU）",
            de: "Guthaben noch nicht synchronisiert; bitte zuerst aktualisieren (Schutzgrenze \(f) CU)"
        )
    }
    public func computeBlockBalanceFloor(balance: Double, floor: Double) -> String {
        let b = String(format: "%.1f", balance)
        let f = String(format: "%.1f", floor)
        return t(en: "Balance \(b) CU is at or below the \(f) CU floor", zhHans: "余额 \(b) CU 低于保护底线 \(f) CU", zhHant: "餘額 \(b) CU 低於保護底線 \(f) CU", ja: "残高 \(b) CU が保護ライン \(f) CU 以下です", de: "Guthaben \(b) CU unter Schutzgrenze \(f) CU")
    }
    public func computeBlockVRAMInsufficient(required: Double, capacity: Double) -> String {
        let req = String(format: "%.1f", required)
        let cap = String(format: "%.0f", capacity)
        return t(en: "Needs ~\(req) GB VRAM, exceeding \(cap) GB capacity", zhHans: "预计需要 \(req) GB 显存，超出 \(cap) GB 上限", zhHant: "預計需要 \(req) GB 顯存，超出 \(cap) GB 上限", ja: "推定 \(req) GB の VRAM が必要（上限 \(cap) GB 超過）", de: "Benötigt ca. \(req) GB VRAM (Limit \(cap) GB überschritten)")
    }

    // Quick-fix action titles
    public var computeFixOpenConfig: String { t(en: "Configure", zhHans: "前往配置", zhHant: "前往設定", ja: "設定へ", de: "Konfigurieren") }
    public var computeFixRefreshBalance: String { t(en: "Refresh Balance", zhHans: "刷新余额", zhHant: "重新整理餘額", ja: "残高を更新", de: "Guthaben aktualisieren") }
    public var computeFixSignIn: String { t(en: "Sign In", zhHans: "登录账号", zhHant: "登入帳號", ja: "サインイン", de: "Anmelden") }
    public var computeFixGenerateKey: String { t(en: "Generate Ed25519 Key", zhHans: "生成密钥", zhHant: "產生金鑰", ja: "鍵を生成", de: "Schlüssel erzeugen") }
    public var computeFixAddToken: String { t(en: "Add Token", zhHans: "填写令牌", zhHant: "填寫權杖", ja: "トークンを設定", de: "Token hinzufügen") }
    public func computeFixSwitchQuant(_ quant: String) -> String {
        t(en: "Use \(quant)", zhHans: "改用 \(quant)", zhHant: "改用 \(quant)", ja: "\(quant) に変更", de: "\(quant) nutzen")
    }
    public var computeFixLock80GB: String { t(en: "Require 80 GB", zhHans: "锁定 80 GB", zhHant: "鎖定 80 GB", ja: "80 GB を指定", de: "80 GB erzwingen") }
    public var computeFixUpgradeA100: String { t(en: "Switch to A100", zhHans: "换 A100", zhHant: "換 A100", ja: "A100 に変更", de: "Auf A100 wechseln") }
    public var computeFixUpgradeG4: String { t(en: "Switch to G4 (96 GB)", zhHans: "换 G4 (96 GB)", zhHant: "換 G4 (96 GB)", ja: "G4 (96 GB) に変更", de: "Auf G4 (96 GB) wechseln") }
    public func computeFixUpgradeGPU(_ gpuName: String) -> String {
        t(
            en: "Switch to \(gpuName)",
            zhHans: "换 \(gpuName)",
            zhHant: "換 \(gpuName)",
            ja: "\(gpuName) に変更",
            de: "Auf \(gpuName) wechseln"
        )
    }
    public func computeFormatRunnableDuration(hours: Int, minutes: Int) -> String {
        if hours > 0 {
            return t(
                en: "\(hours)h \(minutes)m",
                zhHans: "\(hours) 小时 \(minutes) 分",
                zhHant: "\(hours) 小時 \(minutes) 分",
                ja: "\(hours) 時間 \(minutes) 分",
                de: "\(hours) Std. \(minutes) Min."
            )
        }
        return t(
            en: "\(minutes)m",
            zhHans: "\(minutes) 分钟",
            zhHant: "\(minutes) 分鐘",
            ja: "\(minutes) 分",
            de: "\(minutes) Min."
        )
    }
    public var computeAccountSwitchBusyError: String {
        t(
            en: "Stop the active compute run before switching Google Colab accounts.",
            zhHans: "当前有云算力任务正在运行或启动中，请先停止后再切换账号。",
            zhHant: "目前有雲算力任務正在執行或啟動中，請先停止後再切換帳號。",
            ja: "計算タスクが稼働または起動中です。停止してからアカウントを切り替えてください。",
            de: "Bitte stoppen Sie den laufenden Rechenauftrag, bevor Sie das Konto wechseln."
        )
    }
    public var computeAccountRemoveBusyError: String {
        t(
            en: "Stop the active compute run before removing a Google Colab account.",
            zhHans: "当前有云算力任务正在运行或启动中，请先停止后再移除账号。",
            zhHant: "目前有雲算力任務正在執行或啟動中，請先停止後再移除帳號。",
            ja: "計算タスクが稼働または起動中です。停止してからアカウントを削除してください。",
            de: "Bitte stoppen Sie den laufenden Rechenauftrag, bevor Sie das Konto entfernen."
        )
    }

    // Primary Stage Actions & Starting Progress
    public var computeStartRun: String { t(en: "Start Running", zhHans: "开始运行", zhHant: "開始執行", ja: "実行開始", de: "Starten") }
    public var computeCancelRun: String { t(en: "Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル", de: "Abbrechen") }
    public var computeCancelledNoCharge: String { t(en: "Cancelled · no charges incurred", zhHans: "已取消 · 没有产生费用", zhHant: "已取消 · 沒有產生費用", ja: "キャンセル済み · 課金なし", de: "Abgebrochen · keine Kosten entstanden") }
    public var computeCancelledReattachNote: String { t(en: "Detached locally · remote machine continues running", zhHans: "已取消接管 · 远端机器保持运行且未计入本次花费", zhHant: "已取消接管 · 遠端機器保持執行且未計入本次花費", ja: "接続を解除しました · リモートマシンは稼働継続", de: "Lokal getrennt · Remote-Maschine läuft weiter") }
    public var computeStagePreflight: String { t(en: "Checking network, credentials, and environment…", zhHans: "正在检查网络、账号与运行环境…", zhHant: "正在檢查網路、帳號與執行環境…", ja: "ネットワークと環境を確認中…", de: "Prüfe Netzwerk, Zugangsdaten und Umgebung…") }
    public func computeStageAllocating(gpu: String, attempt: Int) -> String {
        if attempt > 1 {
            return t(en: "Re-requesting \(gpu) machine (attempt \(attempt)/3)…", zhHans: "正在重新申请 \(gpu) 机器（第 \(attempt)/3 次）…", zhHant: "正在重新申請 \(gpu) 機器（第 \(attempt)/3 次）…", ja: "\(gpu) を再割り当て中（\(attempt)/3 回目）…", de: "Fordere \(gpu) erneut an (Versuch \(attempt)/3)…")
        }
        return t(en: "Requesting \(gpu) machine from Colab…", zhHans: "正在向云端申请 \(gpu) 机器…", zhHant: "正在向雲端申請 \(gpu) 機器…", ja: "クラウドに \(gpu) マシンを要求中…", de: "Fordere \(gpu)-Maschine in der Cloud an…")
    }
    public var computeStageMountingDrive: String { t(en: "Waiting for Google Drive authorization…", zhHans: "等待完成 Google Drive 授权并验证挂载…", zhHant: "等待完成 Google Drive 授權並驗證掛載…", ja: "Google Drive の認可とマウント確認を待機中…", de: "Warte auf Google-Drive-Freigabe und Prüfung…") }
    public var computeStagePullingModel: String { t(en: "Downloading and preparing model weights…", zhHans: "正在拉取并准备模型权重…", zhHant: "正在拉取並準備模型權重…", ja: "モデル重みをダウンロード中…", de: "Lade Modellgewichte herunter…") }
    public var computeStageStartingService: String { t(en: "Starting inference service and verifying GPU…", zhHans: "正在启动服务并检查显存就绪…", zhHant: "正在啟動服務並檢查顯存就緒…", ja: "サービスを起動し GPU 準備を確認中…", de: "Starte Dienst und prüfe GPU-Bereitschaft…") }
    public var computeStageExposingTunnel: String { t(en: "Opening local SSH & Cloudflare channels…", zhHans: "正在并行建立本机 SSH 与 Cloudflare 访问通道…", zhHant: "正在並行建立本機 SSH 與 Cloudflare 存取通道…", ja: "ローカル SSH と Cloudflare トンネルを並列構築中…", de: "Öffne lokalen SSH- und Cloudflare-Kanal parallel…") }
    public var computeStageReattaching: String { t(en: "Reconnecting to running cloud machine…", zhHans: "正在重新接管运行中的云端机器…", zhHant: "正在重新接管執行中的雲端機器…", ja: "稼働中のクラウドマシンへ再接続中…", de: "Verbinde erneut mit laufender Cloud-Maschine…") }
    public var computeStageCanceling: String { t(en: "Cancelling and verifying cleanup…", zhHans: "正在取消并确认释放资源…", zhHant: "正在取消並確認釋放資源…", ja: "キャンセルおよび解放を確認中…", de: "Breche ab und prüfe Freigabe…") }

    // Drive Consent Inline Bar
    public var computeDriveConsentPrompt: String { computeDriveConsentPrompt(for: .comfyui) }
    public func computeDriveConsentPrompt(for recipe: ComputeRecipe) -> String {
        switch recipe {
        case .comfyui:
            return t(en: "Google Drive is used to cache checkpoints and save ComfyUI outputs. Click Allow in the browser, then return here to confirm—or click Skip Drive for a temporary run.", zhHans: "需要 Google Drive 授权以在云盘缓存模型与保存产物：请在浏览器点击允许后回到此处点击“我已授权”；如只需临时运行，可直接点击“跳过云盘继续”。", zhHant: "需要 Google Drive 授權以在雲端硬碟快取模型與儲存產物：請在瀏覽器點擊允許後回到此處點擊「我已授權」；若只需臨時執行，可直接點擊「略過雲端硬碟繼續」。", ja: "モデルと成果物を保存するため Google Drive 認可が必要です。ブラウザで許可後に「認可しました」を押すか、一時実行なら「Drive をスキップ」を選んでください。", de: "Google Drive speichert Checkpoints und ComfyUI-Ergebnisse dauerhaft. Im Browser erlauben und hier bestätigen – oder für einen temporären Lauf Drive überspringen.")
        case .notebook:
            return t(en: "Google Drive mounts /content/drive/MyDrive for your notebooks and files. Click Allow in the browser, then return here to confirm—or click Skip Drive to continue without Drive.", zhHans: "需要 Google Drive 授权以挂载 /content/drive/MyDrive：请在浏览器点击允许后回到此处点击“我已授权”；如暂不需要，可直接点击“跳过云盘继续”。", zhHant: "需要 Google Drive 授權以掛載 /content/drive/MyDrive：請在瀏覽器點擊允許後回到此處點擊「我已授權」；若暫不需要，可直接點擊「略過雲端硬碟繼續」。", ja: "/content/drive/MyDrive をマウントするため Google Drive 認可が必要です。ブラウザで許可後に「認可しました」を押すか、「Drive をスキップ」を選んでください。", de: "Google Drive bindet /content/drive/MyDrive für Notebooks und Dateien ein. Im Browser erlauben und hier bestätigen – oder Drive überspringen.")
        case .llm:
            return t(en: "LLM inference does not require Google Drive. Click Skip Drive to connect immediately, or authorize in the browser and confirm if you need /content/drive over SSH.", zhHans: "LLM 推理服务本身不依赖 Google Drive，如无需通过 SSH 访问云盘文件，可直接点击“跳过云盘继续”立即连接；如需挂载，请在浏览器点击允许后回到此处点击“我已授权”。", zhHant: "LLM 推論服務本身不依賴 Google Drive，若無需透過 SSH 存取雲端檔案，可直接點擊「略過雲端硬碟繼續」立即連線；如需掛載，請在瀏覽器允許後點擊「我已授權」。", ja: "LLM 推論は Google Drive を必要としません。「Drive をスキップ」ですぐに接続するか、SSH で使う場合のみブラウザで許可後に「認可しました」を押してください。", de: "LLM-Inferenz benötigt kein Google Drive. Klicken Sie „Drive überspringen“, um sofort zu verbinden, oder autorisieren Sie im Browser für SSH-Zugriff auf /content/drive.")
        }
    }
    public var computeDriveConsentWaitingPrompt: String { t(en: "Checking Google Drive mount status and preparing authorization link…", zhHans: "正在检查 Google Drive 挂载状态并获取授权链接…", zhHant: "正在檢查 Google Drive 掛載狀態並取得授權連結…", ja: "Google Drive のマウント状態を確認し認可リンクを取得中…", de: "Prüfe Google-Drive-Status und bereite Autorisierungslink vor…") }
    public var computeDriveConsentExpiredPrompt: String { t(en: "Authorization link expired or Drive not mounted yet", zhHans: "授权链接已过期或尚未检测到云盘挂载", zhHant: "授權連結已過期或尚未偵測到雲端硬碟掛載", ja: "認可リンクが期限切れ、またはマウント未確認です", de: "Link abgelaufen oder Google Drive noch nicht eingebunden") }
    public var computeDriveOpenAuthPage: String { t(en: "Open Auth Page", zhHans: "打开授权页", zhHant: "開啟授權頁", ja: "認可ページを開く", de: "Freigabeseite öffnen") }
    public var computeDriveVerifyMount: String { t(en: "I've Authorized", zhHans: "我已授权", zhHant: "我已授權", ja: "認可しました", de: "Autorisiert") }
    public var computeDriveRenewLink: String { t(en: "Get New Link", zhHans: "获取新链接", zhHant: "取得新連結", ja: "新しいリンクを取得", de: "Neuen Link anfordern") }
    public var computeDriveSkipContinue: String { t(en: "Skip Drive", zhHans: "跳过云盘继续", zhHant: "略過雲端硬碟繼續", ja: "Drive をスキップ", de: "Drive überspringen") }
    public func computeDriveAutoCancelCountdown(_ formatted: String) -> String {
        t(en: "Auth timeout in \(formatted) (GPU stays active)", zhHans: "\(formatted) 后授权超时（显卡保持计费）", zhHant: "\(formatted) 後授權逾時（顯示卡保持計費）", ja: "\(formatted) 後に認可タイムアウト（GPU 課金継続）", de: "Zeitlimit in \(formatted) (GPU läuft weiter)")
    }
    public var computeDriveVerifyingBadge: String { t(en: "Verifying mount…", zhHans: "正在验证挂载…", zhHant: "正在驗證掛載…", ja: "マウント確認中…", de: "Prüfe Einbindung…") }
    public func computeDriveNotDetectedDetail(hasFuse: Bool, hasMyDrive: Bool) -> String {
        if !hasFuse && !hasMyDrive {
            return t(en: "No fuse.drive entry in /proc/mounts and /content/drive/MyDrive was not found. Complete Google Drive authorization in your browser, then request a new link or skip Drive.", zhHans: "未在 /proc/mounts 检测到 fuse.drive 挂载点，且 /content/drive/MyDrive 目录不存在。请确认已在浏览器完成 Google Drive 授权，然后点击“获取新链接”重试或跳过云盘。", zhHant: "未在 /proc/mounts 偵測到 fuse.drive 掛載點，且 /content/drive/MyDrive 目錄不存在。請確認已在瀏覽器完成授權，再點「取得新連結」重試或略過雲端硬碟。", ja: "/proc/mounts に fuse.drive が無く /content/drive/MyDrive も見つかりません。ブラウザで認可を完了してから新しいリンクを取得するかスキップしてください。", de: "Kein fuse.drive-Eintrag in /proc/mounts und /content/drive/MyDrive nicht gefunden. Bitte Autorisierung im Browser abschließen und neuen Link anfordern oder Drive überspringen.")
        }
        if hasFuse && !hasMyDrive {
            return t(en: "fuse.drive is mounted, but /content/drive/MyDrive is not visible yet. Request a new link to retry or skip Drive.", zhHans: "已检测到 fuse.drive 挂载，但尚未出现 /content/drive/MyDrive 目录。请点击“获取新链接”重试或跳过云盘。", zhHant: "已偵測到 fuse.drive 掛載，但尚未出現 /content/drive/MyDrive 目錄。請點擊「取得新連結」重試或略過雲端硬碟。", ja: "fuse.drive はマウント済みですが /content/drive/MyDrive がまだ見えません。新しいリンクを取得して再試行するかスキップしてください。", de: "fuse.drive ist eingebunden, aber /content/drive/MyDrive ist noch nicht sichtbar. Neuen Link anfordern oder Drive überspringen.")
        }
        return t(en: "/content/drive/MyDrive exists locally, but /proc/mounts does not report an active fuse.drive mount. Complete authorization and retry.", zhHans: "存在 /content/drive/MyDrive 目录，但 /proc/mounts 未检测到有效的 fuse.drive 挂载。请完成浏览器授权后重试。", zhHant: "存在 /content/drive/MyDrive 目錄，但 /proc/mounts 未偵測到有效的 fuse.drive 掛載。請完成瀏覽器授權後重試。", ja: "/content/drive/MyDrive は存在しますが /proc/mounts に有効な fuse.drive マウントがありません。認可を完了して再試行してください。", de: "/content/drive/MyDrive existiert, aber /proc/mounts meldet kein aktives fuse.drive. Bitte Autorisierung abschließen und wiederholen.")
    }
    public var computeDriveTimedOutErrorSummary: String {
        t(en: "Google Drive authorization timed out after 120 seconds (cloud GPU stays alive and billing).", zhHans: "120 秒内未完成 Google Drive 授权（云端 GPU 保持运行与计费，未被自动销毁）。", zhHant: "120 秒內未完成 Google Drive 授權（雲端 GPU 保持執行與計費，未被自動銷毀）。", ja: "120 秒以内に Google Drive の認可が完了しませんでした（クラウド GPU は稼働・課金を継続中）。", de: "Google-Drive-Autorisierung nach 120 Sekunden abgelaufen (Cloud-GPU läuft und wird weiter abgerechnet).")
    }
    public var computeDriveNotificationTitle: String {
        t(en: "Google Drive Authorization Needed", zhHans: "需要 Google Drive 授权", zhHant: "需要 Google Drive 授權", ja: "Google Drive の認可が必要です", de: "Google-Drive-Autorisierung erforderlich")
    }
    public func computeDriveNotificationBody(slotAlias: String, gpu: String) -> String {
        t(
            en: "\(slotAlias) (\(gpu)) is allocated and billing. Open Himalaya to authorize Google Drive or skip Drive to continue.",
            zhHans: "\(slotAlias)（\(gpu)）已分配并开始计费，请回到 Himalaya 完成 Google Drive 授权或点击跳过云盘继续。",
            zhHant: "\(slotAlias)（\(gpu)）已分配並開始計費，請回到 Himalaya 完成 Google Drive 授權或點擊略過雲端硬碟繼續。",
            ja: "\(slotAlias)（\(gpu)）は確保・課金中です。Himalaya で Google Drive を認可するかスキップして続行してください。",
            de: "\(slotAlias) (\(gpu)) ist zugewiesen und aktiv. Öffne Himalaya für die Drive-Freigabe oder überspringe Drive."
        )
    }

    // Running Stage
    public var computeRunningReadyKicker: String { t(en: "Ready · Local endpoint", zhHans: "已就绪 · 本机访问地址", zhHant: "已就緒 · 本機存取位址", ja: "準備完了 · ローカル接続先", de: "Bereit · Lokaler Endpunkt") }
    public var computeRunningLocalKicker: String { t(en: "Local access address", zhHans: "本机访问地址", zhHant: "本機存取位址", ja: "ローカルアクセス先", de: "Lokale Zugriffsadresse") }
    public var computeRunningCloudflareReadyKicker: String { t(en: "Ready · via Cloudflare channel", zhHans: "已就绪 · Cloudflare 通道已接管", zhHant: "已就緒 · Cloudflare 通道已接管", ja: "準備完了 · Cloudflare チャネル稼働中", de: "Bereit · über Cloudflare-Kanal") }
    public var computeRunningCloudflareActiveKicker: String { t(en: "Active access address (Cloudflare)", zhHans: "当前可用地址（Cloudflare 通道）", zhHant: "目前可用位址（Cloudflare 通道）", ja: "利用可能なアドレス（Cloudflare）", de: "Aktive Zugriffsadresse (Cloudflare)") }
    public var computeCopyAddress: String { t(en: "Copy Address", zhHans: "复制地址", zhHant: "複製位址", ja: "アドレスをコピー", de: "Adresse kopieren") }
    public var computeCopiedShort: String { t(en: "Copied", zhHans: "已复制", zhHant: "已複製", ja: "コピー済み", de: "Kopiert") }
    public var computeCopyCurl: String { t(en: "Copy curl", zhHans: "复制 curl", zhHant: "複製 curl", ja: "curl をコピー", de: "curl kopieren") }
    public var computeOpenInBrowser: String { t(en: "Open in Browser", zhHans: "在浏览器打开", zhHant: "在瀏覽器開啟", ja: "ブラウザで開く", de: "Im Browser öffnen") }
    public var computeMeterElapsed: String { t(en: "Elapsed", zhHans: "已运行", zhHant: "已執行", ja: "稼働時間", de: "Laufzeit") }
    public var computeMeterCost: String { t(en: "Session Cost", zhHans: "本次花费", zhHant: "本次花費", ja: "今回の消費", de: "Bisherige Kosten") }
    public var computeMeterVRAM: String { t(en: "VRAM", zhHans: "显存", zhHant: "顯存", ja: "VRAM", de: "VRAM") }
    public var computeMeterRemaining: String { t(en: "Remaining", zhHans: "剩余", zhHant: "剩餘", ja: "残り", de: "Verbleibend") }
    public var computeRenewAction: String { t(en: "Renew", zhHans: "续期", zhHant: "續期", ja: "延長", de: "Verlängern") }
    public var computeRenew2Hours: String { t(en: "Extend by 2 Hours", zhHans: "续期 2 小时", zhHant: "續期 2 小時", ja: "2 時間延長", de: "Um 2 Stunden verlängern") }
    public var computeRenewedShort: String { t(en: "+2h", zhHans: "已续期", zhHant: "已續期", ja: "延長済み", de: "+2 Std.") }
    public var computePublicLinkLabel: String { t(en: "Cloudflare channel", zhHans: "Cloudflare 通道", zhHant: "Cloudflare 通道", ja: "Cloudflare チャネル", de: "Cloudflare-Kanal") }
    public var computeClosePublicLink: String { t(en: "Close", zhHans: "关闭", zhHant: "關閉", ja: "閉じる", de: "Schließen") }
    public var computeChannelSSHLabel: String { t(en: "Local Private Channel (SSH)", zhHans: "本机私密通道（SSH）", zhHant: "本機私密通道（SSH）", ja: "ローカル専用チャネル（SSH）", de: "Lokaler privater Kanal (SSH)") }
    public var computeChannelCloudflareLabel: String { t(en: "Cloudflare Channel", zhHans: "Cloudflare 通道", zhHant: "Cloudflare 通道", ja: "Cloudflare チャネル", de: "Cloudflare-Kanal") }
    public var computeChannelCloudflareSessionBadge: String { t(en: "Session-wide", zhHans: "随会话常驻", zhHant: "隨工作階段常駐", ja: "セッション常駐", de: "Sitzungsdauer") }
    public var computeChannelCloudflareSessionBadgeHelp: String { t(en: "Stays active for the full GPU session until you close this channel or stop the machine.", zhHans: "随本次运行常驻，仅在你手动关闭通道或停止显卡时断开。", zhHant: "隨本次執行常駐，僅在你手動關閉通道或停止顯示卡時中斷。", ja: "このチャネルを手動で閉じるかマシンを停止するまで常駐します。", de: "Bleibt für die gesamte GPU-Sitzung aktiv, bis Sie den Kanal schließen oder die Maschine stoppen.") }
    public func computeChannelCLIRouteExternal(_ endpoint: String) -> String {
        t(en: "Python CLI route: external proxy \(endpoint)", zhHans: "Python CLI 链路：经外部代理 \(endpoint)", zhHant: "Python CLI 鏈路：經外部代理 \(endpoint)", ja: "Python CLI 経路：外部プロキシ \(endpoint)", de: "Python-CLI-Route: externer Proxy \(endpoint)")
    }
    public var computeChannelCLIRouteDirect: String {
        t(en: "Python CLI route: direct / system TUN (no proxy env injected)", zhHans: "Python CLI 链路：直连 / 系统 TUN（不注入代理变量）", zhHant: "Python CLI 鏈路：直連 / 系統 TUN（不注入代理變數）", ja: "Python CLI 経路：ダイレクト / システム TUN（プロキシ変数なし）", de: "Python-CLI-Route: Direkt / System-TUN (ohne Proxy-Umgebung)")
    }
    public var computeChannelPreserveHelpTitle: String {
        t(en: "Network Route & Offline GPU Release", zhHans: "链路说明与断网释放显卡", zhHant: "鏈路說明與斷網釋放顯示卡", ja: "通信経路とオフライン時の GPU 解放", de: "Netzwerkroute & Offline-GPU-Freigabe")
    }
    public var computeChannelPreserveHelpBody: String {
        t(
            en: "• Python CLI & SSH: All colab-cli commands, GPU sniping, and local SSH handshakes follow your Proxy Hub setting automatically (external proxy injects HTTP/HTTPS/ALL_PROXY; direct/TUN injects none).\n• Cloudflare Tunnel: Connects outbound directly from Google Colab to Cloudflare edge, bypassing your local proxy.\n• Releasing GPU if offline: Click \"Stop & Release GPU\" whenever Google API is reachable. If your Mac loses network completely, the remote watchdog auto-stops at the runtime limit, or you can disconnect anytime in colab.research.google.com → View resources.",
            zhHans: "• Python CLI 与 SSH：所有 colab 命令行、抢卡探测与本地 SSH 握手均自动遵循「代理」页配置（外部代理模式自动注入 HTTP/HTTPS/ALL_PROXY；直连/TUN 模式不注入代理变量）。\n• Cloudflare 通道：由远端 Colab 机器直接外连 Cloudflare 边缘节点，不经过本机代理。\n• 断网或异常如何释放显卡：优先点「停止并释放显卡」；若本机彻底断网，远端独立看门狗到点会自动关机止损，也可随时在浏览器打开 colab.research.google.com → 查看资源 手动断开删除运行时。",
            zhHant: "• Python CLI 與 SSH：所有 colab 命令列、搶卡探測與本機 SSH 交握皆自動遵循「代理」頁設定；Cloudflare 通道由遠端直連不經本機代理。\n• 斷網如何釋放顯示卡：優先點「停止並釋放顯示卡」；若本機徹底斷網，遠端看門狗到點會自動關機，亦可於 colab.research.google.com → 檢視資源 手動中斷刪除執行階段。",
            ja: "• Python CLI と SSH：すべての colab CLI・確保・SSH 接続はプロキシ設定に自動追従します。Cloudflare は Colab 側から直接外向き接続します。\n• オフライン時の解放：通信可能なら「停止して GPU を解放」、完全オフラインでも遠隔ウォッチドッグが上限時刻で自動停止するほか、colab.research.google.com の「リソースを表示」から手動削除できます。",
            de: "• Python-CLI & SSH folgen automatisch Ihrer Proxy-Hub-Konfiguration; Cloudflare verbindet direkt ausgehend von Colab.\n• Offline-Freigabe: Nutzen Sie „Stoppen & GPU freigeben“, oder beenden Sie die Laufzeit jederzeit über colab.research.google.com → Ressourcen anzeigen (zusätzlich stoppt der Remote-Watchdog am Zeitlimit)."
        )
    }
    public var computeChannelUnavailableErrorSummaryFallback: String {
        t(en: "Both local SSH and Cloudflare channels failed to connect", zhHans: "本机 SSH 与 Cloudflare 通道均未连通", zhHant: "本機 SSH 與 Cloudflare 通道均未連通", ja: "ローカル SSH と Cloudflare チャネルの接続に失敗しました", de: "Lokaler SSH- und Cloudflare-Kanal konnten nicht verbunden werden")
    }
    public var computeChannelConnectedShort: String { t(en: "Connected", zhHans: "已连接", zhHant: "已連線", ja: "接続済み", de: "Verbunden") }
    public var computeChannelActiveShort: String { t(en: "Active", zhHans: "运行中", zhHant: "運作中", ja: "稼働中", de: "Aktiv") }
    public var computeChannelConnectingShort: String { t(en: "Connecting…", zhHans: "连接中…", zhHant: "連線中…", ja: "接続中…", de: "Verbindet…") }
    public var computeChannelStartingShort: String { t(en: "Starting…", zhHans: "启动中…", zhHant: "啟動中…", ja: "起動中…", de: "Startet…") }
    public var computeChannelOfflineShort: String { t(en: "Offline", zhHans: "未连接", zhHant: "未連線", ja: "未接続", de: "Getrennt") }
    public var computeChannelDisabledShort: String { t(en: "Off", zhHans: "未开启", zhHant: "未開啟", ja: "オフ", de: "Aus") }
    public var computeChannelFailedShort: String { t(en: "Unavailable", zhHans: "暂不可用", zhHant: "暫不可用", ja: "利用不可", de: "Nicht verfügbar") }
    public var computeChannelRateLimitedShort: String { t(en: "Rate limited (429)", zhHans: "已限流 (429)", zhHant: "已限流 (429)", ja: "レート制限 (429)", de: "Ratenbegrenzt (429)") }
    public var computeChannelExpiredShort: String { t(en: "Timer expired", zhHans: "已到期关闭", zhHant: "已到期關閉", ja: "期限終了", de: "Abgelaufen") }
    public func computeChannelSSHReconnectingShort(_ attempt: Int) -> String {
        t(en: "Reconnecting (\(attempt)/5)…", zhHans: "自动重连中 (\(attempt)/5)…", zhHant: "自動重連中 (\(attempt)/5)…", ja: "自動再接続中 (\(attempt)/5)…", de: "Verbinde neu (\(attempt)/5)…")
    }
    public var computeChannelSSHOfflineSafeNote: String { t(en: "SSH offline · Cloudflare is serving normally", zhHans: "SSH 暂未连通，Cloudflare 通道正常工作", zhHant: "SSH 暫未連通，Cloudflare 通道正常運作", ja: "SSH 未接続ですが Cloudflare で正常利用できます", de: "SSH getrennt · Cloudflare läuft normal weiter") }
    public var computeChannelCloudflareDisabledNote: String { t(en: "Off · enable anytime without stopping GPU", zhHans: "未开启，可随时一键开启且不影响显卡", zhHant: "未開啟，可隨時一鍵開啟且不影響顯示卡", ja: "オフ · GPU を止めずにいつでも有効化可能", de: "Aus · jederzeit ohne GPU-Stopp aktivierbar") }
    public var computeChannelRetrySSHAction: String { t(en: "Reconnect SSH", zhHans: "重连 SSH", zhHant: "重連 SSH", ja: "SSH 再接続", de: "SSH neu verbinden") }
    public var computeChannelEnableCloudflareAction: String { t(en: "Enable Cloudflare", zhHans: "开启 Cloudflare", zhHant: "開啟 Cloudflare", ja: "Cloudflare を有効化", de: "Cloudflare aktivieren") }
    public var computeChannelRetryCloudflareAction: String { t(en: "Retry Cloudflare", zhHans: "重试 Cloudflare", zhHant: "重試 Cloudflare", ja: "Cloudflare を再試行", de: "Cloudflare wiederholen") }
    public var computeChannelRestartAction: String { t(en: "Restart", zhHans: "重启", zhHant: "重啟", ja: "再起動", de: "Neustart") }
    public var computeChannelRetryAllAction: String { t(en: "Retry All Channels", zhHans: "重试全部通道", zhHant: "重試全部通道", ja: "全チャネルを再試行", de: "Alle Kanäle wiederholen") }
    public var computeChannelDualHealthy: String { t(en: "Dual channels active (SSH + Cloudflare)", zhHans: "双通道在线（本机 SSH + Cloudflare）", zhHant: "雙通道在線（本機 SSH + Cloudflare）", ja: "デュアルチャネル稼働中（SSH + Cloudflare）", de: "Beide Kanäle aktiv (SSH + Cloudflare)") }
    public var computeChannelOnlySSHHealthy: String { t(en: "Local SSH channel active", zhHans: "本机 SSH 通道在线", zhHant: "本機 SSH 通道在線", ja: "ローカル SSH チャネル稼働中", de: "Lokaler SSH-Kanal aktiv") }
    public var computeChannelOnlyCloudflareHealthy: String { t(en: "Cloudflare channel active", zhHans: "Cloudflare 通道在线", zhHant: "Cloudflare 通道在線", ja: "Cloudflare チャネル稼働中", de: "Cloudflare-Kanal aktiv") }

    // Preserve-GPU-First Channel Unavailable Recovery Card
    public var computeChannelUnavailableBannerTitle: String { t(en: "GPU & Model Preserved in Cloud (Not Stopped)", zhHans: "显卡与模型仍保留在云端（未停机）", zhHant: "顯示卡與模型仍保留在雲端（未停機）", ja: "GPU とモデルはクラウドに保持中（停止していません）", de: "GPU & Modell bleiben in der Cloud erhalten (nicht gestoppt)") }
    public var computeChannelUnavailableBannerBody: String { t(en: "Both access channels are currently unavailable, but your allocated GPU and loaded model remain intact with live kernel heartbeat protection. Retry either channel directly without re-allocating or re-downloading.", zhHans: "当前本机 SSH 与 Cloudflare 通道均暂未连通，但已抢到的显卡与加载好的模型完好保留在云端，内核心跳仍在持续保活。你可以直接重试任一通道，无需重新抢卡和下载模型。", zhHant: "目前本機 SSH 與 Cloudflare 通道均暫未連通，但已分配的顯示卡與模型完好保留在雲端，核心心跳持續保活。可直接重試任一通道，無需重新搶卡。", ja: "ローカル SSH と Cloudflare チャネルがいずれも未接続ですが、確保済み GPU とロード済みモデルはカーネル心拍保護のもと保持されています。再割り当て不要でそのままチャネルを再試行できます。", de: "Beide Zugriffskanäle sind derzeit nicht erreichbar, aber Ihre zugewiesene GPU und das geladene Modell bleiben per Kernel-Heartbeat aktiv. Sie können jeden Kanal direkt neu verbinden.") }
    public var computeStopAndReleaseGPUAction: String { t(en: "Stop & Release GPU", zhHans: "停止并释放显卡", zhHant: "停止並釋放顯示卡", ja: "停止して GPU を解放", de: "Stoppen & GPU freigeben") }
    public var computeCopyDiagnosticBundleAction: String { t(en: "Copy Full Diagnostic Bundle", zhHans: "复制完整诊断包", zhHant: "複製完整診斷包", ja: "完全診断バンドルをコピー", de: "Vollständiges Diagnosepaket kopieren") }
    public var computeDiagnosticBundleCopiedShort: String { t(en: "Diagnostic Copied", zhHans: "已复制诊断包", zhHant: "已複製診斷包", ja: "診断をコピー済み", de: "Diagnose kopiert") }
    public var computeDiagnosticBundleCopiedToast: String { t(en: "Full sanitized diagnostic bundle copied to clipboard", zhHans: "已复制完整脱敏诊断包到剪贴板", zhHant: "已複製完整脫敏診斷包至剪貼簿", ja: "マスク済み診断バンドルをクリップボードにコピーしました", de: "Bereinigtes Diagnosepaket in die Zwischenablage kopiert") }
    public var computeOpenInBrowserHelp: String { t(en: "Open link in browser", zhHans: "在浏览器中打开链接", zhHant: "在瀏覽器中開啟連結", ja: "ブラウザでリンクを開く", de: "Link im Browser öffnen") }
    public var computeCopySSHAddressHelp: String { t(en: "Copy local SSH address", zhHans: "复制本机 SSH 地址", zhHant: "複製本機 SSH 位址", ja: "ローカル SSH アドレスをコピー", de: "Lokale SSH-Adresse kopieren") }
    public var computeCopyCloudflareURLHelp: String { t(en: "Copy Cloudflare URL", zhHans: "复制 Cloudflare 链接", zhHant: "複製 Cloudflare 連結", ja: "Cloudflare URL をコピー", de: "Cloudflare-URL kopieren") }
    public var computeHealthHealthy: String { t(en: "Tunnel & machine healthy", zhHans: "通道与机器连接正常", zhHant: "通道與機器連線正常", ja: "トンネル・マシン正常", de: "Tunnel & Maschine aktiv") }
    public var computeHealthButtonHelp: String { t(en: "Inspect tunnel health and reconnect options", zhHans: "查看通道连接状态与重连选项", zhHant: "檢視通道連線狀態與重連選項", ja: "トンネル接続状態と再接続オプションを確認", de: "Tunnelstatus und Verbindungsoptionen prüfen") }
    public func computeHealthReconnecting(attempt: Int) -> String {
        t(en: "Tunnel interrupted, auto-reconnecting (attempt \(attempt)/5)…", zhHans: "通道中断，正在自动重连（第 \(attempt) 次）…", zhHant: "通道中斷，正在自動重連（第 \(attempt) 次）…", ja: "接続が中断、自動再接続中（\(attempt)/5 回目）…", de: "Tunnel unterbrochen, verbinde neu (Versuch \(attempt)/5)…")
    }
    public var computeReconnectTunnel: String { t(en: "Reconnect Tunnel", zhHans: "重新连接", zhHant: "重新連線", ja: "再接続", de: "Neu verbinden") }
    public var computeStopAndSave: String { t(en: "Stop & Save", zhHans: "停止并保存", zhHant: "停止並儲存", ja: "保存して停止", de: "Stoppen & sichern") }
    public var computeStopDirectButton: String { t(en: "Stop Machine", zhHans: "停止机器", zhHant: "停止機器", ja: "マシンを停止", de: "Maschine stoppen") }

    // Ending / Winding Down / Receipt / Session Lost / Failed
    public var computeWindingDownSaving: String { t(en: "Saving outputs to Google Drive…", zhHans: "正在保存产物到云盘…", zhHant: "正在儲存產物到雲端硬碟…", ja: "成果物を Google Drive へ保存中…", de: "Sichere Ergebnisse auf Google Drive…") }
    public var computeWindingDownStopping: String { t(en: "Shutting down and verifying billing stopped…", zhHans: "正在关机并确认停止计费…", zhHant: "正在關機並確認停止計費…", ja: "終了して課金停止を確認中…", de: "Fahre herunter und prüfe Abrechnungsstopp…") }
    public func computeReceiptSummary(duration: String, costCU: Double) -> String {
        let cost = String(format: "%.2f", costCU)
        return t(en: "Billing stopped · \(duration) · \(cost) CU", zhHans: "已停止计费 · 共 \(duration) · 花费 \(cost) CU", zhHant: "已停止計費 · 共 \(duration) · 花費 \(cost) CU", ja: "課金停止済み · \(duration) · 消費 \(cost) CU", de: "Abrechnung gestoppt · \(duration) · \(cost) CU")
    }
    public var computeSessionLostTitle: String { t(en: "Cloud machine was reclaimed", zhHans: "云端机器已被回收", zhHant: "雲端機器已被回收", ja: "クラウドマシンが回収されました", de: "Cloud-Maschine wurde freigegeben") }
    public var computeRerunSameConfig: String { t(en: "Run Again with Same Config", zhHans: "用同一配置重新运行", zhHant: "用同一設定重新執行", ja: "同じ設定で再実行", de: "Mit gleicher Konfiguration neu starten") }
    public var computeReturnToStandby: String { t(en: "Back to Setup", zhHans: "返回待机", zhHant: "返回待機", ja: "待機へ戻る", de: "Zurück zur Einrichtung") }
    public var computeFailedTitle: String { t(en: "Unable to complete startup", zhHans: "未能完成启动", zhHant: "未能完成啟動", ja: "起動を完了できませんでした", de: "Start konnte nicht abgeschlossen werden") }
    public var computeStopUnverifiedSummary: String { t(en: "Could not confirm remote machine stopped. Please check external billing list or retry.", zhHans: "暂时无法确认远端机器已停止计费，请重试或检查外部计费列表。", zhHant: "暫時無法確認遠端機器已停止計費，請重試或檢查外部計費列表。", ja: "課金停止を確認できませんでした。再試行または外部一覧を確認してください。", de: "Abrechnungsstopp konnte nicht bestätigt werden. Bitte erneut prüfen.") }

    // GPU Allocation Sniper ("抢算力" & "定时抢卡")
    public var computeAutoRetryToggleLabel: String { t(en: "Auto-retry on GPU shortage", zhHans: "缺卡自动抢算力", zhHant: "缺卡自動搶算力", ja: "GPU 不足時に自動再試行", de: "Bei GPU-Engpass automatisch wiederholen") }
    public var computeAutoRetryHelp: String { t(en: "When Colab has no matching GPU stock or refuses allocation, Himalaya automatically probes with anti-ban jitter until a GPU is acquired, you stop it, or a safety guard halts. No billing occurs while waiting.", zhHans: "云端缺卡或暂时拒绝分配时，按带防风控随机抖动的节奏自动尝试申请，直到抢到显卡、手动终止或触发安全护栏；等待期间完全不计费。", zhHant: "雲端缺卡或暫時拒絕分配時，依帶防風控隨機抖動的節奏自動嘗試申請，直到搶到顯示卡、手動終止或觸發安全護欄；等待期間完全不計費。", ja: "GPU 在庫不足や割り当て拒否時に、BAN 対策のジッター付き間隔で自動再試行します。待機中は一切課金されません。", de: "Wiederholt GPU-Anfragen bei Engpass mit Anti-Ban-Jitter automatisch. Während des Wartens fallen keine Kosten an.") }
    public func computeSniperCadenceShort(_ cadence: SniperCadence) -> String {
        switch cadence {
        case .balanced: return t(en: "~30s", zhHans: "~30秒", zhHant: "~30秒", ja: "約30秒", de: "~30s")
        case .steady: return t(en: "~60s", zhHans: "~60秒", zhHant: "~60秒", ja: "約60秒", de: "~60s")
        case .conservative: return t(en: "~120s", zhHans: "~120秒", zhHant: "~120秒", ja: "約120秒", de: "~120s")
        }
    }
    public func computeSniperCadenceTitle(_ cadence: SniperCadence) -> String {
        switch cadence {
        case .balanced: return t(en: "Balanced (~30s)", zhHans: "均衡 (~30s)", zhHant: "均衡 (~30s)", ja: "バランス (~30s)", de: "Ausgewogen (~30s)")
        case .steady: return t(en: "Steady (~60s)", zhHans: "稳健 (~60s)", zhHant: "穩健 (~60s)", ja: "安定 (~60s)", de: "Stabil (~60s)")
        case .conservative: return t(en: "Conservative (~120s)", zhHans: "保守 (~120s)", zhHant: "保守 (~120s)", ja: "控えめ (~120s)", de: "Vorsichtig (~120s)")
        }
    }
    public func computeSniperEveryCadence(_ cadence: SniperCadence) -> String {
        let short = computeSniperCadenceShort(cadence)
        return t(en: "Every \(short)", zhHans: "每 \(short)", zhHant: "每 \(short)", ja: "\(short)ごと", de: "Alle \(short)")
    }
    public func computeAutoRetryMaxLimitCaption(_ maxAttempts: Int) -> String {
        t(en: "Up to \(maxAttempts) retries", zhHans: "最多 \(maxAttempts) 次", zhHant: "最多 \(maxAttempts) 次", ja: "最大 \(maxAttempts) 回", de: "Max. \(maxAttempts) Versuche")
    }
    public func computeAutoRetryHeading(gpu: String) -> String {
        t(en: "Sniping GPU · \(gpu)", zhHans: "正在抢算力 · \(gpu)", zhHant: "正在搶算力 · \(gpu)", ja: "GPU を取得中 · \(gpu)", de: "GPU wird angefragt · \(gpu)")
    }
    public var computeAutoRetryIntervalMenuHelp: String { t(en: "Change probe cadence", zhHans: "调整探测节奏", zhHant: "調整探測節奏", ja: "再試行間隔を変更", de: "Abfrageintervall ändern") }
    public var computeAutoRetryExhaustedHeading: String { t(en: "GPU sniper stopped", zhHans: "抢算力已终止", zhHant: "搶算力已終止", ja: "自動再試行を終了しました", de: "Automatische Suche beendet") }
    public func computeAutoRetryAttemptBadge(current: Int, max: Int) -> String {
        t(en: "Attempt \(current)/\(max)", zhHans: "第 \(current)/\(max) 次", zhHant: "第 \(current)/\(max) 次", ja: "\(current)/\(max) 回目", de: "Versuch \(current)/\(max)")
    }
    public var computeAutoRetryNoStockShort: String { t(en: "No stock available", zhHans: "暂无库存", zhHant: "暫無庫存", ja: "在庫なし", de: "Kein Bestand") }
    public func computeAutoRetryWaitingSubtitle(reason: String, remaining: String) -> String {
        t(
            en: "\(reason), next probe in \(remaining)",
            zhHans: "\(reason)，\(remaining) 后再次申请",
            zhHant: "\(reason)，\(remaining) 後再次申請",
            ja: "\(reason)、\(remaining) 後に再試行します",
            de: "\(reason), nächster Versuch in \(remaining)"
        )
    }
    public var computeAutoRetryAttemptingSubtitle: String { t(en: "Requesting GPU from Colab…", zhHans: "正在向云端申请显卡…", zhHant: "正在向雲端申請顯示卡…", ja: "Colab に GPU をリクエスト中…", de: "GPU wird bei Colab angefragt…") }
    public func computeAutoRetryExhaustedSummary(_ attempts: Int) -> String {
        t(en: "Stopped automatically after \(attempts) consecutive unsuccessful attempts. You can start again or switch GPU.", zhHans: "已连续自动探测 \(attempts) 次均未分配到显卡，已自动终止。可重新开启抢算力或更换显卡型号。", zhHant: "已連續自動探測 \(attempts) 次均未分配到顯示卡，已自動終止。可重新開啟搶算力或更換顯示卡型號。", ja: "\(attempts) 回連続で割り当てできなかったため自動終了しました。", de: "Nach \(attempts) erfolglosen Versuchen automatisch beendet.")
    }
    public func computeAutoRetryStartButton(_ intervalLabel: String) -> String {
        t(en: "Snipe Every \(intervalLabel)", zhHans: "开启每 \(intervalLabel) 自动抢算力", zhHant: "開啟每 \(intervalLabel) 自動搶算力", ja: "\(intervalLabel) ごとに自動再試行", de: "Alle \(intervalLabel) automatisch anfragen")
    }
    public var computeAutoRetryStopShort: String { t(en: "Stop", zhHans: "停止", zhHant: "停止", ja: "停止", de: "Stoppen") }
    public var computeAutoRetryApplyNowButton: String { t(en: "Request Now", zhHans: "立即申请", zhHant: "立即申請", ja: "今すぐ申請", de: "Jetzt anfragen") }
    public func computeAutoRetryStartingPrefix(attempt: Int, max: Int) -> String {
        t(en: "Sniper \(attempt)/\(max) · ", zhHans: "抢算力第 \(attempt)/\(max) 次 · ", zhHant: "搶算力第 \(attempt)/\(max) 次 · ", ja: "自動再試行 \(attempt)/\(max) · ", de: "Versuch \(attempt)/\(max) · ")
    }
    public var computeAutoRetryIntervalLabel: String { t(en: "Cadence", zhHans: "探测节奏", zhHant: "探測節奏", ja: "試行間隔", de: "Takt") }
    public var menuBarComputeAutoRetrying: String { t(en: "Sniping GPU…", zhHans: "自动抢算力中…", zhHant: "自動搶算力中…", ja: "自動再試行中…", de: "Fragt GPU an…") }

    // Scheduled Window Sniper ("定时抢卡")
    public var computeSniperScheduleButton: String { t(en: "Scheduled Sniper", zhHans: "定时抢卡", zhHant: "定時搶卡", ja: "予約スナイプ", de: "Zeitfenster-Sniping") }
    public var computeSniperScheduleButtonHelp: String { t(en: "Configure an automatic off-peak GPU sniping time window", zhHans: "配置错峰或过夜定时抢卡时间窗与降级策略", zhHant: "設定離峰或過夜定時搶卡時間窗與降級策略", ja: "オフピーク時間帯の自動 GPU 取得スケジュールを設定します", de: "Zeitfenster für automatisches GPU-Sniping konfigurieren") }
    public var computeSniperPopoverTitle: String { t(en: "Scheduled GPU Sniper", zhHans: "定时持续抢卡", zhHant: "定時持續搶卡", ja: "予約 GPU スナイプ", de: "Geplantes GPU-Sniping") }
    public func computeSniperBestHoursHint(_ summary: String) -> String {
        t(en: "Historical high win-rate hours: \(summary)", zhHans: "历史高胜率参考时段：\(summary)", zhHant: "歷史高勝率參考時段：\(summary)", ja: "過去の高成功率時間帯: \(summary)", de: "Historisch beste Stunden: \(summary)")
    }
    public var computeSniperGroupWindowTitle: String { t(en: "Time Window & Repeat", zhHans: "时间窗与重复", zhHant: "時間窗與重複", ja: "時間帯と繰り返し", de: "Zeitfenster & Wiederholung") }
    public var computeSniperStartTimeLabel: String { t(en: "Start", zhHans: "开始", zhHant: "開始", ja: "開始", de: "Start") }
    public var computeSniperEndTimeLabel: String { t(en: "End", zhHans: "结束", zhHant: "結束", ja: "終了", de: "Ende") }
    public var computeSniperRecurrenceLabel: String { t(en: "Repeat", zhHans: "周期", zhHant: "週期", ja: "繰り返し", de: "Wiederholung") }
    public func computeSniperRecurrenceOption(_ recurrence: SniperRecurrence) -> String {
        switch recurrence {
        case .once: return t(en: "Once", zhHans: "仅本次", zhHant: "僅本次", ja: "1 回のみ", de: "Einmalig")
        case .daily: return t(en: "Daily", zhHans: "每天", zhHant: "每天", ja: "毎日", de: "Täglich")
        }
    }
    public var computeSniperCrossesMidnightNote: String { t(en: "Crosses midnight (ends next day)", zhHans: "跨午夜（次日结束）", zhHant: "跨午夜（隔日結束）", ja: "日付跨ぎ（翌日終了）", de: "Über Mitternacht (endet am Folgetag)") }
    public func computeSniperWindowDurationCaption(hours: Int, minutes: Int) -> String {
        if hours > 0 && minutes > 0 {
            return t(en: "Window \(hours)h \(minutes)m", zhHans: "窗口时长 \(hours) 小时 \(minutes) 分钟", zhHant: "視窗時長 \(hours) 小時 \(minutes) 分鐘", ja: "ウィンドウ \(hours)時間\(minutes)分", de: "Dauer \(hours) Std. \(minutes) Min.")
        } else if hours > 0 {
            return t(en: "Window \(hours)h", zhHans: "窗口时长 \(hours) 小时", zhHant: "視窗時長 \(hours) 小時", ja: "ウィンドウ \(hours)時間", de: "Dauer \(hours) Std.")
        } else {
            return t(en: "Window \(minutes)m", zhHans: "窗口时长 \(minutes) 分钟", zhHant: "視窗時長 \(minutes) 分鐘", ja: "ウィンドウ \(minutes)分", de: "Dauer \(minutes) Min.")
        }
    }
    public var computeSniperInvalidWindowError: String { t(en: "Time window must span at least 15 minutes.", zhHans: "时间窗跨度至少需要 15 分钟。", zhHant: "時間窗跨度至少需要 15 分鐘。", ja: "時間枠は 15 分以上にしてください。", de: "Das Zeitfenster muss mindestens 15 Minuten dauern.") }
    public var computeSniperGroupCadenceTitle: String { t(en: "Probe Cadence", zhHans: "探测节奏", zhHant: "探測節奏", ja: "探索リズム", de: "Abfrage-Takt") }
    public var computeSniperCadenceJitterNote: String { t(en: "Includes ±25% random jitter (>=15s) to avoid rate limits.", zhHans: "自动附加 ±25% 随机抖动（最低 15 秒）以降低 429 限流风险。", zhHant: "自動附加 ±25% 隨機抖動（最低 15 秒）以降低 429 限流風險。", ja: "429 制限回避のため ±25% のランダムジッター（最小 15 秒）を適用します。", de: "Mit ±25 % Zufallsjitter (>=15s) gegen Rate-Limits.") }
    public var computeSniperGroupFallbackTitle: String { t(en: "Compatible GPU Fallback", zhHans: "兼容显卡降级", zhHant: "相容顯示卡降級", ja: "互換 GPU フォールバック", de: "Kompatibler GPU-Fallback") }
    public var computeSniperFallbackToggle: String { t(en: "Auto-fallback compatible GPUs on shortage", zhHans: "首选无卡时按显存自动降级", zhHant: "首選無卡時依顯存自動降級", ja: "在庫不足時に互換 GPU へ自動フォールバック", de: "Bei Engpass auf kompatible GPUs ausweichen") }
    public var computeSniperRelaxHighMemToggle: String { t(en: "Also try standard-RAM variant if High-Mem is full", zhHans: "High-Mem 缺卡时尝试常规内存版本", zhHant: "High-Mem 缺卡時嘗試一般記憶體版本", ja: "High-Mem 不足時は通常メモリ版も試行", de: "Bei High-Mem-Engpass Standard-Variante testen") }
    public func computeSniperLadderPreview(_ ladder: String) -> String {
        t(en: "VRAM-safe ladder: \(ladder)", zhHans: "显存安全探测梯队：\(ladder)", zhHant: "顯存安全探測梯隊：\(ladder)", ja: "VRAM 安全順路: \(ladder)", de: "VRAM-sichere Reihenfolge: \(ladder)")
    }
    public var computeSniperGroupGuardrailsTitle: String { t(en: "Guardrails & Keep-Awake", zhHans: "护栏与保活", zhHant: "護欄與保活", ja: "ガードとスリープ防止", de: "Schutz & Wachhalte-Modus") }
    public var computeSniperMaxAttemptsLabel: String { t(en: "Max probes per window", zhHans: "单窗最多探测次数", zhHant: "單窗最多探測次數", ja: "1 枠の最大試行回数", de: "Max. Versuche pro Fenster") }
    public var computeSniperKeepAwakeToggle: String { t(en: "Keep Mac awake during window", zhHans: "窗口期阻止 Mac 休眠", zhHant: "視窗期阻止 Mac 休眠", ja: "時間枠中は Mac のスリープを防止", de: "Mac im Zeitfenster wach halten") }
    public var computeSniperKeepAwakeLidNote: String { t(en: "Closing the laptop lid still sleeps macOS.", zhHans: "合上笔记本盖仍会进入系统休眠；不触碰系统后台。", zhHant: "闔上筆電螢幕仍會進入系統休眠；不觸碰系統背景。", ja: "クラムシェル閉蓋時のスリープは macOS 仕様に従います。", de: "Beim Zuklappen des Deckels schläft macOS weiterhin.") }
    public var computeSniperDeferIdleToggle: String { t(en: "Defer idle & max-run shutdown after grab", zhHans: "抢到后暂缓空闲与时长回收", zhHant: "搶到後暫緩閒置與時長回收", ja: "取得後はアイドル／時間上限停止を延長", de: "Leerlauf-/Zeitstopp nach Zuweisung aufschieben") }
    public var computeSniperDeferIdleFloorNote: String { t(en: "Balance floor guard always remains enforced.", zhHans: "费用余额底线保护始终强制生效，绝不绕过。", zhHant: "費用餘額底線保護始終強制生效，絕不繞過。", ja: "残高保護ラインは常に強制適用されます。", de: "Die Guthaben-Untergrenze bleibt immer aktiv.") }
    public var computeSniperSaveOnlyAction: String { t(en: "Save", zhHans: "仅保存", zhHant: "僅儲存", ja: "保存", de: "Speichern") }
    public var computeSniperArmAction: String { t(en: "Arm Schedule", zhHans: "开始定时抢卡", zhHant: "開始定時搶卡", ja: "スケジュール開始", de: "Zeitplan aktivieren") }
    public func computeSniperArmedHeading(gpu: String) -> String {
        t(en: "Scheduled Sniper Armed · \(gpu)", zhHans: "定时抢卡已布防 · \(gpu)", zhHant: "定時搶卡已布防 · \(gpu)", ja: "予約スナイプ待機中 · \(gpu)", de: "Zeitfenster-Sniping aktiv · \(gpu)")
    }
    public func computeSniperArmedCountdown(remaining: String, windowText: String) -> String {
        t(en: "Window \(windowText) starts in \(remaining)", zhHans: "窗口 \(windowText) 将在 \(remaining) 后自动开抢", zhHant: "視窗 \(windowText) 將在 \(remaining) 後自動開搶", ja: "時間枠 \(windowText) の開始まであと \(remaining)", de: "Fenster \(windowText) startet in \(remaining)")
    }
    public var computeSniperKeepAwakeActiveBadge: String { t(en: "Mac awake asserted", zhHans: "窗口防休眠已开启", zhHant: "視窗防休眠已開啟", ja: "スリープ防止中", de: "Wachhalte-Modus aktiv") }
    public var computeSniperEditScheduleAction: String { t(en: "Edit Window", zhHans: "调整时段", zhHant: "調整時段", ja: "時間枠を変更", de: "Zeitfenster ändern") }
    public var computeSniperAcquiredBadge: String { t(en: "Sniper acquired", zhHans: "定时抢卡已命中", zhHant: "定時搶卡已命中", ja: "スナイプ成功", de: "GPU zugewiesen") }
    public func computeSniperBackoffReasonLabel(_ backoff: ComputeSniperMachine.BackoffReason) -> String {
        switch backoff {
        case .capacity503:
            return computeAutoRetryNoStockShort
        case .rateLimit429:
            return t(en: "Rate-limit cooldown (429)", zhHans: "触发限流退避 (429)", zhHant: "觸發限流退避 (429)", ja: "レート制限クールダウン (429)", de: "Rate-Limit-Abkühlung (429)")
        case .precondition412:
            return t(en: "Account concurrency cooldown (412)", zhHans: "账号并发冷却中 (412)", zhHant: "帳號並發冷卻中 (412)", ja: "同時割り当てクールダウン (412)", de: "Kontolimit-Abkühlung (412)")
        case .acceleratorFallback400:
            return t(en: "Switching compatible GPU tier", zhHans: "规格被拒，切换兼容显卡", zhHant: "規格被拒，切換相容顯示卡", ja: "互換 GPU へ切替中", de: "Wechsle auf kompatible GPU")
        case .proxyTransient:
            return t(en: "Network/balance sync retry", zhHans: "网络或余额同步波动重试", zhHant: "網路或餘額同步波動重試", ja: "ネットワーク／残高同期を再試行中", de: "Netzwerk-/Guthabenabgleich wird wiederholt")
        }
    }
    public var computeSniperWindowExpiredHeading: String { t(en: "Scheduled window ended", zhHans: "定时抢卡窗口已结束", zhHant: "定時搶卡視窗已結束", ja: "予約ウィンドウが終了しました", de: "Zeitfenster beendet") }
    public func computeSniperWindowExpiredSummary(_ attempts: Int) -> String {
        t(en: "Window closed after \(attempts) probe(s) without an available GPU. No billing occurred.", zhHans: "时间窗已结束，共探测 \(attempts) 次未抢到空闲显卡，全程零计费。", zhHant: "時間窗已結束，共探測 \(attempts) 次未搶到空閒顯示卡，全程零計費。", ja: "時間枠終了（試行 \(attempts) 回）。課金は発生していません。", de: "Zeitfenster nach \(attempts) Versuch(en) ohne Zuweisung beendet.")
    }
    public var computeSniperHardBlockedHeading: String { t(en: "Sniper halted by safety guard", zhHans: "抢算力已触发安全熔断", zhHant: "搶算力已觸發安全熔斷", ja: "安全ガードにより停止しました", de: "Sniping durch Schutzmechanismus gestoppt") }
    public func computeSniperHardBlockedSummary(_ reason: SniperHardBlockReason) -> String {
        switch reason {
        case .oauthAuthorizationRequired:
            return computeBlockAccountExpired
        case .quotaExceeded403:
            return t(en: "Colab account compute quota was rejected (403).", zhHans: "Google Colab 账号算力配额受限（403），已停止抢卡以防异常封控。", zhHant: "Google Colab 帳號算力配額受限（403），已停止搶卡。", ja: "Colab の割り当てクォータ制限（403）により停止しました。", de: "Colab-Kontingent abgelehnt (403).")
        case .denylisted403:
            return t(en: "Colab temporarily restricted this account from GPU assignment (DENYLISTED).", zhHans: "云端返回账号暂被限制分配（DENYLISTED），已立即熔断停止。", zhHant: "雲端返回帳號暫被限制分配（DENYLISTED），已立即熔斷停止。", ja: "アカウントが一時制限（DENYLISTED）されたため直ちに停止しました。", de: "Konto vorübergehend gesperrt (DENYLISTED).")
        case .rateLimit429CircuitBroken:
            return t(en: "Halted after consecutive 429 rate-limit responses to protect your account.", zhHans: "连续多次触发云端 429 频率限制，为保护账号已自动熔断停止。", zhHant: "連續多次觸發雲端 429 頻率限制，為保護帳號已自動熔斷停止。", ja: "連続した 429 レート制限のためアカウント保護で停止しました。", de: "Nach wiederholtem 429-Rate-Limit zum Kontoschutz gestoppt.")
        case .precondition412Exhausted:
            return t(en: "Halted after repeated 412 allocation rejections (check existing active runtimes).", zhHans: "连续触发 412 分配前置拒绝，请检查是否已有占用的云端实例或额度限制。", zhHant: "連續觸發 412 分配前置拒絕，請檢查是否有占用中的執行個體。", ja: "412 割り当て拒否が続いたため停止しました（既存インスタンスを確認してください）。", de: "Nach wiederholter 412-Ablehnung gestoppt.")
        case .capacity503CircuitBroken:
            return t(en: "Halted after consecutive 503 capacity timeouts to protect your account and respect Colab cooldowns. Check runtime access in Colab Web UI or wait 15–20 min before retrying.", zhHans: "连续多次触发 503 算力超时，为保护账号并尊重 Colab 冷却窗口已自动熔断停止。建议先在 Colab 网页端确认账号状态，或静置 15–20 分钟／切换区域后再试。", zhHant: "連續多次觸發 503 算力逾時，為保護帳號並尊重 Colab 冷卻視窗已自動熔斷停止。建議先在 Colab 網頁端確認帳號狀態，或靜置 15–20 分鐘／切換區域後再試。", ja: "連続した 503 容量タイムアウトのためアカウント保護と冷却のため停止しました。Colab Web UI で状態を確認するか、15〜20 分待ってから再試行してください。", de: "Nach wiederholten 503-Kapazitäts-Timeouts zum Kontoschutz gestoppt. Bitte prüfen Sie den Status im Colab-Web-UI oder warten Sie 15–20 Min.")
        case .acceleratorQuotaUnavailable:
            return t(en: "No compatible fallback GPUs remain available for this model.", zhHans: "所选显卡及全部兼容显存梯队均被云端拒绝，请更换模型或量化规格。", zhHant: "所選顯示卡及全部相容顯存梯隊均被雲端拒絕，請更換模型或量化規格。", ja: "モデルに適合する利用可能な GPU 候補が残っていません。", de: "Keine kompatiblen Fallback-GPUs mehr verfügbar.")
        case .proxyUnavailable:
            return t(en: "Halted after repeated network/proxy or balance sync failures.", zhHans: "代理网络或余额同步连续多次异常，已安全停止抢卡，请检查代理连通性。", zhHant: "代理網路或餘額同步連續多次異常，已安全停止搶卡。", ja: "ネットワーク／プロキシまたは残高同期エラーが続いたため停止しました。", de: "Nach wiederholten Netzwerk-/Proxy-Fehlern gestoppt.")
        case .balanceBelowFloor:
            return t(en: "Balance is at or below the protection floor; top up Compute Units or lower the floor in Cost Guards.", zhHans: "当前算力余额已触及或低于保护底线，请先充值或前往费用护栏下调底线。", zhHant: "目前算力餘額已觸及或低於保護底線，請先儲值或於費用護欄下調底線。", ja: "残高が保護ライン以下です。チャージするか課金ガードの下限を見直してください。", de: "Guthaben liegt auf oder unter der Schutzgrenze; bitte aufladen oder Grenze anpassen.")
        case .launchGateBlocked:
            return t(en: "Pre-launch environment check failed; inspect configuration before retrying.", zhHans: "启动前环境校验未通过，请先在配置中心修复对应检查项。", zhHant: "啟動前環境校驗未通過，請先於設定中心修復檢查項。", ja: "起動前チェックに失敗しました。設定を確認してください。", de: "Vorabprüfung fehlgeschlagen; bitte Konfiguration prüfen.")
        }
    }

    // External Billing Strip
    public func computeExternalSummary(count: Int, rateCU: Double, compact: Bool) -> String {
        let rate = String(format: "%.1f", rateCU)
        if compact {
            return t(en: "\(count) external billing · \(rate) CU/hr", zhHans: "另有 \(count) 台在计费 · \(rate) CU/小时", zhHant: "另有 \(count) 台在計費 · \(rate) CU/小時", ja: "他に \(count) 台課金中 · \(rate) CU/時", de: "\(count) extern aktiv · \(rate) CU/Std.")
        }
        return t(en: "\(count) other machine(s) billing under your account · approx \(rate) CU/hr", zhHans: "另有 \(count) 台机器在你的账号下计费 · 合计约 \(rate) CU/小时", zhHant: "另有 \(count) 台機器在你的帳號下計費 · 合計約 \(rate) CU/小時", ja: "あなたのアカウントで他に \(count) 台が課金中 · 合計約 \(rate) CU/時", de: "\(count) weitere Maschine(n) unter Ihrem Konto aktiv · ca. \(rate) CU/Std.")
    }
    public var computeExternalInspect: String { t(en: "Inspect", zhHans: "查看", zhHant: "檢視", ja: "確認", de: "Ansehen") }
    public var computeExternalCollapse: String { t(en: "Collapse", zhHans: "收起", zhHant: "收合", ja: "閉じる", de: "Einklappen") }
    public var computeExternalTakeover: String { t(en: "Take Over", zhHans: "接管", zhHant: "接管", ja: "引き継ぐ", de: "Übernehmen") }
    public var computeExternalTakeoverHelp: String { t(en: "Attach local tunnel to this existing machine without opening a new GPU", zhHans: "直接接管此机器并建立本地隧道，不会新开计费机器", zhHant: "直接接管此機器並建立本地隧道，不會新開計費機器", ja: "新しい GPU を開かず既存マシンへローカル接続を引き継ぎます", de: "Lokalen Tunnel ohne neue GPU an diese Maschine anhängen") }
    public var computeExternalStop: String { t(en: "Stop", zhHans: "停止", zhHant: "停止", ja: "停止", de: "Stoppen") }
    public var computeExternalConfirmStop: String { t(en: "Confirm Stop", zhHans: "确认停止", zhHant: "確認停止", ja: "停止を確定", de: "Stopp bestätigen") }
    public var computeExternalVerifyingStop: String { t(en: "Verifying stop…", zhHans: "正在确认已停止…", zhHant: "正在確認已停止…", ja: "停止を確認中…", de: "Prüfe Stopp…") }
    public var computeExternalStoppedBilling: String { t(en: "Billing stopped", zhHans: "已停止计费", zhHant: "已停止計費", ja: "課金停止済み", de: "Abrechnung gestoppt") }
    public var computeExternalStopUnverified: String { t(en: "Unverified · retry", zhHans: "未能确认已停", zhHant: "未能確認已停", ja: "停止未確認", de: "Unbestätigt") }
    public var computeExternalStopAll: String { t(en: "Stop All", zhHans: "全部停止", zhHant: "全部停止", ja: "すべて停止", de: "Alle stoppen") }
    public var computeExternalConfirmStopAll: String { t(en: "Confirm Stop All", zhHans: "确认全部停止", zhHant: "確認全部停止", ja: "全停止を確定", de: "Alle Stopps bestätigen") }
    public var computeExternalSettled: String { t(en: "No other billing machines remain", zhHans: "已没有其他计费机器", zhHant: "已沒有其他計費機器", ja: "他の課金マシンはありません", de: "Keine weiteren aktiven Maschinen") }
    public var computeExternalScanFailed: String { t(en: "Cannot confirm whether other machines are billing", zhHans: "无法确认是否有其他计费机器", zhHant: "無法確認是否有其他計費機器", ja: "他の課金マシンの有無を確認できません", de: "Kann nicht prüfen, ob weitere Maschinen aktiv sind") }
    public var computeExternalOriginBrowser: String { t(en: "Colab Web", zhHans: "网页端启动", zhHant: "網頁端啟動", ja: "ブラウザ起動", de: "Colab-Web") }
    public var computeExternalOriginTerminal: String { t(en: "CLI Session", zhHans: "终端启动", zhHant: "終端啟動", ja: "端末起動", de: "CLI-Sitzung") }
    public var computeExternalOriginUnnamed: String { t(en: "Unnamed Runtime", zhHans: "未命名实例", zhHant: "未命名執行個體", ja: "無名ランタイム", de: "Unbenannte Instanz") }

    // Recent Runs
    public var computeRecentRunsTitle: String { t(en: "Recent Runs", zhHans: "最近运行", zhHant: "最近執行", ja: "最近の実行", de: "Letzte Läufe") }
    public var computeRecentLoad: String { t(en: "Load", zhHans: "载入", zhHant: "載入", ja: "読込", de: "Laden") }
    public var computeRecentTakeoverBadge: String { t(en: "Takeover record", zhHans: "接管记录", zhHant: "接管紀錄", ja: "引継ぎ記録", de: "Übernahme") }
    public func computeOutcomeLabel(_ outcome: ComputeRunOutcome) -> String {
        switch outcome {
        case .stoppedAndSaved: return t(en: "Saved & stopped", zhHans: "已保存并关机", zhHant: "已儲存並關機", ja: "保存して終了", de: "Gesichert & gestoppt")
        case .stoppedWithoutSaving: return t(en: "Stopped", zhHans: "已直接关机", zhHant: "已直接關機", ja: "直接終了", de: "Gestoppt")
        case .idleAutoStoppedAndSaved: return t(en: "Idle auto-saved", zhHans: "闲置自动保存关机", zhHant: "閒置自動儲存關機", ja: "アイドル自動保存終了", de: "Leerlauf-Autosicherung")
        case .idleAutoStoppedWithoutSaving: return t(en: "Idle auto-stopped", zhHans: "闲置自动关机", zhHant: "閒置自動關機", ja: "アイドル自動終了", de: "Leerlauf-Stopp")
        case .balanceFloorStopped: return t(en: "Balance floor stop", zhHans: "触及余额底线关机", zhHant: "觸及餘額底線關機", ja: "残高底線で停止", de: "Guthabengrenze erreicht")
        case .maxRunLimitStopped: return t(en: "Time limit stop", zhHans: "到达时长上限关机", zhHant: "到達時長上限關機", ja: "上限時間で停止", de: "Zeitlimit erreicht")
        case .sessionLost: return t(en: "Reclaimed", zhHans: "远端已回收", zhHant: "遠端已回收", ja: "回収済み", de: "Freigegeben")
        case .cancelled: return t(en: "Cancelled", zhHans: "已取消", zhHant: "已取消", ja: "キャンセル", de: "Abgebrochen")
        }
    }

    // Config & Credentials Center
    public var computeConfigTitle: String { t(en: "Configuration & Credentials", zhHans: "配置与凭证", zhHant: "設定與憑證", ja: "設定と認証情報", de: "Konfiguration & Zugangsdaten") }
    public var computeConfigBack: String { t(en: "Cloud Compute", zhHans: "云算力", zhHant: "雲算力", ja: "クラウド計算", de: "Cloud-Rechenleistung") }
    public var computeConfigRecheckHelp: String { t(en: "Re-check configuration", zhHans: "重新检查", zhHant: "重新檢查", ja: "設定を再確認", de: "Konfiguration erneut prüfen") }
    public func computeConfigCheckedAt(_ time: String) -> String {
        t(en: "Checked at \(time)", zhHans: "\(time) 已检查", zhHant: "\(time) 已檢查", ja: "\(time) 確認済み", de: "Geprüft um \(time)")
    }
    public var computeConfigKeysHelpButton: String { t(en: "About keys & tokens", zhHans: "关于密钥与令牌", zhHant: "關於金鑰與權杖", ja: "鍵とトークンについて", de: "Über Schlüssel & Tokens") }
    public var computeConfigPaneAccount: String { t(en: "Account", zhHans: "账号", zhHant: "帳號", ja: "アカウント", de: "Konto") }
    public var computeConfigPaneKeys: String { t(en: "Keys & Tokens", zhHans: "密钥与令牌", zhHant: "金鑰與權杖", ja: "鍵とトークン", de: "Schlüssel & Tokens") }
    public var computeConfigPaneNetwork: String { t(en: "Network & Runtime", zhHans: "网络与环境", zhHant: "網路與環境", ja: "ネットワークと環境", de: "Netzwerk & Umgebung") }
    public var computeConfigPaneGuards: String { t(en: "Cost Guards", zhHans: "费用护栏", zhHant: "費用護欄", ja: "課金ガード", de: "Kostenschutz") }
    public var computeCheckUnchecked: String { t(en: "Not checked", zhHans: "未检查", zhHant: "未檢查", ja: "未確認", de: "Ungeprüft") }
    public var computeCheckPassed: String { t(en: "Ready", zhHans: "正常", zhHant: "正常", ja: "正常", de: "Bereit") }
    public var computeCheckTimedOut: String { t(en: "Timed out (10s)", zhHans: "检查超时（10 秒）", zhHant: "檢查逾時（10 秒）", ja: "タイムアウト（10 秒）", de: "Zeitüberschreitung (10s)") }
    public func computeCheckFailureLabel(_ kind: ComputeCheckFailureKind) -> String {
        switch kind {
        case .missing:
            return t(en: "Not configured", zhHans: "未配置", zhHant: "未設定", ja: "未設定", de: "Nicht konfiguriert")
        case .expired:
            return t(en: "Expired", zhHans: "已过期", zhHant: "已過期", ja: "期限切れ", de: "Abgelaufen")
        case .invalid:
            return t(en: "Invalid", zhHans: "无效", zhHant: "無效", ja: "無効", de: "Ungültig")
        case .locked:
            return t(en: "Locked", zhHans: "已锁定", zhHant: "已鎖定", ja: "ロック中", de: "Gesperrt")
        case .notAdopted:
            return t(en: "Not adopted", zhHans: "未纳管", zhHant: "未納管", ja: "未取り込み", de: "Nicht übernommen")
        case .offline:
            return t(en: "Offline", zhHans: "网络不可用", zhHant: "網路無法使用", ja: "オフライン", de: "Offline")
        case .missingPySocks:
            return t(en: "Proxy add-on missing", zhHans: "缺少代理组件", zhHant: "缺少代理元件", ja: "プロキシ用コンポーネント不足", de: "Proxy-Komponente fehlt")
        case .rsaOnlyKey:
            return t(en: "RSA-only unsupported", zhHans: "仅 RSA 不支持", zhHant: "僅 RSA 不支援", ja: "RSA のみ非対応", de: "Nur RSA nicht unterstützt")
        case .unavailable:
            return t(en: "Unavailable", zhHans: "不可用", zhHant: "無法使用", ja: "利用不可", de: "Nicht verfügbar")
        case .timeout:
            return computeCheckTimedOut
        }
    }
    public var computeListSeparator: String { t(en: ", ", zhHans: "、", zhHant: "、", ja: "、", de: ", ") }
    public func computeCheckItemName(_ item: ComputeCheckItemID) -> String {
        switch item {
        case .account: return t(en: "Google Account", zhHans: "Google 账号", zhHant: "Google 帳號", ja: "Google アカウント", de: "Google-Konto")
        case .hfToken: return t(en: "Hugging Face Token", zhHans: "Hugging Face 令牌", zhHant: "Hugging Face 權杖", ja: "Hugging Face トークン", de: "Hugging-Face-Token")
        case .sshKey: return t(en: "Local SSH Key", zhHans: "本机 SSH 密钥", zhHant: "本機 SSH 金鑰", ja: "ローカル SSH 鍵", de: "Lokaler SSH-Schlüssel")
        case .proxy: return t(en: "Proxy Route", zhHans: "网络代理", zhHant: "網路代理", ja: "プロキシ経路", de: "Proxy-Route")
        case .cliToolchain: return t(en: "Colab CLI Toolchain", zhHans: "Colab 命令行工具", zhHant: "Colab 命令列工具", ja: "Colab CLI ツール", de: "Colab-CLI-Toolchain")
        case .keyring: return t(en: "System Keychain", zhHans: "系统钥匙串", zhHant: "系統鑰匙圈", ja: "システムキーチェーン", de: "System-Schlüsselbund")
        }
    }
    public var computeAddAccountAction: String { t(en: "Add Account", zhHans: "添加账号", zhHant: "新增帳號", ja: "アカウント追加", de: "Konto hinzufügen") }
    public var computeReauthAccountAction: String { t(en: "Re-authorize", zhHans: "重新授权", zhHant: "重新授權", ja: "再認可", de: "Neu autorisieren") }
    public var computeSwitchAccountAction: String { t(en: "Switch", zhHans: "切换", zhHant: "切換", ja: "切替", de: "Wechseln") }
    public var computeRemoveAction: String { t(en: "Remove", zhHans: "移除", zhHant: "移除", ja: "削除", de: "Entfernen") }
    public var computeConfirmRemoveAction: String { t(en: "Confirm Remove", zhHans: "确认移除", zhHant: "確認移除", ja: "削除を確定", de: "Entfernen bestätigen") }
    public var computeReplaceTokenAction: String { t(en: "Replace", zhHans: "更换", zhHant: "更換", ja: "変更", de: "Ersetzen") }
    public var computeSetTokenAction: String { t(en: "Configure", zhHans: "设置", zhHant: "設定", ja: "設定", de: "Einrichten") }
    public var computeRegenerateKeyAction: String { t(en: "Regenerate", zhHans: "重新生成", zhHant: "重新產生", ja: "再生成", de: "Neu erzeugen") }
    public var computeOpenProxySettings: String { t(en: "Open Proxy Hub", zhHans: "前往代理设置", zhHant: "前往代理設定", ja: "プロキシ設定を開く", de: "Proxy-Einstellungen öffnen") }
    public var computeGuardMaxRunLabel: String { t(en: "Max single run duration", zhHans: "单次最长运行时间", zhHant: "單次最長執行時間", ja: "1 回の最大稼働時間", de: "Max. Laufzeit pro Sitzung") }
    public var computeGuardFloorLabel: String { t(en: "Balance protection floor", zhHans: "余额保护底线", zhHant: "餘額保護底線", ja: "残高保護ライン", de: "Guthaben-Schutzgrenze") }
    public var computeGuardDefaultIdleLabel: String { t(en: "Default idle shutdown", zhHans: "默认闲置关机", zhHant: "預設閒置關機", ja: "既定のアイドル終了", de: "Standard-Leerlaufstopp") }
    public var computeGuardDefaultCFLabel: String { t(en: "Default public link duration", zhHans: "默认公网链接时长", zhHant: "預設公網連結時長", ja: "既定の公開リンク時間", de: "Standard-Linkdauer") }
    public var computeArtifactSyncSectionTitle: String { t(en: "Session Protection & Artifact Sync", zhHans: "保活与产物同步", zhHant: "保活與產物同步", ja: "セッション保護と成果物同期", de: "Sitzungsschutz & Artefakt-Sync") }
    public var computeArtifactSyncHelpText: String { t(en: "Himalaya automatically pings the Colab kernel every 8 minutes via proxy_guard (without defeating idle shutdown) and pulls new ComfyUI/Notebook outputs incrementally to local storage with atomic writes.", zhHans: "运行期间每 8 分钟自动通过防误开机护栏向 Colab 内核发送心跳（不干扰闲置省钱关机），并定期将 ComfyUI / Notebook 云端产物原子增量拉回本地，断线也能保留已产出文件。", zhHant: "執行期間每 8 分鐘自動透過防誤開機護欄向 Colab 核心發送心跳，並定期將 ComfyUI / Notebook 雲端產物增量拉回本機。", ja: "稼働中は 8 分ごとに誤起動ガード付きカーネル心拍を送信し、ComfyUI / Notebook の成果物をローカルへ差分同期します。", de: "Sendet alle 8 Minuten einen geschützten Kernel-Heartbeat und synchronisiert ComfyUI-/Notebook-Ausgaben inkrementell lokal.") }
    public var computeArtifactSyncEnableLabel: String { t(en: "Auto-sync cloud outputs to Mac", zhHans: "自动增量同步云端产物到本地", zhHant: "自動增量同步雲端產物到本機", ja: "クラウド成果物を Mac へ自動同期", de: "Cloud-Ausgaben automatisch auf Mac synchronisieren") }
    public var computeArtifactSyncIntervalLabel: String { t(en: "Sync interval", zhHans: "同步间隔", zhHant: "同步間隔", ja: "同期間隔", de: "Sync-Intervall") }
    public var computeArtifactSyncFolderLabel: String { t(en: "Local output folder", zhHans: "本地保存目录", zhHant: "本機儲存目錄", ja: "ローカル保存先", de: "Lokaler Zielordner") }
    public var computeArtifactSyncChooseFolder: String { t(en: "Choose…", zhHans: "选择…", zhHant: "選擇…", ja: "選択…", de: "Wählen…") }
    public var computeArtifactSyncResetFolder: String { t(en: "Default", zhHans: "默认", zhHant: "預設", ja: "既定", de: "Standard") }
    public var computeArtifactSyncNowAction: String { t(en: "Sync Outputs Now", zhHans: "立即同步产物", zhHant: "立即同步產物", ja: "今すぐ同期", de: "Jetzt synchronisieren") }
    public var computeArtifactSyncOpenFolderAction: String { t(en: "Open Local Folder", zhHans: "打开本地产物目录", zhHant: "開啟本機產物目錄", ja: "ローカルフォルダを開く", de: "Lokalen Ordner öffnen") }
    public var computeKernelHeartbeatLabel: String { t(en: "Kernel heartbeat", zhHans: "内核心跳 (8m)", zhHant: "核心心跳 (8m)", ja: "カーネル心拍 (8分)", de: "Kernel-Heartbeat (8 Min.)") }
    public var computeKernelHeartbeatPending: String { t(en: "Armed (every 8m)", zhHans: "已就绪 · 每 8m", zhHant: "已就緒 · 每 8m", ja: "待機中 · 8分ごと", de: "Aktiv (alle 8 Min.)") }
    public var computeKernelHeartbeatDegraded: String { t(en: "Retrying…", zhHans: "波动重试中", zhHant: "波動重試中", ja: "再試行中", de: "Wird wiederholt…") }
    public var computeArtifactSyncRowLabel: String { t(en: "Local sync", zhHans: "产物本地同步", zhHant: "產物本機同步", ja: "ローカル同期", de: "Lokaler Sync") }
    public var computeArtifactSyncDisabledShort: String { t(en: "Off", zhHans: "已关闭", zhHant: "已關閉", ja: "オフ", de: "Aus") }
    public var computeArtifactSyncSyncingShort: String { t(en: "Syncing…", zhHans: "同步中…", zhHant: "同步中…", ja: "同期中…", de: "Synchronisiere…") }
    public var computeArtifactSyncWaitingShort: String { t(en: "Watching", zhHans: "监听中", zhHant: "監聽中", ja: "監視中", de: "Überwacht") }
    public func computeArtifactSyncSyncedCount(_ count: Int, sizeText: String) -> String {
        t(
            en: "\(count) saved · \(sizeText)",
            zhHans: "已同步 \(count) 个 · \(sizeText)",
            zhHant: "已同步 \(count) 個 · \(sizeText)",
            ja: "\(count) 件保存 · \(sizeText)",
            de: "\(count) gesichert · \(sizeText)"
        )
    }
    public func computeArtifactSyncSavedBanner(_ count: Int, sizeText: String) -> String {
        t(
            en: "Pulled \(count) output file(s) (\(sizeText)) to your Mac",
            zhHans: "已增量拉回本地 \(count) 个产物文件（\(sizeText)）",
            zhHant: "已增量拉回本機 \(count) 個產物檔案（\(sizeText)）",
            ja: "\(count) 件の成果物（\(sizeText)）を Mac に同期済み",
            de: "\(count) Ausgabedatei(en) (\(sizeText)) lokal gesichert"
        )
    }
    public var computeConfigKeysHelp: String { t(en: "Tokens are saved atomically with 0600 permissions inside Himalaya's private support directory and scrubbed after remote injection.", zhHans: "令牌以 0600 私有权限原子保存在应用目录，注入云端后立即清除明文记录，不会触发系统钥匙串弹窗。", zhHant: "權杖以 0600 私有權限原子儲存在應用目錄，注入雲端後立即清除明文紀錄。", ja: "トークンは 0600 権限でアプリ専用領域に安全保存され、注入後ただちに消去されます。", de: "Tokens werden mit 0600-Rechten privat gespeichert und nach der Injektion gelöscht.") }

    // Sheets (OAuth Copy-Paste, Secrets, Stop Confirm, Unknown VRAM)
    public var computeOAuthSheetTitle: String { t(en: "Authorize Google Colab Account", zhHans: "授权 Google Colab 账号", zhHant: "授權 Google Colab 帳號", ja: "Google Colab アカウントを認可", de: "Google-Colab-Konto autorisieren") }
    public var computeOAuthStep1: String { t(en: "1. Open Google sign-in page in your browser and approve access.", zhHans: "1. 点击下方按钮在浏览器打开 Google 授权页并同意访问。", zhHant: "1. 點擊下方按鈕在瀏覽器開啟 Google 授權頁並同意存取。", ja: "1. ブラウザで Google 認可ページを開きアクセスを許可してください。", de: "1. Öffnen Sie die Google-Freigabeseite im Browser und stimmen Sie zu.") }
    public var computeOAuthStep2: String { t(en: "2. Copy the authorization code shown by Google and paste it below.", zhHans: "2. 复制页面返回的授权码并粘贴到下方输入框，点击完成授权。", zhHant: "2. 複製頁面返回的授權碼並貼到下方輸入框，點擊完成授權。", ja: "2. 表示された認可コードをコピーして下に貼り付け、確定してください。", de: "2. Kopieren Sie den angezeigten Autorisierungscode und fügen Sie ihn unten ein.") }
    public var computeOAuthCodePlaceholder: String { t(en: "Paste authorization code (4/0A…)", zhHans: "粘贴 Google 返回的授权码", zhHant: "貼上 Google 返回的授權碼", ja: "認可コードを貼り付け", de: "Autorisierungscode einfügen") }
    public var computeOAuthCodeLabel: String { t(en: "Authorization code", zhHans: "授权码", zhHant: "授權碼", ja: "認可コード", de: "Autorisierungscode") }
    public var computeOAuthSubmit: String { t(en: "Complete Authorization", zhHans: "完成授权", zhHant: "完成授權", ja: "認可を完了", de: "Autorisierung abschließen") }
    public var computeStopSheetTitle: String { t(en: "Stop Cloud Machine?", zhHans: "停止当前云端机器？", zhHant: "停止目前雲端機器？", ja: "クラウドマシンを停止しますか？", de: "Cloud-Maschine stoppen?") }
    public var computeStopSheetKeepRunning: String { t(en: "Keep Running", zhHans: "继续运行", zhHant: "繼續執行", ja: "稼働を続ける", de: "Weiterlaufen lassen") }
    public var computeStopSheetBodySave: String { t(en: "Outputs will be flushed to Google Drive before shutting down the GPU and confirming billing has stopped.", zhHans: "停止前会先将产物保存到 Google Drive，随后释放云端显卡并复查确认停止计费。", zhHant: "停止前會先將產物儲存到 Google Drive，隨後釋放雲端顯示卡並複查確認停止計費。", ja: "終了前に成果物を Google Drive に保存し、GPU 解放と課金停止を確認します。", de: "Ergebnisse werden zuerst auf Google Drive gesichert, danach wird die GPU freigegeben.") }
    public var computeStopSheetBodyDirect: String { t(en: "Google Drive is not mounted. Files inside the cloud machine will be discarded once billing stops.", zhHans: "当前未挂载 Google Drive，停止后云端机器内尚未导出的文件将被清空。", zhHant: "目前未掛載 Google Drive，停止後雲端機器內尚未匯出的檔案將被清空。", ja: "Google Drive 未マウントのため、未出力ファイルは停止時に破棄されます。", de: "Google Drive ist nicht eingebunden. Ungesicherte Dateien gehen beim Stopp verloren.") }
    public var computeUnknownVRAMSheetTitle: String { t(en: "Unverified Model VRAM Size", zhHans: "无法预估该模型显存占用", zhHant: "無法預估該模型顯存佔用", ja: "モデル VRAM 容量が未確認です", de: "Unbekannter VRAM-Bedarf") }
    public var computeUnknownVRAMSheetBody: String { t(en: "VRAM metadata could not be retrieved for this model. If it exceeds GPU memory, startup may fail after billing begins.", zhHans: "未获取到该模型的显存元数据。若模型超出所选显卡容量，可能在开机计费后加载失败。确认继续启动吗？", zhHant: "未取得該模型的顯存中繼資料。若模型超出所選顯示卡容量，可能在開機計費後載入失敗。", ja: "このモデルの VRAM メタデータを取得できませんでした。容量不足で起動失敗する可能性があります。", de: "VRAM-Metadaten fehlen. Bei zu kleinem Grafikspeicher kann der Start nach Beginn der Abrechnung fehlschlagen.") }
    public var computeUnknownVRAMContinue: String { t(en: "Start Anyway", zhHans: "仍要启动", zhHant: "仍要啟動", ja: "このまま開始", de: "Trotzdem starten") }
    public var computeTokenSheetPlaceholder: String { t(en: "Paste token here", zhHans: "在此粘贴令牌", zhHant: "在此貼上權杖", ja: "トークンを貼り付け", de: "Token hier einfügen") }
    public var computeHFTokenGuide: String { t(en: "Go to Hugging Face → Settings → Access Tokens, create a Read token, then paste it below.", zhHans: "获取步骤：前往 Hugging Face → Settings → Access Tokens 创建 Read 权限令牌，复制后粘贴到下方。", zhHant: "取得步驟：前往 Hugging Face → Settings → Access Tokens 建立 Read 權限權杖，複製後貼到下方。", ja: "取得手順：Hugging Face → Settings → Access Tokens で Read トークンを作成し、下に貼り付けてください。", de: "Anleitung: Öffnen Sie Hugging Face → Settings → Access Tokens, erstellen Sie ein Read-Token und fügen Sie es unten ein.") }
    public var computeHFTokenOpenPage: String { t(en: "Open Hugging Face Tokens", zhHans: "打开 Hugging Face 获取令牌", zhHant: "開啟 Hugging Face 取得權杖", ja: "Hugging Face トークンページを開く", de: "Hugging Face Tokens öffnen") }
    public var computeCFTokenLabel: String { t(en: "Cloudflare Tunnel Token (Optional)", zhHans: "Cloudflare Tunnel 令牌（可选）", zhHant: "Cloudflare Tunnel 權杖（選填）", ja: "Cloudflare Tunnel トークン（任意）", de: "Cloudflare-Tunnel-Token (Optional)") }
    public var computeCFTokenGuide: String {
        t(
            en: "Optional: go to Cloudflare Zero Trust → Networks → Tunnels, create a Tunnel, add a Public Hostname pointing to http://127.0.0.1:8000 (or 8188/8888), then paste the token (or install command) below to bypass trycloudflare.com 429 rate limits. Recommended for single-slot use; leave empty to keep zero-config Quick Tunnels.",
            zhHans: "可选：前往 Cloudflare Zero Trust → Networks → Tunnels 创建隧道，添加 Public Hostname 指向 http://127.0.0.1:8000（ComfyUI 为 8188 / Notebook 为 8888），粘贴 Token 或安装命令即可彻底绕过 trycloudflare.com 429 限流。单机位推荐，留空则默认使用零配置 Quick Tunnel。",
            zhHant: "選填：前往 Cloudflare Zero Trust → Networks → Tunnels 建立隧道，新增 Public Hostname 指向 http://127.0.0.1:8000（ComfyUI 為 8188 / Notebook 為 8888），貼上 Token 或安裝命令即可徹底繞過 trycloudflare.com 429 限流。單機位推薦，留空則預設使用零設定 Quick Tunnel。",
            ja: "任意：Cloudflare Zero Trust → Networks → Tunnels でトンネルを作成し、Public Hostname を http://127.0.0.1:8000（ComfyUI は 8188 / Notebook は 8888）へ向け、トークンまたはインストールコマンドを貼り付けると trycloudflare.com の 429 制限を回避できます。空欄なら既定の Quick Tunnel になります。",
            de: "Optional: Erstellen Sie unter Cloudflare Zero Trust → Networks → Tunnels einen Tunnel mit Public Hostname für http://127.0.0.1:8000 (8188/8888) und fügen Sie das Token (oder den Installationsbefehl) ein, um trycloudflare.com 429-Limits zu umgehen. Leer lassen für Zero-Config Quick Tunnels."
        )
    }
    public var computeCFTokenOpenPage: String { t(en: "Open Cloudflare Zero Trust", zhHans: "打开 Cloudflare Zero Trust", zhHant: "開啟 Cloudflare Zero Trust", ja: "Cloudflare Zero Trust を開く", de: "Cloudflare Zero Trust öffnen") }
    public var computeCFTokenPlaceholder: String { t(en: "Paste eyJ… token or cloudflared command", zhHans: "粘贴 eyJ… 令牌或 cloudflared 命令", zhHant: "貼上 eyJ… 權杖或 cloudflared 命令", ja: "eyJ… トークンまたは cloudflared コマンドを貼り付け", de: "eyJ…-Token oder cloudflared-Befehl einfügen") }
    public var computeCFTokenConfigureShortAction: String { t(en: "Set Token", zhHans: "配置 Token", zhHant: "設定 Token", ja: "トークン設定", de: "Token setzen") }
    public var computeCFTokenDefaultQuickBadge: String { t(en: "Quick Tunnel (Default)", zhHans: "Quick Tunnel（默认）", zhHant: "Quick Tunnel（預設）", ja: "Quick Tunnel（既定）", de: "Quick Tunnel (Standard)") }
    public var computeCFTokenNamedActiveBadge: String { t(en: "Named Tunnel", zhHans: "Named Tunnel", zhHant: "Named Tunnel", ja: "Named Tunnel", de: "Named Tunnel") }
    public var computeCloudflareModeQuickNote: String { t(en: "Mode: Zero-config Quick Tunnel (trycloudflare.com). Set a Token in Config → Keys if hit by 429 rate limits.", zhHans: "当前模式：零配置 Quick Tunnel（trycloudflare.com）；如遇 429 限流，可在「配置 → 密钥」设置自有 Token 绕过。", zhHant: "目前模式：零設定 Quick Tunnel（trycloudflare.com）；如遇 429 限流，可在「設定 → 金鑰」設定自有 Token 繞過。", ja: "モード：ゼロ設定 Quick Tunnel（trycloudflare.com）。429 制限時は「設定 → キー」でトークンを設定して回避できます。", de: "Modus: Zero-Config Quick Tunnel (trycloudflare.com). Bei 429-Limits optionales Token unter Konfiguration → Schlüssel setzen.") }
    public var computeCloudflareModeNamedNote: String { t(en: "Mode: Named Tunnel (custom domain via saved Token, bypasses trycloudflare 429 limits).", zhHans: "当前模式：Named Tunnel（使用已保存 Token 连接你的固定域名，不受 trycloudflare 429 限流影响）。", zhHant: "目前模式：Named Tunnel（使用已儲存 Token 連線至你的固定網域，不受 trycloudflare 429 限流影響）。", ja: "モード：Named Tunnel（保存済みトークンで独自ドメインへ接続し、trycloudflare の 429 制限を回避します）。", de: "Modus: Named Tunnel (eigene Domain über gespeichertes Token, umgeht trycloudflare 429-Limits).") }
    public func computeCloudflare429CooldownToast(seconds: Int) -> String {
        t(
            en: "Quick Tunnel rate-limited (429); wait \(seconds)s before retrying or set a Cloudflare Tunnel Token in Config → Keys.",
            zhHans: "Cloudflare Quick Tunnel 限流冷却中（剩余 \(seconds) 秒），频繁重试会延长封禁；也可直接设置 Cloudflare Tunnel Token 立即绕过。",
            zhHant: "Cloudflare Quick Tunnel 限流冷卻中（剩餘 \(seconds) 秒），頻繁重試會延長封鎖；也可直接設定 Cloudflare Tunnel Token 立即繞過。",
            ja: "Quick Tunnel が 429 制限中です（残り \(seconds) 秒）。待機後に再試行するか Cloudflare Tunnel トークンを設定してください。",
            de: "Quick Tunnel ist ratenbegrenzt (429): \(seconds)s warten oder ein Cloudflare-Tunnel-Token einrichten."
        )
    }
    public var computeSSHKeyGuide: String { t(en: "Generate or regenerate only manages Himalaya's dedicated ~/.ssh/himalaya_colab_ed25519 key and never modifies your default id_ed25519 or id_rsa keys (e.g., GitLab/GitHub).", zhHans: "生成或重新生成仅作用于 Himalaya 专用密钥 ~/.ssh/himalaya_colab_ed25519，绝不修改或覆盖默认的 id_ed25519 / id_rsa（如 GitLab、GitHub 密钥）。", zhHant: "產生或重新產生僅作用於 Himalaya 專用金鑰 ~/.ssh/himalaya_colab_ed25519，絕不修改預設的 id_ed25519 / id_rsa（如 GitLab、GitHub 金鑰）。", ja: "生成・再生成は Himalaya 専用の ~/.ssh/himalaya_colab_ed25519 のみを対象とし、既定の id_ed25519 / id_rsa（GitLab / GitHub 用など）は一切変更しません。", de: "Erzeugen oder Neu-Erzeugen betrifft ausschließlich den dedizierten Schlüssel ~/.ssh/himalaya_colab_ed25519 und verändert niemals Ihre Standard-Schlüssel id_ed25519 oder id_rsa.") }

    // Menu Bar Pulse
    public var menuBarComputeIdle: String { t(en: "Idle", zhHans: "未运行", zhHant: "未執行", ja: "待機中", de: "Inaktiv") }
    public var menuBarComputeStarting: String { t(en: "Starting…", zhHans: "启动中…", zhHant: "啟動中…", ja: "起動中…", de: "Startet…") }
    public var menuBarComputeAwaitingDrive: String { t(en: "Drive auth needed", zhHans: "等待 Drive 授权", zhHant: "等待 Drive 授權", ja: "Drive 認可待ち", de: "Drive-Freigabe nötig") }
    public var menuBarComputeDriveTimedOut: String { t(en: "GPU active · Drive timed out", zhHans: "GPU 运行中 · Drive 超时", zhHant: "GPU 運行中 · Drive 逾時", ja: "GPU 稼働中 · Drive タイムアウト", de: "GPU aktiv · Drive-Zeitlimit") }
    public var menuBarComputeStopping: String { t(en: "Stopping…", zhHans: "正在停止…", zhHant: "正在停止…", ja: "停止中…", de: "Wird gestoppt…") }
    public var menuBarComputeSessionLost: String { t(en: "Machine reclaimed", zhHans: "机器已回收", zhHant: "機器已回收", ja: "マシン回収済み", de: "Maschine freigegeben") }
    public var menuBarComputeFailed: String { t(en: "Launch failed", zhHans: "启动失败", zhHant: "啟動失敗", ja: "起動失敗", de: "Start fehlgeschlagen") }
    public var menuBarComputeReconnecting: String { t(en: "Reconnecting…", zhHans: "重连中…", zhHant: "重連中…", ja: "再接続中…", de: "Verbinde neu…") }
    public var menuBarComputeChannelUnavailable: String { t(en: "GPU alive · channel down", zhHans: "显卡保留 · 通道待恢复", zhHant: "顯示卡保留 · 通道待恢復", ja: "GPU 保持 · 接続回復待ち", de: "GPU aktiv · Kanal getrennt") }
    public var computeAdoptExistingAccount: String { t(en: "Adopt Signed-In CLI Account", zhHans: "纳管本机已登录账号", zhHant: "納管本機已登入帳號", ja: "既存の CLI アカウントを取り込む", de: "Bestehendes CLI-Konto übernehmen") }

    public func computeBackendErrorMessage(_ error: ComputeBackendError) -> String {
        switch error {
        case .keyringUnavailable:
            return computeBlockKeyringLocked
        case .activeAccountNotAdopted:
            return t(en: "Account is not managed by Himalaya yet; adopt or re-authorize first.", zhHans: "当前系统登录槽尚未由 Himalaya 纳管，请先纳管或重新授权。", zhHant: "目前系統登入槽尚未由 Himalaya 納管，請先納管或重新授權。", ja: "現在のログインスロットは未管理です。取り込みまたは再認可してください。", de: "Konto wird noch nicht von Himalaya verwaltet; bitte zuerst übernehmen oder neu anmelden.")
        case .legacyTokenFileConflict:
            return t(en: "A legacy colab-cli token file exists on disk; remove it before adding a new account.", zhHans: "检测到旧版令牌文件残留，为防串号已中止操作，请清理后重试。", zhHant: "偵測到舊版權杖檔案殘留，為防串號已中止操作，請清理後重試。", ja: "旧形式のトークンファイルが検出されました。競合防止のため削除後に再試行してください。", de: "Eine veraltete Token-Datei wurde gefunden; bitte vor dem Hinzufügen entfernen.")
        case .oauthAuthorizationRequired:
            return computeBlockAccountExpired
        case .oauthTimedOut:
            return t(en: "Authorization timed out; please try again.", zhHans: "授权等待超时，请重新发起授权。", zhHant: "授權等待逾時，請重新發起授權。", ja: "認可がタイムアウトしました。再度お試しください。", de: "Autorisierung abgelaufen; bitte erneut versuchen.")
        case .oauthRejected:
            return t(en: "Authorization code was rejected; please verify and paste again.", zhHans: "授权码无效或已被拒绝，请重新获取并粘贴。", zhHant: "授權碼無效或已被拒絕，請重新取得並貼上。", ja: "認可コードが無効です。再度取得して貼り付けてください。", de: "Autorisierungscode abgelehnt; bitte erneut prüfen.")
        case .allocationRefused412:
            return t(en: "Colab refused GPU allocation for this account right now.", zhHans: "云端暂时拒绝了当前账号的显卡申请，请检查额度或稍后重试。", zhHant: "雲端暫時拒絕了目前帳號的顯示卡申請，請檢查額度或稍後重試。", ja: "現在このアカウントへの GPU 割り当てが拒否されました。", de: "GPU-Zuweisung wurde für dieses Konto abgelehnt.")
        case .precondition412(let activeAssignments):
            if let count = activeAssignments {
                return t(en: "Colab refused allocation (412) with \(count) active runtime(s) on this account.", zhHans: "云端前置拒绝分配（412），当前账号已有 \(count) 个在途或活跃实例。", zhHant: "雲端前置拒絕分配（412），目前帳號已有 \(count) 個活躍執行個體。", ja: "割り当て拒否 (412)：現在 \(count) 件のアクティブセッションがあります。", de: "Zuweisung abgelehnt (412), \(count) aktive Sitzung(en).")
            }
            return t(en: "Colab refused GPU allocation for this account right now (412).", zhHans: "云端暂时拒绝了当前账号的显卡申请（412），请检查在途实例或额度。", zhHant: "雲端暫時拒絕了目前帳號的顯示卡申請（412）。", ja: "現在 GPU 割り当てが拒否されました (412)。", de: "GPU-Zuweisung abgelehnt (412).")
        case .acceleratorRejected400:
            return t(en: "Selected GPU configuration is not supported by Colab.", zhHans: "所选显卡规格参数不被云端接受，请更换规格重试。", zhHant: "所選顯示卡規格參數不被雲端接受，請更換規格重試。", ja: "選択した GPU 構成はサポートされていません。", de: "Ausgewählte GPU-Konfiguration wird nicht unterstützt.")
        case .allocationCapacity503:
            return t(en: "No matching GPU capacity is available right now; try again later or pick another GPU.", zhHans: "云端当前缺少该型号显卡库存，请稍后重试或更换显卡。", zhHant: "雲端目前缺少該型號顯示卡庫存，請稍後重試或更換顯示卡。", ja: "現在この GPU の空きがありません。別の GPU を選ぶか後ほどお試しください。", de: "Derzeit keine passende GPU-Kapazität verfügbar.")
        case .gatewayTimeout502_504:
            return t(en: "Colab gateway timed out while checking GPU stock (502/504); retrying safely.", zhHans: "云端网关响应超时（502/504），将安全重试并核对状态。", zhHant: "雲端閘道逾時（502/504），將安全重試。", ja: "Colab ゲートウェイがタイムアウトしました (502/504)。", de: "Colab-Gateway-Zeitüberschreitung (502/504).")
        case .sessionLost404:
            return computeSessionLostTitle
        case .sshConcurrencyLimit429:
            return t(en: "Too many concurrent tunnel connections to this machine; wait a moment and retry.", zhHans: "该机器的通道连接数已达上限，请稍候片刻再重试。", zhHant: "該機器的通道連線數已達上限，請稍候片刻再重試。", ja: "トンネル同時接続数が上限に達しました。しばらくしてから再試行してください。", de: "Zu viele gleichzeitige Tunnelverbindungen; bitte kurz warten.")
        case .assignRateLimit429(let retryAfter):
            if let retryAfter, retryAfter > 0 {
                return t(en: "Colab rate-limited allocation requests (429); cooling down for \(retryAfter)s.", zhHans: "申请频率触发云端限流（429），将按要求冷却 \(retryAfter) 秒。", zhHant: "申請頻率觸發雲端限流（429），將冷卻 \(retryAfter) 秒。", ja: "割り当てレート制限 (429)：\(retryAfter) 秒待機します。", de: "Rate-Limit (429): \(retryAfter)s Abkühlung.")
            }
            return t(en: "Colab rate-limited allocation requests (429); backing off to protect your account.", zhHans: "申请频率触发云端限流（429），已自动拉长冷却以保护账号。", zhHant: "申請頻率觸發雲端限流（429），已自動冷卻保護帳號。", ja: "割り当てレート制限 (429) のためバックオフします。", de: "Rate-Limit (429) erreicht; Backoff aktiv.")
        case .quotaExceeded403:
            return t(en: "Colab compute quota was exceeded or restricted for this account (403).", zhHans: "当前账号云端算力配额受限（403），请检查账号订阅或 Compute Units 余额。", zhHant: "目前帳號雲端算力配額受限（403），請檢查配額或餘額。", ja: "Colab の算力クォータ上限に達しました (403)。", de: "Colab-Rechenkontingent überschritten (403).")
        case .denylisted403:
            return t(en: "Colab temporarily restricted GPU assignment for this account (403 DENYLISTED).", zhHans: "云端暂时限制了当前账号的显卡分配权限（403 DENYLISTED），请暂停申请。", zhHant: "雲端暫時限制了目前帳號的顯示卡分配權限（403 DENYLISTED）。", ja: "このアカウントは現在 GPU 割り当て制限中です (403 DENYLISTED)。", de: "Konto vorübergehend von Zuweisung ausgeschlossen (403 DENYLISTED).")
        case .localPortInUse(let port):
            return t(en: "Local port \(port) is already in use; pick another port.", zhHans: "本机 \(port) 端口已被占用，请更换其他端口。", zhHant: "本機 \(port) 連接埠已被佔用，請更換其他連接埠。", ja: "ローカルポート \(port) は使用中です。別のポートを指定してください。", de: "Lokaler Port \(port) ist bereits belegt.")
        case .proxyGuardBlockedAssign:
            return t(en: "Blocked an unexpected remote GPU re-allocation during tunnel reconnect to prevent extra billing.", zhHans: "通道重连时拦截到异常的新开机器请求，已自动中止以防重复计费。", zhHant: "通道重連時攔截到異常的新開機器請求，已自動中止以防重複計費。", ja: "再接続時の意図しない新規 GPU 課金を自動遮断しました。", de: "Unerwartete GPU-Neuzuweisung beim Neuverbinden blockiert.")
        case .socks5MissingPySocks:
            return computeBlockPySocks
        case .proxyOffline:
            return computeBlockOffline
        case .driveMountUnverified:
            return computeDriveConsentExpiredPrompt
        case .stopUnverified:
            return computeStopUnverifiedSummary
        case .tunnelStartupTimedOut(let seconds, _):
            return t(
                en: "Local SSH tunnel timed out after \(seconds)s; your cloud GPU is still running.",
                zhHans: "本机 SSH 通道在 \(seconds) 秒内未能连通（云端显卡仍保持运行），可检查代理或使用 Cloudflare 通道。",
                zhHant: "本機 SSH 通道在 \(seconds) 秒內未能連通（雲端顯示卡仍保持執行），可檢查代理或改用 Cloudflare 通道。",
                ja: "ローカル SSH トンネルが \(seconds) 秒でタイムアウトしました（クラウド GPU は稼働中）。プロキシを確認するか Cloudflare をご利用ください。",
                de: "Lokaler SSH-Tunnel hat nach \(seconds)s das Zeitlimit überschritten (Cloud-GPU läuft weiter)."
            )
        case .sshTunnelFailed(let exitCode, _):
            return t(
                en: "Local SSH tunnel exited unexpectedly (exit \(exitCode)); your cloud GPU is still running.",
                zhHans: "本机 SSH 通道连接失败（退出码 \(exitCode)），云端显卡未受影响，可直接重连或切换 Cloudflare 通道。",
                zhHant: "本機 SSH 通道連線失敗（結束碼 \(exitCode)），雲端顯示卡未受影響，可直接重連或切換 Cloudflare 通道。",
                ja: "ローカル SSH トンネルが異常終了しました（終了コード \(exitCode)）。クラウド GPU は維持されています。",
                de: "Lokaler SSH-Tunnel unerwartet beendet (Exit \(exitCode)); die Cloud-GPU läuft weiter."
            )
        case .cloudflareTunnelFailed:
            return t(
                en: "Cloudflare tunnel failed to start; your cloud GPU is still running.",
                zhHans: "Cloudflare 通道启动失败（云端显卡仍保持运行），可一键重试或继续使用本机 SSH 通道。",
                zhHant: "Cloudflare 通道啟動失敗（雲端顯示卡仍保持執行），可一鍵重試或繼續使用本機 SSH 通道。",
                ja: "Cloudflare トンネルの起動に失敗しました（クラウド GPU は稼働中）。再試行またはローカル SSH をご利用ください。",
                de: "Cloudflare-Tunnel konnte nicht gestartet werden (Cloud-GPU läuft weiter)."
            )
        case .cloudflareRateLimited429:
            return t(
                en: "Cloudflare Quick Tunnel was rate-limited (HTTP 429) on this Colab shared IP; your GPU is unaffected. Wait briefly before retrying, or set a free Cloudflare Tunnel Token in Config → Keys to bypass 429 limits.",
                zhHans: "Cloudflare Quick Tunnel 触发共享出口 IP 限流（HTTP 429，云端显卡未受影响）。请等待冷却后重试，或在「配置 → 密钥」设置免费 Cloudflare Tunnel Token 彻底绕过限流。",
                zhHant: "Cloudflare Quick Tunnel 觸發共享出口 IP 限流（HTTP 429，雲端顯示卡未受影響）。請等待冷卻後重試，或在「設定 → 金鑰」設定免費 Cloudflare Tunnel Token 徹底繞過限流。",
                ja: "Colab 共有 IP により Cloudflare Quick Tunnel がレート制限（HTTP 429）されました（GPU は稼働中）。少し待って再試行するか、設定 → キーで無料の Cloudflare Tunnel トークンを設定してください。",
                de: "Cloudflare Quick Tunnel wurde für diese Colab-IP ratenbegrenzt (HTTP 429, GPU läuft weiter). Kurz warten oder ein kostenloses Cloudflare-Tunnel-Token unter Konfiguration → Schlüssel setzen."
            )
        case .toolchainMissing:
            return computeBlockCLIMissing
        case .cancelled:
            return computeCancelledNoCharge
        case .backendFailure:
            return t(en: "Cloud compute backend returned an unexpected error. Open Run Logs for details.", zhHans: "云算力服务返回异常，请打开运行日志查看详情。", zhHant: "雲算力服務返回異常，請開啟執行日誌查看詳情。", ja: "クラウド計算バックエンドでエラーが発生しました。実行ログを確認してください。", de: "Backend-Fehler aufgetreten. Details finden Sie in den Laufzeitprotokollen.")
        }
    }

    // Coding Agent One-Click Import & Auto-Cleanup
    public var computeAgentsSectionTitle: String { t(en: "Coding Agent Integration", zhHans: "编码工具接入", zhHant: "編碼工具接入", ja: "コーディングエージェント連携", de: "Coding-Agent-Integration") }
    public var computeAgentsHelpText: String {
        t(
            en: "Automatically registers this Colab endpoint into selected coding CLIs (Pi, OpenCode, Codex, Claude Code) when ready, and safely restores their configs on shutdown without overwriting your own providers or edits.",
            zhHans: "模型就绪时自动将当前 Colab 端点写入已勾选的本机编码工具（Pi / OpenCode / Codex / Claude Code），关机或掉线时自动清理并无损还原原配置，绝不覆盖你原有的其他 Provider 或手改内容。",
            zhHant: "模型就緒時自動將目前 Colab 端點寫入已勾選的本機編碼工具（Pi / OpenCode / Codex / Claude Code），關機或斷線時自動清理並無損還原原設定，絕不覆蓋你原有的其他 Provider 或手改內容。",
            ja: "モデル起動時に選択したローカルツール（Pi / OpenCode / Codex / Claude Code）へエンドポイントを自動登録し、停止や切断時に元の設定を安全に復元します。",
            de: "Registriert den Colab-Endpunkt beim Start automatisch in ausgewählten CLIs (Pi, OpenCode, Codex, Claude Code) und stellt beim Stoppen oder Verbindungsverlust die vorherige Konfiguration verlustfrei wieder her."
        )
    }
    public var computeAgentsToolsLabel: String { t(en: "Enabled Tools", zhHans: "接入工具", zhHant: "接入工具", ja: "対象ツール", de: "Aktivierte Tools") }
    public var computeAgentsAutoImportLabel: String { t(en: "Auto-import when LLM is ready", zhHans: "开机自动导入", zhHant: "開機自動匯入", ja: "起動時に自動インポート", de: "Beim Start automatisch importieren") }
    public var computeAgentsAutoCleanupLabel: String { t(en: "Auto-cleanup on stop or disconnect", zhHans: "关机自动清理", zhHant: "關機自動清理", ja: "停止・切断時に自動クリーンアップ", de: "Beim Stoppen automatisch bereinigen") }
    public var computeAgentsImportAction: String { t(en: "Import", zhHans: "一键导入", zhHant: "一鍵匯入", ja: "一括インポート", de: "Importieren") }
    public var computeAgentsCleanupAction: String { t(en: "Clean Up", zhHans: "一键清理", zhHant: "一鍵清理", ja: "一括クリーンアップ", de: "Bereinigen") }
    public var computeAgentsManageAction: String { t(en: "Coding Tools", zhHans: "编码工具", zhHant: "編碼工具", ja: "開発ツール", de: "Coding-Tools") }
    public var computeAgentsInstalledLabel: String { t(en: "Installed", zhHans: "已安装", zhHant: "已安裝", ja: "検出済み", de: "Installiert") }
    public var computeAgentsNotInstalledLabel: String { t(en: "Not installed", zhHans: "未安装", zhHant: "未安裝", ja: "未検出", de: "Nicht installiert") }
    public var computeAgentsPhaseImported: String { t(en: "Imported", zhHans: "已接入", zhHant: "已接入", ja: "連携中", de: "Importiert") }
    public var computeAgentsPhaseReady: String { t(en: "Ready", zhHans: "可导入", zhHant: "可匯入", ja: "待機中", de: "Bereit") }
    public var computeAgentsPhaseStale: String { t(en: "Needs cleanup", zhHans: "待清理", zhHant: "待清理", ja: "要クリーンアップ", de: "Bereinigung nötig") }
    public var computeAgentsPhaseModified: String { t(en: "Kept user edit", zhHans: "保留手改", zhHant: "保留手改", ja: "手動変更を保持", de: "Manuell geändert") }
    public var computeAgentsPhaseFailed: String { t(en: "Failed", zhHans: "写入失败", zhHant: "寫入失敗", ja: "失敗", de: "Fehlgeschlagen") }
    public func computeAgentsImportedSummary(names: String, count: Int) -> String {
        t(
            en: "Connected: \(names) (\(count))",
            zhHans: "已接入 \(names) · \(count) 个工具",
            zhHant: "已接入 \(names) · \(count) 個工具",
            ja: "連携済み：\(names)（\(count) 件）",
            de: "Verbunden: \(names) (\(count))"
        )
    }
    public var computeAgentsNoneImportedSummary: String {
        t(
            en: "Coding tools not imported yet",
            zhHans: "本机编码工具尚未导入",
            zhHant: "本機編碼工具尚未匯入",
            ja: "ローカル開発ツールは未インポートです",
            de: "Coding-Tools noch nicht importiert"
        )
    }
    public var computeAgentsStaleBannerText: String {
        t(
            en: "Leftover coding tool configuration detected from a previous session",
            zhHans: "检测到上次残留的编码工具配置，建议清理以免影响正常使用",
            zhHant: "偵測到上次殘留的編碼工具設定，建議清理以免影響正常使用",
            ja: "前回のセッションから残った開発ツール設定を検出しました",
            de: "Verbliebene Coding-Tool-Konfiguration aus vorheriger Sitzung erkannt"
        )
    }
    public var computeAgentsCodexHintTitle: String { t(en: "Codex launch command", zhHans: "Codex 启动命令", zhHant: "Codex 啟動命令", ja: "Codex 起動コマンド", de: "Codex-Startbefehl") }
    public var computeAgentsCopyCommandAction: String { t(en: "Copy", zhHans: "复制", zhHant: "複製", ja: "コピー", de: "Kopieren") }
    public func computeAgentsReceiptCleaned(_ count: Int) -> String {
        t(
            en: "Cleaned up \(count) coding tool config(s)",
            zhHans: "已清理 \(count) 个编码工具配置",
            zhHant: "已清理 \(count) 個編碼工具設定",
            ja: "\(count) 件の開発ツール設定をクリーンアップしました",
            de: "\(count) Coding-Tool-Konfiguration(en) bereinigt"
        )
    }
    public var computeAgentsPopoverTitle: String { t(en: "Local Coding Tools", zhHans: "本机编码工具", zhHant: "本機編碼工具", ja: "ローカル開発ツール", de: "Lokale Coding-Tools") }

    // MARK: - In-Place Model Hot-Swap (Preserve GPU & Dual Channels)
    public var computeHotSwapHelpText: String {
        t(
            en: "Hot-swap model in place (preserves current GPU and dual channels)",
            zhHans: "保卡原地热切换模型（保留当前 GPU 与双通道）",
            zhHant: "保卡原地熱切換模型（保留目前 GPU 與雙通道）",
            ja: "GPU とデュアルチャネルを保持したままモデルをホットスワップ",
            de: "Modell im laufenden Betrieb wechseln (GPU und beide Kanäle bleiben erhalten)"
        )
    }
    public var computeHotSwapMenuAction: String {
        t(
            en: "Hot-Swap Model…",
            zhHans: "热切换模型…",
            zhHant: "熱切換模型…",
            ja: "モデルをホットスワップ…",
            de: "Modell wechseln…"
        )
    }
    public var computeHotSwapTitle: String {
        t(
            en: "In-Place Model Hot-Swap",
            zhHans: "原地热切换模型",
            zhHant: "原地熱切換模型",
            ja: "モデルのホットスワップ",
            de: "Modell im Betrieb wechseln"
        )
    }
    public func computeHotSwapPreservedGPUBadge(gpu: String, vramGB: Int) -> String {
        t(
            en: "Keep \(gpu) · \(vramGB) GB",
            zhHans: "保留 \(gpu) · \(vramGB) GB",
            zhHant: "保留 \(gpu) · \(vramGB) GB",
            ja: "\(gpu) · \(vramGB) GB を保持",
            de: "\(gpu) · \(vramGB) GB behalten"
        )
    }
    public var computeHotSwapSubtitleOnline: String {
        t(
            en: "Current model keeps serving during download; SSH and Cloudflare channels stay connected.",
            zhHans: "下载期间原模型继续在线服务，SSH 与 Cloudflare 通道保持连接。",
            zhHant: "下載期間原模型繼續在線服務，SSH 與 Cloudflare 通道保持連線。",
            ja: "ダウンロード中も現在のモデルは稼働を継続し、SSH・Cloudflare チャネルは切断されません。",
            de: "Das aktuelle Modell läuft während des Downloads weiter; SSH und Cloudflare bleiben verbunden."
        )
    }
    public var computeHotSwapSubtitleChannelUnavailable: String {
        t(
            en: "Current GPU stays preserved; retry your channels after hot-swap completes to reconnect.",
            zhHans: "保留当前 GPU，热切换完成后重试通道即可恢复连接。",
            zhHant: "保留目前 GPU，熱切換完成後重試通道即可恢復連線。",
            ja: "現在の GPU を保持します。切替完了後にチャネルを再試行すると再接続できます。",
            de: "Die aktuelle GPU bleibt erhalten; nach dem Wechsel Kanäle erneut verbinden."
        )
    }
    public var computeHotSwapSubtitleOldStopped: String {
        t(
            en: "Current GPU stays preserved; pick a VRAM-compatible model to restart inference.",
            zhHans: "保留当前 GPU，选择适配显存的模型重新拉起推理服务。",
            zhHant: "保留目前 GPU，選擇適配顯存的模型重新拉起推論服務。",
            ja: "現在の GPU を保持しています。VRAM に収まるモデルを選んで推論サービスを再起動してください。",
            de: "Die aktuelle GPU bleibt erhalten; wählen Sie ein VRAM-kompatibles Modell zum Neustart."
        )
    }
    public var computeHotSwapCurrentTag: String {
        t(en: "Current", zhHans: "当前", zhHant: "目前", ja: "現在", de: "Aktiv")
    }
    public func computeHotSwapBadgeTight(gb: String) -> String {
        t(
            en: "\(gb) GB · Tight",
            zhHans: "\(gb) GB · 紧凑",
            zhHant: "\(gb) GB · 緊湊",
            ja: "\(gb) GB · 余裕少",
            de: "\(gb) GB · Knapp"
        )
    }
    public func computeHotSwapBadgeOverflow(gb: String) -> String {
        t(
            en: "\(gb) GB · Over VRAM",
            zhHans: "\(gb) GB · 超显存",
            zhHant: "\(gb) GB · 超顯存",
            ja: "\(gb) GB · VRAM 超過",
            de: "\(gb) GB · Zu wenig VRAM"
        )
    }
    public var computeHotSwapBadgeNeedsHFToken: String {
        t(
            en: "Needs HF Token",
            zhHans: "需 HF Token",
            zhHant: "需 HF Token",
            ja: "HF トークン必要",
            de: "HF-Token nötig"
        )
    }
    public var computeHotSwapBadgeUnknownVRAM: String {
        t(
            en: "Unknown VRAM",
            zhHans: "未知显存",
            zhHant: "未知顯存",
            ja: "VRAM 不明",
            de: "VRAM unbekannt"
        )
    }
    public var computeHotSwapSelectHint: String {
        t(
            en: "Select another model or quantization to hot-swap",
            zhHans: "选择其他模型或量化档位以热切换",
            zhHant: "選擇其他模型或量化檔位以熱切換",
            ja: "切り替える別のモデルまたは量子化を選択してください",
            de: "Wählen Sie ein anderes Modell oder eine andere Quantisierung"
        )
    }
    public var computeHotSwapActionButton: String {
        t(
            en: "Hot-Swap Now",
            zhHans: "原地热切换",
            zhHant: "原地熱切換",
            ja: "ホットスワップ開始",
            de: "Jetzt wechseln"
        )
    }
    public var computeHotSwapReloadCurrentButton: String {
        t(
            en: "Reload Current Model",
            zhHans: "重新加载当前模型",
            zhHant: "重新載入目前模型",
            ja: "現在のモデルを再読み込み",
            de: "Aktuelles Modell neu laden"
        )
    }
    public var computeHotSwapConfirmUnknownToggle: String {
        t(
            en: "VRAM size unknown — confirm this GPU can fit it",
            zhHans: "显存占用未知，确认由当前 GPU 尝试加载",
            zhHant: "顯存佔用未知，確認由目前 GPU 嘗試載入",
            ja: "VRAM 使用量が不明ですが、現在の GPU で読み込みを試行する",
            de: "VRAM unbekannt — Laden auf aktueller GPU bestätigen"
        )
    }
    public var computeHotSwapConfigureTokenLink: String {
        t(
            en: "Configure Token",
            zhHans: "前往配置 Token",
            zhHant: "前往設定 Token",
            ja: "トークンを設定",
            de: "Token einrichten"
        )
    }
    public func computeHotSwapBlockedOverflowReason(requiredGB: String, capacityGB: String) -> String {
        t(
            en: "Needs ~\(requiredGB) GB VRAM, exceeding \(capacityGB) GB on this GPU",
            zhHans: "预计需要 \(requiredGB) GB 显存，超出当前 GPU 的 \(capacityGB) GB 上限",
            zhHant: "預計需要 \(requiredGB) GB 顯存，超出目前 GPU 的 \(capacityGB) GB 上限",
            ja: "約 \(requiredGB) GB の VRAM が必要で、この GPU の上限（\(capacityGB) GB）を超えます",
            de: "Benötigt ca. \(requiredGB) GB VRAM (GPU-Limit: \(capacityGB) GB)"
        )
    }
    public func computeHotSwapBlockedMissingTokenReason(modelName: String) -> String {
        t(
            en: "\(modelName) requires a Hugging Face Token",
            zhHans: "\(modelName) 需要配置 Hugging Face Token 后才可拉取",
            zhHant: "\(modelName) 需要設定 Hugging Face Token 後才可拉取",
            ja: "\(modelName) の取得には Hugging Face トークンが必要です",
            de: "Für \(modelName) ist ein Hugging-Face-Token erforderlich"
        )
    }
    public var computeHotSwapTightHint: String {
        t(
            en: "Tight VRAM headroom; GPU stays preserved if loading runs out of memory.",
            zhHans: "显存余量较紧凑；若加载 OOM，GPU 仍会安全保留。",
            zhHant: "顯存餘量較緊湊；若載入 OOM，GPU 仍會安全保留。",
            ja: "VRAM の余裕が少なめです。OOM 時も GPU は安全に保持されます。",
            de: "Knapper VRAM-Spielraum; bei OOM bleibt die GPU sicher erhalten."
        )
    }
    public var computeHotSwapUseCustomRepoPrefix: String {
        t(
            en: "Use custom repo",
            zhHans: "使用自定义仓库",
            zhHant: "使用自訂倉庫",
            ja: "カスタムリポジトリを使用",
            de: "Eigenes Repo verwenden"
        )
    }
    public func computeHotSwapBannerSwappingTitle(model: String) -> String {
        t(
            en: "Hot-swapping to \(model)",
            zhHans: "正在原地热切换至 \(model)",
            zhHant: "正在原地熱切換至 \(model)",
            ja: "\(model) へホットスワップ中",
            de: "Wechsle im Betrieb zu \(model)"
        )
    }
    public var computeHotSwapBannerReconcilingTitle: String {
        t(
            en: "Reconciling remote model state…",
            zhHans: "正在对账远端状态…",
            zhHant: "正在對帳遠端狀態…",
            ja: "リモートモデル状態を照合中…",
            de: "Remote-Modellstatus wird abgeglichen…"
        )
    }
    public var computeHotSwapBannerReconcilingBody: String {
        t(
            en: "Checking remote workload status to confirm which model is currently serving on your GPU.",
            zhHans: "正在核对远端推理服务状态，确认当前 GPU 上实际运行的模型。",
            zhHant: "正在核對遠端推論服務狀態，確認目前 GPU 上實際運行的模型。",
            ja: "リモート推論サーバーの状態を確認し、GPU 上で現在稼働中のモデルを特定しています。",
            de: "Remote-Workload-Status wird geprüft, um das aktuell aktive Modell auf der GPU zu bestätigen."
        )
    }
    public var computeHotSwapRolledBackBadge: String {
        t(
            en: "Auto-rolled back to previous model",
            zhHans: "已自动回滚至旧模型",
            zhHant: "已自動回滾至舊模型",
            ja: "旧モデルへ自動ロールバック済み",
            de: "Automatisch auf vorheriges Modell zurückgesetzt"
        )
    }
    public var computeHotSwapRolledBackBody: String {
        t(
            en: "The new model failed to start, so Himalaya automatically restored your previous model on the same GPU.",
            zhHans: "新模型未能正常启动，Himalaya 已自动在同一张 GPU 上恢复原模型继续提供服务。",
            zhHant: "新模型未能正常啟動，Himalaya 已自動在同一張 GPU 上恢復原模型繼續提供服務。",
            ja: "新モデルの起動に失敗したため、同じ GPU 上で旧モデルを自動復元しました。",
            de: "Das neue Modell konnte nicht gestartet werden; das vorherige Modell wurde automatisch auf derselben GPU wiederhergestellt."
        )
    }
    public var computeHotSwapBadgeIncompatibleFormat: String {
        t(en: "Needs GGUF", zhHans: "需 GGUF", zhHant: "需 GGUF", ja: "GGUF 必須", de: "GGUF nötig")
    }
    public var computeHotSwapBlockedIncompatibleFormatReason: String {
        t(
            en: "LLM inference requires a GGUF format repository.",
            zhHans: "LLM 推理需要 GGUF 格式仓库。",
            zhHant: "LLM 推論需要 GGUF 格式倉庫。",
            ja: "LLM 推論には GGUF 形式のリポジトリが必要です。",
            de: "Für LLM-Inferenz wird ein Repository im GGUF-Format benötigt."
        )
    }
    public var computeTruthWorkloadFailed: String {
        t(
            en: "GPU active · deploy failed",
            zhHans: "显卡运行中 · 部署失败",
            zhHant: "顯示卡運行中 · 部署失敗",
            ja: "GPU 稼働中 · デプロイ失敗",
            de: "GPU aktiv · Bereitstellung fehlgeschlagen"
        )
    }
    public var computeTruthDriveTimedOut: String {
        t(
            en: "GPU active · Drive timed out",
            zhHans: "显卡运行中 · Drive 授权超时",
            zhHant: "顯示卡運行中 · Drive 授權逾時",
            ja: "GPU 稼働中 · Drive 認可タイムアウト",
            de: "GPU aktiv · Drive-Zeitlimit"
        )
    }
    public var computeWorkloadFailedBannerTitle: String {
        t(
            en: "GPU Still Running — Deployment Failed",
            zhHans: "GPU 仍在运行，部署失败",
            zhHant: "GPU 仍在運行，部署失敗",
            ja: "GPU は稼働中 — デプロイに失敗しました",
            de: "GPU läuft weiter — Bereitstellung fehlgeschlagen"
        )
    }
    public var computeWorkloadFailedDriveTitle: String {
        t(
            en: "GPU Still Running — Drive Authorization Timed Out",
            zhHans: "GPU 仍在运行 — Drive 授权超时",
            zhHant: "GPU 仍在執行 — Drive 授權逾時",
            ja: "GPU は稼働中 — Drive 認可タイムアウト",
            de: "GPU läuft weiter — Drive-Autorisierung abgelaufen"
        )
    }
    public var computeWorkloadFailedBannerBody: String {
        t(
            en: "Your allocated GPU was preserved instead of being released. Retry deployment in place or release the GPU manually.",
            zhHans: "已为你保留云端 GPU，未自动销毁。你可以直接原地重试部署，或手动确认释放 GPU。",
            zhHant: "已為你保留雲端 GPU，未自動銷毀。你可以直接原地重試部署，或手動確認釋放 GPU。",
            ja: "確保した GPU は自動解放せず保持しています。このまま再デプロイするか、手動で GPU を解放してください。",
            de: "Deine zugewiesene GPU wurde erhalten statt freigegeben. Du kannst die Bereitstellung direkt erneut versuchen oder die GPU manuell freigeben."
        )
    }
    public var computeWorkloadFailedDriveBody: String {
        t(
            en: "Google Drive mount timed out, but your GPU is still running. Retry mounting Drive, skip Drive to deploy directly, or release the GPU.",
            zhHans: "Google Drive 挂载超时，但云端 GPU 仍在运行。你可以重试挂载、跳过 Drive 直接部署，或手动确认释放 GPU。",
            zhHant: "Google Drive 掛載逾時，但雲端 GPU 仍在運行。你可以重試掛載、略過 Drive 直接部署，或手動確認釋放 GPU。",
            ja: "Google Drive のマウントがタイムアウトしましたが GPU は稼働中です。再試行、Drive をスキップしてデプロイ、または GPU 解放を選択できます。",
            de: "Das Einbinden von Google Drive hat das Zeitlimit überschritten, aber die GPU läuft weiter. Du kannst es erneut versuchen, Drive überspringen oder die GPU freigeben."
        )
    }
    public var computeWorkloadFailedDriveAfterBootstrapBody: String {
        t(
            en: "Your cloud GPU and service are already running, and only Google Drive authorization timed out. Retry Drive mount, skip Drive to connect immediately without restarting the service, or stop and release the GPU.",
            zhHans: "云端 GPU 与模型服务均已启动就绪，仅 Google Drive 授权超时。你可以原地重试挂载、跳过 Drive 直接连接（不会重启模型服务），或手动确认释放 GPU。",
            zhHant: "雲端 GPU 與模型服務均已啟動就緒，僅 Google Drive 授權逾時。你可以原地重試掛載、略過 Drive 直接連線（不會重啟模型服務），或手動確認釋放 GPU。",
            ja: "クラウド GPU とサービスは稼働中ですが Google Drive 認可のみタイムアウトしました。マウント再試行、Drive をスキップして再起動せず即接続、または GPU 解放を選択できます。",
            de: "Cloud-GPU und Dienst laufen bereits; nur die Drive-Autorisierung ist abgelaufen. Mount wiederholen, Drive ohne Neustart überspringen oder GPU freigeben."
        )
    }
    public var computeWorkloadRetryDeployAction: String {
        t(en: "Retry Deployment", zhHans: "重试部署", zhHant: "重試部署", ja: "デプロイを再試行", de: "Bereitstellung wiederholen")
    }
    public var computeWorkloadRetryDriveAction: String {
        t(en: "Retry Drive Mount", zhHans: "重试挂载 Drive", zhHant: "重試掛載 Drive", ja: "Drive マウントを再試行", de: "Drive-Mount wiederholen")
    }
    public var computeWorkloadSkipDriveDeployAction: String {
        t(en: "Skip Drive & Deploy", zhHans: "跳过 Drive 直接部署", zhHant: "略過 Drive 直接部署", ja: "Drive をスキップしてデプロイ", de: "Drive überspringen & starten")
    }
    public var computeWorkloadSkipDriveConnectAction: String {
        t(en: "Skip Drive & Connect", zhHans: "跳过 Drive 直接连接", zhHant: "略過 Drive 直接連線", ja: "Drive をスキップして接続", de: "Drive überspringen & verbinden")
    }
    public var menuBarComputeWorkloadFailed: String {
        t(en: "GPU active · deploy failed", zhHans: "GPU 运行中 · 部署失败", zhHant: "GPU 運行中 · 部署失敗", ja: "GPU 稼働中 · デプロイ失敗", de: "GPU aktiv · Fehler")
    }
    public func computeBalanceFloorAlertToast(floor: Double) -> String {
        let f = String(format: "%.0f", floor)
        return t(
            en: "Estimated balance reached \(f) CU reminder floor (GPU kept running)",
            zhHans: "预计余额已触及 \(f) CU 提醒线（已保留 GPU，未自动停机）",
            zhHant: "預計餘額已觸及 \(f) CU 提醒線（已保留 GPU，未自動停機）",
            ja: "推定残高が \(f) CU の警告ラインに達しました（GPU は稼働継続）",
            de: "Geschätztes Guthaben erreichte \(f) CU Warngrenze (GPU läuft weiter)"
        )
    }
    public func computeBalanceFloorWarningBanner(floor: Double) -> String {
        let f = String(format: "%.0f", floor)
        return t(
            en: "Balance reached \(f) CU reminder floor — GPU stays running until you stop it.",
            zhHans: "预计剩余额度已低于 \(f) CU 提醒线 — GPU 将继续保持运行，直到你手动停机释放。",
            zhHant: "預計剩餘額度已低於 \(f) CU 提醒線 — GPU 將繼續保持運行，直到你手動停機釋放。",
            ja: "推定残高が \(f) CU の警告ラインを下回りました — 手動停止するまで GPU は稼働し続けます。",
            de: "Guthaben unter \(f) CU Warngrenze — GPU bleibt aktiv, bis du sie manuell stoppst."
        )
    }
    public var computeScanAndReattachAction: String {
        t(en: "Scan & Reattach", zhHans: "重新扫描接管", zhHant: "重新掃描接管", ja: "再スキャンして再接続", de: "Scannen & wiederverbinden")
    }
    public var computeVRAMFetchingLegend: String {
        t(
            en: "Fetching model VRAM metadata…",
            zhHans: "正在获取模型显存元数据…",
            zhHant: "正在取得模型顯存中繼資料…",
            ja: "モデルの VRAM メタデータを取得中…",
            de: "VRAM-Metadaten des Modells werden geladen…"
        )
    }
    public var computeVRAMIncompatibleLLMGGUFLegend: String {
        t(
            en: "LLM inference requires a GGUF format repository",
            zhHans: "LLM 推理需要 GGUF 格式仓库",
            zhHant: "LLM 推論需要 GGUF 格式倉庫",
            ja: "LLM 推論には GGUF 形式のリポジトリが必要です",
            de: "LLM-Inferenz erfordert ein Repository im GGUF-Format"
        )
    }
    public var computeBlockIncompatibleLLMFormat: String {
        t(
            en: "LLM inference requires a GGUF format repository — choose a GGUF model",
            zhHans: "LLM 推理需要 GGUF 格式仓库，请更换 GGUF 模型",
            zhHant: "LLM 推論需要 GGUF 格式倉庫，請更換 GGUF 模型",
            ja: "LLM 推論には GGUF 形式が必要です — GGUF モデルを選択してください",
            de: "LLM-Inferenz erfordert GGUF-Format — wähle ein GGUF-Modell"
        )
    }
    public var computeFixChooseModelAction: String {
        t(en: "Choose Model", zhHans: "更换模型", zhHant: "更換模型", ja: "モデルを変更", de: "Modell wählen")
    }
    public var computeHotSwapCancelAction: String {
        t(
            en: "Cancel Swap",
            zhHans: "取消切换",
            zhHant: "取消切換",
            ja: "切替をキャンセル",
            de: "Wechsel abbrechen"
        )
    }
    public var computeHotSwapCancelingLabel: String {
        t(
            en: "Canceling…",
            zhHans: "正在取消…",
            zhHant: "正在取消…",
            ja: "キャンセル中…",
            de: "Wird abgebrochen…"
        )
    }
    public var computeHotSwapStageDownloading: String {
        t(en: "Downloading", zhHans: "下载权重", zhHant: "下載權重", ja: "ダウンロード中", de: "Wird geladen")
    }
    public var computeHotSwapStageRestarting: String {
        t(en: "Loading VRAM", zhHans: "加载显存", zhHant: "載入顯存", ja: "VRAM 読み込み", de: "Lade in VRAM")
    }
    public var computeHotSwapStageHealthChecking: String {
        t(en: "Verifying", zhHans: "健康检查", zhHant: "健康檢查", ja: "応答検証中", de: "Prüfung")
    }
    public func computeHotSwapBannerDownloadingServing(downloadedGB: String?, totalGB: String?) -> String {
        if let downloadedGB, let totalGB {
            return t(
                en: "Downloading weights \(downloadedGB) / \(totalGB) GB · Current model still serving, dual channels stay connected",
                zhHans: "下载权重 \(downloadedGB) / \(totalGB) GB · 原模型仍在线服务，双通道保持连接",
                zhHant: "下載權重 \(downloadedGB) / \(totalGB) GB · 原模型仍在線服務，雙通道保持連線",
                ja: "重みをダウンロード中 \(downloadedGB) / \(totalGB) GB · 旧モデルは稼働継続・デュアルチャネル維持",
                de: "Lade Gewichte \(downloadedGB) / \(totalGB) GB · Aktuelles Modell läuft weiter, Kanäle bleiben offen"
            )
        }
        return t(
            en: "Downloading new weights · Current model still serving, dual channels stay connected",
            zhHans: "正在下载新模型权重 · 原模型仍在线服务，双通道保持连接",
            zhHant: "正在下載新模型權重 · 原模型仍在線服務，雙通道保持連線",
            ja: "新しいモデルをダウンロード中 · 旧モデルは稼働継続・デュアルチャネル維持",
            de: "Lade neue Gewichte · Aktuelles Modell läuft weiter, Kanäle bleiben offen"
        )
    }
    public var computeHotSwapBannerDownloadingDiskReclaim: String {
        t(
            en: "Disk space tight; paused previous model to free space · GPU safely preserved",
            zhHans: "磁盘空间紧张，已暂停原模型腾出空间 · GPU 安全保留",
            zhHant: "磁碟空間緊張，已暫停原模型騰出空間 · GPU 安全保留",
            ja: "ディスク容量確保のため旧モデルを一時停止しました · GPU は安全に保持中",
            de: "Speicherplatz knapp; vorheriges Modell pausiert · GPU bleibt sicher erhalten"
        )
    }
    public var computeHotSwapBannerRestartingServer: String {
        t(
            en: "Loading new model into GPU VRAM · Dual channels stay connected",
            zhHans: "正在将新模型加载至 GPU 显存 · 双通道保持连接",
            zhHant: "正在將新模型載入至 GPU 顯存 · 雙通道保持連線",
            ja: "新しいモデルを GPU VRAM に読み込み中 · デュアルチャネル維持",
            de: "Lade neues Modell in den GPU-VRAM · Beide Kanäle bleiben verbunden"
        )
    }
    public var computeHotSwapBannerHealthChecking: String {
        t(
            en: "Verifying new model response and syncing local coding tools…",
            zhHans: "正在验证新模型响应并同步本地工具…",
            zhHant: "正在驗證新模型回應並同步本機工具…",
            ja: "新モデルの応答を検証し、ローカル開発ツールを同期中…",
            de: "Prüfe Modellantwort und synchronisiere lokale Coding-Tools…"
        )
    }
    public func computeHotSwapBannerSucceeded(model: String) -> String {
        t(
            en: "Hot-swapped to \(model) · Dual channels & connected tools synced",
            zhHans: "已原地热切换至 \(model) · 双通道与已接入工具已自动同步",
            zhHant: "已原地熱切換至 \(model) · 雙通道與已接入工具已自動同步",
            ja: "\(model) へホットスワップ完了 · デュアルチャネルと連携ツールを自動同期しました",
            de: "Zu \(model) gewechselt · Kanäle & verbundene Tools automatisch synchronisiert"
        )
    }
    public var computeHotSwapGPUPreservedPill: String {
        t(
            en: "GPU Safely Preserved",
            zhHans: "GPU 仍安全保留",
            zhHant: "GPU 仍安全保留",
            ja: "GPU は安全に保持中",
            de: "GPU sicher erhalten"
        )
    }
    public var computeHotSwapFailedOldStillServingBody: String {
        t(
            en: "Your previous model is still serving uninterrupted with both channels intact.",
            zhHans: "原模型仍在运行，服务与双通道未中断。",
            zhHant: "原模型仍在執行，服務與雙通道未中斷。",
            ja: "元のモデルは稼働を継続しており、サービスとデュアルチャネルは中断していません。",
            de: "Das vorherige Modell läuft ohne Unterbrechung weiter; beide Kanäle sind aktiv."
        )
    }
    public var computeHotSwapFailedOldStoppedBody: String {
        t(
            en: "The new model failed to start, but your acquired GPU is still safely online.",
            zhHans: "新模型未能启动，但已抢到的 GPU 仍安全在线。",
            zhHant: "新模型未能啟動，但已搶到的 GPU 仍安全在線。",
            ja: "新しいモデルの起動に失敗しましたが、確保済みの GPU は安全にオンラインのままです。",
            de: "Das neue Modell konnte nicht starten, aber die GPU ist weiterhin sicher online."
        )
    }
    public var computeHotSwapRetryAction: String {
        t(en: "Retry Swap", zhHans: "重试切换", zhHant: "重試切換", ja: "切替を再試行", de: "Wechsel wiederholen")
    }
    public var computeHotSwapChooseOtherAction: String {
        t(en: "Choose Another", zhHans: "改选模型", zhHant: "改選模型", ja: "別のモデルを選択", de: "Anderes Modell")
    }
    public var computeHotSwapRestorePreviousAction: String {
        t(en: "Restore Previous Model", zhHans: "恢复原模型", zhHant: "恢復原模型", ja: "元のモデルを復元", de: "Vorheriges Modell wiederherstellen")
    }
    public var computeHotSwapPickSmallerAction: String {
        t(en: "Pick Smaller Model", zhHans: "换更小模型", zhHant: "換更小模型", ja: "小さいモデルに変更", de: "Kleineres Modell wählen")
    }
    public var computeHotSwapDismissFailureAction: String {
        t(en: "Dismiss", zhHans: "忽略", zhHant: "忽略", ja: "閉じる", de: "Ausblenden")
    }
    public func computeHotSwapFailureSummary(_ reason: ColabModelSwapMachine.FailureReason) -> String {
        switch reason {
        case .missingHFToken:
            return t(
                en: "Hugging Face Token required or unauthorized for this model",
                zhHans: "拉取目标模型需要有效的 Hugging Face Token 授权",
                zhHant: "拉取目標模型需要有效的 Hugging Face Token 授權",
                ja: "対象モデルの取得には有効な Hugging Face トークンが必要です",
                de: "Für dieses Modell ist ein gültiges Hugging-Face-Token erforderlich"
            )
        case .vramOverflow:
            return t(
                en: "Target model exceeds available GPU VRAM",
                zhHans: "目标模型超出当前 GPU 显存容量",
                zhHant: "目標模型超出目前 GPU 顯存容量",
                ja: "対象モデルが現在の GPU VRAM 容量を超えています",
                de: "Zielmodell überschreitet den verfügbaren GPU-VRAM"
            )
        case .downloadFailed:
            return t(
                en: "Model weight download interrupted or failed",
                zhHans: "模型权重下载失败或中断",
                zhHant: "模型權重下載失敗或中斷",
                ja: "モデルの重みダウンロードに失敗または中断しました",
                de: "Download der Modellgewichte fehlgeschlagen oder unterbrochen"
            )
        case .serverStartOrOOMFailed:
            return t(
                en: "New model failed to load into VRAM (possible OOM)",
                zhHans: "新模型加载失败（可能显存不足或启动异常）",
                zhHant: "新模型載入失敗（可能顯存不足或啟動異常）",
                ja: "新モデルの VRAM 読み込みに失敗しました（メモリ不足の可能性）",
                de: "Neues Modell konnte nicht geladen werden (möglicher VRAM-Engpass)"
            )
        case .healthCheckTimeout:
            return t(
                en: "New model server timed out during health verification",
                zhHans: "新模型启动后健康检查超时",
                zhHant: "新模型啟動後健康檢查逾時",
                ja: "新モデル起動後のヘルスチェックがタイムアウトしました",
                de: "Zeitüberschreitung bei der Funktionsprüfung des neuen Modells"
            )
        case .sessionLost404:
            return t(
                en: "Remote Colab GPU session was reclaimed (HTTP 404)",
                zhHans: "远端 Colab GPU 会话已被回收（HTTP 404）",
                zhHant: "遠端 Colab GPU 會話已被回收（HTTP 404）",
                ja: "リモート Colab GPU セッションが回収されました（HTTP 404）",
                de: "Remote-Colab-GPU-Sitzung wurde zurückgefordert (HTTP 404)"
            )
        case .canceledAfterOldStopped:
            return t(
                en: "Hot-swap canceled after previous model had paused",
                zhHans: "热切换已在原模型暂停后取消",
                zhHant: "熱切換已在原模型暫停後取消",
                ja: "旧モデルの停止後にホットスワップがキャンセルされました",
                de: "Wechsel abgebrochen, nachdem das vorherige Modell gestoppt wurde"
            )
        case .backendError:
            return t(
                en: "In-place model hot-swap encountered a backend error",
                zhHans: "原地热切换过程中云端执行异常",
                zhHant: "原地熱切換過程中雲端執行異常",
                ja: "モデルホットスワップ中にバックエンドエラーが発生しました",
                de: "Backend-Fehler beim Modellwechsel im laufenden Betrieb"
            )
        }
    }
}

// MARK: - Colab Toolchain Manager (install · update · repair · uninstall)

extension L10n {
    public var toolchainSheetTitle: String { t(en: "Colab Tools", zhHans: "Colab 工具", zhHant: "Colab 工具", ja: "Colab ツール", de: "Colab-Tools") }
    public var toolchainCheckingStatus: String { t(en: "Checking Colab tools…", zhHans: "正在检查 Colab 工具…", zhHant: "正在檢查 Colab 工具…", ja: "Colab ツールを確認しています…", de: "Colab-Tools werden geprüft …") }

    // Install page
    public var toolchainInstallTitle: String { t(en: "Install Colab Tools", zhHans: "安装 Colab 工具", zhHant: "安裝 Colab 工具", ja: "Colab ツールをインストール", de: "Colab-Tools installieren") }
    public var toolchainReinstallTitle: String { t(en: "Reinstall Colab Tools", zhHans: "重新安装 Colab 工具", zhHant: "重新安裝 Colab 工具", ja: "Colab ツールを再インストール", de: "Colab-Tools neu installieren") }
    public var toolchainInstallSubtitle: String { t(en: "Cloud Compute uses Google's official Colab command-line tool", zhHans: "云算力需要 Google 官方的 Colab 命令行工具", zhHant: "雲算力需要 Google 官方的 Colab 命令列工具", ja: "クラウド計算には Google 公式の Colab コマンドラインツールが必要です", de: "Cloud-Rechenleistung nutzt das offizielle Colab-Befehlszeilentool von Google") }
    public var toolchainFastReinstallNote: String { t(en: "An existing setup was found, so this will be quick (about 10–20 seconds).", zhHans: "检测到已有安装环境，重装很快（约 10–20 秒）。", zhHant: "偵測到已有安裝環境，重裝很快（約 10–20 秒）。", ja: "既存の環境が見つかったため、すぐに終わります（約 10〜20 秒）。", de: "Eine vorhandene Umgebung wurde gefunden – das geht schnell (ca. 10–20 Sekunden).") }
    public var toolchainReinstallKeepsSignInNote: String { t(en: "Your Google sign-in was kept, so you can start right after installing.", zhHans: "你的 Google 登录仍然保留，装好后即可直接使用。", zhHant: "你的 Google 登入仍然保留，裝好後即可直接使用。", ja: "Google のログインは保持されています。インストール後すぐに使えます。", de: "Ihre Google-Anmeldung wurde behalten – nach der Installation geht es direkt los.") }
    public var toolchainInstallReassurance: String { t(en: "Takes about 1–3 minutes. No password needed, and the Python that ships with macOS stays untouched.", zhHans: "大约需要 1–3 分钟。无需输入密码，也不会改动系统自带的 Python。", zhHant: "大約需要 1–3 分鐘。無需輸入密碼，也不會改動系統內建的 Python。", ja: "所要時間は約 1〜3 分です。パスワードは不要で、macOS 標準の Python は変更しません。", de: "Dauert etwa 1–3 Minuten. Kein Passwort nötig, das mit macOS gelieferte Python bleibt unverändert.") }
    public var toolchainInstallInTerminalAction: String { t(en: "Install in Terminal", zhHans: "在终端中安装", zhHant: "在終端機中安裝", ja: "ターミナルでインストール", de: "Im Terminal installieren") }
    public var toolchainManualInstallTitle: String { t(en: "Install it yourself", zhHans: "自己动手安装", zhHant: "自己動手安裝", ja: "自分でインストール", de: "Selbst installieren") }
    public var toolchainManualInstallHint: String { t(en: "Paste this single line into your own terminal, or point Himalaya at a colab file you already have.", zhHans: "把这一行命令粘贴到你自己的终端运行，或直接选择已有的 colab 文件。", zhHant: "把這一行指令貼到你自己的終端機執行，或直接選擇已有的 colab 檔案。", ja: "この 1 行をご自身のターミナルに貼り付けて実行するか、既存の colab ファイルを選択してください。", de: "Fügen Sie diese Zeile in Ihr eigenes Terminal ein oder wählen Sie eine vorhandene colab-Datei.") }
    public var toolchainCopyCommand: String { t(en: "Copy command", zhHans: "复制命令", zhHant: "複製指令", ja: "コマンドをコピー", de: "Befehl kopieren") }
    public var toolchainChooseExistingColab: String { t(en: "Choose Existing colab File…", zhHans: "选择已有 colab 文件…", zhHant: "選擇已有 colab 檔案…", ja: "既存の colab ファイルを選択…", de: "Vorhandene colab-Datei wählen …") }
    public var toolchainChooseColabPanelMessage: String { t(en: "Choose the colab command-line program", zhHans: "选择 colab 命令行程序", zhHant: "選擇 colab 命令列程式", ja: "colab コマンドラインプログラムを選択", de: "colab-Befehlszeilenprogramm auswählen") }
    public var toolchainChooseColabPanelPrompt: String { t(en: "Use This File", zhHans: "使用此文件", zhHant: "使用此檔案", ja: "このファイルを使用", de: "Diese Datei verwenden") }
    public var toolchainCustomPathInvalid: String { t(en: "That file can't be run as a program. Choose the colab executable itself.", zhHans: "所选文件无法作为程序运行，请选择 colab 程序本身。", zhHant: "所選檔案無法作為程式執行，請選擇 colab 程式本身。", ja: "選択したファイルは実行できません。colab 本体を選択してください。", de: "Diese Datei ist nicht ausführbar. Bitte wählen Sie das colab-Programm selbst.") }

    // Running page
    public func toolchainRunningTitle(_ op: ColabToolchainOperationKind) -> String {
        switch op {
        case .install, .reinstallAfterUninstall: t(en: "Installing Colab Tools…", zhHans: "正在安装 Colab 工具…", zhHant: "正在安裝 Colab 工具…", ja: "Colab ツールをインストール中…", de: "Colab-Tools werden installiert …")
        case .upgrade, .switchToCompatible: t(en: "Updating Colab Tools…", zhHans: "正在更新 Colab 工具…", zhHant: "正在更新 Colab 工具…", ja: "Colab ツールを更新中…", de: "Colab-Tools werden aktualisiert …")
        case .repair: t(en: "Repairing Colab Tools…", zhHans: "正在修复 Colab 工具…", zhHant: "正在修復 Colab 工具…", ja: "Colab ツールを修復中…", de: "Colab-Tools werden repariert …")
        case .uninstall: t(en: "Uninstalling Colab Tools…", zhHans: "正在卸载 Colab 工具…", zhHant: "正在解除安裝 Colab 工具…", ja: "Colab ツールをアンインストール中…", de: "Colab-Tools werden deinstalliert …")
        }
    }
    public var toolchainRunningSubtitle: String { t(en: "Follow along in the Terminal window that just opened", zhHans: "进度显示在刚打开的终端窗口中", zhHant: "進度顯示在剛開啟的終端機視窗中", ja: "開いたターミナルウィンドウで進行状況を確認できます", de: "Den Fortschritt sehen Sie im soeben geöffneten Terminalfenster") }
    public var toolchainRunningHint: String { t(en: "You can close this window; Himalaya keeps waiting in the background for up to 15 minutes.", zhHans: "可以关闭此窗口，Himalaya 会在后台继续等待（最长 15 分钟）。", zhHant: "可以關閉此視窗，Himalaya 會在背景繼續等待（最長 15 分鐘）。", ja: "このウィンドウは閉じても構いません。Himalaya はバックグラウンドで最大 15 分間待機します。", de: "Sie können dieses Fenster schließen; Himalaya wartet bis zu 15 Minuten im Hintergrund weiter.") }
    public var toolchainContinueInBackground: String { t(en: "Continue in Background", zhHans: "在后台继续", zhHant: "在背景繼續", ja: "バックグラウンドで続行", de: "Im Hintergrund fortsetzen") }
    public var toolchainStopWaitingAction: String { t(en: "Stop Waiting", zhHans: "取消等待", zhHant: "取消等待", ja: "待機をやめる", de: "Nicht mehr warten") }
    public var toolchainViewProgressAction: String { t(en: "View Progress", zhHans: "查看进度", zhHant: "查看進度", ja: "進行状況を表示", de: "Fortschritt anzeigen") }

    public func toolchainStepLabels(for op: ColabToolchainOperationKind) -> [String] {
        let verify = t(en: "Check that it runs", zhHans: "检查能否正常运行", zhHant: "檢查能否正常執行", ja: "正常に動作するか確認", de: "Funktion prüfen")
        switch op {
        case .install, .reinstallAfterUninstall:
            return [
                t(en: "Prepare the installer", zhHans: "准备安装工具", zhHant: "準備安裝工具", ja: "インストーラーを準備", de: "Installationshelfer vorbereiten"),
                t(en: "Download Colab tools and the Python they need", zhHans: "下载 Colab 工具及所需 Python", zhHant: "下載 Colab 工具及所需 Python", ja: "Colab ツールと必要な Python をダウンロード", de: "Colab-Tools und benötigtes Python laden"),
                verify,
            ]
        case .upgrade, .switchToCompatible:
            return [t(en: "Install the target version", zhHans: "安装目标版本", zhHant: "安裝目標版本", ja: "対象バージョンをインストール", de: "Zielversion installieren"), verify]
        case .repair:
            return [t(en: "Rebuild Colab tools", zhHans: "重建 Colab 工具", zhHant: "重建 Colab 工具", ja: "Colab ツールを再構築", de: "Colab-Tools neu aufbauen"), verify]
        case .uninstall:
            return [
                t(en: "Remove Colab tools", zhHans: "卸载 Colab 工具", zhHant: "解除安裝 Colab 工具", ja: "Colab ツールを削除", de: "Colab-Tools entfernen"),
                t(en: "Confirm removal", zhHans: "验证移除完成", zhHant: "驗證移除完成", ja: "削除を確認", de: "Entfernung bestätigen"),
            ]
        }
    }

    // Ready page
    public var toolchainReadyTitle: String { t(en: "Colab tools are ready", zhHans: "Colab 工具已就绪", zhHant: "Colab 工具已就緒", ja: "Colab ツールは準備完了です", de: "Colab-Tools sind bereit") }
    public func toolchainVersionLine(_ version: String) -> String { t(en: "Version \(version)", zhHans: "版本 \(version)", zhHant: "版本 \(version)", ja: "バージョン \(version)", de: "Version \(version)") }
    public var toolchainUnverifiedNote: String { t(en: "Newer than the version Himalaya has tested", zhHans: "比 Himalaya 验证过的版本更新", zhHant: "比 Himalaya 驗證過的版本更新", ja: "Himalaya の検証済みバージョンより新しい版です", de: "Neuer als die von Himalaya getestete Version") }
    public func toolchainSourceNote(_ source: ColabToolchainInstallSource) -> String {
        switch source {
        case .uvManaged: t(en: "(installed by Himalaya)", zhHans: "（由 Himalaya 安装）", zhHant: "（由 Himalaya 安裝）", ja: "（Himalaya がインストール）", de: "(von Himalaya installiert)")
        case .pipx: t(en: "(installed with pipx)", zhHans: "（通过 pipx 安装）", zhHant: "（透過 pipx 安裝）", ja: "（pipx でインストール）", de: "(mit pipx installiert)")
        case .customPath: t(en: "(chosen by you)", zhHans: "（你手动选择）", zhHant: "（你手動選擇）", ja: "（手動で選択）", de: "(von Ihnen gewählt)")
        case .externalManaged, .unknown: t(en: "(installed elsewhere)", zhHans: "（其他方式安装）", zhHant: "（其他方式安裝）", ja: "（別の方法でインストール）", de: "(anderweitig installiert)")
        }
    }
    public func toolchainLastChecked(_ time: String) -> String { t(en: "Last checked \(time)", zhHans: "上次检查 \(time)", zhHant: "上次檢查 \(time)", ja: "最終確認 \(time)", de: "Zuletzt geprüft \(time)") }
    public var toolchainRecheckAction: String { t(en: "Check Again", zhHans: "重新检查", zhHant: "重新檢查", ja: "再確認", de: "Erneut prüfen") }
    public var toolchainKeychainNeeded: String { t(en: "Keychain access needs your OK (click \u{201C}Always Allow\u{201D} in the system dialog).", zhHans: "需要允许访问钥匙串（请在系统弹窗中点击「始终允许」）。", zhHant: "需要允許存取鑰匙圈（請在系統彈窗中點選「永遠允許」）。", ja: "キーチェーンへのアクセス許可が必要です（システムダイアログで「常に許可」をクリック）。", de: "Schlüsselbund-Zugriff muss erlaubt werden (im Systemdialog \u{201E}Immer erlauben\u{201C} klicken).") }
    public var toolchainMoreTitle: String { t(en: "More", zhHans: "更多", zhHant: "更多", ja: "その他", de: "Mehr") }
    public var toolchainRepairReinstallAction: String { t(en: "Reinstall (Repair)", zhHans: "重新安装（修复）", zhHant: "重新安裝（修復）", ja: "再インストール（修復）", de: "Neu installieren (Reparatur)") }
    public var toolchainChooseOtherColab: String { t(en: "Choose colab in Another Location…", zhHans: "选择其他位置的 colab…", zhHant: "選擇其他位置的 colab…", ja: "別の場所の colab を選択…", de: "colab an anderem Ort wählen …") }
    public var toolchainRestoreAutoDiscovery: String { t(en: "Find Automatically Again", zhHans: "恢复自动查找", zhHant: "恢復自動尋找", ja: "自動検出に戻す", de: "Wieder automatisch suchen") }
    public var toolchainUninstallEllipsis: String { t(en: "Uninstall…", zhHans: "卸载…", zhHant: "解除安裝…", ja: "アンインストール…", de: "Deinstallieren …") }
    public var toolchainUnlinkEllipsis: String { t(en: "Unlink…", zhHans: "取消关联…", zhHant: "取消關聯…", ja: "関連付けを解除…", de: "Verknüpfung lösen …") }
    public var toolchainRevealInFinderEllipsis: String { t(en: "Show in Finder…", zhHans: "在访达中显示…", zhHant: "在 Finder 中顯示…", ja: "Finder で表示…", de: "Im Finder zeigen …") }
    public var toolchainUnlinkConfirmTitle: String { t(en: "Stop using this colab file?", zhHans: "不再使用这个 colab 文件？", zhHant: "不再使用這個 colab 檔案？", ja: "この colab ファイルの使用をやめますか？", de: "Diese colab-Datei nicht mehr verwenden?") }
    public var toolchainUnlinkConfirmMessage: String { t(en: "Himalaya will look for Colab tools automatically again. The file itself is not deleted.", zhHans: "Himalaya 会重新自动查找 Colab 工具，不会删除该文件。", zhHant: "Himalaya 會重新自動尋找 Colab 工具，不會刪除該檔案。", ja: "Himalaya は Colab ツールを再び自動検出します。ファイル自体は削除されません。", de: "Himalaya sucht wieder automatisch nach den Colab-Tools. Die Datei selbst wird nicht gelöscht.") }
    public var toolchainUnlinkConfirmAction: String { t(en: "Unlink", zhHans: "取消关联", zhHant: "取消關聯", ja: "関連付けを解除", de: "Verknüpfung lösen") }

    // Needs-action page
    public var toolchainUpdateAvailableTitle: String { t(en: "A compatible new version is available", zhHans: "有兼容的新版本可用", zhHant: "有相容的新版本可用", ja: "互換性のある新しいバージョンがあります", de: "Eine kompatible neue Version ist verfügbar") }
    public var toolchainUpdateKeepsSignIn: String { t(en: "Your Google sign-in stays. If the system then asks for keychain access, click \u{201C}Always Allow\u{201D}.", zhHans: "不会退出你的 Google 登录；完成后系统若询问访问钥匙串，请点「始终允许」。", zhHant: "不會登出你的 Google 帳號；完成後系統若詢問存取鑰匙圈，請點「永遠允許」。", ja: "Google のログインはそのままです。完了後にキーチェーンへのアクセスを求められたら「常に許可」をクリックしてください。", de: "Ihre Google-Anmeldung bleibt erhalten. Fragt das System danach nach Schlüsselbund-Zugriff, klicken Sie \u{201E}Immer erlauben\u{201C}.") }
    public var toolchainIncompatibleTitle: String { t(en: "This Colab tools version isn't compatible", zhHans: "当前 Colab 工具版本不兼容", zhHant: "目前 Colab 工具版本不相容", ja: "この Colab ツールのバージョンは互換性がありません", de: "Diese Colab-Tools-Version ist nicht kompatibel") }
    public var toolchainIncompatibleBody: String { t(en: "Switch back to the version Himalaya has tested; your Google sign-in stays.", zhHans: "切回 Himalaya 验证过的版本即可继续使用，不会退出 Google 登录。", zhHant: "切回 Himalaya 驗證過的版本即可繼續使用，不會登出 Google 帳號。", ja: "Himalaya で検証済みのバージョンに戻せば引き続き使えます。Google のログインはそのままです。", de: "Wechseln Sie zur von Himalaya getesteten Version zurück; Ihre Google-Anmeldung bleibt erhalten.") }
    public var toolchainMissingProxySupportTitle: String { t(en: "Colab tools can't use your proxy yet", zhHans: "Colab 工具暂时无法使用你的代理", zhHant: "Colab 工具暫時無法使用你的代理", ja: "Colab ツールがまだプロキシを利用できません", de: "Die Colab-Tools können Ihren Proxy noch nicht nutzen") }
    public var toolchainMissingProxySupportBody: String { t(en: "A small proxy component is missing. Repairing adds it in about a minute.", zhHans: "缺少一个代理连接组件，修复一下即可补齐（约 1 分钟）。", zhHant: "缺少一個代理連線元件，修復一下即可補齊（約 1 分鐘）。", ja: "プロキシ接続用の小さなコンポーネントが不足しています。修復すると約 1 分で追加されます。", de: "Eine kleine Proxy-Komponente fehlt. Eine Reparatur ergänzt sie in etwa einer Minute.") }
    public var toolchainBrokenTitle: String { t(en: "Colab tools need a repair", zhHans: "Colab 工具需要修复", zhHant: "Colab 工具需要修復", ja: "Colab ツールの修復が必要です", de: "Die Colab-Tools müssen repariert werden") }
    public var toolchainBrokenBody: String { t(en: "Their runtime environment is damaged. Repairing rebuilds it without touching your Google sign-in.", zhHans: "运行环境已损坏，修复会重建它，不影响你的 Google 登录。", zhHant: "執行環境已損壞，修復會重建它，不影響你的 Google 登入。", ja: "実行環境が破損しています。修復で再構築しますが、Google のログインには影響しません。", de: "Die Laufzeitumgebung ist beschädigt. Die Reparatur baut sie neu auf, ohne Ihre Google-Anmeldung zu berühren.") }
    public func toolchainActionTitle(_ op: ColabToolchainOperationKind) -> String {
        switch op {
        case .upgrade(let v): t(en: "Update to \(v)", zhHans: "更新到 \(v)", zhHant: "更新到 \(v)", ja: "\(v) に更新", de: "Auf \(v) aktualisieren")
        case .switchToCompatible(let v): t(en: "Switch Back to \(v)", zhHans: "切回兼容版本 \(v)", zhHant: "切回相容版本 \(v)", ja: "互換バージョン \(v) に戻す", de: "Zurück zu \(v)")
        case .repair: t(en: "Repair Colab Tools", zhHans: "修复 Colab 工具", zhHant: "修復 Colab 工具", ja: "Colab ツールを修復", de: "Colab-Tools reparieren")
        case .install, .reinstallAfterUninstall: toolchainInstallInTerminalAction
        case .uninstall: toolchainUninstallAction
        }
    }

    // Uninstall confirmation
    public var toolchainUninstallTitle: String { t(en: "Uninstall Colab Tools", zhHans: "卸载 Colab 工具", zhHant: "解除安裝 Colab 工具", ja: "Colab ツールをアンインストール", de: "Colab-Tools deinstallieren") }
    public var toolchainUninstallSubtitle: String { t(en: "Only Colab tools are removed; nothing else is deleted", zhHans: "只移除 Colab 工具，不会删除其他程序", zhHant: "只移除 Colab 工具，不會刪除其他程式", ja: "Colab ツールのみを削除し、他には影響しません", de: "Nur die Colab-Tools werden entfernt, sonst nichts") }
    public var toolchainUninstallL1Title: String { t(en: "Uninstall Colab tools only", zhHans: "仅卸载 Colab 工具", zhHant: "僅解除安裝 Colab 工具", ja: "Colab ツールのみアンインストール", de: "Nur die Colab-Tools deinstallieren") }
    public var toolchainUninstallL1Caption: String { t(en: "Keeps your Google sign-in, so reinstalling needs no new login", zhHans: "保留 Google 登录，重装不用再登", zhHant: "保留 Google 登入，重裝不用再登入", ja: "Google のログインを保持するため、再インストール後の再ログインは不要です", de: "Die Google-Anmeldung bleibt – nach einer Neuinstallation ist kein Login nötig") }
    public var toolchainUninstallL2Title: String { t(en: "Also remove Google sign-ins from this Mac", zhHans: "同时清除本机 Google 登录", zhHant: "同時清除本機 Google 登入", ja: "この Mac の Google ログインも削除", de: "Auch Google-Anmeldungen auf diesem Mac entfernen") }
    public var toolchainNoSignedInAccounts: String { t(en: "No Google account is signed in on this Mac", zhHans: "本机目前没有已登录的 Google 账号", zhHant: "本機目前沒有已登入的 Google 帳號", ja: "この Mac でログイン中の Google アカウントはありません", de: "Auf diesem Mac ist kein Google-Konto angemeldet") }
    public func toolchainAccountsAndMore(_ shown: String, remaining: Int) -> String { t(en: "\(shown) and \(remaining) more", zhHans: "\(shown) 等 \(remaining) 个", zhHant: "\(shown) 等 \(remaining) 個", ja: "\(shown) ほか \(remaining) 件", de: "\(shown) und \(remaining) weitere") }
    public var toolchainPurgingAccounts: String { t(en: "Removing Google sign-ins from this Mac…", zhHans: "正在清除本机 Google 登录…", zhHant: "正在清除本機 Google 登入…", ja: "この Mac の Google ログインを削除しています…", de: "Google-Anmeldungen werden von diesem Mac entfernt …") }
    public var toolchainAccountsAlreadyPurged: String { t(en: "Google sign-ins were removed. Uninstall again to finish.", zhHans: "本机 Google 登录已清除，再点一次卸载即可完成。", zhHant: "本機 Google 登入已清除，再點一次解除安裝即可完成。", ja: "Google のログインは削除されました。もう一度アンインストールすると完了します。", de: "Google-Anmeldungen wurden entfernt. Zum Abschluss erneut deinstallieren.") }
    public func toolchainPurgeErrorText(_ code: ColabToolchainFailureCode) -> String {
        switch code {
        case .timedOut: t(en: "Removing Google sign-ins took too long. Nothing was uninstalled; please try again.", zhHans: "清除 Google 登录超时，未执行卸载，请重试。", zhHant: "清除 Google 登入逾時，未執行解除安裝，請重試。", ja: "Google ログインの削除がタイムアウトしました。アンインストールは行っていません。再試行してください。", de: "Das Entfernen der Google-Anmeldungen dauerte zu lange. Es wurde nichts deinstalliert; bitte erneut versuchen.")
        case .cancelled: t(en: "Cancelled. Nothing was uninstalled.", zhHans: "已取消，未执行卸载。", zhHant: "已取消，未執行解除安裝。", ja: "キャンセルしました。アンインストールは行っていません。", de: "Abgebrochen. Es wurde nichts deinstalliert.")
        default: t(en: "Google sign-ins could not be removed. Nothing was uninstalled.", zhHans: "清除 Google 登录没有成功，未执行卸载。", zhHant: "清除 Google 登入沒有成功，未執行解除安裝。", ja: "Google ログインを削除できませんでした。アンインストールは行っていません。", de: "Die Google-Anmeldungen konnten nicht entfernt werden. Es wurde nichts deinstalliert.")
        }
    }
    public var toolchainUninstallAction: String { t(en: "Uninstall", zhHans: "卸载", zhHant: "解除安裝", ja: "アンインストール", de: "Deinstallieren") }
    public var toolchainUninstallAndSignOutAction: String { t(en: "Uninstall and Sign Out", zhHans: "卸载并清除登录", zhHant: "解除安裝並清除登入", ja: "アンインストールしてログアウト", de: "Deinstallieren und abmelden") }
    public var toolchainBackAction: String { t(en: "Back", zhHans: "返回", zhHant: "返回", ja: "戻る", de: "Zurück") }

    // Completed page
    public func toolchainCompletedTitle(_ op: ColabToolchainOperationKind) -> String {
        switch op {
        case .install, .reinstallAfterUninstall: t(en: "Colab tools are installed", zhHans: "Colab 工具已安装好", zhHant: "Colab 工具已安裝好", ja: "Colab ツールをインストールしました", de: "Colab-Tools sind installiert")
        case .upgrade(let v): t(en: "Updated to \(v)", zhHans: "已更新到 \(v)", zhHant: "已更新到 \(v)", ja: "\(v) に更新しました", de: "Auf \(v) aktualisiert")
        case .switchToCompatible(let v): t(en: "Switched back to \(v)", zhHans: "已切回兼容版本 \(v)", zhHant: "已切回相容版本 \(v)", ja: "互換バージョン \(v) に戻しました", de: "Zurück auf \(v) gewechselt")
        case .repair: t(en: "Colab tools are repaired", zhHans: "Colab 工具已修复", zhHant: "Colab 工具已修復", ja: "Colab ツールを修復しました", de: "Colab-Tools sind repariert")
        case .uninstall(false): t(en: "Colab tools uninstalled (Google sign-in kept)", zhHans: "已卸载 Colab 工具（Google 登录已保留）", zhHant: "已解除安裝 Colab 工具（Google 登入已保留）", ja: "Colab ツールをアンインストールしました（Google ログインは保持）", de: "Colab-Tools deinstalliert (Google-Anmeldung behalten)")
        case .uninstall(true): t(en: "Colab tools uninstalled and Google sign-ins removed", zhHans: "已卸载 Colab 工具并清除本机 Google 登录", zhHant: "已解除安裝 Colab 工具並清除本機 Google 登入", ja: "Colab ツールをアンインストールし、Google ログインを削除しました", de: "Colab-Tools deinstalliert und Google-Anmeldungen entfernt")
        }
    }
    public func toolchainCompletedToast(_ op: ColabToolchainOperationKind) -> String { toolchainCompletedTitle(op) }
    public var toolchainCompletedKeychainNeeded: String { t(en: "Installed, but keychain access needs your OK (choose \u{201C}Always Allow\u{201D}).", zhHans: "已安装完成，但需要允许访问钥匙串（请选「始终允许」）。", zhHant: "已安裝完成，但需要允許存取鑰匙圈（請選「永遠允許」）。", ja: "インストールは完了しましたが、キーチェーンへのアクセス許可が必要です（「常に許可」を選択）。", de: "Installiert – der Schlüsselbund-Zugriff muss noch erlaubt werden (\u{201E}Immer erlauben\u{201C} wählen).") }
    public func toolchainRecoveredSignIn(_ email: String) -> String { t(en: "Your previous Google sign-in (\(email)) is back. No need to sign in again.", zhHans: "已找回你之前的 Google 登录（\(email)），无需重新登录。", zhHant: "已找回你之前的 Google 登入（\(email)），無需重新登入。", ja: "以前の Google ログイン（\(email)）を復元しました。再ログインは不要です。", de: "Ihre frühere Google-Anmeldung (\(email)) ist wieder da – keine erneute Anmeldung nötig.") }
    public var toolchainNextSignInHint: String { t(en: "One last step: sign in with your Google account to start a machine.", zhHans: "最后一步：登录 Google 账号即可开机。", zhHant: "最後一步：登入 Google 帳號即可開機。", ja: "最後に Google アカウントでログインすると起動できます。", de: "Letzter Schritt: Mit Ihrem Google-Konto anmelden, dann kann es losgehen.") }
    public var toolchainNextSignInAction: String { t(en: "Next: Sign In to Google", zhHans: "下一步：登录 Google", zhHant: "下一步：登入 Google", ja: "次へ：Google にログイン", de: "Weiter: Bei Google anmelden") }
    public var toolchainDoneAction: String { t(en: "Done", zhHans: "完成", zhHant: "完成", ja: "完了", de: "Fertig") }
    public var toolchainReinstallEllipsis: String { t(en: "Reinstall…", zhHans: "重新安装…", zhHant: "重新安裝…", ja: "再インストール…", de: "Neu installieren …") }
    public var toolchainUVCleanupHint: String { t(en: "The helper Himalaya set up for installing is still on this Mac. If you no longer need it, copy the cleanup command and run it in Terminal.", zhHans: "Himalaya 当初为安装准备的辅助工具仍保留在本机；如不再需要，可复制清理命令到终端手动运行。", zhHant: "Himalaya 當初為安裝準備的輔助工具仍保留在本機；如不再需要，可複製清理指令到終端機手動執行。", ja: "Himalaya がインストール用に用意した補助ツールはこの Mac に残っています。不要な場合はクリーンアップコマンドをコピーしてターミナルで実行してください。", de: "Das von Himalaya eingerichtete Installationswerkzeug ist noch auf diesem Mac. Wenn Sie es nicht mehr brauchen, kopieren Sie den Bereinigungsbefehl und führen Sie ihn im Terminal aus.") }
    public var toolchainCopyCleanupCommand: String { t(en: "Copy cleanup command", zhHans: "复制清理命令", zhHant: "複製清理指令", ja: "クリーンアップコマンドをコピー", de: "Bereinigungsbefehl kopieren") }

    // Failed page
    public func toolchainFailedTitle(_ op: ColabToolchainOperationKind) -> String {
        switch op {
        case .install, .reinstallAfterUninstall: t(en: "Installation didn't finish", zhHans: "安装没有完成", zhHant: "安裝沒有完成", ja: "インストールが完了しませんでした", de: "Installation nicht abgeschlossen")
        case .upgrade, .switchToCompatible: t(en: "Update didn't finish", zhHans: "更新没有完成", zhHant: "更新沒有完成", ja: "更新が完了しませんでした", de: "Aktualisierung nicht abgeschlossen")
        case .repair: t(en: "Repair didn't finish", zhHans: "修复没有完成", zhHant: "修復沒有完成", ja: "修復が完了しませんでした", de: "Reparatur nicht abgeschlossen")
        case .uninstall: t(en: "Uninstall didn't finish", zhHans: "卸载没有完成", zhHant: "解除安裝沒有完成", ja: "アンインストールが完了しませんでした", de: "Deinstallation nicht abgeschlossen")
        }
    }
    public func toolchainFailureMessage(_ code: ColabToolchainFailureCode) -> String {
        switch code {
        case .networkUnreachable: t(en: "Couldn't reach the download servers. Check your network or proxy settings.", zhHans: "无法连接下载服务器，请检查网络或代理设置。", zhHant: "無法連線下載伺服器，請檢查網路或代理設定。", ja: "ダウンロードサーバーに接続できません。ネットワークまたはプロキシ設定を確認してください。", de: "Die Download-Server sind nicht erreichbar. Bitte Netzwerk- oder Proxy-Einstellungen prüfen.")
        case .proxyAuthOrRefused: t(en: "The proxy refused the connection. Make sure your proxy app is running.", zhHans: "代理拒绝了连接，请确认代理软件正在运行。", zhHant: "代理拒絕了連線，請確認代理軟體正在執行。", ja: "プロキシが接続を拒否しました。プロキシアプリが起動しているか確認してください。", de: "Der Proxy hat die Verbindung abgelehnt. Läuft Ihre Proxy-App?")
        case .uvInstallFailed: t(en: "The installer couldn't be prepared.", zhHans: "安装工具准备失败。", zhHant: "安裝工具準備失敗。", ja: "インストーラーを準備できませんでした。", de: "Der Installationshelfer konnte nicht vorbereitet werden.")
        case .uvVersionTooOld: t(en: "The installer already on this Mac is too old. Update it and try again.", zhHans: "本机已有的安装工具版本过旧，请更新后重试。", zhHant: "本機已有的安裝工具版本過舊，請更新後重試。", ja: "この Mac にあるインストーラーが古すぎます。更新してから再試行してください。", de: "Der vorhandene Installationshelfer ist zu alt. Bitte aktualisieren und erneut versuchen.")
        case .cliInstallFailed: t(en: "Colab tools couldn't be downloaded or installed.", zhHans: "Colab 工具下载或安装失败。", zhHant: "Colab 工具下載或安裝失敗。", ja: "Colab ツールをダウンロードまたはインストールできませんでした。", de: "Die Colab-Tools konnten nicht geladen oder installiert werden.")
        case .uninstallFailed: t(en: "Colab tools couldn't be removed.", zhHans: "Colab 工具没能移除。", zhHant: "Colab 工具沒能移除。", ja: "Colab ツールを削除できませんでした。", de: "Die Colab-Tools konnten nicht entfernt werden.")
        case .verificationFailed: t(en: "The terminal finished, but Colab tools didn't pass the check afterwards.", zhHans: "终端已执行完毕，但之后检查时 Colab 工具未能正常运行。", zhHant: "終端機已執行完畢，但之後檢查時 Colab 工具未能正常執行。", ja: "ターミナルの処理は終わりましたが、その後の確認で Colab ツールが正常に動作しませんでした。", de: "Das Terminal ist fertig, aber die Colab-Tools haben die anschließende Prüfung nicht bestanden.")
        case .keychainAccessRequired: t(en: "Keychain access must be allowed before continuing.", zhHans: "需要先允许访问钥匙串才能继续。", zhHant: "需要先允許存取鑰匙圈才能繼續。", ja: "続行するにはキーチェーンへのアクセスを許可してください。", de: "Der Schlüsselbund-Zugriff muss erst erlaubt werden.")
        case .accountPurgeFailed: t(en: "Google sign-ins on this Mac couldn't be removed.", zhHans: "清除本机 Google 登录没有成功。", zhHant: "清除本機 Google 登入沒有成功。", ja: "この Mac の Google ログインを削除できませんでした。", de: "Die Google-Anmeldungen auf diesem Mac konnten nicht entfernt werden.")
        case .terminalLaunchFailed: t(en: "The Terminal window couldn't be opened.", zhHans: "无法打开终端窗口。", zhHant: "無法開啟終端機視窗。", ja: "ターミナルウィンドウを開けませんでした。", de: "Das Terminalfenster konnte nicht geöffnet werden.")
        case .timedOut: t(en: "Still not done after 15 minutes, so Himalaya stopped waiting.", zhHans: "等待超过 15 分钟仍未完成，已停止等待。", zhHant: "等待超過 15 分鐘仍未完成，已停止等待。", ja: "15 分経っても完了しなかったため、待機を終了しました。", de: "Nach 15 Minuten noch nicht fertig – Himalaya wartet nicht mehr.")
        case .cancelled: toolchainStoppedWaitingTitle
        }
    }
    public func toolchainLogPathDetail(_ path: String) -> String { t(en: "Log: \(path)", zhHans: "日志：\(path)", zhHant: "日誌：\(path)", ja: "ログ：\(path)", de: "Protokoll: \(path)") }
    public var toolchainOpenLog: String { t(en: "Open Log", zhHans: "打开日志", zhHant: "開啟日誌", ja: "ログを開く", de: "Protokoll öffnen") }
    public var toolchainChangeProxyAction: String { t(en: "Change Proxy", zhHans: "更改代理", zhHant: "更改代理", ja: "プロキシを変更", de: "Proxy ändern") }
    public var toolchainStoppedWaitingTitle: String { t(en: "Stopped waiting", zhHans: "已停止等待", zhHant: "已停止等待", ja: "待機を終了しました", de: "Warten beendet") }
    public var toolchainStoppedWaitingBody: String { t(en: "If the Terminal window is still working, click \u{201C}Check Again\u{201D} once it's done.", zhHans: "如果终端里的操作仍在进行，完成后点「重新检查」即可。", zhHant: "如果終端機裡的操作仍在進行，完成後點「重新檢查」即可。", ja: "ターミナルでの処理が続いている場合は、完了後に「再確認」をクリックしてください。", de: "Arbeitet das Terminal noch, klicken Sie danach auf \u{201E}Erneut prüfen\u{201C}.") }

    // Mutation gate hints (gentle; never offer a force-stop)
    public func toolchainBlockReasonText(_ reason: ComputeToolchainMutationBlockReason) -> String {
        switch reason {
        case .sniperActive: t(en: "Auto-retry is grabbing a GPU. Stop it first, then try again.", zhHans: "自动抢卡进行中，请先停止后再操作。", zhHant: "自動搶卡進行中，請先停止後再操作。", ja: "自動リトライで GPU を確保中です。停止してから操作してください。", de: "Die automatische GPU-Suche läuft. Bitte zuerst stoppen.")
        case .modelSwapBusy: t(en: "A model switch is in progress. Try again when it's done.", zhHans: "正在切换模型，请稍候再操作。", zhHant: "正在切換模型，請稍候再操作。", ja: "モデルを切り替え中です。完了後に操作してください。", de: "Ein Modellwechsel läuft. Bitte danach erneut versuchen.")
        case .oauthActive: t(en: "Google sign-in is in progress. Finish or cancel it first.", zhHans: "正在登录 Google，请先完成或取消登录。", zhHant: "正在登入 Google，請先完成或取消登入。", ja: "Google にログイン中です。完了またはキャンセルしてから操作してください。", de: "Die Google-Anmeldung läuft. Bitte zuerst abschließen oder abbrechen.")
        case .driveConsentActive: t(en: "Google Drive is being connected. Try again in a moment.", zhHans: "正在连接 Google Drive，请稍候再操作。", zhHant: "正在連線 Google Drive，請稍候再操作。", ja: "Google ドライブに接続中です。しばらくしてから操作してください。", de: "Google Drive wird verbunden. Bitte gleich erneut versuchen.")
        case .pipelineActive: t(en: "A cloud machine is running. Stop it first, then try again.", zhHans: "云端机器正在运行，请先停止后再操作。", zhHant: "雲端機器正在執行，請先停止後再操作。", ja: "クラウドマシンが稼働中です。停止してから操作してください。", de: "Eine Cloud-Maschine läuft. Bitte zuerst stoppen.")
        case .sessionLostUninstallForbidden: t(en: "The last cloud machine lost contact. Resolve it on the stage before uninstalling.", zhHans: "上一台云端机器失去联系，请先在主页处理后再卸载。", zhHant: "上一台雲端機器失去聯繫，請先在主頁處理後再解除安裝。", ja: "前回のクラウドマシンとの接続が切れています。アンインストールの前にメイン画面で対処してください。", de: "Die letzte Cloud-Maschine ist nicht erreichbar. Bitte vor dem Deinstallieren auf der Hauptseite klären.")
        }
    }

    // Network route strip
    public var toolchainRouteUnconfigured: String { t(en: "Download network not set up yet", zhHans: "还没设置下载网络", zhHant: "還沒設定下載網路", ja: "ダウンロード用のネットワークが未設定です", de: "Download-Netzwerk noch nicht eingerichtet") }
    public var toolchainRouteChecking: String { t(en: "Checking the network…", zhHans: "正在检查网络…", zhHant: "正在檢查網路…", ja: "ネットワークを確認しています…", de: "Netzwerk wird geprüft …") }
    public func toolchainRouteProxyReady(_ endpoint: String) -> String { t(en: "Downloading through proxy \(endpoint)", zhHans: "通过代理 \(endpoint) 下载", zhHant: "透過代理 \(endpoint) 下載", ja: "プロキシ \(endpoint) 経由でダウンロード", de: "Download über Proxy \(endpoint)") }
    public func toolchainRouteProxyUnreachable(_ endpoint: String) -> String { t(en: "Proxy \(endpoint) isn't responding", zhHans: "代理 \(endpoint) 没有响应", zhHant: "代理 \(endpoint) 沒有回應", ja: "プロキシ \(endpoint) が応答しません", de: "Proxy \(endpoint) antwortet nicht") }
    public func toolchainRouteSocks5Only(_ endpoint: String) -> String { t(en: "Proxy \(endpoint) only offers a SOCKS5 port", zhHans: "代理 \(endpoint) 只提供 SOCKS5 端口", zhHant: "代理 \(endpoint) 只提供 SOCKS5 連接埠", ja: "プロキシ \(endpoint) は SOCKS5 ポートのみです", de: "Proxy \(endpoint) bietet nur einen SOCKS5-Port") }
    public var toolchainRouteSocks5OnlyDetail: String { t(en: "Turning on an HTTP or mixed port in your proxy app makes downloads more reliable.", zhHans: "建议在代理软件中开启 HTTP 或混合端口，下载更稳定。", zhHant: "建議在代理軟體中開啟 HTTP 或混合連接埠，下載更穩定。", ja: "プロキシアプリで HTTP または混合ポートを有効にすると、ダウンロードが安定します。", de: "Ein HTTP- oder Mixed-Port in Ihrer Proxy-App macht Downloads zuverlässiger.") }
    public var toolchainRouteDirectReady: String { t(en: "Downloading directly (system network)", zhHans: "直连下载（系统网络）", zhHant: "直連下載（系統網路）", ja: "直接ダウンロード（システムのネットワーク）", de: "Direkter Download (Systemnetzwerk)") }
    public var toolchainRouteDirectBlocked: String { t(en: "The download servers can't be reached directly", zhHans: "直连无法访问下载服务器", zhHant: "直連無法存取下載伺服器", ja: "ダウンロードサーバーに直接接続できません", de: "Die Download-Server sind direkt nicht erreichbar") }
    public var toolchainRouteMirrorToggle: String { t(en: "Use third-party mirrors in mainland China instead", zhHans: "改用第三方国内镜像下载", zhHant: "改用第三方中國大陸鏡像下載", ja: "代わりに中国本土のサードパーティミラーを使用", de: "Stattdessen Drittanbieter-Spiegel in Festlandchina nutzen") }
    public var toolchainRouteMirrorDetail: String { t(en: "Mirrors are run by third parties (Tsinghua University, Nanjing University) and are only used after you tick this box.", zhHans: "镜像由清华大学、南京大学等第三方维护，勾选后才会使用。", zhHant: "鏡像由清華大學、南京大學等第三方維護，勾選後才會使用。", ja: "ミラーは清華大学・南京大学などの第三者が運営しており、チェックを入れた場合のみ使用します。", de: "Die Spiegel werden von Dritten betrieben (Tsinghua-Universität, Universität Nanjing) und nur nach Ihrer Bestätigung genutzt.") }
    public var toolchainRouteAutoDetect: String { t(en: "Find Proxy Automatically", zhHans: "自动查找代理", zhHant: "自動尋找代理", ja: "プロキシを自動検出", de: "Proxy automatisch finden") }
    public var toolchainRouteImportSystem: String { t(en: "Import System Proxy", zhHans: "导入系统代理", zhHant: "匯入系統代理", ja: "システムプロキシを取り込む", de: "Systemproxy übernehmen") }
    public var toolchainRouteOpenSettings: String { t(en: "Open Proxy Settings…", zhHans: "打开代理设置…", zhHant: "開啟代理設定…", ja: "プロキシ設定を開く…", de: "Proxy-Einstellungen öffnen …") }
    public var toolchainRouteTryDirect: String { t(en: "Try Direct Connection", zhHans: "尝试直连", zhHant: "嘗試直連", ja: "直接接続を試す", de: "Direktverbindung versuchen") }
    public var toolchainRouteRecheck: String { t(en: "Check Again", zhHans: "重新检测", zhHant: "重新偵測", ja: "再確認", de: "Erneut prüfen") }
    public var toolchainRouteChange: String { t(en: "Change", zhHans: "更改", zhHant: "更改", ja: "変更", de: "Ändern") }
    public var toolchainPickProxyCandidate: String { t(en: "Several local proxies were found", zhHans: "找到多个本机代理", zhHant: "找到多個本機代理", ja: "複数のローカルプロキシが見つかりました", de: "Mehrere lokale Proxys gefunden") }
    public var toolchainChooseAction: String { t(en: "Choose", zhHans: "选择", zhHant: "選擇", ja: "選択", de: "Auswählen") }

    // Stage & config center entry points
    public var toolchainStageFirstRunHint: String { t(en: "One more step: install Colab tools (about 2 minutes)", zhHans: "还差一步：安装 Colab 工具（约 2 分钟）", zhHant: "還差一步：安裝 Colab 工具（約 2 分鐘）", ja: "あと一歩：Colab ツールをインストール（約 2 分）", de: "Noch ein Schritt: Colab-Tools installieren (ca. 2 Minuten)") }
    public var toolchainStagePreparing: String { t(en: "Colab tools are being set up; you can start once that's done", zhHans: "Colab 工具正在准备中，完成后即可开机", zhHant: "Colab 工具正在準備中，完成後即可開機", ja: "Colab ツールを準備中です。完了後に起動できます", de: "Die Colab-Tools werden eingerichtet – danach kann es losgehen") }
    public func toolchainStageProgress(_ op: ColabToolchainOperationKind, step: Int, total: Int) -> String {
        let title = toolchainRunningTitle(op).trimmingCharacters(in: CharacterSet(charactersIn: "…. "))
        return t(en: "\(title) · step \(step) of \(total)", zhHans: "\(title) · 第 \(step)/\(total) 步", zhHant: "\(title) · 第 \(step)/\(total) 步", ja: "\(title) · ステップ \(step)/\(total)", de: "\(title) · Schritt \(step) von \(total)")
    }
    public var toolchainInstallEllipsisAction: String { t(en: "Install Colab Tools…", zhHans: "安装 Colab 工具…", zhHant: "安裝 Colab 工具…", ja: "Colab ツールをインストール…", de: "Colab-Tools installieren …") }
    public var toolchainFixAction: String { t(en: "Fix…", zhHans: "去处理…", zhHant: "去處理…", ja: "対処する…", de: "Beheben …") }
    public var toolchainInstallShortAction: String { t(en: "Install…", zhHans: "安装…", zhHant: "安裝…", ja: "インストール…", de: "Installieren …") }
    public var toolchainRepairShortAction: String { t(en: "Repair…", zhHans: "修复…", zhHant: "修復…", ja: "修復…", de: "Reparieren …") }
    public var toolchainUpdateShortAction: String { t(en: "Update…", zhHans: "更新…", zhHant: "更新…", ja: "更新…", de: "Aktualisieren …") }
    public var toolchainManageShortAction: String { t(en: "Manage…", zhHans: "管理…", zhHant: "管理…", ja: "管理…", de: "Verwalten …") }
    public var toolchainUpdateBadge: String { t(en: "Update available", zhHans: "可更新", zhHant: "可更新", ja: "更新あり", de: "Update verfügbar") }
}

// MARK: - Never Idle Shutdown & Unlimited Max Run

extension L10n {
    public var computeTokenIdleNever: String {
        t(en: "Never auto-stop", zhHans: "不自动关闭", zhHant: "不自動關閉", ja: "自動終了しない", de: "Nie automatisch stoppen")
    }
    public var computeSentenceIdleNeverMid: String {
        t(en: ", and on manual stop", zhHans: "，手动停止时", zhHant: "，手動停止時", ja: "、手動停止時に", de: ", beim manuellen Stopp")
    }
    public var computeIdleNeverOption: String {
        t(en: "Never (keep running)", zhHans: "不关闭（永久保留）", zhHant: "不關閉（永久保留）", ja: "終了しない（常時維持）", de: "Nie (dauerhaft behalten)")
    }
    public func computeIdleNeverMaxRunWarning(_ durationText: String) -> String {
        t(
            en: "Max run protection is currently \(durationText)",
            zhHans: "当前最长运行保护为 \(durationText)",
            zhHant: "目前最長執行保護為 \(durationText)",
            ja: "現在の最大稼働保護は \(durationText) です",
            de: "Max. Laufzeitschutz ist aktuell \(durationText)"
        )
    }
    public var computeSetMaxRunUnlimitedAction: String {
        t(en: "Set Unlimited", zhHans: "设为不限", zhHant: "設為不限", ja: "無制限にする", de: "Auf unbegrenzt")
    }
    public var computeIdleNeverUnlimitedNote: String {
        t(
            en: "Himalaya won't shut down automatically (Colab's own session cap still applies; stop manually when done).",
            zhHans: "Himalaya 不会自动关机（仍受 Colab 自身会话上限限制，需手动停止）。",
            zhHant: "Himalaya 不會自動關機（仍受 Colab 自身工作階段上限限制，需手動停止）。",
            ja: "Himalaya は自動停止しません（Colab 自体の上限は適用されます。終了時は手動で停止してください）。",
            de: "Himalaya schaltet nicht automatisch ab (Colabs eigenes Sitzungslimit gilt weiterhin; bei Bedarf manuell stoppen)."
        )
    }
    public var computeGuardUnlimitedShort: String {
        t(en: "Unlimited", zhHans: "不限", zhHant: "不限", ja: "無制限", de: "Unbegrenzt")
    }
    public var computeGuardNeverShort: String {
        t(en: "Off", zhHans: "不关闭", zhHant: "不關閉", ja: "オフ", de: "Aus")
    }
}

// MARK: - Mode A Cross-Machine Shuttle, Runtime Telemetry & Extra llama-server Args

extension L10n {
    public var menuBarComputeShuttleKeepalive: String {
        t(en: "Shuttle · Keepalive", zhHans: "穿梭挂起 · 保活", zhHant: "穿梭掛起 · 保活", ja: "シャトル待機 · 維持", de: "Shuttle · Aktiv")
    }
    public var menuBarComputeShuttleOffline: String {
        t(en: "Shuttle · Offline", zhHans: "穿梭挂起 · 离线", zhHant: "穿梭掛起 · 離線", ja: "シャトル待機 · オフライン", de: "Shuttle · Offline")
    }
    public func menuBarComputeHandedOff(device: String) -> String {
        t(en: "Handed off · \(device)", zhHans: "已转交 · \(device)", zhHant: "已轉交 · \(device)", ja: "引き継ぎ済み · \(device)", de: "Übergeben · \(device)")
    }
    public var computeShuttleOtherMacFallback: String {
        t(en: "another Mac", zhHans: "另一台 Mac", zhHant: "另一台 Mac", ja: "別の Mac", de: "einem anderen Mac")
    }
    public var computeTruthShuttleKeepalive: String {
        t(en: "Shuttle parked · Keepalive", zhHans: "穿梭挂起 · 纯保活", zhHant: "穿梭掛起 · 純保活", ja: "シャトル待機 · 維持中", de: "Shuttle geparkt · Aktiv")
    }
    public var computeTruthShuttleOffline: String {
        t(en: "Shuttle parked · Offline grace", zhHans: "穿梭挂起 · 离线宽限", zhHant: "穿梭掛起 · 離線寬限", ja: "シャトル待機 · オフライン猶予", de: "Shuttle geparkt · Offline")
    }
    public func computeTruthHandedOff(device: String) -> String {
        t(en: "Controlled by \(device)", zhHans: "已由 \(device) 接管", zhHant: "已由 \(device) 接管", ja: "\(device) が制御中", de: "Gesteuert von \(device)")
    }
    public var computeShuttleMenuTitle: String {
        t(en: "Shuttle", zhHans: "穿梭挂起", zhHant: "穿梭掛起", ja: "シャトル", de: "Shuttle")
    }
    public var computeShuttleMenuHelp: String {
        t(
            en: "Park this Mac without releasing the remote GPU so another Mac can take over seamlessly.",
            zhHans: "挂起本机连接而不释放云端 GPU，方便另一台 Mac 无缝接管。",
            zhHant: "掛起本機連線而不釋放雲端 GPU，方便另一台 Mac 無縫接管。",
            ja: "クラウド GPU を解放せずこの Mac を待機させ、別の Mac でシームレスに引き継ぎます。",
            de: "Diesen Mac parken, ohne die Remote-GPU freizugeben – nahtlose Übernahme auf einem anderen Mac."
        )
    }
    public var computeShuttleParkKeepaliveAction: String {
        t(en: "Park for Shuttle · Keepalive", zhHans: "挂起待穿梭 · 纯保活", zhHant: "掛起待穿梭 · 純保活", ja: "シャトル待機 · 維持のみ", de: "Für Shuttle parken · Aktiv")
    }
    public var computeShuttleParkOfflineAction: String {
        t(en: "Park Offline · 2h Grace", zhHans: "离线优雅挂起 · 2h 宽限", zhHant: "離線優雅掛起 · 2h 寬限", ja: "オフライン待機 · 2時間猶予", de: "Offline parken · 2 Std. Frist")
    }
    public var computeShuttlePullBackAction: String {
        t(en: "Pull Back to This Mac", zhHans: "穿梭拉回本机", zhHant: "穿梭拉回本機", ja: "この Mac に引き戻す", de: "Auf diesen Mac zurückholen")
    }
    public var computeShuttlePullBackHelp: String {
        t(
            en: "Claim ownership and reconnect this Mac to the running remote GPU.",
            zhHans: "重新接管归属并将本机连接回运行中的云端 GPU。",
            zhHant: "重新接管歸屬並將本機連回執行中的雲端 GPU。",
            ja: "所有権を取得して稼働中のクラウド GPU にこの Mac を再接続します。",
            de: "Eigentum übernehmen und diesen Mac wieder mit der laufenden Remote-GPU verbinden."
        )
    }
    public var computeShuttleSwitchOfflineAction: String {
        t(en: "Switch to Offline Grace", zhHans: "切为离线宽限", zhHant: "切為離線寬限", ja: "オフライン猶予へ切替", de: "Zu Offline-Frist wechseln")
    }
    public var computeShuttleSwitchKeepaliveAction: String {
        t(en: "Switch to Keepalive", zhHans: "切为纯保活", zhHant: "切為純保活", ja: "維持モードへ切替", de: "Zu Aktiv-Halten wechseln")
    }
    public var computeShuttleParkedKeepaliveTitle: String {
        t(en: "Parked for Shuttle · Keepalive Active", zhHans: "已挂起待穿梭 · 保活心跳运行中", zhHant: "已掛起待穿梭 · 保活心跳執行中", ja: "シャトル待機中 · キープアライブ有効", de: "Für Shuttle geparkt · Keepalive aktiv")
    }
    public var computeShuttleParkedKeepaliveBody: String {
        t(
            en: "Local SSH and cost guards are suspended while lightweight heartbeats keep the remote GPU alive. When another Mac takes over, this Mac yields automatically.",
            zhHans: "本地 SSH 与自动停机守卫已暂停，轻量心跳正在维持云端 GPU 存活；另一台 Mac 接管后本机将自动退让。",
            zhHant: "本機 SSH 與自動停機守衛已暫停，輕量心跳正在維持雲端 GPU 存活；另一台 Mac 接管後本機將自動退讓。",
            ja: "ローカル SSH と自動停止ガードを停止し、軽量ハートビートで GPU を維持しています。別の Mac が引き継ぐと自動で譲ります。",
            de: "Lokales SSH und Schutzregeln sind pausiert; leichte Heartbeats halten die GPU aktiv. Übernimmt ein anderer Mac, gibt dieser Mac automatisch nach."
        )
    }
    public var computeShuttleParkedOfflineTitle: String {
        t(en: "Parked Offline · 2h Handoff Grace", zhHans: "已离线优雅挂起 · 2 小时交接宽限", zhHant: "已離線優雅掛起 · 2 小時交接寬限", ja: "オフライン待機中 · 2 時間引き継ぎ猶予", de: "Offline geparkt · 2 Std. Übergabefrist")
    }
    public var computeShuttleParkedOfflineBody: String {
        t(
            en: "Local SSH, keepalive timers, and sleep prevention are off. You can close this Mac and pull the GPU onto another Mac within the 2-hour grace window.",
            zhHans: "本地 SSH、心跳与防休眠均已释放。现在可安全合盖休眠，2 小时宽限内随时在另一台 Mac 接管此 GPU。",
            zhHant: "本機 SSH、心跳與防休眠均已釋放。現在可安全闔蓋休眠，2 小時寬限內隨時在另一台 Mac 接管此 GPU。",
            ja: "ローカル SSH・ハートビート・スリープ防止を解除しました。Mac を閉じても 2 時間以内なら別の Mac で引き継げます。",
            de: "Lokales SSH, Heartbeat und Ruhezustandssperre sind deaktiviert. Sie können diesen Mac schließen und die GPU innerhalb von 2 Stunden übernehmen."
        )
    }
    public func computeShuttleHandedOffTitle(device: String) -> String {
        t(en: "Handed Off to \(device)", zhHans: "已由 \(device) 接管运行", zhHant: "已由 \(device) 接管執行", ja: "\(device) に引き継ぎ済み", de: "An \(device) übergeben")
    }
    public var computeShuttleHandedOffBody: String {
        t(
            en: "This Mac will not reconnect SSH or trigger automatic shutdowns while another device controls the GPU. Pull it back anytime when you're ready.",
            zhHans: "云端 GPU 现由其他设备主控，本机已停止重连与自动停机保护，不会干扰远端运行；需要时可一键拉回本机。",
            zhHant: "雲端 GPU 現由其他裝置主控，本機已停止重連與自動停機保護，不會干擾遠端執行；需要時可一鍵拉回本機。",
            ja: "別のデバイスが GPU を制御中のため、この Mac は SSH 再接続も自動停止も行いません。必要なときにいつでも引き戻せます。",
            de: "Solange das andere Gerät die GPU steuert, baut dieser Mac weder SSH auf noch löst er Abschaltungen aus. Sie können die GPU jederzeit zurückholen."
        )
    }
    public func computeTelemetryCalibratedRateBadge(rate: Double) -> String {
        let formatted = String(format: "%.1f", rate)
        return t(en: "Calibrated \(formatted) CU/h", zhHans: "实测 \(formatted) CU/时", zhHant: "實測 \(formatted) CU/時", ja: "実測 \(formatted) CU/時", de: "Kalibriert \(formatted) CU/h")
    }
    public var computeTelemetryCalibratedRateHelp: String {
        t(
            en: "Burn rate calibrated from recent single-GPU balance samples.",
            zhHans: "根据近期单卡独立运行的余额样本自动校准的实时费率。",
            zhHant: "根據近期單卡獨立執行的餘額樣本自動校準的即時費率。",
            ja: "直近の単一 GPU 稼働時の残高サンプルから自動校正した消費レートです。",
            de: "Aus aktuellen Einzel-GPU-Guthabenproben kalibrierte Verbrauchsrate."
        )
    }
    public func computeTelemetryContextShort(tokens: Int) -> String {
        if tokens >= 1_048_576 && tokens % 1_048_576 == 0 {
            return "\(tokens / 1_048_576)M ctx"
        }
        if tokens >= 1_000_000 {
            let m = Double(tokens) / 1_000_000.0
            return m == floor(m) ? "\(Int(m))M ctx" : String(format: "%.1fM ctx", m)
        }
        if tokens >= 1024 && tokens % 1024 == 0 {
            return "\(tokens / 1024)K ctx"
        }
        if tokens >= 1000 {
            return String(format: "%.1fK ctx", Double(tokens) / 1000.0)
        }
        return "\(tokens) ctx"
    }
    public var computeAdvancedLlamaSectionTitle: String {
        t(en: "Advanced Inference Arguments", zhHans: "高级推理参数", zhHant: "進階推論參數", ja: "高度な推論引数", de: "Erweiterte Inferenz-Argumente")
    }
    public var computeContextLengthLabel: String {
        t(en: "Context length", zhHans: "上下文长度", zhHant: "上下文長度", ja: "コンテキスト長", de: "Kontextlänge")
    }
    public var computeContextLengthAuto: String {
        t(en: "Auto", zhHans: "自动", zhHant: "自動", ja: "自動", de: "Auto")
    }
    public var computeContextLengthHelp: String {
        t(
            en: "Sets llama-server context window (-c). Auto selects 16K–64K based on GPU VRAM; larger windows increase KV cache VRAM usage.",
            zhHans: "设置 llama-server 上下文窗口（-c）。自动模式按 GPU 显存选择 16K–64K；更大的上下文会增加 KV Cache 显存占用。",
            zhHant: "設定 llama-server 上下文視窗（-c）。自動模式依 GPU 顯存選擇 16K–64K；更大的上下文會增加 KV Cache 顯存佔用。",
            ja: "llama-server のコンテキスト長（-c）を設定します。自動は GPU VRAM に応じて 16K–64K を選びます。大きいほど KV キャッシュの VRAM 消費が増えます。",
            de: "Legt das llama-server-Kontextfenster (-c) fest. Automatisch wählt 16K–64K je nach GPU-VRAM; größere Fenster erhöhen den KV-Cache-Bedarf."
        )
    }
    public func computeContextLengthOptionLabel(_ option: ComputeContextLengthOption) -> String {
        option == .auto ? computeContextLengthAuto : option.shortLabel
    }
    public var computeExtraLlamaArgsLabel: String {
        t(en: "Extra llama-server args", zhHans: "额外 llama-server 参数", zhHant: "額外 llama-server 參數", ja: "追加 llama-server 引数", de: "Zusätzliche llama-server-Argumente")
    }
    public var computeExtraLlamaArgsPlaceholder: String {
        t(en: "e.g. --temp 0.7 --top-p 0.9", zhHans: "例如 --temp 0.7 --top-p 0.9", zhHant: "例如 --temp 0.7 --top-p 0.9", ja: "例: --temp 0.7 --top-p 0.9", de: "z. B. --temp 0.7 --top-p 0.9")
    }
    public var computeExtraLlamaArgsHelp: String {
        t(
            en: "Appended directly to llama-server argv without shell expansion. Shell metacharacters (;, |, &, `, $(), ${}) and line breaks are blocked.",
            zhHans: "以安全参数数组直接追加至 llama-server 启动命令（不经 Shell 展开）。禁止分号、管道、反引号、$()、${} 及换行符。",
            zhHant: "以安全參數陣列直接附加至 llama-server 啟動命令（不經 Shell 展開）。禁止分號、管線、反引號、$()、${} 與換行符。",
            ja: "シェル展開なしで llama-server の引数配列へ直接追加します。シェル特殊文字（; | & ` $() ${}）や改行は禁止です。",
            de: "Wird ohne Shell-Expansion direkt an llama-server übergeben. Shell-Metazeichen (;, |, &, `, $(), ${}) und Zeilenumbrüche sind gesperrt."
        )
    }
    public func computeExtraLlamaArgsValidationMessage(_ error: ColabLlamaArgsValidationError) -> String {
        switch error {
        case .forbiddenMetacharacter(let token):
            t(
                en: "Forbidden shell metacharacter: \(token)",
                zhHans: "包含禁止的 Shell 特殊字符：\(token)",
                zhHant: "包含禁止的 Shell 特殊字元：\(token)",
                ja: "禁止されたシェル文字が含まれています：\(token)",
                de: "Unzulässiges Shell-Metazeichen: \(token)"
            )
        case .forbiddenControlCharacter:
            t(
                en: "Control characters and line breaks are not allowed.",
                zhHans: "不允许包含换行符或控制字符。",
                zhHant: "不允許包含換行符或控制字元。",
                ja: "制御文字や改行は使用できません。",
                de: "Steuerzeichen und Zeilenumbrüche sind nicht erlaubt."
            )
        case .unclosedQuote:
            t(
                en: "Unclosed quote in arguments.",
                zhHans: "参数中存在未闭合的引号。",
                zhHant: "參數中存在未閉合的引號。",
                ja: "引数に閉じられていない引用符があります。",
                de: "Nicht geschlossenes Anführungszeichen in den Argumenten."
            )
        case .danglingEscape:
            t(
                en: "Trailing backslash escape is incomplete.",
                zhHans: "末尾存在悬空的反斜杠转义符。",
                zhHant: "結尾存在懸空的反斜線跳脫字元。",
                ja: "末尾のバックスラッシュエスケープが不完全です。",
                de: "Abschließender Backslash ist unvollständig."
            )
        case .reservedFlag(let flag):
            t(
                en: "Managed flag is not allowed here: \(flag)",
                zhHans: "不允许覆盖受管启动参数：\(flag)",
                zhHant: "不允許覆蓋受管啟動參數：\(flag)",
                ja: "管理対象のフラグは指定できません：\(flag)",
                de: "Verwaltetes Flag ist hier nicht zulässig: \(flag)"
            )
        }
    }
    public var computeBlockInvalidExtraLlamaArgs: String {
        t(
            en: "Extra llama-server args contain invalid syntax",
            zhHans: "额外 llama-server 参数格式非法",
            zhHant: "額外 llama-server 參數格式無效",
            ja: "追加 llama-server 引数の構文が不正です",
            de: "Zusätzliche llama-server-Argumente sind ungültig"
        )
    }

    // MARK: - Unified Compute Model Browser Sheet

    public var computeModelBrowserTitle: String {
        t(en: "Explore & Choose Model", zhHans: "探索与选择模型", zhHant: "探索與選擇模型", ja: "モデル探索と選択", de: "Modelle entdecken & wählen")
    }
    public var computeModelBrowserHotSwapTitle: String {
        t(en: "Hot-Swap Model", zhHans: "热切换模型", zhHant: "熱切換模型", ja: "モデルのホットスワップ", de: "Modell im Betrieb wechseln")
    }
    public var computeModelBrowserSearchPlaceholder: String {
        t(
            en: "Search Hugging Face or paste owner/repo / URL…",
            zhHans: "搜索 Hugging Face 模型，或粘贴 owner/repo 与链接…",
            zhHant: "搜尋 Hugging Face 模型，或貼上 owner/repo 與連結…",
            ja: "Hugging Face を検索、または owner/repo・URL を貼り付け…",
            de: "Hugging Face durchsuchen oder owner/repo / URL einfügen…"
        )
    }
    public var computeModelBrowserClearSearchHelp: String {
        t(en: "Clear search", zhHans: "清空搜索", zhHant: "清除搜尋", ja: "検索をクリア", de: "Suche leeren")
    }
    public var computeModelBrowserSortHelp: String {
        t(en: "Sort discovery results", zhHans: "切换排序方式", zhHant: "切換排序方式", ja: "並び順を変更", de: "Sortierung wählen")
    }
    public func computeModelBrowserSortLabel(_ sort: HFModelCatalogSort) -> String {
        switch sort {
        case .trending: t(en: "Trending", zhHans: "热门趋势", zhHant: "熱門趨勢", ja: "トレンド", de: "Im Trend")
        case .downloads: t(en: "Downloads", zhHans: "下载最多", zhHant: "下載最多", ja: "ダウンロード", de: "Downloads")
        case .likes: t(en: "Likes", zhHans: "点赞最多", zhHant: "按讚最多", ja: "いいね", de: "Beliebt")
        case .recent: t(en: "Recently Updated", zhHans: "最近更新", zhHant: "最近更新", ja: "最新更新", de: "Zuletzt aktualisiert")
        }
    }
    public func computeModelBrowserCategoryLabel(_ category: HFModelCatalogCategory, recipe: ComputeRecipe) -> String {
        switch category {
        case .myModels:
            return t(en: "My Models", zhHans: "我的模型", zhHant: "我的模型", ja: "マイモデル", de: "Meine Modelle")
        case .trending:
            if recipe == .comfyui {
                return t(en: "Trending Image", zhHans: "热门生图", zhHant: "熱門生圖", ja: "人気画像", de: "Beliebte Bilder")
            }
            return t(en: "Trending", zhHans: "热门趋势", zhHant: "熱門趨勢", ja: "トレンド", de: "Im Trend")
        case .reasoning:
            return t(en: "Reasoning", zhHans: "推理思考", zhHant: "推理思考", ja: "推論・思考", de: "Reasoning")
        case .coding:
            return t(en: "Coding", zhHans: "代码", zhHant: "程式碼", ja: "コーディング", de: "Coding")
        case .vision:
            return t(en: "Vision", zhHans: "视觉多模态", zhHant: "視覺多模態", ja: "ビジョン", de: "Vision")
        case .trustedQuants:
            return t(en: "Trusted Quants", zhHans: "精选量化源", zhHant: "精選量化源", ja: "厳選量子化", de: "Top-Quants")
        case .flux:
            return "FLUX"
        case .sdxl:
            return "SDXL"
        }
    }
    public var computeModelBrowserDirectRepoBadge: String {
        t(en: "Direct Repo", zhHans: "直达仓库", zhHant: "直達儲存庫", ja: "直接指定", de: "Direkt-Repo")
    }
    public var computeModelBrowserDirectRepoHint: String {
        t(
            en: "Parsed from your input — click to inspect exact VRAM & select",
            zhHans: "已识别 Hugging Face 仓库，点击查看精确显存并选用",
            zhHant: "已識別 Hugging Face 儲存庫，點擊查看精確顯存並選用",
            ja: "入力から自動解析 — クリックして正確な VRAM を確認・選択",
            de: "Aus Eingabe erkannt — klicken für exakte VRAM-Prüfung"
        )
    }
    public func computeModelBrowserSearchHubAction(query: String) -> String {
        t(
            en: "Search \"\(query)\" on Hugging Face",
            zhHans: "在 Hugging Face 全站搜索「\(query)」",
            zhHant: "在 Hugging Face 全站搜尋「\(query)」",
            ja: "Hugging Face で「\(query)」を検索",
            de: "Auf Hugging Face nach „\(query)“ suchen"
        )
    }
    public var computeModelBrowserTagVision: String {
        t(en: "Vision", zhHans: "视觉", zhHant: "視覺", ja: "視覚", de: "Vision")
    }
    public var computeModelBrowserTagReasoning: String {
        t(en: "Reasoning", zhHans: "推理", zhHant: "推理", ja: "推論", de: "Reasoning")
    }
    public var computeModelBrowserCopyRepoHelp: String {
        t(en: "Copy repository ID", zhHans: "复制仓库 ID", zhHant: "複製儲存庫 ID", ja: "リポジトリ ID をコピー", de: "Repo-ID kopieren")
    }
    public var computeModelBrowserOpenHFHelp: String {
        t(en: "Open on Hugging Face", zhHans: "在 Hugging Face 中打开", zhHant: "在 Hugging Face 中開啟", ja: "Hugging Face で開く", de: "Auf Hugging Face öffnen")
    }
    public var computeModelBrowserLoading: String {
        t(
            en: "Loading Hugging Face models…",
            zhHans: "正在获取 Hugging Face 模型列表…",
            zhHant: "正在取得 Hugging Face 模型清單…",
            ja: "Hugging Face モデルを読み込み中…",
            de: "Lade Hugging-Face-Modelle…"
        )
    }
    public var computeModelBrowserEmptyTitle: String {
        t(en: "No models matched", zhHans: "未找到匹配的模型", zhHant: "找不到符合的模型", ja: "一致するモデルが見つかりません", de: "Keine passenden Modelle gefunden")
    }
    public var computeModelBrowserEmptyHint: String {
        t(
            en: "Try another keyword or paste owner/repo (or a Hugging Face URL) directly.",
            zhHans: "可尝试更换关键词，或直接粘贴 owner/repo 与 Hugging Face 链接。",
            zhHant: "可嘗試更換關鍵字，或直接貼上 owner/repo 與 Hugging Face 連結。",
            ja: "別のキーワードを試すか、owner/repo または URL を直接貼り付けてください。",
            de: "Versuchen Sie ein anderes Stichwort oder fügen Sie owner/repo bzw. eine URL direkt ein."
        )
    }
    public var computeModelBrowserRateLimitError: String {
        t(
            en: "Hugging Face API rate limit reached (HTTP 429). Retry shortly, or paste owner/repo directly.",
            zhHans: "Hugging Face 接口触发限流（HTTP 429）。请稍后重试，或切换「我的模型」/ 直接粘贴 owner/repo 选用。",
            zhHant: "Hugging Face API 觸發限流（HTTP 429）。請稍後重試，或切換「我的模型」/ 直接貼上 owner/repo 選用。",
            ja: "Hugging Face API のレート制限に達しました（HTTP 429）。しばらくして再試行するか、owner/repo を直接貼り付けてください。",
            de: "Hugging Face API-Limit erreicht (HTTP 429). Gleich erneut versuchen oder owner/repo direkt einfügen."
        )
    }
    public var computeModelBrowserOfflineFallbackHint: String {
        t(
            en: "My Models and direct owner/repo entry remain available offline.",
            zhHans: "离线或限流时，仍可使用「我的模型」或直接粘贴 owner/repo 选用。",
            zhHant: "離線或限流時，仍可使用「我的模型」或直接貼上 owner/repo 選用。",
            ja: "オフライン時も「マイモデル」と owner/repo の直接入力は利用できます。",
            de: "„Meine Modelle“ und die direkte owner/repo-Eingabe bleiben offline verfügbar."
        )
    }
    public var computeModelBrowserSwitchToMyModelsAction: String {
        t(en: "Open My Models", zhHans: "查看我的模型", zhHant: "查看我的模型", ja: "マイモデルを開く", de: "Zu „Meine Modelle“")
    }
    public var computeModelBrowserSelectPrompt: String {
        t(
            en: "Select a model on the left to inspect capabilities and real-time VRAM fit.",
            zhHans: "在左侧选择模型以查看能力标签与实时显存评估。",
            zhHant: "在左側選擇模型以查看能力標籤與即時顯存評估。",
            ja: "左側からモデルを選ぶと機能タグとリアルタイム VRAM 評価が表示されます。",
            de: "Wählen Sie links ein Modell für Fähigkeiten und Live-VRAM-Prüfung."
        )
    }
    public var computeModelBrowserQuantizationTitle: String {
        t(en: "Quantization", zhHans: "量化精度", zhHant: "量化精度", ja: "量子化プリセット", de: "Quantisierung")
    }
    public var computeModelBrowserVRAMSectionTitle: String {
        t(en: "Real-Time VRAM Fit", zhHans: "实时显存评估", zhHant: "即時顯存評估", ja: "リアルタイム VRAM 評価", de: "Live-VRAM-Prüfung")
    }
    public var computeModelBrowserVRAMFitsSmooth: String {
        t(en: "Fits smoothly", zhHans: "流畅运行", zhHant: "流暢運行", ja: "快適に動作", de: "Läuft flüssig")
    }
    public var computeModelBrowserVRAMTight: String {
        t(en: "Tight fit", zhHans: "显存紧张", zhHant: "顯存緊張", ja: "VRAM 逼迫", de: "Knapper VRAM")
    }
    public var computeModelBrowserVRAMOverflow: String {
        t(en: "Insufficient VRAM", zhHans: "显存不足", zhHant: "顯存不足", ja: "VRAM 不足", de: "VRAM reicht nicht")
    }
    public var computeModelBrowserVRAMLoading: String {
        t(
            en: "Inspecting repository weights & KV cache…",
            zhHans: "正在读取仓库精确权重与显存占用…",
            zhHant: "正在讀取儲存庫精確權重與顯存佔用…",
            ja: "リポジトリの正確な重みと VRAM を解析中…",
            de: "Prüfe genaue Gewichte & VRAM-Bedarf…"
        )
    }
    public func computeModelBrowserVRAMBreakdown(weights: String, kv: String, overhead: String) -> String {
        t(
            en: "Weights \(weights) + KV \(kv) + Runtime \(overhead) GB",
            zhHans: "权重 \(weights) + KV \(kv) + 运行时 \(overhead) GB",
            zhHant: "權重 \(weights) + KV \(kv) + 執行期 \(overhead) GB",
            ja: "重み \(weights) + KV \(kv) + ランタイム \(overhead) GB",
            de: "Gewichte \(weights) + KV \(kv) + Laufzeit \(overhead) GB"
        )
    }
    public func computeModelBrowserVRAMOverflowDraftHint(required: String, capacity: String) -> String {
        t(
            en: "Needs ~\(required) GB on current \(capacity) GB GPU. Choose a lower quantization or upgrade GPU.",
            zhHans: "当前模型约需 \(required) GB，超出所选显卡 \(capacity) GB。可降低量化精度或切换更大显存 GPU。",
            zhHant: "目前模型約需 \(required) GB，超出所選顯卡 \(capacity) GB。可降低量化精度或切換更大顯存 GPU。",
            ja: "約 \(required) GB 必要（現在の GPU は \(capacity) GB）。より低い量子化または上位 GPU をお選びください。",
            de: "Benötigt ca. \(required) GB bei \(capacity) GB GPU. Niedrigere Quantisierung oder größere GPU wählen."
        )
    }
    public var computeModelBrowserHotSwapRollbackNote: String {
        t(
            en: "Current model stays online during download; failed swaps roll back automatically without releasing your GPU.",
            zhHans: "下载切换期间旧模型保持在线；若加载失败将自动回滚，绝不释放当前已分配的 GPU。",
            zhHant: "下載切換期間舊模型保持在線；若載入失敗將自動回滾，絕不釋放目前已分配的 GPU。",
            ja: "ダウンロード中も現在のモデルは稼働を維持し、失敗時は GPU を解放せず自動ロールバックします。",
            de: "Das aktuelle Modell bleibt während des Downloads online; bei Fehlern erfolgt automatischer Rollback ohne GPU-Freigabe."
        )
    }
    public var computeModelBrowserUseModelAction: String {
        t(en: "Use This Model", zhHans: "选用此模型", zhHant: "選用此模型", ja: "このモデルを使用", de: "Modell verwenden")
    }
    public var computeModelBrowserAlreadySelectedAction: String {
        t(en: "Selected", zhHans: "当前已选", zhHant: "目前已選", ja: "選択中", de: "Bereits gewählt")
    }
    public var computeModelBrowserRunningBadge: String {
        t(en: "Running", zhHans: "运行中", zhHant: "運行中", ja: "稼働中", de: "Aktiv")
    }
    public var computeModelBrowserGatedTokenHint: String {
        t(
            en: "This repository is gated on Hugging Face and requires an HF Token.",
            zhHans: "该仓库受 Hugging Face 权限保护，需先配置 HF Token。",
            zhHant: "該儲存庫受 Hugging Face 權限保護，需先設定 HF Token。",
            ja: "このリポジトリはゲート保護されており、HF Token の設定が必要です。",
            de: "Dieses Repository ist geschützt und erfordert ein HF-Token."
        )
    }

    // MARK: - Multi-Slot Cloud Compute (Phase 4)

    public var computeSlotNewAction: String {
        t(en: "New Slot", zhHans: "新建机位", zhHant: "新增機位", ja: "新規スロット", de: "Neuer Slot")
    }
    public var computeSlotNewHelp: String {
        t(
            en: "Create an independent slot without interrupting running instances",
            zhHans: "新建独立并发机位，不影响任何已运行的实例",
            zhHant: "新增獨立並發機位，不影響任何已執行的執行個體",
            ja: "稼働中のインスタンスに影響せず独立したスロットを作成",
            de: "Erstellt einen unabhängigen Slot ohne laufende Instanzen zu unterbrechen"
        )
    }
    public var computeSlotCloseHelp: String {
        t(en: "Close idle slot", zhHans: "关闭此闲置机位", zhHant: "關閉此閒置機位", ja: "待機スロットを閉じる", de: "Inaktiven Slot schließen")
    }
    public func computeSlotCloseAccessibility(alias: String) -> String {
        t(
            en: "Close idle slot \(alias)",
            zhHans: "关闭闲置机位 \(alias)",
            zhHant: "關閉閒置機位 \(alias)",
            ja: "待機スロット \(alias) を閉じる",
            de: "Inaktiven Slot \(alias) schließen"
        )
    }
    public var computeSlotStopMenuAction: String {
        t(en: "Stop & Release This Slot…", zhHans: "停止并释放此机位…", zhHant: "停止並釋放此機位…", ja: "このスロットを停止して解放…", de: "Diesen Slot stoppen & freigeben…")
    }
    public var computeSlotCancelSniperMenuAction: String {
        t(en: "Cancel Sniping on This Slot", zhHans: "取消此机位抢卡", zhHant: "取消此機位搶卡", ja: "このスロットの自動再試行を停止", de: "GPU-Suche für diesen Slot abbrechen")
    }
    public var computeSlotCancelLaunchMenuAction: String {
        t(en: "Cancel Launch", zhHans: "取消启动", zhHant: "取消啟動", ja: "起動をキャンセル", de: "Start abbrechen")
    }
    public var computeSlotMetaStarting: String {
        t(en: "Starting…", zhHans: "启动中…", zhHant: "啟動中…", ja: "起動中…", de: "Startet…")
    }
    public var computeSlotMetaAwaitingDrive: String {
        t(en: "Drive auth", zhHans: "待授权 Drive", zhHant: "待授權 Drive", ja: "Drive 認可待ち", de: "Drive-Freigabe")
    }
    public var computeSlotMetaDriveTimedOut: String {
        t(en: "Drive timeout", zhHans: "Drive 超时", zhHant: "Drive 逾時", ja: "Drive タイムアウト", de: "Drive-Zeitlimit")
    }
    public var computeSlotMetaStopping: String {
        t(en: "Stopping…", zhHans: "停止中…", zhHant: "停止中…", ja: "停止中…", de: "Stoppt…")
    }
    public func computeSlotMetaParked(gpu: String) -> String {
        t(en: "Parked · \(gpu)", zhHans: "停泊 · \(gpu)", zhHant: "停泊 · \(gpu)", ja: "待機保活 · \(gpu)", de: "Geparkt · \(gpu)")
    }
    public func computeSlotMetaSniping(gpu: String) -> String {
        t(en: "Sniping \(gpu)", zhHans: "抢卡 \(gpu)", zhHant: "搶卡 \(gpu)", ja: "待機 \(gpu)", de: "Suche \(gpu)")
    }
    public var computeSlotMeta412: String {
        t(en: "412 cap", zhHans: "412 上限", zhHant: "412 上限", ja: "412 上限", de: "412-Limit")
    }
    public func computeSlotMetaIdle(port: Int) -> String {
        t(en: "Idle · :\(port)", zhHans: "待命 · :\(port)", zhHant: "待命 · :\(port)", ja: "待機 · :\(port)", de: "Bereit · :\(port)")
    }
    public var computeSlotAgentOwnerBadge: String {
        t(en: "Primary", zhHans: "主节点", zhHant: "主節點", ja: "主ノード", de: "Primär")
    }
    public var computeSlotAgentOwnerHelp: String {
        t(
            en: "Active primary node for local Coding Agents",
            zhHans: "当前本机 Coding Agents 主绑定机位",
            zhHant: "目前本機 Coding Agents 主綁定機位",
            ja: "ローカル Coding Agents の現在のプライマリノード",
            de: "Aktiver Primärknoten für lokale Coding Agents"
        )
    }
    public func computeSlotPortAutoAdjustedToast(port: Int, from: Int) -> String {
        t(
            en: "Created new slot on port :\(port) (:\(from) is already in use)",
            zhHans: "已新建机位，端口已自动避碰分配为 :\(port)（原 :\(from) 已被占用）",
            zhHant: "已新增機位，連接埠已自動避碰分配為 :\(port)（原 :\(from) 已被佔用）",
            ja: "新しいスロットをポート :\(port) に作成しました（:\(from) は使用中）",
            de: "Neuer Slot auf Port :\(port) erstellt (:\(from) bereits belegt)"
        )
    }
    public func computeSlotPortAutoAdjustedHint(port: Int, from: Int) -> String {
        t(
            en: "Port auto-assigned to :\(port) (default :\(from) is used by another slot)",
            zhHans: "端口已自动避碰为 :\(port)（默认 :\(from) 正被其他机位使用）",
            zhHant: "連接埠已自動避碰為 :\(port)（預設 :\(from) 正被其他機位使用）",
            ja: "ポートを :\(port) へ自動調整しました（既定 :\(from) は他スロットが使用中）",
            de: "Port automatisch auf :\(port) gelegt (Standard :\(from) durch anderen Slot belegt)"
        )
    }
    public func computeSlotPortConflictMessage(port: Int, ownerAlias: String) -> String {
        t(
            en: "Port :\(port) is in use by \(ownerAlias); choose another port",
            zhHans: "端口 :\(port) 已被「\(ownerAlias)」占用，请更换端口",
            zhHant: "連接埠 :\(port) 已被「\(ownerAlias)」佔用，請更換連接埠",
            ja: "ポート :\(port) は「\(ownerAlias)」が使用中です。別のポートを指定してください",
            de: "Port :\(port) wird von \(ownerAlias) verwendet; anderen Port wählen"
        )
    }
    public var computeSlotAutoPickFreePortAction: String {
        t(en: "Auto-Pick Free Port", zhHans: "自动分配空闲端口", zhHant: "自動分配空閒連接埠", ja: "空きポートを自動選択", de: "Freien Port wählen")
    }
    public var computeSentenceAccountConnector: String {
        t(en: "·", zhHans: "的", zhHant: "的", ja: "の", de: "·")
    }
    public func computeAccountBadgeShort(_ badge: String) -> String {
        t(en: "Acct \(badge)", zhHans: "账号 \(badge)", zhHant: "帳號 \(badge)", ja: "アカウント \(badge)", de: "Konto \(badge)")
    }
    public var computeHelpAccount: String {
        t(
            en: "Select the Google account for this slot (supports multi-account concurrency)",
            zhHans: "选择此机位归属的 Google 账号（支持跨账号并发）",
            zhHant: "選擇此機位歸屬的 Google 帳號（支援跨帳號並發）",
            ja: "このスロットで使用する Google アカウントを選択（複数アカウント並列対応）",
            de: "Google-Konto für diesen Slot wählen (Multi-Konto-Parallelbetrieb)"
        )
    }
    public var computePopAccountTitle: String {
        t(en: "Google Account for This Slot", zhHans: "此机位归属账号", zhHant: "此機位歸屬帳號", ja: "このスロットの Google アカウント", de: "Google-Konto für diesen Slot")
    }
    public func computeAccountActiveSlotsBadge(_ count: Int) -> String {
        t(en: "\(count) active", zhHans: "\(count) 运行中", zhHant: "\(count) 執行中", ja: "\(count) 稼働中", de: "\(count) aktiv")
    }
    public var computeRecipeLockedSlotHelp: String {
        t(
            en: "Locked while this slot is active; click New Slot or switch tabs for another recipe",
            zhHans: "此机位运行或抢卡中；如需其他配方请点击顶部「新建机位」或切换机位",
            zhHant: "此機位執行或搶卡中；如需其他配方請點擊頂部「新增機位」或切換機位",
            ja: "このスロット稼働中は変更できません。別レシピは「新規スロット」から作成してください",
            de: "Während dieses aktiven Slots gesperrt; für ein anderes Rezept neuen Slot erstellen"
        )
    }
    public var computeRecipeSwitchHelp: String {
        t(
            en: "Choose a workload recipe for this idle slot",
            zhHans: "为当前待命机位选择运行配方",
            zhHant: "為目前待命機位選擇執行配方",
            ja: "この待機スロットのレシピを選択",
            de: "Workload-Rezept für diesen Slot wählen"
        )
    }
    public var compute412ConcurrencyTitle: String {
        t(
            en: "Account Concurrency Limit (HTTP 412)",
            zhHans: "单账号并发上限（HTTP 412）",
            zhHant: "單帳號並發上限（HTTP 412）",
            ja: "アカウント同時実行上限（HTTP 412）",
            de: "Konto-Parallelitätslimit (HTTP 412)"
        )
    }
    public func compute412ConcurrencyBody(email: String, activeCount: Int) -> String {
        t(
            en: "\(email) already has \(activeCount) active runtime(s) on Google Colab. Your other running slots remain completely untouched.",
            zhHans: "\(email) 当前已有 \(activeCount) 个活跃实例，已触发 Google Colab 单账号并发配额上限。已运行的其他机位完好无损，未受任何影响。",
            zhHant: "\(email) 目前已有 \(activeCount) 個活躍執行個體，已觸發 Google Colab 單帳號並發配額上限。已執行的其他機位完好無損，未受任何影響。",
            ja: "\(email) ではすでに \(activeCount) 件のランタイムが稼働中で同時上限に達しました。他の稼働中スロットは影響を受けていません。",
            de: "\(email) hat bereits \(activeCount) aktive Sitzung(en) erreicht. Alle anderen laufenden Slots bleiben unberührt."
        )
    }
    public func compute412SwitchAndRetryAction(email: String, balanceCU: Double?) -> String {
        if let balanceCU {
            let bal = String(format: "%.1f", balanceCU)
            return t(
                en: "Switch to \(email) (\(bal) CU) & Retry",
                zhHans: "切换至 \(email)（\(bal) CU）并重试",
                zhHant: "切換至 \(email)（\(bal) CU）並重試",
                ja: "\(email)（\(bal) CU）へ切替て再試行",
                de: "Zu \(email) (\(bal) CU) wechseln & neu starten"
            )
        }
        return t(
            en: "Switch to \(email) & Retry",
            zhHans: "切换至 \(email) 并重试",
            zhHant: "切換至 \(email) 並重試",
            ja: "\(email) へ切替て再試行",
            de: "Zu \(email) wechseln & neu starten"
        )
    }
    public var compute412AddAlternateHint: String {
        t(
            en: "Sign in with another Google account to launch concurrently without disturbing active slots.",
            zhHans: "可添加另一个 Google 账号并发启动此机位，已运行的其他机位不受任何影响。",
            zhHant: "可新增另一個 Google 帳號並發啟動此機位，已執行的其他機位不受任何影響。",
            ja: "別の Google アカウントを追加すると、稼働中スロットに影響せず並列起動できます。",
            de: "Melden Sie ein weiteres Google-Konto an, um parallel zu starten, ohne aktive Slots zu stören."
        )
    }
    public var computeAgentsPrimaryOwnerBadge: String {
        t(en: "Primary", zhHans: "主节点", zhHant: "主節點", ja: "プライマリ", de: "Primär")
    }
    public func computeAgentsOtherOwnerSummary(alias: String) -> String {
        t(
            en: "Coding Agents currently bound to \(alias)",
            zhHans: "当前由「\(alias)」持有 Coding Agents 主绑定",
            zhHant: "目前由「\(alias)」持有 Coding Agents 主綁定",
            ja: "現在「\(alias)」が Coding Agents のプライマリです",
            de: "Coding Agents sind derzeit an \(alias) gebunden"
        )
    }
    public var computeAgentsUnownedSummary: String {
        t(
            en: "Not assigned as Coding Agents primary node",
            zhHans: "尚未设为本机 Coding Agents 主节点",
            zhHant: "尚未設為本機 Coding Agents 主節點",
            ja: "Coding Agents プライマリ未設定",
            de: "Nicht als Coding-Agents-Primärknoten zugewiesen"
        )
    }
    public var computeAgentsSetPrimaryOwnerAction: String {
        t(
            en: "Set as Coding Agents Primary",
            zhHans: "设为 Coding Agents 主节点",
            zhHant: "設為 Coding Agents 主節點",
            ja: "Coding Agents プライマリに設定",
            de: "Als Coding-Agents-Primärknoten setzen"
        )
    }
    public var computeAgentsPrimaryOwnerConfirmed: String {
        t(en: "Set as Primary", zhHans: "已设为主节点", zhHant: "已設為主節點", ja: "プライマリに設定済み", de: "Als Primär gesetzt")
    }
    public var computeExternalTakeoverAsNewSlot: String {
        t(en: "Take Over as New Slot", zhHans: "作为新机位接管", zhHant: "作為新機位接管", ja: "新規スロットとして引き継ぐ", de: "Als neuen Slot übernehmen")
    }
    public var computeExternalTakeoverAsNewSlotHelp: String {
        t(
            en: "Adopt this external instance into a dedicated new slot without interrupting running slots",
            zhHans: "在独立新机位中接管此外部实例，绝不中断已运行的机位",
            zhHant: "在獨立新機位中接管此外部執行個體，絕不中斷已執行的機位",
            ja: "稼働中スロットを中断せず新しい専用スロットへ引き継ぎます",
            de: "Übernimmt diese externe Instanz in einen neuen Slot ohne laufende Slots zu unterbrechen"
        )
    }
    public var computeAccountNewSlotAction: String {
        t(en: "New Slot", zhHans: "用此账号新建机位", zhHant: "用此帳號新增機位", ja: "このアカウントで新規スロット", de: "Neuer Slot")
    }
    public func computeAccountActiveSlotsRate(count: Int, rateCU: Double) -> String {
        let rate = String(format: "%.1f", rateCU)
        return t(
            en: "\(count) active · \(rate) CU/hr",
            zhHans: "\(count) 个机位运行中 · \(rate) CU/h",
            zhHant: "\(count) 個機位執行中 · \(rate) CU/h",
            ja: "\(count) スロット稼働中 · \(rate) CU/時",
            de: "\(count) aktiv · \(rate) CU/Std."
        )
    }
    public var computeConfigQuickTunnelNote: String {
        t(
            en: "Public exposure defaults to zero-config Cloudflare Quick Tunnels (trycloudflare.com) per slot. Optionally set a Cloudflare Tunnel Token above to use your own Named Tunnel and bypass Quick Tunnel 429 rate limits.",
            zhHans: "公网访问默认使用每机位零配置 Cloudflare Quick Tunnel（trycloudflare.com）；如 Colab 出口 IP 触发 429 限流，可在上方可选填入自己的 Cloudflare Tunnel Token 切换为稳定固定域名 Named Tunnel。",
            zhHant: "公網存取預設使用每機位零設定 Cloudflare Quick Tunnel（trycloudflare.com）；如 Colab 出口 IP 觸發 429 限流，可在上方選填自己的 Cloudflare Tunnel Token 切換為穩定固定網域 Named Tunnel。",
            ja: "公開アクセスは既定でスロットごとのゼロ設定 Quick Tunnel（trycloudflare.com）を使用します。429 制限時は上で Cloudflare Tunnel トークンを設定すると独自 Named Tunnel で回避できます。",
            de: "Öffentlicher Zugriff nutzt standardmäßig pro Slot einen Zero-Config Quick Tunnel (trycloudflare.com). Optionales Cloudflare-Tunnel-Token umgeht 429-Limits per Named Tunnel."
        )
    }
    public var computeSwitchAccountMultiSlotNote: String {
        t(
            en: "Sets the default Google account for newly created or unbound slots without interrupting any running slots.",
            zhHans: "切换默认账号仅作用于新建或未指定账号的机位，不会中断当前已运行的任何机位。",
            zhHant: "切換預設帳號僅作用於新增或未指定帳號的機位，不會中斷目前正在執行的任何機位。",
            ja: "新規または未指定スロットの既定アカウントを変更します。稼働中のスロットは中断されません。",
            de: "Legt das Standardkonto für neue oder ungebundene Slots fest, ohne laufende Slots zu unterbrechen."
        )
    }
    public func computeRemoveAccountActiveSlotsBlocked(slots: String) -> String {
        t(
            en: "Currently in use by active slot(s): \(slots). Stop and release them before removing this account.",
            zhHans: "此账号正被以下活跃机位使用：\(slots)。请先停止并释放这些机位后再移除账号。",
            zhHant: "此帳號正被以下活躍機位使用：\(slots)。請先停止並釋放這些機位後再移除帳號。",
            ja: "次のアクティブスロットで使用中です：\(slots)。削除前にこれらを停止してください。",
            de: "Derzeit aktiv genutzt von Slot(s): \(slots). Bitte zuerst stoppen, bevor dieses Konto entfernt wird."
        )
    }
    public func computeRemoveAccountArmedSnipersWarning(slots: String) -> String {
        t(
            en: "Removing this account will also cancel armed sniping schedules on: \(slots).",
            zhHans: "移除此账号将同时取消以下机位已布防的定时抢卡计划：\(slots)。",
            zhHant: "移除此帳號將同時取消以下機位已佈防的定時搶卡計畫：\(slots)。",
            ja: "このアカウントを削除すると、次のスロットの待機中スケジュールもキャンセルされます：\(slots)。",
            de: "Durch das Entfernen werden auch geplante GPU-Suchen auf diesen Slots abgebrochen: \(slots)."
        )
    }
    public func computeStopSheetSlotTarget(alias: String, gpu: String, port: Int) -> String {
        t(
            en: "Target slot: \(alias) · \(gpu) · :\(port)",
            zhHans: "目标机位：\(alias) · \(gpu) · :\(port)",
            zhHant: "目標機位：\(alias) · \(gpu) · :\(port)",
            ja: "対象スロット：\(alias) · \(gpu) · :\(port)",
            de: "Ziel-Slot: \(alias) · \(gpu) · :\(port)"
        )
    }
    public func computeStopSheetOtherSlotsUnaffected(count: Int) -> String {
        t(
            en: "\(count) other running slot(s) will remain online and unaffected.",
            zhHans: "其他 \(count) 个运行中的机位将继续保持在线，不受任何影响。",
            zhHant: "其他 \(count) 個執行中的機位將繼續保持在線，不受任何影響。",
            ja: "他の稼働中スロット（\(count) 件）は影響を受けず稼働を続けます。",
            de: "\(count) weitere(r) laufende(r) Slot(s) bleiben online und unberührt."
        )
    }
    public var computeBalanceAllAccountsHeader: String {
        t(en: "Signed-In Accounts", zhHans: "已登录账号余额", zhHant: "已登入帳號餘額", ja: "ログイン中のアカウント", de: "Angemeldete Konten")
    }
    public func menuBarComputeMultiSlotSummary(running: Int, stopping: Int = 0, sniper: Int, parked: Int, totalRateCU: Double) -> String {
        let rate = String(format: "%.1f", totalRateCU)
        if running > 0 && stopping > 0 && sniper > 0 {
            return t(
                en: "\(running) running · \(stopping) stopping · \(sniper) sniping",
                zhHans: "\(running) 运行 · \(stopping) 停止 · \(sniper) 抢卡",
                zhHant: "\(running) 執行 · \(stopping) 停止 · \(sniper) 搶卡",
                ja: "\(running) 稼働 · \(stopping) 停止中 · \(sniper) 待機",
                de: "\(running) aktiv · \(stopping) stoppt · \(sniper) sucht"
            )
        }
        if running > 0 && stopping > 0 {
            return t(
                en: "\(running) running · \(stopping) stopping",
                zhHans: "\(running) 运行 · \(stopping) 停止中",
                zhHant: "\(running) 執行 · \(stopping) 停止中",
                ja: "\(running) 稼働 · \(stopping) 停止中",
                de: "\(running) aktiv · \(stopping) stoppt"
            )
        }
        if running > 0 && sniper > 0 {
            return t(
                en: "\(running) running · \(sniper) sniping",
                zhHans: "\(running) 运行 · \(sniper) 抢卡",
                zhHant: "\(running) 執行 · \(sniper) 搶卡",
                ja: "\(running) 稼働 · \(sniper) 待機",
                de: "\(running) aktiv · \(sniper) sucht"
            )
        }
        if running > 0 {
            return t(
                en: "\(running) running · \(rate) CU/hr",
                zhHans: "\(running) 运行 · \(rate) CU/h",
                zhHant: "\(running) 執行 · \(rate) CU/h",
                ja: "\(running) 稼働 · \(rate) CU/時",
                de: "\(running) aktiv · \(rate) CU/Std."
            )
        }
        if stopping > 0 && sniper > 0 {
            return t(
                en: "\(stopping) stopping · \(sniper) sniping",
                zhHans: "\(stopping) 停止中 · \(sniper) 抢卡",
                zhHant: "\(stopping) 停止中 · \(sniper) 搶卡",
                ja: "\(stopping) 停止中 · \(sniper) 待機",
                de: "\(stopping) stoppt · \(sniper) sucht"
            )
        }
        if stopping > 0 && parked > 0 {
            return t(
                en: "\(stopping) stopping · \(parked) parked",
                zhHans: "\(stopping) 停止中 · \(parked) 停泊",
                zhHant: "\(stopping) 停止中 · \(parked) 停泊",
                ja: "\(stopping) 停止中 · \(parked) 保活",
                de: "\(stopping) stoppt · \(parked) geparkt"
            )
        }
        if stopping > 0 {
            return t(
                en: "\(stopping) stopping",
                zhHans: "\(stopping) 停止中",
                zhHant: "\(stopping) 停止中",
                ja: "\(stopping) 件停止中",
                de: "\(stopping) stoppt"
            )
        }
        if sniper > 0 && parked > 0 {
            return t(
                en: "\(sniper) sniping · \(parked) parked",
                zhHans: "\(sniper) 抢卡 · \(parked) 停泊",
                zhHant: "\(sniper) 搶卡 · \(parked) 停泊",
                ja: "\(sniper) 待機 · \(parked) 保活",
                de: "\(sniper) sucht · \(parked) geparkt"
            )
        }
        if sniper > 0 {
            return t(
                en: "\(sniper) sniping",
                zhHans: "\(sniper) 抢卡中",
                zhHant: "\(sniper) 搶卡中",
                ja: "\(sniper) 件自動再試行中",
                de: "\(sniper) suchen GPU"
            )
        }
        if parked > 0 {
            return t(
                en: "\(parked) parked",
                zhHans: "\(parked) 停泊中",
                zhHant: "\(parked) 停泊中",
                ja: "\(parked) 件待機保活",
                de: "\(parked) geparkt"
            )
        }
        return menuBarComputeIdle
    }
    public func menuBarComputeSlotSelectHelp(alias: String) -> String {
        t(
            en: "Switch to slot \(alias)",
            zhHans: "切换到机位 \(alias)",
            zhHant: "切換到機位 \(alias)",
            ja: "スロット \(alias) へ切り替え",
            de: "Zu Slot \(alias) wechseln"
        )
    }
    public var computeBalanceManagedBurnLabel: String {
        t(en: "Managed slots", zhHans: "本机受管消耗", zhHant: "本機受管消耗", ja: "管理スロット消費", de: "Verwaltete Slots")
    }
    public var computeBalanceExternalBurnLabel: String {
        t(en: "External unmanaged", zhHans: "外部未托管消耗", zhHant: "外部未託管消耗", ja: "外部セッション消費", de: "Externe Sitzungen")
    }
    public func computeBalanceMultiAccountSummary(validCount: Int, totalCount: Int) -> String {
        if validCount < totalCount {
            return t(
                en: "\(validCount)/\(totalCount) active accounts",
                zhHans: "\(validCount)/\(totalCount) 个有效账号",
                zhHant: "\(validCount)/\(totalCount) 個有效帳號",
                ja: "\(validCount)/\(totalCount) 件の有効アカウント",
                de: "\(validCount)/\(totalCount) aktive Konten"
            )
        }
        return t(
            en: "\(totalCount) signed-in accounts",
            zhHans: "\(totalCount) 个已登录账号",
            zhHant: "\(totalCount) 個已登入帳號",
            ja: "\(totalCount) 件のアカウント",
            de: "\(totalCount) angemeldete Konten"
        )
    }
    public func computeStandbyBusyAccountWarning(badge: String, activeCount: Int) -> String {
        t(
            en: "Acct \(badge) already has \(activeCount) active",
            zhHans: "账号 \(badge) 已有 \(activeCount) 个活跃实例",
            zhHant: "帳號 \(badge) 已有 \(activeCount) 個活躍執行個體",
            ja: "アカウント \(badge) は \(activeCount) 件稼働中",
            de: "Konto \(badge) hat bereits \(activeCount) aktiv"
        )
    }
    public func computeStandbySwitchAccountPill(badge: String, balanceCU: Double?) -> String {
        if let balanceCU {
            let bal = String(format: "%.1f", balanceCU)
            return t(
                en: "Switch to \(badge) (\(bal) CU)",
                zhHans: "切至 \(badge)（\(bal) CU）",
                zhHant: "切至 \(badge)（\(bal) CU）",
                ja: "\(badge)（\(bal) CU）へ切替",
                de: "Zu \(badge) (\(bal) CU)"
            )
        }
        return t(
            en: "Switch to \(badge)",
            zhHans: "切至 \(badge)",
            zhHant: "切至 \(badge)",
            ja: "\(badge) へ切替",
            de: "Zu \(badge)"
        )
    }
    public var computeAccountDefaultBadge: String {
        t(en: "Default", zhHans: "默认", zhHant: "預設", ja: "既定", de: "Standard")
    }
    public var computeSetDefaultAccountAction: String {
        t(en: "Set as Default", zhHans: "设为默认", zhHant: "設為預設", ja: "既定に設定", de: "Als Standard")
    }
    public func computeSwitchAccountArmedSnipersWarning(slots: String) -> String {
        t(
            en: "Switching the default account will cancel armed sniping schedules on unbound slot(s): \(slots).",
            zhHans: "切换默认账号将取消以下未绑定账号机位的定时抢卡计划：\(slots)。",
            zhHant: "切換預設帳號將取消以下未綁定帳號機位的定時搶卡計畫：\(slots)。",
            ja: "既定アカウントを切り替えると、未指定スロットの待機中スケジュールがキャンセルされます：\(slots)。",
            de: "Beim Wechsel des Standardkontos werden geplante GPU-Suchen auf ungebundenen Slots abgebrochen: \(slots)."
        )
    }
    public var menuBarComputeSlotMetaSniping: String {
        t(en: "Sniping", zhHans: "抢卡中", zhHant: "搶卡中", ja: "待機中", de: "Suche")
    }
    public var menuBarComputeSlotMetaParked: String {
        t(en: "Parked", zhHans: "已停泊", zhHant: "已停泊", ja: "待機保活", de: "Geparkt")
    }
    public var menuBarComputeSlotMetaFailed: String {
        t(en: "Failed", zhHans: "启动失败", zhHant: "啟動失敗", ja: "失敗", de: "Fehlgeschlagen")
    }
    public func menuBarComputeSlotsOverflow(count: Int) -> String {
        t(
            en: "+\(count) more active",
            zhHans: "+\(count) 个更多活跃机位",
            zhHant: "+\(count) 個更多活躍機位",
            ja: "他 \(count) 件のアクティブスロット",
            de: "+\(count) weitere aktiv"
        )
    }
    public var computeAgentsOwnershipFailedFallback: String {
        t(
            en: "Could not bind local Coding Agents to this slot.",
            zhHans: "未能将本机 Coding Agents 绑定到此机位。",
            zhHant: "未能將本機 Coding Agents 綁定至此機位。",
            ja: "ローカル Coding Agents をこのスロットへバインドできませんでした。",
            de: "Lokale Coding Agents konnten nicht an diesen Slot gebunden werden."
        )
    }
}
