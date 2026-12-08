//! Threads der Erkennung: physische Kerne statt einer festen Zahl. Gemessen 29.11. (Parakeet v3, sherpa-onnx): ein Thread je
//! physischem Kern ist am schnellsten (Ryzen 5 3600: 6 > 8 > 12, SMT-Threads bremsen), mehr als 8 bringt auch auf dem M4 Max
//! nichts mehr. Die Einstellung `num-threads` (> 0) geht immer vor.

use std::collections::HashSet;

/// Obergrenze der automatischen Wahl (M4 Max: 8 Threads schneller als 12)
pub const MAX_AUTO_THREADS: usize = 8;

/// Threads für die Erkennung: `configured` > 0 gewinnt; sonst physische Kerne, höchstens so viele, wie der Prozess nutzen darf
/// (`available` beachtet CPU-Affinität und cgroup-Quoten), begrenzt auf 1 bis `MAX_AUTO_THREADS`.
pub fn resolve_threads(configured: i64, physical: Option<usize>, available: usize) -> i32 {
    if configured > 0 {
        return configured.min(i32::MAX as i64) as i32;
    }
    let available = available.max(1);
    physical.unwrap_or(available).min(available).clamp(1, MAX_AUTO_THREADS) as i32
}

/// Wirksame Threads für die Einstellung `num-threads` auf diesem Rechner
pub fn auto_threads(configured: i64) -> i32 {
    let available = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
    resolve_threads(configured, physical_cores(), available)
}

/// Physische Kerne aus `/proc/cpuinfo` (verschiedene Paare aus `physical id` und `core id`). `None`, wenn die Datei sie nicht
/// nennt (viele ARM-Kerne, manche Container): dann zählen die nutzbaren logischen Kerne.
pub fn physical_cores_from_cpuinfo(text: &str) -> Option<usize> {
    let mut cores = HashSet::new();
    let (mut package, mut core): (Option<&str>, Option<&str>) = (None, None);
    for line in text.lines().chain(std::iter::once("")) {
        if line.trim().is_empty() {
            if let (Some(p), Some(c)) = (package.take(), core.take()) {
                cores.insert((p, c));
            }
            (package, core) = (None, None);
            continue;
        }
        let Some((key, value)) = line.split_once(':') else { continue };
        match key.trim() {
            "physical id" => package = Some(value.trim()),
            "core id" => core = Some(value.trim()),
            _ => {}
        }
    }
    (!cores.is_empty()).then_some(cores.len())
}

#[cfg(target_os = "linux")]
fn physical_cores() -> Option<usize> {
    std::fs::read_to_string("/proc/cpuinfo").ok().and_then(|t| physical_cores_from_cpuinfo(&t))
}

#[cfg(target_os = "macos")]
fn physical_cores() -> Option<usize> {
    let mut n: libc::c_int = 0;
    let mut len = std::mem::size_of::<libc::c_int>();
    // SAFETY: nullterminierter Name, Puffer passt genau zum erwarteten int.
    let rc = unsafe { libc::sysctlbyname(c"hw.physicalcpu".as_ptr(), (&mut n as *mut libc::c_int).cast(), &mut len, std::ptr::null_mut(), 0) };
    (rc == 0 && n > 0).then_some(n as usize)
}

#[cfg(windows)]
fn physical_cores() -> Option<usize> {
    use windows_sys::Win32::System::SystemInformation::{GetLogicalProcessorInformationEx, RelationProcessorCore};
    let mut len = 0u32;
    // SAFETY: erster Aufruf fragt nur die Größe ab; der zweite schreibt höchstens `len` Bytes in den Puffer.
    unsafe {
        GetLogicalProcessorInformationEx(RelationProcessorCore, std::ptr::null_mut(), &mut len);
        if len == 0 {
            return None;
        }
        let mut buf = vec![0u8; len as usize];
        if GetLogicalProcessorInformationEx(RelationProcessorCore, buf.as_mut_ptr().cast(), &mut len) == 0 {
            return None;
        }
        buf.truncate(len as usize);
        Some(count_core_records(&buf)).filter(|n| *n > 0)
    }
}

