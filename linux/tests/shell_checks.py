"""Shell, profile-safety and child-process checks for the Linux client (no network).

    python3 linux/tests/shell_checks.py

Covers: children that die with AI Gym (PR_SET_PDEATHSIG from a long-lived spawner thread, process-group cleanup,
run() timeouts) and that every spawn goes through aigym/children.py; unreadable profile files that are kept and
never overwritten (appearance.json, model-library.json, ai-connections.json, training-bundles.json,
model-download-settings.json) with Windows' messages; the saved window placement; FriendlyName; the high-contrast
stylesheet. The window checks (title bar search, the running model, one lab operation at a time, Esc, Ctrl+Tab and
closing while work runs) run under Xvfb, which this script starts itself when there is no display.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
scratch = tempfile.TemporaryDirectory()
os.environ["AIGYM_DATA_HOME"] = scratch.name
ROOT = Path(scratch.name)

from aigym import brand, children, connections, hubmodels, models, store, training  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # A killed child of ours stays a zombie until reaped; a zombie is not running.
    try:
        state = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
        return state != "Z"
    except OSError:
        return False


def gone_within(pid: int, seconds: float) -> bool:
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if not alive(pid):
            return True
        time.sleep(0.05)
    return not alive(pid)


def child_checks() -> None:
    # 1. A child started from a short-lived worker thread outlives that thread (the death signal follows the forking
    #    thread, so children are forked from the app-long spawner thread).
    holder: dict = {}
    worker = threading.Thread(target=lambda: holder.update(p=children.popen(["sleep", "30"])))
    worker.start()
    worker.join()
    time.sleep(0.3)
    process = holder["p"]
    check(process.poll() is None, "a child started from a finished worker thread keeps running")
    check(os.getpgid(process.pid) == process.pid, "each child leads its own process group")
    children.kill_all()
    check(gone_within(process.pid, 3), "kill_all stops the child")
    process.wait(5)

    # 2. AI Gym killed outright (SIGKILL, no cleanup): its children die with it.
    script = ("import sys, time; sys.path.insert(0, sys.argv[1]); from aigym import children; "
              "p = children.popen(['sleep', '60']); print(p.pid, flush=True); time.sleep(60)")
    parent = subprocess.Popen([sys.executable, "-c", script, str(HERE.parent)], stdout=subprocess.PIPE, text=True)
    pid = int(parent.stdout.readline())
    check(alive(pid), "the owned child is running while AI Gym runs")
    parent.kill()
    parent.wait(5)
    check(gone_within(pid, 3), "a child dies when AI Gym is killed (PR_SET_PDEATHSIG)")

    # 3. AI Gym quitting normally: the whole process group goes, a child's own helpers included.
    script = ("import sys; sys.path.insert(0, sys.argv[1]); from aigym import children; "
              "p = children.popen(['sh', '-c', 'sleep 60 & echo $!; wait'], stdout=-1, text=True); print(p.stdout.readline().strip(), flush=True)")
    done = subprocess.run([sys.executable, "-c", script, str(HERE.parent)], capture_output=True, text=True, timeout=20)
    grandchild = int(done.stdout.strip())
    check(gone_within(grandchild, 3), "a child's own helper process is stopped when AI Gym exits")

    # 4. SIGTERM to AI Gym is handled the same way by the window (GLib signal handler); here, run() with a timeout.
    started = time.monotonic()
    try:
        children.run(["sh", "-c", "sleep 30 & sleep 30"], timeout=0.5)
        check(False, "run() raises on timeout")
    except subprocess.TimeoutExpired:
        check(time.monotonic() - started < 10, "run() kills the child's process group when its time is up")
    done = children.run(["sh", "-c", "echo out; echo err >&2; exit 3"], capture_output=True)
    check(done.returncode == 3 and done.stdout == b"out\n" and done.stderr == b"err\n", "run() captures output and the exit code like subprocess.run")

    # 5. Every child process the app starts goes through children.py.
    offenders = []
    for path in (HERE.parent / "aigym").rglob("*.py"):
        if path.name == "children.py":
            continue
        text = path.read_text(encoding="utf-8")
        for pattern in (r"subprocess\.(Popen|run|call|check_call|check_output)\(", r"os\.(system|fork|spawn\w*|exec\w*)\(", r"os\.popen\("):
            for match in re.finditer(pattern, text):
                offenders.append(f"{path.name}: {match.group(0)}")
    check(not offenders, "every spawn goes through aigym/children.py" + (f" (found {offenders})" if offenders else ""))


def write(name: str, text: str) -> Path:
    path = ROOT / name
    path.write_text(text, encoding="utf-8")
    return path


def unchanged_after(path: Path, action) -> tuple[bool, Exception | None]:
    before = path.read_bytes()
    caught = None
    try:
        action()
    except Exception as error:  # noqa: BLE001 - the caller checks the type and text
        caught = error
    return path.read_bytes() == before, caught


def profile_checks() -> None:
    # appearance.json
    path = write("appearance.json", "{ not json")
    loaded = brand.Appearance.load()
    check(not loaded.readable and loaded.error, "an unreadable appearance.json is reported")
    kept, error = unchanged_after(path, lambda: (setattr(loaded, "theme", "Dark"), loaded.save()))
    check(kept and isinstance(error, ValueError) and str(error) == "Repair appearance.json before changing appearance.",
          "an unreadable appearance.json is never overwritten, with Windows' message")
    path = write("appearance.json", "[1, 2]")
    check(not brand.Appearance.load().readable, "an appearance.json that is not an object is unreadable")
    write("appearance.json", json.dumps({"Theme": "Dark", "FontSize": 16, "ReducedMotion": True, "Window": {"X": 120, "Y": 80, "Width": 1500, "Height": 940, "Maximized": False}, "Palette": "Studio"}))
    loaded = brand.Appearance.load()
    check(loaded.readable and loaded.window == {"X": 120, "Y": 80, "Width": 1500, "Height": 940, "Maximized": False}, "the saved window placement is read")
    loaded.window = dict(loaded.window, Width=1200, Height=800, Maximized=True)
    loaded.palette = "Studio"
    loaded.save()
    saved = json.loads((ROOT / "appearance.json").read_text(encoding="utf-8"))
    check(list(saved) == ["Theme", "FontSize", "ReducedMotion", "Window", "Palette"] and saved["FontSize"] == 16
          and saved["Window"] == {"X": 120, "Y": 80, "Width": 1200, "Height": 800, "Maximized": True},
          "appearance.json keeps Windows' field order, FontSize and the position, with the new size and Maximized")
    check(brand.placement({"Width": 300, "Height": 200}) is None and brand.placement({"Width": "x"}) is None, "a placement too small or malformed is not restored")
    (ROOT / "appearance.json").unlink()
    check(brand.Appearance.load().readable, "a missing appearance.json is not an error")

    # model-library.json
    path = write("model-library.json", "{ broken")
    check((models.library_settings_error() or "").startswith("Model settings could not be read: "), "an unreadable model-library.json is reported with Windows' message")
    check(models.library_settings()["Locations"] == [], "an unreadable model-library.json reads as empty settings")
    kept, error = unchanged_after(path, lambda: models.save_library_settings(models.library_settings()))
    check(kept and isinstance(error, ValueError) and str(error) == models.LIBRARY_UNREADABLE, "an unreadable model-library.json is never overwritten")
    path = write("model-library.json", json.dumps({"Locations": [{"Name": "x", "Path": "relative/folder"}]}))
    kept, error = unchanged_after(path, lambda: models.save_library_settings({"Locations": []}))
    check(models.library_settings_error() is not None and kept and isinstance(error, ValueError), "model locations must be absolute paths, as on Windows")
    write("model-library.json", json.dumps({"Locations": [{"Name": "x", "Path": "/models"}], "Python": "/usr/bin/python3"}))
    check(models.library_settings_error() is None and models.library_settings()["Python"] == "/usr/bin/python3", "a readable model-library.json reads")
    models.save_library_settings(dict(models.library_settings(), IncludeCommon=False))
    check(json.loads((ROOT / "model-library.json").read_text(encoding="utf-8"))["IncludeCommon"] is False, "a readable model-library.json saves")

    # ai-connections.json
    for text, why in (("[{ broken", "invalid JSON"), ('{"Id": "x"}', "an object instead of a list"), ('["text"]', "entries that are not connections")):
        path = write("ai-connections.json", text)
        check(connections.load() == [] and (connections.load_error() or "").startswith(connections.UNREADABLE),
              f"an unreadable ai-connections.json ({why}) lists nothing and says why")
        kept, error = unchanged_after(path, lambda: connections.upsert(connections.Connection("a", "A", "http://127.0.0.1:8080/", "m")))
        check(kept and isinstance(error, connections.Unreadable) and str(error).startswith("AI settings could not be read. Existing file preserved."),
              f"an unreadable ai-connections.json ({why}) is never overwritten")
    path = write("ai-connections.json", "[{ broken")

    class Exited:
        pid = 1

        def poll(self):
            return 0
    serving = models.Serving()
    serving.servers.append(type("Server", (), {"process": Exited(), "connection": connections.Connection("a", "A", "http://127.0.0.1:8080/", "m")})())
    kept, error = unchanged_after(path, serving.stop_all)
    check(kept and error is None and not serving.servers, "stopping a model with an unreadable ai-connections.json stops it and keeps the file")
    (ROOT / "ai-connections.json").unlink()
    connections.upsert(connections.Connection("a", "A", "http://127.0.0.1:8080/", "m"))
    check(connections.load_error() is None and [c.id for c in connections.load()] == ["a"], "a readable ai-connections.json saves and loads")

    # training-bundles.json
    path = write("training-bundles.json", "{ broken")
    check(training.recent_bundles() == [], "an unreadable training-bundles.json lists no bundles")
    kept, error = unchanged_after(path, lambda: training.remember_bundle("x", ROOT))
    check(kept and isinstance(error, ValueError), "an unreadable training-bundles.json is never overwritten")

    # model-download-settings.json
    path = write("model-download-settings.json", "{ broken")
    folder = ROOT / "downloads"
    folder.mkdir()
    kept, error = unchanged_after(path, lambda: hubmodels.save_download_folder(str(folder)))
    check(kept and isinstance(error, ValueError), "an unreadable model-download-settings.json is never overwritten")


def install_checks() -> None:
    """linux/install.sh into a scratch home: the icon set, AppStream metainfo, and a running AI Gym is never replaced."""
    home = Path(tempfile.mkdtemp())
    env = {k: v for k, v in os.environ.items() if k not in ("XDG_DATA_HOME", "AIGYM_DATA_HOME")} | {"HOME": str(home)}
    script = str(HERE.parent / "install.sh")
    done = subprocess.run(["sh", script], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
    share = home / ".local" / "share"
    check(done.returncode == 0 and (share / "aigym" / "app" / "aigym" / "__main__.py").exists() and (home / ".local" / "bin" / "aigym").exists(),
          "install.sh installs the app and the launcher" + ("" if done.returncode == 0 else f" ({done.stderr.strip()})"))
    sizes = [16, 22, 24, 32, 48, 64, 128, 256]
    icons = [share / "icons" / "hicolor" / f"{s}x{s}" / "apps" / "site.ai_gym.AiGym.png" for s in sizes]
    check(all(p.exists() for p in icons), "install.sh installs the full hicolor icon set")
    import struct
    check(all(struct.unpack(">II", p.read_bytes()[16:24]) == (s, s) for p, s in zip(icons, sizes)), "each icon has its own size")
    metainfo = share / "metainfo" / "site.ai_gym.AiGym.metainfo.xml"
    import xml.etree.ElementTree as ElementTree
    root = ElementTree.parse(metainfo).getroot() if metainfo.exists() else None
    check(root is not None and root.findtext("id") == "site.ai_gym.AiGym" and root.find("launchable").text == "site.ai_gym.AiGym.desktop",
          "install.sh installs the AppStream metainfo for the desktop file")
    check((share / "applications" / "site.ai_gym.AiGym.desktop").exists(), "install.sh installs the desktop file")

    # A running AI Gym (python3 -m aigym from the install folder): refused without a terminal, closed with --yes.
    app = share / "aigym" / "app"
    fake = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "-m", "aigym"], cwd=str(app))
    time.sleep(0.3)
    marker = app / "aigym" / "marker"
    marker.write_text("kept", encoding="utf-8")
    done = subprocess.run(["sh", script], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
    check(done.returncode == 1 and "AI Gym is running" in done.stderr and marker.exists() and fake.poll() is None,
          "install.sh refuses to replace a running AI Gym")
    done = subprocess.run(["sh", script, "--yes"], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
    check(done.returncode == 0 and fake.wait(10) is not None and not marker.exists(), "install.sh --yes closes the running AI Gym, then replaces it")
    done = subprocess.run(["sh", script, "--uninstall"], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=120)
    check(done.returncode == 0 and not app.exists() and not any(p.exists() for p in icons) and not metainfo.exists(),
          "install.sh --uninstall removes the app, every icon and the metainfo")
    package = (HERE.parent / "package.sh").read_text(encoding="utf-8")
    check('cp -R "$here/data" "$stage/data"' in package, "the release package carries the metainfo with install.sh")
    shutil.rmtree(home, ignore_errors=True)


def window_checks() -> None:
    import gi
    gi.require_version("Gtk", "4.0")
    gi.require_version("Adw", "1")
    from gi.repository import Adw, GLib, Gtk

    from aigym.ui import common
    from aigym.ui import window as shell

    check(common.friendly_name("unsloth/Qwen3-4B-Instruct-2507-Q4_K_M") == "Qwen3-4B Instruct-2507", "FriendlyName drops the owner and the quantization")
    check(common.friendly_name("Phi-3-mini-4B") == "Phi-3-mini · 4B" and common.friendly_name("Llama-3.1-8B-UD-IQ2_XXS") == "Llama-3.1 · 8B",
          "FriendlyName separates the parameter count as Windows does")
    palette = brand.palettes()[0]
    contrast = common.css_for(palette, False, True)
    check("@define-color" not in contrast and "@window_fg_color" in contrast and palette.light["accent"] not in contrast,
          "high contrast follows the system's colours instead of the palette")
    check("@define-color accent_bg_color" in common.css_for(palette, True), "the normal stylesheet still applies the palette")

    write("appearance.json", json.dumps({"Theme": "Default", "FontSize": 14, "ReducedMotion": False,
                                         "Window": {"X": 40, "Y": 30, "Width": 1100, "Height": 760, "Maximized": False}, "Palette": "Studio"}))
    app = Adw.Application(application_id="site.ai_gym.AiGym.Checks")
    failures: list[str] = []

    def activate(application) -> None:
        try:
            run_window_checks(application, Adw, GLib, Gtk, common, shell)
        except SystemExit as error:
            failures.append(str(error))
        except Exception as error:  # noqa: BLE001
            import traceback
            traceback.print_exc()
            failures.append(f"FAIL window checks raised {error!r}")
        application.quit()
    app.connect("activate", activate)
    app.run([])
    if failures:
        raise SystemExit(failures[0])


def pump(GLib, seconds: float = 0.2) -> None:
    loop = GLib.MainLoop()
    GLib.timeout_add(int(seconds * 1000), lambda: (loop.quit(), False)[1])
    loop.run()


def pump_until(GLib, met, seconds: float = 20.0) -> None:
    """Runs the main loop until the condition holds: a busy computer may take long to deliver a background result."""
    deadline = time.monotonic() + seconds
    while not met() and time.monotonic() < deadline:
        pump(GLib, 0.05)


def run_window_checks(app, Adw, GLib, Gtk, common, shell) -> None:
    theme = common.Theme()
    window = shell.MainWindow(app, theme)
    window.present()
    pump(GLib, 1.0)
    check(window.get_default_size() == (1100, 760), "the window reopens at its saved size")

    # Title bar search.
    commands = window.search_items()
    expected = ["Home", "Datasets", "Training lab", "Compare models", "Agent lab", "Appearance", "Models · Model library", "Models · Running models",
                "Models · Runtime setup", "Models · Find models on Hugging Face", "Models · Model downloads", "Connections"]
    check(list(commands)[:len(expected)] == expected, "the search lists every page and view in Windows' order")
    window.search_sources["datasets"] = lambda: [("Dataset · Support chats", lambda: window.navigate("Datasets")), ("Dataset · Support chats", lambda: None)]
    commands = window.search_items()
    check("Dataset · Support chats" in commands and "Dataset · Support chats (2)" in commands, "saved datasets are searchable and duplicates are numbered")
    window.search_commands = commands
    check(window.search_matches("conn") == ["Connections"] and len(window.search_matches("")) <= 40, "the search filters case-insensitively, at most 40 results")
    window.focus_search()
    pump(GLib)
    window.search.set_text("runtime")
    pump(GLib)
    check(window.search_popover.get_visible() and window.search_list.get_row_at_index(0) is not None
          and window.search_list.get_row_at_index(0).key == "Models · Runtime setup", "typing in the search opens the matching list")
    window._search_submit()
    pump(GLib)
    check(window.stack.get_visible_child_name() == "Models & connections" and window.search.get_text() == "", "Enter opens the first match and clears the search")
    window.show_connections()
    pump(GLib)
    outer = shell._stack_with(window.pages["Models & connections"], "connections")
    check(outer is not None and outer.get_visible_child_name() == "connections", "Connections opens the Connections view")
    check(any(isinstance(c, Gtk.ShortcutController) for c in _controllers(window)), "Ctrl+K is bound")

    # Ctrl+Tab switches the page's views.
    window.set_focus(None)
    switchers = window.view_switchers()
    check(len(switchers) >= 1, "the Models page's view switchers are found")
    before = outer.get_visible_child_name()
    check(window.cycle_view() and outer.get_visible_child_name() != before, "Ctrl+Tab moves to the next view")
    check(window.cycle_view(reverse=True) and outer.get_visible_child_name() == before, "Ctrl+Shift+Tab moves back")

    # One lab operation at a time; Esc stops it; closing waits for it.
    stopped: list[str] = []
    told: list[tuple[str, str]] = []
    check(window.begin_operation(lambda: stopped.append("first"), lambda t, tone: told.append((t, tone))), "a lab operation starts")
    check(window.status.get_text() == "Working · press Esc to stop at the next safe point" and window.busy.get_visible() and not window.idle_dot.get_visible(),
          "the status bar shows the spinner and Windows' working text")
    check(not window.begin_operation(lambda: stopped.append("second"), lambda t, tone: told.append((t, tone))) and told == [("Finish or cancel the current lab operation first.", "warn")],
          "a second lab operation is refused with Windows' message")
    entry = Gtk.Entry()
    check(window._in_field(entry) and not window._in_field(window.nav), "Esc in a text field leaves the field instead of stopping work")
    window.set_focus(None)
    check(window._escape_pressed(None, shell.Gdk.KEY_Escape, 0, 0) and stopped == ["first"], "Esc stops the active operation")
    check(window._closing() is True and window.status.get_text() == "Stopping active work. Close again when it finishes.",
          "closing while work runs stops it and keeps the window open")
    window.end_operation()
    check(window.status.get_text() == "Ready · local AI workspace" and not window.busy.get_visible(), "the status returns to Ready when the operation ends")
    done: list = []
    window.begin_operation(lambda: None)
    window.run_operation(lambda: 42, done.append)
    pump_until(GLib, lambda: done)
    check(done == [42] and not window.lab_busy, f"run_operation ends the operation before reporting {done} {window.operations}")
    scanning = {"on": True}
    window.register_busy(lambda: scanning["on"], lambda: scanning.update(on=False))
    check(window._closing() is True and scanning["on"] is False, "closing cancels a scan and waits for it")

    # The running model rides in the title bar.
    class Alive:
        pid = 1

        def poll(self):
            return None

    class FakeModel:
        name = "unsloth/Qwen3-4B-Instruct-2507-Q4_K_M"
    server = type("Server", (), {"model": FakeModel(), "connection": connections.Connection("s1", "S", "http://127.0.0.1:18210/", "m"), "process": Alive()})()
    window.services.serving.servers.append(server)
    window._update_running()
    check(window.running.get_visible() and window.running.get_text() == "Running · Qwen3-4B Instruct-2507"
          and "http://127.0.0.1:18210/" in (window.running.get_tooltip_text() or ""), "the running model shows in the title bar with its endpoint")
    window.services.serving.servers.append(type("Server", (), {"model": FakeModel(), "connection": connections.Connection("s2", "S", "http://127.0.0.1:18211/", "m"), "process": Alive()})())
    window._update_running()
    check(window.running.get_text() == "2 models running", "several running models are counted")
    window.services.serving.servers.clear()
    window._update_running()
    check(not window.running.get_visible(), "the indicator goes when nothing runs")

    # Placement and an unreadable appearance.json.
    window.set_default_size(1234, 777)
    window.save_placement()
    saved = json.loads((ROOT / "appearance.json").read_text(encoding="utf-8"))["Window"]
    check(saved == {"X": 40, "Y": 30, "Width": 1234, "Height": 777, "Maximized": False}, "closing saves the window size and keeps the saved position")
    (ROOT / "appearance.json").write_text("{ broken", encoding="utf-8")
    theme.preferences = brand.Appearance.load()
    before = (ROOT / "appearance.json").read_bytes()
    window.save_placement()
    try:
        theme.update(theme="Dark")
        refused = False
    except ValueError as error:
        refused = str(error) == "Repair appearance.json before changing appearance."
    check(refused and (ROOT / "appearance.json").read_bytes() == before, "an unreadable appearance.json refuses changes and placement and stays as it is")
    add_dataset_checks(window, GLib)
    other = shell.MainWindow(app, common.Theme())
    check(other.status.get_text().startswith("Appearance could not be read: "), "the status bar says the appearance could not be read")
    other.destroy()
    window.destroy()


def add_dataset_checks(window, GLib) -> None:
    """Reading, converting, checking and saving run off the main loop; what they were for may be gone when they end."""
    from aigym import datasets, sources
    from aigym.ui import datasets_page

    add = window.add_dataset
    root = ROOT / "added"
    root.mkdir()
    said: list[str] = []
    show, datasets_page.Notice.show = datasets_page.Notice.show, lambda self, text, tone="info": said.append(f"{tone}: {text}")

    def csv(name: str, rows: int = 6) -> str:
        (root / name).write_text("prompt,response\n" + "".join(f"{name} {i},answer {i}\n" for i in range(rows)), encoding="utf-8")
        return str(root / name)

    def settled() -> bool:
        return (not add.state["loading"] and not add.state["rereading"]
                and all(x.conversion is not None or x.error is not None for x in add.items))

    def opened(*names: str) -> None:
        add.reset()
        window.demo["Datasets add"]([csv(n) for n in names])
        pump_until(GLib, lambda: len(add.items) == len(names) and settled())

    # Each re-read waits until it is let go, so the list can change under it.
    gates: list[threading.Event] = []
    ended: list[str] = []
    real = sources.read_delimited

    def slow(path, delimiter, header, cancel=None):
        gate = threading.Event()
        gates.append(gate)
        gate.wait(20)
        try:
            return real(path, delimiter, header, cancel)
        except BaseException as error:
            ended.append(type(error).__name__)
            raise

    def waiting(count: int) -> None:
        pump_until(GLib, lambda: len(gates) == count)

    try:
        sources.read_delimited = slow
        opened("a.csv", "b.csv")
        check([len(x.conversion.examples) for x in add.items] == [6, 6] and add.to_check.get_sensitive(), "two files open in the background")
        add.header.set_active(False)
        waiting(1)
        check(not add.to_check.get_sensitive(), "a file being read again cannot be checked yet")
        add.header.set_active(True)
        waiting(2)
        for gate in gates:
            gate.set()
        pump_until(GLib, settled)
        pump(GLib)
        check(ended == ["Cancelled"] and add.items[1].header is True and len(add.items[1].table.rows) == 6, "a newer header choice stops the older one, and wins")

        gates.clear()
        add.header.set_active(False)
        waiting(1)
        add.remove_current()
        gates[0].set()
        pump(GLib, 0.5)
        check([x.table.file for x in add.items] == ["a.csv"] and add.state["current"] is add.items[0] and settled() and add.to_check.get_sensitive(),
              "a file removed while it was read again stays removed")

        gates.clear()
        add.header.set_active(False)
        waiting(1)
        add.reset()
        gates[0].set()
        pump(GLib, 0.5)
        check(not add.items and add.state["current"] is None and not add.state["rereading"], "a view closed while a file was read again stays empty")

        gates.clear()
        opened("a.csv", "b.csv")
        add.state["held_item"] = add.items[1]
        add.header.set_active(False)
        waiting(1)
        window_list = add.files
        window_list.select_row(window_list.get_row_at_index(0))
        gates[0].set()
        pump_until(GLib, settled)
        check(len(add.items[1].table.rows) == 7 and add.state["current"] is add.items[0] and add.state["held_item"] is add.items[1] and not add.items[1].header
              and add.items[1].conversion is not None, "a file read again while another is shown is replaced in place, converted and still held out")

        def no_memory(*_args, **_kwargs):
            raise MemoryError()
        sources.read_delimited = no_memory
        said.clear()
        add.header.set_active(False)
        pump_until(GLib, lambda: bool(said))
        pump(GLib)
        check(said == ["error: This computer ran out of memory. Close other apps, stop a running model, or use a smaller file."] and add.header.get_active()
              and settled(), "running out of memory while reading again is shown, and the choice goes back")
    finally:
        sources.read_delimited = real

    # Files that arrive after the view was closed are not added; one that cannot be read never hides the others.
    gate = threading.Event()
    read, limit = sources.read_file, sources.MAX_ROWS
    try:
        sources.read_file = lambda *args: (gate.wait(20), read(*args))[1]
        add.reset()
        window.demo["Datasets add"]([csv("late.csv")])
        pump(GLib)
        add.reset()
        gate.set()
        pump(GLib, 0.5)
        check(not add.items and not add.state["loading"], "files read for a view that was closed are not added")

        def picky(path, cancel=None):
            if "bad" in path:
                raise MemoryError()
            return read(path, cancel)
        sources.read_file = picky
        sources.MAX_ROWS = 4
        said.clear()
        window.demo["Datasets add"]([csv("bad.csv"), csv("good.csv")])
        pump_until(GLib, lambda: bool(add.items))
        check([x.table.file for x in add.items] == ["good.csv"] and said[0].startswith("error: bad.csv was not added. This computer ran out of memory")
              and said[1].startswith("warn: good.csv is too large to read whole. AI Gym read its first 4 rows;"),
              "a file that does not fit is reported beside the others, and one that was cut short says so")
    finally:
        sources.read_file, sources.MAX_ROWS = read, limit

    # The check and the save, with a view that is left meanwhile.
    real_check, real_save, real_convert = sources.check, sources.save, sources.convert
    try:
        opened("a.csv", "b.csv")
        runs: list = []

        def slow_check(examples, options, held=None, cancel=None):
            runs.append(cancel)
            if len(runs) == 1:
                cancel.wait(20)
            return real_check(examples, options, held, cancel)
        sources.check = slow_check
        add.check()
        pump_until(GLib, lambda: len(runs) == 1)
        check(not add.save.get_sensitive() and add.save_reason.get_text() == "Checking…", "nothing can be saved while the check runs")
        add.choose_own_split()
        pump_until(GLib, lambda: add.state["report"] is not None)
        check(len(runs) == 2 and runs[0].is_set() and add.state["report"].own_held_out is not None and add.save.get_sensitive(), "a newer check stops the older one")

        def broken(*_args, **_kwargs):
            raise MemoryError()
        sources.check = broken
        add.choose_own_split()
        pump_until(GLib, lambda: add.save_reason.get_text().startswith("This computer ran out of memory"))
        check(not add.save.get_sensitive() and add.state["report"] is None, "a check that runs out of memory says so and saves nothing")
        sources.check = real_check
        add.choose_own_split()
        pump_until(GLib, lambda: add.state["report"] is not None)

        sources.save = broken
        add.save.emit("clicked")
        pump_until(GLib, lambda: add.save_reason.get_text().startswith("This computer ran out of memory"))
        check(add.save.get_sensitive() and len(add.items) == 2, "a save that runs out of memory says so and can be tried again")
        hold = threading.Event()
        sources.save = lambda *args: (hold.wait(20), real_save(*args))[1]
        add.save.emit("clicked")
        pump(GLib)
        check(not add.save.is_sensitive() and add.save_reason.get_text() == "Saving…", "saving leaves the window free and cannot be started twice")
        add.reset()
        hold.set()
        pump_until(GLib, lambda: not add.state["saving"])
        pump_until(GLib, lambda: any("Saved 1" in x or "Saved" in x for x in said))
        check(len(datasets.load(store.root())[0]) >= 1 and not add.items, "a dataset saved after the view was left is still saved and shown")
        sources.save = real_save

        # A mapping changed while another file is converting leaves that one alone.
        opened("a.csv", "b.csv")
        sources.convert = broken
        add.map_tiles[0].emit("clicked")
        pump_until(GLib, lambda: add.items[1].error is not None)
        check(add.items[1].error.startswith("This computer ran out of memory") and add.items[0].conversion is not None and not add.to_check.get_sensitive(),
              "a conversion that runs out of memory says so on its own file")
    finally:
        sources.check, sources.save, sources.convert = real_check, real_save, real_convert
        datasets_page.Notice.show = show
    add.reset()


def _controllers(widget) -> list:
    model = widget.observe_controllers()
    return [model.get_item(i) for i in range(model.get_n_items())]


def main() -> None:
    if "--window" in sys.argv:
        window_checks()
        print(f"{checks} window checks passed")
        return
    child_checks()
    profile_checks()
    install_checks()
    for name in ("appearance.json", "model-library.json", "ai-connections.json", "training-bundles.json", "model-download-settings.json"):
        (ROOT / name).unlink(missing_ok=True)
    # The window checks need a display: start them under Xvfb when there is none.
    command = [sys.executable, __file__, "--window"]
    if not os.environ.get("DISPLAY") and not os.environ.get("WAYLAND_DISPLAY") and shutil.which("xvfb-run"):
        command = ["xvfb-run", "-a", "dbus-run-session", "--"] + command
    done = subprocess.run(command, capture_output=True, text=True, timeout=300)
    output = done.stdout.strip().splitlines()
    print("\n".join(line for line in output if line.startswith(("PASS", "FAIL"))))
    if done.returncode != 0 or not output or "window checks passed" not in output[-1]:
        print(done.stdout[-4000:], done.stderr[-4000:])
        raise SystemExit("FAIL window checks")
    window_count = int(output[-1].split()[0])
    print(f"{checks + window_count} shell checks passed")


if __name__ == "__main__":
    main()
