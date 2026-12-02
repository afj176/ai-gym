"""Questions asked while a model starts or a training run is checked, and the Hugging Face access dialog.

ModelLaunchChoice, OfferModelCpuRetry and HubCredentials from the Windows app. ask_from_worker() lets work on a
background thread (python_runtime.prepare_compute, models.launch) wait for the person's answer.
"""
from __future__ import annotations

import threading

from gi.repository import Adw, GLib, Gtk

from .. import hubtoken
from .common import box, muted

_open = threading.Lock()


def ask(window: Gtk.Window, title: str, body: str, primary: str, secondary: str, answered) -> Adw.AlertDialog:
    """Shows a question with up to two choices and Cancel; `answered` gets "primary", "secondary" or None."""
    dialog = Adw.AlertDialog(heading=title, body=body)
    dialog.add_response("cancel", "Cancel")
    if secondary:
        dialog.add_response("secondary", secondary)
    dialog.add_response("primary", primary)
    dialog.set_response_appearance("primary", Adw.ResponseAppearance.SUGGESTED)
    dialog.set_default_response("primary")
    dialog.set_close_response("cancel")
    dialog.connect("response", lambda _d, response: answered(response if response in ("primary", "secondary") else None))
    dialog.present(window)
    return dialog


def ask_from_worker(window: Gtk.Window, cancel: threading.Event | None = None):
    """An `ask` callback for background work: shows the question on the main loop and waits for the answer."""
    def asking(title: str, body: str, primary: str, secondary: str):
        done = threading.Event()
        result: list = [None]

        def answered(value) -> None:
            result[0] = value
            done.set()
        with _open:
            GLib.idle_add(lambda: (ask(window, title, body, primary, secondary, answered), False)[1], priority=GLib.PRIORITY_DEFAULT)
            while not done.wait(.2):
                if cancel is not None and cancel.is_set():
                    return None
        return result[0]
    return asking


def notice(window: Gtk.Window, title: str, message: str) -> None:
    dialog = Adw.AlertDialog(heading=title, body=message)
    dialog.add_response("close", "Close")
    dialog.present(window)


def hub_access(window: Gtk.Window, changed=None) -> Adw.AlertDialog:
    """The "Hugging Face access" dialog: save, replace or remove the read token used for gated models."""
    saved = bool(hubtoken.load())
    entry = Gtk.PasswordEntry(show_peek_icon=True, hexpand=True)
    entry.set_property("placeholder-text", "A token is saved · enter to replace" if saved else "hf_…")
    label = Gtk.Label(label="Hugging Face read token", xalign=0)
    where = ("Stored in your desktop keyring. Used only for Hugging Face acquisition, separately from inference connection keys."
             if hubtoken.can_remember() else
             "No desktop keyring is available, so the token is kept for this session only. Used only for Hugging Face acquisition.")
    content = box(muted("Public repositories do not require a token. For gated models, accept access terms on the model page first."),
                  label, entry, muted(where, small=True), spacing=8)
    dialog = Adw.AlertDialog(heading="Hugging Face access")
    dialog.set_extra_child(content)
    dialog.add_response("close", "Close")
    dialog.add_response("remove", "Remove token")
    dialog.add_response("save", "Save token")
    dialog.set_response_appearance("save", Adw.ResponseAppearance.SUGGESTED)
    dialog.set_response_appearance("remove", Adw.ResponseAppearance.DESTRUCTIVE)
    dialog.set_response_enabled("remove", saved)
    dialog.set_default_response("save")
    dialog.set_close_response("close")

    def responded(_dialog, response: str) -> None:
        secret = entry.get_text()
        entry.set_text("")
        try:
            if response == "save":
                hubtoken.save(secret)
            elif response == "remove":
                hubtoken.clear()
            else:
                return
        except ValueError as error:
            notice(window, "Hugging Face access", str(error))
            return
        if changed:
            changed()
    dialog.connect("response", responded)
    dialog.present(window)
    return dialog
