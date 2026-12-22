//! Absatz-diff3 für Meeting-Notizen und Textdokumente (`contract/diff3.md`), Parität zu Mac `ParagraphMerge.swift`
//! und Android (`tell-android-ffi/src/sync/diff3.rs`). Gemeinsamer Kern für Windows und Linux.

/// Fehler sind feste Codes wie auf Android (`tooLarge`).
pub type Result<T> = std::result::Result<T, &'static str>;

const SEP: &str = "\n\n";
const MAX_PARAGRAPHS: usize = 65_536;

// One bit per cell records the direction at a mismatch. The lengths only
// need the current row. A tie advances the base index on every platform.
fn anchors(base: &[&str], edited: &[&str]) -> Result<Vec<Option<usize>>> {
    let n = base.len();
    let m = edited.len();
    let cells = n.checked_mul(m).ok_or("tooLarge")?;
    if cells > 32 * 1024 * 1024 || n.max(m) > MAX_PARAGRAPHS {
        return Err("tooLarge");
    }
    let mut down = vec![0u64; cells.div_ceil(64)];
    let mut row = vec![0u32; m + 1];
    for i in (0..n).rev() {
        let mut diagonal = 0;
        for j in (0..m).rev() {
            let below = row[j];
            if base[i] == edited[j] {
                row[j] = diagonal + 1;
            } else if below >= row[j + 1] {
                let k = i * m + j;
                down[k / 64] |= 1 << (k % 64);
            } else {
                row[j] = row[j + 1];
            }
            diagonal = below;
        }
    }
    let mut matches = vec![None; n];
    let (mut i, mut j) = (0, 0);
    while i < n && j < m {
        let k = i * m + j;
        if base[i] == edited[j] {
            matches[i] = Some(j);
            i += 1;
            j += 1;
        } else if down[k / 64] & (1 << (k % 64)) != 0 {
            i += 1;
        } else {
            j += 1;
        }
    }
    Ok(matches)
}

struct Output<'a> {
    lines: Vec<&'a str>,
    headings: [&'a str; 2],
    conflicts: usize,
}

impl<'a> Output<'a> {
    fn conflict(&mut self, a: &[&'a str], b: &[&'a str]) {
        self.conflicts += 1;
        for (heading, side) in self.headings.into_iter().zip([a, b]) {
            self.lines.push(heading);
            if side.is_empty() {
                self.lines.push("(gelöscht)");
            } else {
                self.lines.extend_from_slice(side);
            }
        }
        self.lines.push("[Konflikt: Ende]");
    }

    fn resolve(&mut self, base: &[&'a str], a: &[&'a str], b: &[&'a str]) {
        if a == base {
            self.lines.extend_from_slice(b);
        } else if b == base || a == b {
            self.lines.extend_from_slice(a);
        } else if base.is_empty() {
            self.lines.extend_from_slice(a);
            self.lines.extend_from_slice(b);
        } else if base.len() == a.len()
            && base.len() == b.len()
            && (0..base.len()).all(|i| a[i] == base[i] || b[i] == base[i] || a[i] == b[i])
        {
            self.lines
                .extend((0..base.len()).map(|i| if a[i] == base[i] { b[i] } else { a[i] }));
        } else {
            self.conflict(a, b);
        }
    }
}

/// `a` ist die Fassung mit der niedrigeren Version, `b` die höhere; `labels` benennt beide in Konfliktblöcken. `reverted`
/// markiert eine Seite, die ausdrücklich auf die Basis zurückgesetzt wurde (dann bleiben beide Fassungen sichtbar).
/// Rückgabe: zusammengeführter Text und Zahl der Konfliktblöcke.
pub fn merge(
    base: &str,
    a: &str,
    b: &str,
    labels: [&str; 2],
    reverted: [bool; 2],
) -> Result<(String, usize)> {
    if a == b {
        return Ok((a.into(), 0));
    }
    if a == base && !reverted[0] {
        return Ok((b.into(), 0));
    }
    if b == base && !reverted[1] {
        return Ok((a.into(), 0));
    }
    let headings = labels.map(|l| format!("[Konflikt: Version {l}]"));
    let mut out = Output {
        lines: Vec::new(),
        headings: [&headings[0], &headings[1]],
        conflicts: 0,
    };
    if a == base || b == base {
        let sides = [a, b].map(|s| if s.is_empty() { vec![] } else { vec![s] });
        out.conflict(&sides[0], &sides[1]);
    } else {
        let [base, a, b] =
            [base, a, b].map(|s| s.split(SEP).take(MAX_PARAGRAPHS + 1).collect::<Vec<_>>());
        let ma = anchors(&base, &a)?;
        let mb = anchors(&base, &b)?;
        let (mut io, mut ia, mut ib) = (0, 0, 0);
        for i in 0..base.len() {
            if let (Some(x), Some(y)) = (ma[i], mb[i]) {
                out.resolve(&base[io..i], &a[ia..x], &b[ib..y]);
                out.lines.push(base[i]);
                (io, ia, ib) = (i + 1, x + 1, y + 1);
            }
        }
        out.resolve(&base[io..], &a[ia..], &b[ib..]);
    }
    Ok((out.lines.join(SEP), out.conflicts))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn all_contract_cases_including_repeated_and_empty_paragraphs() {
        let v: Value = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../contract/diff3-vectors.json"
        )))
        .unwrap();
        let cases = v["cases"].as_array().unwrap();
        assert_eq!(cases.len(), 16);
        let labels = ["a", "b"].map(|k| v["labels"][k].as_str().unwrap());
        for case in cases {
            let [base, a, b] = ["base", "a", "b"].map(|k| case[k].as_str().unwrap());
            let (text, conflicts) = merge(base, a, b, labels, [false; 2]).unwrap();
            assert_eq!(text, case["merged"], "{}", case["name"]);
            assert_eq!(conflicts as u64, case["conflicts"], "{}", case["name"]);
        }
    }

    #[test]
    fn no_new_paragraph_is_lost_across_insert_edit_and_delete_combinations() {
        fn changes(mut mask: usize, side: char) -> String {
            let mut out = vec![];
            for base in ["A", "B", "C"] {
                match mask % 4 {
                    0 => out.push(base.to_owned()),
                    1 => out.push(format!("{base}-{side}")),
                    2 => out.extend([format!("new-{base}-{side}"), base.to_owned()]),
                    _ => {}
                }
                mask /= 4;
            }
            out.join(SEP)
        }
        for i in 0..64 {
            for j in 0..64 {
                let a = changes(i, 'a');
                let b = changes(j, 'b');
                let (merged, _) = merge("A\n\nB\n\nC", &a, &b, ["a", "b"], [false; 2]).unwrap();
                for p in a.split(SEP).chain(b.split(SEP)).filter(|p| p.contains('-')) {
                    assert!(merged.split(SEP).any(|line| line == p));
                }
            }
        }
    }

    #[test]
    fn explicit_reversion_keeps_both_versions_visible() {
        let (text, n) = merge("", "", "change", ["a", "b"], [true, false]).unwrap();
        assert_eq!(n, 1);
        assert_eq!(text,"[Konflikt: Version a]\n\n(gelöscht)\n\n[Konflikt: Version b]\n\nchange\n\n[Konflikt: Ende]");
    }

    #[test]
    fn excessive_comparison_cost_never_silently_chooses_one_version() {
        assert_eq!(
            merge(
                &"a\n\n".repeat(8192),
                &"b\n\n".repeat(8192),
                "c",
                ["a", "b"],
                [false; 2]
            ),
            Err("tooLarge")
        );
    }
}
