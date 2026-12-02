"""ValueRow and StatTile from MainWindow.Design.cs: a path or fingerprint with copy and open actions, and a figure with a detail."""
from __future__ import annotations

import os
from typing import Callable

import gi

gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gio, Gtk, Pango  # noqa: E402

from .common import box, card, muted, row


def copy_text(widget: Gtk.Widget, value: str) -> None:
    clipboard = widget.get_clipboard()
    if hasattr(clipboard, "set_text"):
        clipboard.set_text(value)
    else:
        clipboard.set_content(Gdk.ContentProvider.new_for_value(value))


def open_folder(widget: Gtk.Widget, path: str) -> bool:
    """Only ever opens an existing directory in the file manager."""
    if not path or not os.path.isdir(path):
        return False
    folder = Gio.File.new_for_path(path)
    try:
        if hasattr(Gtk, "FileLauncher"):
            def launched(launcher, result) -> None:
                try:
                    launcher.launch_finish(result)
                except Exception:  # noqa: BLE001 - nothing to report when no file manager answers
                    pass
            Gtk.FileLauncher.new(folder).launch(widget.get_root(), None, launched)
        else:
            Gio.AppInfo.launch_default_for_uri(folder.get_uri(), None)
    except Exception:  # noqa: BLE001
        return False
    return True


def value_row(label: str, value: str, folder: bool = False) -> Gtk.Box:
    """Shows a path or fingerprint with copy and, for folders, open actions."""
    caption = muted(label, small=True)
    text = Gtk.Label(label=value, xalign=0, selectable=True, hexpand=True)
    text.add_css_class("monospace")
    text.set_ellipsize(Pango.EllipsizeMode.END)
    text.set_tooltip_text(value)
    copy = Gtk.Button(icon_name="edit-copy-symbolic", tooltip_text="Copy " + label.lower(), valign=Gtk.Align.CENTER)
    copy.update_property([Gtk.AccessibleProperty.LABEL], ["Copy " + label.lower()])
    copy.add_css_class("flat")
    copy.connect("clicked", lambda *_: copy_text(copy, value))
    actions = row(copy, spacing=6)
    if folder:
        opener = Gtk.Button(icon_name="folder-open-symbolic", tooltip_text="Open folder", valign=Gtk.Align.CENTER)
        opener.update_property([Gtk.AccessibleProperty.LABEL], ["Open folder"])
        opener.add_css_class("flat")
        opener.connect("clicked", lambda *_: open_folder(opener, value))
        actions.append(opener)
    words = box(caption, text, spacing=2)
    words.set_hexpand(True)
    words.set_valign(Gtk.Align.CENTER)
    widget = row(words, actions, spacing=10)
    widget.add_css_class("gym-message")
    widget.value = value
    return widget


def stat_tile(caption: str) -> tuple[Gtk.Box, Callable[[str, str], None]]:
    """A figure, its caption and a short detail such as "at step 12"."""
    number = Gtk.Label(label="—", xalign=0)
    number.add_css_class("gym-tile-value")
    detail = muted("", small=True)
    detail.set_visible(False)
    widget = card(number, muted(caption, small=True), detail, css="gym-tile", spacing=2)
    widget.set_hexpand(True)

    def set_value(value: str, more: str = "") -> None:
        number.set_text(value)
        detail.set_text(more)
        detail.set_visible(bool(more))
    widget.value_label, widget.detail_label = number, detail
    return widget, set_value
