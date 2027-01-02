//! Leise Stimmen im Meeting (Parität zu Tell macOS `MeetingAudioLeveler`, `SpeechGate.meetingLevel` und `PauseCutter.meeting`).
//! Verstärkt wird nur die Kopie für die Erkennung. Aufnahme, Länge und Zeitachse bleiben, wie sie sind.

const RATE: usize = crate::meetings::SAMPLE_RATE as usize;
/// 20 ms
const FRAME: usize = RATE / 50;
/// Verstärkt wird sekundenweise, mit je einer halben Sekunde Kontext
const BLOCK_FRAMES: usize = 50;
const TARGET_DBFS: f32 = -28.;
const MAX_GAIN_DB: f32 = 22.;
/// 50 ms Übergang zwischen zwei Verstärkungen
const RAMP: usize = RATE / 20;
/// Mittlere Lautstärke, ab der ein Stück auch ohne erkannte Sprache unverändert zur Erkennung geht (rund −60 dBFS)
const PASS_RMS: i64 = 32;

fn frames_dbfs(pcm: &[i16]) -> Vec<f32> {
    pcm.chunks_exact(FRAME).map(|f| crate::meetings::dbfs(f).max(-120.)).collect()
}

/// Sprachpegel (95. Perzentil) des Blocks, `None` bei Stille, gleichmäßigem Rauschen und einzelnen Impulsen wie Tippen.
fn speech_level(frames: &[f32], block: std::ops::Range<usize>, context: std::ops::Range<usize>) -> Option<f32> {
    // Digitale Stille beim Anlaufen oder Abschalten ist kein Raumrauschen.
    let window = &frames[context];
    let first = window.iter().position(|db| *db > -90.)?;
    let last = window.iter().rposition(|db| *db > -90.)?;
    let levels = &window[first..=last];
    if levels.len() < 10 {
        return None;
    }
    let mut sorted = levels.to_vec();
    sorted.sort_by(f32::total_cmp);
    let at = |q: f64| sorted[((sorted.len() - 1) as f64 * q) as usize];
    let level = at(0.95);
    if sorted[sorted.len() / 2] >= -26. {
        return Some(level);
    }
    let threshold = (at(0.10) + 8.).max(-62.);
    // Der Kontext stabilisiert die Schätzung, hebt aber keinen Nachbarblock an.
    if !frames[block].iter().any(|db| *db > threshold) {
        return None;
    }
    let loud = levels.iter().filter(|db| **db > threshold).count();
    let longest = levels.split(|db| *db <= threshold).map(<[f32]>::len).max().unwrap_or(0);
    (loud >= 10 && longest >= 4).then_some(level)
}

/// Kopie für die Erkennung, `None` bei Stille. Wer leise spricht, wird auch neben einer lauten Stimme angehoben.
pub fn for_recognition(pcm: Vec<i16>) -> Option<Vec<i16>> {
    let frames = frames_dbfs(&pcm);
    let gains: Vec<Option<f32>> = (0..frames.len())
        .step_by(BLOCK_FRAMES)
        .map(|start| {
            let end = (start + BLOCK_FRAMES).min(frames.len());
            let context = start.saturating_sub(BLOCK_FRAMES / 2)..(end + BLOCK_FRAMES / 2).min(frames.len());
            let level = speech_level(&frames, start..end, context)?;
            Some(10f32.powf((TARGET_DBFS - level).clamp(0., MAX_GAIN_DB) / 20.))
        })
        .collect();
    if gains.iter().all(Option::is_none) {
        // Ein kurzes „Ja“ liegt unter der Mindestdauer: Was laut genug ist, geht wie bisher unverändert weiter.
        let energy: i64 = pcm.iter().map(|&s| i64::from(s).pow(2)).sum();
        return (!pcm.is_empty() && energy >= PASS_RMS * PASS_RMS * pcm.len() as i64).then_some(pcm);
    }
    let gains: Vec<f32> = gains.into_iter().map(|g| g.unwrap_or(1.)).collect();
    let mut out = pcm;
    for (i, sample) in out.iter_mut().enumerate() {
        let block = (i / RATE).min(gains.len() - 1);
        let (before, gain) = (gains[block.saturating_sub(1)], gains[block]);
        if before == 1. && gain == 1. {
            continue;
        }
        let mix = ((i - block * RATE) as f32 / RAMP as f32).min(1.);
        let loud = f32::from(*sample) * (before + (gain - before) * mix);
        // Weicher Begrenzer über −1,4 dBFS statt harter Kappung
        let excess = loud.abs() - 28_000.;
        *sample = if excess > 0. { (28_000. + 4_766. * (excess / 4_766.).tanh()).copysign(loud) } else { loud }.round() as i16;
    }
    Some(out)
}

