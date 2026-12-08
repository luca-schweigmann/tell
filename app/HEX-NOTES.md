# Hex-Notizen (Muster übernommen, kein Code kopiert)

Quelle: `kitlangton/Hex` (archiviert, Swift) und `anomalyco/hex` (Nachfolger), gelesen: README, `docs/hotkey-semantics`, HotKeyProcessor, KeyEventMonitorClient, PasteboardClient, InvisibleWindow, TranscriptionIndicatorView.

- **Hotkey als reine Zustandsmaschine** (idle / press-and-hold / double-tap-lock) mit externen Zeitstempeln, dadurch testbar. Bei uns `HotkeyStateMachine` (Struct), plus Esc-Abbruch und Mindestdauer 200 ms.
- **Zwei Aufnahmemodi**: Halten = Diktat, Doppeltipp = Lock, nächster Tipp stoppt. Eine Fremdtaste kurz nach dem Druck (Option+Taste für Sonderzeichen) verwirft die Aufnahme statt sie zu starten; nach langem Halten wird sie ignoriert.
- **Modifier-only-Hotkeys** über flagsChanged + Keycode (rechte Taste unterscheiden); der Event-Tap wird bei `tapDisabledBy…` wieder eingeschaltet. Abweichung: wir nutzen listen-only (nur Input Monitoring) und starten den Tap erst, wenn die Berechtigung da ist.
- **Paste per Clipboard**: alle Items und alle Typen sichern, Text schreiben, Cmd+V per CGEvent, danach Snapshot zurückschreiben. Zusätzlich bei uns: nur wiederherstellen, wenn der changeCount noch unserer ist, und den Text als „transient“ markieren (Clipboard-Manager).
- **HUD als nicht-aktivierendes Panel**: `.nonactivatingPanel`, `canBecomeKey/Main = false`, Level `.statusBar`, `ignoresMouseEvents`, collectionBehavior `canJoinAllSpaces/fullScreenAuxiliary/stationary`, Position auf dem Bildschirm mit der Maus.
- **Pegelgesteuerte Kapsel** statt Dialog: Hex animiert die Kapsel nach Mikrofon-Pegel; bei uns eine schmale dunkle Pill mit Waveform-Balken, Modus-Badge, Lock-Icon und Latenz-Pill.
- **Berechtigungen als Status mit Neuprüfung** (Accessibility, Mikrofon, Input Monitoring); wir zeigen sie in einem kleinen Fenster, das jede Sekunde neu prüft.
- **Bewusst nicht übernommen**: TCA/Dependencies/Sauce, WhisperKit/Parakeet in der App, Sparkle, Sounds. STT und Politur übernimmt der lokale Python-Daemon.
