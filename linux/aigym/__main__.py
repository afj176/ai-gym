"""Start AI Gym: python3 -m aigym (from the linux folder), or the installed aigym launcher.

    --screenshot <folder>   render every page to PNG and exit (used by linux/check.sh)
"""
from __future__ import annotations

import sys
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, GLib, Gtk  # noqa: E402

from . import VERSION  # noqa: E402
from .ui import common  # noqa: E402
from .ui.window import PAGES, MainWindow  # noqa: E402

APP_ID = "site.ai_gym.AiGym"


def save_page(window: Gtk.Window, path: Path) -> bool:
    paintable = Gtk.WidgetPaintable.new(window)
    width, height = window.get_width(), window.get_height()
    snapshot = Gtk.Snapshot()
    paintable.snapshot(snapshot, width, height)
    node = snapshot.to_node()
    if node is None:
        return False
    texture = window.get_renderer().render_texture(node, None)
    texture.save_to_png(str(path))
    return True


def screenshots(window: MainWindow, folder: Path, app: Adw.Application) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    names = [p[0] for p in PAGES] + ["Appearance"]
    queue = [(n, False) for n in names] + [(n, True) for n in ("Datasets", "Training lab", "Compare models", "Agent lab")]

    def step() -> bool:
        if not queue:
            app.quit()
            return False
        name, detail = queue[0]
        if getattr(step, "pending", None) != queue[0]:
            window.navigate(name)
            if detail and name in window.demo:
                GLib.timeout_add(600, lambda: (window.demo[name](), False)[1])
            step.pending = queue[0]
            return True
        queue.pop(0)
        target = folder / (name.lower().replace(" & ", "-").replace(" ", "-") + ("-detail" if detail else "") + ".png")
        save_page(window, target)
        print(f"saved {target}", flush=True)
        return True
    GLib.timeout_add(1500, step)


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv if argv is None else argv)
    shots = None
    if "--screenshot" in argv:
        index = argv.index("--screenshot")
        shots = Path(argv[index + 1])
        del argv[index:index + 2]
    app = Adw.Application(application_id=APP_ID)

    def activate(application: Adw.Application) -> None:
        theme = common.Theme()
        window = MainWindow(application, theme)
        window.present()
        if shots:
            screenshots(window, shots, application)

    app.connect("activate", activate)
    GLib.set_application_name("AI Gym")
    return app.run(argv[:1])


if __name__ == "__main__":
    sys.exit(main())