const PAUSE_MAX: f32 = 0.012;

/// Endet das Stück in einer Sprechpause? Der kurze Blick auf den Schluss zuerst: die Aufnahme fragt das viele Male je Sekunde.
pub fn is_pause(pcm: &[i16], tail: usize) -> bool {
    let end = crate::meetings::rms(&pcm[pcm.len().saturating_sub(tail)..]);
    end < PAUSE_MAX && end < pause_rms(pcm)
}

/// Unter diesem RMS gilt das Ende eines Stücks als Sprechpause: knapp 4 dB über den leisesten 50 ms und mindestens 6 dB unter
/// den lautesten, damit ein leiser Satz nicht mitten im Wort endet und Raumrauschen die Pause nicht verdeckt.
fn pause_rms(pcm: &[i16]) -> f32 {
    let (floor, peak) = pcm.chunks_exact(RAMP).map(crate::meetings::rms).fold((f32::MAX, 0f32), |(lo, hi), r| (lo.min(r), hi.max(r)));
    (floor * 1.5).min(peak * 0.5).clamp(0.0008, PAUSE_MAX)
}

/// Merkt, wenn jemand am Mikrofon dauerhaft zu leise spricht. Zuhören und Stille zählen nicht.
#[derive(Debug, Clone, Default)]
pub struct VoiceMeter {
    pending: Vec<i16>,
    /// Sekunden mit leiser Sprache seit der letzten normal lauten
    faint: u32,
    /// Sekunden ohne Sprache seit der letzten leisen
    idle: u32,
}

impl VoiceMeter {
    const FAINT_DBFS: f32 = -48.;
    const CLEAR_DBFS: f32 = -44.;
    const WARN_AFTER: u32 = 8;
    const FORGET_AFTER: u32 = 10;

