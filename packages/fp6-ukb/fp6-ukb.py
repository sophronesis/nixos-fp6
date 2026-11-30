#!/usr/bin/env python3
"""fp6-ukb - an Unexpected-Keyboard-style on-screen keyboard for KWin.

- reads Unexpected Keyboard XML layouts: tap = centre symbol, swipe towards one
  of the 8 compass directions = the symbol drawn there
- Ctrl / Alt / Meta / Shift / Fn: tap = next key only, tap again = locked,
  third tap = off
- types through a uinput virtual keyboard: KWin implements no
  zwp_virtual_keyboard_v1, and uinput works under any compositor
- several layouts (default EN/UA/RU): swipe up/down on the space bar to switch.
  key codes come from the real XKB layouts (libxkbcommon), and KWin's own layout
  is switched along over D-Bus so the codes mean the right letters
- as KWin's input method (kwinrc [Wayland] InputMethod -> this program, the
  slot maliit had): KWin starts it, docks its input panel at the bottom and
  shows/hides it for every focused text field, the lock screen included
- tactile feedback: a short buzz per key press on the phone's haptics motor
  (vibrate_ms / vibrate_strength, 0 ms = off)
- clipboard pane (swipe Ctrl down-left, 📋): the last 20 copied texts, kept in
  memory only (read through ext_data_control_v1); tap one to paste it, as the
  input method's commit_string. off while the screen is locked
- settings: FP6_UKB_<KEY> environment variables, else fp6-ukb/config.ini in
  the XDG config dirs ([fp6-ukb] section; ~/.config beats /etc/xdg)
- started any other way: a GTK4 layer-shell panel that never takes keyboard
  focus; launching it again (or SIGUSR1) toggles it, and while it is shown
  maliit is switched off
"""
import configparser
import ctypes
import ctypes.util
import math
import mmap
import os
import re
import select
import signal
import socket
import struct
import sys
import xml.etree.ElementTree as ET

# started by KWin as its input method: KWin hands over a private wayland
# connection in WAYLAND_SOCKET, the only one that sees zwp_input_method_v1 and
# zwp_input_panel_v1. take it before GTK loads (its libwayland would grab it
# for GTK's own connection); GTK connects through WAYLAND_DISPLAY instead.
_IM_SOCKET = os.environ.pop("WAYLAND_SOCKET", "")
IM_FD = int(_IM_SOCKET) if _IM_SOCKET.isdigit() else None

import cairo  # noqa: E402
import gi  # noqa: E402

gi.require_version("Gdk", "4.0")
gi.require_version("Gtk", "4.0")
gi.require_version("Gtk4LayerShell", "1.0")
gi.require_version("PangoCairo", "1.0")
from gi.repository import Gdk, Gio, GLib, Gtk, Pango, PangoCairo  # noqa: E402
from gi.repository import Gtk4LayerShell as LayerShell  # noqa: E402

import evdev  # noqa: E402
from evdev import UInput, ff  # noqa: E402
from evdev import ecodes as e  # noqa: E402



def _load_config():
    """[fp6-ukb] of fp6-ukb/config.ini, read from the XDG config dirs in rising
    priority (/etc/xdg first - modules/ukb.nix writes that one - ~/.config last)."""
    cp = configparser.ConfigParser(interpolation=None)
    dirs = [d for d in os.environ.get("XDG_CONFIG_DIRS", "/etc/xdg").split(":") if d]
    home = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    try:
        cp.read([os.path.join(d, "fp6-ukb", "config.ini") for d in reversed(dirs)]
                + [os.path.join(home, "fp6-ukb", "config.ini")])
    except configparser.Error as err:
        print(f"fp6-ukb: config.ini ignored: {err}", file=sys.stderr)
        return {}
    return dict(cp["fp6-ukb"]) if cp.has_section("fp6-ukb") else {}


CONFIG = _load_config()


def setting(key, default):
    """FP6_UKB_<KEY> from the environment, else <key> from config.ini, else default."""
    return os.environ.get("FP6_UKB_" + key.upper()) or CONFIG.get(key, default)


LAYOUT_DIR = setting("layouts", os.path.join(os.path.dirname(os.path.abspath(__file__)), "layouts"))
# panel height in logical px. 244 at KWin scale 2.85 = a 176 px row pitch, the
# same as Unexpected Keyboard on android 16.115 (shots/ukb-android-2026-11-30.png:
# 104x168 px keys, 7 px gaps, 4 rows in 685 px). was 280 (192 px tall keys).
HEIGHT = int(setting("height", "244"))
# plain mode: while shown, switch KWin's own on-screen keyboard (maliit) off
EXCLUSIVE = setting("exclusive", "1") == "1"
# file:xkb-layout:tag, ... - swipe up/down on the space bar cycles through them
LAYOUT_LIST = setting(
    "layout_list", "latn_qwerty_us.xml:us:EN,cyrl_jcuken_uk.xml:ua:UA,cyrl_jcuken_ru.xml:ru:RU")
# tactile feedback: buzz length per key press in ms (0 = off), strength in %
VIBRATE_MS = int(setting("vibrate_ms", "0"))
VIBRATE_STRENGTH = int(setting("vibrate_strength", "100"))
LIBXKB = setting("libxkbcommon", "") or ctypes.util.find_library("xkbcommon")
UINPUT_NAME = "fp6-ukb virtual keyboard"

# --------------------------------------------------------------------- layout
DIRS = ("c", "n", "ne", "e", "se", "s", "sw", "w", "nw")
NUMERIC = {"key0": "c", "key1": "nw", "key7": "n", "key2": "ne", "key5": "w",
           "key6": "e", "key3": "sw", "key8": "s", "key4": "se"}
ANGLE = {"e": 0, "se": 45, "s": 90, "sw": 135, "w": 180, "nw": 225, "n": 270, "ne": 315}
OFFSET = {"nw": (-1, -1), "n": (0, -1), "ne": (1, -1), "w": (-1, 0), "e": (1, 0),
          "sw": (-1, 1), "s": (0, 1), "se": (1, 1)}

MODS = ("shift", "ctrl", "alt", "meta", "fn")
MOD_CODE = {"shift": e.KEY_LEFTSHIFT, "ctrl": e.KEY_LEFTCTRL,
            "alt": e.KEY_LEFTALT, "meta": e.KEY_LEFTMETA}
SPECIAL = {
    "esc": e.KEY_ESC, "tab": e.KEY_TAB, "enter": e.KEY_ENTER, "space": e.KEY_SPACE,
    "backspace": e.KEY_BACKSPACE, "delete": e.KEY_DELETE, "insert": e.KEY_INSERT,
    "up": e.KEY_UP, "down": e.KEY_DOWN, "left": e.KEY_LEFT, "right": e.KEY_RIGHT,
    "cursor_left": e.KEY_LEFT, "cursor_right": e.KEY_RIGHT,
    "home": e.KEY_HOME, "end": e.KEY_END, "page_up": e.KEY_PAGEUP,
    "page_down": e.KEY_PAGEDOWN, "capslock": e.KEY_CAPSLOCK,
    **{f"f{i}": getattr(e, f"KEY_F{i}") for i in range(1, 13)},
}
LABEL = {
    "shift": "⇧", "ctrl": "Ctrl", "alt": "Alt", "meta": "Meta", "fn": "Fn",
    "esc": "Esc", "tab": "⇥", "enter": "⏎", "backspace": "⌫", "delete": "⌦",
    "space": "", "up": "↑", "down": "↓", "left": "←", "right": "→",
    "cursor_left": "◂", "cursor_right": "▸", "home": "⇱", "end": "⇲",
    "page_up": "⇞", "page_down": "⇟", "capslock": "⇪", "insert": "Ins",
    "switch_forward": "⌨↑", "switch_backward": "⌨↓", "switch_clipboard": "📋",
}
# placeholders ("loc x") that are worth having on a terminal-centric keyboard
LOC_ENABLED = {"esc", "tab", "meta", "alt", "home", "end", "page_up", "page_down", "capslock",
               "switch_clipboard"}
REPEAT = {"backspace", "delete", "up", "down", "left", "right", "cursor_left", "cursor_right"}
SWITCH = {"switch_forward": 1, "switch_backward": -1}  # space bar n / s: next / previous layout
# fn layer: digits -> F-keys, arrows -> page / line navigation
FN_CHAR = {**{str(i): f"f{i}" for i in range(1, 10)}, "0": "f10", "-": "f11", "=": "f12"}
FN_SPECIAL = {"up": "page_up", "down": "page_down", "left": "home", "right": "end"}

