# Absatz-diff3 (D-017 · S3)

Swift: `TellCore/Sources/TellSync/ParagraphMerge.swift`. Vektoren: `diff3-vectors.json`.

1. Absätze = `text.split("\n\n")` (leere Absätze bleiben, `join("\n\n")` ist verlustfrei).
2. LCS(base, a) und LCS(base, b) per DP von hinten; Rückverfolgung von vorn: bei Gleichheit Paar nehmen, sonst
   `i` weiterschieben, wenn `t[i+1][j] ≥ t[i][j+1]`, sonst `j`.
3. Stabile Absätze = base-Index, der in beiden LCS vorkommt. Dazwischen liegende Bereiche (`o`, `a`, `b`):
   - `a == o` → `b`; `b == o` → `a`; `a == b` → `a`
   - `o` leer (beide fügen ein) → `a` dann `b`
   - `len(a) == len(b) == len(o)` und an jedem Index ändert höchstens eine Seite (oder beide gleich) → indexweise
     dieselben drei Regeln (Mac ändert Absatz 1, iPhone Absatz 2 → kein Konflikt)
   - sonst Konflikt: `[Konflikt: Version <a>]`, `a` (leer → `(gelöscht)`), `[Konflikt: Version <b>]`, `b` (dito), `[Konflikt: Ende]`,
     jedes als eigener Absatz.
4. `a` ist immer die Fassung mit der niedrigeren Version, `b` die höhere: jedes Gerät erzeugt denselben Text.

Garantie: Jeder Absatz, den `a` oder `b` gegenüber der Basis neu hat, steht im Ergebnis (0 Textverlust).
