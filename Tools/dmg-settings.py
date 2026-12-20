# dmgbuild settings for the release disk image; Tools/make-dmg.sh passes the paths in.
# Icon places are the centers of the icons, from the window's top left, and match the
# arrow in Tools/draw-dmg-background.swift.
import os.path

app = defines["app"]  # noqa: F821 (dmgbuild provides it)
app_name = os.path.basename(app)

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = defines["volume_icon"]  # noqa: F821
background = defines["background"]  # noqa: F821

window_rect = ((200, 160), (640, 400))
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
show_icon_preview = False
include_icon_view_settings = True
icon_size = 128
text_size = 13
arrange_by = None
icon_locations = {app_name: (170, 180), "Applications": (470, 180)}
hide_extensions = [app_name]
