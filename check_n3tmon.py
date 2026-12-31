"""Run ./n3tmon in a pseudo-terminal in an isolated Linux test environment.
Needs pyte. Usage: check_n3tmon.py ui|robust|graph|flows|procs|reuse|load [directory for HTML frames]
All parts except "load" may run at the same time; run "load" alone."""
import fcntl, html, os, pty, re, select, signal, socket as S, struct, sys, termios, threading, time
import pyte

part = sys.argv[1]
out = sys.argv[2] if len(sys.argv) > 2 else None
sys.stdout.reconfigure(line_buffering=True)
failures = 0
def check(ok, *text):
    global failures; failures += not ok; print("PASS" if ok else "FAIL", *text)

class Tui:
    def __init__(self, cols, rows, args=(), env=None, exe="./n3tmon", cwd=None):
        self.screen = pyte.Screen(cols, rows); self.stream = pyte.ByteStream(self.screen); self.raw = b""
        self.pid, self.fd = pty.fork()
        if not self.pid:
            if cwd: os.chdir(cwd)
            time.sleep(0.1)
            os.execve(exe, [exe, *args], {"TERM": "xterm-256color", "COLORTERM": "truecolor"} if env is None else env)
        self.resize(cols, rows, False)
    def resize(self, cols, rows, emulator=True):
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        if emulator: self.screen.resize(rows, cols)
    def run(self, seconds):
        end = time.time() + seconds
        while (left := end - time.time()) > 0:
            if select.select([self.fd], [], [], left)[0]:
                try: data = os.read(self.fd, 1 << 16)
                except OSError: return self
                self.raw += data; self.stream.feed(data)
        return self
    def key(self, text, wait=0.25):
        os.write(self.fd, text.encode()); return self.run(wait)
    @property
    def text(self): return "\n".join(self.screen.display)
    def rows(self, word): return [r for r in self.screen.display if word in r]
    def status(self):
        for _ in range(40):
            pid, st = os.waitpid(self.pid, os.WNOHANG)
            if pid: return os.waitstatus_to_exitcode(st)
            self.run(0.05)
        os.kill(self.pid, signal.SIGKILL); os.waitpid(self.pid, 0); return "hang"
    def save(self, name):
        if not out: return
        body = []
        for y in range(self.screen.lines):
            for x in range(self.screen.columns):
                c = self.screen.buffer[y][x]
                fg, bg = (("#" + v) if re.fullmatch("[0-9a-f]{6}", v) else d for v, d in ((c.fg, "#ccc"), (c.bg, "#000")))
                body.append(f'<i style="color:{fg};background:{bg}{";font-weight:700" if c.bold else ""}">{html.escape(c.data)}</i>')
            body.append("\n")
        open(f"{out}/{name}.html", "w").write('<meta charset=utf-8><style>body{background:#000;margin:12px}pre{font:14px/17px "DejaVu Sans Mono","Ubuntu Mono",monospace;margin:0}i{font-style:normal;display:inline-block;width:8.43px;height:17px;overflow:hidden;vertical-align:top}</style><pre>' + "".join(body))

# --- a varied set of sockets, with traffic
keep = []
def listen(family, addr):
    s = S.socket(family, S.SOCK_STREAM); s.setsockopt(S.SOL_SOCKET, S.SO_REUSEADDR, 1)
    s.bind(addr); s.listen(50); keep.append(s); return s
web = listen(S.AF_INET, ("127.0.0.1", 8080 if part == "ui" else 0))

