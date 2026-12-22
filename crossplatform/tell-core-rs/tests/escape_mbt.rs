use std::time::Duration;
use tell_core::escape::{Action, Escape, EscapeGuard};

#[test]
fn recording_and_confirmation_boundaries() {
    for start in [29_999, 30_000, 30_001, 240_000] {
        for gap in [2499, 2500, 2501] {
            let at = Duration::from_millis(start);
            let second = at + Duration::from_millis(gap);
            let mut guard = EscapeGuard::default();
            let first = guard.feed(Escape::Down, at);
            if start < 30_000 {
                assert_eq!(first, Action::Cancel);
                continue;
            }
            assert_eq!(first, Action::Arm);
            assert_eq!(guard.feed(Escape::Down, second), Action::Swallow);
            assert_eq!(guard.feed(Escape::Repeat, second), Action::Swallow);
            assert_eq!(guard.feed(Escape::Up, second), Action::Swallow);
            assert_eq!(guard.remaining(second).is_some(), gap <= 2500);
            let expected = if gap <= 2500 { Action::Cancel } else { Action::Arm };
            assert_eq!(guard.feed(Escape::Down, second), expected, "start={start} gap={gap}");
        }
    }
}

#[test]
fn random_recording_sequences_match_deadline_model() {
    let mut seed = 0xdecafbad_u32;
    let mut pick = |n: u32| {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 8) % n
    };
    for session in 0..1024 {
        let mut guard = EscapeGuard::default();
        let mut ms = [0, 29_999, 30_000, 30_001, 240_000][pick(5) as usize];
        let mut released = true;
        let mut deadline = None;
        for step in 0..64 {
            let now = Duration::from_millis(ms);
            let left = deadline.filter(|end| *end >= ms).map(|end| Duration::from_millis(end - ms));
            assert_eq!(guard.remaining(now), left, "session={session} step={step} ms={ms}");
            let edge = match pick(12) {
                0 => break, // regulärer Stopp, Sitzung verwerfen
                1..=4 => Escape::Up,
                5..=7 => Escape::Repeat,
                _ => Escape::Down,
            };
            let expected = match edge {
                Escape::Down if released && (ms < 30_000 || left.is_some()) => Action::Cancel,
                Escape::Down if released => {
                    deadline = Some(ms + 2500);
                    Action::Arm
                }
                _ => Action::Swallow,
            };
            released = edge == Escape::Up;
            assert_eq!(guard.feed(edge, now), expected, "session={session} step={step} ms={ms} edge={edge:?}");
            if expected == Action::Cancel {
                break;
            }
            ms += [0, 1, 21, 100, 2499, 2500, 2501, 30_000][pick(8) as usize];
        }
    }
}
