import Foundation
import Testing
@testable import TellMeetings

struct CallDetectionTests {
    typealias Policy = CallDetectionPolicy
    let chrome = "com.google.Chrome"

    @Test func activeBrowserCalls() {
        for (url, name) in [
            ("https://meet.google.com/abc-defg-hij?authuser=1", "Google Meet"),
            ("https://us02web.zoom.us/wc/12345678901/join?pwd=example", "Zoom"),
            ("https://zoom.us/j/123456789", "Zoom"),
            ("https://teams.microsoft.com/l/meetup-join/19%3ameeting_abc%40thread.v2/0", "Teams"),
            ("https://teams.live.com/meet/123456789", "Teams"),
            ("https://example.webex.com/meet/room", "Webex"),
            ("https://app.slack.com/huddle/T123/C456", "Slack Huddle"),
        ] {
            let window = Policy.Window(bundleID: chrome, document: url)
            let result = Policy.suggestion(processes: [(chrome + ".helper", true)], selfBundleID: nil, window: window)
            #expect(result == MeetingSuggestion(bundleID: chrome, appName: name))
            #expect(Policy.suggestion(processes: [(chrome, false)], selfBundleID: nil, window: window) == nil)
            #expect(Policy.suggestion(processes: [("com.apple.Safari", true)], selfBundleID: nil, window: window) == nil)
            #expect(Policy.suggestion(processes: [(chrome, true)], selfBundleID: chrome, window: window) == nil)
        }
    }

    @Test func noCallFromBrowserAudioOrMisleadingTitles() {
        for browser in [chrome, "com.apple.Safari", "org.mozilla.firefox", "company.thebrowser.Browser", "com.microsoft.edgemac"] {
            #expect(Policy.suggestion(processes: [(browser, true)], selfBundleID: nil) == nil)
            for title in ["Google Meet", "Teams", "Zoom", "Mikrofontest", "Google Docs", "Meet - abc-defg-hij - YouTube", "Loom"] {
                let w = Policy.Window(bundleID: browser, title: title)
                #expect(Policy.suggestion(processes: [(browser, true)], selfBundleID: nil, window: w) == nil)
            }
        }
        for url in ["https://mic-test.example/", "https://docs.google.com/document/d/1", "https://www.youtube.com/watch?v=zoom",
                    "https://www.loom.com/record", "https://meet.google.com/", "https://meet.google.com/landing",
                    "https://meet.google.com.example.org/abc-defg-hij", "https://meet.google.com@invalid.example/abc-defg-hij",
                    "https://notzoom.us/j/123456789", "https://zoom.us/test", "https://teams.microsoft.com/v2/",
                    "https://teams.microsoft.com/calendar", "https://example.org/?url=https://meet.google.com/abc-defg-hij"] {
            let w = Policy.Window(bundleID: chrome, document: url, title: "Meet - abc-defg-hij")
            #expect(Policy.suggestion(processes: [(chrome, true)], selfBundleID: nil, window: w) == nil)
        }
        let lobby = Policy.Window(bundleID: chrome, document: "https://meet.google.com/abc-defg-hij", title: "Ready to join?")
        #expect(Policy.suggestion(processes: [(chrome, true)], selfBundleID: nil, window: lobby) == nil)
    }

    @Test func tabChangesWithContinuousInput() {
        let titles: [String?] = ["Meet - abc-defg-hij - Google Chrome", "Mikrofontest", nil, "Zoom Meeting",
                                 "Loom", "Besprechung | Microsoft Teams", "Webex Meeting", "Huddle in Team | Slack"]
        let calls = titles.map { title in
            Policy.suggestion(processes: [(chrome, true)], selfBundleID: nil,
                              window: .init(bundleID: chrome, title: title))?.appName
        }
        #expect(calls == ["Google Meet", nil, nil, "Zoom", nil, "Teams", "Webex", "Slack Huddle"])
    }

    @Test func multiProfileChromeTeamsBadgeAndSafariWebKitGPU() {
        for title in ["Meet – abc-defg-hij - Arbeit", "Meet - abc-defg-hij - Google Chrome - Arbeit"] {
            let s = Policy.suggestion(processes: [(chrome, true)], selfBundleID: nil,
                                      window: .init(bundleID: chrome, title: title))
            #expect(s == MeetingSuggestion(bundleID: chrome, appName: "Google Meet"))
        }
        let teams = Policy.suggestion(processes: [(chrome, true)], selfBundleID: nil,
                                      window: .init(bundleID: chrome, title: "(2) Besprechung | Microsoft Teams - Google Chrome"))
        #expect(teams == MeetingSuggestion(bundleID: chrome, appName: "Teams"))
        let safari = "com.apple.Safari"
        let safariCall = Policy.suggestion(processes: [("com.apple.WebKit.GPU", true)], selfBundleID: nil,
                                           window: .init(bundleID: safari, document: "https://meet.google.com/abc-defg-hij"))
        #expect(safariCall == MeetingSuggestion(bundleID: safari, appName: "Google Meet"))
        // WebKit GPU allein ohne Safari-Call-Fenster liefert keinen Vorschlag.
        #expect(Policy.suggestion(processes: [("com.apple.WebKit.GPU", true)], selfBundleID: nil,
                                  window: .init(bundleID: chrome, title: "Meet - abc-defg-hij")) == nil)
    }

    @Test func nativeCalls() {
        for (id, name) in [("us.zoom.xos", "Zoom"), ("com.microsoft.teams2", "Teams"), ("com.cisco.webexmeetingsapp", "Webex")] {
            #expect(Policy.suggestion(processes: [(chrome, true), (id, true)], selfBundleID: nil)?.appName == name)
            #expect(Policy.suggestion(processes: [(id, false)], selfBundleID: nil) == nil)
            #expect(Policy.suggestion(processes: [(id, true)], selfBundleID: nil,
                                      window: .init(bundleID: id, title: "Audio Settings")) == nil)
        }
        let slack = "com.tinyspeck.slackmacgap"
        #expect(Policy.suggestion(processes: [(slack, true)], selfBundleID: nil) == nil)
        #expect(Policy.suggestion(processes: [(slack, true)], selfBundleID: nil,
                                  window: .init(bundleID: slack, title: "Huddle in #team"))?.appName == "Slack Huddle")
    }

    @Test func calendarIsOnlyAReminder() throws {
        let now = Date(timeIntervalSince1970: 1234)
        let event = CalendarEventCandidate(id: "one", title: "Zoom Meeting", start: now)
        let upcoming = try #require(CalendarDetectionPolicy.evaluateUpcoming(events: [event], now: now, dismissed: []))
        let reminder = MeetingSuggestion(event: upcoming)
        #expect(reminder.bundleID.isEmpty && reminder.headline == "Termin: Zoom Meeting")
        var state = MeetingSessionState()
        state.callDetected(reminder)
        #expect(!state.isRecording)
        #expect(Policy.suggestion(processes: [(chrome, true)], selfBundleID: nil) == nil)
    }
}
