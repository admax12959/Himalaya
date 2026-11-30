import Foundation
import HimalayaCore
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
    public var moduleProxy: String { t(en: "Proxy", zhHans: "代理", zhHant: "代理", ja: "プロキシ", de: "Proxy") }
    public var moduleAntigravity: String { "Antigravity" }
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

    // MARK: - Managed sing-box
    public var installSingBox: String { t(en: "Install sing-box", zhHans: "安装 sing-box", zhHant: "安裝 sing-box", ja: "sing-box をインストール", de: "sing-box installieren") }
    public var importLocalSingBox: String { t(en: "Import Local sing-box", zhHans: "导入本机 sing-box", zhHant: "匯入本機 sing-box", ja: "ローカル sing-box を取込", de: "Lokales sing-box importieren") }
    public var sectionTemplate: String { t(en: "Template", zhHans: "模板", zhHant: "範本", ja: "テンプレート", de: "Vorlage") }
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
    public var chooseDetectedProxy: String { t(en: "Choose Proxy", zhHans: "选择代理", zhHant: "選擇代理", ja: "プロキシを選択", de: "Proxy wählen") }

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
    public var rebuildCopy: String { t(en: "Rebuild Copy", zhHans: "重建副本", zhHant: "重建副本", ja: "コピーを再構築", de: "Kopie neu bauen") }
    public var notBuiltYet: String { t(en: "Not built", zhHans: "尚未构建", zhHant: "尚未建置", ja: "未構築", de: "Nicht erstellt") }
    public var sectionSecurity: String { t(en: "Protection", zhHans: "安全防护", zhHant: "安全防護", ja: "セキュリティ保護", de: "Schutz") }
    public var preLaunchGate: String { t(en: "Pre-Launch Gate", zhHans: "启动前门禁", zhHant: "啟動前門禁", ja: "起動前ゲート", de: "Start-Gate") }
    public var preLaunchGateDemo: String { t(en: "Verifies SOCKS5 proxy handshake before exec. Fails closed if proxy is unreachable.", zhHans: "启动前校验 SOCKS5 代理握手；不通时自动拒启，杜绝裸连泄漏。", zhHant: "啟動前驗證 SOCKS5 代理握手；不通時自動拒啟，杜絕直連外洩。", ja: "起動前に SOCKS5 ハンドシェイクを検証し、未接続時はフェイルクローズで遮断します。", de: "Prüft den SOCKS5-Handshake vor dem Start und blockiert bei Ausfall Fail-Closed.") }
    public var blockUDP: String { t(en: "Block UDP / QUIC", zhHans: "阻断 UDP / QUIC", zhHant: "阻斷 UDP / QUIC", ja: "UDP / QUIC を遮断", de: "UDP / QUIC blockieren") }
    public var blockUDPDemo: String { t(en: "Returns EACCES on non-loopback UDP and disables Chromium QUIC / WebRTC UDP.", zhHans: "对外部 UDP 硬返回 EACCES，并自动关闭 Chromium QUIC 与非代理 WebRTC UDP。", zhHant: "對外部 UDP 硬回傳 EACCES，並自動關閉 Chromium QUIC 與非代理 WebRTC UDP。", ja: "外部 UDP に EACCES を返し、Chromium の QUIC と非プロキシ WebRTC UDP を無効化します。", de: "Blockiert externes UDP mit EACCES und deaktiviert Chromium QUIC & WebRTC-UDP.") }
    public var guardOriginalApp: String { t(en: "Guard Original Launch", zhHans: "守护原版误启", zhHant: "守護原版誤啟", ja: "原本の誤起動をガード", de: "Original-App schützen") }
    public var guardOriginalDemo: String { t(en: "Detects accidental direct launch of the unproxied original app and redirects to the isolated copy.", zhHans: "检测到直接误启原版应用时自动拦截并改由隔离副本安全拉起。", zhHant: "偵測到直接誤啟原版應用時自動攔截並改由隔離副本安全啟動。", ja: "未プロキシの原本アプリの誤起動を検知し、隔離コピーへ安全に切り替えます。", de: "Erkennt versehentlichen Direktstart der Original-App und leitet auf die isolierte Kopie um.") }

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
}