/// Einträge `SYSTEM_LOGICAL_PROCESSOR_INFORMATION_EX` (Relationship i32, Size u32, …) mit Relationship 0 = Prozessorkern.
/// Byteweise gelesen, damit die Ausrichtung des Puffers keine Rolle spielt.
#[cfg_attr(not(windows), allow(dead_code))]
fn count_core_records(buf: &[u8]) -> usize {
    let (mut offset, mut cores) = (0usize, 0usize);
    while offset + 8 <= buf.len() {
        let relationship = i32::from_le_bytes(buf[offset..offset + 4].try_into().expect("4 Bytes"));
        let size = u32::from_le_bytes(buf[offset + 4..offset + 8].try_into().expect("4 Bytes")) as usize;
        if size == 0 {
            break;
        }
        if relationship == 0 {
            cores += 1;
        }
        offset += size;
    }
    cores
}

#[cfg(not(any(target_os = "linux", target_os = "macos", windows)))]
fn physical_cores() -> Option<usize> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cpuinfo(pairs: &[(u32, u32)]) -> String {
        pairs.iter().enumerate().map(|(i, (p, c))| format!("processor\t: {i}\nphysical id\t: {p}\ncore id\t\t: {c}\nflags\t\t: fpu\n\n")).collect()
    }

    #[test]
    fn ryzen_with_smt_counts_six_physical_cores() {
        // Ryzen 5 3600: 12 logische, je zwei auf einem Kern
        let pairs: Vec<(u32, u32)> = (0..12).map(|i| (0, i % 6)).collect();
        assert_eq!(physical_cores_from_cpuinfo(&cpuinfo(&pairs)), Some(6));
        assert_eq!(resolve_threads(0, Some(6), 12), 6);
    }

    #[test]
    fn two_sockets_and_missing_fields() {
        let pairs = [(0, 0), (0, 1), (1, 0), (1, 1)];
        assert_eq!(physical_cores_from_cpuinfo(&cpuinfo(&pairs)), Some(4));
        assert_eq!(physical_cores_from_cpuinfo("processor : 0\nBogoMIPS : 50\n\nprocessor : 1\n"), None, "ARM ohne core id");
        assert_eq!(physical_cores_from_cpuinfo(""), None);
    }

    #[test]
    fn auto_is_clamped_and_respects_affinity_but_setting_wins() {
        assert_eq!(resolve_threads(0, Some(16), 32), 8, "höchstens 8");
        assert_eq!(resolve_threads(0, Some(6), 2), 2, "taskset/cgroup: nur 2 Kerne erlaubt");
        assert_eq!(resolve_threads(0, None, 4), 4, "ohne Kerninfo: nutzbare logische Kerne");
        assert_eq!(resolve_threads(0, Some(0), 0), 1, "nie 0");
        assert_eq!(resolve_threads(12, Some(6), 12), 12, "num-threads > 0 gewinnt");
        assert_eq!(resolve_threads(3, None, 64), 3);
        let here = auto_threads(0);
        assert!((1..=MAX_AUTO_THREADS as i32).contains(&here), "{here}");
    }

    #[test]
    fn windows_core_records_are_counted_bytewise() {
        let record = |rel: i32, size: u32| {
            let mut v = rel.to_le_bytes().to_vec();
            v.extend_from_slice(&size.to_le_bytes());
            v.resize(size as usize, 0);
            v
        };
        let buf: Vec<u8> = [record(0, 48), record(0, 48), record(2, 80), record(0, 48)].concat();
        assert_eq!(count_core_records(&buf), 3);
        assert_eq!(count_core_records(&[0u8; 7]), 0);
    }
}
