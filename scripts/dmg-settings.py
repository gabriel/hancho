"""Finder layout for the Hancho disk image, read by dmgbuild."""

format = "ULMO"
filesystem = "HFS+"
files = [defines["app"]]
symlinks = {"Applications": "/Applications"}
background = defines["background"]
window_rect = ((160, 160), (640, 420))
icon_size = 128
text_size = 14
icon_locations = {"Hancho.app": (155, 182), "Applications": (485, 182)}
show_icon_preview = True
icon = "Resources/Hancho.icns"
