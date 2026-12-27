# How the window of dist/Glance.dmg looks, for dmgbuild: the app, an arrow and the Applications folder.
# scripts/release.sh passes the app as -D app=PATH.
files = [defines["app"]]
symlinks = {"Applications": "/Applications"}
icon = defines["app"] + "/Contents/Resources/Glance.icns"
background = "builtin-arrow"
window_rect = ((300, 300), (640, 280))
icon_locations = {"Glance.app": (140, 120), "Applications": (500, 120)}
icon_size = 128
text_size = 13
format = "ULFO"