# US keymap: character -> (keycode, needs shift)
CHARMAP = {" ": (e.KEY_SPACE, False)}
for _c in "abcdefghijklmnopqrstuvwxyz":
    CHARMAP[_c] = (getattr(e, "KEY_" + _c.upper()), False)
    CHARMAP[_c.upper()] = (getattr(e, "KEY_" + _c.upper()), True)
for _i, _c in enumerate("1234567890"):
    CHARMAP[_c] = (getattr(e, "KEY_" + _c), False)
    CHARMAP[")!@#$%^&*("[(_i + 1) % 10]] = (getattr(e, "KEY_" + _c), True)
for _plain, _shifted, _code in (("`", "~", e.KEY_GRAVE), ("-", "_", e.KEY_MINUS),
                                ("=", "+", e.KEY_EQUAL), ("[", "{", e.KEY_LEFTBRACE),
                                ("]", "}", e.KEY_RIGHTBRACE), ("\\", "|", e.KEY_BACKSLASH),
                                (";", ":", e.KEY_SEMICOLON), ("'", '"', e.KEY_APOSTROPHE),
                                (",", "<", e.KEY_COMMA), (".", ">", e.KEY_DOT),
                                ("/", "?", e.KEY_SLASH)):
    CHARMAP[_plain] = (_code, False)
    CHARMAP[_shifted] = (_code, True)
TYPEABLE = set(CHARMAP)  # grows with every XKB layout loaded (see xkb_charmap)


class _RuleNames(ctypes.Structure):
    _fields_ = [(n, ctypes.c_char_p) for n in ("rules", "model", "layout", "variant", "options")]


def xkb_charmap(layout):
    """char -> (evdev keycode, needs shift) for an XKB layout, read from the same
    xkeyboard-config data KWin compiles its keymap from."""
    try:
        lib = ctypes.CDLL(LIBXKB)
    except (OSError, TypeError):
        return None
    lib.xkb_context_new.restype = ctypes.c_void_p
    lib.xkb_context_new.argtypes = [ctypes.c_int]
    lib.xkb_keymap_new_from_names.restype = ctypes.c_void_p
    lib.xkb_keymap_new_from_names.argtypes = [ctypes.c_void_p, ctypes.POINTER(_RuleNames), ctypes.c_int]
    lib.xkb_keymap_min_keycode.restype = ctypes.c_uint32
    lib.xkb_keymap_min_keycode.argtypes = [ctypes.c_void_p]
    lib.xkb_keymap_max_keycode.restype = ctypes.c_uint32
    lib.xkb_keymap_max_keycode.argtypes = [ctypes.c_void_p]
    lib.xkb_keymap_key_get_syms_by_level.restype = ctypes.c_int
    lib.xkb_keymap_key_get_syms_by_level.argtypes = [
        ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
        ctypes.POINTER(ctypes.POINTER(ctypes.c_uint32))]
    lib.xkb_keysym_to_utf32.restype = ctypes.c_uint32
    lib.xkb_keysym_to_utf32.argtypes = [ctypes.c_uint32]
    ctx = lib.xkb_context_new(0)
    names = _RuleNames(None, None, layout.encode(), None, None)
    km = lib.xkb_keymap_new_from_names(ctx, ctypes.byref(names), 0) if ctx else None
    if not km:
        return None
    out = {}
    for kc in range(lib.xkb_keymap_min_keycode(km), lib.xkb_keymap_max_keycode(km) + 1):
        code = kc - 8  # xkb keycode -> evdev keycode
        if not (e.KEY_1 <= code <= e.KEY_SLASH or code in (e.KEY_SPACE, e.KEY_102ND)):
            continue  # only the typing block - F-keys, keypad etc. stay out
        for level in (0, 1):
            syms = ctypes.POINTER(ctypes.c_uint32)()
            for i in range(lib.xkb_keymap_key_get_syms_by_level(km, kc, 0, level, ctypes.byref(syms))):
                cp = lib.xkb_keysym_to_utf32(syms[i])
                if cp >= 0x20:
                    out.setdefault(chr(cp), (code, level == 1))
    return out


def parse_value(raw):
    """Unexpected key value -> ("char", c) | ("special", name) | ("text", s) | None."""
    if raw is None or raw == "":
        return None
    if raw.startswith("loc "):
        raw = raw[4:]
        if raw not in LOC_ENABLED:
            return None
    if raw.startswith("\\") and len(raw) > 1:  # escaped literal, e.g. "\@" or "\\"
        raw = raw[1:]
        return ("char", raw) if raw in TYPEABLE else None
    if raw in MODS or raw in SPECIAL or raw in SWITCH or raw == "switch_clipboard":
        return ("special", raw)
    if len(raw) == 1:
        return ("char", raw) if raw in TYPEABLE else None
    if re.fullmatch(r"[a-z0-9_]+", raw):
        return None  # an Unexpected keyword we don't implement: switch_*, config, action...
    if all(c in TYPEABLE for c in raw):
        return ("text", raw)
    return None  # switch_numeric, config, emoji, non-ASCII... not supported (yet)


def parse_row(node):
    keys = []
    for k in node.findall("key"):
        vals = {}
        for attr, raw in k.attrib.items():
            d = attr if attr in DIRS else NUMERIC.get(attr)
            if d:
                v = parse_value(raw)
                if v:
                    vals[d] = v
        keys.append({"width": float(k.get("width", 1.0)), "shift": float(k.get("shift", 0.0)),
                     "role": k.get("role"), "vals": vals})
    if node.get("scale"):  # stretch the row so its keys add up to `scale` units
        total = sum(k["width"] + k["shift"] for k in keys) or 1.0
        f = float(node.get("scale")) / total
        for k in keys:
            k["width"] *= f
            k["shift"] *= f
    return {"height": float(node.get("height", 1.0)), "keys": keys}


def load_layout(name="latn_qwerty_us.xml"):
    root = ET.parse(os.path.join(LAYOUT_DIR, name)).getroot()
    rows = [parse_row(r) for r in root.findall("row")]
    if root.get("bottom_row", "true") != "false":
        rows.append(parse_row(ET.parse(os.path.join(LAYOUT_DIR, "bottom_row.xml")).getroot()))
    return rows


# --------------------------------------------------------------------- KWin layouts
class KwinLayouts:
    """KWin's keyboard layout (org.kde.KeyboardLayouts): a uinput key code means
    whatever letter the active XKB layout says, so it has to follow ours."""

    def __init__(self):
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        self.index = {}
        self.refresh()

    def call(self, method, args=None):
        return self.bus.call_sync("org.kde.keyboard", "/Layouts", "org.kde.KeyboardLayouts",
                                  method, args, None, Gio.DBusCallFlags.NONE, 2000, None)

    def refresh(self):
        try:
            self.index = {short: i for i, (short, _var, _long) in
                          enumerate(self.call("getLayoutsList").unpack()[0])}
        except GLib.Error as err:
            print(f"fp6-ukb: KWin layouts: {err.message}", file=sys.stderr)

    def ensure(self, name):
        """Make `name` KWin's active layout; False if KWin does not have it."""
        i = self.index.get(name)
        if i is None:
            self.refresh()  # KWin may have learnt the layout since (kxkbrc change)
            i = self.index.get(name)
        if i is None:
            return False
        try:
            if self.call("getLayout").unpack()[0] != i:
                self.call("setLayout", GLib.Variant("(u)", (i,)))
        except GLib.Error as err:
            print(f"fp6-ukb: KWin setLayout: {err.message}", file=sys.stderr)
            return False
        return True


# --------------------------------------------------------------------- output
class Output:
    def __init__(self, maps):
        codes = {c for c, _ in CHARMAP.values()} | set(SPECIAL.values()) | set(MOD_CODE.values())
        for m in maps.values():
            codes |= {c for c, _ in m.values()}
        # max_effects=0: no force feedback on this one, else it poses as a vibrator
        self.ui = UInput({e.EV_KEY: sorted(codes)}, name=UINPUT_NAME, max_effects=0)

    def tap(self, code, mods):
        for m in mods:
            self.ui.write(e.EV_KEY, m, 1)
        self.ui.syn()
        self.ui.write(e.EV_KEY, code, 1)
        self.ui.syn()
        self.ui.write(e.EV_KEY, code, 0)
        self.ui.syn()
        for m in reversed(mods):
            self.ui.write(e.EV_KEY, m, 0)
        self.ui.syn()


