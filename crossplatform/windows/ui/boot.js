/* ---------- Boot ---------- */
(async function boot() {
  // Zusammen laden, aber den Status erst mit der Konfiguration zeigen: sonst blitzt der Hinweis für „Automatisch“ auf
  const config = loadConfig().catch(() => {});   // fehlt sie, laden Videos und Meetings beim Öffnen nach
  await refreshStatus(config);
  buildNav();
  route();
  requestAnimationFrame(placeIndicator);
  addEventListener("resize", placeIndicator);
  const needOb = S.status?.onboardingDone === false || (S.status?.onboardingDone == null && S.config && S.config.onboardingDone === false);
  // Ohne `obStep` (Vorschau und Tests) geht es am gemerkten Schritt weiter
  const obStep = new URLSearchParams(location.search).get("obStep");
  if (needOb) onboarding(obStep === null ? undefined : +obStep);
  // Klick auf den abgedunkelten Hintergrund schließt jeden Dialog wie Esc.
  addEventListener("mousedown", e => {
    const d = e.target;
    if (!(d instanceof HTMLDialogElement) || !d.open) return;
    const r = d.getBoundingClientRect();
    if (e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom) d.close("cancel");
  });
  // Zurück im Fenster: sofort den echten Zustand zeigen, nicht den von vor dem Minimieren.
  document.addEventListener("visibilitychange", () => { if (!document.hidden) refreshStatus().catch(() => {}); });
  (async function loop() { for (;;) { await new Promise(r => setTimeout(r, $(".ob") ? 350 : S.status?.recording || S.status?.busy || MODEL_BUSY.has(S.status?.modelDownload?.state) ? 600 : 1500)); if (!document.hidden) { try { await refreshStatus(); } catch (e) { console.error(e); } } } })();
})();
