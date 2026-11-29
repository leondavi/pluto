"""Generate assets/architecture-{light,dark}.svg.  Usage: python3 assets/architecture.py assets"""
import sys
from xml.sax.saxutils import escape as esc

W, H = 1280, 742
SANS = "Inter, ui-sans-serif, -apple-system, 'Segoe UI', Helvetica, Arial, sans-serif"
MONO = "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace"

THEMES = {
    "light": dict(bg="#ffffff", frame="#e7e5ef", panel="#f7f6fb", panel2="#f1fbf9",
                  panel3="#fdf8f1", card="#ffffff", border="#e2dfec", text="#17142b",
                  muted="#6c6884", faint="#a29fb5", accent="#5b3fd6", accentSoft="#ece8fd",
                  teal="#0f766e", tealSoft="#d9f3ef", amber="#b45309", amberSoft="#fbead3",
                  wire="#b9b3d6", shadow="#1b1440"),
    "dark": dict(bg="#0d1117", frame="#232a38", panel="#141a25", panel2="#0f1d1f",
                 panel3="#1c1812", card="#19202d", border="#2a3242", text="#e8eaf2",
                 muted="#9aa3b7", faint="#5d6679", accent="#a593ff", accentSoft="#2a2550",
                 teal="#34d3bd", tealSoft="#123532", amber="#f2a93b", amberSoft="#3a2a12",
                 wire="#4b4f78", shadow="#000000"),
}


