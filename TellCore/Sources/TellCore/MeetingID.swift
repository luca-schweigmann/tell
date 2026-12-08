import Foundation

/// Meeting-IDs werden zu Dateinamen (Journal, Audio-Ordner, Export-Bundle). Eine ID aus fremder Quelle (Sync, altes
/// Journal, Deep-Link) wird nur benutzt, wenn sie keinen Pfad bilden kann: ASCII-Buchstaben, Ziffern, `-` und `_`.
public enum MeetingID {
    public static func isSafe(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 128 && id.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "_" }
    }
}
