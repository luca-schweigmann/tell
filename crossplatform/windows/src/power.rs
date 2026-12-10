//! Akku-/Standby-Regel für den Vorpuffer, 1:1 wie `PreRollPolicy.swift` (Tell macOS 5.5.6). Ein offener Mikrofon-Stream hält unter
//! Windows die Taskleiste auf „Mikrofon in Verwendung“ und verhindert im Leerlauf den Übergang in den Standby. Deshalb:
//! - Akku oder Energiesparmodus: der Vorpuffer ist aus, das Mikrofon geht direkt nach dem Diktat zu
//! - am Netzteil: der Vorpuffer bleibt nach dem Diktat `WARM_WINDOW_AC` (60 s) warm
//! - Bildschirm aus, Sitzung inaktiv (gesperrt, Benutzerwechsel, getrennt) oder Ruhezustand: alles aus
//!
//! Die Regel ist reine Logik und läuft auf jedem System. Die Win32-Anbindung (`GetSystemPowerStatus`, `WM_POWERBROADCAST`,
//! `WM_WTSSESSION_CHANGE`) steht in `win/powerwatch.rs` und füttert nur [`PowerState::apply`]. Eine laufende Aufnahme berührt die
//! Regel nie: sie entscheidet allein, was nach dem Diktat mit dem Vorpuffer geschieht.

use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// Warm-Fenster nach einem Diktat am Netzteil
pub const WARM_WINDOW_AC: Duration = Duration::from_secs(60);

const BATTERY: u8 = 1;
const POWER_SAVER: u8 = 2;
const SCREEN_OFF: u8 = 4;
const SESSION_INACTIVE: u8 = 8;
const SYSTEM_ASLEEP: u8 = 16;

/// Bildschirm, Sitzung und Ruhezustand. Jeder Grund zählt einzeln, damit z. B. das Aufwachen aus dem Ruhezustand bei noch
/// dunklem Bildschirm oder gesperrter Sitzung den Vorpuffer nicht wieder öffnet.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct IdleState {
    pub screen_off: bool,
    pub session_inactive: bool,
    pub system_asleep: bool,
}

impl IdleState {
    pub fn any(&self) -> bool {
        self.screen_off || self.session_inactive || self.system_asleep
    }
}

/// Momentaufnahme der Stromlage
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PowerSnapshot {
    pub on_battery: bool,
    pub power_saver: bool,
    pub idle: IdleState,
}

impl PowerSnapshot {
    fn from_bits(bits: u8) -> Self {
        Self {
            on_battery: bits & BATTERY != 0,
            power_saver: bits & POWER_SAVER != 0,
            idle: IdleState { screen_off: bits & SCREEN_OFF != 0, session_inactive: bits & SESSION_INACTIVE != 0, system_asleep: bits & SYSTEM_ASLEEP != 0 },
        }
    }

    /// Darf der Vorpuffer in dieser Stromlage überhaupt warm bleiben? (`false`: Mikrofon sofort zu, sobald keine Aufnahme läuft)
    pub fn warm_allowed(&self) -> bool {
        PreRollPolicy::warm_window(self.on_battery, self.power_saver, self.idle) > Duration::ZERO
    }
}

pub struct PreRollPolicy;

impl PreRollPolicy {
    /// Warm-Fenster nach einem Diktat (0 = Mikrofon sofort aus)
    pub fn warm_window(on_battery: bool, power_saver: bool, idle: IdleState) -> Duration {
        if on_battery || power_saver || idle.any() {
            Duration::ZERO
        } else {
            WARM_WINDOW_AC
        }
    }

    /// Darf das Mikrofon ohne Aufnahme weiterlaufen? Nur ohne Bluetooth, am Netzteil, ohne Energiesparmodus, bei aktivem
    /// Bildschirm und aktiver Sitzung und innerhalb des Warm-Fensters.
    pub fn should_stay_warm(is_bluetooth: bool, power: PowerSnapshot, now: Instant, warm_until: Instant) -> bool {
        !is_bluetooth && power.warm_allowed() && now < warm_until
    }
}

/// Ereignis aus Windows, schon in die Begriffe der Regel übersetzt
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerEvent {
    /// Netzteil/Akku oder Energiesparmodus haben gewechselt (aus `GetSystemPowerStatus`)
    Status { on_battery: bool, power_saver: bool },
    Suspend,
    Resume,
    SessionInactive,
    SessionActive,
    ScreenOff,
    ScreenOn,
}

/// Geteilter Zustand: Win32-Nachrichten schreiben im UI-Thread, der Mikrofon-Thread liest bei jedem Takt (ein Atomic, kein Lock)
#[derive(Default)]
pub struct PowerState {
    bits: AtomicU8,
}

impl PowerState {
    pub const fn new() -> Self {
        Self { bits: AtomicU8::new(0) }
    }

