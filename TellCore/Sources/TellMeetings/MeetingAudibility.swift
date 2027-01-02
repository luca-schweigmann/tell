/// Signal der aufgenommenen 16-kHz-Spur vor der Verstärkung. Wenn keine Samples ankommen,
/// entscheidet der Aufnahme-Watchdog über den Neustart des Mikrofons.
public struct MeetingAudibility: Sendable {
    public enum Status: String, Sendable {
        case audible = "Aufnahme"
        case quiet = "Sehr leise"
        case silent = "Kein Ton"
    }

    public private(set) var status: Status = .audible
    private var energy: Float = 0
    private var count = 0
    private var weak = 0
    private var silent = 0
    private var signal = 0
    private var recovering = 0

    public init() {}

    public mutating func append(_ samples: [Int16]) {
        for sample in samples {
            energy += Float(sample) * Float(sample)
            count += 1
            if count == 1_600 { // 100 ms, auch über Puffergrenzen hinweg
                observe(rms: (energy / Float(count)).squareRoot() / 32_768)
                count = 0
                energy = 0
            }
        }
    }

    private mutating func observe(rms: Float) {
        let noSound = rms < TrackMeter.audibleRMS
        weak = rms < 0.004 ? weak + 1 : 0 // −48 dBFS
        silent = noSound ? silent + 1 : 0
        signal = noSound ? 0 : signal + 1
        recovering = rms >= 0.006 ? recovering + 1 : 0 // −44 dBFS

        // Erst nach acht Sekunden warnen. Ein einzelner Klick beendet keine Warnung.
        if recovering >= 3 {
            status = .audible
        } else if silent >= 80 {
            status = .silent
        } else if (status == .silent ? signal >= 3 : weak >= 80) {
            status = .quiet
        }
    }
}