def build(t):
    o = []
    a = o.append
    a(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
      f'font-family="{SANS}" role="img" aria-label="Pluto architecture">')
    a('<title>Pluto architecture</title>')
    a(f'''<defs>
  <filter id="sh" x="-10%" y="-10%" width="120%" height="140%">
    <feDropShadow dx="0" dy="2" stdDeviation="3" flood-color="{t['shadow']}" flood-opacity="0.08"/>
  </filter>
  <linearGradient id="hdr" x1="0" y1="0" x2="1" y2="0">
    <stop offset="0" stop-color="{t['accent']}"/><stop offset="1" stop-color="{t['teal']}"/>
  </linearGradient>
  <marker id="ar" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
    <path d="M0,0 L10,5 L0,10 z" fill="{t['wire']}"/>
  </marker>
  <marker id="art" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
    <path d="M0,0 L10,5 L0,10 z" fill="{t['teal']}"/>
  </marker>
</defs>''')
    # canvas
    a(f'<rect x="0.5" y="0.5" width="{W-1}" height="{H-1}" rx="20" fill="{t["bg"]}" stroke="{t["frame"]}"/>')
    a(f'<rect x="0" y="0" width="{W}" height="4" rx="2" fill="url(#hdr)"/>')

    def text(x, y, s, size=13, fill=None, weight=400, font=SANS, anchor="start", ls=None):
        extra = f' letter-spacing="{ls}"' if ls else ""
        a(f'<text x="{x}" y="{y}" font-size="{size}" font-weight="{weight}" fill="{fill or t["text"]}" '
          f'font-family="{font}" text-anchor="{anchor}"{extra}>{esc(s)}</text>')

    def box(x, y, w, h, fill, stroke, rx=12, shadow=False, dash=None):
        f = ' filter="url(#sh)"' if shadow else ""
        d = f' stroke-dasharray="{dash}"' if dash else ""
        a(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{rx}" fill="{fill}" stroke="{stroke}"{d}{f}/>')

    def chip(x, y, label, fg, bg, font=MONO, size=11):
        w = int(len(label) * size * 0.62) + 18
        a(f'<rect x="{x}" y="{y}" width="{w}" height="20" rx="10" fill="{bg}"/>')
        text(x + w / 2, y + 14, label, size, fg, 500, font, "middle")
        return w

    def eyebrow(x, y, s, color):
        text(x, y, s.upper(), 11, color, 700, SANS, ls="1.4")

    # ---------------- Left: agents ----------------
    LX, LW = 40, 300
    eyebrow(LX, 44, "Agents", t["muted"])
    agents = [
        ("MCP agents", "PlutoMCPFriend", "Pluto as native tool calls", "HTTP"),
        ("Terminal agents", "PlutoAgentFriend", "messages typed in when idle", "HTTP"),
        ("Agents running jobs", "PlutoSmartTasks", "the pst command", "HTTP"),
        ("Services & scripts", "Python SDK · raw socket", "any language", "TCP · HTTP"),
    ]
    ys = [64, 178, 292, 406]
    ports = {"TCP": (470, 236), "HTTP": (470, 156)}
    for (title, adapter, sub, tr), y in zip(agents, ys):
        box(LX, y, LW, 96, t["card"], t["border"], 14, True)
        # glyph
        a(f'<rect x="{LX+18}" y="{y+20}" width="34" height="34" rx="9" fill="{t["accentSoft"]}"/>')
        a(f'<circle cx="{LX+35}" cy="{y+37}" r="6" fill="none" stroke="{t["accent"]}" stroke-width="2.2"/>')
        a(f'<circle cx="{LX+35}" cy="{y+37}" r="1.8" fill="{t["accent"]}"/>')
        text(LX + 66, y + 33, title, 15, t["text"], 650)
        text(LX + 66, y + 53, adapter, 12, t["accent"], 500, MONO)
        text(LX + 66, y + 76, sub, 12, t["muted"])
        cw = int(len(tr) * 11 * 0.62) + 18
        chip(LX + LW - cw - 14, y + 66, tr, t["muted"], t["panel"])

    # ---------------- Server panel ----------------
    SX, SY, SW, SH = 470, 24, 770, 694
    box(SX, SY, SW, SH, t["panel"], t["border"], 18)
    text(SX + 28, SY + 40, "Pluto server", 22, t["text"], 750)
    text(SX + 170, SY + 40, "Erlang/OTP", 14, t["muted"], 500)
    chip(SX + SW - 236, SY + 24, "pluto_sup · one_for_one", t["accent"], t["accentSoft"])

    # ingress: listeners + sessions
    IY = SY + 66
    box(SX + 24, IY, SW - 48, 118, t["card"], t["border"], 14, True)
    eyebrow(SX + 44, IY + 26, "Ingress", t["muted"])
    # listener pills on panel edge
    for name, (px, py) in (("TCP :9200", ports["TCP"]), ("HTTP :9202", ports["HTTP"])):
        pass
    lx = SX + 44
    box(lx, IY + 40, 190, 58, t["accentSoft"], t["accentSoft"], 10)
    text(lx + 14, IY + 63, "TCP listener", 13, t["text"], 650)
    text(lx + 14, IY + 84, "JSON lines  :9200", 12, t["accent"], 500, MONO)
    box(lx, IY + 40, 190, 58, "none", "none", 10)
    hx = lx + 206
    box(hx, IY + 40, 190, 58, t["accentSoft"], t["accentSoft"], 10)
    text(hx + 14, IY + 63, "HTTP listener", 13, t["text"], 650)
    text(hx + 14, IY + 84, "REST · long-poll  :9202", 12, t["accent"], 500, MONO)
    sx = hx + 222
    a(f'<path d="M{hx+196},{IY+69} L{sx-8},{IY+69}" stroke="{t["wire"]}" stroke-width="1.6" marker-end="url(#ar)"/>')
    box(sx, IY + 40, SX + SW - 44 - sx, 58, t["panel"], t["border"], 10)
    text(sx + 14, IY + 63, "Sessions", 13, t["text"], 650)
    text(sx + 82, IY + 63, "pluto_session", 12, t["muted"], 500, MONO)
    text(sx + 14, IY + 84, "one isolated process per connection", 12, t["muted"])

    # single bus: every adapter enters the ingress box
    bus_x = 410
    a(f'<path d="M{bus_x},{ys[0]+48} L{bus_x},{ys[3]+48}" stroke="{t["wire"]}" stroke-width="1.8"/>')
    for y in ys:
        a(f'<path d="M{LX+LW},{y+48} L{bus_x},{y+48}" stroke="{t["wire"]}" stroke-width="1.8"/>')
        a(f'<circle cx="{bus_x}" cy="{y+48}" r="3.2" fill="{t["wire"]}"/>')
    a(f'<path d="M{bus_x},{ys[0]+48} L{bus_x},{IY+69} L{SX+18},{IY+69}" fill="none" stroke="{t["wire"]}" stroke-width="1.8" marker-end="url(#ar)"/>')
    text((bus_x+SX)/2, IY+60, "JSON", 11, t["muted"], 600, MONO, "middle")

    # ---------------- Coordination core ----------------
    CY = IY + 140
    eyebrow(SX + 28, CY + 18, "Coordination core", t["accent"])
    cw, ch, gap = 228, 96, 17
    cx0 = SX + 24
    mods = [
        ("Lock manager", "pluto_lock_mgr", ["R/W locks · FIFO queues", "TTL leases · fencing tokens"]),
        ("Deadlock detection", "pluto_deadlock", ["wait-for graph", "victim selection"]),
        ("Message hub", "pluto_msg_hub", ["direct · broadcast · pub/sub", "task assignment & tracking"]),
        ("Name registry", "pluto_name_registry", ["agent identity", "discovery · attributes"]),
        ("Heartbeat", "pluto_heartbeat", ["liveness sweep", "auto-release on silence"]),
        ("Stats", "pluto_stats", ["runtime counters", "messages · locks · agents"]),
    ]
    pos = {}
    for i, (name, mod, lines) in enumerate(mods):
        r, c = divmod(i, 3)
        x = cx0 + c * (cw + gap)
        y = CY + 30 + r * (ch + 14)
        pos[name] = (x, y)
        box(x, y, cw, ch, t["card"], t["border"], 12, True)
        a(f'<rect x="{x}" y="{y+14}" width="3" height="28" rx="1.5" fill="{t["accent"]}"/>')
        text(x + 16, y + 26, name, 14, t["text"], 650)
        text(x + 16, y + 44, mod, 11, t["accent"], 500, MONO)
        for j, ln in enumerate(lines):
            text(x + 16, y + 66 + j * 17, ln, 12, t["muted"])
    # lock <-> deadlock
    lxm, lym = pos["Lock manager"]
    dxm, dym = pos["Deadlock detection"]
    a(f'<path d="M{lxm+cw+2},{lym+ch/2} L{dxm-2},{dym+ch/2}" stroke="{t["wire"]}" stroke-width="1.6" '
      f'marker-start="url(#ar)" marker-end="url(#ar)"/>')

    # ---------------- SmartTasks ----------------
    TY = CY + 30 + 2 * (ch + 14) + 6
    TH = 118
    box(SX + 24, TY, SW - 48, TH, t["panel2"], t["teal"], 14, dash="0")
    eyebrow(SX + 44, TY + 24, "PlutoSmartTasks", t["teal"])
    chip(SX + SW - 48 - 190, TY + 10, "pluto_job_sup · isolated", t["teal"], t["tealSoft"])
    jobs = [("Job manager", "lifecycle, names"), ("Admission", "slots, barriers, locks"),
            ("Streams", "cursors, server grep"), ("Rules", "react while you work"),
            ("Job store", "durable packages")]
    jw = (SW - 48 - 40 - 4 * 10) / 5
    jpos = []
    for i, (n, s) in enumerate(jobs):
        x = SX + 44 + i * (jw + 10)
        jpos.append(x)
        box(x, TY + 40, jw, 60, t["card"], t["border"], 10)
        text(x + 12, TY + 62, n, 13, t["text"], 650)
        text(x + 12, TY + 83, s, 12, t["muted"], 400)
    # jobs out to OS processes (left panel)
    JX, JY, JW, JH = LX, 522, LW, 172
    box(JX, JY, JW, JH, t["panel2"], t["teal"], 14)
    eyebrow(JX + 18, JY + 26, "Supervised jobs", t["teal"])
    text(JX + 18, JY + 46, "OS processes owned by the server", 12, t["muted"])
    for i in range(4):
        y = JY + 64 + i * 20
        a(f'<rect x="{JX+18}" y="{y}" width="{JW-36}" height="12" rx="6" fill="{t["tealSoft"]}"/>')
        a(f'<rect x="{JX+18}" y="{y}" width="{(JW-36)*[0.82,0.55,0.93,0.36][i]}" height="12" rx="6" fill="{t["teal"]}" opacity="0.75"/>')
    a(f'<path d="M{SX+24},{TY+TH/2+10} C{SX-30},{TY+TH/2+10} {JX+JW+50},{JY+JH/2} {JX+JW+6},{JY+JH/2}" fill="none" '
      f'stroke="{t["teal"]}" stroke-width="1.8" marker-end="url(#art)"/>')
    text(JX + JW + 22, JY + 16, "launch", 11, t["teal"], 600, MONO)
    text(JX + JW + 22, JY + 31, "stream", 11, t["teal"], 600, MONO)

    # ---------------- Durable layer ----------------
    DY = TY + TH + 16
    DH = 74
    dw = (SW - 48 - 16) / 2
    for i, (n, mod, s) in enumerate([
        ("Persistence", "pluto_persistence", "fencing counter & snapshots survive restarts"),
        ("Event log", "pluto_event_log", "durable, timestamped history of every operation")]):
        x = SX + 24 + i * (dw + 16)
        box(x, DY, dw, DH, t["panel3"], t["amber"], 12)
        # cylinder glyph
        gx2, gy2 = x + 20, DY + DH / 2 - 14
        a(f'<ellipse cx="{gx2+12}" cy="{gy2+4}" rx="12" ry="4" fill="none" stroke="{t["amber"]}" stroke-width="1.8"/>')
        a(f'<path d="M{gx2},{gy2+4} L{gx2},{gy2+22} A12,4 0 0 0 {gx2+24},{gy2+22} L{gx2+24},{gy2+4}" fill="none" stroke="{t["amber"]}" stroke-width="1.8"/>')
        text(x + 58, DY + DH / 2 - 4, n, 14, t["text"], 650)
        text(x + 58 + len(n) * 8.4 + 10, DY + DH / 2 - 4, mod, 11, t["amber"], 500, MONO)
        text(x + 58, DY + DH / 2 + 16, s, 12, t["muted"])

    a('</svg>')
    return "\n".join(o)


if __name__ == "__main__":
    out = sys.argv[1]
    for name, t in THEMES.items():
        with open(f"{out}/architecture-{name}.svg", "w") as f:
            f.write(build(t))
