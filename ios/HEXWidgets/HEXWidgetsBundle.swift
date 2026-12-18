import SwiftUI
import WidgetKit

@main
struct HEXWidgetsBundle: WidgetBundle {
    var body: some Widget {
        HexDictationLiveActivity()
        TellMeetingLiveActivity()
        if #available(iOS 18.0, *) {
            TellMeetingHomeWidget()
            HexDictationControl()
            TellMeetingControl()
            TellWarmControl()
        }
    }
}