def pair(rate):
    c = S.create_connection(web.getsockname()); a, _ = web.accept(); keep.extend([c, a])
    if rate:
        def send():
            while True:
                a.sendall(b"x" * (rate // 20)); time.sleep(0.05)
        def drain():
            while c.recv(1 << 20): pass
        for f in (send, drain): threading.Thread(target=f, daemon=True).start()
    return c.getsockname()[1]

def ui():
    listen(S.AF_INET, ("0.0.0.0", 6379)); listen(S.AF_INET, ("0.0.0.0", 22))
    listen(S.AF_INET6, ("::1", 5432))
    own = S.gethostbyname(S.gethostname()); listen(S.AF_INET, (own, 443))
    u = S.socket(S.AF_INET, S.SOCK_DGRAM); u.bind(("0.0.0.0", 5353)); keep.append(u)
    v = S.socket(S.AF_INET, S.SOCK_DGRAM); v.connect(("8.8.8.8", 53)); keep.append(v)      # sends nothing
    fast, slow, idle = pair(2_000_000), pair(9_000), pair(0)
    for _ in range(6): pair(0)

    t = Tui(100, 30); t.run(3.5); t.save("connections-100")
    check("N3TMON" in t.text and "LIVE" in t.text, "title bar")
    row = [r for r in t.rows(" ESTAB ") if f" {fast} " in r]
    check(bool(row) and re.search(r"(1\.[6-9]|2\.[01]) MB", row[0] if row else ""), "2 MB/s connection shows its rate:", row[0].strip() if row else "missing")
    row = [r for r in t.rows(" ESTAB ") if f" {slow} " in r]
    check(bool(row) and re.search(r"(8|9)\.\d kB", row[0] if row else ""), "9 kB/s connection shows its rate")
    t.key("/").key("8.8.8.8"); found = t.rows("8.8.8.8:53"); t.key("\x1b")
    check(any("udp" in r for r in found), "connected UDP socket is shown")
    check("python3" in t.text, "process name is shown")
    check(all(len(r) == 100 for r in t.screen.display) and t.screen.display[-2][0] == "╰", "frame is closed")
    t.key("\x1b[B").key("\x1b[B"); d1 = t.text; check("round trip" in d1 or "UDP" in d1, "details follow the selection")
    t.key("2", 0.4); t.save("ports-100")
    ports = t.text
    for port, scope in ((6379, "All networks"), (22, "All networks"), (443, "One address"), (8080, "Local only"), (5432, "Local only"), (5353, "All networks")):
        check(any(f" {port} " in r and scope in r for r in t.rows("●")), "port", port, scope)
    check(any("!" in r and "6379" in r for r in t.screen.display) and not any("!" in r and " 5432 " in r for r in t.screen.display), "sensitive port is flagged only when reachable")
    check(not re.search(r"\[[0-9;]*m", t.text), "no stray colour codes on the screen")
    s2 = listen(S.AF_INET, ("0.0.0.0", 4444)); t.run(1.3)
    check(any("+" in r and " 4444 " in r for r in t.screen.display), "new port is marked")
    s2.close(); keep.remove(s2); t.run(1.3); check(" 4444 " not in t.text, "closed port disappears")
    t.key("/").key("redis"); check(" 6379 " in t.text and " 5432 " not in t.text, "filter by service"); t.save("filter-100")
    t.key("\x1b"); check(" 5432 " in t.text, "Esc clears the filter")
    t.key("l"); check("Local only" not in t.text and "local hidden" in t.text, "local entries can be hidden"); t.key("l")
    t.key("3"); check("eth0" in t.text and "RECEIVED" in t.text, "interfaces view"); t.save("interfaces-100")
    t.key("/\x7fETH0\r")
    check("eth0" in t.text and not t.rows(" lo "), "empty backspace keeps editing and interface names ignore case")
    t.key("\x1b/no-such-name\r")
    check("eth0" not in t.text, "an unmatched interface filter hides all interfaces")
    t.key("\x1bs1")
    check("by traffic" in t.text, "sorting interfaces does not change the connection order")
    t.key("3")
    t.key("p"); a = t.text; t.run(1.5); check("PAUSED" in a and a == t.text, "pause stops updates"); t.key("p", 0.4)
    for w, h in ((160, 45), (80, 24), (60, 10), (80, 22), (400, 200)):
        t.key("1"); t.resize(w, h); t.run(1.3)
        ok = "needs a window" in t.text if w < 80 else (t.screen.display[0].startswith(" N3TMON") and "╰" == t.screen.display[-2][0] and "q quit" in t.screen.display[-1])
        check(ok, "size", w, h)
        if w == 160: t.run(5); t.save("connections-160"); t.key("2"); t.save("ports-160")
        if (w, h) == (80, 24): t.save("connections-80")
    t.key("q", 0.1); check(t.status() == 0 and t.raw.endswith(b"\x1b[?1049l"), "q quits and restores the screen")


def robust():
    import subprocess
    for delay in ("", "0", "61", "1s", "18446744073709551617", "9" * 100):
        result = subprocess.run(["./n3tmon", "-d", delay, "-h"], capture_output=True)
        check(result.returncode == 1 and b"Usage:" in result.stderr, "rejects invalid interval", repr(delay))
    for delay in ("1", "060"):
        result = subprocess.run(["./n3tmon", "-d", delay, "-h"], capture_output=True)
        check(result.returncode == 0 and b"Usage:" in result.stdout, "accepts interval", delay)

    t = Tui(100, 30); t.run(0.8); os.kill(t.pid, signal.SIGTERM); t.run(0.2); check(t.status() == 143 and b"\x1b[?25h" in t.raw[-20:], "SIGTERM restores the terminal")
    t = Tui(100, 30); t.run(0.6); before = termios.tcgetattr(t.fd)[3]; t.key("\x03"); check(t.status() == 0, "Ctrl-C quits")
    t = Tui(100, 30, env={"TERM": "xterm"}); t.run(0.6); check(b"38;5;" in t.raw and b"38;2;" not in t.raw, "256-colour fallback"); t.key("q"); t.status()

    # A hostile process name must not reach the terminal as control codes.
    code = "import socket,time,ctypes;ctypes.CDLL(None).prctl(15,b'\\x1b[31mevil\\x07',0,0,0);s=socket.socket();s.bind(('0.0.0.0',7777));s.listen();time.sleep(60)"
    p = subprocess.Popen([sys.executable, "-c", code]); time.sleep(0.4)
    t = Tui(120, 40); t.run(0.6); t.key("2"); row = t.rows(" 7777 ")
    check(row and "?[31mevil?" in row[0], "control characters in process names are neutralised"); t.key("q"); t.status(); p.kill()

    # Equal eight-byte prefixes must not fall back to PID order.
    rename = "import ctypes,sys,time;ctypes.CDLL(None).prctl(15,sys.argv[1].encode(),0,0,0);time.sleep(10)"
    children = [subprocess.Popen([sys.executable, "-c", rename, "sorttest" + suffix]) for suffix in "za"]
    try:
        t = Tui(130, 30).run(.5).key("4sss/sorttest\r")
        rows = [r for r in t.rows("sorttest") if r.startswith(("│", "┃")) and "DETAILS" not in r]
        check(len(rows) >= 2 and "sorttesta" in rows[0] and "sorttestz" in rows[1], "sort by full process name")
        t.key("q"); t.status()
    finally:
        for child in children:
            child.kill(); child.wait()

    # Random keys must never crash it.
    import random; random.seed(1)
    t = Tui(90, 26); t.run(0.4)
    for _ in range(400): os.write(t.fd, random.choice(["1","2","3","4","4","s","l","p","/","a","0","\x7f","\r","\x1b","\x1b[A","\x1b[B","\x1b[5~","\x1b[6~","\x1b[F","\x1b[H","\t","\x1b[1;5A","é"]).encode()); t.run(0.004)
    t.run(0.3); check(os.waitpid(t.pid, os.WNOHANG)[0] == 0, "survives 400 random keys"); os.kill(t.pid, 15); t.run(.2); t.status()


def load():
    # --- cost per refresh, with many sockets
    for _ in range(400): pair(0)
    t = Tui(160, 45); t.run(6.2); u0 = [int(x) for x in open(f"/proc/{t.pid}/stat").read().rsplit(")", 1)[1].split()[11:13]]
    cost = re.search(r"refresh ([\d.]+) ms", t.text); n = sum(len(open("/proc/net/" + x).readlines()) - 1 for x in ("tcp", "tcp6", "udp", "udp6"))
    print(f"{n} sockets: refresh {cost and cost[1]} ms, CPU {sum(u0) / os.sysconf('SC_CLK_TCK'):.2f} s in 6 s,", re.search(r"VmRSS:\s+(.*)", open(f"/proc/{t.pid}/status").read())[1], "resident")
    t.save("many-160"); t.key("q"); t.status()
    import subprocess
    many = [subprocess.Popen(["sleep", "60"]) for _ in range(300)]
    t = Tui(160, 45); t.run(0.5); t.key("4"); t.run(6)
    print(re.search(r"\d+ tasks", t.text)[0] + ", process view: refresh", re.search(r"refresh ([\d.]+) ms", t.text)[1], "ms"); t.key("q"); check(t.status() == 0, "quits")
    for p in many: p.kill()

def graph():
    """Needs ./n3tmon-fake, built to read ./dev and ./route instead of /proc/net."""
    import math
    total = [0, 0]
    with open("route", "w") as f:
        f.write("Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\n")
        for name, mask in (("wlp3s0", "00000000"), ("docker0", "00000080")):
            f.write(f"{name}\t00000000\t0100A8C0\t0003\t0\t0\t100\t{mask}\n")
    def write():
        with open("dev.tmp", "w") as f: f.write("h\nh\n" + "".join(f"{n:>8}: {r} 0 0 0 0 0 0 0 {x} 0 0 {e} 0 0 0 0\n" for n, r, x, e in (("lo", 5000, 5000, 0), ("wlp3s0", *total, 3), ("docker0", 9 * total[0], 77, 0))))
        os.rename("dev.tmp", "dev")
    write()
    def feed():
        t0 = last = time.time()
        while True:
            time.sleep(0.02); now = time.time(); x = now - t0; dt = now - last; last = now
            total[0] += int(dt * 4e6 * (1.1 + math.sin(x * .7)) * (1 + .4 * math.sin(x * 2.3))); total[1] += int(dt * 6e5 * (1.2 + math.sin(x * 1.1 + 2))); write()
    threading.Thread(target=feed, daemon=True).start()
    for r in (3_000_000, 700_000, 60_000, 4_000, 300): pair(r)
    t = Tui(124, 40, exe="./n3tmon-fake"); t.run(20); t.save("graph-124")
    peak = re.search(r"peak ([\d.]+) MB", t.text); check(peak and 5 < float(peak[1]) < 14, "graph covers the default-route interface only, peak", peak and peak[0])
    check("█" in t.screen.display[10] or "█" in t.screen.display[9] or "█" in t.screen.display[6], "graph has full bars")
    t.key("3"); check(any("*" in r for r in t.rows("wlp3s0")), "default route is marked"); t.save("interfaces-124"); t.key("q"); t.status()

def flows():
    """Byte counters and direction, compared with what the sockets really did."""
    def find(t, port):
        t.key("\x1b").key("/").key(f":{port}\r"); return t.text
    srv = listen(S.AF_INET, ("127.0.0.1", 0)); port = srv.getsockname()[1]
    def connect():
        c = S.create_connection(("127.0.0.1", port)); a, _ = srv.accept(); keep.extend([c, a]); return c, a, c.getsockname()[1]
    quiet = connect(); some = connect(); half = connect()
    other = listen(S.AF_INET, ("127.0.0.2", port))
    ports = Tui(130, 30).run(.6).key(f"2/{port}\r")
    for address, count in (("127.0.0.1", 3), ("127.0.0.2", 0)):
        check(any(r.strip(" │┃").endswith(f"{count} {address}") for r in ports.rows("Local only")),
              "listeners on the same port count only their own address", address)
    ports.key("q"); ports.status()
    some[0].sendall(b"x" * 500); some[1].sendall(b"y" * 70)
    half[0].sendall(b"z" * 40); half[0].close()                       # the peer's FIN arrives after 40 bytes
    t = Tui(100, 40); t.run(0.8)
    def traffic(client):                                              # select the row owned by the client side
        t.key("\x1b").key("/").key(f"127.0.0.1:{client}\r")
        for _ in range(3):
            if f"Address  127.0.0.1:{client} ──→" in t.text: break
            t.key("j")
        return re.search(r"Traffic  (.*?) in  (.*?) out", t.text).groups()
    check(traffic(quiet[2]) == ("0 B", "0 B"), "a silent connection shows 0 bytes:", traffic(quiet[2]))
    check(traffic(some[2]) == ("70 B", "500 B"), "exact byte counts:", traffic(some[2]))
    t.key("\x1b").key("/").key(f"127.0.0.1:{half[2]}\r")
    for _ in range(3):
        if "CLOSE-W" in "".join(t.rows("┃")): break
        t.key("j")
    got = re.search(r"Traffic  (.*?) in", t.text); check(got and got[1] == "40 B", "the peer's close is not counted as a byte:", got and got[1])
    t.key("\x1b").key("/").key(f"{port}\r")
    inbound = lambda: sorted(r[15:60] for r in t.rows(f" {port} ←──") if "ESTAB" in r)
    before = inbound(); srv.close(); keep.remove(srv); t.run(1.4)
    check(len(before) == 2 and inbound() == before, "inbound stays inbound when the listener closes:", len(before), len(inbound()))
    t.key("q"); t.status()

def reuse():
    """Replace a PID directory between the opens of stat and status."""
    import errno, tempfile
    with tempfile.TemporaryDirectory() as root:
        pid = f"{root}/pid/1234"
        os.makedirs(pid)
        os.mkfifo(pid + "/stat")
        t = Tui(130, 30, args=("-d", "60"), exe=os.path.abspath("./n3tmon-pid"), cwd=root)
        try:
            t.run(.7).key("4", .05)
            deadline = time.monotonic() + 3
            while True:
                try:
                    writer = os.open(pid + "/stat", os.O_WRONLY | os.O_NONBLOCK)
                    break
                except OSError as exc:
                    if exc.errno != errno.ENXIO or time.monotonic() >= deadline: raise
                    t.run(.02)
            with os.fdopen(writer, "w") as stat:
                # The original task has exited. Only its replacement has a UID.
                os.rename(pid, root + "/exited")
                os.mkdir(pid)
                with open(pid + "/status", "w") as status:
                    status.write("Uid:\t54321\t54321\t54321\t54321\n")
                stat.write("1234 (original) S " + "0 " * 49 + "\n")
            t.run(.4)
            check(bool(re.search(r"^.. *1234 +- +S .*original", t.text, re.M)),
                  "a vanished process does not inherit the replacement's UID")
        finally:
            t.key("q"); t.status()

def procs():
    """The process view, compared with /proc."""
    import subprocess
    t = Tui(130, 30, args=("-d", "60")).run(.8).key("p4")
    check("PAUSED" in t.text and "not sampled" in t.text and "0 tasks" not in t.text,
          "the first paused visit distinguishes an unsampled process list from zero tasks")
    t.key("p", .5)
    check("LIVE" in t.text and re.search(r"\b[1-9]\d* tasks", t.text), "resume samples processes immediately")
    t.key("q"); t.status()
    burn = "import time\nwhile 1:\n c=time.process_time()\n while time.process_time()-c<.012: pass\n time.sleep(.03)"
    odd = "import ctypes,time;ctypes.CDLL(None).prctl(15,b'a) R (b',0,0,0);x=bytearray(150_000_000)\nfor i in range(0,len(x),4096): x[i]=1\ntime.sleep(90)"
    b, o = (subprocess.Popen([sys.executable, "-c", c, "marker-arg"]) for c in (burn, odd)); time.sleep(1)
    ticks = lambda p: sum(int(x) for x in open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()[11:13])
    t = Tui(130, 40); t.run(1.2); t.key("4", 0.1)
    check("4 Processes" in t.text and "CPU%" in t.text and "COMMAND" in t.text, "process view opens")
    check("DOWNLOAD" not in t.text and "UPLOAD" not in t.text and " CPU " in t.screen.display[1] and " MEMORY " in t.screen.display[1], "CPU and memory replace the traffic graphs")
    t.run(2.2); c0, t0 = ticks(b.pid), time.time(); t.run(3); real = (ticks(b.pid) - c0) / (time.time() - t0)
    def row(pid): return next((r for r in t.screen.display if re.search(rf"^.. *{pid} ", r)), "")
    cpu = re.search(rf"{b.pid} +\w+ +\w +([\d.]+)", row(b.pid)); check(cpu and abs(float(cpu[1]) - real) < 12, "CPU% of a busy process:", cpu and cpu[1], "real", round(real, 1))
    check(row(b.pid)[1] == " ", "an old process is not marked as new")
    r = row(o.pid); check("a) R (b" in r and re.search(rf"{o.pid} +node +S ", r), "a process name with brackets is parsed:", r[:60])
    rss = int(re.search(r"VmRSS:\s+(\d+)", open(f"/proc/{o.pid}/status").read())[1]) * 1.024e-3
    res = re.search(r"([\d.]+) MB", r); check(res and abs(float(res[1]) - rss) < 5, "resident memory:", res and res[0], "real", round(rss))
    mem = int(re.search(r"MemTotal:\s+(\d+)", open("/proc/meminfo").read())[1]) * 1.024e-6
    check(f"{int(mem)} GB" in t.text, "total memory:", int(mem), "GB"); check(re.search(rf"Cores +{os.cpu_count()} ", t.text), "number of cores")
    for _ in range(4):                                                # other tests start and stop processes
        n = len([x for x in os.listdir("/proc") if x.isdigit()]); got = re.search(r"(\d+) tasks", t.text)
        if got and abs(int(got[1]) - n) <= 1: break
        t.run(1.02)
    check(got and abs(int(got[1]) - n) <= 1, "number of tasks:", got and got[1], "real", n)
    for load in open("/proc/loadavg").read().split()[1:3]: check(load[:3] in t.text, "load average", load)
    t.save("processes-130")
    pids = lambda: [int(m[1]) for r in t.screen.display if (m := re.match(r"^.[ +!]? *(\d+) +\S+ +[RSDZTIt] ", r))]
    t.key("/").key("marker-arg\r"); check(row(b.pid) and row(o.pid) and len(pids()) == 2, "filter on the command line"); t.key("\x1b")
    t.key("s"); check("by memory" in t.text and pids()[0] == o.pid, "sort by memory"); t.key("s"); check("by pid" in t.text and pids() == sorted(pids()) and pids()[0] == 1, "sort by pid")
    t.key("s"); names = [re.split("[▁-█]", r)[-1][1:].split("  ")[0] for r in t.screen.display if re.match(r"^.[ +]? *\d+ +node +[RSDZT] ", r)]
    check("by name" in t.text and len(names) > 3 and names == sorted(names), "sort by name:", names); t.key("s"); t.key("s"); t.key("s")
    share = 100 * rss / (mem * 1000); got = re.search(rf"{o.pid} +node +\w +[\d.]+ +([\d.]+)", row(o.pid)); check(got and abs(float(got[1]) - share) <= .11, "MEM%:", got and got[1], "real", round(share, 2))
    used = [float(x) for x in re.findall(r"● ([\d.]+) GB (?:used|cache|free)", t.text)]; check(len(used) == 3 and abs(sum(used) - mem) < 3, "used, cache and free add up to the total:", used)
    got = re.search(r"(\d+):(\d\d):(\d\d)", row(b.pid)); check(got and abs(int(got[2]) * 60 + int(got[3]) - ticks(b.pid) / 100) < 2.5, "CPU time:", got and got[0], "real", ticks(b.pid) / 100)
    t.key("j"); t.key("k"); check(re.search(r"pid 1 +parent 0", t.text), "details follow the selection")
    t.key("/").key(f"{os.getpid()}\r"); t.save("process-detail-130"); check(re.search(r"\d+ connections", t.text), "details count the connections"); t.key("\x1b")
    if os.geteuid():
        # A non-dumpable child's proc file owner differs from its effective UID.
        code = ("import ctypes,sys\n"
                "if ctypes.CDLL(None).prctl(4,0,0,0,0): sys.exit(1)\n"
                "print('ready',flush=True);sys.stdin.read()")
        with subprocess.Popen([sys.executable, "-c", code, "n3tmon-nodump"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            if child.stdout.readline() == b"ready\n":
                t.key("/").key("n3tmon-nodump\r", 1.3)
                r = row(child.pid); owner = os.stat(f"/proc/{child.pid}/stat").st_uid
                check(owner != os.geteuid() and re.search(rf"^.. *{child.pid} +node ", r), "a non-dumpable process shows its effective user:", r[:60])
                t.key("\x1b")
            else:
                check(False, "starts a non-dumpable child")
    else:
        print("SKIP non-dumpable process user check needs a non-root effective UID")
    x = subprocess.Popen(["sleep", "30"]); t.run(1.4); t.key("/").key("sleep\r"); check("+" in row(x.pid)[:4], "a new process is marked"); x.kill(); x.wait(); t.run(1.4); check(not row(x.pid), "an ended process disappears"); t.key("\x1b")
    for w, h in ((80, 22), (95, 30), (400, 200)):
        t.resize(w, h); t.run(1.2); d = t.screen.display; check(d[1][-1] == "╮" and d[-2][0] == "╰" and d[-2][-1] == "╯" and all(r[-1] in "│┃╮╯┤" for r in d[1:2] + [q for q in d if q[0] in "│┃╭├"]), "size", w, h)
        if w == 80: t.save("processes-80")
    t.key("1", 0.2); check("DOWNLOAD" in t.text, "traffic graphs return"); t.key("\x1b[D"); check("COMMAND" in t.text, "left arrow wraps to the last tab")
    t.key("q"); check(t.status() == 0, "quits"); b.kill(); o.kill()

{"flows": flows, "procs": procs, "reuse": reuse, "graph": graph, "ui": ui, "robust": robust, "load": load}[part]()
print("FAILURES:", failures)
os._exit(failures != 0)