# --------------------------------------------------------------------- tactile feedback
class Vibrator:
    """A short FF_RUMBLE buzz per key press on the phone's haptics input device
    (FP6: aw86927-haptics, the AW86938 driver; sph is in group input)."""

    def __init__(self, ms, strength):
        self.dev = self.eid = None
        if ms <= 0:
            return
        try:
            for path in evdev.list_devices():
                dev = evdev.InputDevice(path)
                if dev.name != UINPUT_NAME and e.FF_RUMBLE in dev.capabilities().get(e.EV_FF, []):
                    self.dev = dev
                    break
                dev.close()
            if self.dev is None:
                print("fp6-ukb: no force-feedback device, tactile feedback off", file=sys.stderr)
                return
            mag = max(1, min(0xFFFF, 0xFFFF * strength // 100))
            self.eid = self.dev.upload_effect(ff.Effect(
                e.FF_RUMBLE, -1, 0, ff.Trigger(0, 0), ff.Replay(ms, 0),
                ff.EffectType(ff_rumble_effect=ff.Rumble(strong_magnitude=mag, weak_magnitude=0))))
            print(f"fp6-ukb: tactile feedback {ms} ms at {strength}% on {self.dev.name}",
                  file=sys.stderr)
        except OSError as err:
            print(f"fp6-ukb: tactile feedback off ({err})", file=sys.stderr)
            self.dev = self.eid = None

    def buzz(self):
        if self.eid is not None:
            try:
                self.dev.write(e.EV_FF, self.eid, 1)
            except OSError:
                pass


# --------------------------------------------------------------------- widget
def rrect(cr, x0, y0, x1, y1, rad):
    """Fill a rounded rectangle in the current colour."""
    cr.new_sub_path()
    cr.arc(x1 - rad, y0 + rad, rad, -math.pi / 2, 0)
    cr.arc(x1 - rad, y1 - rad, rad, 0, math.pi / 2)
    cr.arc(x0 + rad, y1 - rad, rad, math.pi / 2, math.pi)
    cr.arc(x0 + rad, y0 + rad, rad, math.pi, 3 * math.pi / 2)
    cr.close_path()
    cr.fill()


# key geometry and label sizes, in logical px / fractions of the key's font
# base. measured against Unexpected Keyboard on android 16.115 at the same
# 1116 px width (shots/ukb-android-2026-11-30.png): 7 px gaps, ~10 px side
# margins, letters 33 px x-height / 46 px ascenders, corner digits 30 px,
# Ctrl/Fn labels ~0.8 of the letter size.
KEY_PAD = 1.3  # each side of a key: 2 x 1.3 x 2.85 = 7 px gap
MARGIN_X = 2.0  # left and right of the whole keyboard, outside the key pads
LABEL_MAIN, LABEL_MAIN_HI = 0.38, 0.44
LABEL_WORD = 0.8  # "Ctrl", "Fn", "Esc"...: a whole word on the key face
LABEL_CORNER, LABEL_CORNER_HI = 0.27, 0.33
# glyphs that come out wider than android's icons in our font: ⌫ was 78 px
# wide against 60, ⌦ (its corner) 51 against 40
GLYPH_SCALE = {"⌫": 0.78, "⌦": 0.78, "📋": 0.85}  # 📋: the colour emoji runs big


class Keyboard(Gtk.DrawingArea):
    def __init__(self, layouts, maps, out, kwin, vib=None):
        super().__init__()
        self.layouts, self.maps, self.out, self.kwin, self.vib = layouts, maps, out, kwin, vib
        self.cur = 0
        self.rows = layouts[0]["rows"]
        self.mods = dict.fromkeys(MODS, 0)  # 0 off, 1 next key only, 2 locked
        self.rects = []  # (x, y, w, h, key)
        self.unit_w = 1.0  # width of a 1-unit key, set by layout()
        self.size = (0, 0)
        self.pressed = None  # key dict
        self.start = (0.0, 0.0)
        self.offset = (0.0, 0.0)
        self.repeat_src = None
        self.repeat_sel = None
        self.repeating = False
        self.sliding = False  # space-bar cursor slider active
        self.slide_pos = 0.0
        self.last_sel = "c"
        # clipboard pane (Ctrl swipe down-left): history from Clipboard,
        # pasted through `commit` (the input-method context) when there is one
        self.clip = None  # Clipboard
        self.commit = None  # text -> bool
        self.clip_mode, self.clip_drag = False, False
        self.clip_scroll = self.clip_scroll0 = self.clip_max_scroll = 0.0
        self.clip_rects = []  # (x, y, w, h, hit)
        self.clip_hit = None  # ("entry", text) | ("back", None) | ("clear", None)
        self.set_content_height(HEIGHT)
        self.set_hexpand(True)
        self.set_draw_func(self.draw)
        drag = Gtk.GestureDrag()
        drag.connect("drag-begin", self.on_begin)
        drag.connect("drag-update", self.on_update)
        drag.connect("drag-end", self.on_end)
        self.add_controller(drag)

    # geometry ---------------------------------------------------------------
    def layout(self, w, h):
        units = max(sum(k["shift"] + k["width"] for k in r["keys"]) for r in self.rows)
        unit_w = (w - 2 * MARGIN_X) / units
        unit_h = h / sum(r["height"] for r in self.rows)
        self.unit_w = unit_w
        self.rects, y = [], 0.0
        for r in self.rows:
            rh, x = r["height"] * unit_h, MARGIN_X
            for k in r["keys"]:
                x += k["shift"] * unit_w
                kw = k["width"] * unit_w
                self.rects.append((x, y, kw, rh, k))
                x += kw
            y += rh
        self.size = (w, h)

    def key_at(self, px, py):
        best, best_d = None, None
        for x, y, w, h, k in self.rects:
            if x <= px < x + w and y <= py < y + h:
                return (x, y, w, h, k)
            d = (max(x - px, 0, px - x - w)) ** 2 + (max(y - py, 0, py - y - h)) ** 2
            if best_d is None or d < best_d:
                best, best_d = (x, y, w, h, k), d
        return best

    def selection(self):
        """Direction picked by the current drag: 'c' or the nearest defined corner."""
        if self.pressed is None:
            return None
        _, _, w, h, k = self.pressed
        dx, dy = self.offset
        if math.hypot(dx, dy) < max(10.0, 0.28 * min(w, h)):
            return "c"
        corners = [d for d in k["vals"] if d != "c"]
        if not corners:
            return "c"
        ang = math.degrees(math.atan2(dy, dx)) % 360
        return min(corners, key=lambda d: min(abs(ang - ANGLE[d]), 360 - abs(ang - ANGLE[d])))

    # input ------------------------------------------------------------------
    def is_slider(self):
        """The space bar: its west/east swipes are cursor_left/cursor_right."""
        k = self.pressed[4] if self.pressed else None
        return bool(k) and (k["vals"].get("w") == ("special", "cursor_left")
                            or k["vals"].get("e") == ("special", "cursor_right"))

    def selected_value(self):
        sel = self.selection()
        return self.pressed[4]["vals"].get(sel) if self.pressed and sel else None

    def arm_repeat(self):
        """(Re)start the hold timer when the finger rests on a repeatable value."""
        self.cancel_repeat()
        v = self.selected_value()
        if v and v[0] == "special" and v[1] in REPEAT:
            self.repeat_sel = self.selection()
            self.repeat_src = GLib.timeout_add(400, self.start_repeat)

    def on_begin(self, gesture, x, y):
        if self.clip_mode:
            self.clip_begin(x, y)
            return
        self.pressed = self.key_at(x, y)
        if self.vib is not None and self.pressed:
            self.vib.buzz()
        self.start, self.offset, self.repeating = (x, y), (0.0, 0.0), False
        self.sliding, self.slide_pos, self.last_sel = False, 0.0, "c"
        self.arm_repeat()
        self.queue_draw()

    def on_update(self, gesture, dx, dy):
        if self.clip_mode:
            self.clip_update(dx, dy)
            return
        self.offset = (dx, dy)
        if self.pressed and self.is_slider():
            _, _, w, h, _ = self.pressed
            # like Unexpected: once the drag leaves the dead zone sideways, the
            # space bar becomes a slider - one cursor step per `step` pixels,
            # moving back walks the cursor back
            step = max(8.0, 0.28 * h)
            if not self.sliding and abs(dx) >= max(10.0, 0.28 * min(w, h)) and abs(dx) > abs(dy):
                self.sliding, self.slide_pos = True, 0.0
                self.cancel_repeat()
            if self.sliding:
                while dx - self.slide_pos >= step:
                    self.slide_pos += step
                    self.emit_value(("special", "cursor_right"), clear_mods=False)
                while self.slide_pos - dx >= step:
                    self.slide_pos -= step
                    self.emit_value(("special", "cursor_left"), clear_mods=False)
                self.queue_draw()
                return
        sel = self.selection()
        if sel != self.last_sel:
            self.last_sel = sel
            self.arm_repeat()
        self.queue_draw()

    def on_end(self, gesture, dx, dy):
        if self.clip_mode:
            self.clip_end()
            return
        self.offset = (dx, dy)
        self.cancel_repeat()
        if self.sliding or self.repeating:
            self.clear_latched()
        elif self.pressed:
            v = self.selected_value()
            if v:
                self.emit_value(v)
        self.pressed, self.repeating, self.sliding = None, False, False
        self.queue_draw()

    def start_repeat(self):
        self.repeat_src = None
        if self.pressed and self.selection() == self.repeat_sel:
            self.repeating = True
            self.emit_value(self.selected_value(), clear_mods=False)
            self.repeat_src = GLib.timeout_add(70, self.repeat_tick)
        return False

    def repeat_tick(self):
        if self.pressed and self.selection() == self.repeat_sel:
            self.emit_value(self.selected_value(), clear_mods=False)
            return True
        self.repeat_src = None
        return False

    def cancel_repeat(self):
        if self.repeat_src:
            GLib.source_remove(self.repeat_src)
            self.repeat_src = None

    # output -----------------------------------------------------------------
    def emit_value(self, v, clear_mods=True):
        kind, x = v
        if kind == "special" and x in MODS:
            self.mods[x] = (self.mods[x] + 1) % 3
            self.queue_draw()
            return
        if kind == "special" and x in SWITCH:
            self.switch_layout(SWITCH[x])
            return
        if kind == "special" and x == "switch_clipboard":
            self.open_clipboard()
            return
        held = [MOD_CODE[m] for m in ("ctrl", "alt", "meta", "shift") if self.mods[m]]
        fn = self.mods["fn"] > 0
        if kind == "special":
            name = FN_SPECIAL.get(x, x) if fn else x
            self.out.tap(SPECIAL[name], held)
        elif kind == "char" and fn and x in FN_CHAR:
            self.out.tap(SPECIAL[FN_CHAR[x]], held)
        else:
            for ch in (x if kind == "text" else [x]):
                self.type_char(ch, held)
        if clear_mods:
            self.clear_latched()
        self.queue_draw()

    def type_char(self, ch, held):
        """Type ch through the physical key the active XKB layout has it on.
        Shortcuts (Ctrl/Alt/Meta held) and characters the layout lacks (e.g.
        '@' on ЙЦУКЕН) go out with KWin switched to US for that key."""
        xkb = self.layouts[self.cur]["xkb"]
        cmap = self.maps.get(xkb) or {}
        us = self.maps.get("us") or CHARMAP
        shortcut = any(m in held for m in (e.KEY_LEFTCTRL, e.KEY_LEFTALT, e.KEY_LEFTMETA))
        if ch in cmap:
            code, need_shift = cmap[ch]
            target = "us" if shortcut else xkb
        elif ch in us:
            code, need_shift = us[ch]
            target = "us"
        else:
            return
        self.kwin.ensure(target)
        mods = held + ([e.KEY_LEFTSHIFT] if need_shift and e.KEY_LEFTSHIFT not in held else [])
        self.out.tap(code, mods)

    def paste(self, text):
        """Put text into the focused field: in one go as the input method's
        commit_string when KWin gave us a context (any character), else key
        by key (only what the keymaps can type)."""
        if self.commit is not None and self.commit(text):
            return
        for ch in text.replace("\r\n", "\n"):
            if ch == "\n":
                self.out.tap(e.KEY_ENTER, [])
            elif ch == "\t":
                self.out.tap(e.KEY_TAB, [])
            else:
                self.type_char(ch, [])

    # clipboard pane ---------------------------------------------------------
    def open_clipboard(self):
        self.clear_latched()
        # the keyboard also comes up on the lock screen: no history there
        if session_locked():
            print("fp6-ukb: clipboard pane is off while the screen is locked", file=sys.stderr)
            self.queue_draw()
            return
        self.clip_mode, self.clip_scroll, self.clip_hit = True, 0.0, None
        self.queue_draw()

    def close_clipboard(self):
        self.clip_mode, self.clip_hit, self.clip_drag = False, None, False

    def clip_at(self, x, y):
        for rx, ry, rw, rh, hit in self.clip_rects:
            if rx <= x < rx + rw and ry <= y < ry + rh:
                return hit
        return None

    def clip_begin(self, x, y):
        if self.vib is not None:
            self.vib.buzz()
        self.clip_drag, self.clip_scroll0 = False, self.clip_scroll
        self.clip_hit = self.clip_at(x, y)
        self.queue_draw()

    def clip_update(self, dx, dy):
        if not self.clip_drag and abs(dy) > 12:  # a drag scrolls the list, never pastes
            self.clip_drag, self.clip_hit = True, None
        if self.clip_drag:
            self.clip_scroll = min(max(self.clip_scroll0 - dy, 0.0), self.clip_max_scroll)
        self.queue_draw()

    def clip_end(self):
        hit = None if self.clip_drag else self.clip_hit
        self.clip_hit, self.clip_drag = None, False
        if hit is not None:
            kind, text = hit
            if kind == "entry":
                self.close_clipboard()
                self.paste(text)
            elif kind == "back":
                self.close_clipboard()
            elif kind == "clear" and self.clip is not None:
                self.clip.history.clear()
                self.clip_scroll = 0.0
        self.queue_draw()

    def switch_layout(self, step):
        self.cur = (self.cur + step) % len(self.layouts)
        self.rows = self.layouts[self.cur]["rows"]
        self.size = (0, 0)  # re-layout on the next draw
        if not self.kwin.ensure(self.layouts[self.cur]["xkb"]):
            print(f"fp6-ukb: KWin has no '{self.layouts[self.cur]['xkb']}' layout configured "
                  "(kxkbrc LayoutList)", file=sys.stderr)
        self.queue_draw()

    def clear_latched(self):
        """Drop next-key-only modifiers (locked ones stay)."""
        for m in MODS:
            if self.mods[m] == 1:
                self.mods[m] = 0

    # drawing ----------------------------------------------------------------
    def label(self, v):
        kind, x = v
        if kind == "special":
            if self.mods["fn"] and x in FN_SPECIAL:
                x = FN_SPECIAL[x]
            return LABEL.get(x, x)
        if kind == "char" and self.mods["shift"] and x.isalpha():
            return x.upper()
        return x

    def text(self, cr, s, cx, cy, px, rgb, max_w, max_h, bg=None):
        """Draw s centred on (cx, cy), shrunk until it fits max_w x max_h,
        optionally on a rounded pill of colour bg."""
        lay = PangoCairo.create_layout(cr)
        desc = Pango.FontDescription.from_string("Sans")
        lay.set_text(s, -1)
        for _ in range(4):
            desc.set_absolute_size(max(px, 5) * Pango.SCALE)
            lay.set_font_description(desc)
            tw, th = lay.get_pixel_size()
            scale = min(max_w / tw if tw else 1, max_h / th if th else 1)
            if scale >= 1 or px <= 5:
                break
            px *= scale * 0.97
        if bg is not None and tw:
            pw, ph, r = tw + 8, th + 2, (th + 2) / 2
            x0, y0 = cx - pw / 2, cy - ph / 2
            cr.new_sub_path()
            cr.arc(x0 + pw - r, y0 + r, r, -math.pi / 2, math.pi / 2)
            cr.arc(x0 + r, y0 + r, r, math.pi / 2, 3 * math.pi / 2)
            cr.close_path()
            cr.set_source_rgb(*bg)
            cr.fill()
        cr.set_source_rgb(*rgb)
        cr.move_to(cx - tw / 2, cy - th / 2)
        PangoCairo.show_layout(cr, lay)

    def line(self, cr, s, x, cy, px, rgb, max_w):
        """One line of s from x, vertically centred on cy, cut with … at max_w."""
        lay = PangoCairo.create_layout(cr)
        desc = Pango.FontDescription.from_string("Sans")
        desc.set_absolute_size(px * Pango.SCALE)
        lay.set_font_description(desc)
        lay.set_width(int(max_w * Pango.SCALE))
        lay.set_ellipsize(Pango.EllipsizeMode.END)
        lay.set_single_paragraph_mode(True)
        lay.set_text(s, -1)
        _, th = lay.get_pixel_size()
        cr.set_source_rgb(*rgb)
        cr.move_to(x, cy - th / 2)
        PangoCairo.show_layout(cr, lay)

    def draw_clip(self, cr, w, h):
        """The clipboard pane, in place of the keys: newest entry first, a
        drag scrolls, a tap pastes; bottom bar = back to the keys / clear."""
        unit_h = h / sum(r["height"] for r in self.rows)
        bar_h, row_h = 0.95 * unit_h, 0.5 * unit_h
        list_h = h - bar_h
        base = min(unit_h, self.unit_w * 1.4)
        px = base * LABEL_CORNER
        hist = self.clip.history if self.clip is not None else []
        self.clip_max_scroll = max(0.0, len(hist) * row_h - list_h)
        self.clip_scroll = min(self.clip_scroll, self.clip_max_scroll)
        self.clip_rects = []
        cr.set_source_rgb(0.07, 0.07, 0.08)
        cr.paint()
        x0, x1 = MARGIN_X + KEY_PAD, w - MARGIN_X - KEY_PAD
        if not hist:
            self.text(cr, "nothing copied yet", w / 2, list_h / 2, px,
                      (0.62, 0.62, 0.66), w * 0.9, list_h)
        cr.save()
        cr.rectangle(0, 0, w, list_h)
        cr.clip()
        for i, entry in enumerate(hist):
            y = i * row_h - self.clip_scroll
            if y + row_h <= 0 or y >= list_h:
                continue
            hit = ("entry", entry)
            on = self.clip_hit == hit
            cr.set_source_rgb(*((0.32, 0.35, 0.40) if on else (0.16, 0.16, 0.18)))
            rrect(cr, x0, y + KEY_PAD, x1, y + row_h - KEY_PAD, 6.0)
            preview = entry[:400].replace("\r\n", "\n").replace("\n", " ⏎ ").replace("\t", " ")
            self.line(cr, preview, x0 + 10, y + row_h / 2, px, (0.93, 0.93, 0.93), x1 - x0 - 20)
            top, bot = max(y, 0.0), min(y + row_h, list_h)
            self.clip_rects.append((0, top, w, bot - top, hit))
        cr.restore()
        # bottom bar, sized like the keyboard's bottom row (Ctrl / enter width)
        bw = 1.7 * self.unit_w
        for bx, label, hit in ((MARGIN_X, "ABC", ("back", None)),
                               (w - MARGIN_X - bw, "Clear", ("clear", None))):
            on = self.clip_hit == hit
            cr.set_source_rgb(*((0.32, 0.35, 0.40) if on else (0.20, 0.20, 0.23)))
            rrect(cr, bx + KEY_PAD, list_h + KEY_PAD, bx + bw - KEY_PAD, h - KEY_PAD, 6.0)
            self.text(cr, label, bx + bw / 2, list_h + bar_h / 2,
                      base * LABEL_MAIN * LABEL_WORD, (0.93, 0.93, 0.93), bw * 0.86, bar_h * 0.6)
            self.clip_rects.append((bx, list_h, bw, bar_h, hit))
        self.text(cr, f"{LABEL['switch_clipboard']} {len(hist)}", w / 2, list_h + bar_h / 2, px,
                  (0.62, 0.62, 0.66), w - 2 * bw, bar_h * 0.6)

    def draw(self, area, cr, w, h):
        if (w, h) != self.size:
            self.layout(w, h)
        if self.clip_mode:
            self.draw_clip(cr, w, h)
            return
        cr.set_source_rgb(0.07, 0.07, 0.08)
        cr.paint()
        sel = self.selection()
        for rect in self.rects:
            x, y, kw, kh, k = rect
            pad, rad = KEY_PAD, 6.0
            x0, y0, x1, y1 = x + pad, y + pad, x + kw - pad, y + kh - pad
            cv = k["vals"].get("c")
            mod_state = self.mods.get(cv[1], 0) if cv and cv[0] == "special" else 0
            if self.pressed and rect is self.pressed:
                cr.set_source_rgb(0.32, 0.35, 0.40)
            elif mod_state == 2:
                cr.set_source_rgb(0.12, 0.55, 0.95)
            elif mod_state == 1:
                cr.set_source_rgb(0.20, 0.38, 0.62)
            elif k["role"] in ("action", "space_bar"):
                cr.set_source_rgb(0.20, 0.20, 0.23)
            else:
                cr.set_source_rgb(0.16, 0.16, 0.18)
            rrect(cr, x0, y0, x1, y1, rad)
            cx, cy = x + kw / 2, y + kh / 2
            # one font base for every key, from the 1-unit key width: wide
            # keys (Ctrl, shift, enter) no longer get bigger labels
            base = min(kh, self.unit_w * 1.4)
            active = rect is self.pressed
            if cv:
                hi = active and sel == "c"
                s = self.label(cv)
                px = base * (LABEL_MAIN_HI if hi else LABEL_MAIN)
                if len(s) > 1 and s.isalpha():
                    px *= LABEL_WORD
                px *= GLYPH_SCALE.get(s, 1.0)
                self.text(cr, s, cx, cy, px,
                          (1, 1, 1) if hi else (0.93, 0.93, 0.93),
                          kw * 0.86, kh * 0.60)
            for d, v in k["vals"].items():
                if d == "c":
                    continue
                ox, oy = OFFSET[d]
                hi = active and sel == d
                # modifiers living on a swipe (Meta on Ctrl, Alt on Fn): show
                # their state on a pill, same colours as a latched/locked key
                on = self.mods.get(v[1], 0) if v[0] == "special" else 0
                pill = (0.12, 0.55, 0.95) if on == 2 else (0.20, 0.38, 0.62) if on == 1 else None
                s = self.label(v)
                self.text(cr, s, cx + ox * kw * 0.32, cy + oy * kh * 0.30,
                          base * (LABEL_CORNER_HI if hi else LABEL_CORNER) * GLYPH_SCALE.get(s, 1.0),
                          (1, 0.85, 0.3) if hi else (1, 1, 1) if pill else (0.62, 0.62, 0.66),
                          kw * 0.34, kh * 0.40, bg=pill)


# --------------------------------------------------------------------- KWin virtual keyboard D-Bus
VK = ("org.kde.KWin", "/VirtualKeyboard")


def kwin_vk(prop, value=None):
    """Get (value=None) or set a bool property of KWin's org.kde.kwin.VirtualKeyboard."""
    try:
        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        if value is None:
            r = bus.call_sync(*VK, "org.freedesktop.DBus.Properties", "Get",
                              GLib.Variant("(ss)", ("org.kde.kwin.VirtualKeyboard", prop)),
                              None, Gio.DBusCallFlags.NONE, 2000, None)
            return r.unpack()[0]
        bus.call_sync(*VK, "org.freedesktop.DBus.Properties", "Set",
                      GLib.Variant("(ssv)", ("org.kde.kwin.VirtualKeyboard", prop,
                                             GLib.Variant("b", value))),
                      None, Gio.DBusCallFlags.NONE, 2000, None)
    except GLib.Error as err:
        print(f"fp6-ukb: KWin virtual keyboard D-Bus: {err.message}", file=sys.stderr)
    return None


def kwin_vk_call(method):
    """Fire-and-forget call of a KWin virtual keyboard method (forceActivate)."""
    try:
        Gio.bus_get_sync(Gio.BusType.SESSION, None).call(
            *VK, "org.kde.kwin.VirtualKeyboard", method, None, None,
            Gio.DBusCallFlags.NONE, 2000, None, None)
    except GLib.Error as err:
        print(f"fp6-ukb: KWin virtual keyboard D-Bus: {err.message}", file=sys.stderr)


def session_locked():
    """True while the screen is locked (KWin's org.freedesktop.ScreenSaver).
    unknown counts as locked: the clipboard pane only opens when this says no."""
    try:
        r = Gio.bus_get_sync(Gio.BusType.SESSION, None).call_sync(
            "org.freedesktop.ScreenSaver", "/ScreenSaver", "org.freedesktop.ScreenSaver",
            "GetActive", None, GLib.VariantType("(b)"), Gio.DBusCallFlags.NONE, 1000, None)
        return bool(r.unpack()[0])
    except GLib.Error as err:
        print(f"fp6-ukb: screen lock state unknown: {err.message}", file=sys.stderr)
        return True


# --------------------------------------------------------------------- wayland wire
def u32(*v):
    return struct.pack(f"<{len(v)}I", *v)


def i32(*v):
    return struct.pack(f"<{len(v)}i", *v)


def wl_string(s):
    b = s.encode() + b"\0"
    return u32(len(b)) + b + b"\0" * (-len(b) % 4)


def wl_take_string(a, off):
    """Decode the string argument at off -> (text, offset after it)."""
    (n,) = struct.unpack_from("<I", a, off)
    return a[off + 4:off + 3 + n].decode(errors="replace"), off + 4 + (n + 3) // 4 * 4


class Wl:
    """Just enough of a wayland client, spoken straight on the wire (no
    libwayland, no generated bindings): objects are ids, events go to
    per-object handlers."""

    def __init__(self, fd):
        self.sock = socket.socket(fileno=fd)
        self.buf = bytearray()
        self.next_id = 2
        self.handlers = {1: self.on_display}
        self.globals = {}  # interface -> (name, version); the first one wins
        self.reg = None

    def new(self, handler=None):
        oid, self.next_id = self.next_id, self.next_id + 1
        if handler is not None:
            self.handlers[oid] = handler
        return oid

    def send(self, oid, opcode, args=b"", fd=None):
        msg = u32(oid, (8 + len(args)) << 16 | opcode) + args
        if fd is None:
            self.sock.sendall(msg)
        else:
            self.sock.sendmsg([msg], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, struct.pack("i", fd))])

    def pump(self, timeout=None):
        """Read what is there (waiting up to timeout seconds) and dispatch it."""
        if timeout is not None and not select.select([self.sock], [], [], timeout)[0]:
            raise TimeoutError("wayland: compositor did not answer")
        data = self.sock.recv(65536)
        if not data:
            raise EOFError("wayland: connection closed")
        self.buf += data
        while len(self.buf) >= 8:
            oid, word = struct.unpack_from("<II", self.buf)
            size = word >> 16
            if size < 8:
                raise ValueError(f"wayland: bad message size {size}")
            if len(self.buf) < size:
                break
            args = bytes(self.buf[8:size])
            del self.buf[:size]
            handler = self.handlers.get(oid)
            if handler is not None:
                handler(word & 0xFFFF, args)

    def roundtrip(self):
        done = []
        self.send(1, 0, u32(self.new(lambda op, a: done.append(op))))  # wl_display.sync
        while not done:
            self.pump(timeout=5)

    def on_display(self, opcode, a):
        if opcode == 0:  # error
            oid, code = struct.unpack_from("<II", a)
            print(f"fp6-ukb: wayland protocol error, object {oid} code {code}: "
                  f"{wl_take_string(a, 8)[0]}", file=sys.stderr)
        elif opcode == 1:  # delete_id
            self.handlers.pop(struct.unpack_from("<I", a)[0], None)

    def registry(self):
        self.reg = self.new(self.on_global)
        self.send(1, 1, u32(self.reg))  # wl_display.get_registry
        self.roundtrip()

    def on_global(self, opcode, a):
        if opcode == 0:  # global(name, interface, version)
            (name,) = struct.unpack_from("<I", a)
            iface, off = wl_take_string(a, 4)
            self.globals.setdefault(iface, (name, struct.unpack_from("<I", a, off)[0]))

    def bind(self, iface, version, handler=None):
        name, have = self.globals[iface]
        oid = self.new(handler)
        self.send(self.reg, 0, u32(name) + wl_string(iface) + u32(min(version, have), oid))
        return oid