    pub fn snapshot(&self) -> PowerSnapshot {
        PowerSnapshot::from_bits(self.bits.load(Ordering::Acquire))
    }

    /// Ereignis einarbeiten. Gibt `true` zurück, wenn der Vorpuffer dadurch **gerade** nicht mehr warm bleiben darf (vorher
    /// erlaubt, jetzt nicht): dann muss ein laufender Warm-Leerlauf sofort schließen.
    pub fn apply(&self, event: PowerEvent) -> bool {
        let with = |bits: u8, bit: u8, on: bool| if on { bits | bit } else { bits & !bit };
        let update = |bits: u8| match event {
            PowerEvent::Status { on_battery, power_saver } => with(with(bits, BATTERY, on_battery), POWER_SAVER, power_saver),
            PowerEvent::Suspend => with(bits, SYSTEM_ASLEEP, true),
            PowerEvent::Resume => with(bits, SYSTEM_ASLEEP, false),
            PowerEvent::SessionInactive => with(bits, SESSION_INACTIVE, true),
            PowerEvent::SessionActive => with(bits, SESSION_INACTIVE, false),
            PowerEvent::ScreenOff => with(bits, SCREEN_OFF, true),
            PowerEvent::ScreenOn => with(bits, SCREEN_OFF, false),
        };
        let mut before = self.bits.load(Ordering::Acquire);
        let mut after = update(before);
        while let Err(current) = self.bits.compare_exchange_weak(before, after, Ordering::AcqRel, Ordering::Acquire) {
            before = current;
            after = update(before);
        }
        PowerSnapshot::from_bits(before).warm_allowed() && !PowerSnapshot::from_bits(after).warm_allowed()
    }
}

/// Der Zustand dieses Prozesses (Win32-Nachrichten schreiben, `win/audio.rs` liest)
pub fn shared() -> &'static PowerState {
    static STATE: OnceLock<PowerState> = OnceLock::new();
    STATE.get_or_init(PowerState::new)
}

// Win32-Konstanten, plattformneutral, damit die Zuordnung auf jedem System getestet wird
/// `WM_POWERBROADCAST`-Ereignisse (wParam)
pub const PBT_APMSUSPEND: usize = 0x0004;
pub const PBT_APMRESUMESUSPEND: usize = 0x0007;
pub const PBT_APMPOWERSTATUSCHANGE: usize = 0x000A;
pub const PBT_APMRESUMEAUTOMATIC: usize = 0x0012;
pub const PBT_POWERSETTINGCHANGE: usize = 0x8013;

