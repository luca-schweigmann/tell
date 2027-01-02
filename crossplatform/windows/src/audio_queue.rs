//! Reine Schreib-/Flush-Grenze der WASAPI-Aufnahme. Bewusst ohne Win32, damit die Fehlerbehandlung auf jedem System getestet
//! werden kann: Ein Block verlässt die Queue erst, nachdem `write_block` ihn bestätigt hat. Scheitert das Schreiben, bleibt
//! der Block (und alles danach) erhalten und kann nicht still verloren gehen.

use std::collections::VecDeque;
use std::sync::mpsc::Sender;
use tell_core::recorder::SafeRecorder;

/// Blockgröße zur Platte (20 ms bei 16 kHz/mono/s16): kurze Blöcke statt 100-ms-Riesenblöcken, damit Stopp und
/// Spekulations-Voraberkennung nicht auf einen halbvollen Block warten
pub const BLOCK_BYTES: usize = 16_000 / 50 * 2;

/// Vorreservierte Pump-Queue: 800 ms (40 × 20 ms), dieselbe Reserve wie zuvor (8 × 100 ms) und unabhängig von `BLOCK_BYTES`
pub const QUEUE_PREFILL_BYTES: usize = BLOCK_BYTES * 40;

/// Was der Aufnahme-Pump vom Recorder braucht
pub trait AudioSink {
    fn write_block(&mut self, pcm: &[i16]) -> Result<(), String>;
    fn flush(&mut self) -> Result<(), String>;
}

impl AudioSink for SafeRecorder {
    fn write_block(&mut self, pcm: &[i16]) -> Result<(), String> {
        SafeRecorder::write_block(self, pcm).map_err(|e| format!("Aufnahme lässt sich nicht schreiben ({e})."))
    }

    fn flush(&mut self) -> Result<(), String> {
        SafeRecorder::flush(self).map_err(|e| format!("Aufnahme lässt sich nicht sichern ({e})."))
    }
}

pub(crate) fn front_samples(queue: &VecDeque<u8>, n: usize) -> Vec<i16> {
    let mut out = Vec::with_capacity(n / 2);
    let mut it = queue.range(..n);
    while let (Some(&lo), Some(&hi)) = (it.next(), it.next()) {
        out.push(i16::from_le_bytes([lo, hi]));
    }
    out
}

/// Volle Blöcke (oder mit `all` auch den Rest) schreiben. Queue-Elemente werden erst nach bestätigtem `write_block`
/// entfernt; der Tap (Vorab-Erkennung) sieht nur Blöcke, die auch wirklich gespeichert sind.
pub fn flush_queue(queue: &mut VecDeque<u8>, sink: &mut impl AudioSink, tap: Option<&Sender<Vec<i16>>>, all: bool) -> Result<(), String> {
    while queue.len() >= BLOCK_BYTES || (all && queue.len() >= 2) {
        let n = queue.len().min(BLOCK_BYTES) & !1;
        if n < 2 {
            break;
        }
        let block = front_samples(queue, n);
        sink.write_block(&block)?;
        queue.drain(..n);
        if let Some(tap) = tap {
            let _ = tap.send(block);
        }
    }
    Ok(())
}

