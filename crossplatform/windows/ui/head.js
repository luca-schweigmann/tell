/* Theme vor dem ersten Paint setzen: System folgt prefers-color-scheme, Wahl kommt später aus /api/config */
(function () { var p = "system"; try { p = localStorage.getItem("tell-theme") || "system"; } catch (e) {}
  var t = p === "system" ? (matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark") : p;
  document.documentElement.setAttribute("data-theme", t === "light" ? "light" : "dark"); })();