# --------------------------------------------------------------------- KWin input method
def im_log(msg):
    """Input-method events go to stderr = KWin's journal (it forwards it)."""
    print(f"fp6-ukb: {msg}", file=sys.stderr, flush=True)


class ImPanel:
    """The keyboard as KWin's input method, the way maliit does it: an input
    panel surface that KWin docks at the bottom and shows/hides by itself
    (text field focus, the navigation bar's hide button, the lock screen).
    Keyboard draws into shared-memory buffers instead of a GTK window and gets
    raw touch events; keys still go out through uinput."""

    def __init__(self, fd):
        self.wl = wl = Wl(fd)
        wl.registry()
        need = ("zwp_input_method_v1", "zwp_input_panel_v1", "wl_compositor", "wl_shm",
                "wl_seat", "wl_output")
        missing = [i for i in need if i not in wl.globals]
        if missing:
            raise RuntimeError("not an input-method connection, missing " + ", ".join(missing))
        self.kb = self.app = self.mon = self.img = self.mm = self.last = None
        self.ctx = self.touch = self.touch_id = None
        self.serial = 0  # the context's last commit_state, for commit_string
        self.t0 = self.tlast = (0.0, 0.0)
        self.scale, self.scale_known = 1.0, False
        self.size = self.dev = (0, 0)
        self.stride, self.bufs, self.draw_src = 0, [], 0
        self.shown, self.unmap_src = False, 0
        wl.bind("zwp_input_method_v1", 1, self.on_im)
        self.shm = wl.bind("wl_shm", 1)
        self.seat = wl.bind("wl_seat", 5, self.on_seat)
        output = wl.bind("wl_output", 2)
        comp = wl.bind("wl_compositor", 4)
        panel = wl.bind("zwp_input_panel_v1", 1)
        self.surf = wl.new()
        wl.send(comp, 0, u32(self.surf))  # wl_compositor.create_surface
        self.viewport = None
        if "wp_viewporter" in wl.globals:  # fractional scale: buffer in device pixels
            viewporter = wl.bind("wp_viewporter", 1)
            self.viewport = wl.new()
            wl.send(viewporter, 1, u32(self.viewport, self.surf))  # get_viewport
        if "wp_fractional_scale_manager_v1" in wl.globals:
            fsm = wl.bind("wp_fractional_scale_manager_v1", 1)
            wl.send(fsm, 1, u32(wl.new(self.on_scale), self.surf))  # get_fractional_scale
        role = wl.new()
        wl.send(panel, 0, u32(role, self.surf))  # zwp_input_panel_v1.get_input_panel_surface
        wl.send(role, 0, u32(output, 0))  # set_toplevel(output, center_bottom)
        wl.roundtrip()  # seat capabilities -> wl_touch
        GLib.io_add_watch(wl.sock.fileno(), GLib.PRIORITY_DEFAULT,
                          GLib.IOCondition.IN | GLib.IOCondition.HUP | GLib.IOCondition.ERR,
                          self.on_io)

    def attach(self, kb, app):
        """Take over the Keyboard's drawing (the panel stays unmapped until a
        text field activates the input method)."""
        self.kb, self.app = kb, app
        kb.queue_draw = self.queue_draw
        kb.commit = self.commit_text
        Gdk.Display.get_default().get_monitors().connect("items-changed", self.resize)
        self.resize()

    def on_io(self, _fd, _cond):
        try:
            self.wl.pump()
        except (OSError, EOFError, ValueError, struct.error) as err:
            print(f"fp6-ukb: KWin input-method connection gone ({err!r})", file=sys.stderr)
            if self.app is not None:
                self.app.quit()
            return False
        return True

    # KWin side ---------------------------------------------------------------
    def on_im(self, opcode, a):
        (ctx,) = struct.unpack_from("<I", a)
        im_log(f"{'activate' if opcode == 0 else 'deactivate'} context {ctx:#x}")
        if opcode == 0:  # activate: a text field took focus
            self.ctx, self.serial = ctx, 0
            self.wl.handlers[ctx] = self.on_ctx
            self.show(True)
            # KWin raises the panel by itself only when the last input came
            # from touch, and every key typed here arrives as (uinput) keyboard
            # input - the next field of a form would stay keyboard-less. ask.
            kwin_vk_call("forceActivate")
        elif opcode == 1:  # deactivate
            self.wl.send(ctx, 0)  # zwp_input_method_context_v1.destroy
            self.wl.handlers.pop(ctx, None)  # a server-made id: no delete_id comes
            if ctx == self.ctx:
                self.ctx = None
                self.show(False)

    def on_ctx(self, opcode, a):
        if opcode == 4:  # commit_state(serial)
            (self.serial,) = struct.unpack_from("<I", a)

    def commit_text(self, text):
        """zwp_input_method_context_v1.commit_string: the text lands in the
        focused field as is, any character, no keymap involved. a wayland
        message is capped at 4 KiB, so long text goes in pieces."""
        if self.ctx is None:
            return False
        data = text.encode()
        while data:
            cut = min(len(data), 3000)
            while cut < len(data) and data[cut] & 0xC0 == 0x80:  # not inside a UTF-8 sequence
                cut -= 1
            self.wl.send(self.ctx, 1, u32(self.serial) + wl_string(data[:cut].decode()))
            data = data[cut:]
        return True

    def show(self, on):
        """Map / unmap the panel. like maliit, the client side decides: KWin
        only hides a mapped panel when told to (the navigation bar's button),
        not when the input method deactivates. unmapping waits a moment so
        focus hopping between two fields does not flicker."""
        if self.unmap_src:
            GLib.source_remove(self.unmap_src)
            self.unmap_src = 0
        if on and not self.shown:
            self.shown = True
            self.queue_draw()  # the first commit with a buffer maps it
        elif not on and self.shown:
            self.unmap_src = GLib.timeout_add(120, self.unmap)

    def unmap(self):
        im_log("unmap")
        self.unmap_src = 0
        self.shown = False
        self.cancel_touch()
        if self.kb is not None:  # the next field starts on the keys
            self.kb.close_clipboard()
        self.wl.send(self.surf, 1, u32(0) + i32(0, 0))  # attach(NULL)
        self.wl.send(self.surf, 6)  # commit
        self.last = None
        return False

    def toggle(self):
        """Launcher icon / SIGUSR1."""
        if self.shown:
            kwin_vk("active", False)
            self.show(False)
        else:
            self.show(True)
            kwin_vk_call("forceActivate")

    def on_scale(self, opcode, a):
        if opcode == 0:  # preferred_scale, in 1/120
            self.scale, self.scale_known = struct.unpack_from("<I", a)[0] / 120, True
            self.resize()

    # geometry + buffers ----------------------------------------------------------
    def resize(self, *_):
        mons = Gdk.Display.get_default().get_monitors()
        mon = mons.get_item(0) if mons.get_n_items() else None
        if mon is None:
            return
        if mon is not self.mon:
            self.mon = mon
            mon.connect("notify::geometry", self.resize)  # rotation
        geo = mon.get_geometry()
        if not self.scale_known:
            self.scale = mon.get_scale() if hasattr(mon, "get_scale") else mon.get_scale_factor()
        w, h = geo.width, min(HEIGHT, geo.height // 2)
        if self.viewport is not None:
            dev = (max(1, round(w * self.scale)), max(1, round(h * self.scale)))
        else:
            dev = (w * math.ceil(self.scale), h * math.ceil(self.scale))
        if (w, h) != self.size or dev != self.dev:
            im_log(f"panel {w}x{h} at scale {self.scale:g} -> buffers {dev[0]}x{dev[1]}")
            self.size, self.dev = (w, h), dev
            self.alloc(*dev)
            if self.viewport is not None:
                self.wl.send(self.viewport, 2, i32(w, h))  # wp_viewport.set_destination
            else:
                self.wl.send(self.surf, 8, i32(math.ceil(self.scale)))  # set_buffer_scale
        self.queue_draw()

    def alloc(self, w, h):
        """Two w x h XRGB8888 buffers in one memfd: paint the one KWin is not reading."""
        for b in self.bufs:
            self.wl.send(b["id"], 0)  # wl_buffer.destroy - KWin keeps what it already has
        self.img = cairo.ImageSurface(cairo.FORMAT_RGB24, w, h)
        self.stride = self.img.get_stride()
        size = self.stride * h
        fd = os.memfd_create("fp6-ukb", os.MFD_CLOEXEC)
        try:
            os.ftruncate(fd, 2 * size)
            self.mm = mmap.mmap(fd, 2 * size)
            pool = self.wl.new()
            self.wl.send(self.shm, 0, u32(pool) + i32(2 * size), fd=fd)  # wl_shm.create_pool
        finally:
            os.close(fd)
        self.bufs, self.last = [], None
        for i in range(2):
            b = {"off": i * size, "busy": False}
            b["id"] = self.wl.new(lambda _op, _a, b=b: b.update(busy=False))  # wl_buffer.release
            self.wl.send(pool, 0, u32(b["id"]) + i32(i * size, w, h, self.stride)
                         + u32(1))  # create_buffer, XRGB8888 = cairo RGB24
            self.bufs.append(b)
        self.wl.send(pool, 1)  # wl_shm_pool.destroy - the buffers keep the memory

    def queue_draw(self):
        if not self.draw_src:
            self.draw_src = GLib.idle_add(self.paint)

    def paint(self):
        self.draw_src = 0
        if self.kb is None or not self.bufs or not self.shown:
            return False
        (w, h), (bw, bh) = self.size, self.dev
        cr = cairo.Context(self.img)
        cr.scale(bw / w, bh / h)
        self.kb.draw(None, cr, w, h)
        del cr
        self.img.flush()
        # a buffer KWin released, else the one it got longest ago (worst case one torn frame)
        b = (next((b for b in self.bufs if not b["busy"]), None)
             or next(b for b in self.bufs if b is not self.last))
        self.mm[b["off"]:b["off"] + self.stride * bh] = self.img.get_data()
        self.wl.send(self.surf, 1, u32(b["id"]) + i32(0, 0))  # attach
        self.wl.send(self.surf, 2, i32(0, 0, w, h))  # damage
        self.wl.send(self.surf, 6)  # commit
        if self.last is None:
            im_log("map")
        b["busy"], self.last = True, b
        return False

    # touch -------------------------------------------------------------------
    def on_seat(self, opcode, a):
        if opcode == 0 and struct.unpack_from("<I", a)[0] & 4 and self.touch is None:
            self.touch = self.wl.new(self.on_touch)
            self.wl.send(self.seat, 2, u32(self.touch))  # wl_seat.get_touch

    def on_touch(self, opcode, a):
        kb = self.kb
        if kb is None:
            return
        if opcode == 0:  # down(serial, time, surface, id, x, y)
            _s, _t, surf, tid, x, y = struct.unpack_from("<IIIiii", a)
            if surf != self.surf:
                return
            if self.touch_id is not None:  # 2nd finger: finish the 1st key (two-thumb typing)
                kb.on_end(None, *self.tlast)
            self.touch_id, self.t0, self.tlast = tid, (x / 256, y / 256), (0.0, 0.0)
            kb.on_begin(None, x / 256, y / 256)
        elif opcode == 2:  # motion(time, id, x, y)
            _t, tid, x, y = struct.unpack_from("<Iiii", a)
            if tid == self.touch_id:
                self.tlast = (x / 256 - self.t0[0], y / 256 - self.t0[1])
                kb.on_update(None, *self.tlast)
        elif opcode == 1:  # up(serial, time, id)
            if struct.unpack_from("<IIi", a)[2] == self.touch_id:
                self.touch_id = None
                kb.on_end(None, *self.tlast)
        elif opcode == 4:  # cancel
            self.cancel_touch()

    def cancel_touch(self):
        """Drop the key under the finger without typing it."""
        if self.touch_id is None or self.kb is None:
            return
        self.touch_id = None
        kb = self.kb
        kb.cancel_repeat()
        kb.pressed, kb.repeating, kb.sliding = None, False, False
        kb.clip_hit, kb.clip_drag = None, False
        kb.queue_draw()


# --------------------------------------------------------------------- clipboard history
CLIP_MIMES = ("text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT")
CLIP_KEEP = 20  # entries
CLIP_MAX_BYTES = 256 * 1024  # anything bigger is not kept


class Clipboard:
    """The last CLIP_KEEP clipboard texts, newest first, in memory only (gone
    when the keyboard restarts), for the clipboard pane.

    a plain wayland client sees the clipboard only while it has keyboard
    focus, and this keyboard never takes focus. so it reads the selection
    through ext_data_control_v1 (KWin has it; the protocol klipper-style
    clipboard managers use) on a connection of its own. copies a password
    manager marks secret (x-kde-passwordManagerHint, KeePassXC does) are
    never kept."""

    def __init__(self):
        disp = os.environ.get("WAYLAND_DISPLAY", "wayland-0")
        path = disp if disp.startswith("/") else os.path.join(os.environ["XDG_RUNTIME_DIR"], disp)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM | socket.SOCK_CLOEXEC)
        sock.connect(path)
        self.wl = wl = Wl(sock.detach())
        wl.registry()
        for need in ("ext_data_control_manager_v1", "wl_seat"):
            if need not in wl.globals:
                raise RuntimeError(f"compositor has no {need}")
        self.history = []
        self.offers = {}  # offer id -> its mime types
        self.current = None  # offer id of the clipboard right now
        mgr = wl.bind("ext_data_control_manager_v1", 1)
        seat = wl.bind("wl_seat", 1)
        wl.send(mgr, 1, u32(wl.new(self.on_device), seat))  # get_data_device
        GLib.io_add_watch(wl.sock.fileno(), GLib.PRIORITY_DEFAULT,
                          GLib.IOCondition.IN | GLib.IOCondition.HUP | GLib.IOCondition.ERR,
                          self.on_io)

    def on_io(self, _fd, _cond):
        try:
            self.wl.pump()
        except (OSError, EOFError, ValueError, struct.error) as err:
            print(f"fp6-ukb: clipboard connection gone ({err!r})", file=sys.stderr)
            return False
        return True

    def on_device(self, opcode, a):
        (oid,) = struct.unpack_from("<I", a) if a else (0,)
        if opcode == 0:  # data_offer(new offer): its mime types follow, then (primary_)selection
            self.offers[oid] = []
            self.wl.handlers[oid] = lambda op, b, oid=oid: self.on_offer(oid, op, b)
        elif opcode == 1:  # selection(offer or null): the clipboard changed
            prev, self.current = self.current, oid or None
            if prev is not None and prev != self.current:
                self.drop(prev)
            if self.current is not None:
                self.read(self.current)
        elif opcode == 2:  # finished
            print("fp6-ukb: clipboard data device finished", file=sys.stderr)
        elif opcode == 3 and oid and oid != self.current:  # primary_selection: not used
            self.drop(oid)

    def on_offer(self, oid, opcode, a):
        if opcode == 0:  # offer(mime_type)
            self.offers.setdefault(oid, []).append(wl_take_string(a, 0)[0])

    def drop(self, oid):
        self.wl.send(oid, 1)  # ext_data_control_offer_v1.destroy
        self.offers.pop(oid, None)
        self.wl.handlers.pop(oid, None)

    def read(self, oid):
        mimes = self.offers.get(oid, [])
        if "x-kde-passwordManagerHint" in mimes:
            return
        mime = next((m for m in CLIP_MIMES if m in mimes), None)
        if mime is None:  # an image or files: nothing to paste as text
            return
        r, w = os.pipe2(os.O_CLOEXEC)
        try:
            self.wl.send(oid, 0, wl_string(mime), fd=w)  # receive(mime_type, fd)
        finally:
            os.close(w)
        buf = bytearray()

        def on_data(fd, _cond):
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            if chunk:
                if len(buf) <= CLIP_MAX_BYTES:
                    buf.extend(chunk)
                return True
            os.close(fd)
            if len(buf) <= CLIP_MAX_BYTES:
                self.add(buf.decode(errors="replace"))
            return False

        GLib.io_add_watch(r, GLib.PRIORITY_DEFAULT,
                          GLib.IOCondition.IN | GLib.IOCondition.HUP | GLib.IOCondition.ERR, on_data)

    def add(self, text):
        if not text.strip():
            return
        if text in self.history:
            self.history.remove(text)
        self.history.insert(0, text)
        del self.history[CLIP_KEEP:]