/// Übersetzt wParam von `WM_POWERBROADCAST`. `None`: Ereignis ohne Bedeutung für den Vorpuffer. `PBT_APMPOWERSTATUSCHANGE` und
/// `PBT_POWERSETTINGCHANGE` brauchen eine frische Abfrage (Status bzw. Anzeigezustand) und kommen hier als [`Broadcast`] zurück.
pub fn broadcast(wparam: usize) -> Broadcast {
    match wparam {
        PBT_APMSUSPEND => Broadcast::Event(PowerEvent::Suspend),
        PBT_APMRESUMESUSPEND | PBT_APMRESUMEAUTOMATIC => Broadcast::Event(PowerEvent::Resume),
        PBT_APMPOWERSTATUSCHANGE => Broadcast::ReadStatus,
        PBT_POWERSETTINGCHANGE => Broadcast::Setting,
        _ => Broadcast::Ignore,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Broadcast {
    Event(PowerEvent),
    /// `GetSystemPowerStatus` neu lesen
    ReadStatus,
    /// `POWERBROADCAST_SETTING` in lParam auswerten (Anzeigezustand)
    Setting,
    Ignore,
}

/// `WM_WTSSESSION_CHANGE`-Ereignisse (wParam)
pub const WTS_CONSOLE_CONNECT: usize = 1;
pub const WTS_CONSOLE_DISCONNECT: usize = 2;
pub const WTS_REMOTE_CONNECT: usize = 3;
pub const WTS_REMOTE_DISCONNECT: usize = 4;
pub const WTS_SESSION_LOGON: usize = 5;
pub const WTS_SESSION_LOGOFF: usize = 6;
pub const WTS_SESSION_LOCK: usize = 7;
pub const WTS_SESSION_UNLOCK: usize = 8;

pub fn session_change(wparam: usize) -> Option<PowerEvent> {
    match wparam {
        WTS_SESSION_LOCK | WTS_SESSION_LOGOFF | WTS_CONSOLE_DISCONNECT | WTS_REMOTE_DISCONNECT => Some(PowerEvent::SessionInactive),
        WTS_SESSION_UNLOCK | WTS_SESSION_LOGON | WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => Some(PowerEvent::SessionActive),
        _ => None,
    }
}

/// Anzeigezustand aus `GUID_CONSOLE_DISPLAY_STATE` (0 aus, 1 an, 2 gedimmt). Gedimmt gilt noch als an.
pub fn display_state(value: u32) -> Option<PowerEvent> {
    match value {
        0 => Some(PowerEvent::ScreenOff),
        1 | 2 => Some(PowerEvent::ScreenOn),
        _ => None,
    }
}

/// `SYSTEM_POWER_STATUS` → Akku? Energiesparmodus? `ACLineStatus` 0 = Akku, 1 = Netz, 255 = unbekannt (zählt als Netz, wie
/// „ohne Akku/Info: nein“ unter macOS); `SystemStatusFlag` 1 = Energiesparmodus an.
pub fn status_event(ac_line_status: u8, system_status_flag: u8) -> PowerEvent {
    PowerEvent::Status { on_battery: ac_line_status == 0, power_saver: system_status_flag == 1 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ac() -> PowerSnapshot {
        PowerSnapshot::default()
    }

    #[test]
    fn netzteil_haelt_60_sekunden_warm() {
        assert_eq!(PreRollPolicy::warm_window(false, false, IdleState::default()), Duration::from_secs(60));
        assert!(ac().warm_allowed());
    }

    #[test]
    fn akku_und_energiesparmodus_schliessen_sofort() {
        assert_eq!(PreRollPolicy::warm_window(true, false, IdleState::default()), Duration::ZERO);
        assert_eq!(PreRollPolicy::warm_window(false, true, IdleState::default()), Duration::ZERO);
        assert_eq!(PreRollPolicy::warm_window(true, true, IdleState::default()), Duration::ZERO);
    }

    #[test]
    fn jeder_ruhegrund_schliesst_auch_am_netzteil() {
        for idle in [
            IdleState { screen_off: true, ..Default::default() },
            IdleState { session_inactive: true, ..Default::default() },
            IdleState { system_asleep: true, ..Default::default() },
        ] {
            assert!(idle.any());
            assert_eq!(PreRollPolicy::warm_window(false, false, idle), Duration::ZERO);
        }
        assert!(!IdleState::default().any());
    }

    #[test]
    fn should_stay_warm_nur_im_fenster_ohne_bluetooth() {
        let now = Instant::now();
        let later = now + Duration::from_secs(30);
        assert!(PreRollPolicy::should_stay_warm(false, ac(), now, later));
        assert!(!PreRollPolicy::should_stay_warm(false, ac(), later, now), "Fenster abgelaufen");
        assert!(!PreRollPolicy::should_stay_warm(true, ac(), now, later), "Bluetooth bleibt nie offen");
        let battery = PowerSnapshot { on_battery: true, ..ac() };
        assert!(!PreRollPolicy::should_stay_warm(false, battery, now, later));
        let saver = PowerSnapshot { power_saver: true, ..ac() };
        assert!(!PreRollPolicy::should_stay_warm(false, saver, now, later));
    }

    #[test]
    fn akku_wechsel_schliesst_laufenden_warmlauf_und_netz_oeffnet_nicht_von_selbst() {
        let state = PowerState::new();
        assert!(state.snapshot().warm_allowed());
        assert!(state.apply(PowerEvent::Status { on_battery: true, power_saver: false }), "Netz → Akku: sofort zu");
        assert!(!state.snapshot().warm_allowed());
        assert!(!state.apply(PowerEvent::Status { on_battery: true, power_saver: false }), "gleicher Zustand meldet nichts");
        assert!(!state.apply(PowerEvent::Status { on_battery: false, power_saver: false }), "Akku → Netz schließt nichts");
        assert!(state.snapshot().warm_allowed());
    }

    #[test]
    fn energiesparmodus_wechsel() {
        let state = PowerState::new();
        assert!(state.apply(PowerEvent::Status { on_battery: false, power_saver: true }));
        assert!(!state.snapshot().warm_allowed());
        assert!(!state.apply(PowerEvent::Status { on_battery: true, power_saver: true }), "war schon zu");
        assert!(!state.apply(PowerEvent::Status { on_battery: false, power_saver: false }));
        assert!(state.snapshot().warm_allowed());
    }

    #[test]
    fn sperren_und_entsperren() {
        let state = PowerState::new();
        assert!(state.apply(PowerEvent::SessionInactive));
        assert!(state.snapshot().idle.session_inactive);
        assert!(!state.snapshot().warm_allowed());
        assert!(!state.apply(PowerEvent::SessionActive));
        assert!(state.snapshot().warm_allowed());
    }

    #[test]
    fn ruhezustand_bleibt_zu_bis_auch_bildschirm_und_sitzung_wieder_aktiv_sind() {
        let state = PowerState::new();
        assert!(state.apply(PowerEvent::ScreenOff));
        assert!(!state.apply(PowerEvent::Suspend), "war schon zu");
        assert!(!state.apply(PowerEvent::SessionInactive));
        // Aufwachen bei dunklem Bildschirm und gesperrter Sitzung öffnet nichts
        assert!(!state.apply(PowerEvent::Resume));
        assert!(!state.snapshot().warm_allowed());
        assert!(!state.apply(PowerEvent::ScreenOn));
        assert!(!state.snapshot().warm_allowed(), "Sitzung noch gesperrt");
        assert!(!state.apply(PowerEvent::SessionActive));
        assert!(state.snapshot().warm_allowed());
    }

    #[test]
    fn bits_stoeren_sich_nicht() {
        let state = PowerState::new();
        state.apply(PowerEvent::Status { on_battery: true, power_saver: true });
        state.apply(PowerEvent::ScreenOff);
        state.apply(PowerEvent::Status { on_battery: false, power_saver: false });
        let s = state.snapshot();
        assert!(!s.on_battery && !s.power_saver);
        assert!(s.idle.screen_off && !s.idle.session_inactive && !s.idle.system_asleep);
    }

    #[test]
    fn aktive_aufnahme_ist_geschuetzt() {
        // Die Regel kennt nur den Warm-Leerlauf: sie liefert nie einen Befehl, eine Aufnahme abzubrechen. Auch bei Akku, Sperre
        // und Ruhezustand beeinflusst sie nur, ob NACH dem Diktat ein Warm-Fenster beginnt.
        let state = PowerState::new();
        state.apply(PowerEvent::Status { on_battery: true, power_saver: true });
        state.apply(PowerEvent::SessionInactive);
        state.apply(PowerEvent::Suspend);
        let after_dictation = state.snapshot();
        assert_eq!(PreRollPolicy::warm_window(after_dictation.on_battery, after_dictation.power_saver, after_dictation.idle), Duration::ZERO);
        // …und wer ein Fenster öffnet, ohne die Regel zu fragen, scheitert an `should_stay_warm`
        let now = Instant::now();
        assert!(!PreRollPolicy::should_stay_warm(false, after_dictation, now, now + WARM_WINDOW_AC));
    }

    #[test]
    fn broadcast_zuordnung() {
        assert_eq!(broadcast(PBT_APMSUSPEND), Broadcast::Event(PowerEvent::Suspend));
        assert_eq!(broadcast(PBT_APMRESUMESUSPEND), Broadcast::Event(PowerEvent::Resume));
        assert_eq!(broadcast(PBT_APMRESUMEAUTOMATIC), Broadcast::Event(PowerEvent::Resume));
        assert_eq!(broadcast(PBT_APMPOWERSTATUSCHANGE), Broadcast::ReadStatus);
        assert_eq!(broadcast(PBT_POWERSETTINGCHANGE), Broadcast::Setting);
        assert_eq!(broadcast(0x0006), Broadcast::Ignore, "PBT_APMBATTERYLOW ändert nichts am Vorpuffer");
    }

    #[test]
    fn sitzungswechsel_zuordnung() {
        assert_eq!(session_change(WTS_SESSION_LOCK), Some(PowerEvent::SessionInactive));
        assert_eq!(session_change(WTS_SESSION_UNLOCK), Some(PowerEvent::SessionActive));
        assert_eq!(session_change(WTS_CONSOLE_DISCONNECT), Some(PowerEvent::SessionInactive));
        assert_eq!(session_change(WTS_REMOTE_DISCONNECT), Some(PowerEvent::SessionInactive));
        assert_eq!(session_change(WTS_CONSOLE_CONNECT), Some(PowerEvent::SessionActive));
        assert_eq!(session_change(WTS_REMOTE_CONNECT), Some(PowerEvent::SessionActive));
        assert_eq!(session_change(WTS_SESSION_LOGOFF), Some(PowerEvent::SessionInactive));
        assert_eq!(session_change(WTS_SESSION_LOGON), Some(PowerEvent::SessionActive));
        assert_eq!(session_change(9), None);
    }

    #[test]
    fn anzeigezustand_und_status_zuordnung() {
        assert_eq!(display_state(0), Some(PowerEvent::ScreenOff));
        assert_eq!(display_state(1), Some(PowerEvent::ScreenOn));
        assert_eq!(display_state(2), Some(PowerEvent::ScreenOn), "gedimmt zählt als an");
        assert_eq!(display_state(7), None);
        assert_eq!(status_event(0, 0), PowerEvent::Status { on_battery: true, power_saver: false });
        assert_eq!(status_event(1, 0), PowerEvent::Status { on_battery: false, power_saver: false });
        assert_eq!(status_event(255, 0), PowerEvent::Status { on_battery: false, power_saver: false });
        assert_eq!(status_event(1, 1), PowerEvent::Status { on_battery: false, power_saver: true });
    }
}
