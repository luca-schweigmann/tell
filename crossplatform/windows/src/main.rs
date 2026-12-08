// Ohne Konsolenfenster starten; für `tell.exe <befehl>` hängt sich `win::main` an die aufrufende Konsole.
#![cfg_attr(windows, windows_subsystem = "windows")]

fn main() {
    #[cfg(windows)]
    std::process::exit(tell_win::win::main());
    #[cfg(not(windows))]
    {
        eprintln!("tell-win läuft nur unter Windows. Der plattformneutrale Kern liegt in ../tell-core-rs.");
        std::process::exit(1);
    }
}
