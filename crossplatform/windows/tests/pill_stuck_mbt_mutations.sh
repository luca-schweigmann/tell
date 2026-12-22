#!/usr/bin/env bash
# RED→GREEN-Mutationsbeweis für tests/pill_stuck_mbt.rs: baut nacheinander je einen gezielten Hänger in src/hud.rs ein,
# erwartet einen roten MBT, stellt die Datei wieder her und erwartet am Ende grün. Exit 0 nur, wenn jede Mutation gefangen
# wird und der unveränderte Stand grün ist.
#
#   cd crossplatform/windows && bash tests/pill_stuck_mbt_mutations.sh
set -uo pipefail
cd "$(dirname "$0")/.."
src=src/hud.rs
backup=$(mktemp)
cp "$src" "$backup"
trap 'cp "$backup" "$src"; rm -f "$backup"' EXIT

# Nur der Zufalls-MBT (50 Seeds × 100 Übergänge); die gezielten Fälle laufen zusätzlich im normalen `cargo test`
run_mbt() { cargo test -q --test pill_stuck_mbt pill_never_sticks 2>&1; }

# Name | sed-Ausdruck
mutations=(
  "Verlorenes Loslassen beendet das Ziehen nicht|s/self.drag.is_some() \&\& !button_down$/self.drag.is_some() \&\& !button_down \&\& false/"
  "Keine Grenze für „Wandle um …“|s/if now - since >= PROCESSING_PILL_MAX {/if false \&\& now - since >= PROCESSING_PILL_MAX {/"
  "busy_end vergisst busy_since|s/self.busy = self.busy.saturating_sub(1);/self.busy = self.busy.saturating_sub(1); if self.busy == 0 { return; }/"
  "Hinweise laufen nie ab|s/if !self.hovered \&\& self.notice.as_ref().is_some_and(|n| now >= n.until) {/if false \&\& self.notice.as_ref().is_some_and(|n| now >= n.until) {/"
  "Takt läuft ohne Grund weiter (KillTimer fehlt)|s/^        self.busy_since.is_some() \&\& !self.busy_hidden$/        true/"
  "Nachholen als Schalter statt Zähler|s/self.recovering = self.recovering.saturating_sub(1);/self.recovering = 0;/"
  "Klick schließt keinen Hinweis|/pub fn dismiss/,/^    }$/{/^        self.notice = None;$/d}"
  "notify_action: ttl ohne Obergrenze NOTICE_MAX|s/ttl.clamp(0.0, NOTICE_MAX)/ttl.max(0.0)/"
  "notify_action: unendliche oder NaN-Dauer bleibt stehen|s/let ttl = if ttl.is_finite() { ttl.clamp(0.0, NOTICE_MAX) } else { 0.0 };/let ttl = if ttl.is_nan() { 0.0 } else { ttl.max(0.0) };/"
  "set_hover: Maus über der Pille hält nichts an|/pub fn set_hover/,/^    }$/s/^        self.hovered = on;$/        self.hovered = false;/"
  "set_hover: Hover bleibt nach dem Verlassen hängen|/pub fn set_hover/,/^    }$/s/^        self.hovered = on;$/        self.hovered = self.hovered || on;/"
  "set_latched: Ausrasten wird ignoriert|s/self.latched = on \&\& self.recording;/self.latched = self.recording;/"
  "take_action: Knopf schließt den Hinweis nicht|/pub fn take_action/,/^    }$/{/^        self.notice = None;$/d}"
  "take_pressed_action: Loslassen löst die verdrängende Handlung aus|s/if self.action(now).map(|a| a.id.as_str()) != Some(pressed) {/if self.action(now).is_none() {/"
)

fail=0
for m in "${mutations[@]}"; do
  name=${m%%|*}
  expr=${m#*|}
  cp "$backup" "$src"
  sed -i -e "$expr" "$src"
  if cmp -s "$backup" "$src"; then
    echo "FEHLER  Mutation greift nicht: $name"
    fail=1
    continue
  fi
  out=$(run_mbt)
  if [ $? -eq 0 ]; then
    echo "FEHLER  Mutation überlebt (MBT grün): $name"
    fail=1
  else
    first=$(printf '%s\n' "$out" | grep -m1 -E "^Seed [0-9]+" | cut -c1-220)
    echo "RED     $name"
    echo "        ↳ $first"
  fi
done

cp "$backup" "$src"
if run_mbt >/dev/null; then
  echo "GREEN   unveränderter Stand"
else
  echo "FEHLER  unveränderter Stand ist rot"
  fail=1
fi
exit $fail
