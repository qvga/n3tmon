# n3tmon

Find the process behind a connection, see which addresses a service listens on,
and compare network activity with CPU and memory use. **n3tmon** is a read-only
terminal monitor for Linux x86-64, written in assembly using Linux system calls
directly. It needs no libc, background service, or packet capture.

![Connections sorted by traffic, with the selected process, endpoints and TCP counters below](docs/connections.png)

Both screenshots show the terminal UI with fictional hosts, processes, addresses
and traffic.

## Run it

Download `n3tmon-linux-x86_64` and `SHA256SUMS` from the
[latest release](https://github.com/qvga/n3tmon/releases/latest), then run:

```sh
sha256sum -c SHA256SUMS
chmod +x n3tmon-linux-x86_64
./n3tmon-linux-x86_64
```

Or build from the repository root with GNU Binutils:

```sh
as n3tmon.s -o n3tmon.o
ld -o n3tmon n3tmon.o
./n3tmon
```

Use a UTF-8 terminal at least **80 columns × 22 rows**. At 122 columns the
network views include extra fields such as PID, service or user. The default
refresh interval is one second. Use `./n3tmon -d 5` for five seconds (range:
1–60), or `./n3tmon -h` for help.

Start as a regular user. Linux permissions and namespaces can hide socket
owners, executable paths and command lines. Elevated privileges may reveal
more, including sensitive command arguments. Check the screen before sharing it.

## Inspect a service

Press `2`, type `/5432`, then press `Enter`. The **Open ports** view shows
the bind address and owning process. In this example PostgreSQL listens on
`127.0.0.1`, while SSH listens on a wildcard address. Press `1` to look for
matching connections, or `Esc` to clear the filter.

![Open ports grouped by bind scope, with SSH selected and PostgreSQL on loopback](docs/ports.png)

| Key | Action |
| --- | --- |
| `1` | Connections: inspect peers, state, TCP rates and round-trip time |
| `2` | Open ports: inspect TCP listeners and UDP sockets without a fixed peer |
| `3` | Interfaces: compare rates, totals and errors; `*` marks a default route |
| `4` | Processes: inspect CPU, memory, threads and command lines |
| `Tab` / `←` / `→` | Cycle views |
| `↑` / `↓`, `k` / `j`, `PgUp` / `PgDn` | Move the selection |
| `/`, `Enter`, `Esc` | Edit, keep or clear a case-insensitive filter |
| `s` | Cycle sort order in Connections or Processes |
| `l` | Hide or show local entries in Connections and Open ports |
| `p` / `Space` | Pause or resume automatic sampling |
| `q` / `Ctrl+C` | Quit (`Ctrl+C` also works while editing a filter) |

## Reading the numbers

- **Sockets** come from `NETLINK_SOCK_DIAG`. Rates need two samples of the
  same TCP socket. UDP has no per-connection byte counters here. Short-lived
  connections can disappear between samples.
- **Bind scope is not a reachability test.** The monitor does not inspect
  firewall rules or probe ports. Service names and `!` warnings are based on
  port numbers. Direction and connection counts are inferred from matching
  listeners; listeners sharing an endpoint can show the same connections.
- **Traffic graphs** use `/proc/net/dev` counters for interfaces with an IPv4
  default route in `/proc/net/route`. Without one, they include all non-loopback
  interfaces. Virtual interfaces can count the same traffic more than once.
- **Processes** come from `/proc`. CPU percentages are relative to one core.
  If you first open Processes while paused, resume to take the first sample.
  Command lines and executable paths are read on redraw, even while paused.
  The monitor tracks up to 16,384 sockets, 16,384 processes, 64 interfaces
  and 1,024 CPU cores. Totals can be incomplete above those limits.

## Checks

`check_n3tmon.py` drives the compiled program through a pseudo-terminal using
Python 3 and `pyte`. Run it in an isolated Linux x86-64 test environment, not
on a public host: the UI fixtures bind several wildcard ports, including 22
and 6379. The checks expect a non-root user named `node`, a visible PID 1,
an `eth0` interface and permission to bind low ports. The graph and PID reuse
tests use separate builds with fixture paths. Run in a disposable copy of
the source tree:

```sh
python3 -m venv .venv
.venv/bin/pip install pyte
as n3tmon.s -o n3tmon.o && ld -o n3tmon n3tmon.o
sed 's|/proc/net/|./|g' n3tmon.s > fake.s
as fake.s -o fake.o && ld -o n3tmon-fake fake.o
sed 's|"/proc"|"./pid"|' n3tmon.s > pid.s
as pid.s -o pid.o && ld -o n3tmon-pid pid.o
for suite in ui robust flows graph procs reuse; do
    .venv/bin/python3 check_n3tmon.py "$suite" || exit 1
done
```

The optional `load` suite opens 400 loopback pairs and starts 300 temporary
processes. Run it separately with sufficient file descriptor and process limits.
