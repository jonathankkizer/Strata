# How the disk image's window looks, for dmgbuild (https://dmgbuild.readthedocs.io). Run
# from the top of the repository:
#
#   dmgbuild -s scripts/dmg/settings.py -D app=path/to/Strata.app Strata Strata.dmg
#
# dmgbuild writes the layout itself. Tools that drive the Finder to do it need a screen and
# permission, and now and then a release came out without its layout.
import os

app = defines["app"]  # noqa: F821 (dmgbuild provides it)

format = "ULFO"
filesystem = "APFS"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = os.path.join(app, "Contents/Resources/AppIcon.icns")

background = "scripts/dmg/background.tiff"
window_rect = ((200, 200), (600, 400))
icon_locations = {"Strata.app": (160, 190), "Applications": (440, 190)}
icon_size = 128
text_size = 13
show_status_bar = show_tab_view = show_toolbar = show_pathbar = show_sidebar = False