    /// `call_audible`: Aus den Lautsprechern kommt gerade der Call. Was davon leise im Mikrofon landet, ist nicht meine Stimme.
    pub fn observe(&mut self, pcm: &[i16], call_audible: bool) {
        self.pending.extend_from_slice(pcm);
        while self.pending.len() >= RATE {
            let second: Vec<i16> = self.pending.drain(..RATE).collect();
            let frames = frames_dbfs(&second);
            match speech_level(&frames, 0..frames.len(), 0..frames.len()) {
                Some(level) if level >= Self::CLEAR_DBFS => (self.faint, self.idle) = (0, 0),
                Some(level) if level < Self::FAINT_DBFS && !call_audible => (self.faint, self.idle) = (self.faint + 1, 0),
                _ => {
                    self.idle += 1;
                    if self.idle >= Self::FORGET_AFTER {
                        self.faint = 0;
                    }
                }
            }
        }
    }
    pub fn too_quiet(&self) -> bool {
        self.faint >= Self::WARN_AFTER
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 3 s Silben (3 je Sekunde) mit dem genannten Spitzenpegel, wie im Mac-Test
    fn syllables(dbfs: f64) -> Vec<i16> {
        let peak = 32_768. * 10f64.powf(dbfs / 20.) * 2f64.sqrt();
        let tau = std::f64::consts::TAU;
        (0..3 * RATE)
            .map(|i| i as f64 / RATE as f64)
            .map(|t| (peak * (tau * 3. * t).sin().max(0.) * (tau * 210. * t).sin()).round() as i16)
            .collect()
    }
    fn noise(len: usize, peak: i64) -> Vec<i16> {
        let mut seed = 2026u64;
        (0..len)
            .map(|_| {
                seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
                ((seed >> 32) as i64 % (2 * peak + 1) - peak) as i16
            })
            .collect()
    }

    #[test]
    fn a_quiet_voice_is_raised_only_in_the_recognition_copy() {
        for db in [-48., -52., -56., -58.] {
            let input = syllables(db);
            let output = for_recognition(input.clone()).expect("leise Stimme verworfen");
            assert_eq!(output.len(), input.len());
            let (before, after) = (crate::meetings::dbfs(&input), crate::meetings::dbfs(&output));
            assert!(after - before > 15. && after - before <= MAX_GAIN_DB + 0.1, "{db}: {before} → {after}");
        }
        let loud = syllables(-16.);
        assert_eq!(for_recognition(loud.clone()), Some(loud.clone()), "laute Stimme bleibt Probe für Probe gleich");
        // Nah und fern im selben Stück: nur der leise Teil wird lauter, Spitzen laufen in den Begrenzer.
        let mut far = syllables(-56.);
        far[20_000] = i16::MAX;
        let mixed = for_recognition([loud.clone(), noise(loud.len(), 25), far].concat()).unwrap();
        assert_eq!(mixed[..loud.len()], loud);
        assert!(mixed[2 * loud.len() + 20_000] > 28_000 && mixed[2 * loud.len() + 20_000] < i16::MAX);
    }

    #[test]
    fn silence_room_noise_and_typing_are_never_raised() {
        assert_eq!(for_recognition(vec![]), None);
        for peak in [0, 14, 90, 500] {
            let room = noise(10 * RATE, peak);
            let mut typing = room.clone();
            (2_000..typing.len() - 120).step_by(2_173).for_each(|at| typing[at..at + 120].fill(8_000));
            for input in [room, typing] {
                assert!(for_recognition(input.clone()).is_none_or(|out| out == input), "Rauschen {peak} verstärkt");
            }
        }
    }

    #[test]
    fn a_pause_is_found_in_a_noisy_room_and_not_inside_a_quiet_sentence() {
        let tail = |pcm: &[i16]| crate::meetings::rms(&pcm[pcm.len() - RATE * 2 / 5..]);
        let voice = [syllables(-20.), vec![0; RATE / 2]].concat();
        let noisy: Vec<i16> = voice.iter().zip(noise(voice.len(), 450)).map(|(a, b)| a + b).collect();
        assert!(tail(&noisy) < pause_rms(&noisy), "Pause im Raumrauschen übersehen");
        let quiet = syllables(-50.);
        assert!(tail(&quiet) >= pause_rms(&quiet), "leiser Satz gilt als Pause");
        assert!(tail(&[0; RATE]) < pause_rms(&[0; RATE]));
    }

    #[test]
    fn only_a_lasting_quiet_voice_warns() {
        let heard = |parts: &[(Vec<i16>, usize, bool)]| {
            let mut meter = VoiceMeter::default();
            for (pcm, times, call) in parts {
                (0..*times).for_each(|_| pcm.chunks(911).for_each(|c| meter.observe(c, *call)));
            }
            meter.too_quiet()
        };
        let (faint, normal, room) = (syllables(-56.), syllables(-30.), noise(3 * RATE, 14));
        assert!(!heard(&[(faint.clone(), 2, false)]), "erst nach 8 s");
        assert!(heard(&[(faint.clone(), 3, false)]));
        assert!(heard(&[(faint.clone(), 2, false), (room.clone(), 2, false), (faint.clone(), 1, false)]), "kurze Denkpause");
        assert!(!heard(&[(faint.clone(), 3, false), (normal, 1, false)]), "wieder normal laut");
        assert!(!heard(&[(faint.clone(), 3, false), (room.clone(), 4, false)]), "Zuhören beendet die Warnung");
        assert!(!heard(&[(room, 20, false)]), "Raumrauschen ist keine leise Stimme");
        assert!(!heard(&[(faint, 9, true)]), "Call aus den Lautsprechern");
    }
}
