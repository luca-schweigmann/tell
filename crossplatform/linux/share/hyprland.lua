-- Tell für Hyprland. Einbinden mit einer Zeile am Ende von ~/.config/hypr/hyprland.lua:
--   dofile(os.getenv("HOME") .. "/.local/share/tell/current/share/hyprland.lua")

-- Taste halten oder antippen, sprechen, loslassen oder nochmal antippen. Andere Taste: vor dem dofile `tell_key = "F9"` setzen.
local key = tell_key or "Control_R"
local tell = os.getenv("HOME") .. "/.local/bin/tell trigger fire primary "

hl.bind(key, hl.dsp.exec_cmd(tell .. "press"), { ignore_mods = true, non_consuming = true })
hl.bind(key, hl.dsp.exec_cmd(tell .. "release"), { ignore_mods = true, non_consuming = true, release = true })

-- Der Dienst braucht die Adresse dieser Sitzung, um einfügen zu können
hl.on("hyprland.start", function()
  hl.exec_cmd("systemctl --user import-environment WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE XDG_CURRENT_DESKTOP; systemctl --user restart tell.service")
end)
