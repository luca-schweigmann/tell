//! Vorpuffer (`pre-roll`): die letzten Millisekunden vor dem Tastendruck, damit die erste Silbe nicht fehlt. Wie Tell macOS
//! („10 min nach Diktat“): nach einem Diktat bleibt das Mikrofon `WARM_FOR` lang offen und füllt den Ring; der nächste
//! Tastendruck in dieser Zeit beginnt mit dem Ringinhalt und ohne Kaltstart. `pre-roll` = 0 schaltet beides ab, Bluetooth-
//! Mikrofone bleiben nie offen (das Headset fiele sonst in den schlechten Freisprech-Modus).

use std::collections::VecDeque;
use std::time::Duration;

/// So lange bleibt das Mikrofon nach einem Diktat offen (Tell macOS: `PreRoll.warm`)
pub const WARM_FOR: Duration = Duration::from_secs(10 * 60);

/// Samples für `ms` Millisekunden Vorpuffer (negativ = aus)
pub fn samples_for(ms: i64, rate: u32) -> usize {
    (ms.max(0) as u64 * rate as u64 / 1000) as usize
}

/// Ringpuffer fester Länge: hält nur die jüngsten `capacity` Samples
#[derive(Debug, Default, Clone)]
pub struct Ring {
    buf: VecDeque<i16>,
    capacity: usize,
}

impl Ring {
    pub fn new(capacity: usize) -> Self {
        Self { buf: VecDeque::with_capacity(capacity), capacity }
    }

    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// Neue Länge; überzählige alte Samples fallen weg
    pub fn set_capacity(&mut self, capacity: usize) {
        self.capacity = capacity;
        self.trim();
    }

    pub fn len(&self) -> usize {
        self.buf.len()
    }

    pub fn is_empty(&self) -> bool {
        self.buf.is_empty()
    }

    pub fn push(&mut self, pcm: &[i16]) {
        if self.capacity == 0 {
            return;
        }
        let pcm = &pcm[pcm.len().saturating_sub(self.capacity)..];
        self.buf.extend(pcm.iter().copied());
        self.trim();
    }

    /// Inhalt herausnehmen (älteste zuerst); der Ring ist danach leer
    pub fn take(&mut self) -> Vec<i16> {
        self.buf.drain(..).collect()
    }

    pub fn clear(&mut self) {
        self.buf.clear();
    }

    fn trim(&mut self) {
        let over = self.buf.len().saturating_sub(self.capacity);
        self.buf.drain(..over);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_only_the_latest_samples_in_order() {
        let mut r = Ring::new(samples_for(300, 16_000));
        assert_eq!(r.capacity(), 4800);
        for block in (0..20_000i32).map(|i| i as i16).collect::<Vec<_>>().chunks(1600) {
            r.push(block);
        }
        let got = r.take();
        assert_eq!(got.len(), 4800);
        assert_eq!((got[0], got[4799]), (15_200, 19_999));
        assert!(got.windows(2).all(|w| w[1] == w[0] + 1), "lückenlos und in Reihenfolge");
        assert!(r.is_empty());
    }

    #[test]
    fn off_or_oversized_blocks() {
        let mut off = Ring::new(samples_for(0, 16_000));
        off.push(&[1, 2, 3]);
        assert!(off.take().is_empty());
        assert_eq!(samples_for(-5, 16_000), 0);
        let mut r = Ring::new(3);
        r.push(&[1, 2, 3, 4, 5, 6, 7]);
        assert_eq!(r.take(), vec![5, 6, 7]);
        r.push(&[1, 2, 3]);
        r.set_capacity(2);
        assert_eq!(r.take(), vec![2, 3]);
    }
}