# ------------------------------------------------------------------------ app
class App(Gtk.Application):
    def __init__(self, panel=None):
        # KWin's input-method instance pushes a plain one aside (REPLACE); a
        # plain one allows that, and a launcher started while either one runs
        # just toggles it
        super().__init__(application_id="dev.fp6.ukb",
                         flags=Gio.ApplicationFlags.REPLACE if panel
                         else Gio.ApplicationFlags.ALLOW_REPLACEMENT)
        self.panel = panel
        self.kb = self.win = self.saved_osk = None
        # maliit off while shown - never inside KWin's input-method process:
        # disabling KWin's virtual keyboard would stop this very process
        self.exclusive = EXCLUSIVE and IM_FD is None

    def do_activate(self):
        if self.kb is not None:  # second launch = toggle
            self.toggle()
            return
        layouts, maps = [], {}
        for entry in LAYOUT_LIST.split(","):
            fname, xkb, tag = entry.split(":")
            if xkb not in maps:
                maps[xkb] = xkb_charmap(xkb) or (CHARMAP if xkb == "us" else {})
                TYPEABLE.update(maps[xkb])
        maps.setdefault("us", xkb_charmap("us") or CHARMAP)
        TYPEABLE.update(maps["us"])
        for entry in LAYOUT_LIST.split(","):
            fname, xkb, tag = entry.split(":")
            layouts.append({"rows": load_layout(fname), "xkb": xkb, "tag": tag})
        self.kb = Keyboard(layouts, maps, Output(maps), KwinLayouts(),
                           Vibrator(VIBRATE_MS, VIBRATE_STRENGTH))
        try:
            self.kb.clip = Clipboard()
        except Exception as err:  # noqa: BLE001 - a keyboard without history still types
            print(f"fp6-ukb: no clipboard history ({err!r})", file=sys.stderr)
        GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, signal.SIGUSR1, self.toggle)
        self.hold()  # keep running while hidden
        if self.panel is not None:
            self.panel.attach(self.kb, self)
            return
        win = Gtk.Window(application=self)
        LayerShell.init_for_window(win)
        LayerShell.set_layer(win, LayerShell.Layer.TOP)
        LayerShell.set_namespace(win, "fp6-ukb")
        for edge in (LayerShell.Edge.LEFT, LayerShell.Edge.RIGHT, LayerShell.Edge.BOTTOM):
            LayerShell.set_anchor(win, edge, True)
        LayerShell.auto_exclusive_zone_enable(win)
        LayerShell.set_keyboard_mode(win, LayerShell.KeyboardMode.NONE)
        win.set_child(self.kb)
        self.win = win
        win.connect("notify::visible", self.on_visible)
        if self.exclusive and kwin_vk("enabled") is False:
            kwin_vk("enabled", True)  # a previous run died while shown: give maliit back
        if os.environ.get("FP6_UKB_START_HIDDEN") != "1" and IM_FD is None:
            win.present()

    def toggle(self, *_):
        if self.panel is not None:
            self.panel.toggle()
        elif self.win is not None:
            self.win.set_visible(not self.win.get_visible())
        return True

    # plain mode, one keyboard at a time: maliit off while this one is up ----
    def on_visible(self, win, _pspec):
        if not self.exclusive:
            return
        if win.get_visible():
            self.saved_osk = kwin_vk("enabled")
            kwin_vk("enabled", False)
        elif self.saved_osk is not None:
            kwin_vk("enabled", self.saved_osk)

    def do_shutdown(self):
        if self.exclusive and self.win is not None and self.win.get_visible() \
                and self.saved_osk is not None:
            kwin_vk("enabled", self.saved_osk)
        Gtk.Application.do_shutdown(self)


if __name__ == "__main__":
    im_panel = None
    if IM_FD is not None:
        try:
            im_panel = ImPanel(IM_FD)
        except Exception as err:  # noqa: BLE001 - any failure: still a usable keyboard
            print(f"fp6-ukb: KWin input-method setup failed ({err!r}), plain mode",
                  file=sys.stderr)
    sys.exit(App(im_panel).run(sys.argv))
