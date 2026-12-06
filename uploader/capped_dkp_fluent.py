# SPDX-License-Identifier: Apache-2.0
"""A Windows 11 (Fluent) look for the CappedDKP Uploader, built from the Python standard library only.

Every rounded control (buttons, text boxes, toggle switches, cards, the scrollbar thumb) is a small image drawn here
pixel by pixel with anti-aliased edges and used as a ttk image element, so no theme package, image file or font is
bundled. Text uses the fonts Windows 11 ships (Segoe UI Variable, Segoe Fluent Icons) and falls back to Segoe UI and
Segoe MDL2 Assets on Windows 10. The theme follows the Windows light/dark app setting and accent colour, and the
accent is adjusted until text on it, and the accent itself on a card, reach a 4.5:1 contrast ratio.
"""

import base64
import math
import os
import struct
import zlib
from dataclasses import dataclass

PERSONALIZE_KEY = r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize"
ACCENT_KEY = r"Software\Microsoft\Windows\CurrentVersion\Explorer\Accent"
DWM_KEY = r"Software\Microsoft\Windows\DWM"
DEFAULT_ACCENT = {False: (0x00, 0x5F, 0xB8), True: (0x60, 0xCD, 0xFF)}
MINIMUM_CONTRAST = 4.5
WHITE, BLACK = (255, 255, 255), (0, 0, 0)
TILE, CARD_TILE = 128, 256  # middle of each stretchable image, in pixels; see stretch()
GLYPHS = {  # Segoe Fluent Icons / MDL2 code points, with a plain-text fallback for systems without either font
    "setup": ("\ue713", "\u2699"), "ready": ("\ue898", "\u2191"), "waiting": ("\ue823", "\u25f7"),
    "ok": ("\ue73e", "\u2713"), "attention": ("\ue7ba", "!"), "busy": ("\ue895", "\u21bb"),
}


# Colour ---------------------------------------------------------------------------------------------------------------
def hex_rgb(value):
    value = value.lstrip("#")
    return tuple(int(value[index:index + 2], 16) for index in (0, 2, 4))


def rgb_hex(rgb):
    return "#%02x%02x%02x" % tuple(max(0, min(255, round(channel))) for channel in rgb)


def mix(start, end, amount):
    """`amount` of `end` over `start` (0 keeps start, 1 gives end)."""
    return tuple(a + (b - a) * amount for a, b in zip(start, end))


def luminance(rgb):
    def linear(channel):
        channel = max(0, min(255, round(channel))) / 255
        return channel / 12.92 if channel <= 0.04045 else ((channel + 0.055) / 1.055) ** 2.4
    red, green, blue = (linear(channel) for channel in rgb)
    return 0.2126 * red + 0.7152 * green + 0.0722 * blue


def contrast(first, second):
    light, dark = sorted((luminance(first), luminance(second)), reverse=True)
    return (light + 0.05) / (dark + 0.05)


def readable_accent(accent, dark, surface):
    """The accent moved toward white (dark mode) or black (light mode) just far enough that text on it, text on its
    80% hover/pressed blend with the surface, and the accent used as link text on the surface all reach 4.5:1."""
    on = BLACK if dark else WHITE
    target = WHITE if dark else BLACK
    for step in range(101):
        candidate = mix(accent, target, step / 100)
        softened = mix(candidate, surface, 0.2)
        if min(contrast(candidate, on), contrast(softened, on), contrast(candidate, surface)) >= MINIMUM_CONTRAST:
            return tuple(round(channel) for channel in candidate)
    return target


@dataclass(frozen=True)
class Palette:
    dark: bool
    base: tuple
    card: tuple
    card_stroke: tuple
    divider: tuple
    text: tuple
    secondary: tuple
    disabled: tuple
    control: tuple
    control_hover: tuple
    control_pressed: tuple
    control_disabled: tuple
    stroke: tuple
    stroke_edge: tuple
    edge_at: str
    strong: tuple
    overlay: tuple
    field: tuple
    field_hover: tuple
    field_focus: tuple
    accent: tuple
    accent_hover: tuple
    accent_pressed: tuple
    accent_disabled: tuple
    on_accent: tuple
    on_accent_disabled: tuple
    success: tuple
    caution: tuple
    critical: tuple
    focus_outer: tuple
    focus_inner: tuple

    def surface(self, name):
        return self.card if name == "card" else self.base

    def subtle(self, surface, amount):
        """A hover/pressed tint over a surface (black in light mode, white in dark mode)."""
        return mix(surface, self.overlay, amount)


