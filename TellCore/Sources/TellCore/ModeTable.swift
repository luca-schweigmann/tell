import Foundation

public enum Mode: String, CaseIterable, Sendable {
    case chat, email, code, notes, `default`
}

/// Zuordnung Bundle-ID -> Diktier-Modus. Einzige Stelle, die diese Tabelle kennt.
public enum ModeTable {
    public static let table: [String: Mode] = {
        var t: [String: Mode] = [:]
        func add(_ mode: Mode, _ ids: [String]) { for id in ids { t[id.lowercased()] = mode } }
        add(.chat, [
            "net.whatsapp.WhatsApp", "desktop.WhatsApp",
            "ru.keepcoder.Telegram", "org.telegram.desktop", "com.tdesktop.Telegram",
            "com.apple.MobileSMS",
            "com.tinyspeck.slackmacgap",
            "com.hnc.Discord",
            "org.whispersystems.signal-desktop",
        ])
        add(.email, [
            "com.apple.mail", "com.microsoft.Outlook", "com.superhuman.electron",
            "com.readdle.smartemail-Mac", "com.readdle.SparkDesktop",
        ])
        add(.code, [
            "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode", "com.mitchellh.ghostty",
            "com.apple.Terminal", "com.googlecode.iterm2", "com.apple.dt.Xcode",
            "com.t3tools.t3code", "dev.zed.Zed", "dev.zed.Zed-Preview",
        ])
        add(.notes, ["md.obsidian", "com.apple.Notes", "notion.id", "net.shinyfrog.bear"])
        return t
    }()

    /// Terminals bekommen den strikten Roh-Modus: kein LLM, nur gelernte Aliase und Füllwort-Entfernung.
    public static let terminals: Set<String> = ["com.apple.terminal", "com.mitchellh.ghostty", "com.googlecode.iterm2", "dev.warp.warp-stable",
                                         "net.kovidgoyal.kitty", "io.alacritty", "com.github.wez.wezterm"]
    public static func isTerminal(_ bundleID: String?) -> Bool { terminals.contains((bundleID ?? "").lowercased()) }

    /// Browser: Modus nach aktiver Domain (Mail-Web = E-Mail, Chat-Web = Chat, Code-Hosts = Code).
    public static func mode(for bundleID: String?, domain: String?) -> Mode {
        if let d = domain?.lowercased() {
            if ["mail.google.com", "outlook.office.com", "outlook.live.com", "app.fastmail.com", "mail.proton.me"].contains(where: { d.hasSuffix($0) }) { return .email }
            if ["web.whatsapp.com", "app.slack.com", "web.telegram.org", "discord.com", "teams.microsoft.com", "chat.google.com"].contains(where: { d.hasSuffix($0) }) { return .chat }
            if ["github.com", "gitlab.com", "cursor.com", "vercel.com", "supabase.com"].contains(where: { d.hasSuffix($0) }) { return .code }
            if ["notion.so", "docs.google.com"].contains(where: { d.hasSuffix($0) }) { return .notes }
        }
        return mode(for: bundleID)
    }

    public static func mode(for bundleID: String?) -> Mode {
        guard let id = bundleID?.lowercased(), !id.isEmpty else { return .default }
        if let m = table[id] { return m }
        if id.contains("t3code") || id.contains("t3-code") { return .code }
        return .default
    }
}
