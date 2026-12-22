//! Windows-Anbindung der Akku-/Standby-Regel (`crate::power`). Alles läuft in der Nachrichtenschleife des Tray-Fensters, also ohne
//! eigenen Thread und ohne Timer: `GetSystemPowerStatus` beim Start und bei `PBT_APMPOWERSTATUSCHANGE`, `PBT_APMSUSPEND` und
//! `PBT_APMRESUME*` für den Ruhezustand, `GUID_CONSOLE_DISPLAY_STATE` für Bildschirm aus (auch im Modern Standby, der kein
//! `PBT_APMSUSPEND` schickt) und `WM_WTSSESSION_CHANGE` für Sperren und Benutzerwechsel. Wird dadurch Mikrofonlauf ohne Aufnahme
//! unzulässig, geht ein Befehl an den Mikrofon-Thread (`audio::release_idle`); eine laufende Aufnahme bricht das nie ab.

use crate::power::{self, Broadcast, PowerEvent};
use std::sync::atomic::{AtomicIsize, Ordering};
use windows_sys::core::GUID;
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::System::Power::{GetSystemPowerStatus, RegisterPowerSettingNotification, UnregisterPowerSettingNotification, POWERBROADCAST_SETTING, SYSTEM_POWER_STATUS};
use windows_sys::Win32::System::RemoteDesktop::{WTSRegisterSessionNotification, WTSUnRegisterSessionNotification};
use windows_sys::Win32::UI::WindowsAndMessaging::{DEVICE_NOTIFY_WINDOW_HANDLE, WM_POWERBROADCAST, WM_WTSSESSION_CHANGE};

/// `GUID_CONSOLE_DISPLAY_STATE`: 0 aus, 1 an, 2 gedimmt
const DISPLAY_STATE: GUID = GUID::from_u128(0x6fe69556_704a_47a0_8f24_c28d936fda47);
/// `NOTIFY_FOR_THIS_SESSION`
const NOTIFY_FOR_THIS_SESSION: u32 = 0;

static DISPLAY_NOTIFY: AtomicIsize = AtomicIsize::new(0);

fn read_status() -> Option<PowerEvent> {
    // SAFETY: `GetSystemPowerStatus` füllt die übergebene, null-initialisierte Struktur.
    unsafe {
        let mut status: SYSTEM_POWER_STATUS = std::mem::zeroed();
        (GetSystemPowerStatus(&mut status) != 0).then(|| power::status_event(status.ACLineStatus, status.SystemStatusFlag))
    }
}

/// Ereignis einarbeiten und den Mikrofon-Thread wecken, wenn ein Warm-Leerlauf (oder das vorbereitete Gerät) jetzt zu muss
fn apply(event: PowerEvent) {
    let closing = power::shared().apply(event);
    let idle = matches!(event, PowerEvent::Suspend | PowerEvent::SessionInactive | PowerEvent::ScreenOff);
    if closing || idle {
        super::audio::release_idle();
    }
    // Nach dem Aufwachen (klassisch `PBT_APMRESUME*`, im Modern Standby nur Bildschirm an) gleich abgleichen
    if matches!(event, PowerEvent::Resume | PowerEvent::ScreenOn) {
        crate::sync::request_wake();
    }
}

/// Anfangszustand lesen und Benachrichtigungen für das Tray-Fenster anmelden (einmal, im UI-Thread)
pub fn register(hwnd: HWND) {
    if let Some(event) = read_status() {
        power::shared().apply(event);
    }
    // SAFETY: eigenes Fenster; schlägt eine Anmeldung fehl, bleibt es bei der Voreinstellung (Netzteil, aktiv), und jedes Diktat
    // beendet seinen Vorpuffer weiterhin nach 60 s.
    unsafe {
        WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION);
        let handle = RegisterPowerSettingNotification(hwnd, &DISPLAY_STATE, DEVICE_NOTIFY_WINDOW_HANDLE);
        DISPLAY_NOTIFY.store(handle, Ordering::Relaxed);
    }
}

pub fn unregister(hwnd: HWND) {
    // SAFETY: gibt genau die in `register` angemeldeten Handles wieder frei.
    unsafe {
        WTSUnRegisterSessionNotification(hwnd);
        let handle = DISPLAY_NOTIFY.swap(0, Ordering::Relaxed);
        if handle != 0 {
            UnregisterPowerSettingNotification(handle);
        }
    }
}

/// `Some(Ergebnis)`, wenn die Nachricht hierher gehört (Aufrufer gibt es als Fensterergebnis zurück)
pub fn handle(msg: u32, wparam: WPARAM, lparam: LPARAM) -> Option<LRESULT> {
    match msg {
        WM_POWERBROADCAST => {
            match power::broadcast(wparam) {
                Broadcast::Event(event) => apply(event),
                Broadcast::ReadStatus => {
                    if let Some(event) = read_status() {
                        apply(event);
                    }
                }
                Broadcast::Setting => {
                    if let Some(event) = display_event(lparam) {
                        apply(event);
                    }
                }
                Broadcast::Ignore => {}
            }
            Some(1) // TRUE: Nachricht bearbeitet
        }
        WM_WTSSESSION_CHANGE => {
            if let Some(event) = power::session_change(wparam) {
                apply(event);
            }
            Some(0)
        }
        _ => None,
    }
}

fn display_event(lparam: LPARAM) -> Option<PowerEvent> {
    let setting = lparam as *const POWERBROADCAST_SETTING;
    if setting.is_null() {
        return None;
    }
    // SAFETY: Bei `PBT_POWERSETTINGCHANGE` zeigt lParam auf eine `POWERBROADCAST_SETTING` mit `DataLength` Nutzbytes; gelesen wird nur
    // bei passender GUID und mindestens 4 Bytes, ohne Ausrichtung vorauszusetzen.
    unsafe {
        let s = &*setting;
        let data = std::ptr::addr_of!((*setting).Data).cast::<u32>();
        let same = s.PowerSetting.data1 == DISPLAY_STATE.data1 && s.PowerSetting.data2 == DISPLAY_STATE.data2 && s.PowerSetting.data3 == DISPLAY_STATE.data3 && s.PowerSetting.data4 == DISPLAY_STATE.data4;
        if !same || (s.DataLength as usize) < std::mem::size_of::<u32>() {
            return None;
        }
        power::display_state(std::ptr::read_unaligned(data))
    }
}