def make_palette(dark, accent=None):
    """Windows 11 colour roles (WinUI's light and dark values, flattened onto their surfaces)."""
    if dark:
        base, card = hex_rgb("#202020"), hex_rgb("#2b2b2b")
        values = dict(card_stroke=hex_rgb("#1d1d1d"), divider=hex_rgb("#3b3b3b"), text=WHITE,
                      secondary=hex_rgb("#cfcfcf"), disabled=hex_rgb("#787878"), control=hex_rgb("#373737"),
                      control_hover=hex_rgb("#3d3d3d"), control_pressed=hex_rgb("#323232"),
                      control_disabled=hex_rgb("#313131"), stroke=hex_rgb("#424242"), stroke_edge=hex_rgb("#4b4b4b"),
                      edge_at="top", strong=hex_rgb("#9e9e9e"), overlay=WHITE, field=hex_rgb("#373737"),
                      field_hover=hex_rgb("#3c3c3c"), field_focus=hex_rgb("#1f1f1f"), on_accent=BLACK,
                      accent_disabled=hex_rgb("#484848"), on_accent_disabled=hex_rgb("#a0a0a0"),
                      success=hex_rgb("#6ccb5f"), caution=hex_rgb("#fce100"), critical=hex_rgb("#ff99a4"),
                      focus_outer=WHITE, focus_inner=hex_rgb("#0d0d0d"))
    else:
        base, card = hex_rgb("#f3f3f3"), hex_rgb("#fbfbfb")
        values = dict(card_stroke=hex_rgb("#e5e5e5"), divider=hex_rgb("#ebebeb"), text=hex_rgb("#1b1b1b"),
                      secondary=hex_rgb("#5d5d5d"), disabled=hex_rgb("#a0a0a0"), control=hex_rgb("#fefefe"),
                      control_hover=hex_rgb("#f6f6f6"), control_pressed=hex_rgb("#f0f0f0"),
                      control_disabled=hex_rgb("#f5f5f5"), stroke=hex_rgb("#e5e5e5"), stroke_edge=hex_rgb("#cccccc"),
                      edge_at="bottom", strong=hex_rgb("#8a8a8a"), overlay=BLACK, field=hex_rgb("#fefefe"),
                      field_hover=hex_rgb("#f9f9f9"), field_focus=WHITE, on_accent=WHITE,
                      accent_disabled=hex_rgb("#c5c5c5"), on_accent_disabled=WHITE,
                      success=hex_rgb("#0f7b0f"), caution=hex_rgb("#9d5d00"), critical=hex_rgb("#c42b1c"),
                      focus_outer=hex_rgb("#1b1b1b"), focus_inner=WHITE)
    chosen = readable_accent(tuple(accent) if accent else DEFAULT_ACCENT[dark], dark, card)
    return Palette(dark=dark, base=base, card=card, accent=chosen, accent_hover=mix(chosen, card, 0.1),
                   accent_pressed=mix(chosen, card, 0.2), **values)


# Windows settings ---------------------------------------------------------------------------------------------------
def _registry(key, name):
    if os.name != "nt":
        return None
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, key) as handle:
            return winreg.QueryValueEx(handle, name)[0]
    except OSError:
        return None


def system_dark():
    """True when Windows apps are set to dark mode (Settings > Personalization > Colors)."""
    return _registry(PERSONALIZE_KEY, "AppsUseLightTheme") == 0


def system_accent(dark):
    """Windows' own lighter (dark mode) or darker (light mode) shade of the accent colour, or None."""
    shades = _registry(ACCENT_KEY, "AccentPalette")
    if isinstance(shades, bytes) and len(shades) >= 32:
        index = 1 if dark else 4  # AccentPalette runs lightest to darkest; 3 is the accent itself
        return tuple(shades[index * 4:index * 4 + 3])
    value = _registry(DWM_KEY, "AccentColor")
    if isinstance(value, int):
        return value & 0xFF, (value >> 8) & 0xFF, (value >> 16) & 0xFF  # stored as 0xAABBGGRR
    return None


def animations_enabled():
    """Windows' 'Animation effects' setting; when off, the busy bar stands still."""
    if os.name != "nt":
        return True
    try:
        import ctypes
        value = ctypes.c_int(1)
        if ctypes.windll.user32.SystemParametersInfoW(0x1042, 0, ctypes.byref(value), 0):
            return bool(value.value)
    except (AttributeError, OSError):
        pass
    return True


def title_bar(root, palette):
    """Match the native title bar to the theme: dark mode, and on Windows 11 the window's own base colour."""
    if os.name != "nt":
        return
    try:
        import ctypes
        from ctypes import wintypes
        root.update_idletasks()
        hwnd = wintypes.HWND(int(root.wm_frame(), 16))
        dwm = ctypes.windll.dwmapi
        dark = ctypes.c_int(1 if palette.dark else 0)
        for attribute in (20, 19):  # DWMWA_USE_IMMERSIVE_DARK_MODE (19 before Windows 10 20H1)
            if dwm.DwmSetWindowAttribute(hwnd, attribute, ctypes.byref(dark), ctypes.sizeof(dark)) == 0:
                break
        for attribute, rgb in ((35, palette.base), (36, palette.text)):  # caption and caption text, Windows 11
            colour = ctypes.c_uint(round(rgb[0]) | round(rgb[1]) << 8 | round(rgb[2]) << 16)
            dwm.DwmSetWindowAttribute(hwnd, attribute, ctypes.byref(colour), ctypes.sizeof(colour))
        ctypes.windll.user32.SetWindowPos(hwnd, None, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0004 | 0x0010 | 0x0020)
    except (AttributeError, OSError, ValueError):
        pass


# Shapes and rendering ------------------------------------------------------------------------------------------------
def _clamp(value):
    return 0.0 if value <= 0 else 1.0 if value >= 1 else value


def rounded(x0, y0, x1, y1, radius):
    """Coverage (0..1) of a pixel centre by a rounded rectangle, anti-aliased over one pixel."""
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    radius = max(0.0, min(radius, (x1 - x0) / 2, (y1 - y0) / 2))
    hx, hy = (x1 - x0) / 2 - radius, (y1 - y0) / 2 - radius

    def coverage(px, py):
        qx, qy = abs(px - cx) - hx, abs(py - cy) - hy
        distance = math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - radius
        return _clamp(0.5 - distance)
    return coverage


def circle(cx, cy, radius):
    return lambda px, py: _clamp(radius - math.hypot(px - cx, py - cy) + 0.5)


def without(shape, cut):
    return lambda px, py: max(0.0, shape(px, py) - cut(px, py))


