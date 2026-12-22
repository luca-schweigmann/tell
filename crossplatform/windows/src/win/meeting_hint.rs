//! Schwebende Call-Kapsel (wie Mac `MeetingHintPanel`): erscheint bei einem erkannten Call auch dann, wenn das
//! Tell-Fenster zu oder minimiert ist. Sie nimmt nie den Fokus (`WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_TOOLWINDOW`,
//! `MA_NOACTIVATE`). „Meeting starten“ fragt erst nach der Einwilligung aller (§ 201 StGB) und bietet den Hinweistext
//! zum Kopieren an; `×` blendet sie für diesen Call aus.
//!
//! `HintModel` ist reine Logik und testet auf jedem System, das Fenster selbst ist `#[cfg(windows)]`.

use super::DetectedCall;
use crate::meetings::ConsentChannel;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HintStep {
    /// „Call in Zoom · Meeting starten · ×“
    Offer,
    /// „Alle einverstanden? · Hinweis kopieren · Ja, starten · ×“
    Confirm,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HintButton {
    Start,
    CopyNotice,
    Confirm,
    Dismiss,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HintEffect {
    CopyNotice,
    /// Ausdrücklich bestätigt; wer den Hinweis kopiert hat, hat ihn im Chat geteilt.
    StartMeeting(ConsentChannel),
}

/// Was die Kapsel gerade zeigt
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HintContent {
    pub title: String,
    pub subtitle: String,
    pub buttons: Vec<(String, HintButton)>,
}

fn call_key(call: &DetectedCall) -> String {
    format!("{}|{:?}", call.process_path.to_lowercase(), call.provider)
}

#[derive(Debug, Default)]
pub struct HintModel {
    call: Option<DetectedCall>,
    step: Option<HintStep>,
    dismissed: Option<String>,
    copied: bool,
    /// Warum der letzte Start aus der Kapsel scheiterte; die Kapsel bleibt dann im Bestätigungsschritt.
    error: Option<String>,
    /// Lief während des Calls ein Meeting, bietet die Kapsel denselben Call nicht noch einmal an.
    suppress_next: bool,
}

impl HintModel {
    /// Neuer Stand der Call-Erkennung. Gibt zurück, ob die Kapsel sichtbar ist.
    pub fn update(&mut self, call: Option<&DetectedCall>, meeting_active: bool) -> bool {
        if meeting_active {
            self.step = None;
            self.suppress_next = true;
            return false;
        }
        let Some(call) = call else {
            *self = Self { suppress_next: self.suppress_next, ..Self::default() };
            return false;
        };
        let key = call_key(call);
        if std::mem::take(&mut self.suppress_next) {
            self.dismissed = Some(key.clone());
        }
        if self.call.as_ref().map(call_key).as_deref() != Some(key.as_str()) {
            self.step = None;
            self.copied = false;
            self.error = None;
        }
        self.call = Some(call.clone());
        if self.dismissed.as_deref() == Some(key.as_str()) {
            self.step = None;
        } else if self.step.is_none() {
            self.step = Some(HintStep::Offer);
        }
        self.visible()
    }

    pub fn visible(&self) -> bool {
        self.step.is_some()
    }

    pub fn step(&self) -> Option<HintStep> {
        self.step
    }

    pub fn press(&mut self, button: HintButton) -> Option<HintEffect> {
        let key = self.call.as_ref().map(call_key);
        match (self.step?, button) {
            (_, HintButton::Dismiss) => {
                self.dismissed = key;
                self.step = None;
                None
            }
            (HintStep::Offer, HintButton::Start) => {
                self.step = Some(HintStep::Confirm);
                None
            }
            (HintStep::Confirm, HintButton::CopyNotice) => {
                self.copied = true;
                self.error = None;
                Some(HintEffect::CopyNotice)
            }
            (HintStep::Confirm, HintButton::Confirm) => {
                self.dismissed = key;
                self.step = None;
                self.error = None;
                Some(HintEffect::StartMeeting(if self.copied { ConsentChannel::Chat } else { ConsentChannel::Verbal }))
            }
            _ => None,
        }
    }

    /// Der Start aus der Kapsel ist gescheitert: zurück in den Bestätigungsschritt, mit dem Grund statt stumm zu verschwinden.
    pub fn start_failed(&mut self, reason: &str) {
        if self.call.is_none() {
            return;
        }
        self.dismissed = None;
        self.step = Some(HintStep::Confirm);
        self.error = Some(format!("Start fehlgeschlagen: {}", reason.trim()));
    }

    /// Breite der Kapsel in dp: so breit, dass Titel oder Untertitel neben die Knöpfe passen (Segoe UI, etwa 7 dp je Zeichen).
    pub fn width_dp(&self) -> i32 {
        let Some(c) = self.content() else { return MIN_WIDTH_DP };
        let buttons: i32 = c.buttons.iter().map(|(label, b)| button_width_dp(label, *b) + BUTTON_GAP_DP).sum();
        let text = c.title.chars().count().max(c.subtitle.chars().count()) as i32 * CHAR_DP;
        (2 * PAD_DP + text + buttons).clamp(MIN_WIDTH_DP, MAX_WIDTH_DP)
    }

    pub fn content(&self) -> Option<HintContent> {
        let call = self.call.as_ref()?;
        Some(match self.step? {
            HintStep::Offer => HintContent {
                title: format!("Call in {}", call.provider.display_name()),
                subtitle: "Mitschreiben? Nur Text, kein Audio.".into(),
                buttons: vec![("Meeting starten".into(), HintButton::Start), ("×".into(), HintButton::Dismiss)],
            },
            HintStep::Confirm => HintContent {
                title: "Alle einverstanden?".into(),
                subtitle: self.error.clone().unwrap_or_else(|| "Erst fragen, dann starten (§ 201 StGB).".into()),
                buttons: vec![
                    (if self.copied { "Hinweis kopiert" } else { "Hinweis kopieren" }.into(), HintButton::CopyNotice),
                    ("Ja, starten".into(), HintButton::Confirm),
                    ("×".into(), HintButton::Dismiss),
                ],
            },
        })
    }
}

pub const MIN_WIDTH_DP: i32 = 420;
pub const MAX_WIDTH_DP: i32 = 640;
pub const PAD_DP: i32 = 18;
pub const BUTTON_GAP_DP: i32 = 8;
pub const BUTTON_HEIGHT_DP: i32 = 32;
const CHAR_DP: i32 = 7;

/// Knopfbreite in dp: `×` rund, sonst Text plus Rand
pub fn button_width_dp(label: &str, button: HintButton) -> i32 {
    match button {
        HintButton::Dismiss => BUTTON_HEIGHT_DP,
        _ => 14 + label.chars().count() as i32 * CHAR_DP,
    }
}

#[cfg(windows)]
pub use win::MeetingHint;

#[cfg(windows)]
mod win {
    use super::{button_width_dp, HintButton, HintEffect, HintModel, BUTTON_GAP_DP, BUTTON_HEIGHT_DP, PAD_DP};
    use crate::calls::{CallHint, DetectedCall, HintNotice, HintStart};
    use std::cell::RefCell;
    use std::rc::Rc;
    use std::sync::atomic::{AtomicIsize, Ordering};
    use std::sync::{mpsc, Arc, Mutex, PoisonError};
    use windows_sys::Win32::Foundation::{GlobalFree, HWND, LPARAM, LRESULT, RECT, WPARAM};
    use windows_sys::Win32::Graphics::Gdi::{
        BeginPaint, CreateFontW, CreateRoundRectRgn, CreateSolidBrush, DeleteObject, DrawTextW, EndPaint, FillRect, InvalidateRect,
        RoundRect, SelectObject, SetBkMode, SetTextColor, SetWindowRgn, CLEARTYPE_QUALITY, DEFAULT_CHARSET, DT_CENTER, DT_END_ELLIPSIS, DT_LEFT,
        DT_SINGLELINE, DT_VCENTER, FW_NORMAL, FW_SEMIBOLD, HGDIOBJ, NULL_PEN, PAINTSTRUCT, TRANSPARENT,
    };
    use windows_sys::Win32::Graphics::Gdi::GetStockObject;
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    use windows_sys::Win32::UI::HiDpi::GetDpiForSystem;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DefWindowProcW, DispatchMessageW, FindWindowExW, GetMessageW, GetWindowThreadProcessId, LoadCursorW,
        PostMessageW, RegisterClassW, SetWindowPos, ShowWindow, SystemParametersInfoW, TranslateMessage, HWND_TOPMOST,
        IDC_HAND, MA_NOACTIVATE, MSG, SPI_GETWORKAREA, SWP_NOACTIVATE, SWP_SHOWWINDOW, SW_HIDE, WM_APP, WM_LBUTTONUP,
        WM_MOUSEACTIVATE, WM_PAINT, WNDCLASSW, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
    };

    const WM_HINT_REFRESH: u32 = WM_APP + 1;
    /// Wie `ui.rs`: öffnet das Tell-Fenster über das unsichtbare Hauptfenster dieses Prozesses.
    const WM_OPEN_APP: u32 = WM_APP + 4;
    const CF_UNICODETEXT: u32 = 13;
    const HEIGHT_DP: i32 = 64;
    const MARGIN_DP: i32 = 16;

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn rgb(r: u8, g: u8, b: u8) -> u32 {
        u32::from(r) | (u32::from(g) << 8) | (u32::from(b) << 16)
    }

    struct Ctx {
        model: Arc<Mutex<HintModel>>,
        start: HintStart,
        notice: HintNotice,
        buttons: RefCell<Vec<(RECT, HintButton)>>,
    }

    thread_local! {
        static CTX: RefCell<Option<Rc<Ctx>>> = const { RefCell::new(None) };
    }

    pub struct MeetingHint {
        model: Arc<Mutex<HintModel>>,
        hwnd: Arc<AtomicIsize>,
    }

    impl MeetingHint {
        /// Eigener UI-Thread mit Nachrichtenschleife; `None`, wenn Windows kein Fenster anlegt.
        pub fn spawn(start: HintStart, notice: HintNotice) -> Option<Self> {
            let model = Arc::new(Mutex::new(HintModel::default()));
            let hwnd = Arc::new(AtomicIsize::new(0));
            let (ready, created) = mpsc::sync_channel(1);
            let (shared, thread_model) = (hwnd.clone(), model.clone());
            std::thread::Builder::new()
                .name("tell-meeting-hint".into())
                .spawn(move || run(Rc::new(Ctx { model: thread_model, start, notice, buttons: RefCell::new(vec![]) }), shared, ready))
                .ok()?;
            created.recv().ok().filter(|ok| *ok)?;
            Some(Self { model, hwnd })
        }
    }

    impl CallHint for MeetingHint {
        fn update(&self, call: Option<&DetectedCall>, meeting_active: bool) {
            self.model.lock().unwrap_or_else(PoisonError::into_inner).update(call, meeting_active);
            let hwnd = self.hwnd.load(Ordering::Acquire) as HWND;
            if !hwnd.is_null() {
                // SAFETY: das Fenster lebt so lange wie sein Thread; Posten auf ein beendetes Fenster ist harmlos.
                unsafe { PostMessageW(hwnd, WM_HINT_REFRESH, 0, 0) };
            }
        }
    }

    fn run(ctx: Rc<Ctx>, shared: Arc<AtomicIsize>, ready: mpsc::SyncSender<bool>) {
        CTX.with(|c| *c.borrow_mut() = Some(ctx));
        // SAFETY: Klasse und Fenster gehören diesem Thread; die Namenspuffer leben bis nach `CreateWindowExW`.
        unsafe {
            let instance = GetModuleHandleW(std::ptr::null());
            let class = wide("TellMeetingHint");
            let mut wc: WNDCLASSW = std::mem::zeroed();
            wc.hInstance = instance;
            wc.lpfnWndProc = Some(proc_);
            wc.lpszClassName = class.as_ptr();
            wc.hCursor = LoadCursorW(std::ptr::null_mut(), IDC_HAND);
            RegisterClassW(&wc);
            let hwnd = CreateWindowExW(
                WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
                class.as_ptr(),
                wide("Tell Call-Hinweis").as_ptr(),
                WS_POPUP,
                0,
                0,
                0,
                0,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                instance,
                std::ptr::null(),
            );
            if hwnd.is_null() {
                let _ = ready.send(false);
                return;
            }
            shared.store(hwnd as isize, Ordering::Release);
            let _ = ready.send(true);
            let mut msg: MSG = std::mem::zeroed();
            while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }

    fn scale(v: i32) -> i32 {
        // SAFETY: reine Abfrage ohne Zeiger
        let dpi = unsafe { GetDpiForSystem() }.max(96) as i32;
        v * dpi / 96
    }

    fn ctx() -> Option<Rc<Ctx>> {
        CTX.with(|c| c.borrow().clone())
    }

    unsafe fn place(hwnd: HWND, visible: bool, width_dp: i32) {
        if !visible {
            ShowWindow(hwnd, SW_HIDE);
            return;
        }
        let mut area: RECT = std::mem::zeroed();
        SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut area as *mut RECT).cast(), 0);
        let (w, h, m) = (scale(width_dp), scale(HEIGHT_DP), scale(MARGIN_DP));
        let region = CreateRoundRectRgn(0, 0, w + 1, h + 1, h, h);
        // Bei Erfolg gehört die Region dem Fenster, sonst geben wir sie selbst frei.
        if SetWindowRgn(hwnd, region, 1) == 0 {
            DeleteObject(region as HGDIOBJ);
        }
        SetWindowPos(hwnd, HWND_TOPMOST, area.right - w - m, area.top + m, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
        InvalidateRect(hwnd, std::ptr::null(), 1);
    }

    unsafe fn font(size_dp: i32, weight: i32) -> HGDIOBJ {
        let face = wide("Segoe UI");
        CreateFontW(-scale(size_dp), 0, 0, 0, weight, 0, 0, 0, DEFAULT_CHARSET as u32, 0, 0, CLEARTYPE_QUALITY as u32, 0, face.as_ptr())
    }

    unsafe fn text(hdc: windows_sys::Win32::Graphics::Gdi::HDC, s: &str, rect: &mut RECT, flags: u32) {
        let w: Vec<u16> = s.encode_utf16().collect();
        DrawTextW(hdc, w.as_ptr(), w.len() as i32, rect, flags | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS);
    }

    unsafe fn paint(hwnd: HWND, ctx: &Ctx) {
        let mut ps: PAINTSTRUCT = std::mem::zeroed();
        let hdc = BeginPaint(hwnd, &mut ps);
        let (w, h) = (scale(ctx.model.lock().unwrap_or_else(PoisonError::into_inner).width_dp()), scale(HEIGHT_DP));
        // Ruhiges Dunkel ohne Aufnahme-Rot: die Kapsel nimmt nichts auf.
        let bg = CreateSolidBrush(rgb(0x1f, 0x1f, 0x22));
        FillRect(hdc, &RECT { left: 0, top: 0, right: w, bottom: h }, bg);
        DeleteObject(bg as HGDIOBJ);
        SetBkMode(hdc, TRANSPARENT as i32);
        let content = ctx.model.lock().unwrap_or_else(PoisonError::into_inner).content();
        let mut buttons = vec![];
        if let Some(content) = content {
            let pad = scale(PAD_DP);
            let gap = scale(BUTTON_GAP_DP);
            let bh = scale(BUTTON_HEIGHT_DP);
            let top = (h - bh) / 2;
            let body = font(13, FW_NORMAL as i32);
            let old = SelectObject(hdc, body);
            let mut right = w - pad + scale(6);
            for (label, button) in content.buttons.iter().rev() {
                let bw = scale(button_width_dp(label, *button));
                let rect = RECT { left: right - bw, top, right, bottom: top + bh };
                let fill = CreateSolidBrush(match button {
                    HintButton::Confirm | HintButton::Start => rgb(0xf2, 0xf2, 0xf2),
                    _ => rgb(0x34, 0x34, 0x39),
                });
                let old_brush = SelectObject(hdc, fill as HGDIOBJ);
                let old_pen = SelectObject(hdc, GetStockObject(NULL_PEN));
                RoundRect(hdc, rect.left, rect.top, rect.right, rect.bottom, bh, bh);
                SelectObject(hdc, old_pen);
                SelectObject(hdc, old_brush);
                DeleteObject(fill as HGDIOBJ);
                SetTextColor(hdc, match button {
                    HintButton::Confirm | HintButton::Start => rgb(0x14, 0x14, 0x16),
                    _ => rgb(0xe8, 0xe8, 0xea),
                });
                let mut r = rect;
                text(hdc, label, &mut r, DT_CENTER);
                buttons.push((rect, *button));
                right = rect.left - gap;
            }
            SelectObject(hdc, old);
            DeleteObject(body);
            let title = font(14, FW_SEMIBOLD as i32);
            let old = SelectObject(hdc, title);
            SetTextColor(hdc, rgb(0xf5, 0xf5, 0xf7));
            let mut r = RECT { left: pad, top: scale(10), right, bottom: h / 2 + scale(2) };
            text(hdc, &content.title, &mut r, DT_LEFT);
            SelectObject(hdc, old);
            DeleteObject(title);
            let small = font(12, FW_NORMAL as i32);
            let old = SelectObject(hdc, small);
            SetTextColor(hdc, rgb(0xa8, 0xa8, 0xae));
            let mut r = RECT { left: pad, top: h / 2, right, bottom: h - scale(10) };
            text(hdc, &content.subtitle, &mut r, DT_LEFT);
            SelectObject(hdc, old);
            DeleteObject(small);
        }
        *ctx.buttons.borrow_mut() = buttons;
        EndPaint(hwnd, &ps);
    }

    fn copy_to_clipboard(hwnd: HWND, text: &str) -> bool {
        let units: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
        let bytes = units.len() * 2;
        // SAFETY: Speicher gehört nach `SetClipboardData` Windows; bei jedem Fehler geben wir ihn selbst frei.
        unsafe {
            let mem = GlobalAlloc(GMEM_MOVEABLE, bytes);
            if mem.is_null() {
                return false;
            }
            let ptr = GlobalLock(mem);
            if ptr.is_null() {
                GlobalFree(mem);
                return false;
            }
            std::ptr::copy_nonoverlapping(units.as_ptr().cast::<u8>(), ptr.cast::<u8>(), bytes);
            GlobalUnlock(mem);
            if OpenClipboard(hwnd) == 0 {
                GlobalFree(mem);
                return false;
            }
            let ok = EmptyClipboard() != 0 && !SetClipboardData(CF_UNICODETEXT, mem).is_null();
            if !ok {
                GlobalFree(mem);
            }
            CloseClipboard();
            ok
        }
    }

    /// Unsichtbares Hauptfenster dieses Prozesses bitten, das Tell-Fenster zu öffnen.
    fn open_app() {
        let class = wide("TellMain");
        // SAFETY: nur Fenstersuche und Posten einer Nachricht
        unsafe {
            let me = GetCurrentProcessId();
            let mut hwnd: HWND = std::ptr::null_mut();
            loop {
                hwnd = FindWindowExW(std::ptr::null_mut(), hwnd, class.as_ptr(), std::ptr::null());
                if hwnd.is_null() {
                    return;
                }
                let mut pid = 0;
                GetWindowThreadProcessId(hwnd, &mut pid);
                if pid == me {
                    PostMessageW(hwnd, WM_OPEN_APP, 0, 0);
                    return;
                }
            }
        }
    }

    fn click(hwnd: HWND, ctx: &Ctx, x: i32, y: i32) {
        let hit = ctx
            .buttons
            .borrow()
            .iter()
            .find(|(r, _)| x >= r.left && x < r.right && y >= r.top && y < r.bottom)
            .map(|(_, b)| *b);
        let Some(button) = hit else { return };
        let (effect, visible, width) = {
            let mut model = ctx.model.lock().unwrap_or_else(PoisonError::into_inner);
            let effect = model.press(button);
            (effect, model.visible(), model.width_dp())
        };
        match effect {
            Some(HintEffect::CopyNotice) => {
                copy_to_clipboard(hwnd, &(ctx.notice)());
            }
            Some(HintEffect::StartMeeting(by)) => {
                let (start, model) = (ctx.start.clone(), ctx.model.clone());
                let window = hwnd as isize;
                // Start öffnet Audiogeräte; das darf die Kapsel nicht einfrieren. Ein Fehler erscheint in der Kapsel.
                let _ = std::thread::Builder::new().name("tell-meeting-hint-start".into()).spawn(move || match start(by) {
                    Ok(()) => open_app(),
                    Err(reason) => {
                        model.lock().unwrap_or_else(PoisonError::into_inner).start_failed(&reason);
                        // SAFETY: Posten an das Kapselfenster; ist es schon zu, verfällt die Nachricht.
                        unsafe { PostMessageW(window as HWND, WM_HINT_REFRESH, 0, 0) };
                    }
                });
            }
            None => {}
        }
        // SAFETY: eigenes Fenster auf dem eigenen Thread
        unsafe { place(hwnd, visible, width) };
    }

    unsafe extern "system" fn proc_(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        match msg {
            WM_MOUSEACTIVATE => MA_NOACTIVATE as LRESULT,
            WM_HINT_REFRESH => {
                let (visible, width) = ctx().map_or((false, 0), |c| {
                    let model = c.model.lock().unwrap_or_else(PoisonError::into_inner);
                    (model.visible(), model.width_dp())
                });
                place(hwnd, visible, width);
                0
            }
            WM_PAINT => {
                if let Some(c) = ctx() {
                    paint(hwnd, &c);
                    0
                } else {
                    DefWindowProcW(hwnd, msg, wparam, lparam)
                }
            }
            WM_LBUTTONUP => {
                let x = (lparam & 0xffff) as i16 as i32;
                let y = ((lparam >> 16) & 0xffff) as i16 as i32;
                if let Some(c) = ctx() {
                    click(hwnd, &c, x, y);
                }
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::calls::CallProvider;

    fn zoom() -> DetectedCall {
        DetectedCall {
            app_name: "Zoom".into(),
            window_title: "Zoom Meeting".into(),
            provider: CallProvider::Zoom,
            process_path: "C:\\Zoom\\Zoom.exe".into(),
        }
    }

    #[test]
    fn offer_confirm_and_start_with_explicit_consent() {
        let mut m = HintModel::default();
        assert!(m.update(Some(&zoom()), false));
        assert_eq!(m.content().unwrap().title, "Call in Zoom");
        assert_eq!(m.press(HintButton::Confirm), None, "kein Start ohne Zwischenschritt");
        assert_eq!(m.press(HintButton::Start), None);
        assert_eq!(m.step(), Some(HintStep::Confirm));
        assert_eq!(m.press(HintButton::CopyNotice), Some(HintEffect::CopyNotice));
        assert_eq!(m.content().unwrap().buttons[0].0, "Hinweis kopiert");
        assert_eq!(m.press(HintButton::Confirm), Some(HintEffect::StartMeeting(ConsentChannel::Chat)));
        assert!(!m.visible());
        // Während und nach dem Meeting bietet die Kapsel denselben Call nicht erneut an.
        assert!(!m.update(None, true));
        assert!(!m.update(Some(&zoom()), false));
        assert!(!m.update(None, false));
        assert!(m.update(Some(&zoom()), false), "neuer Call, neues Angebot");
    }

    #[test]
    fn failed_start_stays_visible_with_reason_and_confirm_text_fits() {
        let mut m = HintModel::default();
        m.update(Some(&zoom()), false);
        let offer = m.width_dp();
        m.press(HintButton::Start);
        let c = m.content().unwrap();
        let buttons: i32 = c.buttons.iter().map(|(l, b)| button_width_dp(l, *b) + BUTTON_GAP_DP).sum();
        // Der § 201-Satz passt ganz neben die drei Knöpfe, ohne Auslassungspunkte.
        assert!(m.width_dp() - 2 * PAD_DP - buttons >= c.subtitle.chars().count() as i32 * CHAR_DP, "{}", m.width_dp());
        assert!(m.width_dp() > offer);
        assert_eq!(m.press(HintButton::Confirm), Some(HintEffect::StartMeeting(ConsentChannel::Verbal)));
        assert!(!m.visible());
        m.start_failed("Mikrofon wird gerade exklusiv von einer anderen App benutzt.");
        assert!(m.visible(), "Startfehler darf nicht stumm verschwinden");
        assert_eq!(m.step(), Some(HintStep::Confirm));
        assert!(m.content().unwrap().subtitle.starts_with("Start fehlgeschlagen: Mikrofon"));
        assert!(m.width_dp() <= MAX_WIDTH_DP);
        assert!(m.update(Some(&zoom()), false), "nach dem Fehler bleibt die Kapsel für diesen Call");
        m.press(HintButton::CopyNotice);
        assert_eq!(m.content().unwrap().subtitle, "Erst fragen, dann starten (§ 201 StGB).");
    }

    #[test]
    fn dismiss_holds_for_this_call_only() {
        let mut m = HintModel::default();
        m.update(Some(&zoom()), false);
        m.press(HintButton::Dismiss);
        assert!(!m.update(Some(&zoom()), false));
        assert!(!m.update(Some(&zoom()), false));
        m.update(None, false);
        assert!(m.update(Some(&zoom()), false));
        m.press(HintButton::Start);
        assert_eq!(m.press(HintButton::Confirm), Some(HintEffect::StartMeeting(ConsentChannel::Verbal)));
    }
}
