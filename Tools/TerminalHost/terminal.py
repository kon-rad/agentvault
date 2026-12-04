"""Bounded UTF-8/VT display projection, shared by checkpoints and live viewers."""
import codecs
import re
import unicodedata
from functools import lru_cache

import pyte
from pyte import graphics, charsets

ESC = "\x1b"
CSI = ESC + "["
ASCII_TEXT = re.compile(r"[ -~]+")
PRIVATE = {1, 6, 7, 25, 47, 1000, 1002, 1003, 1004, 1006, 1047, 1049, 2004}
PALETTE = {v: k for k, v in (graphics.FG_ANSI | graphics.FG_AIXTERM).items()}


@lru_cache(maxsize=1024)
def style(attrs):
    fg, bg, *flags = attrs
    codes = [0, *(n for n, enabled in zip((1, 3, 4, 9, 7, 5), flags) if enabled)]
    for color, offset in ((fg, 0), (bg, 10)):
        if color in PALETTE:
            codes.append(PALETTE[color] + offset)
        elif re.fullmatch(r"[a-f0-9]{6}", color):
            codes.extend([38 + offset, 2, *(int(color[i:i+2], 16) for i in (0, 2, 4))])
    return CSI + ";".join(map(str, codes)) + "m"


class Terminal:
    def __init__(self, rows, cols, reply):
        self.rows, self.cols, self.reply = rows, cols, reply
        self.decoder = codecs.getincrementaldecoder("utf8")("replace")
        self.state = self.pending = ""
        self.combining = 0
        self.primary = self.buffer(True)
        self.alt = None

    def buffer(self, primary):
        s = pyte.HistoryScreen(self.cols, self.rows, history=40 if primary else 1)
        s.write_process_input = lambda data: self.reply(data.encode())
        return s, pyte.Stream(s)

    @property
    def current(self):
        return self.alt or self.primary

    def resize(self, rows, cols):
        self.rows, self.cols = rows, cols
        for s, _ in [self.primary] + ([self.alt] if self.alt else []):
            s.resize(lines=rows, columns=cols)

    def csi(self, args, final):
        private = args.startswith("?")
        body = args[1:] if private else args
        if not re.fullmatch(r"[0-9;]{0,100}", body):
            return ""
        ns = [int(i or 0) for i in body.split(";")]
        if max(ns) > 4096:
            return ""
        if private and final in "hl":
            parts = []
            for n in ns:
                if n not in PRIVATE:
                    continue
                if n in (47, 1047, 1049):
                    if final == "h" and self.alt is None:
                        self.alt = self.buffer(False)
                    elif final == "l":
                        self.alt = None
                    parts.append(CSI + "?1049" + final)
                else:
                    part = CSI + "?" + str(n) + final
                    self.current[1].feed(part)
                    parts.append(part)
            return "".join(parts)
        if private or final not in pyte.Stream.csi or (final in "hl" and not set(ns) <= {4, 20}):
            return ""
        if final in "nc" and len(ns) != 1:
            return ""
        part = CSI + args + final
        try:
            self.current[1].feed(part)
        except (TypeError, ValueError, AssertionError, IndexError):
            return ""
        return "" if final in "nc" else part

    def feed(self, data):
        out = []
        text = self.decoder.decode(data)
        position = 0
        while position < len(text):
            if not self.state:
                run = ASCII_TEXT.match(text, position)
                if run:
                    self.current[1].feed(run[0])
                    out.append(run[0])
                    self.combining = 0
                    position = run.end()
                    continue
            ch = text[position]
            position += 1
            if self.state == "string":
                if ch in ("\a", "\x9c"):
                    self.state = ""
                elif ch == ESC:
                    self.state = "string-esc"
            elif self.state == "string-esc":
                self.state = "" if ch == "\\" else "string"
            elif self.state == "csi":
                if "@" <= ch <= "~":
                    out.append(self.csi(self.pending, ch))
                    self.state = ""
                elif len(self.pending) < 128:
                    self.pending += ch
                else:
                    self.state = "discard-csi"
            elif self.state == "discard-csi":
                if "@" <= ch <= "~":
                    self.state = ""
            elif self.state == "esc":
                self.state = ""
                if ch == "[":
                    self.state, self.pending = "csi", ""
                elif ch in "]P^_X":
                    self.state = "string"
                elif ch in "()#%":
                    self.state = "charset"
                    self.pending = ch
                elif ch in "78DEMHc":
                    if ch == "7":
                        self.current[0].savepoints.clear()
                    elif ch == "c":
                        self.alt = None
                        self.primary = self.buffer(True)
                    self.current[1].feed(ESC + ch)
                    out.append(ESC + ch)
            elif self.state == "charset":
                self.state = ""
                if self.pending in "()" and ch in "B0":
                    part = ESC + self.pending + ch
                    self.current[1].feed(part)
                    out.append(part)
            elif ch == ESC:
                self.state = "esc"
            elif ch == "\x9b":
                self.state, self.pending = "csi", ""
            elif ch in "\x90\x98\x9d\x9e\x9f":
                self.state = "string"
            elif ch in "\r\n\t\b\v\f" or (ch >= " " and not "\x7f" <= ch <= "\x9f"):
                self.combining = self.combining + 1 if unicodedata.combining(ch) else 0
                if self.combining <= 8:
                    self.current[1].feed(ch)
                    out.append(ch)
        return "".join(out).encode()

    def paint(self, screen):
        parts = [CSI + "?7l", CSI + "H"]
        last = None
        def line(cells):
            nonlocal last
            for x in range(min(screen.columns, max(cells, default=-1) + 1)):
                cell = cells[x]
                if cell.data:
                    attrs = cell[1:]
                    if attrs != last:
                        parts.append(style(attrs))
                        last = attrs
                    parts.append(cell.data)
        if screen is self.primary[0]:
            for cells in screen.history.top:
                line(cells)
                parts.append("\r\n")
            # Scroll reconstructed history above the visible grid.
            if screen.history.top:
                parts.append("\r\n" * (screen.lines - 1))
        for y in range(screen.lines):
            parts.append(CSI + f"{y+1};1H" + CSI + "0m" + CSI + "2K")
            last = None
            line(screen.buffer[y])
        for n in sorted(PRIVATE - {47, 1047, 1049, 6}):
            parts.append(CSI + f"?{n}" + ("h" if n << 5 in screen.mode else "l"))
        if screen.margins:
            parts.append(CSI + f"{screen.margins.top+1};{screen.margins.bottom+1}r")
        y = screen.cursor.y
        if 6 << 5 in screen.mode:
            parts.append(CSI + "?6h")
            y -= screen.margins.top if screen.margins else 0
        parts.append(CSI + f"{y+1};{min(screen.columns,screen.cursor.x+1)}H")
        # CUP alone cannot reproduce delayed autowrap at the right edge.
        if screen.cursor.x == screen.columns and 7 << 5 in screen.mode:
            line = screen.buffer[screen.cursor.y]
            x = screen.columns - 1
            if not line[x].data and x:
                x -= 1
            parts.extend([CSI + f"{y+1};{x+1}H", style(line[x][1:]), line[x].data])
        parts.append(style(screen.cursor.attrs[1:]))
        parts.append(ESC + ("(0" if screen.g0_charset == charsets.VT100_MAP else "(B"))
        for n in (4, 20):
            parts.append(CSI + str(n) + ("h" if n in screen.mode else "l"))
        return "".join(parts)

    def checkpoint(self):
        parts = [CSI + "?1049l", ESC + "c", CSI + "3J", self.paint(self.primary[0])]
        if self.alt:
            parts += [CSI + "?1049h", self.paint(self.alt[0])]
        return "".join(parts).encode()