def stroke_path(points, width):
    """Coverage of a polyline drawn with round caps (used for chevrons)."""
    segments = list(zip(points, points[1:]))
    half = width / 2

    def coverage(px, py):
        best = float("inf")
        for (ax, ay), (bx, by) in segments:
            dx, dy = bx - ax, by - ay
            t = _clamp(((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy or 1.0))
            best = min(best, math.hypot(px - ax - t * dx, py - ay - t * dy))
        return _clamp(half - best + 0.5)
    return coverage


def render(width, height, layers, surface, transparent=False):
    """Rows of colours: each layer is (coverage function, colour or colour function) painted in order over
    `surface`. With `transparent`, pixels no layer reaches are None (fully transparent in the image)."""
    rows = []
    for y in range(height):
        row = []
        for x in range(width):
            px, py = x + 0.5, y + 0.5
            colour, alpha = surface, 0.0
            for shape, paint in layers:
                amount = shape(px, py)
                if amount > 0:
                    colour = mix(colour, paint(px, py) if callable(paint) else paint, amount)
                    alpha += amount * (1 - alpha)
            row.append(None if transparent and alpha < 0.05 else colour)
        rows.append(row)
    return rows


def paint(photo, rows):
    """Replace a Tk PhotoImage's pixels in place, so ttk elements built on it update immediately."""
    height, width = len(rows), len(rows[0]) if rows else 0
    photo.blank()
    photo.configure(width=width, height=height)
    photo.put(" ".join("{" + " ".join(rgb_hex(colour) if colour else "#000000" for colour in row) + "}"
                       for row in rows), to=(0, 0))
    for y, row in enumerate(rows):
        for x, colour in enumerate(row):
            if colour is None:
                photo.transparency_set(x, y, True)


def stretch(photo, source, grow):
    """Copy `source` into `photo` with its middle two columns and rows repeated to add `grow` = (x, y) pixels.

    ttk repeats (tiles) the middle of an image element to fill a widget instead of scaling it. With the 2-pixel middle
    these images are drawn with, every card, button and text box took one draw call per 2x2 pixels - tens of thousands
    per redraw, which froze the window for seconds. A wide middle needs only a few. Tk does the copying, so this is
    fast; the middle of every stretchable image is a single colour, so the result looks the same."""
    width, height = source.width(), source.height()
    cx, cy, gx, gy = width // 2 - 1, height // 2 - 1, grow[0], grow[1]
    photo.blank()
    photo.configure(width=width + gx, height=height + gy)
    columns = ((0, cx, 0, cx), (cx, cx + 2, cx, cx + 2 + gx), (cx + 2, width, cx + 2 + gx, width + gx))
    rows = ((0, cy, 0, cy), (cy, cy + 2, cy, cy + 2 + gy), (cy + 2, height, cy + 2 + gy, height + gy))
    for sx0, sx1, dx0, dx1 in columns:
        for sy0, sy1, dy0, dy1 in rows:
            if sx1 > sx0 and sy1 > sy0:
                photo.tk.call(photo.name, "copy", source.name, "-from", sx0, sy0, sx1, sy1,
                              "-to", dx0, dy0, dx1, dy1, "-compositingrule", "set")


def png(rows):
    """Encode rows of (red, green, blue, alpha) as a PNG (used for the coin icon, which needs real alpha)."""
    height, width = len(rows), len(rows[0])
    raw = b"".join(b"\x00" + bytes(round(channel) for pixel in row for channel in pixel) for row in rows)

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def coin_rgba(size, samples=4):
    """The uploader's gold coin at `size` pixels as rows of RGBA, supersampled for smooth edges."""
    centre, radius = size / 2, size * 0.46
    face_top, face_bottom = hex_rgb("#f7d25c"), hex_rgb("#d9981c")
    rim_top, rim_bottom = hex_rgb("#c98b16"), hex_rgb("#8c5a0a")
    ring, shine = hex_rgb("#b27413"), hex_rgb("#fff1b8")
    rows = []
    for y in range(size):
        row = []
        for x in range(size):
            total, red, green, blue = 0, 0.0, 0.0, 0.0
            for sy in range(samples):
                for sx in range(samples):
                    px, py = x + (sx + 0.5) / samples, y + (sy + 0.5) / samples
                    distance = math.hypot(px - centre, py - centre)
                    if distance > radius:
                        continue
                    t = (py - centre + radius) / (2 * radius)
                    if distance > radius * 0.84:
                        colour = mix(rim_top, rim_bottom, t)
                    elif radius * 0.68 < distance < radius * 0.75:
                        colour = ring
                    else:
                        colour = mix(face_top, face_bottom, t)
                        glow = math.hypot(px - centre + radius * 0.28, py - centre + radius * 0.3) / (radius * 0.45)
                        if glow < 1:
                            colour = mix(colour, shine, 0.55 * (1 - glow))
                    total += 1
                    red, green, blue = red + colour[0], green + colour[1], blue + colour[2]
            if total:
                row.append((red / total, green / total, blue / total, 255 * total / samples ** 2))
            else:
                row.append((0, 0, 0, 0))
        rows.append(row)
    return rows


def coin_image(master, size):
    import tkinter as tk
    return tk.PhotoImage(master=master, data=base64.b64encode(png(coin_rgba(size))).decode("ascii"))


# Fonts ----------------------------------------------------------------------------------------------------------------
def _pick(families, *names):
    return next((name for name in names if name in families), None)


def make_fonts(root, scale):
    """Windows 11's type ramp in pixel sizes: Caption 12, Body 14, Body Strong 14, Subtitle 20, Title 28."""
    from tkinter import font as tkfont
    families = set(tkfont.families(root))
    fallback = tkfont.nametofont("TkDefaultFont", root=root).actual("family")
    text = _pick(families, "Segoe UI Variable Text", "Segoe UI") or fallback
    strong = _pick(families, "Segoe UI Variable Text Semibold", "Segoe UI Semibold")
    display = _pick(families, "Segoe UI Variable Display Semib", "Segoe UI Variable Display Semibold",
                    "Segoe UI Semibold")
    icons = _pick(families, "Segoe Fluent Icons", "Segoe MDL2 Assets")

    def make(size, family, bold=False):
        return tkfont.Font(root=root, family=family, size=-round(size * scale), weight="bold" if bold else "normal")
    fonts = {"caption": make(12, text), "body": make(14, text),
             "strong": make(14, strong) if strong else make(14, text, True),
             "subtitle": make(20, display) if display else make(20, text, True),
             "icon": make(16, icons or text), "icon_large": make(20, icons or text)}
    for name in ("TkDefaultFont", "TkTextFont"):
        tkfont.nametofont(name, root=root).configure(family=text, size=-round(14 * scale))
    fonts["has_icons"] = icons is not None
    return fonts


def glyph(fonts, name):
    fluent, plain = GLYPHS[name]
    return fluent if fonts["has_icons"] else plain


# Theme ----------------------------------------------------------------------------------------------------------------
class Theme:
    """Creates the `cdkp-fluent` ttk theme on a Tk root and keeps it in step with the Windows colour settings.

    Styles: TFrame (window base), Card.TFrame (rounded card; give it padding), CardFill.TFrame, Divider.TFrame;
    TLabel, Strong, Caption, Card, Strong.Card, Caption.Card, Secondary.Card, Subtitle.Card, Glyph.Card; TButton and
    Accent.TButton on cards, Base.TButton and Accent.Base.TButton on the window base, Link.TButton (base);
    TEntry, TCombobox, Switch.TCheckbutton, Expander.TCheckbutton, Nav.TRadiobutton; Vertical.TScrollbar (base) and
    Card.Vertical.TScrollbar. Plain Tk widgets (Text, Canvas) register a callback with listen()."""

    NAME = "cdkp-fluent"

    def __init__(self, root, dark=None, accent=None):
        from tkinter import ttk
        self.root, self.forced = root, (dark, accent)
        self.scale = max(1.0, root.winfo_fpixels("1i") / 96.0)
        self.margin = self.px(3)  # room around buttons for the 2px + 1px keyboard focus ring
        self.line = max(1, round(self.scale))
        self.dark, self.source = self.settings()
        self.palette = make_palette(self.dark, self.source)
        self.fonts = make_fonts(root, self.scale)
        self.style = ttk.Style(root)
        self.images, self.recipes, self.listeners, self.natural_sizes = {}, {}, [], {}
        self.scratch = None
        self.define()
        self.repaint()
        self.create()
        self.configure()

    def px(self, value):
        return int(round(value * self.scale))

    def settings(self):
        dark = system_dark() if self.forced[0] is None else self.forced[0]
        return dark, self.forced[1] if self.forced[1] is not None else system_accent(dark)

    def listen(self, callback):
        self.listeners.append(callback)
        callback(self.palette)

    def follow(self):
        """Re-read the Windows settings; repaint everything and return True when they changed."""
        current = self.settings()
        if current == (self.dark, self.source):
            return False
        self.dark, self.source = current
        self.palette = make_palette(self.dark, self.source)
        self.repaint()
        self.configure()
        for callback in self.listeners:
            callback(self.palette)
        return True

    # Images -------------------------------------------------------------------------------------------------------
    def recipe(self, name, build, grow=None):
        """Register image `name`, drawn by `build`; `grow` widens its middle (see stretch) for nine-slice elements."""
        import tkinter as tk
        self.images[name] = tk.PhotoImage(master=self.root)
        self.recipes[name] = (build, grow)

    def repaint(self):
        import tkinter as tk
        for name, (build, grow) in self.recipes.items():
            rows = build()
            if grow is None:
                paint(self.images[name], rows)
                continue
            if self.scratch is None:
                self.scratch = tk.PhotoImage(master=self.root)
            paint(self.scratch, rows)
            stretch(self.images[name], self.scratch, grow)
            self.natural_sizes[name] = (len(rows[0]), len(rows))

    def natural(self, name):
        """The drawn size of a stretched image: the smallest its element asks for, as before it was widened."""
        width, height = self.natural_sizes[name]
        return {"width": width, "height": height}

    def control(self, surface, fill, stroke, edge, focus, radius=4.0):
        """A button-shaped image: optional focus ring, 1px stroke with a darker (or lighter) elevation edge, fill."""
        p, m, line = self.palette, self.margin, self.line
        radius = radius * self.scale
        size = self.control_size()
        x0, y0, x1, y1 = m, m, size - m, size - m
        layers = []
        if focus:
            layers.append((rounded(0, 0, size, size, radius + m), p.focus_outer))
            layers.append((rounded(m - line, m - line, x1 + line, y1 + line, radius + line), p.focus_inner))
        bottom = p.edge_at == "bottom"

        def border(px, py):
            if edge is None:
                return stroke
            return edge if (py > y1 - radius if bottom else py < y0 + radius) else stroke
        layers.append((rounded(x0, y0, x1, y1, radius), border))
        layers.append((rounded(x0 + line, y0 + line, x1 - line, y1 - line, radius - line), fill))
        return render(size, size, layers, p.surface(surface))

    def control_size(self):
        return 2 * self.control_border() + 2

    def control_border(self):
        return self.margin + math.ceil(4 * self.scale) + 1

    def subtle(self, surface, amount, focus):
        p, m = self.palette, self.margin
        radius = 4 * self.scale
        size = self.control_size()
        background = p.surface(surface)
        layers = []
        if focus:
            layers.append((rounded(0, 0, size, size, radius + m), p.focus_outer))
            layers.append((rounded(m - self.line, m - self.line, size - m + self.line, size - m + self.line,
                                   radius + self.line), p.focus_inner))
        layers.append((rounded(m, m, size - m, size - m, radius), p.subtle(background, amount)))
        return render(size, size, layers, background)

    def field(self, fill, line, width):
        p = self.palette
        radius = 4 * self.scale
        size = self.field_size()
        outer = rounded(0, 0, size, size, radius)
        inner = rounded(self.line, self.line, size - self.line, size - self.line, radius - self.line)
        bottom = without(outer, rounded(0, 0, size, size - width, radius))
        return render(size, size, [(outer, p.stroke), (inner, fill), (bottom, line)], p.card)

    def field_size(self):
        return 2 * (math.ceil(4 * self.scale) + 3) + 2

    def switch(self, on, hover, disabled, focus):
        p, m, line = self.palette, self.margin, self.line
        gap = self.px(10)
        width, height = self.px(40), self.px(20)
        x0, y0 = gap + m, m
        x1, y1 = x0 + width, y0 + height
        radius = height / 2
        layers = []
        if focus:
            layers.append((rounded(x0 - m, 0, x1 + m, y1 + m, radius + m), p.focus_outer))
            layers.append((rounded(x0 - line, y0 - line, x1 + line, y1 + line, radius + line), p.focus_inner))
        knob = (7 if hover and not disabled else 6) * self.scale
        cy = (y0 + y1) / 2
        if on:
            fill = p.accent_disabled if disabled else p.accent_hover if hover else p.accent
            layers.append((rounded(x0, y0, x1, y1, radius), fill))
            layers.append((circle(x1 - radius, cy, knob), p.on_accent_disabled if disabled else p.on_accent))
        else:
            ring = p.disabled if disabled else p.strong
            inside = p.subtle(p.card, 0.04) if hover and not disabled else p.card
            layers.append((rounded(x0, y0, x1, y1, radius), ring))
            layers.append((rounded(x0 + line, y0 + line, x1 - line, y1 - line, radius - line), inside))
            layers.append((circle(x0 + radius, cy, knob), p.disabled if disabled else p.secondary))
        return render(x1 + m, y1 + m, layers, p.card)

    def chevron(self, up, colour_name="text"):
        p = self.palette
        size = self.px(16)
        cx, cy, half, rise = size / 2, size / 2, 4 * self.scale, 2 * self.scale
        points = ([(cx - half, cy + rise), (cx, cy - rise), (cx + half, cy + rise)] if up
                  else [(cx - half, cy - rise), (cx, cy + rise), (cx + half, cy - rise)])
        colour = getattr(p, colour_name)
        return render(size, size, [(stroke_path(points, 1.2 * self.scale), colour)], p.card, transparent=True)

    def thumb(self, wide):
        p = self.palette
        width = self.px(12)
        border = width // 2 + 1
        height = 2 * border + 2
        bar = (6 if wide else 4) * self.scale
        x0 = (width - bar) / 2
        colour = p.strong if wide else mix(p.strong, p.card, 0.25)
        shape = rounded(x0, self.px(2), x0 + bar, height - self.px(2), bar / 2)
        return render(width, height, [(shape, colour)], p.card, transparent=True)

    def card(self):
        p = self.palette
        radius = 8 * self.scale
        border = math.ceil(radius) + 1
        size = 2 * border + 2
        return render(size, size, [(rounded(0, 0, size, size, radius), p.card_stroke),
                                   (rounded(self.line, self.line, size - self.line, size - self.line,
                                            radius - self.line), p.card)], p.base)

    def badge(self, colour_name):
        p = self.palette
        size = self.px(40)
        return render(size, size, [(circle(size / 2, size / 2, size / 2 - 0.5), getattr(p, colour_name))],
                      p.card, transparent=True)

    def pill(self, on):
        p = self.palette
        width, height = self.px(16), max(3, self.px(3))
        layers = [(rounded(0, 0, width, height, height / 2), p.accent)] if on else []
        return render(width, height, layers, p.base, transparent=True)

    def define(self):
        p = lambda: self.palette  # noqa: E731 - recipes read the palette at paint time
        states = (("rest", "control", 0), ("hover", "control_hover", 0), ("pressed", "control_pressed", 0),
                  ("disabled", "control_disabled", 0))
        control_grow, card_grow = (TILE, TILE), (CARD_TILE, CARD_TILE)
        for surface in ("card", "base"):
            for state, fill, _ in states:
                for focus in (False, True):
                    if state == "disabled" and focus:
                        continue
                    suffix = f"{surface}-{state}{'-focus' if focus else ''}"
                    self.recipe(f"button-{suffix}", lambda s=surface, f=fill, fo=focus, d=state == "disabled":
                                self.control(s, getattr(p(), f), p().stroke, None if d else p().stroke_edge, fo),
                                control_grow)
                    accent = {"rest": "accent", "hover": "accent_hover", "pressed": "accent_pressed",
                              "disabled": "accent_disabled"}[state]

                    def accent_image(s=surface, a=accent, fo=focus, d=state == "disabled"):
                        colour = getattr(p(), a)
                        edge = None if d else mix(colour, BLACK, 0.22 if not p().dark else 0.14)
                        if p().edge_at == "top" and not d:
                            edge = mix(colour, BLACK, 0.14)
                        return self.control(s, colour, colour, edge, fo) if d else \
                            self._accent_control(s, colour, edge, fo)
                    self.recipe(f"accent-{suffix}", accent_image, control_grow)
            for state, amount in (("rest", 0.0), ("hover", 0.04), ("pressed", 0.025)):
                for focus in (False, True):
                    self.recipe(f"subtle-{surface}-{state}{'-focus' if focus else ''}",
                                lambda s=surface, a=amount, fo=focus: self.subtle(s, a, fo), control_grow)
        for state, fill, line, width in (("rest", "field", "strong", 1), ("hover", "field_hover", "strong", 1),
                                         ("focus", "field_focus", "accent", 2),
                                         ("disabled", "control_disabled", "control_disabled", 1)):
            self.recipe(f"field-{state}", lambda f=fill, li=line, w=width:
                        self.field(getattr(p(), f), getattr(p(), li), w * self.line), control_grow)
        for on in (False, True):
            for hover, disabled, focus in ((False, False, False), (True, False, False), (False, True, False),
                                           (False, False, True)):
                name = f"switch-{'on' if on else 'off'}{'-hover' if hover else ''}" \
                       f"{'-disabled' if disabled else ''}{'-focus' if focus else ''}"
                self.recipe(name, lambda o=on, h=hover, d=disabled, f=focus: self.switch(o, h, d, f))
        self.recipe("chevron-down", lambda: self.chevron(False))
        self.recipe("chevron-up", lambda: self.chevron(True))
        self.recipe("chevron-down-disabled", lambda: self.chevron(False, "disabled"))
        self.recipe("thumb", lambda: self.thumb(False), (0, TILE))
        self.recipe("thumb-wide", lambda: self.thumb(True), (0, TILE))
        self.recipe("card", self.card, card_grow)
        self.recipe("pill-on", lambda: self.pill(True))
        self.recipe("pill-off", lambda: self.pill(False))
        for colour in ("accent", "success", "caution", "critical"):
            self.recipe(f"badge-{colour}", lambda c=colour: self.badge(c))

    def _accent_control(self, surface, colour, edge, focus):
        p = self.palette
        radius, m, line = 4 * self.scale, self.margin, self.line
        size = self.control_size()
        x0, y0, x1, y1 = m, m, size - m, size - m
        layers = []
        if focus:
            layers.append((rounded(0, 0, size, size, radius + m), p.focus_outer))
            layers.append((rounded(m - line, m - line, x1 + line, y1 + line, radius + line), p.focus_inner))
        layers.append((rounded(x0, y0, x1, y1, radius), lambda px, py: edge if py > y1 - radius else colour))
        layers.append((rounded(x0, y0, x1, y1 - line, radius), colour))
        return render(size, size, layers, p.surface(surface))

    # ttk theme ----------------------------------------------------------------------------------------------------
    def create(self):
        style, images = self.style, self.images
        if self.NAME not in style.theme_names():
            style.theme_create(self.NAME, parent="clam")
        style.theme_use(self.NAME)
        border = self.control_border()
        for surface in ("card", "base"):
            for kind in ("button", "accent"):
                name = f"{kind}-{surface}"
                style.element_create(
                    f"Fluent.{kind}.{surface}", "image", images[f"{name}-rest"],
                    ("disabled", images[f"{name}-disabled"]),
                    ("pressed", "user1", images[f"{name}-pressed-focus"]), ("pressed", images[f"{name}-pressed"]),
                    ("active", "user1", images[f"{name}-hover-focus"]), ("active", images[f"{name}-hover"]),
                    ("user1", images[f"{name}-rest-focus"]), border=border, padding=0, sticky="nsew",
                    **self.natural(f"{name}-rest"))
            name = f"subtle-{surface}"
            style.element_create(
                f"Fluent.subtle.{surface}", "image", images[f"{name}-rest"],
                ("pressed", "user1", images[f"{name}-pressed-focus"]), ("pressed", images[f"{name}-pressed"]),
                ("active", "user1", images[f"{name}-hover-focus"]), ("active", images[f"{name}-hover"]),
                ("user1", images[f"{name}-rest-focus"]), border=border, padding=0, sticky="nsew",
                **self.natural(f"{name}-rest"))
        style.element_create("Fluent.combo", "image", images["button-card-rest"],
                             ("disabled", images["button-card-disabled"]),
                             ("pressed", images["button-card-pressed"]),
                             ("user1", images["button-card-rest-focus"]),
                             ("active", images["button-card-hover"]), ("hover", images["button-card-hover"]),
                             border=border, padding=0, sticky="nsew", **self.natural("button-card-rest"))
        field = self.field_size() // 2 - 1
        style.element_create("Fluent.field", "image", images["field-rest"], ("disabled", images["field-disabled"]),
                             ("focus", images["field-focus"]), ("hover", images["field-hover"]),
                             border=field, padding=0, sticky="nsew", **self.natural("field-rest"))
        style.element_create("Fluent.switch", "image", images["switch-off"],
                             ("disabled", "selected", images["switch-on-disabled"]),
                             ("disabled", images["switch-off-disabled"]),
                             ("user1", "selected", images["switch-on-focus"]), ("user1", images["switch-off-focus"]),
                             ("active", "selected", images["switch-on-hover"]),
                             ("pressed", "selected", images["switch-on-hover"]),
                             ("selected", images["switch-on"]), ("active", images["switch-off-hover"]),
                             ("pressed", images["switch-off-hover"]), sticky="")
        style.element_create("Fluent.chevron", "image", images["chevron-down"], ("selected", images["chevron-up"]),
                             sticky="")
        style.element_create("Fluent.combo.chevron", "image", images["chevron-down"],
                             ("disabled", images["chevron-down-disabled"]), sticky="")
        style.element_create("Fluent.pill", "image", images["pill-off"], ("selected", images["pill-on"]), sticky="")
        style.element_create("Vertical.Scrollbar.thumb", "image", images["thumb"],
                             ("pressed", images["thumb-wide"]), ("active", images["thumb-wide"]),
                             ("hover", images["thumb-wide"]), border=(0, self.px(12) // 2 + 1), padding=0,
                             sticky="nsew", **self.natural("thumb"))
        card = math.ceil(8 * self.scale) + 1
        style.element_create("Fluent.card", "image", images["card"], border=card, padding=0, sticky="nsew",
                             **self.natural("card"))

        def boxed(element, inner):
            return [(element, {"sticky": "nswe", "children": inner})]
        filled = lambda name, inner: boxed(f"{name}.fill", inner)  # noqa: E731
        style.layout("TFrame", [("Frame.fill", {"sticky": "nswe"})])
        style.layout("Card.TFrame", [("Fluent.card", {"sticky": "nswe"})])
        style.layout("Divider.TFrame", [("Divider.fill", {"sticky": "nswe"})])
        style.layout("TLabel", filled("Label", [("Label.padding", {"sticky": "nswe", "children": [
            ("Label.label", {"sticky": "nswe"})]})]))
        button = [("Button.padding", {"sticky": "nswe", "children": [("Button.label", {"sticky": "nswe"})]})]
        style.layout("TButton", boxed("Fluent.button.card", button))
        style.layout("Accent.TButton", boxed("Fluent.accent.card", button))
        style.layout("Base.TButton", boxed("Fluent.button.base", button))
        style.layout("Accent.Base.TButton", boxed("Fluent.accent.base", button))
        style.layout("Link.TButton", boxed("Fluent.subtle.base", button))
        style.layout("TEntry", boxed("Fluent.field", [("Entry.padding", {"sticky": "nswe", "children": [
            ("Entry.textarea", {"sticky": "nswe"})]})]))
        style.layout("TCombobox", boxed("Fluent.combo", [("Combobox.padding", {"sticky": "nswe", "children": [
            ("Fluent.combo.chevron", {"side": "right", "sticky": ""}), ("Combobox.textarea", {"sticky": "nswe"})]})]))
        style.layout("Switch.TCheckbutton", filled("Switch", [("Checkbutton.padding", {"sticky": "nswe", "children": [
            ("Fluent.switch", {"side": "right", "sticky": ""}), ("Checkbutton.label", {"side": "right", "sticky": ""})]})]))
        style.layout("Expander.TCheckbutton", boxed("Fluent.subtle.card", [("Checkbutton.padding", {
            "sticky": "nswe", "children": [("Fluent.chevron", {"side": "right", "sticky": ""}),
                                           ("Checkbutton.label", {"side": "left", "sticky": ""})]})]))
        style.layout("Nav.TRadiobutton", boxed("Fluent.subtle.base", [("Radiobutton.padding", {
            "sticky": "nswe", "children": [("Fluent.pill", {"side": "bottom", "sticky": ""}),
                                           ("Radiobutton.label", {"side": "top", "sticky": ""})]})]))
        scrollbar = [("Vertical.Scrollbar.trough", {"sticky": "ns", "children": [
            ("Vertical.Scrollbar.thumb", {"expand": "1", "sticky": "nswe"})]})]
        style.layout("Vertical.TScrollbar", scrollbar)
        style.layout("Card.Vertical.TScrollbar", scrollbar)

    def configure(self):
        style, p, f, px, m = self.style, self.palette, self.fonts, self.px, self.margin
        hx = {name: rgb_hex(getattr(p, name)) for name in p.__dataclass_fields__ if name not in ("dark", "edge_at")}
        style.configure(".", background=hx["base"], foreground=hx["text"], font=f["body"],
                        selectbackground=hx["accent"], selectforeground=hx["on_accent"],
                        insertcolor=hx["text"], focuscolor=hx["accent"])
        style.configure("TFrame", background=hx["base"])
        style.configure("CardFill.TFrame", background=hx["card"])
        style.layout("CardFill.TFrame", [("CardFill.fill", {"sticky": "nswe"})])
        style.configure("Divider.TFrame", background=hx["divider"])
        labels = {"TLabel": ("base", "text", "body"), "Strong.TLabel": ("base", "text", "strong"),
                  "Caption.TLabel": ("base", "secondary", "caption"), "Card.TLabel": ("card", "text", "body"),
                  "Strong.Card.TLabel": ("card", "text", "strong"),
                  "Caption.Card.TLabel": ("card", "secondary", "caption"),
                  "Secondary.Card.TLabel": ("card", "secondary", "body"),
                  "Subtitle.Card.TLabel": ("card", "text", "subtitle"),
                  "Glyph.Card.TLabel": ("card", "on_accent", "icon_large")}
        for name, (background, foreground, font) in labels.items():
            style.configure(name, background=hx[background], foreground=hx[foreground], font=f[font])
        line = f["body"].metrics("linespace")
        rise = max(px(4), (px(32) - line) // 2)  # 32px controls, like WinUI
        button_padding = (m + px(11), m + rise, m + px(11), m + px(32) - line - rise)
        for name, foreground, pressed in (("TButton", "text", "secondary"), ("Base.TButton", "text", "secondary"),
                                          ("Accent.TButton", "on_accent", "on_accent"),
                                          ("Accent.Base.TButton", "on_accent", "on_accent")):
            style.configure(name, padding=button_padding, anchor="center", foreground=hx[foreground], font=f["body"])
            disabled = "on_accent_disabled" if foreground == "on_accent" else "disabled"
            style.map(name, foreground=[("disabled", hx[disabled]), ("pressed", hx[pressed])])
        style.configure("Link.TButton", padding=(m + px(8), m + px(4)), anchor="center", foreground=hx["accent"],
                        font=f["body"])
        style.map("Link.TButton", foreground=[("disabled", hx["disabled"])])
        style.configure("TEntry", padding=(px(11), rise, px(11), px(32) - line - rise), foreground=hx["text"], insertcolor=hx["text"],
                        insertwidth=self.line, selectbackground=hx["accent"], selectforeground=hx["on_accent"])
        style.map("TEntry", foreground=[("disabled", hx["disabled"])])
        style.configure("TCombobox", padding=(m + px(11), m + rise, m + px(8), m + px(32) - line - rise), foreground=hx["text"],
                        arrowsize=0, selectbackground=hx["control"], selectforeground=hx["text"])
        style.map("TCombobox", foreground=[("disabled", hx["disabled"])],
                  selectbackground=[("readonly", hx["control"])], selectforeground=[("readonly", hx["text"])],
                  fieldbackground=[("readonly", hx["control"])])
        self.root.option_add("*TCombobox*Listbox.background", hx["card"])
        self.root.option_add("*TCombobox*Listbox.foreground", hx["text"])
        self.root.option_add("*TCombobox*Listbox.selectBackground", hx["accent"])
        self.root.option_add("*TCombobox*Listbox.selectForeground", hx["on_accent"])
        self.root.option_add("*TCombobox*Listbox.font", f["body"])
        style.configure("Switch.TCheckbutton", background=hx["card"], foreground=hx["text"], font=f["body"],
                        padding=0)
        style.map("Switch.TCheckbutton", foreground=[("disabled", hx["disabled"])])
        style.configure("Expander.TCheckbutton", foreground=hx["text"], font=f["body"],
                        padding=(m + px(13), m + px(11), m + px(10), m + px(11)))
        style.configure("Nav.TRadiobutton", font=f["body"], foreground=hx["secondary"],
                        padding=(m + px(12), m + px(7), m + px(12), m + px(1)))
        style.map("Nav.TRadiobutton", foreground=[("selected", hx["text"]), ("active", hx["text"])])
        for name, surface in (("Vertical.TScrollbar", "base"), ("Card.Vertical.TScrollbar", "card")):
            style.configure(name, troughcolor=hx[surface], background=hx[surface], bordercolor=hx[surface],
                            lightcolor=hx[surface], darkcolor=hx[surface], gripcount=0, arrowsize=0)
        self.root.configure(background=hx["base"])

    def colour(self, name):
        return rgb_hex(getattr(self.palette, name))


class FocusRing:
    """Shows the focus ring only after keyboard navigation (like Windows), using ttk's spare `user1` state."""

    CLASSES = ("TButton", "TCheckbutton", "TRadiobutton", "TCombobox")

    def __init__(self, root):
        self.keyboard = False
        # The toplevel's own tag, not "all": Tk's Tab traversal lives in "all" and would shadow a <KeyPress> there.
        root.bind("<KeyPress>", self.key, add="+")
        root.bind("<ButtonPress>", self.pointer, add="+")
        for name in self.CLASSES:
            root.bind_class(name, "<FocusIn>", self.focus_in, add="+")
            root.bind_class(name, "<FocusOut>", self.focus_out, add="+")

    def key(self, event):
        if event.keysym in ("Tab", "ISO_Left_Tab", "Left", "Right", "Up", "Down"):
            self.keyboard = True
            widget = event.widget
            if hasattr(widget, "state") and widget.winfo_class() in self.CLASSES and widget.focus_get() is widget:
                widget.state(["user1"])

    def pointer(self, _event):
        self.keyboard = False

    def focus_in(self, event):
        if self.keyboard and hasattr(event.widget, "state"):
            event.widget.state(["user1"])

    @staticmethod
    def focus_out(event):
        if hasattr(event.widget, "state"):
            event.widget.state(["!user1"])


class Progress:
    """Fluent's thin indeterminate progress bar on a Canvas; it stands still when Windows animations are off."""

    def __init__(self, parent, theme, surface="card"):
        import tkinter as tk
        self.theme, self.surface = theme, surface
        self.height = max(2, theme.px(3))
        self.widget = tk.Canvas(parent, height=self.height, highlightthickness=0, borderwidth=0)
        self.running, self.phase, self.job, self.moving = False, 0.0, None, True
        theme.listen(self.recolour)

    def recolour(self, palette):
        self.widget.configure(background=rgb_hex(palette.surface(self.surface)))

    def start(self):
        if not self.running:
            self.running, self.phase, self.moving = True, 0.0, animations_enabled()
            self.step()

    def stop(self):
        self.running = False
        if self.job is not None:
            self.widget.after_cancel(self.job)
            self.job = None
        self.widget.delete("all")

    def step(self):
        self.job = None
        if not self.running:
            return
        canvas, width = self.widget, max(1, self.widget.winfo_width())
        canvas.delete("all")
        accent = self.theme.colour("accent")
        if self.moving:
            span = width * 0.35
            start = -span + (width + span) * self.phase
            self.phase = (self.phase + 0.022) % 1.0
            canvas.create_rectangle(max(0, start), 0, min(width, start + span), self.height, fill=accent, width=0)
            self.job = canvas.after(30, self.step)
        else:
            canvas.create_rectangle(0, 0, width, self.height, fill=accent, width=0)
            self.job = canvas.after(500, self.step)