/// Rest schreiben und danach sicher auf die Platte zwingen; Schreib- und Flush-Fehler werden zurückgegeben.
pub fn flush_all(queue: &mut VecDeque<u8>, sink: &mut impl AudioSink, tap: Option<&Sender<Vec<i16>>>, all: bool) -> Result<(), String> {
    flush_queue(queue, sink, tap, all)?;
    sink.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn front_samples_handles_wrapped_pairs_and_leaves_the_queue_intact() {
        let mut bytes = VecDeque::with_capacity(8);
        bytes.extend([0; 8]);
        bytes.drain(..7);
        bytes.extend([0x80, 0xff, 0x7f, 0xff, 0xff, 42]);
        let before = bytes.clone();
        assert_eq!(front_samples(&bytes, bytes.len()), [i16::MIN, i16::MAX, -1]);
        assert_eq!(front_samples(&bytes, 2), [i16::MIN]);
        assert_eq!(bytes, before);
    }

    fn push_samples(queue: &mut VecDeque<u8>, value: i16, count: usize) {
        for _ in 0..count {
            queue.extend(value.to_le_bytes());
        }
    }

    #[derive(Default)]
    struct FakeSink {
        writes: Vec<Vec<i16>>,
        fails_on_write: Option<usize>,
        fail_flush: bool,
        flushed: usize,
    }

    impl AudioSink for FakeSink {
        fn write_block(&mut self, pcm: &[i16]) -> Result<(), String> {
            if self.fails_on_write == Some(self.writes.len() + 1) {
                return Err("Schreiben fehlgeschlagen".into());
            }
            self.writes.push(pcm.to_vec());
            Ok(())
        }
        fn flush(&mut self) -> Result<(), String> {
            self.flushed += 1;
            if self.fail_flush {
                Err("Flush fehlgeschlagen".into())
            } else {
                Ok(())
            }
        }
    }

    #[test]
    fn block_is_20ms_and_pre_roll_and_queue_keep_their_duration_in_ms() {
        use tell_core::preroll::{samples_for, Ring};

        // 20 ms bei 16 kHz/mono/s16 = 320 Samples = 640 Bytes
        assert_eq!(BLOCK_BYTES, 640);
        assert_eq!(BLOCK_BYTES / 2, 320);
        assert_eq!(BLOCK_BYTES / 2 * 1000 / 16_000, 20);

        // Queue-Reserve bleibt 800 ms, auch mit 5× kleineren Blöcken
        assert_eq!(QUEUE_PREFILL_BYTES, 800 * 16 * 2);
        assert_eq!(QUEUE_PREFILL_BYTES / BLOCK_BYTES, 40);

        // Vorpuffer-Dauer in ms hängt nur an `samples_for`, nicht an der Blockgröße: 1500 ms = 24_000 Samples = 75 Blöcke
        let capacity = samples_for(1_500, 16_000);
        assert_eq!(capacity, 24_000);
        let mut ring = Ring::new(capacity);
        for i in 0..10_000i32 {
            let block: Vec<i16> = (0..BLOCK_BYTES / 2).map(|j| (i * 320 + j as i32) as i16).collect();
            ring.push(&block);
        }
        let kept = ring.take();
        assert_eq!(kept.len(), 24_000);
        assert_eq!(kept.len() / (BLOCK_BYTES / 2), 75, "75 × 20-ms-Blöcke = 1500 ms Vorpuffer");
        assert_eq!(kept[0], (10_000 * 320 - 24_000) as i16, "ältestes Sample der letzten 1500 ms");

        // Ein 20-ms-Block verlässt die Queue sofort, der Rest bleibt für den nächsten Block
        let mut queue = VecDeque::new();
        push_samples(&mut queue, 7, BLOCK_BYTES / 2 + 80); // 25 ms
        let mut sink = FakeSink::default();
        flush_queue(&mut queue, &mut sink, None, false).unwrap();
        assert_eq!(sink.writes.len(), 1);
        assert_eq!(sink.writes[0].len(), BLOCK_BYTES / 2);
        assert_eq!(queue.len(), 160, "5 ms Rest warten auf den nächsten 20-ms-Block");
    }

    #[test]
    fn failed_write_keeps_the_block_and_the_tap_sees_only_confirmed_blocks() {
        let mut queue = VecDeque::new();
        push_samples(&mut queue, 500, BLOCK_BYTES / 2 * 2 + 100);
        let (tx, rx) = std::sync::mpsc::channel();
        let mut sink = FakeSink { fails_on_write: Some(2), ..Default::default() };
        let err = flush_queue(&mut queue, &mut sink, Some(&tx), true).unwrap_err();
        assert!(err.contains("Schreiben fehlgeschlagen"), "{err}");
        assert_eq!(sink.writes.len(), 1, "nur der erste Block wurde bestätigt");
        assert_eq!(rx.try_iter().count(), 1, "Tap bekommt den fehlgeschlagenen Block nicht");
        assert_eq!(queue.len(), BLOCK_BYTES + 200, "fehlgeschlagener Block bleibt samt Rest in der Queue");
        assert_eq!(front_samples(&queue, 2), vec![500i16], "Queue-Inhalt bleibt unverändert erhalten");
        assert_eq!(sink.flushed, 0);
    }

    #[test]
    fn flush_error_is_propagated_and_not_swallowed() {
        let mut queue = VecDeque::new();
        push_samples(&mut queue, 123, 100);
        let mut sink = FakeSink { fail_flush: true, ..Default::default() };
        let err = flush_all(&mut queue, &mut sink, None, true).unwrap_err();
        assert!(err.contains("Flush fehlgeschlagen"), "{err}");
        assert_eq!(sink.writes, vec![vec![123i16; 100]], "Rest wurde vor dem Flush geschrieben");
        assert!(queue.is_empty());
        assert_eq!(sink.flushed, 1);

        // Erfolgreicher Lauf räumt die Queue erst nach bestätigtem Schreiben und flusht danach
        let mut queue = VecDeque::new();
        push_samples(&mut queue, 1, BLOCK_BYTES / 2 + 10);
        let mut sink = FakeSink::default();
        flush_all(&mut queue, &mut sink, None, true).unwrap();
        assert!(queue.is_empty());
        assert_eq!(sink.writes.len(), 2);
        assert_eq!((sink.writes[0].len(), sink.writes[1].len()), (BLOCK_BYTES / 2, 10));
        assert_eq!(sink.flushed, 1);
    }

    #[test]
    fn streaming_pump_uses_flush_queue_without_per_event_fsync() {
        // Im laufenden Pump ruft `flush_queue(..., false)` nur `write_block` für volle 20-ms-Blöcke auf
        // und niemals `sink.flush()` (fsync läuft im `SafeRecorder::sync_every`-Intervall alle 5 s).
        // Erst `flush_all(..., true)` am Aufnahme-Ende schreibt den Rest und fsynct genau einmal.
        let mut queue = VecDeque::new();
        let mut sink = FakeSink::default();
        for _ in 0..10 {
            push_samples(&mut queue, 42, BLOCK_BYTES / 2);
            flush_queue(&mut queue, &mut sink, None, false).unwrap();
        }
        assert_eq!(sink.writes.len(), 10);
        assert_eq!(sink.flushed, 0, "kein fsync pro WASAPI-Event im laufenden Pump");
        push_samples(&mut queue, 99, 50);
        flush_all(&mut queue, &mut sink, None, true).unwrap();
        assert_eq!(sink.writes.len(), 11);
        assert_eq!(sink.writes[10].len(), 50);
        assert_eq!(sink.flushed, 1, "genau ein abschließender fsync beim Stoppen");
    }

    #[test]
    fn flush_queue_writes_the_tail_without_a_second_fsync_before_finish() {
        let mut queue = VecDeque::new();
        push_samples(&mut queue, 9, 77);
        let mut sink = FakeSink::default();
        flush_queue(&mut queue, &mut sink, None, true).unwrap();
        assert_eq!(sink.writes, vec![vec![9i16; 77]]);
        assert_eq!(sink.flushed, 0, "SafeRecorder::finish übernimmt die einzige finale Synchronisierung");
        assert!(queue.is_empty());
    }
}
