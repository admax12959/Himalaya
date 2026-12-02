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

    // MARK: - Modules & Shell
    public var menuWorkspace: String { t(en: "Workspace", zhHans: "工作区", zhHant: "工作區", ja: "ワークスペース", de: "Arbeitsbereich") }
    public var moduleProxy: String { t(en: "Proxy", zhHans: "代理", zhHant: "代理", ja: "プロキシ", de: "Proxy") }
    public var moduleAntigravity: String { "Antigravity" }
    public var moduleUsage: String { t(en: "Usage", zhHans: "用量", zhHant: "用量", ja: "使用量", de: "Nutzung") }
    public var moduleLogs: String { t(en: "Logs", zhHans: "日志", zhHant: "日誌", ja: "ログ", de: "Protokolle") }
    public var moduleSettings: String { t(en: "Settings", zhHans: "设置", zhHant: "設定", ja: "設定", de: "Einstellungen") }
    public var toggleSidebar: String { t(en: "Toggle Sidebar", zhHans: "展开 / 收起侧边栏", zhHant: "展開 / 收合側邊欄", ja: "サイドバーを切替", de: "Seitenleiste umschalten") }

    // MARK: - Menu Bar
    public var openHimalaya: String { t(en: "Open Himalaya", zhHans: "打开 Himalaya", zhHant: "開啟 Himalaya", ja: "Himalaya を開く", de: "Himalaya öffnen") }
    public var launchAntigravity: String { t(en: "Launch Antigravity", zhHans: "启动 Antigravity", zhHant: "啟動 Antigravity", ja: "Antigravity を起動", de: "Antigravity starten") }
    public var quitHimalaya: String { t(en: "Quit Himalaya", zhHans: "退出 Himalaya", zhHant: "結束 Himalaya", ja: "Himalaya を終了", de: "Himalaya beenden") }

    // MARK: - Proxy Hub Header & Modes
    public var modeManagedSingBox: String { t(en: "Managed sing-box", zhHans: "内置 sing-box", zhHant: "內建 sing-box", ja: "内蔵 sing-box", de: "Internes sing-box") }
    public var modeExternalProxy: String { t(en: "External Proxy", zhHans: "外部代理", zhHant: "外部代理", ja: "外部プロキシ", de: "Externer Proxy") }
    public var start: String { t(en: "Start", zhHans: "启动", zhHant: "啟動", ja: "開始", de: "Starten") }
    public var stop: String { t(en: "Stop", zhHans: "停止", zhHant: "停止", ja: "停止", de: "Stoppen") }
    public var statusOffline: String { t(en: "Offline", zhHans: "未连通", zhHant: "未連線", ja: "オフライン", de: "Offline") }
    public var statusStopped: String { t(en: "Stopped", zhHans: "已停止", zhHant: "已停止", ja: "停止中", de: "Gestoppt") }
    public var statusHTTPOnly: String { t(en: "HTTP Only", zhHans: "仅 HTTP", zhHant: "僅 HTTP", ja: "HTTP のみ", de: "Nur HTTP") }
    public var statusProbing: String { t(en: "Testing…", zhHans: "检测中…", zhHant: "檢測中…", ja: "確認中…", de: "Prüfe…") }
    public var statusPendingProbe: String { t(en: "Untested", zhHans: "待检测", zhHant: "待檢測", ja: "未確認", de: "Ungeprüft") }

    // MARK: - Managed sing-box
    public var installSingBox: String { t(en: "Install sing-box", zhHans: "安装 sing-box", zhHant: "安裝 sing-box", ja: "sing-box をインストール", de: "sing-box installieren") }
    public var importLocalSingBox: String { t(en: "Import Local sing-box", zhHans: "导入本机 sing-box", zhHant: "匯入本機 sing-box", ja: "ローカル sing-box を取込", de: "Lokales sing-box importieren") }
    public var sectionTemplate: String { t(en: "Template", zhHans: "模板", zhHant: "範本", ja: "テンプレート", de: "Vorlage") }
    public var sectionRoutingAndStartup: String { t(en: "Routing & Startup", zhHans: "路由与启动", zhHant: "路由與啟動", ja: "ルーティングと起動", de: "Routing & Start") }
    public var templateJsonLabel: String { t(en: "Template JSON", zhHans: "模板 JSON", zhHant: "範本 JSON", ja: "テンプレート JSON", de: "Vorlagen-JSON") }
    public var routingPolicy: String { t(en: "Routing", zhHans: "分流策略", zhHant: "分流策略", ja: "ルーティング", de: "Routing") }
    public var routingFailClosed: String { t(en: "2081 Fail-Closed", zhHans: "2081 Fail-Closed", zhHant: "2081 Fail-Closed", ja: "2081 Fail-Closed", de: "2081 Fail-Closed") }
    public var routingSmart: String { t(en: "2081 Smart Route", zhHans: "2081 智能分流", zhHant: "2081 智慧分流", ja: "2081 スマート", de: "2081 Smart-Routing") }
    public var editTemplateEllipsis: String { t(en: "Edit Template…", zhHans: "编辑模板…", zhHant: "編輯範本…", ja: "テンプレートを編集…", de: "Vorlage bearbeiten…") }
    public var sectionNodes: String { t(en: "Nodes / Subscription", zhHans: "节点 / 订阅", zhHant: "節點 / 訂閱", ja: "ノード / サブスクリプション", de: "Knoten / Abo") }
    public var nodeInputPlaceholder: String { t(en: "vless://... or https://...", zhHans: "vless://... 或 https://...", zhHant: "vless://... 或 https://...", ja: "vless://... または https://...", de: "vless://... oder https://...") }
    public var importAction: String { t(en: "Import", zhHans: "导入", zhHant: "匯入", ja: "インポート", de: "Importieren") }
    public var noNodesYet: String { t(en: "No nodes", zhHans: "暂无节点", zhHant: "尚無節點", ja: "ノードなし", de: "Keine Knoten") }
    public var sectionRuntimeConfig: String { t(en: "Startup Config", zhHans: "启动配置", zhHant: "啟動設定", ja: "起動構成", de: "Startkonfiguration") }
    public var viewEllipsis: String { t(en: "View…", zhHans: "查看…", zhHant: "檢視…", ja: "表示…", de: "Ansehen…") }
    public var compileAndVerify: String { t(en: "Build & Verify", zhHans: "生成并校验", zhHant: "產生並驗證", ja: "生成して検証", de: "Erstellen & Prüfen") }
    public var autoStartOnLogin: String { t(en: "Start on Login", zhHans: "开机自动启动", zhHant: "開機自動啟動", ja: "ログイン時に自動起動", de: "Bei Anmeldung starten") }
    public var resetDefault: String { t(en: "Reset Default", zhHans: "恢复默认", zhHant: "重設預設", ja: "デフォルトに戻す", de: "Zurücksetzen") }
    public var cancel: String { t(en: "Cancel", zhHans: "取消", zhHant: "取消", ja: "キャンセル", de: "Abbrechen") }
    public var save: String { t(en: "Save", zhHans: "保存", zhHant: "儲存", ja: "保存", de: "Sichern") }
    public var close: String { t(en: "Close", zhHans: "关闭", zhHant: "關閉", ja: "閉じる", de: "Schließen") }

    // MARK: - External Proxy
    public var sectionProxyNode: String { t(en: "Proxy Endpoint", zhHans: "代理节点", zhHant: "代理節點", ja: "プロキシノード", de: "Proxy-Endpunkt") }
    public var systemProxy: String { t(en: "System Proxy", zhHans: "系统代理", zhHant: "系統代理", ja: "システムプロキシ", de: "System-Proxy") }
    public var autoScan: String { t(en: "Auto Scan", zhHans: "自动扫描", zhHant: "自動掃描", ja: "自動スキャン", de: "Auto-Scan") }
    public var presetLabel: String { t(en: "Preset", zhHans: "预设", zhHant: "預設", ja: "プリセット", de: "Vorlage") }
    public var presetCustom: String { t(en: "Custom", zhHans: "自定义", zhHant: "自訂", ja: "カスタム", de: "Benutzerdefiniert") }
    public var portModeLabel: String { t(en: "Port Mode", zhHans: "端口模式", zhHant: "連接埠模式", ja: "ポート方式", de: "Port-Modus") }
    public var portModeMixed: String { t(en: "Mixed Port", zhHans: "混合端口", zhHant: "混合連接埠", ja: "混合ポート", de: "Gemischter Port") }
    public var portModeSplit: String { t(en: "Split Ports", zhHans: "分协议", zhHant: "分協定", ja: "プロトコル別", de: "Getrennte Ports") }
    public var hostLabel: String { t(en: "Address", zhHans: "地址", zhHant: "位址", ja: "アドレス", de: "Adresse") }
    public var portLabel: String { t(en: "Port", zhHans: "端口", zhHant: "連接埠", ja: "ポート", de: "Port") }
    public var noSystemProxyFound: String { t(en: "No active macOS system proxy found", zhHans: "未检测到开启的 macOS 系统代理", zhHant: "未偵測到啟用的 macOS 系統代理", ja: "有効な macOS システムプロキシが見つかりません", de: "Kein aktiver macOS-Systemproxy gefunden") }
    public var noLocalProxyFound: String { t(en: "No local SOCKS5 proxy detected", zhHans: "未扫描到本机 SOCKS5 代理端口", zhHant: "未掃描到本機 SOCKS5 代理連接埠", ja: "ローカル SOCKS5 プロキシが見つかりません", de: "Kein lokaler SOCKS5-Proxy gefunden") }
    public var httpOnlyWarning: String { t(en: "Port is HTTP-only; configure a SOCKS5 or mixed port", zhHans: "当前端口为纯 HTTP，请使用 SOCKS5 或混合端口", zhHant: "目前連接埠為純 HTTP，請使用 SOCKS5 或混合連接埠", ja: "HTTP 専用ポートです。SOCKS5 または混合ポートを設定してください", de: "Nur-HTTP-Port erkannt; SOCKS5- oder gemischter Port erforderlich") }
    public var probeAuthRequired: String { t(en: "SOCKS5 proxy requires authentication, which is not supported", zhHans: "SOCKS5 代理要求鉴权，当前模式暂不支持", zhHant: "SOCKS5 代理要求驗證，目前模式暫不支援", ja: "SOCKS5 プロキシが認証を要求しています（未対応）", de: "SOCKS5-Proxy erfordert Authentifizierung (nicht unterstützt)") }
    public var chooseDetectedProxy: String { t(en: "Choose Proxy", zhHans: "选择代理", zhHant: "選擇代理", ja: "プロキシを選択", de: "Proxy wählen") }
    public var probeModeLabel: String { t(en: "Check Mode", zhHans: "检测模式", zhHant: "檢測模式", ja: "確認モード", de: "Prüfmodus") }
    public var probeModeManual: String { t(en: "Manual", zhHans: "手动", zhHant: "手動", ja: "手動", de: "Manuell") }
    public var probeModeAuto: String { t(en: "Auto", zhHans: "自动", zhHant: "自動", ja: "自動", de: "Auto") }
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

    // MARK: - Antigravity
    public var launch: String { t(en: "Launch", zhHans: "启动", zhHant: "啟動", ja: "起動", de: "Starten") }
    public var downloadAntigravity: String { t(en: "Download Antigravity", zhHans: "下载 Antigravity", zhHant: "下載 Antigravity", ja: "Antigravity をダウンロード", de: "Antigravity laden") }
    public var installViaHomebrew: String { t(en: "Install with Homebrew", zhHans: "Homebrew 安装", zhHant: "Homebrew 安裝", ja: "Homebrew でインストール", de: "Mit Homebrew installieren") }
    public var rescan: String { t(en: "Rescan", zhHans: "重新扫描", zhHant: "重新掃描", ja: "再スキャン", de: "Erneut suchen") }
    public var sectionRunMode: String { t(en: "Runtime Mode", zhHans: "运行方式", zhHant: "執行方式", ja: "実行方式", de: "Ausführungsmodus") }
    public var engineIsolatedCopy: String { t(en: "Isolated Copy", zhHans: "隔离副本", zhHant: "隔離副本", ja: "隔離コピー", de: "Isolierte Kopie") }
    public var engineDirectOriginal: String { t(en: "Direct Original", zhHans: "原版直启", zhHant: "原版直啟", ja: "オリジナル直起動", de: "Direktstart") }
    public var sourceAppLabel: String { t(en: "Source App", zhHans: "源应用", zhHant: "來源應用", ja: "ソースアプリ", de: "Quell-App") }
    public var runtimeCopyLabel: String { t(en: "Runtime Copy", zhHans: "隔离副本", zhHant: "隔離副本", ja: "ランタイムコピー", de: "Laufzeitkopie") }
    public var buildCopy: String { t(en: "Build Copy", zhHans: "构建副本", zhHant: "建置副本", ja: "コピーを構築", de: "Kopie erstellen") }
    public var rebuildCopy: String { t(en: "Rebuild Copy", zhHans: "重建副本", zhHant: "重建副本", ja: "コピーを再構築", de: "Kopie neu bauen") }
    public var notBuiltYet: String { t(en: "Not built", zhHans: "未构建", zhHant: "未建置", ja: "未構築", de: "Nicht erstellt") }
    public var runtimeCopyReady: String { t(en: "Ready", zhHans: "已就绪", zhHant: "已就緒", ja: "準備完了", de: "Bereit") }
    public var runtimeCopyNeedsUpdate: String { t(en: "Update Needed", zhHans: "需更新", zhHant: "需更新", ja: "更新が必要", de: "Update nötig") }
    public var revealInFinder: String { t(en: "Reveal in Finder", zhHans: "在 Finder 中显示", zhHant: "在 Finder 中顯示", ja: "Finder で表示", de: "Im Finder zeigen") }
    public var viewLogs: String { t(en: "View Logs", zhHans: "查看日志", zhHant: "檢視日誌", ja: "ログを表示", de: "Protokolle") }
    public var dismiss: String { t(en: "Dismiss", zhHans: "关闭", zhHant: "關閉", ja: "閉じる", de: "Schließen") }
    public var sectionSecurity: String { t(en: "Protection", zhHans: "安全防护", zhHant: "安全防護", ja: "セキュリティ保護", de: "Schutz") }
    public var preLaunchGate: String { t(en: "Pre-Launch Gate", zhHans: "启动前门禁", zhHant: "啟動前門禁", ja: "起動前ゲート", de: "Start-Gate") }
    public var preLaunchGateDemo: String { t(en: "Verifies SOCKS5 proxy handshake before exec. Fails closed if proxy is unreachable.", zhHans: "启动前校验 SOCKS5 代理握手；不通时自动拒启，杜绝裸连泄漏。", zhHant: "啟動前驗證 SOCKS5 代理握手；不通時自動拒啟，杜絕直連外洩。", ja: "起動前に SOCKS5 ハンドシェイクを検証し、未接続時はフェイルクローズで遮断します。", de: "Prüft den SOCKS5-Handshake vor dem Start und blockiert bei Ausfall Fail-Closed.") }
    public var blockUDP: String { t(en: "Block UDP / QUIC", zhHans: "阻断 UDP / QUIC", zhHant: "阻斷 UDP / QUIC", ja: "UDP / QUIC を遮断", de: "UDP / QUIC blockieren") }
    public var blockUDPDemo: String { t(en: "Returns EACCES on non-loopback UDP and disables Chromium QUIC / WebRTC UDP.", zhHans: "对外部 UDP 硬返回 EACCES，并自动关闭 Chromium QUIC 与非代理 WebRTC UDP。", zhHant: "對外部 UDP 硬回傳 EACCES，並自動關閉 Chromium QUIC 與非代理 WebRTC UDP。", ja: "外部 UDP に EACCES を返し、Chromium の QUIC と非プロキシ WebRTC UDP を無効化します。", de: "Blockiert externes UDP mit EACCES und deaktiviert Chromium QUIC & WebRTC-UDP.") }
    public var guardOriginalApp: String { t(en: "Guard Original Launch", zhHans: "守护原版误启", zhHant: "守護原版誤啟", ja: "原本の誤起動をガード", de: "Original-App schützen") }
    public var guardOriginalDemo: String { t(en: "Detects accidental direct launch of the unproxied original app and redirects to the isolated copy.", zhHans: "检测到直接误启原版应用时自动拦截并改由隔离副本安全拉起。", zhHant: "偵測到直接誤啟原版應用時自動攔截並改由隔離副本安全啟動。", ja: "未プロキシの原本アプリの誤起動を検知し、隔離コピーへ安全に切り替えます。", de: "Erkennt versehentlichen Direktstart der Original-App und leitet auf die isolierte Kopie um.") }

    // MARK: - Antigravity Launch Diagnostics & Stepper
    public var originalAppRunningConflict: String {
        t(
            en: "Original Antigravity is running. Electron's single-instance lock will hijack the launch and exit immediately. Quit the original app first, then launch from Himalaya.",
            zhHans: "检测到原版 Antigravity 正在运行，Electron 单实例锁会接管请求导致隔离副本秒退。请先退出原版应用，再从 Himalaya 启动。",
            zhHant: "偵測到原版 Antigravity 正在執行，Electron 單實例鎖會接管請求導致隔離副本秒退。請先結束原版應用，再從 Himalaya 啟動。",
            ja: "原本の Antigravity が起動中です。Electron の単一インスタンスロックにより隔離コピーが即終了します。先に原本を終了してから Himalaya から起動してください。",
            de: "Die Original-App Antigravity läuft bereits. Die Electron-Einzelinstanzsperre übernimmt den Start und beendet die isolierte Kopie sofort. Beenden Sie zuerst das Original."
        )
    }

    public var isolatedCopyEarlyExit: String {
        t(
            en: "Isolated Antigravity exited unexpectedly right after launch. Check Logs or rebuild the isolated copy.",
            zhHans: "隔离副本启动后异常提前退出，请查看日志排查原因或尝试重建隔离副本。",
            zhHant: "隔離副本啟動後異常提前結束，請檢視日誌排查原因或嘗試重建隔離副本。",
            ja: "隔離コピーが起動直後に予期せず終了しました。ログを確認するかコピーを再構築してください。",
            de: "Die isolierte Kopie wurde direkt nach dem Start unerwartet beendet. Prüfen Sie die Protokolle oder bauen Sie die Kopie neu."
        )
    }

    public var operationBuildCopyTitle: String { t(en: "Building Isolated Copy", zhHans: "正在构建隔离副本", zhHant: "正在建置隔離副本", ja: "隔離コピーを構築中", de: "Isolierte Kopie wird erstellt") }
    public var operationBuildCopyDoneTitle: String { t(en: "Isolated Copy Ready", zhHans: "隔离副本已就绪", zhHant: "隔離副本已就緒", ja: "隔離コピー構築完了", de: "Isolierte Kopie bereit") }
    public var operationBuildCopyFailedTitle: String { t(en: "Copy Build Failed", zhHans: "隔离副本构建失败", zhHant: "隔離副本建置失敗", ja: "コピー構築に失敗", de: "Erstellung fehlgeschlagen") }
    public var operationCleanBuildTitle: String { t(en: "Clean Building Isolated Copy", zhHans: "正在干净重建隔离副本", zhHant: "正在乾淨重建隔離副本", ja: "隔離コピーをクリーンビルド中", de: "Sauberer Neuaufbau läuft") }
    public var operationCleanBuildDoneTitle: String { t(en: "Clean Build Complete", zhHans: "干净重建已完成", zhHant: "乾淨重建已完成", ja: "クリーンビルド完了", de: "Sauberer Neuaufbau abgeschlossen") }
    public var operationCleanBuildFailedTitle: String { t(en: "Clean Build Failed", zhHans: "干净重建失败", zhHant: "乾淨重建失敗", ja: "クリーンビルドに失敗", de: "Sauberer Neuaufbau fehlgeschlagen") }
    public var operationUninstallTitle: String { t(en: "Uninstalling Isolated Runtime", zhHans: "正在卸载隔离运行时", zhHant: "正在解除安裝隔離執行環境", ja: "隔離ランタイムを削除中", de: "Isolierte Laufzeit wird entfernt") }
    public var operationUninstallDoneTitle: String { t(en: "Isolated Runtime Removed", zhHans: "隔离运行时已卸载", zhHant: "隔離執行環境已移除", ja: "隔離ランタイム削除完了", de: "Isolierte Laufzeit entfernt") }
    public var operationUninstallFailedTitle: String { t(en: "Uninstall Incomplete", zhHans: "卸载未完成", zhHant: "解除安裝未完成", ja: "削除が未完了です", de: "Entfernung unvollständig") }
    public var operationForceUninstallTitle: String { t(en: "Force Uninstalling Runtime", zhHans: "正在强制卸载隔离运行时", zhHant: "正在強制解除安裝隔離環境", ja: "隔離ランタイムを強制削除中", de: "Erzwungene Entfernung läuft") }
    public var operationForceUninstallDoneTitle: String { t(en: "Force Uninstall Complete", zhHans: "已强制卸载隔离运行时", zhHant: "已強制移除隔離執行環境", ja: "強制削除が完了しました", de: "Erzwungene Entfernung abgeschlossen") }
    public var operationForceUninstallFailedTitle: String { t(en: "Force Uninstall Failed", zhHans: "强制卸载失败", zhHant: "強制解除安裝失敗", ja: "強制削除に失敗", de: "Erzwungene Entfernung fehlgeschlagen") }
    public var operationLaunchTitle: String { t(en: "Launching Antigravity", zhHans: "正在启动 Antigravity", zhHant: "正在啟動 Antigravity", ja: "Antigravity を起動中", de: "Antigravity wird gestartet") }
    public var operationLaunchDoneTitle: String { t(en: "Antigravity Running", zhHans: "Antigravity 已启动", zhHant: "Antigravity 已啟動", ja: "Antigravity 起動完了", de: "Antigravity gestartet") }
    public var operationLaunchFailedTitle: String { t(en: "Launch Stopped", zhHans: "启动未完成", zhHant: "啟動未完成", ja: "起動が中断されました", de: "Start abgebrochen") }

    public var stepBuildPurgingExisting: String { t(en: "Stop isolated app & purge previous artifacts", zhHans: "停止隔离进程并清空旧副本与运行态", zhHant: "停止隔離行程並清空舊副本與執行態", ja: "隔離プロセスを停止し旧成果物を削除", de: "Isolierte App stoppen & alte Daten leeren") }
    public var stepBuildStagingCopy: String { t(en: "Copy source app to staging", zhHans: "拷贝源应用至暂存区", zhHant: "拷貝來源應用至暫存區", ja: "ソースアプリを一時領域へコピー", de: "Quell-App in Staging kopieren") }
    public var stepBuildInstallingPayloads: String { t(en: "Inject proxy library & gate launcher", zhHans: "注入代理库与门禁启动器", zhHant: "注入代理程式庫與門禁啟動器", ja: "プロキシとゲート起動器を注入", de: "Proxy-Bibliothek & Gate injizieren") }
    public var stepBuildRewritingPlists: String { t(en: "Write manifest & disable auto-update", zhHans: "写入版本清单并移除自更新", zhHant: "寫入版本清單並移除自動更新", ja: "マニフェスト書込・自動更新無効化", de: "Manifest schreiben & Auto-Update aus") }
    public var stepBuildSigning: String { t(en: "Re-sign binaries & entitlements", zhHans: "重签二进制与权限", zhHant: "重簽二進位檔與權限", ja: "バイナリと権限を再署名", de: "Binärdateien & Rechte signieren") }
    public var stepBuildVerifying: String { t(en: "Verify signature & entitlements", zhHans: "校验签名与权限完整性", zhHant: "驗證簽章與權限完整性", ja: "署名と権限の整合性を検証", de: "Signatur & Rechte prüfen") }
    public var stepBuildSwapping: String { t(en: "Atomically swap isolated copy", zhHans: "原子切换隔离副本", zhHant: "原子切換隔離副本", ja: "隔離コピーをアトミック切替", de: "Isolierte Kopie atomar aktivieren") }

    public var stepUninstallTerminate: String { t(en: "Stop running isolated instance(s)", zhHans: "停止运行中的隔离副本进程", zhHant: "停止執行中的隔離副本行程", ja: "稼働中の隔離インスタンスを停止", de: "Laufende isolierte Instanzen stoppen") }
    public var stepUninstallForceKill: String { t(en: "Force terminate isolated instance(s)", zhHans: "强制终止隔离副本进程", zhHant: "強制終止隔離副本行程", ja: "隔離インスタンスを強制終了", de: "Isolierte Instanzen erzwingend beenden") }
    public var stepUninstallBundle: String { t(en: "Remove isolated .app & staging folders", zhHans: "移除隔离副本与残留暂存目录", zhHant: "移除隔離副本與殘留暫存目錄", ja: "隔離 .app と一時フォルダを削除", de: "Isolierte .app & Staging entfernen") }
    public var stepUninstallState: String { t(en: "Clear transient runtime state files", zhHans: "清理运行态代理与遥测文件", zhHant: "清理執行態代理與遙測檔案", ja: "ランタイム一時状態ファイルを削除", de: "Temporäre Laufzeitdateien bereinigen") }
    public var stepUninstallVerify: String { t(en: "Verify clean state", zhHans: "校验清理完整性", zhHant: "驗證清理完整性", ja: "クリーン状態を検証", de: "Bereinigung verifizieren") }

    public var stepLaunchConflictCheck: String { t(en: "Check original instance lock", zhHans: "检查原版单实例冲突", zhHant: "檢查原版單實例衝突", ja: "原本の単一インスタンス確認", de: "Original-Instanzsperre prüfen") }
    public var stepLaunchGateProbe: String { t(en: "Pre-launch SOCKS5 gate probe", zhHans: "启动前 SOCKS5 门禁探测", zhHant: "啟動前 SOCKS5 門禁探測", ja: "起動前 SOCKS5 ゲート検証", de: "SOCKS5-Start-Gate prüfen") }
    public var stepLaunchRuntimeCheck: String { t(en: "Verify copy freshness & signature", zhHans: "校验隔离副本新鲜度与签名", zhHant: "驗證隔離副本新鮮度與簽章", ja: "隔離コピーの鮮度と署名を確認", de: "Kopie & Signatur prüfen") }
    public var stepLaunchSpawn: String { t(en: "Write hot config & launch app", zhHans: "写入热配置并拉起应用", zhHant: "寫入熱設定並啟動應用", ja: "設定書込とアプリ起動", de: "Konfiguration schreiben & starten") }
    public var stepLaunchLiveness: String { t(en: "Verify process liveness & gate", zhHans: "进程存活与门禁复核", zhHant: "行程存活與門禁複核", ja: "プロセス生存とゲート再確認", de: "Prozessstatus & Gate prüfen") }

    public var stepDetailNoConflict: String { t(en: "No conflict", zhHans: "无冲突", zhHant: "無衝突", ja: "競合なし", de: "Kein Konflikt") }
    public var stepDetailGateDisabled: String { t(en: "Gate off", zhHans: "门禁关闭", zhHant: "門禁關閉", ja: "ゲート無効", de: "Gate aus") }
    public var stepDetailDirectMode: String { t(en: "Direct mode", zhHans: "原版直启", zhHant: "原版直啟", ja: "直起動モード", de: "Direktmodus") }
    public var stepDetailUpToDate: String { t(en: "Up to date", zhHans: "已最新", zhHant: "已最新", ja: "最新", de: "Aktuell") }
    public var stepDetailAutoRebuilding: String { t(en: "Auto-rebuilding…", zhHans: "自动重建中…", zhHant: "自動重建中…", ja: "自動再構築中…", de: "Wird neu gebaut…") }
    public var stepDetailRebuilt: String { t(en: "Rebuilt", zhHans: "已重建", zhHant: "已重建", ja: "再構築完了", de: "Neu gebaut") }
    public var stepDetailAlive: String { t(en: "Running", zhHans: "运行正常", zhHant: "執行正常", ja: "正常稼働", de: "Läuft") }
    public var stepDetailClean: String { t(en: "Clean", zhHans: "已清空", zhHant: "已清空", ja: "クリーン", de: "Sauber") }
    public var stepDetailSkipped: String { t(en: "Kept", zhHans: "保留", zhHant: "保留", ja: "保持", de: "Beibehalten") }

    // MARK: - Antigravity Maintenance, Clean Build & Uninstall
    public var runtimeMoreActionsHelp: String { t(en: "Clean Build & Uninstall", zhHans: "干净重建与卸载选项", zhHant: "乾淨重建與解除安裝選項", ja: "クリーンビルドと削除メニュー", de: "Sauberer Neuaufbau & Entfernen") }
    public var cleanBuildCopy: String { t(en: "Clean Build", zhHans: "干净重建（Clean Build）", zhHant: "乾淨重建（Clean Build）", ja: "クリーンビルド", de: "Sauber neu bauen") }
    public var uninstallRuntimeMenuItem: String { t(en: "Uninstall & Clean…", zhHans: "卸载与清理…", zhHant: "解除安裝與清理…", ja: "アンインストールとクリーン…", de: "Deinstallieren & Bereinigen…") }
    public var forceUninstallMenuItem: String { t(en: "Force Uninstall", zhHans: "一键强制卸载", zhHant: "一鍵強制解除安裝", ja: "強制アンインストール", de: "Entfernung erzwingen") }

    public var uninstallSheetTitle: String { t(en: "Uninstall Isolated Runtime", zhHans: "卸载隔离运行时", zhHant: "解除安裝隔離執行環境", ja: "隔離ランタイムのアンインストール", de: "Isolierte Laufzeit entfernen") }
    public var uninstallScanningLabel: String { t(en: "Scanning runtime artifacts…", zhHans: "正在盘点隔离产物…", zhHant: "正在盤點隔離產物…", ja: "ランタイム成果物をスキャン中…", de: "Laufzeit-Artefakte werden geprüft…") }
    public var uninstallRunningWarningPrefix: String { t(en: "Running isolated instance detected", zhHans: "检测到正在运行的隔离副本", zhHant: "偵測到正在執行的隔離副本", ja: "稼働中の隔離インスタンスを検出", de: "Laufende isolierte Instanz erkannt") }
    public var uninstallSectionRemove: String { t(en: "To Remove", zhHans: "将要删除", zhHant: "將要刪除", ja: "削除対象", de: "Wird entfernt") }
    public var uninstallSectionProtected: String { t(en: "Protected · Never Touched", zhHans: "受保护 · 绝不删除", zhHant: "受保護 · 絕不刪除", ja: "保護対象・削除されません", de: "Geschützt · Unberührt") }
    public var uninstallGroupBundleTitle: String { t(en: "Isolated Runtime Copy", zhHans: "隔离运行时副本", zhHant: "隔離執行環境副本", ja: "隔離ランタイムコピー", de: "Isolierte Laufzeitkopie") }
    public var uninstallGroupStateTitle: String { t(en: "Transient Runtime State", zhHans: "运行态代理与遥测文件", zhHant: "執行態代理與遙測檔案", ja: "一時ランタイム状態ファイル", de: "Temporäre Laufzeitdateien") }
    public var uninstallProtectedOriginalApp: String { t(en: "Original Antigravity App", zhHans: "原版 Antigravity 应用", zhHant: "原版 Antigravity 應用", ja: "原本の Antigravity アプリ", de: "Original-App Antigravity") }
    public var uninstallProtectedUserData: String { t(en: "Antigravity User Data & Sign-in", zhHans: "Antigravity 用户数据与登录态", zhHant: "Antigravity 使用者資料與登入態", ja: "Antigravity ユーザーデータとログイン情報", de: "Antigravity-Nutzerdaten & Anmeldung") }
    public var uninstallProtectedProxyConfig: String { t(en: "Himalaya Proxy Config & sing-box", zhHans: "Himalaya 代理配置与 sing-box", zhHant: "Himalaya 代理設定與 sing-box", ja: "Himalaya プロキシ設定と sing-box", de: "Himalaya-Proxy-Konfiguration & sing-box") }
    public var uninstallConfirmButton: String { t(en: "Uninstall Selected", zhHans: "确认卸载所选项", zhHant: "確認移除所選項", ja: "選択項目を削除", de: "Auswahl entfernen") }
    public var uninstallNothingToRemove: String { t(en: "No isolated artifacts on disk", zhHans: "磁盘上无隔离产物", zhHant: "磁碟上無隔離產物", ja: "削除対象の成果物はありません", de: "Keine isolierten Artefakte vorhanden") }

    public var forceUninstallSheetTitle: String { t(en: "Force Uninstall Isolated Runtime", zhHans: "一键强制卸载隔离运行时", zhHant: "一鍵強制移除隔離執行環境", ja: "隔離ランタイムを強制アンインストール", de: "Entfernung der Laufzeit erzwingen") }
    public var forceUninstallActionKill: String { t(en: "Force-terminate running isolated Antigravity process(es) (SIGTERM → SIGKILL)", zhHans: "强制终止所有运行中的隔离副本进程（优雅退出超时即强杀）", zhHant: "強制終止所有執行中的隔離副本行程（逾時即強殺）", ja: "稼働中の隔離コピープロセスを強制終了（SIGTERM → SIGKILL）", de: "Laufende isolierte Prozesse zwangsweise beenden (SIGTERM → SIGKILL)") }
    public var forceUninstallActionPurge: String { t(en: "Force-delete isolated Antigravity.app, .staging-* folders, proxy.env, telemetry token/socket & gate-last-error.json", zhHans: "强力清除隔离 Antigravity.app、残留 .staging-*、proxy.env、遥测令牌/Socket 与门禁错误记录", zhHant: "強力清除隔離 Antigravity.app、殘留 .staging-*、proxy.env、遙測權杖/Socket 與門禁錯誤紀錄", ja: "隔離 Antigravity.app・.staging-*・proxy.env・テレメトリ・ゲートエラー記録を強制削除", de: "Isolierte App, .staging-*, proxy.env, Telemetrie & Gate-Fehlerdatei zwangsweise löschen") }
    public var forceUninstallActionProtected: String { t(en: "Original Antigravity.app, user data, and Himalaya proxy config remain untouched", zhHans: "原版 Antigravity.app、用户数据与 Himalaya 代理配置保持原样绝不触碰", zhHant: "原版 Antigravity.app、使用者資料與 Himalaya 代理設定保持原樣絕不觸碰", ja: "原本の Antigravity.app・ユーザーデータ・プロキシ設定には一切触れません", de: "Original-App, Nutzerdaten und Proxy-Konfiguration bleiben unberührt") }
    public var forceUninstallConfirmButton: String { t(en: "Force Uninstall Now", zhHans: "确认强制卸载", zhHant: "確認強制解除安裝", ja: "今すぐ強制削除", de: "Jetzt zwangsweise entfernen") }

    public func buildStageTitle(_ stage: RuntimeBuildStage) -> String {
        switch stage {
        case .purgingExisting: return stepBuildPurgingExisting
        case .stagingCopy: return stepBuildStagingCopy
        case .installingPayloads: return stepBuildInstallingPayloads
        case .rewritingPlists: return stepBuildRewritingPlists
        case .signing: return stepBuildSigning
        case .verifying: return stepBuildVerifying
        case .swapping: return stepBuildSwapping
        }
    }

    public func uninstallStageTitle(_ stage: RuntimeUninstallStage, force: Bool) -> String {
        switch stage {
        case .terminatingProcesses:
            return force ? stepUninstallForceKill : stepUninstallTerminate
        case .removingRuntimeBundle:
            return stepUninstallBundle
        case .removingRuntimeState:
            return stepUninstallState
        case .verifyingClean:
            return stepUninstallVerify
        }
    }

    public func freshnessReasonSummary(_ reason: RuntimeFreshnessReason) -> String {
        switch reason {
        case .upToDate:
            return t(en: "Up to date and signature verified", zhHans: "已最新且签名校验通过", zhHant: "已最新且簽章驗證通過", ja: "最新・署名検証済み", de: "Aktuell und Signatur verifiziert")
        case .notBuilt:
            return t(en: "Isolated copy not built yet", zhHans: "尚未构建隔离副本", zhHant: "尚未建置隔離副本", ja: "隔離コピー未構築", de: "Isolierte Kopie noch nicht erstellt")
        case .manifestMissingOrCorrupt:
            return t(en: "Manifest missing or outdated — rebuild recommended", zhHans: "构建清单缺失或已过期，建议重建", zhHant: "建置清單缺失或已過期，建議重建", ja: "マニフェスト欠落または旧形式（再構築推奨）", de: "Manifest fehlt oder veraltet – Neuaufbau empfohlen")
        case .sourceAppChanged:
            return t(en: "Source Antigravity app changed — rebuild needed", zhHans: "源 Antigravity 应用已更新，需要重建", zhHant: "來源 Antigravity 應用已更新，需要重建", ja: "ソース Antigravity が更新されました（再構築が必要）", de: "Quell-App wurde geändert – Neuaufbau erforderlich")
        case .hostAppUpdated:
            return t(en: "Himalaya updated — rebuild needed", zhHans: "Himalaya 版本已更新，需要重建", zhHant: "Himalaya 版本已更新，需要重建", ja: "Himalaya が更新されました（再構築が必要）", de: "Himalaya wurde aktualisiert – Neuaufbau erforderlich")
        case .payloadsChanged:
            return t(en: "C11 proxy engine changed — rebuild needed", zhHans: "C11 代理引擎已变更，需要重建", zhHant: "C11 代理引擎已變更，需要重建", ja: "C11 プロキシエンジンが変更されました（再構築が必要）", de: "C11-Proxy-Engine geändert – Neuaufbau erforderlich")
        case .executableMissing:
            return t(en: "Isolated executable missing — Clean Build recommended", zhHans: "隔离副本可执行文件缺失，建议干净重建", zhHant: "隔離副本可執行檔缺失，建議乾淨重建", ja: "実行ファイル欠落（クリーンビルド推奨）", de: "Ausführbare Datei fehlt – sauberer Neuaufbau empfohlen")
        case .entitlementsDrifted:
            return t(en: "Entitlements drifted — rebuild needed", zhHans: "权限声明不一致，需要重建", zhHant: "權限宣告不一致，需要重建", ja: "エンタイトルメント不一致（再構築が必要）", de: "Entitlements weichen ab – Neuaufbau erforderlich")
        case .signatureInvalid:
            return t(en: "Code signature invalid — Clean Build recommended", zhHans: "代码签名校验失败，建议干净重建", zhHant: "程式碼簽章驗證失敗，建議乾淨重建", ja: "コード署名が無効（クリーンビルド推奨）", de: "Codesignatur ungültig – sauberer Neuaufbau empfohlen")
        }
    }

    public func localizedMaintenanceError(_ error: any Error) -> String {
        if let maintenanceError = error as? RuntimeMaintenanceError {
            switch maintenanceError {
            case .processesStillRunning(let pids):
                let pidList = pids.map(String.init).joined(separator: ", ")
                return t(
                    en: "Isolated Antigravity process(es) did not exit gracefully (PID \(pidList)). Use Force Uninstall to terminate and remove.",
                    zhHans: "隔离副本进程未能优雅退出（PID \(pidList)），请点击「一键强制卸载」强杀并清理。",
                    zhHant: "隔離副本行程未能優雅結束（PID \(pidList)），請點擊「一鍵強制解除安裝」強殺並清理。",
                    ja: "隔離プロセスが正常終了しませんでした（PID \(pidList)）。強制アンインストールで終了・削除してください。",
                    de: "Isolierte Prozesse konnten nicht regulär beendet werden (PID \(pidList)). Nutzen Sie „Entfernung erzwingen“."
                )
            case .symlinkEscapeDetected(let path):
                return t(
                    en: "Blocked unsafe symbolic link target: \(path). Use Force Uninstall to unlink safely.",
                    zhHans: "检测到异常符号链接已安全拦截（\(path)），如需安全断链清理请使用「一键强制卸载」。",
                    zhHant: "偵測到異常符號連結已安全攔截（\(path)），如需安全斷鏈清理請使用「一鍵強制解除安裝」。",
                    ja: "安全でないシンボリックリンクを遮断しました（\(path)）。強制アンインストールで安全に解除できます。",
                    de: "Unsicherer Symlink blockiert: \(path). Mit „Entfernung erzwingen“ sicher aufheben."
                )
            case .pathGuardRejected(let path, _):
                return t(
                    en: "Safety boundary rejected path outside Himalaya's managed scope: \(path)",
                    zhHans: "安全边界已拦截越界路径（受保护目录绝不触碰）：\(path)",
                    zhHant: "安全邊界已攔截越界路徑（受保護目錄絕不觸碰）：\(path)",
                    ja: "安全境界により管理範囲外のパスを遮断しました：\(path)",
                    de: "Sicherheitsgrenze hat Pfad außerhalb des verwalteten Bereichs blockiert: \(path)"
                )
            case .removalFailed(let path, let detail):
                return t(
                    en: "Failed removing \(path): \(detail)",
                    zhHans: "移除 \(path) 失败：\(detail)",
                    zhHant: "移除 \(path) 失敗：\(detail)",
                    ja: "\(path) の削除に失敗しました：\(detail)",
                    de: "Entfernen von \(path) fehlgeschlagen: \(detail)"
                )
            case .verificationFailed(let paths):
                let joined = paths.joined(separator: ", ")
                return t(
                    en: "Cleanup incomplete — remaining item(s): \(joined). Try Force Uninstall.",
                    zhHans: "清理未完全结束，仍有残留项：\(joined)，建议尝试「一键强制卸载」。",
                    zhHant: "清理未完全結束，仍有殘留項：\(joined)，建議嘗試「一鍵強制解除安裝」。",
                    ja: "削除が完了していません。残存項目：\(joined)。強制アンインストールをお試しください。",
                    de: "Bereinigung unvollständig – verbleibende Einträge: \(joined). Versuchen Sie „Entfernung erzwingen“."
                )
            }
        }
        if let builderError = error as? RuntimeBuilderError {
            switch builderError {
            case .missingSourceApp(let path):
                return t(
                    en: "Source Antigravity app not found: \(path)",
                    zhHans: "未找到源 Antigravity 应用：\(path)",
                    zhHant: "找不到來源 Antigravity 應用：\(path)",
                    ja: "ソース Antigravity アプリが見つかりません：\(path)",
                    de: "Quell-App Antigravity nicht gefunden: \(path)"
                )
            case .missingPayloads:
                return t(
                    en: "Missing Himalaya C11 engine payloads (libhimalaya_proxy.dylib / HimalayaGateLauncher).",
                    zhHans: "缺少 Himalaya C11 代理引擎组件（libhimalaya_proxy.dylib / HimalayaGateLauncher）。",
                    zhHant: "缺少 Himalaya C11 代理引擎元件（libhimalaya_proxy.dylib / HimalayaGateLauncher）。",
                    ja: "Himalaya C11 エンジンコンポーネントが見つかりません。",
                    de: "Himalaya C11-Engine-Komponenten fehlen."
                )
            case .missingBundleExecutable(let path):
                return t(
                    en: "Missing executable in app bundle: \(path)",
                    zhHans: "应用包缺少可执行文件：\(path)",
                    zhHant: "應用封裝缺少可執行檔：\(path)",
                    ja: "アプリバンドルに実行ファイルが見つかりません：\(path)",
                    de: "Ausführbare Datei im App-Bundle fehlt: \(path)"
                )
            case .stageFailed(let stage, let detail):
                return "\(buildStageTitle(stage)): \(detail)"
            }
        }
        return error.localizedDescription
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
        case .internetFailed:
            return t(
                en: "Pre-launch gate blocked: proxy internet connectivity check failed.",
                zhHans: "启动前门禁已拦截：代理出口连通性检查未通过。",
                zhHant: "啟動前門禁已攔截：代理出口連線檢查未通過。",
                ja: "起動前ゲートが遮断しました：プロキシ経由の接続確認に失敗しました。",
                de: "Start-Gate blockiert: Internet-Konnektivitätsprüfung über Proxy fehlgeschlagen."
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

    public func gateLastErrorLocalized(reason: String, host: String, port: Int, fallback: String) -> String {
        switch reason {
        case "no_socks_port":
            return t(
                en: "Gate blocked: no SOCKS5 port configured in proxy.env.",
                zhHans: "门禁拦截：未配置有效的 SOCKS5 端口。",
                zhHant: "門禁攔截：未設定有效的 SOCKS5 連接埠。",
                ja: "ゲート遮断：有効な SOCKS5 ポートが設定されていません。",
                de: "Gate blockiert: Kein gültiger SOCKS5-Port konfiguriert."
            )
        case "unreachable":
            return gateBlockedReason(.unreachable, host: host, port: port)
        case "http_only":
            return gateBlockedReason(.httpOnlyPort, host: host, port: port)
        case "auth_required":
            return gateBlockedReason(.authRequired, host: host, port: port)
        case "target_missing":
            return t(
                en: "Isolated runtime executable is missing. Rebuild the isolated copy.",
                zhHans: "隔离副本缺少真实可执行文件，请点击「重建副本」修复。",
                zhHant: "隔離副本缺少真實可執行檔，請點擊「重建副本」修復。",
                ja: "隔離コピーの実行ファイルが見つかりません。コピーを再構築してください。",
                de: "Ausführbare Datei der isolierten Kopie fehlt. Bitte Kopie neu bauen."
            )
        case "exec_failed":
            return t(
                en: "Failed to execute isolated Antigravity binary. Rebuild the isolated copy.",
                zhHans: "拉起隔离副本真实二进制失败，请检查日志或重建副本。",
                zhHant: "啟動隔離副本真實二進位檔失敗，請檢視日誌或重建副本。",
                ja: "隔離コピーのバイナリ実行に失敗しました。ログを確認するか再構築してください。",
                de: "Start der isolierten Binärdatei fehlgeschlagen. Prüfen Sie die Protokolle oder bauen Sie die Kopie neu."
            )
        default:
            return fallback.isEmpty ? isolatedCopyEarlyExit : fallback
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
    public var sectionUpdates: String { t(en: "Updates", zhHans: "应用更新", zhHant: "應用更新", ja: "アップデート", de: "Updates") }
    public var checkForUpdates: String { t(en: "Check for Updates", zhHans: "检查更新", zhHant: "檢查更新", ja: "アップデートを確認", de: "Nach Updates suchen") }
    public var downloadAndUpdate: String { t(en: "Download & Update", zhHans: "下载并更新", zhHant: "下載並更新", ja: "ダウンロードして更新", de: "Laden & Aktualisieren") }
    public var restartToUpdate: String { t(en: "Restart to Update", zhHans: "重启以更新", zhHant: "重啟以更新", ja: "再起動して更新", de: "Neu starten") }
    public var updateAutoCheck: String { t(en: "Automatic Checks", zhHans: "自动检查更新", zhHant: "自動檢查更新", ja: "自動確認", de: "Automatisch prüfen") }
    public var updateAutoDownload: String { t(en: "Automatic Download", zhHans: "自动下载更新", zhHant: "自動下載更新", ja: "自動ダウンロード", de: "Automatisch laden") }
    public var updateNetworkRoute: String { t(en: "Update Network", zhHans: "更新网络", zhHant: "更新網路", ja: "更新ネットワーク", de: "Netzwerk") }
    public var updateRouteAutomatic: String { t(en: "Auto", zhHans: "自动", zhHant: "自動", ja: "自動", de: "Auto") }
    public var updateRouteProxyOnly: String { t(en: "Proxy", zhHans: "仅代理", zhHant: "僅代理", ja: "プロキシ", de: "Proxy") }
    public var updateRouteSystem: String { t(en: "System", zhHans: "跟随系统", zhHant: "跟隨系統", ja: "システム", de: "System") }
    public var updateChecking: String { t(en: "Checking…", zhHans: "正在检查…", zhHant: "正在檢查…", ja: "確認中…", de: "Prüfe…") }
    public var updateUpToDate: String { t(en: "Up to date", zhHans: "已是最新", zhHant: "已是最新", ja: "最新です", de: "Aktuell") }
    public var updateReadyToRelaunch: String { t(en: "Relaunching…", zhHans: "即将重启更新…", zhHant: "即將重啟更新…", ja: "再起動しています…", de: "Neustart…") }
    public var updateInstallerOpened: String { t(en: "Verified DMG revealed in Finder", zhHans: "已在 Finder 中定位校验后的安装包", zhHant: "已在 Finder 中定位驗證後的安裝包", ja: "検証済み DMG を Finder で表示しました", de: "Geprüfte DMG im Finder angezeigt") }
    public var openReleaseNotes: String { t(en: "Open GitHub Releases", zhHans: "打开 GitHub 发布页", zhHant: "開啟 GitHub 發佈頁", ja: "GitHub リリースを開く", de: "GitHub-Releases öffnen") }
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
            en: "App proxy is not running; start proxy or switch Update Network",
            zhHans: "应用代理未运行，请先启动代理或切换「更新网络」",
            zhHant: "應用代理未運行，請先啟動代理或切換「更新網路」",
            ja: "プロキシが停止中です。起動するか更新ネットワークを変更してください",
            de: "App-Proxy läuft nicht; Proxy starten oder Netzwerk umstellen"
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

    // MARK: - Logs
    public var logsCopy: String { t(en: "Copy", zhHans: "复制", zhHant: "複製", ja: "コピー", de: "Kopieren") }
    public var logsRevealInFinder: String { t(en: "Reveal Log File in Finder", zhHans: "在 Finder 中显示日志文件", zhHant: "在 Finder 中顯示日誌檔案", ja: "Finder でログファイルを表示", de: "Protokolldatei im Finder zeigen") }
    public var logsClear: String { t(en: "Clear Logs", zhHans: "清空日志", zhHant: "清除日誌", ja: "ログをクリア", de: "Protokolle löschen") }
    public var logsSectionFilter: String { t(en: "Capture & Filter", zhHans: "输出与筛选", zhHant: "輸出與篩選", ja: "出力とフィルタ", de: "Erfassung & Filter") }
    public var logsGlobalLevel: String { t(en: "Output Level", zhHans: "全局输出级别", zhHant: "全域輸出層級", ja: "出力レベル", de: "Ausgabestufe") }
    public var logsAllCategories: String { t(en: "All Modules", zhHans: "全部模块", zhHant: "全部模組", ja: "すべてのモジュール", de: "Alle Module") }
    public var logsAllLevels: String { t(en: "All Levels", zhHans: "全部级别", zhHant: "全部層級", ja: "すべてのレベル", de: "Alle Stufen") }
    public var logsSearchPlaceholder: String { t(en: "Search logs…", zhHans: "搜索日志关键词…", zhHant: "搜尋日誌關鍵字…", ja: "ログを検索…", de: "Protokolle durchsuchen…") }
    public var logsSectionStream: String { t(en: "Runtime Stream", zhHans: "实时日志流", zhHant: "即時日誌流", ja: "リアルタイムログ", de: "Laufzeit-Stream") }
    public var logsEmpty: String { t(en: "No matching log entries", zhHans: "暂无匹配的日志记录", zhHant: "尚無符合的日誌記錄", ja: "一致するログはありません", de: "Keine passenden Protokolleinträge") }
    public var logsCopyEntry: String { t(en: "Copy log entry", zhHans: "复制此条日志", zhHant: "複製此筆日誌", ja: "このログ行をコピー", de: "Protokolleintrag kopieren") }

    public func logsOverwritten(_ count: UInt64) -> String {
        t(
            en: "↻ \(count)",
            zhHans: "循环覆盖 \(count)",
            zhHant: "循環覆寫 \(count)",
            ja: "上書き \(count)",
            de: "Überschrieben \(count)"
        )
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
        case .singBox:
            return "sing-box"
        case .antigravity:
            return "Antigravity"
        case .runtime:
            return t(en: "Runtime", zhHans: "运行时", zhHant: "執行環境", ja: "ランタイム", de: "Laufzeit")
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
            en: "Σ(Output + Thinking) / Σ(Streaming Time) on native timing steps (≥32 out, ≥400ms).",
            zhHans: "基于原生流式耗时计算 Σ(输出 + 思考) / Σ(流式时长)，过滤短样本与缓冲尖峰。",
            zhHant: "依據原生串流耗時計算 Σ(輸出 + 思考) / Σ(串流時長)，過濾短樣本與緩衝尖峰。",
            ja: "ネイティブ計測ステップの Σ(出力+思考) / Σ(ストリーミング時間) で加重算出（≥32出力・≥400ms）。",
            de: "Σ(Ausgabe + Denken) / Σ(Streaming-Zeit) für native Schritte (≥32 Tokens, ≥400ms)."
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
    public var usageDetailE2ESpeed: String { t(en: "E2E Speed", zhHans: "端到端速率", zhHant: "端到端速率", ja: "E2E 速度", de: "E2E-Tempo") }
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
    public var usageShowAllRange: String { t(en: "View All", zhHans: "查看全部", zhHant: "檢視全部", ja: "全期間を表示", de: "Alle anzeigen") }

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
            return t(en: "Blocked by Fail-Closed proxy policy (using offline rates)", zhHans: "Fail-Closed 代理未启动，已保持离线定价", zhHant: "Fail-Closed 代理未啟動，已保持離線定價", ja: "Fail-Closed ポリシーによりオフライン価格を維持中", de: "Durch Fail-Closed-Proxy blockiert (Offline-Preise aktiv)")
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

    // MARK: - Dynamic Injection Observability Drawer

    public var injectionMonitorTitle: String { t(en: "Injection Monitor", zhHans: "动态注入监控", zhHant: "動態注入監控", ja: "動的インジェクション監視", de: "Injection-Monitor") }
    public var injectionMonitorOpenHelp: String { t(en: "Open dynamic injection monitor", zhHans: "打开动态注入监控抽屉", zhHant: "開啟動態注入監控抽屜", ja: "動的インジェクション監視を開く", de: "Injection-Monitor öffnen") }
    public var injectionStateLive: String { t(en: "Live", zhHans: "实时", zhHant: "即時", ja: "ライブ", de: "Live") }
    public var injectionStatePaused: String { t(en: "Paused", zhHans: "已暂停", zhHant: "已暫停", ja: "一時停止", de: "Pausiert") }
    public var injectionStateStopped: String { t(en: "Stopped", zhHans: "已停止", zhHant: "已停止", ja: "停止", de: "Gestoppt") }
    public var injectionStateFailed: String { t(en: "Error", zhHans: "异常", zhHant: "異常", ja: "エラー", de: "Fehler") }
    public var injectionPause: String { t(en: "Pause", zhHans: "暂停", zhHant: "暫停", ja: "一時停止", de: "Pause") }
    public var injectionResume: String { t(en: "Resume", zhHans: "继续", zhHant: "繼續", ja: "再開", de: "Fortsetzen") }
    public var injectionClear: String { t(en: "Clear", zhHans: "清空", zhHant: "清空", ja: "クリア", de: "Leeren") }
    public var injectionRetry: String { t(en: "Retry", zhHans: "重试", zhHant: "重試", ja: "再試行", de: "Erneut") }
    public var injectionSearchPlaceholder: String { t(en: "Filter host, IP, process, errno…", zhHans: "筛选域名、IP、进程、错误码…", zhHant: "篩選網域、IP、行程、錯誤碼…", ja: "ホスト・IP・プロセス・errno で絞り込み…", de: "Host, IP, Prozess, errno filtern…") }
    public var injectionOnlyErrors: String { t(en: "Errors", zhHans: "仅报错", zhHant: "僅報錯", ja: "エラーのみ", de: "Fehler") }
    public var injectionMetricProxied: String { t(en: "TCP", zhHans: "代理 TCP", zhHant: "代理 TCP", ja: "TCP", de: "TCP") }
    public var injectionMetricUdpBlocked: String { t(en: "UDP Blocked", zhHans: "拦截 UDP", zhHant: "攔截 UDP", ja: "UDP 遮断", de: "UDP blockiert") }
    public var injectionMetricErrors: String { t(en: "Errors", zhHans: "报错", zhHant: "報錯", ja: "エラー", de: "Fehler") }
    public var injectionMetricStripped: String { t(en: "Stripped", zhHans: "子进程剥离", zhHant: "子行程剝離", ja: "分離", de: "Entfernt") }
    public var injectionEmptyTitle: String { t(en: "Waiting for injection events", zhHans: "等待动态注入事件", zhHant: "等待動態注入事件", ja: "インジェクションイベント待機中", de: "Warten auf Injection-Ereignisse") }
    public var injectionEmptyHint: String { t(en: "Launch Antigravity in Isolated Copy mode to observe live TCP, DNS, UDP block, and process isolation events.", zhHans: "使用「隔离副本」启动 Antigravity 后，此处将实时展示 TCP 代理、DNS FakeIP、UDP 拦截与进程边界事件。", zhHant: "使用「隔離副本」啟動 Antigravity 後，此處將即時顯示 TCP 代理、DNS FakeIP、UDP 攔截與行程邊界事件。", ja: "隔離コピーモードで Antigravity を起動すると、TCP/DNS/UDP 遮断およびプロセス境界イベントが表示されます。", de: "Starten Sie Antigravity im isolierten Modus, um Live-TCP-, DNS-, UDP- und Prozess-Ereignisse zu sehen.") }
    public var injectionNoMatchingEvents: String { t(en: "No events match current filter", zhHans: "没有符合当前筛选条件的事件", zhHant: "沒有符合目前篩選條件的事件", ja: "条件に一致するイベントがありません", de: "Keine Ereignisse für diesen Filter") }

    public func injectionPendingPaused(_ count: UInt64) -> String {
        t(
            en: "+\(count) buffered",
            zhHans: "暂停期间 +\(count)",
            zhHant: "暫停期間 +\(count)",
            ja: "一時停止中 +\(count)",
            de: "+\(count) gepuffert"
        )
    }

    public func injectionSuppressed(_ count: UInt64) -> String {
        t(
            en: "\(count) coalesced",
            zhHans: "合并限流 \(count)",
            zhHant: "合併限流 \(count)",
            ja: "抑制 \(count)",
            de: "\(count) gedrosselt"
        )
    }

    public func injectionFilterLabel(_ category: InjectionTelemetryFilterCategory) -> String {
        switch category {
        case .all:
            return t(en: "All Events", zhHans: "全部事件", zhHant: "全部事件", ja: "すべて", de: "Alle")
        case .tcp:
            return t(en: "TCP Routes", zhHans: "TCP 路由", zhHant: "TCP 路由", ja: "TCP ルート", de: "TCP-Routen")
        case .dns:
            return t(en: "DNS / FakeIP", zhHans: "DNS / FakeIP", zhHant: "DNS / FakeIP", ja: "DNS / FakeIP", de: "DNS / FakeIP")
        case .udpBlocked:
            return t(en: "UDP / QUIC Blocked", zhHans: "UDP / QUIC 拦截", zhHant: "UDP / QUIC 攔截", ja: "UDP / QUIC 遮断", de: "UDP / QUIC blockiert")
        case .exec:
            return t(en: "Process Boundary", zhHans: "进程边界", zhHant: "行程邊界", ja: "プロセス境界", de: "Prozessgrenze")
        case .errors:
            return t(en: "Errors Only", zhHans: "仅看报错", zhHant: "僅看報錯", ja: "エラーのみ", de: "Nur Fehler")
        }
    }

    public func injectionReceiverFailureMessage(_ reason: TelemetryReceiverFailure) -> String {
        switch reason {
        case .socketPathTooLong:
            return t(en: "Telemetry socket path exceeds macOS 103-byte limit (Fail-Open: proxy unaffected).", zhHans: "遥测 Socket 路径超过 macOS 103 字节上限（Fail-Open：代理功能不受影响）。", zhHant: "遙測 Socket 路徑超過 macOS 103 位元組上限（Fail-Open：代理功能不受影響）。", ja: "ソケットパスが macOS の 103 バイト上限を超過しました（代理通信には影響なし）。", de: "Socket-Pfad überschreitet das macOS-Limit von 103 Bytes (Proxy bleibt unberührt).")
        case .insecureDirectory:
            return t(en: "Refused insecure socket directory or symlink (Fail-Open: proxy unaffected).", zhHans: "检测到不安全目录权限或软链接，已拒绝绑定（Fail-Open：代理不受影响）。", zhHant: "偵測到不安全目錄權限或軟連結，已拒絕綁定（Fail-Open：代理不受影響）。", ja: "安全でないディレクトリまたはシンボリックリンクを拒否しました。", de: "Unsicheres Verzeichnis oder Symlink abgelehnt (Proxy bleibt unberührt).")
        case .bindFailed:
            return t(en: "Failed to bind local telemetry socket (Fail-Open: proxy unaffected).", zhHans: "本地遥测 Socket 绑定失败（Fail-Open：代理转发不受影响）。", zhHant: "本機遙測 Socket 綁定失敗（Fail-Open：代理轉發不受影響）。", ja: "ローカル監視ソケットのバインドに失敗しました。", de: "Bind des lokalen Telemetrie-Sockets fehlgeschlagen (Proxy bleibt unberührt).")
        case .tokenUnavailable:
            return t(en: "Telemetry session token unavailable (Fail-Open: proxy unaffected).", zhHans: "无法读写遥测会话口令（Fail-Open：代理转发不受影响）。", zhHant: "無法讀寫遙測會話口令（Fail-Open：代理轉發不受影響）。", ja: "監視セッショントークンを取得できませんでした。", de: "Telemetrie-Token nicht verfügbar (Proxy bleibt unberührt).")
        }
    }

    public func injectionDiagnosisSummary(_ key: InjectionDiagnosisKey) -> String {
        switch key {
        case .proxyResolveFailed:
            return t(en: "Proxy host could not be resolved. Check Proxy Host configuration.", zhHans: "无法解析代理主机地址，请检查代理模块的服务器配置。", zhHant: "無法解析代理主機位址，請檢查代理模組的伺服器設定。", ja: "プロキシホストを解決できません。プロキシ設定を確認してください。", de: "Proxy-Host konnte nicht aufgelöst werden. Prüfen Sie die Proxy-Konfiguration.")
        case .proxyConnectionRefused:
            return t(en: "Local SOCKS5 proxy refused connection. Verify proxy service is running and port matches.", zhHans: "本地 SOCKS5 代理端口拒绝连接，请确认代理服务已启动且端口一致。", zhHant: "本機 SOCKS5 代理埠拒絕連線，請確認代理服務已啟動且埠一致。", ja: "SOCKS5 プロキシへの接続が拒否されました。プロキシ稼働とポートを確認してください。", de: "Lokaler SOCKS5-Proxy hat die Verbindung abgelehnt. Prüfen Sie Dienst und Port.")
        case .proxyConnectionTimedOut:
            return t(en: "Connecting to SOCKS5 proxy timed out (>3s). Check proxy health or LAN reachability.", zhHans: "连接 SOCKS5 代理超时（>3s），请检查代理健康状态或网络连通性。", zhHant: "連線至 SOCKS5 代理逾時（>3s），請檢查代理健康狀態或網路連通性。", ja: "SOCKS5 プロキシへの接続がタイムアウトしました（>3秒）。", de: "Zeitüberschreitung beim Verbinden mit dem SOCKS5-Proxy (>3s).")
        case .socks5HandshakeFailed:
            return t(en: "SOCKS5 handshake rejected (upstream unreachable, auth required, or HTTP-only port).", zhHans: "SOCKS5 握手被拒绝（可能上游不可达、端口需要鉴权、或该端口仅支持 HTTP）。", zhHant: "SOCKS5 交握被拒絕（可能上游不可達、埠需要驗證，或該埠僅支援 HTTP）。", ja: "SOCKS5 ハンドシェイクが拒否されました（認証要求・HTTP専用ポート・上流不通など）。", de: "SOCKS5-Handshake abgelehnt (Upstream nicht erreichbar, Auth erforderlich oder reiner HTTP-Port).")
        case .socks5HandshakeTimedOut:
            return t(en: "SOCKS5 handshake timed out (>5s). Upstream node may be slow or stalled.", zhHans: "SOCKS5 握手超时（>5s），请切换代理节点或检查上游链路延迟。", zhHant: "SOCKS5 交握逾時（>5s），請切換代理節點或檢查上游鏈路延遲。", ja: "SOCKS5 ハンドシェイクがタイムアウトしました（>5秒）。ノードを確認してください。", de: "SOCKS5-Handshake-Timeout (>5s). Prüfen Sie den Upstream-Knoten.")
        case .fdSwapFailed:
            return t(en: "Socket family swap (IPv6/IPv4) failed inside interpose hook.", zhHans: "双栈地址族切换（IPv6/IPv4）失败，请检查目标代理 IP 族配置。", zhHant: "雙堆疊位址族切換（IPv6/IPv4）失敗，請檢查目標代理 IP 族設定。", ja: "ソケットアドレス族切替（IPv6/IPv4）に失敗しました。", de: "Socket-Familienwechsel (IPv6/IPv4) im Interpose-Hook fehlgeschlagen.")
        case .synthSlotsExhausted:
            return t(en: "Synthetic addrinfo slots exhausted (Fail-Closed prevented DNS leak).", zhHans: "合成 DNS 槽位耗尽（已按 Fail-Closed 拦截，防止回退本地 DNS 泄漏）。", zhHant: "合成 DNS 槽位耗盡（已按 Fail-Closed 攔截，防止回退本機 DNS 洩漏）。", ja: "合成 DNS スロット枯渇（Fail-Closed によりローカル DNS 漏洩を防止）。", de: "Synthetische DNS-Slots erschöpft (Fail-Closed verhinderte DNS-Leak).")
        case .fakeIPRingWrapped:
            return t(en: "FakeIP table wrapped around 16,384 slots and recycled oldest entry.", zhHans: "FakeIP 映射表达到 16,384 上限并环形复用了最早槽位。", zhHant: "FakeIP 映射表達到 16,384 上限並環形復用了最早槽位。", ja: "FakeIP テーブルが 16,384 枠を一巡し最古エントリを再利用しました。", de: "FakeIP-Tabelle hat 16.384 Einträge überschritten und ältesten Slot recycelt.")
        case .dnsInvalidHost:
            return t(en: "DNS lookup rejected invalid or empty hostname.", zhHans: "DNS 解析拒绝了空或非法主机名。", zhHant: "DNS 解析拒絕了空或非法主機名稱。", ja: "無効なホスト名のため DNS 解決が拒否されました。", de: "DNS-Abfrage lehnte ungültigen Hostnamen ab.")
        case .dnsIPv6Blocked:
            return t(en: "Blocked explicit AAAA (IPv6) lookup to prevent IPv6 DNS leak; client falls back to IPv4 FakeIP.", zhHans: "已拦截显式 AAAA (IPv6) 解析以防泄漏，客户端将自动回退 IPv4 FakeIP。", zhHant: "已攔截顯式 AAAA (IPv6) 解析以防洩漏，用戶端將自動回退 IPv4 FakeIP。", ja: "IPv6 DNS 漏洩防止のため AAAA 解決を遮断しました（IPv4 FakeIP へフォールバック）。", de: "Explizite AAAA-Abfrage blockiert, um IPv6-DNS-Leaks zu verhindern.")
        case .udpDns53Blocked:
            return t(en: "Blocked external UDP port 53 DNS packet to prevent plaintext DNS leak.", zhHans: "已拦截发往外部 53 端口的明文 UDP DNS 包，防止本地 DNS 泄漏。", zhHant: "已攔截發往外部 53 埠的明文 UDP DNS 封包，防止本機 DNS 洩漏。", ja: "ローカル DNS 漏洩防止のため外部 UDP 53 番パケットを遮断しました。", de: "Externes UDP-Port-53-Paket blockiert, um Klartext-DNS-Leaks zu verhindern.")
        case .udpQuicBlocked:
            return t(en: "Blocked external UDP/443 (QUIC/HTTP3) so traffic cleanly falls back to proxied TCP.", zhHans: "已拦截外部 UDP/443（QUIC/HTTP3），促使连接自动回退至代理 TCP 通道。", zhHant: "已攔截外部 UDP/443（QUIC/HTTP3），促使連線自動回退至代理 TCP 通道。", ja: "外部 UDP/443（QUIC）を遮断し、プロキシ経由の TCP へフォールバックさせました。", de: "Externes UDP/443 (QUIC) blockiert, damit der Verkehr auf Proxy-TCP zurückfällt.")
        case .udpOtherBlocked:
            return t(en: "Blocked external UDP datagram under Block UDP protection policy.", zhHans: "已按「阻断 UDP/QUIC」防泄漏策略拦截对外 UDP 发包。", zhHant: "已按「阻斷 UDP/QUIC」防洩漏策略攔截對外 UDP 發包。", ja: "UDP 遮断ポリシーにより外部 UDP パケットをブロックしました。", de: "Externes UDP-Paket gemäß Block-UDP-Richtlinie blockiert.")
        case .tcpNoProxyDirect:
            return t(en: "Matched NO_PROXY rule; connected directly without proxy.", zhHans: "命中 NO_PROXY 直连规则，已放行直连。", zhHant: "命中 NO_PROXY 直連規則，已放行直連。", ja: "NO_PROXY ルールに一致し直接接続しました。", de: "NO_PROXY-Regel getroffen; direkt verbunden.")
        case .dnsNoProxyDirect:
            return t(en: "Matched NO_PROXY host; resolved using system DNS.", zhHans: "命中 NO_PROXY 域名规则，已放行使用本机 DNS 解析。", zhHant: "命中 NO_PROXY 網域規則，已放行使用本機 DNS 解析。", ja: "NO_PROXY ホストに一致しシステム DNS で解決しました。", de: "NO_PROXY-Host getroffen; per System-DNS aufgelöst.")
        case .tcpProxiedOK:
            return t(en: "TCP connection transparently routed through SOCKS5 proxy.", zhHans: "TCP 连接已通过 SOCKS5 代理透明转发成功。", zhHant: "TCP 連線已透過 SOCKS5 代理透明轉發成功。", ja: "TCP 接続を SOCKS5 プロキシ経由で透過転送しました。", de: "TCP-Verbindung transparent über SOCKS5-Proxy geroutet.")
        case .dnsFakeIPAllocated:
            return t(en: "Allocated FakeIP (198.18.0.0/15) for remote domain resolution over SOCKS5.", zhHans: "已分配虚拟 FakeIP（198.18.0.0/15），实际建连时将由 SOCKS5 远程解析域名。", zhHant: "已分配虛擬 FakeIP（198.18.0.0/15），實際建連時將由 SOCKS5 遠端解析網域。", ja: "SOCKS5 リモート解決用の仮想 FakeIP（198.18.0.0/15）を割り当てました。", de: "FakeIP (198.18.0.0/15) für Remote-Auflösung über SOCKS5 zugewiesen.")
        case .execPreservedInBundle:
            return t(en: "Subprocess inside isolated App bundle; injection preserved across process tree.", zhHans: "隔离副本内部子进程，已保留动态注入以维持全进程树代理保护。", zhHant: "隔離副本內部子行程，已保留動態注入以維持全行程樹代理保護。", ja: "隔離バンドル内の子プロセスのためインジェクションを維持しました。", de: "Subprozess innerhalb des isolierten Bundles; Injection beibehalten.")
        case .execStrippedOutOfBundle:
            return t(en: "Out-of-bundle subprocess detected; stripped DYLD_INSERT_LIBRARIES & telemetry credentials to protect host.", zhHans: "检测到跨出 App 边界的外部子进程，已自动剥离注入库与遥测凭据，保护宿主机进程。", zhHant: "偵測到跨出 App 邊界的外部子行程，已自動剝離注入庫與遙測憑證，保護宿主機行程。", ja: "バンドル外プロセスを検知し、ホスト保護のため注入ライブラリと認証情報を分離しました。", de: "Externer Subprozess erkannt; DYLD_INSERT_LIBRARIES und Token zum Host-Schutz entfernt.")
        case .genericError:
            return t(en: "Interposed network call returned an error.", zhHans: "动态注入拦截的网络调用返回了错误。", zhHant: "動態注入攔截的網路呼叫回傳了錯誤。", ja: "インターポーズされたネットワーク呼び出しがエラーを返しました。", de: "Abgefangener Netzwerkaufruf meldete einen Fehler.")
        }
    }
}
